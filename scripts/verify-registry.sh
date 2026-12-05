#!/usr/bin/env bash
set -euo pipefail

# Verify registry.json schema integrity and live GitHub Release asset availability/SHA-256.
#
# Usage:
#   scripts/verify-registry.sh [--offline | --head | --full] [--plugin <slug-or-id>] [--file <path>] [--retries <n>]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
REGISTRY_TOOL="${SCRIPT_DIR}/lib/registry_tool.py"

MODE="head"
REGISTRY_FILE="${ROOT}/registry.json"
PLUGIN_FILTER=""
RETRIES="3"

usage() {
  cat <<'EOF'
Usage:
  scripts/verify-registry.sh [--offline | --head | --full] [--plugin <slug-or-id>] [--file <path>] [--retries <n>]

Modes:
  --offline   Validate registry.json schema, IDs, versions, HTTPS URLs, and 6-segment GitHub paths only
  --head      (Default) Schema check + GitHub Releases API check + live HTTP 200/206 reachability check
  --full      Schema check + full download + exact SHA-256 & byte-size check + tar/manifest/codesign preflight
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --offline)
      MODE="offline"
      shift
      ;;
    --head)
      MODE="head"
      shift
      ;;
    --full)
      MODE="full"
      shift
      ;;
    --plugin)
      if [[ $# -lt 2 ]]; then
        echo "error: --plugin requires a value" >&2
        exit 1
      fi
      PLUGIN_FILTER="$2"
      shift 2
      ;;
    --file)
      if [[ $# -lt 2 ]]; then
        echo "error: --file requires a path" >&2
        exit 1
      fi
      REGISTRY_FILE="$2"
      shift 2
      ;;
    --retries)
      if [[ $# -lt 2 ]]; then
        echo "error: --retries requires an integer" >&2
        exit 1
      fi
      RETRIES="$2"
      shift 2
      ;;
    *)
      echo "error: unknown option '$1'" >&2
      usage >&2
      exit 1
      ;;
  esac
done

ARGS=(verify-registry --registry "${REGISTRY_FILE}" --mode "${MODE}" --retries "${RETRIES}")
if [[ -n "${PLUGIN_FILTER}" ]]; then
  ARGS+=(--plugin "${PLUGIN_FILTER}")
fi

exec python3 "${REGISTRY_TOOL}" "${ARGS[@]}"
