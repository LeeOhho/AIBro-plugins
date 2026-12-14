package service

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/store"
)

func TestKnownBalanceRecoversAfterLegacyUnsupportedAndTemporaryFailures(t *testing.T) {
	ctx := context.Background()
	host := newFakeHost()
	now := time.Date(2026, 3, 15, 1, 2, 3, 0, time.UTC)
	route := gatewayv1.QuotaBackend_QUOTA_BACKEND_DEEPSEEK_OFFICIAL
	c := store.CredentialRecord{ID: "c", Enabled: true, ConnectionState: "connected", Models: []string{"test-model"}, ModelsCheckedAt: now.Format(time.RFC3339),
		QuotaUnsupported: true, QuotaHintBackend: int32(route), QuotaHintPath: "/user/balance", ConsecutiveFailures: 2,
		BackoffUntil: now.Add(2 * time.Hour).Format(time.RFC3339), BalanceHistory: []float64{37}}
	st := store.NewDefaultState()
	st.Providers = []store.ProviderRecord{{ID: "relay", Name: "Test", BaseURL: "https://relay.example/v1", Protocol: store.ProtocolOpenAI, Credentials: []store.CredentialRecord{c}}}
	if err := store.SaveState(ctx, host, st); err != nil {
		t.Fatal(err)
	}
	if err := store.SaveProviderSecrets(ctx, host, "relay", map[string]string{"c": "test"}); err != nil {
		t.Fatal(err)
	}
	failure := ""
	prober := &countingHintProber{respFn: func(src config.Source, quotaOnly bool, h *gatewayv1.QuotaProbeHint) *gatewayv1.ProbeSourceResponse {
		if h.GetEndpointPath() != "/user/balance" || h.GetBackend() != route {
			t.Error("Lost balance hint")
		}
		if failure != "" {
			return &gatewayv1.ProbeSourceResponse{QuotaErrorCode: failure, ErrorCode: failure}
		}
		return &gatewayv1.ProbeSourceResponse{Reachable: true, QuotaBackend: route, QuotaEndpointPath: "/user/balance",
			Quota: []*gatewayv1.QuotaMetric{{Kind: gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY, AmountDecimal: "12.34", Currency: "USD"}}}
	}}
	e := NewEngine(host, nil, prober)
	defer e.Stop()
	e.now = func() time.Time { return now }
	e.EnsureLoaded(ctx)
	read := func() store.State { e.mu.RLock(); defer e.mu.RUnlock(); return cloneState(e.state) }
	first := read().Providers[0].Credentials[0]
	if first.QuotaUnsupported || first.BackoffUntil != "" || len(first.BalanceHistory) != 1 {
		t.Fatal("Legacy backoff still prevents recovery")
	}
	e.refreshProviderWithMode(ctx, "relay", true)
	if prober.quotaOnlyCalls != 1 || prober.fullCalls != 0 {
		t.Fatal("Expected immediate balance-only retry")
	}
	for _, code := range []string{"quota_unsupported", "invalid_quota_response", "rate_limited"} {
		now = now.Add(time.Minute)
		failure = code
		e.refreshProviderWithMode(ctx, "relay", true)
		snapshot := read()
		p := snapshot.Providers[0]
		r := p.Credentials[0]
		if r.QuotaUnsupported || r.QuotaError == "" || r.ConnectionState != "connected" || len(r.Quotas) != 0 || r.LastBalance == nil || r.LastBalance.Amount != 12.34 || r.LastBalanceAt != "2026-03-15T01:02:03Z" {
			t.Fatalf("Bad cached balance after %s", code)
		}
		for _, en := range []bool{false, true} {
			agg := AggregateProviderLocalized(p, en)
			if agg.ReadableCount != 0 || agg.Summary != tr(en, "查额暂不可用", "Quota unavailable") || len(agg.CombinedQuotas) != 0 {
				t.Fatal("Stale reading in total")
			}
			page, ok := renderSubscriptionEditPage(snapshot, Options{}, editTarget{Kind: "provider", ProviderID: "relay"}, renderCapabilities{}, renderActivity{}, keychainImportHints{}, nil, "", now, en)
			data, _ := json.Marshal(page)
			if !ok || !strings.Contains(string(data), tr(en, "上次 ", "Last ")+"$12.34") || !strings.Contains(string(data), "provider.refresh") {
				t.Fatal("Missing last-known value or recovery action")
			}
		}
	}
	e.refreshProviderWithMode(ctx, "relay", true)
	if prober.quotaOnlyCalls != 4 {
		t.Fatal("Ignored rate limit")
	}
	failure = ""
	e.RefreshProvider(ctx, "relay")
	after := read().Providers[0].Credentials[0]
	if len(after.Quotas) != 1 || after.LastBalance != nil || after.BackoffUntil != "" || after.ConsecutiveFailures != 0 || after.QuotaError != "" || after.QuotaUnsupported {
		t.Fatal("Fresh balance did not clear the failure")
	}
}
