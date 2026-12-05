package main

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"testing"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/probe"
	"google.golang.org/protobuf/proto"
)

func TestDecodeIDHandlesStringsNumbersAndNull(t *testing.T) {
	if got := decodeID(json.RawMessage(`"req-1"`)); got != "req-1" {
		t.Fatalf("got %q, want req-1", got)
	}
	if got := decodeID(json.RawMessage(`42`)); got != "42" {
		t.Fatalf("got %q, want 42", got)
	}
	if got := decodeID(json.RawMessage(`null`)); got != "" {
		t.Fatalf("got %q, want empty", got)
	}
	if got := decodeID(nil); got != "" {
		t.Fatalf("got %q, want empty", got)
	}
}

func TestHandleProbeValidatesInputs(t *testing.T) {
	svc := probe.NewService()

	if _, err := handleProbe(context.Background(), svc, []byte(`{}`)); err == nil || err.Code != -32602 {
		t.Fatalf("expected -32602 for empty payload, got %+v", err)
	}

	if _, err := handleProbe(context.Background(), svc, []byte(`{"payloadBase64":"!!!"}`)); err == nil || err.Code != -32602 {
		t.Fatalf("expected -32602 for invalid base64, got %+v", err)
	}

	// Valid protobuf with disallowed ftp:// URL scheme should return -32001 without echoing secrets.
	req := &gatewayv1.ProbeSourceRequest{
		Source: &gatewayv1.UpstreamSource{
			Id:       "s1",
			BaseUrl:  "ftp://example.com/v1",
			ApiKey:   "sk-super-secret-value",
			Protocol: gatewayv1.UpstreamProtocol_UPSTREAM_PROTOCOL_OPENAI,
		},
	}
	wire, err := proto.Marshal(req)
	if err != nil {
		t.Fatalf("marshal proto: %v", err)
	}
	raw, _ := json.Marshal(probeParams{PayloadBase64: base64.StdEncoding.EncodeToString(wire)})
	_, rpcErr := handleProbe(context.Background(), svc, raw)
	if rpcErr == nil || rpcErr.Code != -32001 {
		t.Fatalf("expected -32001 invalid_probe_source, got %+v", rpcErr)
	}
}
