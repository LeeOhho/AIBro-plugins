package config

import (
	"strings"
	"testing"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
)

func TestProbeAcceptsOnlyOrdinaryAPIProtocols(t *testing.T) {
	for _, protocol := range []int32{0, 1, 2, 3, 4, 257} {
		source := &gatewayv1.UpstreamSource{Id: "fixture", DisplayName: "Fixture", BaseUrl: "https://example.invalid/v1", ApiKey: "fixture-key", Protocol: gatewayv1.UpstreamProtocol(protocol)}
		_, err := ProbeSourceFromProto(source)
		if (err == nil) != (protocol >= 1 && protocol <= 3) {
			t.Fatalf("protocol %d acceptance is incorrect", protocol)
		}
	}
}

func TestProbeRejectsUnsafeAddressAndHeaderWithoutEchoingSecrets(t *testing.T) {
	for _, target := range []string{"http://example.invalid/v1", "http://127.0.0.1/v1", "https://localhost/v1", "https://[::1]/v1", "https://name:fixture-secret@example.invalid", "https://example.invalid/#fixture-secret"} {
		_, err := ProbeSourceFromProto(&gatewayv1.UpstreamSource{Id: "fixture", DisplayName: "Fixture", BaseUrl: target, ApiKey: "fixture-secret", Protocol: gatewayv1.UpstreamProtocol_UPSTREAM_PROTOCOL_OPENAI})
		if err == nil || strings.Contains(err.Error(), "fixture-secret") {
			t.Fatal("unsafe address accepted or secret exposed")
		}
	}
	for _, headers := range []map[string]string{{"Host": "example.invalid"}, {"X-Example": "fixture-secret\r\nInjected: true"}, {"Bad Name": "fixture-secret"}} {
		_, err := ProbeSourceFromProto(&gatewayv1.UpstreamSource{Id: "fixture", DisplayName: "Fixture", BaseUrl: "https://example.invalid/v1", ApiKey: "fixture-key", Protocol: gatewayv1.UpstreamProtocol_UPSTREAM_PROTOCOL_OPENAI, CustomHeaders: headers})
		if err == nil || strings.Contains(err.Error(), "fixture-secret") {
			t.Fatal("unsafe headers accepted or secret exposed")
		}
	}
}
