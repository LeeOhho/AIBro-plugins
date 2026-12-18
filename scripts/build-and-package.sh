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
# shellcheck source=lib/plugins.sh
source "${SCRIPT_DIR}/lib/plugins.sh"

REPO_OWNER="${AIBRO_PLUGINS_OWNER:-LeeOhho}"
REPO_NAME="${AIBRO_PLUGINS_REPO:-AIBro-plugins}"
SIGN_IDENTITY="${AIBRO_PLUGIN_SIGN_IDENTITY:--}"

usage() {
  cat <<EOF
Usage:
  scripts/build-and-package.sh <slug> [--tag <release-tag>] [--skip-tests]
  scripts/build-and-package.sh --all [--tag <release-tag>] [--skip-tests]

Active catalog plugins (plugins/<slug>/manifest.json):
  $(aibro_catalog_slugs | tr '\n' ' ')

Legacy plugins (explicit slug only, source under _archive/):
  $(aibro_archive_slugs | tr '\n' ' ')

Notes:
  - Default release tag is per-plugin namespaced: <slug>-v<version> (e.g. local-usage-v1.1.0).
  - Build caches go to \$AIBRO_PLUGIN_CACHE_ROOT/<slug>/ (default: .cache/<slug>/).
  - Outputs are written to isolated dist/ directories and NEVER modify registry.json.
  - To upload a GitHub Release, verify online SHA-256, and update registry.json, run:
      scripts/publish-plugin.sh <slug>
EOF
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
if [[ "${1}" != -* ]] && ! aibro_is_known_slug "${1}"; then
  legacy_tag="${1}"
  if [[ "${legacy_tag}" != v* && "${legacy_tag}" =~ ^[0-9] ]]; then
    legacy_tag="v${legacy_tag}"
  fi
  CUSTOM_TAG="${legacy_tag}"
  shift
  echo "[warn] Legacy positional release tag syntax is deprecated; prefer per-plugin tags via: scripts/publish-plugin.sh <slug>" >&2
  echo "[warn] Note: build-and-package.sh no longer modifies registry.json directly." >&2
  if [[ $# -gt 0 && "${1}" != -* ]]; then
    if aibro_is_known_slug "${1}"; then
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
      if aibro_is_known_slug "$1"; then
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
  TARGET_SLUGS=()
  while IFS= read -r slug; do TARGET_SLUGS+=("${slug}"); done < <(aibro_catalog_slugs)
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

# Prints the path of the freshly built release binary on stdout; build logs go to stderr.
build_plugin_binary() {
  local slug="$1"
  local bin_name="aibro-plugin-${slug}"
  local plugin_dir cache
  plugin_dir="$(aibro_plugin_source_dir "${slug}")"
  cache="$(aibro_plugin_cache_dir "${slug}")"

  if [[ -f "${plugin_dir}/go.mod" ]]; then
    local go_bin
    go_bin="$(aibro_resolve_go)"
    aibro_prepare_go_env
    echo "==> Building ${slug} (Go arm64 Release)" >&2
    (
      cd "${plugin_dir}"
      export GOCACHE="${cache}/go-build" CGO_ENABLED=1
      if [[ "${SKIP_TESTS}" -eq 0 ]]; then
        "${go_bin}" test -race ./... >&2
      fi
      mkdir -p "${cache}/release"
      GOARCH=arm64 GOOS=darwin "${go_bin}" build -trimpath -o "${cache}/release/${bin_name}" "./cmd/${bin_name}" >&2
    )
    echo "${cache}/release/${bin_name}"
  elif [[ -f "${plugin_dir}/Package.swift" ]]; then
    echo "==> Building ${slug} (Swift arm64 Release)" >&2
    local scratch="${cache}/swift"
    if [[ "${SKIP_TESTS}" -eq 0 && -d "${plugin_dir}/Tests" ]]; then
      # Same isolation as test-plugin.sh: scratch data belongs in the cache, not the plugin sources.
      AIBRO_TEST_SCRATCH_ROOT="${cache}/test-scratch" \
        swift test --package-path "${plugin_dir}" --scratch-path "${scratch}" >&2
    fi
    swift build -c release --package-path "${plugin_dir}" --scratch-path "${scratch}" >&2
    echo "$(swift build -c release --package-path "${plugin_dir}" --scratch-path "${scratch}" --show-bin-path)/${bin_name}"
  elif python3 -c 'import json,sys; m=json.load(open(sys.argv[1], encoding="utf-8")); sys.exit(0 if (m.get("runtime") or {}).get("kind") == "webApp" else 1)' "${plugin_dir}/manifest.json"; then
    echo "==> Packaging ${slug} (Zero-Process WebApp)" >&2
    echo "__WEBAPP__"
  else
    echo "error: ${slug} has neither go.mod, Package.swift, nor runtime.kind == webApp" >&2
    exit 1
  fi
}

package_plugin() {
  local slug="$1"
  local bin_src="$2"
  local bin_name="aibro-plugin-${slug}"
  local source_dir
  source_dir="$(aibro_plugin_source_dir "${slug}")"
  local manifest_src="${source_dir}/manifest.json"
  local is_webapp=0
  if [[ "${bin_src}" == "__WEBAPP__" ]]; then
    is_webapp=1
  elif [[ ! -x "${bin_src}" ]]; then
    echo "error: built binary not found at ${bin_src}" >&2
    exit 1
  fi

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
  mkdir -p "${stage}"
  cp "${manifest_src}" "${stage}/manifest.json"

  if [[ "${is_webapp}" -eq 1 ]]; then
    COPYFILE_DISABLE=1 /usr/bin/tar -czf "${archive}" -C "${stage}" manifest.json
  else
    mkdir -p "${stage}/bin"
    cp "${bin_src}" "${stage}/bin/${bin_name}"
    chmod 0755 "${stage}/bin/${bin_name}"

    # SwiftPM embeds absolute build paths in the debug map. Keep the original
    # symbols locally and strip only the distribution copy before signing.
    if [[ -f "${source_dir}/Package.swift" ]]; then
      /usr/bin/strip -S "${stage}/bin/${bin_name}"
    fi
    if LC_ALL=C /usr/bin/grep -aFq -- "${ROOT}/" "${stage}/bin/${bin_name}"; then
      echo "error: ${slug} contains a local build path" >&2
      exit 1
    fi
    /usr/bin/codesign --force --sign "${SIGN_IDENTITY}" --options runtime "${stage}/bin/${bin_name}"
    /usr/bin/codesign --verify --strict "${stage}/bin/${bin_name}"

    local files=(manifest.json "bin/${bin_name}")
    if [[ -f "${source_dir}/THIRD-PARTY-NOTICES.txt" && ! -L "${source_dir}/THIRD-PARTY-NOTICES.txt" ]]; then
      cp "${source_dir}/THIRD-PARTY-NOTICES.txt" "${stage}/THIRD-PARTY-NOTICES.txt"
      files+=(THIRD-PARTY-NOTICES.txt)
    fi
    COPYFILE_DISABLE=1 /usr/bin/tar -czf "${archive}" -C "${stage}" "${files[@]}"
  fi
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

# Fail closed unless every active target is compatible with its pinned host contract.
contract_slugs=()
for slug in "${TARGET_SLUGS[@]}"; do
  aibro_is_catalog_slug "${slug}" && contract_slugs+=("${slug}")
done
if [[ "${#contract_slugs[@]}" -gt 0 ]]; then
  python3 "${SCRIPT_DIR}/lib/contract_tool.py" check "${contract_slugs[@]}"
fi

for slug in "${TARGET_SLUGS[@]}"; do
  binary="$(build_plugin_binary "${slug}")"
  package_plugin "${slug}" "${binary}"
done

echo ""
echo "Done. registry.json was NOT modified."
echo "To release a plugin and atomically publish it to registry.json, run:"
echo "  scripts/publish-plugin.sh <slug>"
