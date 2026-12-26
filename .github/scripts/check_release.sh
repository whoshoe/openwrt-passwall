#!/usr/bin/env bash
set -euo pipefail

MAKEFILE_PATH="${MAKEFILE_PATH:-luci-app-passwall/Makefile}"
WORKFLOW_PATH="${WORKFLOW_PATH:-.github/workflows/Compile all packages.yml}"
REPO="${REPO:-${GITHUB_REPOSITORY:-}}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
FORCE_REBUILD="${FORCE_REBUILD:-false}"
TMP_BODY=""

cleanup() {
  if [ -n "${TMP_BODY:-}" ] && [ -f "$TMP_BODY" ]; then
    rm -f "$TMP_BODY"
  fi
}
trap cleanup EXIT

extract_version() {
  if [ ! -f "$MAKEFILE_PATH" ]; then
    echo "::error::Makefile not found at '$MAKEFILE_PATH'" >&2
    return 1
  fi

  local pkg_ver pkg_rel
  pkg_ver=$(awk -F ':=' '/^[[:space:]]*PKG_VERSION[[:space:]]*:=/ {gsub(/\r/, "", $2); print $2; exit}' "$MAKEFILE_PATH" | tr -d '[:space:]')
  pkg_rel=$(awk -F ':=' '/^[[:space:]]*PKG_RELEASE[[:space:]]*:=/ {gsub(/\r/, "", $2); print $2; exit}' "$MAKEFILE_PATH" | tr -d '[:space:]')
  pkg_rel="${pkg_rel#\$(PKG_VERSION)-}"

  if [ -z "$pkg_ver" ]; then
    echo "::error::Failed to extract PKG_VERSION from '$MAKEFILE_PATH'" >&2
    return 1
  fi

  if [ -n "$pkg_rel" ]; then
    printf '%s-%s\n' "$pkg_ver" "$pkg_rel"
  else
    printf '%s\n' "$pkg_ver"
  fi
}

extract_expected_zips() {
  if [ ! -f "$WORKFLOW_PATH" ]; then
    echo "::error::Workflow file not found at '$WORKFLOW_PATH'" >&2
    return 1
  fi

  local zips
  zips=$(awk -v sq="'" '
    function trim(s) {
      sub(/^[[:space:]]+/, "", s)
      sub(/[[:space:]]+$/, "", s)
      return s
    }
    function unquote(s) {
      s = trim(s)
      if ((substr(s, 1, 1) == "\"" && substr(s, length(s), 1) == "\"") ||
          (substr(s, 1, 1) == sq && substr(s, length(s), 1) == sq)) {
        s = substr(s, 2, length(s) - 2)
      }
      return s
    }
    function flush_item() {
      if (plat != "" && ver != "") {
        printf "passwall_packages_%s_%s.zip\n", ver, plat
      }
      plat = ""
      ver = ""
    }
    {
      gsub(/\r/, "")
      if ($0 ~ /^[[:space:]]*#/) next
      sub(/[[:space:]]+#.*$/, "")

      if (!in_job) {
        if ($0 ~ /^  job_auto_compile:[[:space:]]*$/) {
          in_job = 1
        }
        next
      }

      if ($0 ~ /^  [A-Za-z0-9_-]+:[[:space:]]*$/) {
        flush_item()
        in_job = 0
        in_matrix = 0
        next
      }

      if (!in_matrix) {
        if ($0 ~ /^[[:space:]]+matrix:[[:space:]]*$/) {
          in_matrix = 1
        }
        next
      }

      if ($0 ~ /^    steps:[[:space:]]*$/) {
        flush_item()
        in_matrix = 0
        in_job = 0
        next
      }

      line = $0
      if (line ~ /^[[:space:]]*-([[:space:]]+|$)/) {
        flush_item()
        sub(/^[[:space:]]*-[[:space:]]*/, "", line)
      } else {
        sub(/^[[:space:]]+/, "", line)
      }

      if (line ~ /^platform[[:space:]]*:/) {
        sub(/^platform[[:space:]]*:/, "", line)
        plat = unquote(line)
      } else if (line ~ /^ver[[:space:]]*:/) {
        sub(/^ver[[:space:]]*:/, "", line)
        ver = unquote(line)
      }
    }
    END {
      flush_item()
    }
  ' "$WORKFLOW_PATH")

  if [ -z "$zips" ]; then
    echo "::error::Failed to parse expected package zips from '$WORKFLOW_PATH'" >&2
    return 1
  fi

  printf '%s\n' "$zips"
}

verify_dir() {
  local dir="$1"
  if [ ! -d "$dir" ]; then
    echo "::error::Directory not found: '$dir'" >&2
    return 1
  fi

  local expected_zips
  expected_zips=$(extract_expected_zips)

  local missing=()
  local has_luci_app=false
  local has_luci_i18n=false
  local f base

  shopt -s nullglob
  for f in "$dir"/luci-app-passwall*.apk "$dir"/luci-app-passwall*.ipk; do
    if [ -f "$f" ] && [ -s "$f" ]; then
      has_luci_app=true
      break
    fi
  done
  for f in "$dir"/luci-i18n-passwall*.apk "$dir"/luci-i18n-passwall*.ipk; do
    if [ -f "$f" ] && [ -s "$f" ]; then
      has_luci_i18n=true
      break
    fi
  done
  shopt -u nullglob

  if [ "$has_luci_app" != "true" ]; then
    missing+=("luci-app-passwall*.apk|.ipk (non-empty)")
  fi
  if [ "$has_luci_i18n" != "true" ]; then
    missing+=("luci-i18n-passwall*.apk|.ipk (non-empty)")
  fi

  local zip
  while IFS= read -r zip; do
    [ -z "$zip" ] && continue
    if [ ! -f "$dir/$zip" ] || [ ! -s "$dir/$zip" ]; then
      missing+=("$zip (missing or empty)")
    fi
  done <<< "$expected_zips"

  if [ "${#missing[@]}" -gt 0 ]; then
    echo "::error::Release asset verification failed in '$dir'. Missing/empty:" >&2
    for base in "${missing[@]}"; do
      echo "  - $base" >&2
    done
    return 1
  fi

  echo "Verified all required release assets in '$dir'."
}

check_remote() {
  local version expected_zips
  version=$(extract_version)
  expected_zips=$(extract_expected_zips)

  emit_output() {
    local has_update="$1"
    local reason="$2"
    echo "version=${version}"
    echo "has_update=${has_update}"
    echo "reason=${reason}"
    if [ -n "${GITHUB_OUTPUT:-}" ]; then
      {
        echo "version=${version}"
        echo "latest_version=${version}"
        echo "has_update=${has_update}"
        echo "reason=${reason}"
      } >> "$GITHUB_OUTPUT"
    fi
  }

  if [ "${FORCE_REBUILD,,}" = "true" ]; then
    echo "Force rebuild requested; triggering build for version '${version}'."
    emit_output "true" "force_rebuild"
    return 0
  fi

  if [ -z "$REPO" ]; then
    echo "::error::REPO / GITHUB_REPOSITORY is not set" >&2
    return 1
  fi

  local tags=()
  tags+=("$version")
  if [[ "$version" == v* ]]; then
    tags+=("${version#v}")
  else
    tags+=("v${version}")
  fi

  TMP_BODY=$(mktemp)

  local curl_headers=(-H "Accept: application/vnd.github+json" -H "X-GitHub-Api-Version: 2022-11-28")
  if [ -n "$GITHUB_TOKEN" ]; then
    curl_headers+=(-H "Authorization: Bearer ${GITHUB_TOKEN}")
  fi

  local tag url http_code
  for tag in "${tags[@]}"; do
    url="https://api.github.com/repos/${REPO}/releases/tags/${tag}"
    http_code=$(curl -sS --retry 3 --retry-delay 5 "${curl_headers[@]}" -o "$TMP_BODY" -w "%{http_code}" "$url")

    if [ "$http_code" = "404" ]; then
      echo "No release found for tag '${tag}' (HTTP 404)."
      continue
    fi

    if [ "$http_code" != "200" ]; then
      echo "::error::GitHub API request for '${url}' failed with HTTP ${http_code}:" >&2
      head -c 500 "$TMP_BODY" >&2 || true
      echo "" >&2
      return 1
    fi

    local is_draft
    is_draft=$(jq -r '.draft // false' "$TMP_BODY")
    if [ "$is_draft" = "true" ]; then
      echo "Release for tag '${tag}' is still a draft; rebuild needed."
      emit_output "true" "release_is_draft"
      return 0
    fi

    local assets
    assets=$(jq -r '.assets[]? | select((.state // "uploaded") == "uploaded" and (.size // 0) > 0) | .name' "$TMP_BODY")

    local missing=()
    if ! printf '%s\n' "$assets" | grep -Eq '^luci-app-passwall.*\.(apk|ipk)$'; then
      missing+=("luci-app-passwall*.apk|.ipk")
    fi
    if ! printf '%s\n' "$assets" | grep -Eq '^luci-i18n-passwall.*\.(apk|ipk)$'; then
      missing+=("luci-i18n-passwall*.apk|.ipk")
    fi

    local zip
    while IFS= read -r zip; do
      [ -z "$zip" ] && continue
      if ! printf '%s\n' "$assets" | grep -Fxq "$zip"; then
        missing+=("$zip")
      fi
    done <<< "$expected_zips"

    if [ "${#missing[@]}" -gt 0 ]; then
      echo "Release '${tag}' is incomplete; missing uploaded assets:"
      printf '  - %s\n' "${missing[@]}"
      emit_output "true" "release_incomplete"
      return 0
    fi

    echo "Release '${tag}' already exists with all expected non-empty assets."
    emit_output "false" "release_complete"
    return 0
  done

  echo "No existing release found for version '${version}'; build required."
  emit_output "true" "release_not_found"
}

main() {
  local mode="${1:---check-remote}"
  case "$mode" in
    --check-remote)
      check_remote
      ;;
    --verify-dir)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then
        echo "Usage: $0 --verify-dir <dir>" >&2
        return 1
      fi
      verify_dir "$2"
      ;;
    --print-version)
      extract_version
      ;;
    --print-expected)
      extract_expected_zips
      ;;
    *)
      echo "Unknown option: $mode" >&2
      echo "Usage: $0 [--check-remote | --verify-dir <dir> | --print-version | --print-expected]" >&2
      return 1
      ;;
  esac
}

main "$@"
