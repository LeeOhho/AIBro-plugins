#!/usr/bin/env bash
set -euo pipefail

# Build, test, sign, package, and locally verify one or more AIBro plugins.
# IMPORTANT: This script NEVER mutates registry.json. Each plugin writes self-contained
# artifacts to its own isolated dist/ directory:
#   dist/<tag>/<slug>-<version>-darwin-arm64.tar.gz
#   dist/<tag>/<slug>-<version>-darwin-arm64.tar.gz.sha256
#   dist/<tag>/entry.json
# To publish a release and atomically update registry.json after online verification,
# use scripts/publish-plugin.sh <slug>.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
REGISTRY_TOOL="${SCRIPT_DIR}/lib/registry_tool.py"

REPO_OWNER="${AIBRO_PLUGINS_OWNER:-LeeOhho}"
REPO_NAME="${AIBRO_PLUGINS_REPO:-AIBro-plugins}"
SIGN_IDENTITY="${AIBRO_PLUGIN_SIGN_IDENTITY:--}"

CATALOG_SLUGS=("ai-subscriptions" "local-usage" "mac-monitor" "ai-tasks" "attendance" "wifi-schedule" "market-trends" "custom-triggers")
ALL_KNOWN_SLUGS=("ai-subscriptions" "local-usage" "mac-monitor" "ai-tasks" "attendance" "wifi-schedule" "market-trends" "custom-triggers" "codex-quota" "api-quota")

usage() {
  cat <<'EOF'
Usage:
  scripts/build-and-package.sh <slug> [--tag <release-tag>] [--skip-tests]
  scripts/build-and-package.sh --all [--tag <release-tag>] [--skip-tests]

Active catalog plugins:
  ai-subscriptions | local-usage | mac-monitor | ai-tasks | attendance | wifi-schedule | market-trends | custom-triggers

Legacy plugins (explicit slug only, source under _archive/):
  codex-quota | api-quota

Notes:
  - Default release tag is per-plugin namespaced: <slug>-v<version> (e.g. local-usage-v1.1.0).
  - Outputs are written to isolated dist/ directories and NEVER modify registry.json.
  - To upload a GitHub Release, verify online SHA-256, and update registry.json, run:
      scripts/publish-plugin.sh <slug>
EOF
}

is_known_slug() {
  local needle="$1"
  local s
  for s in "${ALL_KNOWN_SLUGS[@]}"; do
    if [[ "${s}" == "${needle}" ]]; then
      return 0
    fi
  done
  return 1
}

CUSTOM_TAG=""
SKIP_TESTS=0
BUILD_ALL=0
TARGET_SLUGS=()

if [[ $# -eq 0 ]]; then
  usage
  exit 1
fi

# Support legacy positional syntax: scripts/build-and-package.sh <release_tag> [slug]
if [[ "${1}" != -* ]] && ! is_known_slug "${1}"; then
  legacy_tag="${1}"
  if [[ "${legacy_tag}" != v* && "${legacy_tag}" =~ ^[0-9] ]]; then
    legacy_tag="v${legacy_tag}"
  fi
  CUSTOM_TAG="${legacy_tag}"
  shift
  echo "[warn] Legacy positional release tag syntax is deprecated; prefer per-plugin tags via: scripts/publish-plugin.sh <slug>" >&2
  echo "[warn] Note: build-and-package.sh no longer modifies registry.json directly." >&2
  if [[ $# -gt 0 && "${1}" != -* ]]; then
    if is_known_slug "${1}"; then
      TARGET_SLUGS+=("${1}")
      shift
    else
      echo "error: unknown plugin slug '${1}'" >&2
      exit 1
    fi
  else
    BUILD_ALL=1
  fi
fi

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --all)
      BUILD_ALL=1
      shift
      ;;
    --tag)
      if [[ $# -lt 2 ]]; then
        echo "error: --tag requires a value" >&2
        exit 1
      fi
      CUSTOM_TAG="$2"
      shift 2
      ;;
    --skip-tests)
      SKIP_TESTS=1
      shift
      ;;
    -*)
      echo "error: unknown option '$1'" >&2
      usage >&2
      exit 1
      ;;
    *)
      if is_known_slug "$1"; then
        TARGET_SLUGS+=("$1")
        shift
      else
        echo "error: unknown plugin slug '$1'" >&2
        usage >&2
        exit 1
      fi
      ;;
  esac
done

if [[ "${BUILD_ALL}" -eq 1 ]]; then
  TARGET_SLUGS=("${CATALOG_SLUGS[@]}")
fi

if [[ "${#TARGET_SLUGS[@]}" -eq 0 ]]; then
  echo "error: specify a plugin slug or --all" >&2
  usage >&2
  exit 1
fi

if [[ -n "${CUSTOM_TAG}" && "${CUSTOM_TAG}" == *"/"* ]]; then
  echo "error: release tag '${CUSTOM_TAG}' must not contain '/' (required by host GitHub API fallback)" >&2
  exit 1
fi

resolve_go_bin() {
  local candidate="${AIBRO_GO_BIN:-$(command -v go || true)}"
  if [[ -z "${candidate}" || ! -x "${candidate}" ]]; then
    for fallback in "${ROOT}/../.aibro-local/toolchains/"*/go/bin/go "${ROOT}/../AIBro/.aibro-local/toolchains/"*/go/bin/go; do
      if [[ -x "${fallback}" ]]; then
        candidate="${fallback}"
        break
      fi
    done
  fi
  if [[ -z "${candidate}" || ! -x "${candidate}" ]]; then
    echo "error: go binary not found in PATH (or set AIBRO_GO_BIN)" >&2
    exit 1
  fi
  echo "${candidate}"
}

# Retired plugins keep their source under _archive/ and are only built by explicit slug.
plugin_source_dir() {
  case "$1" in
    codex-quota|api-quota) echo "${ROOT}/_archive/$1" ;;
    *) echo "${ROOT}/plugins/$1" ;;
  esac
}

build_plugin_binary() {
  local slug="$1"
  local plugin_dir
  plugin_dir="$(plugin_source_dir "${slug}")"

  case "${slug}" in
    ai-subscriptions)
      local go_bin
      go_bin="$(resolve_go_bin)"
      echo "==> Building ai-subscriptions (Go arm64 Release + macOS Security.framework)"
      (
        cd "${plugin_dir}"
        if [[ "${SKIP_TESTS}" -eq 0 ]]; then
          CGO_ENABLED=1 "${go_bin}" test -race ./...
        fi
        mkdir -p .build/release
        CGO_ENABLED=1 GOARCH=arm64 GOOS=darwin "${go_bin}" build -trimpath -o .build/release/aibro-plugin-ai-subscriptions ./cmd/aibro-plugin-ai-subscriptions
      )
      ;;
    api-quota)
      local go_bin
      go_bin="$(resolve_go_bin)"
      echo "==> Building legacy api-quota (Go arm64 Release)"
      (
        cd "${plugin_dir}"
        if [[ "${SKIP_TESTS}" -eq 0 ]]; then
          "${go_bin}" test -race ./...
        fi
        mkdir -p .build/release
        GOARCH=arm64 GOOS=darwin "${go_bin}" build -trimpath -o .build/release/aibro-plugin-api-quota ./cmd/aibro-plugin-api-quota
      )
      ;;
    local-usage|mac-monitor|ai-tasks|attendance|wifi-schedule|market-trends|custom-triggers|codex-quota)
      echo "==> Building ${slug} (Swift arm64 Release)"
      (
        cd "${plugin_dir}"
        if [[ "${SKIP_TESTS}" -eq 0 && -d "Tests" ]]; then
          swift test
        fi
        swift build -c release
      )
      ;;
    *)
      echo "error: unsupported plugin '${slug}'" >&2
      exit 1
      ;;
  esac
}

package_plugin() {
  local slug="$1"
  local bin_name="aibro-plugin-${slug}"
  local source_dir
  source_dir="$(plugin_source_dir "${slug}")"
  local bin_src="${source_dir}/.build/release/${bin_name}"
  local manifest_src="${source_dir}/manifest.json"

  local pkg_version
  pkg_version="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["version"])' "${manifest_src}")"

  local release_tag="${CUSTOM_TAG:-${slug}-v${pkg_version}}"
  local out_dir
  if [[ "${release_tag}" == "${slug}-v${pkg_version}" ]]; then
    out_dir="${ROOT}/dist/${release_tag}"
  else
    out_dir="${ROOT}/dist/${release_tag}/${slug}-v${pkg_version}"
  fi

  local stage="${out_dir}/stage-${slug}"
  local archive="${out_dir}/${slug}-${pkg_version}-darwin-arm64.tar.gz"
  local entry_out="${out_dir}/entry.json"

  rm -rf "${out_dir}"
  mkdir -p "${stage}/bin"
  cp "${manifest_src}" "${stage}/manifest.json"
  cp "${bin_src}" "${stage}/bin/${bin_name}"
  chmod 0755 "${stage}/bin/${bin_name}"

  /usr/bin/codesign --force --sign "${SIGN_IDENTITY}" --options runtime "${stage}/bin/${bin_name}"
  /usr/bin/codesign --verify --strict "${stage}/bin/${bin_name}"

  COPYFILE_DISABLE=1 /usr/bin/tar -czf "${archive}" -C "${stage}" manifest.json "bin/${bin_name}"
  rm -rf "${stage}"

  python3 "${REGISTRY_TOOL}" build-entry \
    --manifest "${manifest_src}" \
    --archive "${archive}" \
    --tag "${release_tag}" \
    --owner "${REPO_OWNER}" \
    --repo "${REPO_NAME}" \
    --existing-registry "${ROOT}/registry.json" \
    --output "${entry_out}"

  echo "Packaged ${slug} v${pkg_version} -> ${out_dir}"
}

# Fail closed unless every active target builds against the latest host contract.
contract_slugs=()
for slug in "${TARGET_SLUGS[@]}"; do
  [[ -d "${ROOT}/plugins/${slug}" ]] && contract_slugs+=("${slug}")
done
if [[ "${#contract_slugs[@]}" -gt 0 ]]; then
  python3 "${SCRIPT_DIR}/lib/contract_tool.py" check "${contract_slugs[@]}"
fi

for slug in "${TARGET_SLUGS[@]}"; do
  build_plugin_binary "${slug}"
  package_plugin "${slug}"
done

echo ""
echo "Done. registry.json was NOT modified."
echo "To release a plugin and atomically publish it to registry.json, run:"
echo "  scripts/publish-plugin.sh <slug>"
