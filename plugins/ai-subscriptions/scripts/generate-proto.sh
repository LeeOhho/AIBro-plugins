#!/bin/bash
# Regenerates gen/aibro/gateway/v1/aibro_gateway.pb.go from proto/aibro_gateway.proto.
# Needs protoc 34.1 and protoc-gen-go v1.36.12 (AIBRO_PROTOC / AIBRO_PROTOC_GEN_GO, or on PATH).
set -euo pipefail
plugin_dir="$(cd "$(dirname "$0")/.." && pwd)"
protoc_bin="${AIBRO_PROTOC:-$(command -v protoc || true)}"
gen_go_bin="${AIBRO_PROTOC_GEN_GO:-$(command -v protoc-gen-go || true)}"
[[ -x "${protoc_bin}" ]] || { echo "generate-proto: protoc not found (set AIBRO_PROTOC)" >&2; exit 1; }
[[ -x "${gen_go_bin}" ]] || { echo "generate-proto: protoc-gen-go not found (set AIBRO_PROTOC_GEN_GO)" >&2; exit 1; }
temporary="$(mktemp -d)"
trap 'rm -rf "${temporary}"' EXIT
# The proto keeps its historical go_package; paths=import output is copied into this module's gen/ tree.
"${protoc_bin}" --proto_path="${plugin_dir}" --plugin=protoc-gen-go="${gen_go_bin}" \
  --go_out="${temporary}" --go_opt=paths=import proto/aibro_gateway.proto
mkdir -p "${plugin_dir}/gen/aibro/gateway/v1"
cp "${temporary}/aibro.local/gateway/gen/aibro/gateway/v1/aibro_gateway.pb.go" \
  "${plugin_dir}/gen/aibro/gateway/v1/aibro_gateway.pb.go"
echo "generate-proto: gen/aibro/gateway/v1/aibro_gateway.pb.go updated"
