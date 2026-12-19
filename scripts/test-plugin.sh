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
  scripts/test-plugin.sh [--race] <slug> [<slug>...]
  scripts/test-plugin.sh [--race] --all

Caches go to $AIBRO_PLUGIN_CACHE_ROOT/<slug>/ (default: .cache/<slug>/).
EOF
}

quality="${SCRIPT_DIR}/lib/plugin_quality.py"
race=0
if [[ "${1:-}" == --race ]]; then race=1; shift; fi
slugs=()
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  "") usage >&2; exit 64 ;;
  --all)
    [[ $# -eq 1 ]] || { usage >&2; exit 64; }
    while IFS= read -r slug; do slugs+=("${slug}"); done < <(aibro_catalog_slugs)
    [[ "${#slugs[@]}" -gt 0 ]] || { echo "error: no active plugins" >&2; exit 1; }
    python3 -B "${quality}" catalog "${slugs[@]}"
    ;;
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

review=""
if [[ "$1" == --all && -n "${AIBRO_REVIEW_DIR:-}" ]]; then
  review="$AIBRO_REVIEW_DIR"
  python3 -B "${SCRIPT_DIR}/lib/review_fixtures.py" "$review"
fi
before="$(python3 -B "${quality}" fingerprint "${slugs[@]}")"
if [[ "$1" == --all || "${race}" == 1 ]]; then
  python3 -B "${SCRIPT_DIR}/tests/test_quality.py"
fi

test_plugin() {
  local slug="$1" source_dir cache go_bin
  source_dir="$(aibro_plugin_source_dir "${slug}")" || return 1
  cache="$(aibro_plugin_cache_dir "${slug}")" || return 1
  local args=("${slug}" --cache "${cache}")
  if [[ -f "${source_dir}/go.mod" ]]; then
    go_bin="$(aibro_resolve_go)" || return 1
    aibro_prepare_go_env || return 1
    args+=(--go "${go_bin}")
    if [[ "${race}" == 1 ]]; then args+=(--race); fi
  fi
  python3 -B "${SCRIPT_DIR}/lib/plugin_tests.py" "${args[@]}"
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
python3 -B "${quality}" check "${slugs[@]}" --expected "${before}"
if [[ -n "$review" ]]; then
  python3 -B "${SCRIPT_DIR}/lib/review_fixtures.py" "$review" "${slugs[@]}" --expected "$before"
fi
echo "plugins: ${#slugs[@]}/${#slugs[@]} passed"
