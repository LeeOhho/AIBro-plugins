package probe

import (
	"context"
	"net/http"
	"net/http/httptest"
	"net/url"
	"sync/atomic"
	"testing"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
)

func TestProbeQuotaOnlySkipsModelsAndFallsBackWhenUnsupported(t *testing.T) {
	var modelsCalls atomic.Int32
	var quotaCalls atomic.Int32
	var quotaStatus atomic.Int32
	quotaStatus.Store(http.StatusOK)

	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/v1/models":
			modelsCalls.Add(1)
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"data":[{"id":"gpt-4o"}]}`))
		case "/api/user/self":
			quotaCalls.Add(1)
			if quotaStatus.Load() != http.StatusOK {
				w.WriteHeader(int(quotaStatus.Load()))
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"success":true,"data":{"quota":5000000}}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	rawClient := srv.Client()
	u, _ := url.Parse(srv.URL)
	// Route https://relay.example to the local TLS test server without triggering loopback validation.
	client := &http.Client{
		Timeout: 5 * time.Second,
		Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			cp := req.Clone(req.Context())
			cp.URL.Scheme = u.Scheme
			cp.URL.Host = u.Host
			return rawClient.Transport.RoundTrip(cp)
		}),
	}
	svc := NewServiceWithClient(client, time.Now)
	baseURL, _ := url.Parse("https://relay.example/v1")
	src := config.Source{
		ID:       "c1",
		BaseURL:  baseURL,
		APIKey:   "sk-test-quota-only",
		Protocol: config.ProtocolOpenAI,
	}
	hint := &gatewayv1.QuotaProbeHint{
		Backend:      gatewayv1.QuotaBackend_QUOTA_BACKEND_NEW_API_TOKEN_USAGE,
		EndpointPath: "/api/user/self",
	}

	// 1. Quota-only with valid hint: hits ONLY /api/user/self (ZERO /v1/models calls!).
	resp := svc.ProbeQuotaOnly(context.Background(), src, hint)
	if !resp.GetReachable() || len(resp.GetQuota()) == 0 {
		t.Fatalf("expected reachable quota-only result, got %+v", resp)
	}
	if modelsCalls.Load() != 0 || quotaCalls.Load() != 1 {
		t.Fatalf("expected 0 /v1/models calls and 1 quota call, got models=%d quota=%d", modelsCalls.Load(), quotaCalls.Load())
	}

	// 2. When quota returns 404 across all candidates (quota_unsupported), falls back to /v1/models.
	quotaStatus.Store(http.StatusNotFound)
	resp2 := svc.ProbeQuotaOnly(context.Background(), src, hint)
	if !resp2.GetReachable() || len(resp2.GetModels()) != 1 || resp2.GetQuotaErrorCode() != "quota_unsupported" {
		t.Fatalf("expected models fallback on quota_unsupported, got %+v", resp2)
	}
	if modelsCalls.Load() != 1 {
		t.Fatalf("expected exactly 1 fallback /v1/models call, got %d", modelsCalls.Load())
	}
}

func TestBalanceHintFailureClassificationAndRediscovery(t *testing.T) {
	base, _ := url.Parse("https://relay.example/v1")
	src := config.Source{BaseURL: base, Protocol: config.ProtocolOpenAI}
	hint := &gatewayv1.QuotaProbeHint{Backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_DEEPSEEK_OFFICIAL, EndpointPath: "/user/balance"}
	for _, tt := range []struct {
		status              int
		code                string
		alternative, single bool
	}{
		{429, "rate_limited", false, true},
		{503, "upstream_unavailable", false, true},
		{401, "authentication_failed", false, false},
		{200, "invalid_quota_response", false, false},
		{404, "", true, false},
		{200, "", true, false},
	} {
		calls := 0
		client := &http.Client{Transport: roundTripFunc(func(req *http.Request) (*http.Response, error) {
			calls++
			if req.Method != http.MethodGet || req.URL.Host != base.Host || req.URL.RawQuery != "" {
				t.Fatal("Unexpected probe")
			}
			if req.URL.Path == "/user/balance" {
				if calls != 1 {
					t.Fatal("Known balance endpoint must be first and unique")
				}
				return statusJSONResponse(tt.status, `{"error":"unavailable"}`), nil
			}
			if tt.alternative && req.URL.Path == "/api/user/self" {
				return jsonResponse(`{"data":{"quota":5000000},"success":true}`), nil
			}
			return statusJSONResponse(404, "{}"), nil
		})}
		result := NewServiceWithClient(client, time.Now).ProbeQuotaOnly(context.Background(), src, hint)
		if result.GetQuotaErrorCode() != tt.code || tt.single != (calls == 1) || tt.alternative != (len(result.GetQuota()) > 0) ||
			(tt.alternative && result.GetQuotaEndpointPath() != "/api/user/self") {
			t.Fatalf("status %d, alternative %v, calls %d, result %v", tt.status, tt.alternative, calls, result)
		}
	}
}
