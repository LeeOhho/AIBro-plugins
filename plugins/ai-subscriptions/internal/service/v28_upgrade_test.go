package service

import (
	"context"
	"encoding/json"
	"strings"
	"sync"
	"testing"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/store"
)

type countingHintProber struct {
	mu             sync.Mutex
	fullCalls      int
	quotaOnlyCalls int
	hints          []*gatewayv1.QuotaProbeHint
	probedKeys     []string
	respFn         func(src config.Source, quotaOnly bool, hint *gatewayv1.QuotaProbeHint) *gatewayv1.ProbeSourceResponse
	verifyFn       func(src config.Source) *gatewayv1.ProbeSourceResponse
}

func (p *countingHintProber) ProbeWithQuotaHint(_ context.Context, src config.Source, _ bool, hint *gatewayv1.QuotaProbeHint) *gatewayv1.ProbeSourceResponse {
	p.mu.Lock()
	p.fullCalls++
	p.hints = append(p.hints, hint)
	p.probedKeys = append(p.probedKeys, src.APIKey)
	fn := p.respFn
	p.mu.Unlock()
	if fn != nil {
		return fn(src, false, hint)
	}
	ep := "/api/usage/token"
	backend := gatewayv1.QuotaBackend_QUOTA_BACKEND_NEW_API_TOKEN_USAGE
	if strings.Contains(src.BaseURL.Host, "deepseek") {
		ep = "/user/balance"
		backend = gatewayv1.QuotaBackend_QUOTA_BACKEND_DEEPSEEK_OFFICIAL
	}
	return &gatewayv1.ProbeSourceResponse{
		Reachable:         true,
		Models:            []string{"gpt-4o"},
		QuotaBackend:      backend,
		QuotaEndpointPath: ep,
		Quota: []*gatewayv1.QuotaMetric{{
			Kind:          gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY,
			Currency:      "USD",
			AmountDecimal: "42.50",
		}},
	}
}

func (p *countingHintProber) ProbeQuotaOnly(_ context.Context, src config.Source, hint *gatewayv1.QuotaProbeHint) *gatewayv1.ProbeSourceResponse {
	p.mu.Lock()
	p.quotaOnlyCalls++
	p.hints = append(p.hints, hint)
	p.probedKeys = append(p.probedKeys, src.APIKey)
	fn := p.respFn
	p.mu.Unlock()
	if fn != nil {
		return fn(src, true, hint)
	}
	ep := "/api/usage/token"
	backend := gatewayv1.QuotaBackend_QUOTA_BACKEND_NEW_API_TOKEN_USAGE
	if strings.Contains(src.BaseURL.Host, "deepseek") {
		ep = "/user/balance"
		backend = gatewayv1.QuotaBackend_QUOTA_BACKEND_DEEPSEEK_OFFICIAL
	}
	return &gatewayv1.ProbeSourceResponse{
		Reachable:         true,
		QuotaBackend:      backend,
		QuotaEndpointPath: ep,
		Quota: []*gatewayv1.QuotaMetric{{
			Kind:          gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY,
			Currency:      "USD",
			AmountDecimal: "41.00",
		}},
	}
}

func (p *countingHintProber) VerifyInvocation(_ context.Context, src config.Source) *gatewayv1.ProbeSourceResponse {
	p.mu.Lock()
	fn := p.verifyFn
	p.mu.Unlock()
	if fn != nil {
		return fn(src)
	}
	return &gatewayv1.ProbeSourceResponse{
		Reachable: true,
		Invocation: &gatewayv1.ModelInvocationCheck{
			Model: src.UpstreamModel,
			Result: &gatewayv1.InvocationCheckResult{
				State:      gatewayv1.InvocationCheckState_INVOCATION_CHECK_STATE_PASSED,
				HttpStatus: 200,
				LatencyMs:  120,
			},
		},
	}
}

type storageCountingHost struct {
	*fakeHostClient
	stateSets   int
	factorySets int
}

func (h *storageCountingHost) StorageSet(ctx context.Context, key string, value any) error {
	h.fakeHostClient.mu.Lock()
	switch key {
	case store.StateStorageKey:
		h.stateSets++
	case store.FactoryStorageKey:
		h.factorySets++
	}
	h.fakeHostClient.mu.Unlock()
	return h.fakeHostClient.StorageSet(ctx, key, value)
}

func TestV18PerformanceHintReuseQuotaOnlySharedDedupBatchedWriteAndBackoff(t *testing.T) {
	ctx := context.Background()
	host := &storageCountingHost{fakeHostClient: newFakeHost()}
	prober := &countingHintProber{}
	eng := NewEngine(host, nil, prober)
	clock := time.Date(2026, 12, 11, 4, 0, 0, 0, time.UTC)
	eng.now = func() time.Time { return clock }
	eng.EnsureLoaded(ctx)
	eng.ApplyOptions(map[string]any{"enableLocalAutoDetect": false})

	// Seed 2 providers:
	// 1. Relay with 2 independent keys (k1, k2)
	// 2. Official DeepSeek with 2 shared-account keys (d1, d2)
	eng.mu.Lock()
	eng.state.Providers = []store.ProviderRecord{
		{
			ID: "p-relay", Name: "Relay", BaseURL: "https://relay.example/v1", Protocol: store.ProtocolOpenAI,
			Credentials: []store.CredentialRecord{
				{ID: "c1", Label: "Key 1", MaskedHint: "sk-•••1111", Enabled: true, ConnectionState: "untested"},
				{ID: "c2", Label: "Key 2", MaskedHint: "sk-•••2222", Enabled: true, ConnectionState: "untested"},
			},
		},
		{
			ID: "p-ds", Name: "DeepSeek", BaseURL: "https://api.deepseek.com/v1", Protocol: store.ProtocolOpenAI,
			Credentials: []store.CredentialRecord{
				{ID: "d1", Label: "Key 1", MaskedHint: "sk-•••d111", Enabled: true, ConnectionState: "untested"},
				{ID: "d2", Label: "Key 2", MaskedHint: "sk-•••d222", Enabled: true, ConnectionState: "untested"},
			},
		},
	}
	eng.mu.Unlock()
	_ = store.SaveProviderSecrets(ctx, host, "p-relay", map[string]string{"c1": "sk-r1", "c2": "sk-r2"})
	_ = store.SaveProviderSecrets(ctx, host, "p-ds", map[string]string{"d1": "sk-d1", "d2": "sk-d2"})

	// 1. Full RefreshAll: must probe all 4 keys (full mode with models), record QuotaHint & BalanceHistory,
	//    and batch state.v1 into ONE single host.storage.set write!
	host.fakeHostClient.mu.Lock()
	host.stateSets = 0
	host.fakeHostClient.mu.Unlock()

	eng.RefreshAll(ctx)

	host.fakeHostClient.mu.Lock()
	writesAfterFull := host.stateSets
	host.fakeHostClient.mu.Unlock()
	if writesAfterFull != 1 {
		t.Fatalf("expected RefreshAll to batch state.v1 into 1 write, got %d", writesAfterFull)
	}
	if prober.fullCalls != 4 || prober.quotaOnlyCalls != 0 {
		t.Fatalf("expected 4 full probes on initial RefreshAll, got full=%d quotaOnly=%d", prober.fullCalls, prober.quotaOnlyCalls)
	}
	eng.mu.RLock()
	c1 := eng.state.Providers[0].Credentials[0]
	eng.mu.RUnlock()
	if c1.QuotaHintPath != "/api/usage/token" || len(c1.BalanceHistory) != 1 || len(c1.BalanceHistoryAt) != 1 {
		t.Fatalf("expected saved QuotaHintPath and timed BalanceHistory, got %+v", c1)
	}

	// 2. Routine RefreshAllRoutine (5 minutes later, models still < 12h fresh):
	//    - Relay c1, c2 use ProbeQuotaOnly with cached hint!
	//    - DeepSeek shared-account probes ONLY 1 representative key (not both!)!
	//    - Batched into 1 write!
	clock = clock.Add(5 * time.Minute)
	prober.mu.Lock()
	prober.fullCalls, prober.quotaOnlyCalls = 0, 0
	prober.hints, prober.probedKeys = nil, nil
	prober.mu.Unlock()
	host.fakeHostClient.mu.Lock()
	host.stateSets = 0
	host.fakeHostClient.mu.Unlock()

	eng.RefreshAllRoutine(ctx)

	prober.mu.Lock()
	full2, qOnly2 := prober.fullCalls, prober.quotaOnlyCalls
	hints2 := append([]*gatewayv1.QuotaProbeHint(nil), prober.hints...)
	keys2 := append([]string(nil), prober.probedKeys...)
	prober.mu.Unlock()
	if full2 != 0 || qOnly2 != 3 {
		t.Fatalf("expected 0 full probes and 3 quota-only probes (2 relay + 1 shared DeepSeek), got full=%d quotaOnly=%d keys=%v", full2, qOnly2, keys2)
	}
	for i, h := range hints2 {
		if h == nil || (h.GetEndpointPath() != "/api/usage/token" && h.GetEndpointPath() != "/user/balance") {
			t.Fatalf("expected cached hint on routine probe %d, got %+v", i, h)
		}
	}

	// 3. Auth failure triggers routine backoff; next routine refresh skips it, manual RefreshAll bypasses it.
	prober.mu.Lock()
	prober.respFn = func(src config.Source, _ bool, _ *gatewayv1.QuotaProbeHint) *gatewayv1.ProbeSourceResponse {
		if src.APIKey == "sk-r2" {
			return &gatewayv1.ProbeSourceResponse{
				Reachable:      false,
				ErrorCode:      "authentication_failed",
				QuotaErrorCode: "authentication_failed",
			}
		}
		return &gatewayv1.ProbeSourceResponse{
			Reachable:         true,
			Models:            []string{"gpt-4o"},
			QuotaBackend:      gatewayv1.QuotaBackend_QUOTA_BACKEND_NEW_API_TOKEN_USAGE,
			QuotaEndpointPath: "/api/usage/token",
			Quota: []*gatewayv1.QuotaMetric{{
				Kind:          gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY,
				Currency:      "USD",
				AmountDecimal: "40.00",
			}},
		}
	}
	prober.mu.Unlock()

	clock = clock.Add(5 * time.Minute)
	eng.RefreshAllRoutine(ctx)

	// Immediately 5m later, sk-r2 is inside 30m backoff -> must NOT be probed by routine refresh!
	clock = clock.Add(5 * time.Minute)
	prober.mu.Lock()
	prober.probedKeys = nil
	prober.mu.Unlock()
	eng.RefreshAllRoutine(ctx)
	prober.mu.Lock()
	for _, k := range prober.probedKeys {
		if k == "sk-r2" {
			t.Fatalf("expected backed-off sk-r2 to be skipped on routine refresh, probed=%v", prober.probedKeys)
		}
	}
	prober.probedKeys = nil
	prober.mu.Unlock()

	// Manual RefreshAll bypasses backoff and probes sk-r2 again!
	eng.RefreshAll(ctx)
	prober.mu.Lock()
	sawR2 := false
	for _, k := range prober.probedKeys {
		if k == "sk-r2" {
			sawR2 = true
		}
	}
	prober.mu.Unlock()
	if !sawR2 {
		t.Fatal("expected manual RefreshAll to bypass routine backoff and probe sk-r2")
	}
}

func TestV28ChartStylesSplitDialSpansDualArcAndDetailAnalytics(t *testing.T) {
	ctx := context.Background()
	host := newFakeHost()
	enteredVerify := make(chan struct{})
	releaseVerify := make(chan struct{})
	prober := &countingHintProber{
		verifyFn: func(_ config.Source) *gatewayv1.ProbeSourceResponse {
			close(enteredVerify)
			<-releaseVerify
			return &gatewayv1.ProbeSourceResponse{
				Reachable: true,
				Invocation: &gatewayv1.ModelInvocationCheck{
					Model: "gpt-4o",
					Result: &gatewayv1.InvocationCheckResult{
						State:      gatewayv1.InvocationCheckState_INVOCATION_CHECK_STATE_PASSED,
						HttpStatus: 200,
						LatencyMs:  95,
					},
				},
			}
		},
	}
	eng := NewEngine(host, nil, prober)
	eng.EnsureLoaded(ctx)

	sevenD := 89.0
	t1 := "2026-12-11T02:00:00Z"
	t2 := "2026-12-11T03:00:00Z"
	eng.mu.Lock()
	eng.state.Focus = store.FocusTarget{Kind: "codex"}
	eng.state.Codex = store.CodexSnapshot{
		Status:            "available",
		PlanType:          "pro",
		SevenDayPercent:   &sevenD,
		SevenDayResetAt:   "2026-12-17T07:26:00Z",
		HistorySevenDay:   []float64{0.95, 0.89},
		HistorySevenDayAt: []string{t1, t2},
	}
	eng.state.Factory = store.FactoryState{
		Selected: "fa0",
		Accounts: []store.FactoryAccount{{
			ID: "fa0", Label: "Studio", Region: "global", Status: "available",
			Identity: store.FactoryIdentity{UserID: "u1", OrgID: "o1"},
			Quotas: []store.QuotaItem{
				{Kind: store.QuotaKindPercent, Pool: "standard", Window: "fiveHour", Amount: 100},
				{Kind: store.QuotaKindPercent, Pool: "standard", Window: "sevenDay", Amount: 52},
				{Kind: store.QuotaKindPercent, Pool: "core", Window: "sevenDay", Amount: 11},
			},
			HistoryStandard: []float64{60, 52},
			HistoryCore:     []float64{25, 11},
			HistoryAt:       []string{t1, t2},
		}},
	}
	eng.state.Providers = []store.ProviderRecord{
		{
			ID: "p-wo", Name: "WOYAO.PRO", BaseURL: "https://woyao.example/v1", Protocol: store.ProtocolOpenAI,
			Credentials: []store.CredentialRecord{
				{
					ID: "k1", Label: "Key 1", MaskedHint: "sk-•••1111", Enabled: true, SelectedModel: "gpt-4o",
					ConnectionState: "connected",
					Quotas:          []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 500}},
					BalanceHistory:  []float64{520, 500}, BalanceHistoryAt: []string{t1, t2},
				},
				{
					ID: "k2", Label: "Key 2", MaskedHint: "sk-•••2222", Enabled: true, SelectedModel: "gpt-4o",
					ConnectionState: "connected",
					Quotas:          []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 300}},
				},
			},
		},
		{
			ID: "p-ds", Name: "DeepSeek", BaseURL: "https://api.deepseek.com/v1", Protocol: store.ProtocolOpenAI,
			Credentials: []store.CredentialRecord{
				{ID: "d1", Label: "Key 1", Enabled: true, ConnectionState: "connected", Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "CNY", Amount: 15.69}}},
				{ID: "d2", Label: "Key 2", Enabled: true, ConnectionState: "connected", Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "CNY", Amount: 15.69}}},
			},
		},
	}
	eng.mu.Unlock()
	_ = store.SaveProviderSecrets(ctx, host, "p-wo", map[string]string{"k1": "sk-k1", "k2": "sk-k2"})

	// 1. Legacy v2.7 host (no v2.8 capabilities): ZERO v2.8 fields or composition/trend blocks!
	eng.ApplyHostCapabilities([]string{"ui.rings", "ui.visual", "ui.activityState"})
	legacyRaw, _ := json.Marshal(eng.RenderPage())
	for _, forbidden := range []string{`"dialStyle"`, `"cardLayout"`, `"span":`, `"composition"`, `"detail-trend-`} {
		if strings.Contains(string(legacyRaw), forbidden) {
			t.Fatalf("legacy host must not receive v2.8 field %s: %s", forbidden, string(legacyRaw))
		}
	}

	// 2. Host v2.8.0 capabilities enabled:
	eng.ApplyHostCapabilities([]string{
		"ui.rings", "ui.visual", "ui.activityState",
		"ui.chartStyles", "ui.chartRawScale", "ui.composition",
	})

	// 2a. Main Page: single-ring Codex gets split + arc270; 2-card balance block gets span=2 on first card (2+1=3).
	page := eng.RenderPage()
	var codexCard *UIMetricItem
	var balanceSpanSum int
	for _, b := range page.Blocks {
		if b.ID == "sub-cards-rings" {
			for i := range b.Items.([]UIMetricItem) {
				it := b.Items.([]UIMetricItem)[i]
				if it.ID == "card-codex-rings" {
					codexCard = &it
				}
			}
		}
		if b.ID == "sub-cards-balance" {
			for _, it := range b.Items.([]UIMetricItem) {
				s := 1
				if it.Span != nil {
					s = *it.Span
				}
				balanceSpanSum += s
			}
		}
	}
	if codexCard == nil || codexCard.Visual == nil || codexCard.Visual.CardLayout != "split" || codexCard.Visual.DialStyle != "arc270" {
		t.Fatalf("expected single-ring Codex card to use v2.8 split+arc270, got %+v", codexCard)
	}
	if balanceSpanSum != 3 {
		t.Fatalf("expected 2-card balance grid on 3-col page to sum to span 3, got %d", balanceSpanSum)
	}

	// 2b. MenuBar Factory concentric dual arc: outer = Standard (52%), inner = Droid Core (11%).
	eng.mu.Lock()
	eng.state.Focus = store.FocusTarget{Kind: "local", LocalID: store.FactoryLocalID}
	eng.mu.Unlock()
	mb := eng.RenderMenuBar()
	if mb.GaugeFraction == nil || *mb.GaugeFraction != 0.52 || mb.SecondaryGaugeFraction == nil || *mb.SecondaryGaugeFraction != 0.11 {
		t.Fatalf("expected Factory menu bar dual arc (0.52, 0.11), got primary=%v secondary=%v", mb.GaugeFraction, mb.SecondaryGaugeFraction)
	}

	// 2c. Codex detail page: raw-scale 0..100% trend block with 15% benchmark.
	openCodex, _ := json.Marshal(map[string]any{"focusKind": "codex"})
	codexDoc := eng.HandleAction(ctx, "edit.open", openCodex)
	jsonContainsAll(t, codexDoc, []string{"detail-trend-codex", `"mode":"raw"`, `"benchmark":15`, `"curveStyle":"smooth"`})

	// 2d. Factory detail page: dual-pool raw trend + wash rows on pool windows.
	openFactory, _ := json.Marshal(map[string]any{"focusKind": "local", "localId": store.FactoryLocalID})
	factoryDoc := eng.HandleAction(ctx, "edit.open", openFactory)
	jsonContainsAll(t, factoryDoc, []string{"detail-trend-factory", `"series2"`, `"form":"wash"`, "实线 Standard · 虚线 Droid Core"})

	// 2e. Multi-key independent provider detail page: composition bar + raw USD balance trend.
	openWO, _ := json.Marshal(map[string]any{"focusKind": "provider", "providerId": "p-wo"})
	woDoc := eng.HandleAction(ctx, "edit.open", openWO)
	jsonContainsAll(t, woDoc, []string{"edit-provider-composition", `"type":"composition"`, `"totalText":"$800"`, "detail-trend-provider-p-wo", `"unit":"$"`})

	// 2f. Shared-quota DeepSeek detail page must NOT emit multi-key composition bar.
	openDS, _ := json.Marshal(map[string]any{"focusKind": "provider", "providerId": "p-ds"})
	dsDoc := eng.HandleAction(ctx, "edit.open", openDS)
	dsRaw, _ := json.Marshal(dsDoc)
	if strings.Contains(string(dsRaw), `"type":"composition"`) {
		t.Fatalf("shared-quota provider must not emit composition block: %s", string(dsRaw))
	}

	// 2g. VerifyCredential emits ui.activityState running while in-flight, then done on success.
	_ = eng.HandleAction(ctx, "edit.open", openWO)
	doneCh := make(chan bool, 1)
	go func() {
		_, ok := eng.VerifyCredential(ctx, "p-wo", "k1")
		doneCh <- ok
	}()
	select {
	case <-enteredVerify:
	case <-time.After(2 * time.Second):
		t.Fatal("VerifyInvocation did not start")
	}
	inFlightDoc := eng.RenderPage()
	jsonContainsAll(t, inFlightDoc, []string{`"id":"edit-cred-k1"`, `"state":"running"`})
	close(releaseVerify)
	if !<-doneCh {
		t.Fatal("expected VerifyCredential to succeed")
	}
	afterDoc := eng.RenderPage()
	jsonContainsAll(t, afterDoc, []string{`"id":"edit-cred-k1"`, `"state":"done"`})
}

func TestMainPageFilterRailThresholdAndPopoverOverflowPin(t *testing.T) {
	ctx := context.Background()
	host := newFakeHost()
	eng := NewEngine(host, nil, nil)
	eng.EnsureLoaded(ctx)
	eng.ApplyHostCapabilities([]string{"ui.rings", "ui.visual", "ui.chartStyles"})

	// Seed 5 subscriptions (< 6): NO filter rail; 5th card in popover overflow gets quick-pin action.
	eng.mu.Lock()
	for i := 1; i <= 5; i++ {
		eng.state.Providers = append(eng.state.Providers, store.ProviderRecord{
			ID: "p" + string(rune('0'+i)), Name: "Svc " + string(rune('0'+i)), BaseURL: "https://s" + string(rune('0'+i)) + ".example/v1",
			Credentials: []store.CredentialRecord{{
				ID: "c" + string(rune('0'+i)), Enabled: true, ConnectionState: "connected",
				Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: float64(i * 10)}},
			}},
		})
	}
	eng.mu.Unlock()

	p5Raw, _ := json.Marshal(eng.RenderPage())
	if strings.Contains(string(p5Raw), "subscriptions-filter-rail") {
		t.Fatal("filter rail must stay hidden when subscription count < 6")
	}
	pop5 := eng.RenderPopover()
	var overflowRow *UIRowItem
	for _, b := range pop5.Blocks {
		if b.ID == "pop-more-subscriptions" && len(b.Rows) > 0 {
			overflowRow = &b.Rows[0]
		}
	}
	if overflowRow == nil || overflowRow.Subtitle != "" || overflowRow.Action == nil || overflowRow.Action.ID != "focus.set" {
		t.Fatalf("expected single-line popover overflow row with focus.set quick-pin action, got %+v", overflowRow)
	}

	// Add 6th subscription (with critical attention): filter rail appears and filters cleanly!
	eng.mu.Lock()
	eng.state.Providers = append(eng.state.Providers, store.ProviderRecord{
		ID: "p6", Name: "LowQuota", BaseURL: "https://low.example/v1",
		Credentials: []store.CredentialRecord{{
			ID: "c6", Enabled: true, ConnectionState: "connected",
			Quotas: []store.QuotaItem{{Kind: store.QuotaKindPercent, Window: "sevenDay", Amount: 8}},
		}},
	})
	eng.mu.Unlock()

	p6 := eng.RenderPage()
	jsonContainsAll(t, p6, []string{"subscriptions-filter-rail", "需关注 1"})

	// Filter to "attention" -> only LowQuota remains in Bento cards.
	fPayload, _ := json.Marshal(map[string]any{"filter": "attention"})
	filtered := eng.HandleAction(ctx, "view.setFilter", fPayload)
	var shownIDs []string
	for _, b := range filtered.Blocks {
		if b.Type == "metrics" {
			for _, it := range b.Items.([]UIMetricItem) {
				shownIDs = append(shownIDs, it.ID)
			}
		}
	}
	if len(shownIDs) != 1 || shownIDs[0] != "card-provider-p6" {
		t.Fatalf("expected attention filter to show only card-provider-p6, got %v", shownIDs)
	}
}
