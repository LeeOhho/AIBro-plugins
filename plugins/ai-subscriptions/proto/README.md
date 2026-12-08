# API probe wire format (plugin-owned)

`aibro_gateway.proto` (protocol **27**) defines the messages `ai-subscriptions` uses internally for API source probing, quota parsing and invocation diagnostics. The AI Bro host no longer links or sends these messages; this plugin owns the file and its generated Go code.

- Regenerate after editing: `scripts/generate-proto.sh` (protoc 34.1 + protoc-gen-go v1.36.12). Commit `gen/` together with the proto change.
- Retired field numbers stay `reserved`; never reuse them.
- Credentials only travel inside in-process `ProbeSourceRequest` values. They never enter argv, environment, URLs, logs or UI payloads.
- Directory and quota refresh never generate content. Only explicit `test_inference` sends a fixed short diagnostic.
