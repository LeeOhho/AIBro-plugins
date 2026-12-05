package probe

import (
	"context"
	"net/http"
	"testing"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
)

func TestProbeOverlapsModelsAndQuotaWithoutMixingTheirFacts(t *testing.T) {
	t.Parallel()
	modelsStarted := make(chan struct{})
	quotaStarted := make(chan struct{})
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		if request.URL.Path == "/v1/models" {
			close(modelsStarted)
			select {
			case <-quotaStarted:
				return jsonResponse(`{"data":[{"id":"deepseek-chat"}]}`), nil
			case <-ctx.Done():
				return nil, ctx.Err()
			}
		}
		close(quotaStarted)
		select {
		case <-modelsStarted:
			return jsonResponse(`{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"5.20"}]}`), nil
		case <-ctx.Done():
			return nil, ctx.Err()
		}
	})}
	clockCalls := int64(0)
	service := NewServiceWithClient(client, func() time.Time {
		clockCalls++
		return time.Unix(clockCalls, 0)
	})
	result := service.Probe(ctx, protocolSource(t, config.ProtocolOpenAI, "https://api.deepseek.com/v1"), true)
	if !result.GetReachable() || len(result.GetModels()) != 1 || len(result.GetQuota()) != 1 {
		t.Fatalf("independent reads did not complete concurrently: model=%q quota=%q", result.GetErrorCode(), result.GetQuotaErrorCode())
	}
	if result.GetLatencyMs() != 1000 || result.GetObservedUnixMs() != 3000 {
		t.Fatalf("model latency and completion timestamp were mixed: latency=%d observed=%d", result.GetLatencyMs(), result.GetObservedUnixMs())
	}
}

func TestProbeCancellationDrainsBothConcurrentReads(t *testing.T) {
	t.Parallel()
	started := make(chan struct{}, 2)
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		started <- struct{}{}
		<-request.Context().Done()
		return nil, request.Context().Err()
	})}
	service := NewServiceWithClient(client, time.Now)
	source := protocolSource(t, config.ProtocolOpenAI, "https://api.deepseek.com/v1")
	finished := make(chan *gatewayv1.ProbeSourceResponse, 1)
	go func() { finished <- service.Probe(ctx, source, true) }()
	for range 2 {
		select {
		case <-started:
		case <-time.After(time.Second):
			t.Fatal("both reads must start before either returns")
		}
	}
	cancel()
	select {
	case result := <-finished:
		if result.GetReachable() || result.GetErrorCode() != "network_unavailable" || result.GetQuotaErrorCode() != "network_unavailable" {
			t.Fatalf("cancellation lost independent failure facts: model=%q quota=%q", result.GetErrorCode(), result.GetQuotaErrorCode())
		}
	case <-time.After(time.Second):
		t.Fatal("cancellation left a probe waiting")
	}
}

func TestProbeLatencyWithIndependentSlowEndpoints(t *testing.T) {
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		time.Sleep(100 * time.Millisecond)
		if request.URL.Path == "/v1/models" {
			return jsonResponse(`{"data":[{"id":"deepseek-chat"}]}`), nil
		}
		return jsonResponse(`{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"5.20"}]}`), nil
	})}
	service := NewServiceWithClient(client, time.Now)
	source := protocolSource(t, config.ProtocolOpenAI, "https://api.deepseek.com/v1")
	ctx := context.Background()
	started := time.Now()
	if _, err := service.readModels(ctx, source); err != nil {
		t.Fatal(err)
	}
	if _, err := service.readQuota(ctx, source, nil); err != nil {
		t.Fatal(err)
	}
	serial := time.Since(started)
	started = time.Now()
	result := service.Probe(ctx, source, true)
	concurrent := time.Since(started)
	if !result.GetReachable() || len(result.GetQuota()) != 1 {
		t.Fatal("timed probe did not produce both facts")
	}
	// Ordering is asserted by the barrier test; timings are diagnostic, not a flaky CI threshold.
	t.Logf("quota-latency fixture: serial=%s concurrent=%s", serial.Round(time.Millisecond), concurrent.Round(time.Millisecond))
}
