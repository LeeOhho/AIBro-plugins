#!/usr/bin/env bash
set -euo pipefail

RELEASE_TAG="${1:-1.2.0}"
ONLY_SLUG="${2:-}"
REPO_OWNER="${AIBRO_PLUGINS_OWNER:-LeeOhho}"
REPO_NAME="${AIBRO_PLUGINS_REPO:-AIBro-plugins}"
SIGN_IDENTITY="${AIBRO_PLUGIN_SIGN_IDENTITY:--}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
DIST="${ROOT}/dist/v${RELEASE_TAG}"
rm -rf "${DIST}"
mkdir -p "${DIST}"

should_build() {
  [[ -z "${ONLY_SLUG}" || "${ONLY_SLUG}" == "$1" ]]
}

should_build_legacy() {
  [[ -n "${ONLY_SLUG}" && "${ONLY_SLUG}" == "$1" ]]
}

resolve_go_bin() {
  local candidate="${AIBRO_GO_BIN:-$(command -v go || true)}"
  if [[ -z "${candidate}" || ! -x "${candidate}" ]]; then
    for fallback in "${ROOT}/../AIBro/.aibro-local/toolchains/"*/go/bin/go; do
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

if should_build "ai-subscriptions"; then
  GO_BIN="$(resolve_go_bin)"
  echo "==> Building ai-subscriptions (Go arm64 Release + macOS Security.framework)"
  (
    cd "${ROOT}/plugins/ai-subscriptions"
    CGO_ENABLED=1 "${GO_BIN}" test -race ./...
    mkdir -p .build/release
    CGO_ENABLED=1 GOARCH=arm64 GOOS=darwin "${GO_BIN}" build -trimpath -o .build/release/aibro-plugin-ai-subscriptions ./cmd/aibro-plugin-ai-subscriptions
  )
fi

if should_build_legacy "codex-quota"; then
  echo "==> Building legacy codex-quota (Swift arm64 Release)"
  (cd "${ROOT}/plugins/codex-quota" && swift build -c release)
fi

if should_build_legacy "api-quota"; then
  GO_BIN="$(resolve_go_bin)"
  echo "==> Building legacy api-quota (Go arm64 Release)"
  (
    cd "${ROOT}/plugins/api-quota"
    "${GO_BIN}" test -race ./...
    mkdir -p .build/release
    GOARCH=arm64 GOOS=darwin "${GO_BIN}" build -trimpath -o .build/release/aibro-plugin-api-quota ./cmd/aibro-plugin-api-quota
  )
fi

if should_build "local-usage"; then
  echo "==> Building local-usage (Swift arm64 Release)"
  (cd "${ROOT}/plugins/local-usage" && swift build -c release)
fi

if should_build "mac-monitor"; then
  echo "==> Building mac-monitor (Swift arm64 Release)"
  (cd "${ROOT}/plugins/mac-monitor" && swift build -c release)
fi

package_plugin() {
  local slug="$1"
  local bin_name="$2"
  local bin_src="$3"
  local manifest_src="${ROOT}/plugins/${slug}/manifest.json"
  local pkg_version
  pkg_version="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "${manifest_src}")"
  local stage="${DIST}/stage-${slug}"
  local archive="${DIST}/${slug}-${pkg_version}-darwin-arm64.tar.gz"

  rm -rf "${stage}"
  mkdir -p "${stage}/bin"
  cp "${manifest_src}" "${stage}/manifest.json"
  cp "${bin_src}" "${stage}/bin/${bin_name}"
  chmod 0755 "${stage}/bin/${bin_name}"
  /usr/bin/codesign --force --sign "${SIGN_IDENTITY}" --options runtime "${stage}/bin/${bin_name}"

  COPYFILE_DISABLE=1 /usr/bin/tar -czf "${archive}" -C "${stage}" manifest.json "bin/${bin_name}"
  rm -rf "${stage}"
  echo "Packaged ${archive}"
}

should_build "ai-subscriptions" && package_plugin "ai-subscriptions" "aibro-plugin-ai-subscriptions" "${ROOT}/plugins/ai-subscriptions/.build/release/aibro-plugin-ai-subscriptions"
should_build_legacy "codex-quota" && package_plugin "codex-quota" "aibro-plugin-codex-quota" "${ROOT}/plugins/codex-quota/.build/release/aibro-plugin-codex-quota"
should_build_legacy "api-quota" && package_plugin "api-quota" "aibro-plugin-api-quota" "${ROOT}/plugins/api-quota/.build/release/aibro-plugin-api-quota"
should_build "local-usage" && package_plugin "local-usage" "aibro-plugin-local-usage" "${ROOT}/plugins/local-usage/.build/release/aibro-plugin-local-usage"
should_build "mac-monitor" && package_plugin "mac-monitor" "aibro-plugin-mac-monitor" "${ROOT}/plugins/mac-monitor/.build/release/aibro-plugin-mac-monitor"

python3 - "${ROOT}" "${DIST}" "${RELEASE_TAG}" "${REPO_OWNER}" "${REPO_NAME}" "${ONLY_SLUG}" <<'PY'
import datetime, hashlib, json, os, sys

root, dist, release_tag, owner, repo, only_slug = sys.argv[1:]
registry_path = os.path.join(root, "registry.json")
existing_by_id = {}
if os.path.exists(registry_path):
    with open(registry_path, "r", encoding="utf-8") as f:
        for item in json.load(f).get("plugins", []):
            existing_by_id[item["id"]] = item

# Store catalog promotes the merged AI Subscriptions plugin (retiring standalone codex-quota / api-quota from new discovery).
slugs = ["ai-subscriptions", "local-usage", "mac-monitor"]
entries = []
for slug in slugs:
    manifest_path = os.path.join(root, "plugins", slug, "manifest.json")
    with open(manifest_path, "r", encoding="utf-8") as f:
        m = json.load(f)
    pkg_version = m["version"]
    archive_name = f"{slug}-{pkg_version}-darwin-arm64.tar.gz"
    archive_path = os.path.join(dist, archive_name)
    if only_slug and slug != only_slug:
        if m["id"] in existing_by_id:
            entries.append(existing_by_id[m["id"]])
            continue
        raise SystemExit(f"Missing existing registry entry for {m['id']}")
    with open(archive_path, "rb") as f:
        data = f.read()
    sha256 = hashlib.sha256(data).hexdigest()
    entry = {
        "id": m["id"],
        "name": m["name"],
    }
    if m.get("nameEn"):
        entry["nameEn"] = m["nameEn"]
    entry.update({
        "version": pkg_version,
        "minHostVersion": m["minHostVersion"],
        "summary": m["summary"],
    })
    if m.get("summaryEn"):
        entry["summaryEn"] = m["summaryEn"]
    if m.get("icon"):
        entry["icon"] = m["icon"]
    if m.get("replaces"):
        entry["replaces"] = m["replaces"]
    entry.update({
        "platform": "darwin-arm64",
        "downloadURL": f"https://github.com/{owner}/{repo}/releases/download/v{release_tag}/{archive_name}",
        "sha256": sha256,
        "sizeBytes": len(data),
        "capabilities": m["capabilities"],
        "slots": m["slots"],
        "permissions": m["permissions"],
    })
    entries.append(entry)

catalog = {
    "schemaVersion": 1,
    "updatedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "plugins": entries,
}
with open(registry_path, "w", encoding="utf-8") as f:
    json.dump(catalog, f, ensure_ascii=False, indent=2)
    f.write("\n")
print("Wrote registry.json with", len(entries), "plugins")
PY
