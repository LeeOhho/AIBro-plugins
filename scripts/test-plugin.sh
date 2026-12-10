#!/usr/bin/env bash
set -euo pipefail

# Contract check + unit tests for one, several or all active plugins. Every requested plugin
# is tested even when an earlier one fails; the exit status reports whether all passed.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
# shellcheck source=lib/plugins.sh
source "${SCRIPT_DIR}/lib/plugins.sh"

usage() {
  cat <<'EOF'
Usage:
  scripts/test-plugin.sh <slug> [<slug>...]
  scripts/test-plugin.sh --all

Caches go to $AIBRO_PLUGIN_CACHE_ROOT/<slug>/ (default: .cache/<slug>/).
EOF
}

slugs=()
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  "") usage >&2; exit 64 ;;
  --all) while IFS= read -r slug; do slugs+=("${slug}"); done < <(aibro_catalog_slugs) ;;
  *)
    for slug in "$@"; do
      if ! aibro_is_catalog_slug "${slug}"; then
        echo "error: unknown plugin '${slug}'; available: $(aibro_catalog_slugs | tr '\n' ' ')" >&2
        exit 64
      fi
      slugs+=("${slug}")
    done
    ;;
esac

python3 "${SCRIPT_DIR}/lib/contract_tool.py" check "${slugs[@]}"

test_plugin() {
  local slug="$1" source_dir cache
  source_dir="$(aibro_plugin_source_dir "${slug}")"
  cache="$(aibro_plugin_cache_dir "${slug}")"
  if [[ -f "${source_dir}/go.mod" ]]; then
    local go_bin
    go_bin="$(aibro_resolve_go)"
    aibro_prepare_go_env
    (cd "${source_dir}" && GOCACHE="${cache}/go-build" CGO_ENABLED=1 "${go_bin}" test ./...)
  elif [[ -f "${source_dir}/Package.swift" ]]; then
    if [[ -d "${source_dir}/Tests" ]]; then
      # Test scratch data stays in the isolated cache: /var is a symlink and UsageEngine rejects
      # symlinked path components, and the plugin sources must not accumulate build artifacts.
      AIBRO_TEST_SCRATCH_ROOT="${cache}/test-scratch" \
        swift test --package-path "${source_dir}" --scratch-path "${cache}/swift" || return $?
      if [[ "${slug}" == "attendance" ]]; then
        # Verify the optional system reader as an ordinary plugin executable. The SwiftPM
        # runner also tests the public fallback under its own additional restrictions.
        local test_bin_dir
        test_bin_dir="$(swift build --package-path "${source_dir}" --scratch-path "${cache}/swift" --show-bin-path)" || return $?
        "${test_bin_dir}/AttendanceArchiveTestProbe" || return $?
      fi
    else
      swift build --package-path "${source_dir}" --scratch-path "${cache}/swift"
    fi
  elif python3 -c 'import json,sys; m=json.load(open(sys.argv[1], encoding="utf-8")); sys.exit(0 if (m.get("runtime") or {}).get("kind") == "webApp" else 1)' "${source_dir}/manifest.json"; then
    python3 -c 'import json,sys; sys.path.insert(0, sys.argv[1]); import registry_tool; registry_tool.validate_manifest(json.load(open(sys.argv[2], encoding="utf-8"))); print("webApp manifest validated:", sys.argv[2])' "${SCRIPT_DIR}/lib" "${source_dir}/manifest.json"
  else
    echo "error: ${slug} has neither go.mod, Package.swift, nor runtime.kind == webApp" >&2
    return 1
  fi
}

failed=()
for slug in "${slugs[@]}"; do
  echo "==> plugin ${slug}"
  test_plugin "${slug}" || failed+=("${slug}")
done

echo ""
if [[ "${#failed[@]}" -gt 0 ]]; then
  echo "plugins: ${#failed[@]}/${#slugs[@]} failed: ${failed[*]}" >&2
  exit 1
fi
echo "plugins: ${#slugs[@]}/${#slugs[@]} passed"
