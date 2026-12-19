#!/usr/bin/env bash
set -euo pipefail

# Atomic, race-free official plugin release publisher for AIBro-plugins.
#
# Strict publish order:
#   1. Guardrails: verify clean committed plugin source, immutability of <slug>-v<version> tag/release
#   2. Test, build, codesign, package & host-compatible tar/manifest preflight (isolated dist/<tag>/)
#   3. Create immutable Git tag (<slug>-v<version>) & upload GitHub Release asset
#   4. Mandatory online verification: re-download live GitHub Release asset, verify HTTP 200 + SHA-256 + size + tar + codesign
#   5. Atomic isolated git-worktree merge of ONLY this plugin's entry into origin/main's registry.json & push (with rebase-free retry)
#
#   6. Read the exact merged plugin entry from the anonymous client-facing index before success
#
# registry.json is NEVER touched before the live GitHub Release asset passes full SHA-256 verification.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
REGISTRY_TOOL="${SCRIPT_DIR}/lib/registry_tool.py"
# shellcheck source=lib/plugins.sh
source "${SCRIPT_DIR}/lib/plugins.sh"

REPO_OWNER="${AIBRO_PLUGINS_OWNER:-LeeOhho}"
REPO_NAME="${AIBRO_PLUGINS_REPO:-AIBro-plugins}"

usage() {
  cat <<EOF
Usage:
  scripts/publish-plugin.sh <slug> [options]

Active catalog plugins (plugins/<slug>/manifest.json):
  $(aibro_catalog_slugs | tr '\n' ' ')

Options:
  --tag <release-tag>     Override default tag (<slug>-v<version>); must not contain '/'
  --notes <text>          Release notes text for GitHub Release
  --notes-file <path>     Path to a Markdown/text file for GitHub Release notes
  --sync-registry-only    Recovery mode: verify an already-live GitHub Release asset and sync registry.json only
  --dry-run               Build, verify locally, and preview registry.json merge without touching GitHub or registry.json
  -h, --help              Show this help message
EOF
}

SLUG=""
CUSTOM_TAG=""
NOTES_TEXT=""
NOTES_FILE=""
SYNC_REGISTRY_ONLY=0
DRY_RUN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --tag)
      if [[ $# -lt 2 ]]; then
        echo "error: --tag requires a value" >&2
        exit 1
      fi
      CUSTOM_TAG="$2"
      shift 2
      ;;
    --notes)
      if [[ $# -lt 2 ]]; then
        echo "error: --notes requires a value" >&2
        exit 1
      fi
      NOTES_TEXT="$2"
      shift 2
      ;;
    --notes-file)
      if [[ $# -lt 2 ]]; then
        echo "error: --notes-file requires a path" >&2
        exit 1
      fi
      NOTES_FILE="$2"
      shift 2
      ;;
    --sync-registry-only)
      SYNC_REGISTRY_ONLY=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    -*)
      echo "error: unknown option '$1'" >&2
      usage >&2
      exit 1
      ;;
    *)
      if [[ -z "${SLUG}" ]]; then
        SLUG="$1"
        shift
      else
        echo "error: unexpected argument '$1'" >&2
        usage >&2
        exit 1
      fi
      ;;
  esac
done

if [[ -z "${SLUG}" ]]; then
  echo "error: plugin slug is required" >&2
  usage >&2
  exit 1
fi

if ! aibro_is_catalog_slug "${SLUG}"; then
  echo "error: '${SLUG}' is not an active official catalog plugin (expected one of: $(aibro_catalog_slugs | tr '\n' ' '))" >&2
  exit 1
fi

if [[ -n "${NOTES_TEXT}" && -n "${NOTES_FILE}" ]]; then
  echo "error: --notes and --notes-file are mutually exclusive" >&2
  exit 1
fi

if [[ -n "${NOTES_FILE}" && ! -f "${NOTES_FILE}" ]]; then
  echo "error: --notes-file does not exist: ${NOTES_FILE}" >&2
  exit 1
fi

for required_cmd in git python3 curl; do
  if ! command -v "${required_cmd}" >/dev/null 2>&1; then
    echo "error: required tool not found in PATH: ${required_cmd}" >&2
    exit 1
  fi
done

if [[ "${DRY_RUN}" -eq 0 ]]; then
  if ! command -v gh >/dev/null 2>&1; then
    echo "error: GitHub CLI (gh) is required to publish releases" >&2
    exit 1
  fi
  if ! gh auth status >/dev/null 2>&1; then
    echo "error: gh CLI is not authenticated (run 'gh auth login')" >&2
    exit 1
  fi
fi

MANIFEST_PATH="${ROOT}/plugins/${SLUG}/manifest.json"
if [[ ! -f "${MANIFEST_PATH}" ]]; then
  echo "error: manifest not found: ${MANIFEST_PATH}" >&2
  exit 1
fi

read_manifest_field() {
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1], encoding="utf-8")); print(d.get(sys.argv[2], ""))' "${MANIFEST_PATH}" "$1"
}

PLUGIN_ID="$(read_manifest_field id)"
PLUGIN_NAME="$(read_manifest_field name)"
PKG_VERSION="$(read_manifest_field version)"
MIN_HOST_VERSION="$(read_manifest_field minHostVersion)"

RELEASE_TAG="${CUSTOM_TAG:-${SLUG}-v${PKG_VERSION}}"
if [[ ! "${RELEASE_TAG}" =~ ^[a-zA-Z0-9][a-zA-Z0-9._+-]*$ ]]; then
  echo "error: invalid release tag" >&2
  exit 1
fi

if [[ "${RELEASE_TAG}" == "${SLUG}-v${PKG_VERSION}" ]]; then
  OUT_DIR="${ROOT}/dist/${RELEASE_TAG}"
else
  OUT_DIR="${ROOT}/dist/${RELEASE_TAG}/${SLUG}-v${PKG_VERSION}"
fi
ARCHIVE_NAME="${SLUG}-${PKG_VERSION}-darwin-arm64.tar.gz"
ARCHIVE_PATH="${OUT_DIR}/${ARCHIVE_NAME}"
SHA_PATH="${ARCHIVE_PATH}.sha256"
ENTRY_JSON="${OUT_DIR}/entry.json"

WORKTREE_DIR=""
NOTES_TMP=""

cleanup() {
  if [[ -n "${WORKTREE_DIR}" && -d "${WORKTREE_DIR}" ]]; then
    git -C "${ROOT}" worktree remove --force "${WORKTREE_DIR}" >/dev/null 2>&1 || rm -rf "${WORKTREE_DIR}"
    git -C "${ROOT}" worktree prune >/dev/null 2>&1 || true
  fi
  if [[ -n "${NOTES_TMP}" && -f "${NOTES_TMP}" ]]; then
    rm -f "${NOTES_TMP}"
  fi
}
trap cleanup EXIT

echo "==> Preparing release: ${SLUG} (${PLUGIN_ID}) v${PKG_VERSION} -> tag ${RELEASE_TAG}"

# Bind the tested plugin, build scripts and pinned contract to the tag together.
inputs=("plugins/${SLUG}" scripts contracts AGENTS.md)
DIRTY_PLUGIN="$(git -C "${ROOT}" status --porcelain -- "${inputs[@]}")"
if [[ -n "${DIRTY_PLUGIN}" ]]; then
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    echo "[warn] release inputs have uncommitted changes (would block real publish):" >&2
    echo "${DIRTY_PLUGIN}" >&2
  else
    echo "error: release inputs have uncommitted changes; commit and push plugin source before publishing:" >&2
    echo "${DIRTY_PLUGIN}" >&2
    exit 1
  fi
fi

# Guardrail 2: ensure registry.json itself is not dirty in working tree
if ! git -C "${ROOT}" diff --quiet -- registry.json || ! git -C "${ROOT}" diff --cached --quiet -- registry.json; then
  if [[ "${DRY_RUN}" -eq 1 ]]; then
    echo "[warn] registry.json has uncommitted working-tree changes (would block real publish)" >&2
  else
    echo "error: registry.json has uncommitted local modifications; revert or resolve them before publishing." >&2
    exit 1
  fi
fi

# Guardrail 3: sync remote refs & verify HEAD / immutability
if [[ "${DRY_RUN}" -eq 0 ]]; then
  echo "==> Fetching origin/main and tags"
  git -C "${ROOT}" fetch origin main --tags

  if [[ "${SYNC_REGISTRY_ONLY}" -eq 0 ]]; then
    # Ensure local HEAD is already pushed to origin/main so the tag never points to an unpushed local commit
    HEAD_SHA="$(git -C "${ROOT}" rev-parse HEAD)"
    if ! git -C "${ROOT}" merge-base --is-ancestor "${HEAD_SHA}" origin/main; then
      echo "error: local HEAD (${HEAD_SHA:0:8}) is not on origin/main yet." >&2
      echo "Push your plugin source commit first (e.g. git pull --rebase origin main && git push origin main), then re-run:" >&2
      echo "  scripts/publish-plugin.sh ${SLUG}" >&2
      exit 1
    fi

    # Changes to other plugins alone must not prevent a release.
    if ! git -C "${ROOT}" diff --quiet "${HEAD_SHA}" origin/main -- "${inputs[@]}"; then
      echo "error: origin/main contains newer release inputs than your local HEAD (${HEAD_SHA:0:8})." >&2
      echo "Pull the latest changes for this plugin and the shared build tools before publishing." >&2
      exit 1
    fi

    # Immutability check: never overwrite an existing tag or GitHub Release
    TAG_EXISTS=0
    if git -C "${ROOT}" rev-parse -q --verify "refs/tags/${RELEASE_TAG}" >/dev/null 2>&1; then
      TAG_EXISTS=1
    fi
    if git -C "${ROOT}" ls-remote --exit-code --tags origin "refs/tags/${RELEASE_TAG}" >/dev/null 2>&1; then
      TAG_EXISTS=1
    fi
    if gh release view "${RELEASE_TAG}" --repo "${REPO_OWNER}/${REPO_NAME}" >/dev/null 2>&1; then
      TAG_EXISTS=1
    fi
    if [[ "${TAG_EXISTS}" -eq 1 ]]; then
      echo "error: tag or GitHub Release '${RELEASE_TAG}' already exists (releases are immutable)." >&2
      echo "  - For a new release: bump 'version' in plugins/${SLUG}/manifest.json, commit & push, then re-run." >&2
      echo "  - To recover an already-uploaded release whose registry.json update failed: pass --sync-registry-only." >&2
      exit 1
    fi
  fi
fi

# Step 2: Build & package OR sync from existing live release
if [[ "${SYNC_REGISTRY_ONLY}" -eq 1 ]]; then
  echo "==> Syncing verified entry metadata from live GitHub Release '${RELEASE_TAG}'"
  mkdir -p "${OUT_DIR}"
  python3 "${REGISTRY_TOOL}" sync-entry-from-live \
    --slug "${SLUG}" \
    --manifest "${MANIFEST_PATH}" \
    --tag "${RELEASE_TAG}" \
    --owner "${REPO_OWNER}" \
    --repo "${REPO_NAME}" \
    --existing-registry "${ROOT}/registry.json" \
    --output "${ENTRY_JSON}" \
    --retries 5
else
  echo "==> Running tests, Release build, codesign, packaging, and local archive preflight"
  "${SCRIPT_DIR}/build-and-package.sh" "${SLUG}" --tag "${RELEASE_TAG}"

  if [[ ! -f "${ARCHIVE_PATH}" || ! -f "${ENTRY_JSON}" ]]; then
    echo "error: expected build artifacts missing in ${OUT_DIR}" >&2
    exit 1
  fi
fi

if [[ "${DRY_RUN}" -eq 1 ]]; then
  echo ""
  echo "==> Dry-run preview (no GitHub Release created, no tags pushed, registry.json untouched)"
  python3 "${REGISTRY_TOOL}" merge-entry \
    --registry "${ROOT}/registry.json" \
    --entry "${ENTRY_JSON}" \
    --dry-run
  echo ""
  echo "Staged artifacts:"
  echo "  archive: ${ARCHIVE_PATH}"
  echo "  entry:   ${ENTRY_JSON}"
  exit 0
fi

# Step 3 & 4: Create immutable Git tag + GitHub Release + mandatory online live verification
if [[ "${SYNC_REGISTRY_ONLY}" -eq 0 ]]; then
  SHA_VALUE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["sha256"])' "${ENTRY_JSON}")"
  SIZE_VALUE="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1], encoding="utf-8"))["sizeBytes"])' "${ENTRY_JSON}")"

  if [[ "$(git -C "${ROOT}" rev-parse HEAD)" != "${HEAD_SHA}" ]] ||
      [[ -n "$(git -C "${ROOT}" status --porcelain -- "${inputs[@]}" registry.json)" ]]; then
    echo "error: release inputs changed after preflight" >&2
    exit 1
  fi
  echo "==> Creating and pushing immutable Git tag ${RELEASE_TAG}"
  git -C "${ROOT}" tag -a "${RELEASE_TAG}" -m "Release ${SLUG} v${PKG_VERSION}" "${HEAD_SHA}"
  git -C "${ROOT}" push origin "refs/tags/${RELEASE_TAG}"

  NOTES_TMP="$(mktemp "${TMPDIR:-/tmp}/aibro-release-notes.XXXXXX")"
  if [[ -n "${NOTES_FILE}" ]]; then
    cp "${NOTES_FILE}" "${NOTES_TMP}"
  elif [[ -n "${NOTES_TEXT}" ]]; then
    printf '%s\n' "${NOTES_TEXT}" > "${NOTES_TMP}"
  else
    cat > "${NOTES_TMP}" <<EOF
Official AIBro plugin release for **${PLUGIN_NAME}** (\`${PLUGIN_ID}\` v${PKG_VERSION}).

- Plugin ID: \`${PLUGIN_ID}\`
- Version: \`${PKG_VERSION}\`
- Min Host Version: \`${MIN_HOST_VERSION}\`
- Platform: \`darwin-arm64\`
- Archive: \`${ARCHIVE_NAME}\` (${SIZE_VALUE} bytes)
- SHA-256: \`${SHA_VALUE}\`
EOF
  fi

  echo "==> Publishing GitHub Release ${RELEASE_TAG} on ${REPO_OWNER}/${REPO_NAME}"
  gh release create "${RELEASE_TAG}" "${ARCHIVE_PATH}" "${SHA_PATH}" \
    --repo "${REPO_OWNER}/${REPO_NAME}" \
    --title "${PLUGIN_NAME} (${SLUG}) v${PKG_VERSION}" \
    --notes-file "${NOTES_TMP}"

  echo "==> Verifying live GitHub Release asset (HTTP 200 + exact SHA-256 + tar + codesign)"
  python3 "${REGISTRY_TOOL}" verify-live-entry --entry "${ENTRY_JSON}" --retries 6
fi

# Step 5: Atomic, concurrent-safe update of registry.json via isolated git worktree
echo "==> Atomically merging ${PLUGIN_ID} v${PKG_VERSION} into origin/main registry.json"
WORKTREE_DIR="${ROOT}/dist/.publish-worktree-$$"
MAX_PUSH_ATTEMPTS=5
PUSHED=0

for attempt in $(seq 1 "${MAX_PUSH_ATTEMPTS}"); do
  git -C "${ROOT}" fetch origin main
  if [[ -d "${WORKTREE_DIR}" ]]; then
    git -C "${ROOT}" worktree remove --force "${WORKTREE_DIR}" >/dev/null 2>&1 || rm -rf "${WORKTREE_DIR}"
  fi
  git -C "${ROOT}" worktree add --detach "${WORKTREE_DIR}" origin/main >/dev/null

  python3 "${REGISTRY_TOOL}" merge-entry \
    --registry "${WORKTREE_DIR}/registry.json" \
    --entry "${ENTRY_JSON}"

  # Validate entire merged catalog offline + verify the updated plugin's live URL
  python3 "${REGISTRY_TOOL}" verify-registry \
    --registry "${WORKTREE_DIR}/registry.json" \
    --mode offline
  python3 "${REGISTRY_TOOL}" verify-registry \
    --registry "${WORKTREE_DIR}/registry.json" \
    --plugin "${SLUG}" \
    --mode head \
    --retries 3

  if git -C "${WORKTREE_DIR}" diff --quiet -- registry.json; then
    echo "registry.json on origin/main already matches ${PLUGIN_ID} v${PKG_VERSION}; nothing to push."
    PUSHED=1
    break
  fi

  git -C "${WORKTREE_DIR}" add registry.json
  git -C "${WORKTREE_DIR}" commit -m "chore(registry): publish ${SLUG} v${PKG_VERSION} (${RELEASE_TAG})" >/dev/null

  if git -C "${WORKTREE_DIR}" push origin HEAD:refs/heads/main; then
    PUSHED=1
    break
  fi

  echo "[retry ${attempt}/${MAX_PUSH_ATTEMPTS}] Concurrent push to origin/main detected; re-fetching and re-merging only ${SLUG}..." >&2
  sleep 2
done

if [[ "${PUSHED}" -ne 1 ]]; then
  echo "error: failed to push registry.json update after ${MAX_PUSH_ATTEMPTS} attempts." >&2
  echo "The GitHub Release '${RELEASE_TAG}' is already live; re-run with --sync-registry-only to finish syncing registry.json." >&2
  exit 1
fi

# Read through the uncredentialed client path even on an already-merged recovery.
python3 -B "${REGISTRY_TOOL}" verify-public-entry \
  --registry "${WORKTREE_DIR}/registry.json" --id "${PLUGIN_ID}" \
  --owner "${REPO_OWNER}" --repo "${REPO_NAME}"

# Clean up worktree immediately before optional local fast-forward
git -C "${ROOT}" worktree remove --force "${WORKTREE_DIR}" >/dev/null 2>&1 || true
WORKTREE_DIR=""

# Fast-forward local main ONLY if on main and working tree has no dirty tracked files
CURRENT_BRANCH="$(git -C "${ROOT}" rev-parse --abbrev-ref HEAD)"
if [[ "${CURRENT_BRANCH}" == "main" ]] \
  && git -C "${ROOT}" diff --quiet \
  && git -C "${ROOT}" diff --cached --quiet; then
  git -C "${ROOT}" fetch origin main >/dev/null 2>&1 || true
  git -C "${ROOT}" merge --ff-only origin/main >/dev/null 2>&1 || true
else
  echo "Note: origin/main was updated cleanly; local checkout was left untouched because it has other changes or is not on main."
fi

echo ""
echo "Published ${PLUGIN_ID} v${PKG_VERSION} (${RELEASE_TAG}) successfully!"
