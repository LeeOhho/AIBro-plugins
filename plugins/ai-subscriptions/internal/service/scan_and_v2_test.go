package service

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/codex"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/hostrpc"
	"aibro.plugins/ai-subscriptions/internal/localsubs"
	"aibro.plugins/ai-subscriptions/internal/store"
)

type fakeLocalAPIScanner struct {
	results []localsubs.DiscoveredAPIURL
}

func (f *fakeLocalAPIScanner) ScanLocalAPIs(context.Context) []localsubs.DiscoveredAPIURL {
	return f.results
}

func TestLocalAPIScanDedupLiveQuotaAndStrictPerURLNaming(t *testing.T) {
	ctx := context.Background()
	host := newFakeHost()

	// Prober returns distinct quotas per URL/key so we can verify URL + Key + Quota display together.
	prober := &fakeAPIProber{
		probeResp: func(src config.Source) *gatewayv1.ProbeSourceResponse {
			switch src.APIKey {
			case "sk-relay-new-key-2222":
				return &gatewayv1.ProbeSourceResponse{
					Reachable: true,
					Models:    []string{"deepseek-flash"},
					Quota: []*gatewayv1.QuotaMetric{
						{Kind: gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY, AmountDecimal: "45.5", Currency: "USD"},
					},
				}
			case "ok_kodo_new_key_3333":
				return &gatewayv1.ProbeSourceResponse{
					Reachable: true,
					Models:    []string{"claude-opus-5-5"},
					Quota: []*gatewayv1.QuotaMetric{
						{Kind: gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_REMAINING_PERCENT, Window: gatewayv1.QuotaWindow_QUOTA_WINDOW_FIVE_HOUR, AmountDecimal: "90"},
						{Kind: gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_REMAINING_PERCENT, Window: gatewayv1.QuotaWindow_QUOTA_WINDOW_SEVEN_DAY, AmountDecimal: "72"},
					},
				}
			default:
				return &gatewayv1.ProbeSourceResponse{Reachable: true, Models: []string{"m1"}}
			}
		},
	}

	eng := NewEngine(host, nil, prober)
	eng.EnsureLoaded(ctx)
	eng.ApplyHostCapabilities([]string{"ui.rings", "ui.visual", "ui.bentoMetrics"})

	// Pre-seed two user-configured providers:
	// 1. https://api.relay.example (stored as Anthropic root URL!) with KeyA ($100)
	// 2. https://api.already.example/v1 with KeyDone (4.2M points)
	if err := store.SaveProviderSecrets(ctx, host, "p-relay", map[string]string{"c-a": "sk-relay-existing-1111"}); err != nil {
		t.Fatal(err)
	}
	if err := store.SaveProviderSecrets(ctx, host, "p-already", map[string]string{"c-done": "sk-already-key-9999"}); err != nil {
		t.Fatal(err)
	}
	eng.mu.Lock()
	eng.state.Providers = []store.ProviderRecord{
		{
			ID:       "p-relay",
			Name:     "我的云桥",
			BaseURL:  "https://api.relay.example",
			Protocol: store.ProtocolAnthropic,
			Credentials: []store.CredentialRecord{
				{
					ID:              "c-a",
					Label:           "Key 1",
					MaskedHint:      store.MaskAPIKey("sk-relay-existing-1111"),
					Enabled:         true,
					ConnectionState: "connected",
					Quotas:          []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 100}},
				},
			},
		},
		{
			ID:       "p-already",
			Name:     "已配站点",
			BaseURL:  "https://api.already.example/v1",
			Protocol: store.ProtocolOpenAI,
			Credentials: []store.CredentialRecord{
				{
					ID:              "c-done",
					Label:           "Key 1",
					MaskedHint:      store.MaskAPIKey("sk-already-key-9999"),
					Enabled:         true,
					ConnectionState: "connected",
					Quotas:          []store.QuotaItem{{Kind: store.QuotaKindPoints, Amount: 4_200_000}},
				},
			},
		},
	}
	eng.mu.Unlock()

	eng.SetLocalAPIScanner(&fakeLocalAPIScanner{
		results: []localsubs.DiscoveredAPIURL{
			{
				// Same canonical URL as p-relay (which was saved without /v1 as Anthropic!)
				// Contains 1 duplicate existing key + 1 brand-new key.
				BaseURL:        "https://api.relay.example/v1",
				Protocol:       store.ProtocolOpenAI,
				Sources:        []string{"DSH", "MiniMax Code", "WorkBuddy", "ZCode"},
				SuggestedNames: []string{"云桥一号"},
				Keys: []localsubs.DiscoveredAPIKey{
					{
						RawKey:     "sk-relay-existing-1111",
						MaskedHint: store.MaskAPIKey("sk-relay-existing-1111"),
						Sources:    []string{"DSH", "MiniMax Code", "WorkBuddy", "ZCode"},
					},
					{
						RawKey:     "sk-relay-new-key-2222",
						MaskedHint: store.MaskAPIKey("sk-relay-new-key-2222"),
						Sources:    []string{"WorkBuddy"},
					},
				},
			},
			{
				// Fully duplicate URL + key (already imported).
				BaseURL:  "https://api.already.example/v1",
				Protocol: store.ProtocolOpenAI,
				Sources:  []string{"ZCode"},
				Keys: []localsubs.DiscoveredAPIKey{
					{
						RawKey:     "sk-already-key-9999",
						MaskedHint: store.MaskAPIKey("sk-already-key-9999"),
						Sources:    []string{"ZCode"},
					},
				},
			},
			{
				// Brand-new URL requiring explicit user naming!
				BaseURL:        "https://api.openkodo.dev/v1",
				Protocol:       store.ProtocolAnthropic,
				Sources:        []string{"ZCode"},
				SuggestedNames: []string{"openkodoClaude"},
				Keys: []localsubs.DiscoveredAPIKey{
					{
						RawKey:     "ok_kodo_new_key_3333",
						MaskedHint: store.MaskAPIKey("ok_kodo_new_key_3333"),
						Sources:    []string{"ZCode"},
					},
				},
			},
		},
	})

	// Probe only the two selected addresses after offline discovery. Existing
	// credentials must not be sent, even when the URL has a new key.
	scanDoc := selectLegacyImports(t, eng, prober)
	if scanDoc.Title != "扫描本机 API" {
		t.Fatalf("expected scan page title, got %q", scanDoc.Title)
	}

	// Verify ZERO plaintext keys appear anywhere in rendered scan page JSON!
	rawScanJSON, _ := json.Marshal(scanDoc)
	scanJSONStr := string(rawScanJSON)
	for _, secret := range []string{"sk-relay-existing-1111", "sk-relay-new-key-2222", "sk-already-key-9999", "ok_kodo_new_key_3333"} {
		if strings.Contains(scanJSONStr, secret) {
			t.Fatalf("plaintext secret %q leaked into scan results UI!", secret)
		}
	}

	// Verify already-imported keys were NOT redundantly probed.
	prober.mu.Lock()
	probed := append([]string(nil), prober.probedKeys...)
	prober.mu.Unlock()
	if len(probed) != 2 {
		t.Fatalf("expected exactly 2 new keys probed (skipping 2 existing keys), got %v", probed)
	}

	// Verify NO bulk-import action exists (strict per-URL user renaming!).
	if strings.Contains(scanJSONStr, "全部导入") || strings.Contains(scanJSONStr, "Import All") {
		t.Fatalf("scan page must NOT offer bulk import: %s", scanJSONStr)
	}

	// Inspect pending & imported tree list blocks.
	var pendingBlock, importedBlock *UIBlock
	for i := range scanDoc.Blocks {
		switch scanDoc.Blocks[i].ID {
		case "scan-candidates-pending":
			pendingBlock = &scanDoc.Blocks[i]
		case "scan-candidates-imported":
			importedBlock = &scanDoc.Blocks[i]
		}
	}
	if pendingBlock == nil || importedBlock == nil {
		t.Fatalf("expected both pending and imported blocks, got %+v", scanDoc.Blocks)
	}

	// Pending URLs: api.relay.example/v1 (merge +1 key) and api.openkodo.dev/v1 (brand-new URL).
	// Verify tree rows show URL, masked Key, AND probed quota together!
	var kodoCandidateID, relayCandidateID string
	var sawKodoURL, sawKodoKeyAndQuota, sawRelayKey2AndQuota bool
	for _, r := range pendingBlock.Rows {
		if r.Title == "https://api.openkodo.dev/v1" {
			sawKodoURL = true
			if r.IndentLevel == nil || *r.IndentLevel != 0 {
				t.Fatalf("expected parent indentLevel=0 for URL row, got %+v", r)
			}
			if !strings.Contains(r.Value, "5H 90%") || !strings.Contains(r.Value, "周 72%") {
				t.Fatalf("expected live probed quota on URL parent row, got %q", r.Value)
			}
			if r.Action == nil || r.Action.ID != "scan.importURL" || r.Action.Form == nil {
				t.Fatalf("expected naming form action on new URL row, got %+v", r.Action)
			}
			// Strict requirement: DefaultValue for new URL name MUST be empty!
			if defVal, _ := r.Action.Form.Fields[0].DefaultValue.(string); defVal != "" {
				t.Fatalf("new URL naming form MUST require explicit user input (empty DefaultValue), got %q", defVal)
			}
			if payloadMap, ok := r.Action.Payload.(map[string]any); ok {
				kodoCandidateID, _ = payloadMap["candidateId"].(string)
			}
		}
		if r.Title == store.MaskAPIKey("ok_kodo_new_key_3333") {
			if r.IndentLevel == nil || *r.IndentLevel != 1 {
				t.Fatalf("expected child indentLevel=1 for key row, got %+v", r)
			}
			if strings.Contains(r.Value, "5H 90%") {
				sawKodoKeyAndQuota = true
			}
		}
		if r.Title == "https://api.relay.example/v1" {
			if payloadMap, ok := r.Action.Payload.(map[string]any); ok {
				relayCandidateID, _ = payloadMap["candidateId"].(string)
			}
		}
		if r.Title == store.MaskAPIKey("sk-relay-new-key-2222") && r.Value == "$45.5" {
			sawRelayKey2AndQuota = true
		}
	}
	if !sawKodoURL || !sawKodoKeyAndQuota || !sawRelayKey2AndQuota || kodoCandidateID == "" || relayCandidateID == "" {
		t.Fatalf("missing expected URL/Key/Quota rows: kodoURL=%v kodoKey=%v relayKey2=%v rows=%+v",
			sawKodoURL, sawKodoKeyAndQuota, sawRelayKey2AndQuota, pendingBlock.Rows)
	}

	// 2. Submitting blank name for new URL MUST be rejected!
	blankImport, _ := json.Marshal(map[string]any{
		"candidateId": kodoCandidateID,
		"values":      map[string]any{"name": "   "},
	})
	afterBlank := eng.HandleAction(ctx, "scan.importURL", blankImport)
	if len(eng.state.Providers) != 2 {
		t.Fatalf("blank name import must be rejected, got %d providers", len(eng.state.Providers))
	}
	if len(afterBlank.Blocks) == 0 || afterBlank.Blocks[0].Type != "callout" {
		t.Fatalf("expected warning callout on blank name, got %+v", afterBlank.Blocks)
	}

	// 3. Name and import OpenKodo URL explicitly -> creates provider with encrypted secret AND seeded quota!
	importKodo, _ := json.Marshal(map[string]any{
		"candidateId": kodoCandidateID,
		"values":      map[string]any{"name": "我的 OpenKodo"},
	})
	_ = eng.HandleAction(ctx, "scan.importURL", importKodo)
	if len(eng.state.Providers) != 3 {
		t.Fatalf("expected 3 providers after importing OpenKodo, got %d", len(eng.state.Providers))
	}
	kodoProv := eng.state.Providers[2]
	if kodoProv.Name != "我的 OpenKodo" || len(kodoProv.Credentials) != 1 || len(kodoProv.Credentials[0].Quotas) != 2 {
		t.Fatalf("expected newly imported provider seeded with probed quotas immediately, got %+v", kodoProv)
	}
	kodoVault, err := store.LoadProviderSecrets(ctx, host, kodoProv.ID)
	if err != nil || kodoVault[kodoProv.Credentials[0].ID] != "ok_kodo_new_key_3333" {
		t.Fatalf("expected OpenKodo key in encrypted vault, got %v err=%v", kodoVault, err)
	}

	// 4. Merge new key into existing relay URL -> deduplicates KeyA and appends ONLY KeyB!
	mergeRelay, _ := json.Marshal(map[string]any{
		"candidateId": relayCandidateID,
		"values":      map[string]any{"name": "我的云桥"},
	})
	_ = eng.HandleAction(ctx, "scan.importURL", mergeRelay)
	if len(eng.state.Providers) != 3 {
		t.Fatalf("merge must keep total provider count at 3, got %d", len(eng.state.Providers))
	}
	relayProv := eng.state.Providers[0]
	if len(relayProv.Credentials) != 2 {
		t.Fatalf("expected 2 deduplicated keys under existing relay (KeyA + KeyB), got %d (%+v)", len(relayProv.Credentials), relayProv.Credentials)
	}
	// Combined balance should immediately be $100 + $45.5 = $145.5!
	if agg := AggregateProvider(relayProv); agg.Summary != "$145.5" {
		t.Fatalf("expected merged seeded balance '$145.5', got %q", agg.Summary)
	}

	// 5. Closing scan session wipes all ephemeral state and returns to main page.
	mainDoc := eng.HandleAction(ctx, "scan.close", nil)
	if mainDoc.Title != PluginName {
		t.Fatalf("expected return to main page '%s', got %q", PluginName, mainDoc.Title)
	}
	eng.mu.RLock()
	sessNil := eng.scanSession == nil
	eng.mu.RUnlock()
	if !sessNil {
		t.Fatal("expected scanSession cleared on scan.close")
	}

	eng.Stop()
}

func TestHostScheduleRegistrationAndFiredRefresh(t *testing.T) {
	host := newFakeHost()
	prober := &fakeAPIProber{}
	eng := NewEngine(host, nil, prober)
	eng.ApplyHostCapabilities([]string{"host.schedule"})

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	eng.Start(ctx)

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		host.mu.Lock()
		n := len(host.scheduleSets)
		host.mu.Unlock()
		if n > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}

	host.mu.Lock()
	sets := append([]hostrpc.ScheduleSetRequest(nil), host.scheduleSets...)
	host.mu.Unlock()
	if len(sets) == 0 || sets[0].ID != hostScheduleRefreshID || sets[0].Kind != "interval" || sets[0].EverySeconds != 300 {
		t.Fatalf("expected host.schedule.set for quota-refresh (300s), got %+v", sets)
	}

	// Seed a provider and verify plugin.scheduleFired triggers a refresh.
	_ = store.SaveProviderSecrets(ctx, host, "p1", map[string]string{"c1": "sk-sched-key-1111"})
	eng.mu.Lock()
	eng.state.Providers = []store.ProviderRecord{
		{
			ID:       "p1",
			Name:     "ScheduledRelay",
			BaseURL:  "https://sched.example/v1",
			Protocol: store.ProtocolOpenAI,
			Credentials: []store.CredentialRecord{
				{ID: "c1", Label: "Key 1", MaskedHint: "sk-•••1111", Enabled: true, ConnectionState: "untested"},
			},
		},
	}
	eng.mu.Unlock()

	eng.HandleScheduleFired(ctx, hostScheduleRefreshID, "2026-12-09T06:00:00Z", 12)

	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		prober.mu.Lock()
		n := len(prober.probedKeys)
		prober.mu.Unlock()
		if n > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	prober.mu.Lock()
	probedCount := len(prober.probedKeys)
	prober.mu.Unlock()
	if probedCount == 0 {
		t.Fatal("expected HandleScheduleFired to trigger RefreshAll and probe provider")
	}

	eng.Stop()
}

func TestVisualVocabularyAndPopoverFourCardPrioritization(t *testing.T) {
	host := newFakeHost()
	eng := NewEngine(host, nil, nil)
	eng.EnsureLoaded(context.Background())
	eng.ApplyHostCapabilities([]string{"ui.rings", "ui.visual", "ui.bentoMetrics"})

	// Seed 6 providers: p5 is pinned focus target, p6 is critical low quota (<15%).
	eng.mu.Lock()
	eng.state.Focus = store.FocusTarget{Kind: "provider", ProviderID: "p5"}
	eng.state.Providers = []store.ProviderRecord{
		{
			ID: "p1", Name: "PointsOne", BaseURL: "https://p1.example/v1",
			Credentials: []store.CredentialRecord{{ID: "c1", Enabled: true, Quotas: []store.QuotaItem{{Kind: store.QuotaKindPoints, Amount: 4_500_000}}}},
		},
		{
			ID: "p2", Name: "MoneyTwo", BaseURL: "https://p2.example/v1",
			Credentials: []store.CredentialRecord{{ID: "c2", Enabled: true, Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 20}}}},
		},
		{
			ID: "p3", Name: "MoneyThree", BaseURL: "https://p3.example/v1",
			Credentials: []store.CredentialRecord{{ID: "c3", Enabled: true, Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 30}}}},
		},
		{
			ID: "p4", Name: "MoneyFour", BaseURL: "https://p4.example/v1",
			Credentials: []store.CredentialRecord{{ID: "c4", Enabled: true, Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 40}}}},
		},
		{
			ID: "p5", Name: "PinnedFive", BaseURL: "https://p5.example/v1",
			Credentials: []store.CredentialRecord{{ID: "c5", Enabled: true, Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 50}}}},
		},
		{
			ID: "p6", Name: "CriticalSix", BaseURL: "https://p6.example/v1",
			Credentials: []store.CredentialRecord{{ID: "c6", Enabled: true, Quotas: []store.QuotaItem{{Kind: store.QuotaKindPercent, Window: "fiveHour", Amount: 8}}}},
		},
	}
	eng.mu.Unlock()

	// 1. Main page sets explicit Unit on points card under ui.visual, and exposes 2 header actions (Add + Scan Local).
	page := eng.RenderPage()
	if len(page.HeaderActions) != 2 || page.HeaderActions[0].ID != "provider.add" || page.HeaderActions[1].ID != "scan.localAPIs" {
		t.Fatalf("expected 2 header actions [provider.add, scan.localAPIs], got %+v", page.HeaderActions)
	}
	var foundPointsUnit bool
	for _, b := range page.Blocks {
		if b.Type != "metrics" {
			continue
		}
		for _, item := range b.Items.([]UIMetricItem) {
			if item.ID == "card-provider-p1" && item.Unit == "积分" {
				foundPointsUnit = true
			}
		}
	}
	if !foundPointsUnit {
		t.Fatal("expected explicit Unit='积分' on points card when host advertises ui.visual")
	}

	// 2. Without ui.rings (but with ui.visual), single-period progress card uses visual.form="segments".
	eng.ApplyHostCapabilities([]string{"ui.visual"})
	segPage := eng.RenderPage()
	var foundSegments bool
	for _, b := range segPage.Blocks {
		if b.Type != "metrics" {
			continue
		}
		for _, item := range b.Items.([]UIMetricItem) {
			if item.ID == "card-provider-p6" && item.Visual != nil && item.Visual.Form == "segments" {
				foundSegments = true
			}
		}
	}
	if !foundSegments {
		t.Fatal("expected visual.form='segments' on single-period quota card when ui.visual is active without ui.rings")
	}

	// 3. Popover strictly caps Bento cards to 4 (2x2 one-screen budget) and prioritizes pinned + critical cards!
	eng.ApplyHostCapabilities([]string{"ui.rings", "ui.visual"})
	pop := eng.RenderPopover()
	popItems := pop.Blocks[0].Items.([]UIMetricItem)
	if len(popItems) != 4 {
		t.Fatalf("expected popover capped at 4 cards (2x2), got %d", len(popItems))
	}
	hasPinned, hasCritical := false, false
	for _, it := range popItems {
		if it.ID == "card-provider-p5" {
			hasPinned = true
		}
		if it.ID == "card-provider-p6" {
			hasCritical = true
		}
	}
	if !hasPinned || !hasCritical {
		t.Fatalf("expected popover to prioritize pinned (p5) and critical (p6) cards, got %+v", popItems)
	}
}

func TestSharedAccountQuotaNeverDoublesAndEditPageCanOverride(t *testing.T) {
	ctx := context.Background()
	host := newFakeHost()
	eng := NewEngine(host, nil, nil)
	eng.EnsureLoaded(ctx)

	// DeepSeek official API with 2 keys from the same account (even with 2-cent spend drift between checks).
	ds := store.ProviderRecord{
		ID:       "p-ds",
		Name:     "DeepSeek",
		BaseURL:  "https://api.deepseek.com/v1",
		Protocol: store.ProtocolOpenAI,
		Credentials: []store.CredentialRecord{
			{
				ID: "c1", Label: "Key 1", MaskedHint: "sk-•••00fb", Enabled: true, ConnectionState: "connected",
				LastCheckedAt: "2026-12-09T06:00:00Z",
				Quotas:        []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "CNY", Amount: 15.76}},
			},
			{
				ID: "c2", Label: "Key 2", MaskedHint: "sk-•••0b12", Enabled: true, ConnectionState: "connected",
				LastCheckedAt: "2026-12-09T06:01:00Z",
				Quotas:        []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "CNY", Amount: 15.74}},
			},
		},
	}

	// Auto mode detects api.deepseek.com as account-scoped -> NEVER sums to ¥31.5!
	agg := AggregateProvider(ds)
	if !agg.IsSharedQuota || agg.Summary != "¥15.74" {
		t.Fatalf("expected DeepSeek shared single balance '¥15.74', got shared=%v summary=%q", agg.IsSharedQuota, agg.Summary)
	}

	// NewAPI /api/user/self (QuotaScopeAccount) also shares; /api/usage/token (QuotaScopeKey) sums!
	selfRelay := store.ProviderRecord{
		ID: "p-self", Name: "SelfRelay", BaseURL: "https://relay.example/v1",
		Credentials: []store.CredentialRecord{
			{ID: "c1", Enabled: true, QuotaScope: store.QuotaScopeAccount, Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 50}}},
			{ID: "c2", Enabled: true, QuotaScope: store.QuotaScopeAccount, Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 50}}},
		},
	}
	if a := AggregateProvider(selfRelay); !a.IsSharedQuota || a.Summary != "$50" {
		t.Fatalf("expected account-scoped relay shared '$50', got shared=%v summary=%q", a.IsSharedQuota, a.Summary)
	}
	tokenRelay := store.ProviderRecord{
		ID: "p-tok", Name: "TokenRelay", BaseURL: "https://relay2.example/v1",
		Credentials: []store.CredentialRecord{
			{ID: "c1", Enabled: true, QuotaScope: store.QuotaScopeKey, Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 50}}},
			{ID: "c2", Enabled: true, QuotaScope: store.QuotaScopeKey, Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 50}}},
		},
	}
	if a := AggregateProvider(tokenRelay); a.IsSharedQuota || a.Summary != "$100" {
		t.Fatalf("expected key-scoped relay sum '$100', got shared=%v summary=%q", a.IsSharedQuota, a.Summary)
	}

	// User can see shared badge on Bento card & switch aggregation mode in Provider Edit Page.
	eng.mu.Lock()
	eng.state.Providers = []store.ProviderRecord{ds}
	eng.mu.Unlock()

	pageDoc := eng.RenderPage()
	var sawSharedCardBadge, sawSharedDirSub bool
	for _, b := range pageDoc.Blocks {
		if b.Type == "metrics" {
			for _, it := range b.Items.([]UIMetricItem) {
				if it.ID == "card-provider-p-ds" && it.Value == "¥15.74" && it.Badge == "共享额度" {
					sawSharedCardBadge = true
				}
			}
		}
		if b.ID == "subscriptions-directory" {
			for _, r := range b.Rows {
				if r.ID == "dir-provider-p-ds" && strings.Contains(r.Subtitle, "共享额度") {
					sawSharedDirSub = true
				}
			}
		}
	}
	if !sawSharedCardBadge || !sawSharedDirSub {
		t.Fatalf("expected DeepSeek shared quota badge & directory subtitle, got %+v", pageDoc.Blocks)
	}

	openEdit, _ := json.Marshal(map[string]any{"focusKind": "provider", "providerId": "p-ds"})
	editDoc := eng.HandleAction(ctx, "edit.open", openEdit)
	var sawAggRow bool
	for _, b := range editDoc.Blocks {
		if b.ID == "edit-provider-info" {
			for _, r := range b.Rows {
				if r.ID == "edit-provider-aggregation" && r.Action != nil && r.Action.ID == "provider.setAggregation" {
					sawAggRow = true
				}
			}
		}
	}
	if !sawAggRow {
		t.Fatalf("expected multi-key aggregation switch row in provider edit page, got %+v", editDoc.Blocks)
	}

	setSum, _ := json.Marshal(map[string]any{"providerId": "p-ds", "values": map[string]any{"mode": "sum"}})
	_ = eng.HandleAction(ctx, "provider.setAggregation", setSum)
	if a := AggregateProvider(eng.state.Providers[0]); a.IsSharedQuota || a.Summary != "¥31.5" {
		t.Fatalf("expected explicit sum mode '¥31.5', got shared=%v summary=%q", a.IsSharedQuota, a.Summary)
	}
}

func TestScanOptionADedupSharedAccountKeysAndDistinguishDifferentAccounts(t *testing.T) {
	ctx := context.Background()
	host := newFakeHost()

	prober := &fakeAPIProber{
		probeResp: func(src config.Source) *gatewayv1.ProbeSourceResponse {
			switch src.APIKey {
			case "sk-ds-shared-key-0b12":
				return &gatewayv1.ProbeSourceResponse{
					Reachable:         true,
					Models:            []string{"deepseek-chat"},
					QuotaBackend:      gatewayv1.QuotaBackend_QUOTA_BACKEND_DEEPSEEK_OFFICIAL,
					QuotaEndpointPath: "/user/balance",
					Quota:             []*gatewayv1.QuotaMetric{{Kind: gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY, AmountDecimal: "15.76", Currency: "CNY"}},
				}
			case "sk-ds-other-acct-9999":
				return &gatewayv1.ProbeSourceResponse{
					Reachable:         true,
					Models:            []string{"deepseek-chat"},
					QuotaBackend:      gatewayv1.QuotaBackend_QUOTA_BACKEND_DEEPSEEK_OFFICIAL,
					QuotaEndpointPath: "/user/balance",
					Quota:             []*gatewayv1.QuotaMetric{{Kind: gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY, AmountDecimal: "200.00", Currency: "CNY"}},
				}
			case "sk-oa-brandnew-1111", "sk-oa-brandnew-2222":
				return &gatewayv1.ProbeSourceResponse{
					Reachable:         true,
					Models:            []string{"gpt-5.4"},
					QuotaBackend:      gatewayv1.QuotaBackend_QUOTA_BACKEND_OPENAI_OFFICIAL,
					QuotaEndpointPath: "/v1/dashboard/billing/credit_grants",
					Quota:             []*gatewayv1.QuotaMetric{{Kind: gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY, AmountDecimal: "25.00", Currency: "USD"}},
				}
			default:
				return &gatewayv1.ProbeSourceResponse{Reachable: true}
			}
		},
	}

	eng := NewEngine(host, nil, prober)
	eng.EnsureLoaded(ctx)

	// Pre-seed DeepSeek with sk-ds-existing-00fb (¥15.76).
	if err := store.SaveProviderSecrets(ctx, host, "p-ds", map[string]string{"c-ds1": "sk-ds-existing-00fb"}); err != nil {
		t.Fatal(err)
	}
	eng.mu.Lock()
	eng.state.Providers = []store.ProviderRecord{
		{
			ID:       "p-ds",
			Name:     "DeepSeek",
			BaseURL:  "https://api.deepseek.com/v1",
			Protocol: store.ProtocolOpenAI,
			Credentials: []store.CredentialRecord{
				{
					ID: "c-ds1", Label: "Key 1", MaskedHint: store.MaskAPIKey("sk-ds-existing-00fb"),
					Enabled: true, ConnectionState: "connected",
					Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "CNY", Amount: 15.76}},
				},
			},
		},
	}
	eng.mu.Unlock()

	// Scenario 1 (user screenshot): DeepSeek has existing sk-•••00fb (¥15.76) + new sk-•••0b12 (¥15.76),
	// AND brand-new OpenAI URL has 2 shared-account keys ($25 each).
	eng.SetLocalAPIScanner(&fakeLocalAPIScanner{
		results: []localsubs.DiscoveredAPIURL{
			{
				BaseURL:  "https://api.deepseek.com/v1",
				Protocol: store.ProtocolOpenAI,
				Sources:  []string{"MiniMax Code", "WorkBuddy"},
				Keys: []localsubs.DiscoveredAPIKey{
					{RawKey: "sk-ds-existing-00fb", MaskedHint: store.MaskAPIKey("sk-ds-existing-00fb"), Sources: []string{"WorkBuddy"}},
					{RawKey: "sk-ds-shared-key-0b12", MaskedHint: store.MaskAPIKey("sk-ds-shared-key-0b12"), Sources: []string{"MiniMax Code"}},
				},
			},
			{
				BaseURL:  "https://api.openai.com/v1",
				Protocol: store.ProtocolOpenAI,
				Sources:  []string{"DSH", "ZCode"},
				Keys: []localsubs.DiscoveredAPIKey{
					{RawKey: "sk-oa-brandnew-1111", MaskedHint: store.MaskAPIKey("sk-oa-brandnew-1111"), Sources: []string{"ZCode"}},
					{RawKey: "sk-oa-brandnew-2222", MaskedHint: store.MaskAPIKey("sk-oa-brandnew-2222"), Sources: []string{"DSH"}},
				},
			},
		},
	})

	scanDoc := selectLegacyImports(t, eng, prober)
	rawJSON, _ := json.Marshal(scanDoc)
	if strings.Contains(string(rawJSON), "31.52") || strings.Contains(string(rawJSON), "$50") {
		t.Fatalf("shared account balances MUST NEVER be doubled in scan view: %s", string(rawJSON))
	}

	var pendingBlock, importedBlock *UIBlock
	for i := range scanDoc.Blocks {
		switch scanDoc.Blocks[i].ID {
		case "scan-candidates-pending":
			pendingBlock = &scanDoc.Blocks[i]
		case "scan-candidates-imported":
			importedBlock = &scanDoc.Blocks[i]
		}
	}
	if pendingBlock == nil || importedBlock == nil {
		t.Fatalf("expected OpenAI in pending and DeepSeek auto-covered in imported, got %+v", scanDoc.Blocks)
	}

	// Option A: DeepSeek MUST be in importedBlock (covered by shared account balance ¥15.76, NOT pending!).
	var foundDSImported, foundDSSharedChild bool
	for _, r := range importedBlock.Rows {
		if strings.Contains(r.Title, "https://api.deepseek.com/v1") && r.Value == "¥15.76" && r.Action == nil {
			foundDSImported = true
		}
		if r.Title == store.MaskAPIKey("sk-ds-shared-key-0b12") && r.Badge == "同账号共享" {
			foundDSSharedChild = true
		}
	}
	if !foundDSImported || !foundDSSharedChild {
		t.Fatalf("expected DeepSeek auto-classified as covered shared account (¥15.76), rows=%+v", importedBlock.Rows)
	}

	// Brand-new OpenAI URL shows $25 (NOT $50), and importing it imports ONLY 1 representative key!
	var oaCandidateID string
	for _, r := range pendingBlock.Rows {
		if r.Title == "https://api.openai.com/v1" {
			if r.Value != "$25" {
				t.Fatalf("expected OpenAI shared balance '$25', got %q", r.Value)
			}
			if pm, ok := r.Action.Payload.(map[string]any); ok {
				oaCandidateID, _ = pm["candidateId"].(string)
			}
		}
	}
	importOA, _ := json.Marshal(map[string]any{"candidateId": oaCandidateID, "values": map[string]any{"name": "OpenAI 官方"}})
	_ = eng.HandleAction(ctx, "scan.importURL", importOA)
	if len(eng.state.Providers) != 2 || len(eng.state.Providers[1].Credentials) != 1 {
		t.Fatalf("expected 1 representative key imported for brand-new shared OpenAI account, got %+v", eng.state.Providers)
	}

	// Scenario 2: Scanning a DeepSeek key with a DIFFERENT balance (¥200 vs ¥15.76) keeps it pending as another account!
	eng.SetLocalAPIScanner(&fakeLocalAPIScanner{
		results: []localsubs.DiscoveredAPIURL{
			{
				BaseURL:  "https://api.deepseek.com/v1",
				Protocol: store.ProtocolOpenAI,
				Sources:  []string{"DSH"},
				Keys: []localsubs.DiscoveredAPIKey{
					{RawKey: "sk-ds-other-acct-9999", MaskedHint: store.MaskAPIKey("sk-ds-other-acct-9999"), Sources: []string{"DSH"}},
				},
			},
		},
	})
	diffDoc := selectLegacyImports(t, eng, prober)
	var dsDiffCandID string
	for _, b := range diffDoc.Blocks {
		if b.ID == "scan-candidates-pending" {
			for _, r := range b.Rows {
				if r.Title == "https://api.deepseek.com/v1" && r.Badge == "疑似另一账号" {
					if pm, ok := r.Action.Payload.(map[string]any); ok {
						dsDiffCandID, _ = pm["candidateId"].(string)
					}
				}
			}
		}
	}
	if dsDiffCandID == "" {
		t.Fatalf("expected distinct-balance DeepSeek key to stay in pending list, got %+v", diffDoc.Blocks)
	}
	mergeDiff, _ := json.Marshal(map[string]any{"candidateId": dsDiffCandID, "values": map[string]any{"name": "DeepSeek"}})
	_ = eng.HandleAction(ctx, "scan.importURL", mergeDiff)
	if agg := AggregateProvider(eng.state.Providers[0]); agg.Summary != "¥215.76" {
		t.Fatalf("expected merging distinct-balance DeepSeek account to switch to sum '¥215.76', got %q", agg.Summary)
	}
	eng.Stop()
}

func TestCodexPlanDisplayAndFreePlanHidden(t *testing.T) {
	ctx := context.Background()
	host := newFakeHost()

	// 1. Free-tier Codex subscription -> completely hidden everywhere (page, popover, menu bar, badge).
	freeEmail := "fr***@example.com"
	freeEng := NewEngine(host, fakeCodexReader{
		resp: codex.ReadResponse{
			Status: "available", // even if a reader returned available + planType="free", engine must hide it!
			Account: &codex.AccountPayload{
				MaskedEmail: &freeEmail,
				PlanType:    "free",
				Quota: []codex.QuotaMetric{
					{RemainingPercent: &codex.RemainingPercentPayload{Window: codex.WindowFiveHour, Amount: 100}},
				},
			},
		},
	}, nil)
	freeEng.EnsureLoaded(ctx)
	freeEng.ApplyHostCapabilities([]string{"ui.rings"})
	freeEng.RefreshCodex(ctx)

	if freeEng.state.Codex.Status != "freePlan" || isCodexVisible(freeEng.state.Codex) {
		t.Fatalf("expected free Codex hidden with status=freePlan, got %+v", freeEng.state.Codex)
	}
	freePageJSON, _ := json.Marshal(freeEng.RenderPage())
	if strings.Contains(string(freePageJSON), "card-codex") || strings.Contains(string(freePageJSON), "dir-codex") {
		t.Fatalf("free Codex must not render card or directory row: %s", string(freePageJSON))
	}
	freePopJSON, _ := json.Marshal(freeEng.RenderPopover())
	if strings.Contains(string(freePopJSON), "card-codex") {
		t.Fatalf("free Codex must not render in popover: %s", string(freePopJSON))
	}
	freeMB := freeEng.RenderMenuBar()
	if strings.Contains(freeMB.StandardText, "Codex") {
		t.Fatalf("free Codex must not render in menu bar: %+v", freeMB)
	}

	// 2. Paid Codex Pro subscription -> visible with "Codex Pro" title on card (even when pinned!), directory, menu bar, and edit page!
	proEmail := "pr***@example.com"
	proEng := NewEngine(host, fakeCodexReader{
		resp: codex.ReadResponse{
			Status: "available",
			Account: &codex.AccountPayload{
				MaskedEmail: &proEmail,
				PlanType:    "pro",
				Quota: []codex.QuotaMetric{
					{RemainingPercent: &codex.RemainingPercentPayload{Window: codex.WindowFiveHour, Amount: 90}},
					{RemainingPercent: &codex.RemainingPercentPayload{Window: codex.WindowSevenDay, Amount: 80}},
				},
			},
		},
	}, nil)
	proEng.EnsureLoaded(ctx)
	proEng.ApplyHostCapabilities([]string{"ui.rings"})
	proEng.RefreshCodex(ctx)

	proPage := proEng.RenderPage()
	var sawCardPlanTitle, sawDirPlan bool
	for _, b := range proPage.Blocks {
		if b.Type == "metrics" {
			for _, it := range b.Items.([]UIMetricItem) {
				if it.ID == "card-codex-rings" && it.Label == "Codex Pro" {
					sawCardPlanTitle = true
				}
			}
		}
		if b.ID == "subscriptions-directory" {
			for _, r := range b.Rows {
				if r.ID == "dir-codex" && r.Title == "Codex Pro" {
					sawDirPlan = true
				}
			}
		}
	}
	if !sawCardPlanTitle || !sawDirPlan {
		t.Fatalf("expected Codex Pro label on card (even when pinned) and directory row, got %+v", proPage.Blocks)
	}
	proMB := proEng.RenderMenuBar()
	if !strings.Contains(proMB.DetailedText, "Codex Pro") || !strings.Contains(proMB.Tooltip, "Codex Pro") {
		t.Fatalf("expected Codex Pro in menu bar detailed text & tooltip, got %+v", proMB)
	}

	openCodexEdit, _ := json.Marshal(map[string]any{"focusKind": "codex"})
	codexEditDoc := proEng.HandleAction(ctx, "edit.open", openCodexEdit)
	if codexEditDoc.Title != "Codex Pro" {
		t.Fatalf("expected edit page title 'Codex Pro', got %q", codexEditDoc.Title)
	}
	var sawEditPlanRow bool
	for _, b := range codexEditDoc.Blocks {
		if b.ID == "edit-codex-info" {
			for _, r := range b.Rows {
				if r.ID == "edit-codex-plan" && r.Value == "Pro" {
					sawEditPlanRow = true
				}
			}
		}
	}
	if !sawEditPlanRow {
		t.Fatalf("expected Plan=Pro row on Codex edit page, got %+v", codexEditDoc.Blocks)
	}
}

// Exercise the same per-URL validation step as a submitted import, then
// inspect the tree before commit to test shared balances and masked rows.
func selectLegacyImports(t *testing.T, e *Engine, p *fakeAPIProber) PageDocument {
	t.Helper()
	ctx := context.Background()
	before := len(p.probedKeys)
	e.HandleAction(ctx, "scan.localAPIs", nil)
	e.wg.Wait()
	if len(p.probedKeys) != before {
		t.Fatal("discovery sent a candidate before selection")
	}
	for _, c := range e.scanSession.Candidates {
		if c.hasPendingImport() && !e.prepareLegacyScanImport(ctx, c.CandidateID) {
			t.Fatal("no result for selected import")
		}
	}
	return e.RenderPage()
}
