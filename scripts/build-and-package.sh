#!/usr/bin/env bash
set -euo pipefail

# Build, test, sign, package, and locally verify one or more AIBro plugins.
# IMPORTANT: This script NEVER mutates registry.json. Each plugin writes self-contained
# artifacts to its own isolated dist/ directory:
#   dist/<tag>/<slug>-v<version>/<slug>-<version>-darwin-arm64.tar.gz
#   dist/<tag>/<slug>-v<version>/<slug>-<version>-darwin-arm64.tar.gz.sha256
#   dist/<tag>/<slug>-v<version>/entry.json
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
  scripts/build-and-package.sh <slug> [--tag <release-tag>]
  scripts/build-and-package.sh --all [--tag <release-tag>]

Active catalog plugins (plugins/<slug>/manifest.json):
  $(aibro_catalog_slugs | tr '\n' ' ')

Legacy plugins (explicit slug only, source under _archive/, --skip-tests only for these):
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
  if [[ "$1" != v[0-9]* && "$1" != [0-9]* ]] && ! aibro_is_known_slug "${2:-}"; then
    echo "error: unknown plugin slug '$1'" >&2
    exit 64
  fi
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
      [[ -n "$2" ]] || { echo "error: expected a non-empty tag" >&2; exit 64; }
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
  [[ "${#TARGET_SLUGS[@]}" -eq 0 ]] || { echo "error: --all cannot be mixed with slugs" >&2; exit 64; }
  while IFS= read -r slug; do TARGET_SLUGS+=("${slug}"); done < <(aibro_catalog_slugs)
fi

if [[ "${#TARGET_SLUGS[@]}" -eq 0 ]]; then
  echo "error: specify a plugin slug or --all" >&2
  usage >&2
  exit 1
fi

if [[ -n "${CUSTOM_TAG}" && ! "${CUSTOM_TAG}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._+-]*$ ]]; then
  echo "error: invalid release tag" >&2
  exit 1
fi

# Prints the path of the freshly built release binary on stdout; build logs go to stderr.
build_plugin_binary() {
  local slug="$1"
  local bin_name="aibro-plugin-${slug}"
  local plugin_dir cache
  plugin_dir="$(aibro_plugin_source_dir "${slug}")"
  cache="$(aibro_plugin_cache_dir "${slug}")" || return 1

  # This function is called in a command substitution. Bash can clear errexit
  # here, so propagate each failure before returning any cached binary path.
  local legacy_tests=0
  if ! aibro_is_catalog_slug "${slug}" && [[ "${SKIP_TESTS}" == 0 ]]; then legacy_tests=1; fi
  if [[ -f "${plugin_dir}/go.mod" ]]; then
    local go_bin
    go_bin="$(aibro_resolve_go)" || return 1
    aibro_prepare_go_env || return 1
    echo "==> Building ${slug} (Go arm64 Release)" >&2
    cd "${plugin_dir}" || return 1
    export GOCACHE="${cache}/go-build" CGO_ENABLED=1
    if [[ "${legacy_tests}" == 1 ]]; then "${go_bin}" test -race ./... >&2 || return 1; fi
    mkdir -p "${cache}/release" || return 1
    GOARCH=arm64 GOOS=darwin "${go_bin}" build -trimpath -o "${cache}/release/${bin_name}" "./cmd/${bin_name}" >&2 || return 1
    echo "${cache}/release/${bin_name}"
  elif [[ -f "${plugin_dir}/Package.swift" ]]; then
    echo "==> Building ${slug} (Swift arm64 Release)" >&2
    local scratch="${cache}/swift" bin_dir
    if [[ "${legacy_tests}" == 1 && -d "${plugin_dir}/Tests" ]]; then
      AIBRO_TEST_SCRATCH_ROOT="${cache}/test-scratch" \
        swift test --package-path "${plugin_dir}" --scratch-path "${scratch}" >&2 || return 1
    fi
    swift build -c release --package-path "${plugin_dir}" --scratch-path "${scratch}" >&2 || return 1
    bin_dir="$(swift build -c release --package-path "${plugin_dir}" --scratch-path "${scratch}" --show-bin-path)" || return 1
    echo "${bin_dir}/${bin_name}"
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

  local destination="${out_dir}"
  mkdir -p "$(dirname "${destination}")"
  out_dir="$(mktemp -d "${destination}.staging.XXXXXX")"
  pending="${out_dir}"
  local stage="${out_dir}/stage-${slug}"
  local archive="${out_dir}/${slug}-${pkg_version}-darwin-arm64.tar.gz"
  local entry_out="${out_dir}/entry.json"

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
    if aibro_is_catalog_slug "${slug}"; then
      python3 -B "${SCRIPT_DIR}/lib/verify_runtime.py" "${stage}"
    fi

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

  verify_inputs
  rm -rf "${destination}"
  mv "${out_dir}" "${destination}"
  pending=""
  echo "Packaged ${slug} v${pkg_version} -> ${destination}"
}

# The same test runner covers local checks, packaging and release. Keep the
# pre-test fingerprint until the archive is verified, not just until compilation.
quality="${SCRIPT_DIR}/lib/plugin_quality.py"
active=()
for slug in "${TARGET_SLUGS[@]}"; do
  if aibro_is_catalog_slug "${slug}"; then active+=("${slug}"); fi
done
if [[ "${#active[@]}" -gt 0 ]]; then
  if [[ "${SKIP_TESTS}" -eq 1 ]]; then
    echo "error: --skip-tests is forbidden for active plugins" >&2
    exit 64
  fi
  before="$(python3 -B "${quality}" fingerprint "${active[@]}")"
  if [[ "${BUILD_ALL}" -eq 1 ]]; then
    "${SCRIPT_DIR}/test-plugin.sh" --race --all
  else
    "${SCRIPT_DIR}/test-plugin.sh" --race "${active[@]}"
  fi
fi
verify_inputs() {
  if [[ "${#active[@]}" -gt 0 ]]; then
    python3 -B "${quality}" check "${active[@]}" --expected "${before}"
  fi
}
verify_inputs
pending=""
trap 'if [[ -n "${pending}" ]]; then rm -rf "${pending}"; fi' EXIT

for slug in "${TARGET_SLUGS[@]}"; do
  binary="$(build_plugin_binary "${slug}")"
  package_plugin "${slug}" "${binary}"
done

echo ""
echo "Done. registry.json was NOT modified."
echo "To release a plugin and atomically publish it to registry.json, run:"
echo "  scripts/publish-plugin.sh <slug>"
