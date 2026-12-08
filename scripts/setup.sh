#!/usr/bin/env bash
set -euo pipefail

# Install the pinned Go toolchain into .cache/toolchains/ for Go-based plugins (e.g. ai-subscriptions)
# when system Go is not installed on PATH.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "${SCRIPT_DIR}/.." && pwd -P)"

GO_VERSION="1.27.0"
GO_ARCHIVE="go${GO_VERSION}.darwin-arm64.tar.gz"
GO_SHA256="90493b3bbd5e10f91d12153198bf1994fd756399b4fec93b49b0c6e2acdeeb3e"
TOOLCHAIN_ROOT="${ROOT}/.cache/toolchains"
GO_ROOT="${TOOLCHAIN_ROOT}/go${GO_VERSION}"
GO_BIN="${GO_ROOT}/go/bin/go"

mkdir -p "${TOOLCHAIN_ROOT}" "${ROOT}/.cache/go/path" "${ROOT}/.cache/go/mod"

if [[ -x "${GO_BIN}" ]]; then
  echo "setup: pinned Go is ready ($("${GO_BIN}" version))"
  exit 0
fi

if [[ "$(uname -s)" != "Darwin" || "$(uname -m)" != "arm64" ]]; then
  echo "setup: pinned Go bootstrap supports macOS Apple Silicon; install Go ${GO_VERSION}+ on PATH instead" >&2
  exit 1
fi

ARCHIVE_PATH="${TOOLCHAIN_ROOT}/${GO_ARCHIVE}"
if [[ ! -f "${ARCHIVE_PATH}" ]]; then
  echo "setup: downloading ${GO_ARCHIVE}..."
  curl --fail --location --retry 3 --output "${ARCHIVE_PATH}" "https://go.dev/dl/${GO_ARCHIVE}"
fi

ACTUAL_SHA="$(shasum -a 256 "${ARCHIVE_PATH}" | awk '{print $1}')"
if [[ "${ACTUAL_SHA}" != "${GO_SHA256}" ]]; then
  rm -f "${ARCHIVE_PATH}"
  echo "setup: checksum mismatch for ${GO_ARCHIVE} (expected ${GO_SHA256}, got ${ACTUAL_SHA})" >&2
  exit 1
fi

mkdir -p "${GO_ROOT}"
tar -xzf "${ARCHIVE_PATH}" -C "${GO_ROOT}"
echo "setup: installed $("${GO_BIN}" version)"
