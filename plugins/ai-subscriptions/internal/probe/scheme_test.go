package probe

import (
	"context"
	"net/http"
	"sync/atomic"
	"testing"
	"time"

	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/endpoint"
)

func TestLocalEndpointNeverSendsProbeOrInvocation(t *testing.T) {
	var calls atomic.Int32
	svc := NewServiceWithClient(&http.Client{Transport: roundTripFunc(func(*http.Request) (*http.Response, error) {
		calls.Add(1)
		return jsonResponse("{}"), nil
	})}, time.Now)
	for _, raw := range []string{"http://127.0.0.1:1234/v1", "https://localhost/v1", "https://[::1]/v1"} {
		src := protocolSource(t, config.ProtocolOpenAI, raw)
		probe := svc.Probe(context.Background(), src, true)
		if probe.Reachable || probe.ErrorCode != string(endpoint.Local) || probe.QuotaErrorCode != string(endpoint.Local) {
			t.Fatalf("unexpected catalog/quota status for %s: %q/%q", raw, probe.ErrorCode, probe.QuotaErrorCode)
		}
		check := svc.VerifyInvocation(context.Background(), src).GetInvocation().GetResult()
		if check.GetCode() != string(endpoint.Local) {
			t.Fatalf("invocation status: %q", check.GetCode())
		}
	}
	if calls.Load() != 0 {
		t.Fatalf("%d unexpected transport calls", calls.Load())
	}
}
