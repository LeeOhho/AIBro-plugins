#!/usr/bin/env bash
set -euo pipefail

VERSION="${1:-1.0.0}"
REPO_OWNER="${AIBRO_PLUGINS_OWNER:-ysq3058301557-a11y}"
REPO_NAME="${AIBRO_PLUGINS_REPO:-AIBro-plugins}"
SIGN_IDENTITY="${AIBRO_PLUGIN_SIGN_IDENTITY:--}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd -P)"
DIST="${ROOT}/dist/v${VERSION}"
rm -rf "${DIST}"
mkdir -p "${DIST}"

# Resolve Go binary (honors AIBRO_GO_BIN override or PATH).
GO_BIN="${AIBRO_GO_BIN:-$(command -v go || true)}"
if [[ -z "${GO_BIN}" || ! -x "${GO_BIN}" ]]; then
  echo "error: go binary not found in PATH (or set AIBRO_GO_BIN)" >&2
  exit 1
fi

echo "==> Building codex-quota (Swift arm64 Release)"
(cd "${ROOT}/plugins/codex-quota" && swift build -c release)

echo "==> Building api-quota (Go arm64 Release)"
(
  cd "${ROOT}/plugins/api-quota"
  "${GO_BIN}" test -race ./...
  mkdir -p .build/release
  GOARCH=arm64 GOOS=darwin "${GO_BIN}" build -trimpath -o .build/release/aibro-plugin-api-quota ./cmd/aibro-plugin-api-quota
)

echo "==> Building local-usage (Swift arm64 Release)"
(cd "${ROOT}/plugins/local-usage" && swift build -c release)

package_plugin() {
  local slug="$1"
  local bin_name="$2"
  local bin_src="$3"
  local manifest_src="${ROOT}/plugins/${slug}/manifest.json"
  local stage="${DIST}/stage-${slug}"
  local archive="${DIST}/${slug}-${VERSION}-darwin-arm64.tar.gz"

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

package_plugin "codex-quota" "aibro-plugin-codex-quota" "${ROOT}/plugins/codex-quota/.build/release/aibro-plugin-codex-quota"
package_plugin "api-quota" "aibro-plugin-api-quota" "${ROOT}/plugins/api-quota/.build/release/aibro-plugin-api-quota"
package_plugin "local-usage" "aibro-plugin-local-usage" "${ROOT}/plugins/local-usage/.build/release/aibro-plugin-local-usage"

python3 - "${ROOT}" "${DIST}" "${VERSION}" "${REPO_OWNER}" "${REPO_NAME}" <<'PY'
import datetime, hashlib, json, os, sys

root, dist, version, owner, repo = sys.argv[1:]
slugs = ["codex-quota", "api-quota", "local-usage"]
entries = []
for slug in slugs:
    manifest_path = os.path.join(root, "plugins", slug, "manifest.json")
    with open(manifest_path, "r", encoding="utf-8") as f:
        m = json.load(f)
    archive_name = f"{slug}-{version}-darwin-arm64.tar.gz"
    archive_path = os.path.join(dist, archive_name)
    with open(archive_path, "rb") as f:
        data = f.read()
    sha256 = hashlib.sha256(data).hexdigest()
    entries.append({
        "id": m["id"],
        "name": m["name"],
        "version": version,
        "minHostVersion": m["minHostVersion"],
        "summary": m["summary"],
        "platform": "darwin-arm64",
        "downloadURL": f"https://github.com/{owner}/{repo}/releases/download/v{version}/{archive_name}",
        "sha256": sha256,
        "sizeBytes": len(data),
        "capabilities": m["capabilities"],
        "slots": m["slots"],
        "permissions": m["permissions"],
    })

catalog = {
    "schemaVersion": 1,
    "updatedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "plugins": entries,
}
with open(os.path.join(root, "registry.json"), "w", encoding="utf-8") as f:
    json.dump(catalog, f, ensure_ascii=False, indent=2)
    f.write("\n")
print("Wrote registry.json with", len(entries), "plugins")
PY
