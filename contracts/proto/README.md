# API inspection control protocol

Current protocol: **27**. Retired cloud-account read operations (`read_yunqiao`, field 19) and provider-specific cloud ledger snapshots (`yunqiao_quota_json`, field 13) are removed and reserved; protocol 26 and older clients are rejected.

`aibro_gateway.proto` is the only contract between the Swift owner and the Go API inspection helper. Generated Swift/Go sources are committed; normal builds need no global protobuf plugin. Generate with `scripts/native-dev.sh generate`.

Protocol **24** removes general proxy configuration, account checks/OAuth, quota publication, recovery pages and route traces. Retired field numbers are reserved; there is no public HTTP API or TCP listener.

- Transport: current-user Unix Domain Socket, parent `0700`, socket `0600`.
- Frame: four-byte big-endian length + protobuf, maximum 4 MiB, one request/response per connection, non-empty matching request IDs.
- Operations: `status` reports inspection readiness; `probe_source` checks one ordinary API credential; `shutdown` stops the helper and cancels active work.
- Credentials are sent only in `ProbeSourceRequest` over the private socket. The helper never returns or persists Keys and never accepts user prompts. No secrets enter argv, environment, URLs, logs or UI projections.
- Directory and quota refresh do not generate content. Explicit `test_inference` sends a fixed short diagnostic; OpenAI Chat/Responses/Embeddings, Anthropic Messages and Gemini Generate Content record their actual tested endpoints. Success requires valid non-empty output. Cooldown evidence is returned as `retry_after_unix_ms`.
- Quota hints are bounded same-origin backend/path evidence, validated against the adapter registry. OpenCode Go reads `/zen/go/v1/usage`; no prices or invented balances are inferred.
- Provider work is cancelled on client disconnect or helper shutdown, with a 25-second diagnostic timeout and the existing bounded response size. Unknown operations fail closed.

Ordinary Gemini API protocol support is distinct from the retired Gemini account pool. Swift remains the sole credential and persistent-data owner.
