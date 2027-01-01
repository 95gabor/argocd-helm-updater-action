#!/bin/bash

set -o pipefail

main_directory="${INPUT_MAIN_DIRECTORY:-.}"
recursive="${INPUT_RECURSIVE:-true}"
color_logs="${INPUT_COLOR_LOGS:-true}"
dry_run="${INPUT_DRY_RUN:-false}"
updated_count=0

color_red="\033[1;31m"
color_green="\033[1;32m"
color_reset="\033[0m"

# Messages can contain values read from manifests. Line breaks are flattened and
# backslash escapes are not interpreted, so a value cannot start a new log line
# and be parsed by the runner as a workflow command (for example ::add-mask::).
log_error() {
  local message="${1//[$'\r\n']/ }"
  if [ "$color_logs" = true ]; then
    printf '%b%s%b\n' "$color_red" "$message" "$color_reset"
  else
    printf '%s\n' "$message"
  fi
}

log_success() {
  local message="${1//[$'\r\n']/ }"
  if [ "$color_logs" = true ]; then
    printf '%b%s%b\n' "$color_green" "$message" "$color_reset"
  else
    printf '%s\n' "$message"
  fi
}

check_command() {
  command -v "$1" >/dev/null 2>&1 || {
    log_error "Error: The '$1' command is required but not installed. Please install the appropriate package."
    exit 1
  }
}

yq_set_target_revision() {
  local src_file="$1"
  local source_path="$2"
  local new_version="$3"
  # The version is passed via the environment and read with strenv(), so it is
  # never interpolated into the yq expression (prevents expression injection).
  local eval_line="${source_path}.targetRevision = strenv(NEW_VERSION)"

  diff -B <(yq "$src_file") <(NEW_VERSION="$new_version" yq eval "$eval_line" "$src_file") | patch "$src_file"
}

check_command "helm"
check_command "jq"
check_command "yq"

is_empty_value() {
  local value="$1"
  [ -z "$value" ] || [ "$value" = "null" ]
}

is_oci_repo_url() {
  [[ "$1" == oci://* ]]
}

build_oci_reference() {
  local repo_url="$1"
  local chart="$2"
  local oci_ref="$repo_url"

  if ! is_empty_value "$chart"; then
    oci_ref="${repo_url%/}/${chart}"
  fi

  echo "$oci_ref"
}

select_latest_semver_tag() {
  grep -E '^v?[0-9]+\.[0-9]+\.[0-9]+$' | sed 's/^v//' | sort -V | tail -1
}

# Fallback for Harbor-based registries (for example 8gears.container-registry.com) where crane may fail.
get_latest_oci_version_via_harbor_api() {
  local oci_ref="$1"
  local oci_path="${oci_ref#oci://}"
  local registry_host="${oci_path%%/*}"
  local repo_path="${oci_path#*/}"
  local project repo_name api_url tags

  if [ -z "$repo_path" ] || [ "$repo_path" = "$oci_path" ]; then
    return 1
  fi

  project="${repo_path%%/*}"
  repo_name="${repo_path#*/}"
  if [ -z "$repo_name" ] || [ "$repo_name" = "$repo_path" ]; then
    return 1
  fi

  if ! command -v curl >/dev/null 2>&1; then
    return 1
  fi

  api_url="https://${registry_host}/api/v2.0/projects/${project}/repositories/${repo_name}/artifacts?page_size=100"
  tags=$(curl -sfL --proto '=https' --tlsv1.2 --max-time 30 "$api_url" 2>/dev/null | jq -r '.[].tags[].name' 2>/dev/null || true)
  if is_empty_value "$tags"; then
    return 1
  fi

  echo "$tags" | select_latest_semver_tag
}

get_latest_oci_version() {
  local oci_ref="$1"
  local latest_version=""
  local helm_results

  helm_results=$(helm search repo "$oci_ref" --versions --output json 2>/dev/null || true)
  if [ -n "$helm_results" ] && echo "$helm_results" | jq -e 'type == "array" and length > 0' >/dev/null 2>&1; then
    latest_version=$(echo "$helm_results" | jq -r '.[].version' | select_latest_semver_tag)
  fi

  if is_empty_value "$latest_version" && command -v crane >/dev/null 2>&1; then
    latest_version=$(crane ls "${oci_ref#oci://}" 2>/dev/null | select_latest_semver_tag)
  fi

  if is_empty_value "$latest_version"; then
    latest_version=$(get_latest_oci_version_via_harbor_api "$oci_ref" || true)
  fi

  if is_empty_value "$latest_version" && ! command -v crane >/dev/null 2>&1; then
    log_error "Error: The 'crane' command is required for OCI chart sources when registry APIs are unavailable. Install from https://github.com/google/go-containerregistry/tree/main/cmd/crane"
  fi

  echo "$latest_version"
}

apply_target_revision_update() {
  local file="$1"
  local source_path="$2"
  local source_label="$3"
  local current_revision="$4"
  local latest_version="$5"

  if is_empty_value "$latest_version"; then
    log_error "Failed to retrieve the latest version for ${source_label} in $file."
    return 4
  fi

  if [ "$latest_version" = "$current_revision" ]; then
    log_success "No update needed for ${source_label} in $file ($current_revision)."
    return 2
  fi

  if [ "$dry_run" != true ]; then
    yq_set_target_revision "$file" "$source_path" "$latest_version"
  fi

  log_success "Updated ${source_label} in $file to $latest_version."
  return 0
}

process_oci_chart_source() {
  local file="$1"
  local source_path="$2"
  local source_label="$3"

  local repo_url chart current_revision oci_ref latest_version
  repo_url=$(yq eval "${source_path}.repoURL" "$file")
  chart=$(yq eval "${source_path}.chart" "$file")
  current_revision=$(yq eval "${source_path}.targetRevision" "$file")

  if is_empty_value "$repo_url" || is_empty_value "$current_revision"; then
    return 3
  fi

  if ! is_oci_repo_url "$repo_url"; then
    return 3
  fi

  oci_ref=$(build_oci_reference "$repo_url" "$chart")
  latest_version=$(get_latest_oci_version "$oci_ref")
  apply_target_revision_update "$file" "$source_path" "$source_label" "$current_revision" "$latest_version"
}

process_helm_repo_chart_source() {
  local file="$1"
  local source_path="$2"
  local source_label="$3"
  local repo_alias="$4"

  local repo_url chart current_revision latest_version
  repo_url=$(yq eval "${source_path}.repoURL" "$file")
  chart=$(yq eval "${source_path}.chart" "$file")
  current_revision=$(yq eval "${source_path}.targetRevision" "$file")

  if is_empty_value "$repo_url" || is_empty_value "$chart" || is_empty_value "$current_revision"; then
    return 3
  fi

  if ! helm repo add "$repo_alias" "$repo_url" >/dev/null 2>&1; then
    helm repo remove "$repo_alias" >/dev/null 2>&1 || true
    if ! helm repo add "$repo_alias" "$repo_url" >/dev/null 2>&1; then
      log_error "Failed to add Helm repository '$repo_alias' from '$repo_url'. Skipping ${source_label}..."
      return 4
    fi
  fi

  if ! helm repo update "$repo_alias" >/dev/null 2>&1; then
    log_error "Failed to update Helm repository '$repo_alias'. Skipping ${source_label}..."
    return 4
  fi

  latest_version=$(helm search repo --regexp "\v$repo_alias/$chart\v" --versions --output json |
                    jq -r '.[0].version // empty')

  apply_target_revision_update "$file" "$source_path" "$source_label" "$current_revision" "$latest_version"
}

process_chart_source() {
  local file="$1"
  local source_path="$2"
  local source_label="$3"
  local repo_alias="$4"

  local repo_url
  repo_url=$(yq eval "${source_path}.repoURL" "$file")

  if is_oci_repo_url "$repo_url"; then
    process_oci_chart_source "$file" "$source_path" "$source_label"
    return $?
  fi

  process_helm_repo_chart_source "$file" "$source_path" "$source_label" "$repo_alias"
}

find_depth_args=(-type f)
if [ "$recursive" != true ]; then
  find_depth_args=(-maxdepth 1 -type f)
fi

# find parses a start path beginning with one of these characters as part of its
# expression (for example "-delete"), so anchor such values to the current directory.
case "$main_directory" in
  [-\(\),!]*) main_directory="./${main_directory}" ;;
esac

# No eval: main_directory is passed as a single argument, so shell metacharacters
# in the input cannot be executed.
while IFS= read -r -d $'\0' file; do
  kind=$(yq eval '.kind' "$file")

  if [ "$kind" != "Application" ]; then
    continue
  fi

  app_name=$(yq eval ".metadata.name" "$file")
  if is_empty_value "$app_name"; then
    log_error "Missing .metadata.name in $file. Skipping..."
    continue
  fi

  file_updated=false
  compatible_source_found=false

  sources_count=$(yq eval '.spec.sources | length' "$file")
  if ! is_empty_value "$sources_count" && [ "$sources_count" -gt 0 ]; then
    for ((i = 0; i < sources_count; i++)); do
      source_path=".spec.sources[$i]"
      source_label="${source_path}"
      repo_alias="${app_name}-${i}"

      process_chart_source "$file" "$source_path" "$source_label" "$repo_alias"
      source_status=$?

      if [ "$source_status" -eq 0 ] || [ "$source_status" -eq 2 ]; then
        compatible_source_found=true
      fi

      if [ "$source_status" -eq 0 ]; then
        file_updated=true
      fi
    done
  else
    process_chart_source "$file" ".spec.source" ".spec.source" "$app_name"
    source_status=$?

    if [ "$source_status" -eq 0 ] || [ "$source_status" -eq 2 ]; then
      compatible_source_found=true
    fi

    if [ "$source_status" -eq 0 ]; then
      file_updated=true
    fi
  fi

  if [ "$compatible_source_found" != true ]; then
    log_error "No compatible Helm chart source found in $file. Skipping..."
    continue
  fi

  if [ "$file_updated" = true ]; then
    updated_count=$((updated_count + 1))
  fi
done < <(find "$main_directory" "${find_depth_args[@]}" \( -name "*.yaml" -o -name "*.yml" \) -print0)

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "updated_count=$updated_count" >> "$GITHUB_OUTPUT"
fi
