# Shared helpers for the standalone AI Bro plugins repository. Sourced by build, test, setup,
# and publish scripts so the catalog, source layout, cache, and Go toolchain resolution are
# defined once with zero dependency on the AIBro host repository.
#
# Callers must set ROOT to the repository root before sourcing.

# Active plugins are discovered from plugins/<slug>/manifest.json; retired ones from _archive/.
aibro_catalog_slugs() {
  local manifest
  for manifest in "${ROOT}"/plugins/*/manifest.json; do
    [[ -f "${manifest}" ]] && basename "$(dirname "${manifest}")"
  done
}

aibro_archive_slugs() {
  local manifest
  for manifest in "${ROOT}"/_archive/*/manifest.json; do
    [[ -f "${manifest}" ]] && basename "$(dirname "${manifest}")"
  done
}

aibro_is_catalog_slug() {
  [[ "${1:-}" =~ ^[a-z0-9][a-z0-9-]*$ && ! -L "${ROOT}/plugins/$1" && -f "${ROOT}/plugins/$1/manifest.json" ]]
}

aibro_is_known_slug() {
  aibro_is_catalog_slug "$1" || [[ "${1:-}" =~ ^[a-z0-9][a-z0-9-]*$ && ! -L "${ROOT}/_archive/$1" && -f "${ROOT}/_archive/$1/manifest.json" ]]
}

aibro_plugin_source_dir() {
  if aibro_is_catalog_slug "$1"; then
    echo "${ROOT}/plugins/$1"
  else
    echo "${ROOT}/_archive/$1"
  fi
}

# Build caches live outside the plugin sources under .cache/<slug>/ (or $AIBRO_PLUGIN_CACHE_ROOT).
# The path is resolved through symlinks because UsageEngine rejects symlinked path components
# and a clone under /tmp or /var would otherwise hand tests an unusable scratch root.
aibro_plugin_cache_dir() {
  local root="${AIBRO_PLUGIN_CACHE_ROOT:-${ROOT}/.cache}"
  mkdir -p "${root}/$1"
  local resolved
  resolved="$(cd "${root}/$1" && pwd -P)"
  echo "${resolved}"
}

aibro_resolve_go() {
  local candidate="${AIBRO_GO_BIN:-$(command -v go || true)}"
  if [[ -z "${candidate}" || ! -x "${candidate}" ]]; then
    local fallback
    for fallback in "${ROOT}/.cache/toolchains/"go*/go/bin/go; do
      if [[ -x "${fallback}" ]]; then
        candidate="${fallback}"
        break
      fi
    done
  fi
  if [[ -z "${candidate}" || ! -x "${candidate}" ]]; then
    echo "error: go binary not found in PATH; install Go or run scripts/setup.sh (or set AIBRO_GO_BIN)" >&2
    return 1
  fi
  echo "${candidate}"
}

aibro_prepare_go_env() {
  local go_cache_root="${AIBRO_PLUGIN_CACHE_ROOT:-${ROOT}/.cache}/go"
  mkdir -p "${go_cache_root}/path" "${go_cache_root}/mod"
  export GOTOOLCHAIN="${GOTOOLCHAIN:-local}"
  export GOFLAGS="${GOFLAGS:--modcacherw}"
  export GOPATH="${GOPATH:-${go_cache_root}/path}"
  export GOMODCACHE="${GOMODCACHE:-${go_cache_root}/mod}"
}
