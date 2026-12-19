package service

import (
	"context"
	"encoding/json"
	"strings"
	"sync"
	"testing"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/codex"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/hostrpc"
	"aibro.plugins/ai-subscriptions/internal/store"
)

type fakeHostClient struct {
	mu                 sync.Mutex
	secrets            map[string]string
	storage            map[string]json.RawMessage
	legacyExport       *hostrpc.LegacyProvidersExport
	legacyExportCalled int
	scheduleSets       []hostrpc.ScheduleSetRequest
	scheduleCancels    []string
	scheduleList       []hostrpc.ScheduleListItem
	scheduleListErr    error
	scheduleListCalls  int
	menuBarPushes      []MenuBarPayload
	invalidates        int
	invalidateTargets  []string
	badges             []any
	logs               []string
}

func newFakeHost() *fakeHostClient {
	return &fakeHostClient{
		secrets: make(map[string]string),
		storage: make(map[string]json.RawMessage),
	}
}

func (f *fakeHostClient) SecretGet(_ context.Context, key string) (string, bool, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	v, ok := f.secrets[key]
	return v, ok, nil
}

func (f *fakeHostClient) SecretSet(_ context.Context, key, value string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.secrets[key] = value
	return nil
}

func (f *fakeHostClient) SecretDelete(_ context.Context, key string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	delete(f.secrets, key)
	return nil
}

func (f *fakeHostClient) SecretList(_ context.Context) ([]string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	keys := make([]string, 0, len(f.secrets))
	for k := range f.secrets {
		keys = append(keys, k)
	}
	return keys, nil
}

func (f *fakeHostClient) KeychainImportOnce(_ context.Context, _, _, vaultKey string, _ bool) (*hostrpc.KeychainImportResult, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if _, ok := f.secrets[vaultKey]; ok {
		return &hostrpc.KeychainImportResult{Imported: true, VaultKey: vaultKey, Reason: "alreadyInVault"}, nil
	}
	return &hostrpc.KeychainImportResult{Imported: false, VaultKey: vaultKey, Reason: "notFound"}, nil
}

func (f *fakeHostClient) StorageGet(_ context.Context, key string, dst any) (bool, error) {
	f.mu.Lock()
	raw, ok := f.storage[key]
	f.mu.Unlock()
	if !ok {
		return false, nil
	}
	if dst != nil {
		if err := json.Unmarshal(raw, dst); err != nil {
			return false, err
		}
	}
	return true, nil
}

func (f *fakeHostClient) StorageSet(_ context.Context, key string, value any) error {
	raw, err := json.Marshal(value)
	if err != nil {
		return err
	}
	f.mu.Lock()
	f.storage[key] = raw
	f.mu.Unlock()
	return nil
}

func (f *fakeHostClient) StorageDelete(_ context.Context, key string) error {
	f.mu.Lock()
	delete(f.storage, key)
	f.mu.Unlock()
	return nil
}

func (f *fakeHostClient) ExportLegacyProviders(_ context.Context) (*hostrpc.LegacyProvidersExport, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.legacyExportCalled++
	if f.legacyExport == nil {
		return &hostrpc.LegacyProvidersExport{}, nil
	}
	return f.legacyExport, nil
}

func (f *fakeHostClient) ScheduleSet(_ context.Context, req hostrpc.ScheduleSetRequest) error {
	f.mu.Lock()
	f.scheduleSets = append(f.scheduleSets, req)
	f.mu.Unlock()
	return nil
}

func (f *fakeHostClient) ScheduleCancel(_ context.Context, id string) error {
	f.mu.Lock()
	f.scheduleCancels = append(f.scheduleCancels, id)
	f.mu.Unlock()
	return nil
}

func (f *fakeHostClient) ScheduleList(_ context.Context) ([]hostrpc.ScheduleListItem, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.scheduleListCalls++
	if f.scheduleListErr != nil {
		return nil, f.scheduleListErr
	}
	return append([]hostrpc.ScheduleListItem(nil), f.scheduleList...), nil
}

func (f *fakeHostClient) PushMenuBar(payload any) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if p, ok := payload.(MenuBarPayload); ok {
		f.menuBarPushes = append(f.menuBarPushes, p)
	}
}

func (f *fakeHostClient) InvalidateUI(target string) {
	f.mu.Lock()
	f.invalidates++
	f.invalidateTargets = append(f.invalidateTargets, target)
	f.mu.Unlock()
}

func (f *fakeHostClient) PushBadge(badge any) {
	f.mu.Lock()
	f.badges = append(f.badges, badge)
	f.mu.Unlock()
}

func (f *fakeHostClient) Log(_, msg string) {
	f.mu.Lock()
	f.logs = append(f.logs, msg)
	f.mu.Unlock()
}

type fakeCodexReader struct {
	resp codex.ReadResponse
}

func (f fakeCodexReader) Read(_ context.Context) codex.ReadResponse {
	return f.resp
}

type fakeAPIProber struct {
	mu           sync.Mutex
	probeResp    func(src config.Source) *gatewayv1.ProbeSourceResponse
	verifyResp   func(src config.Source) *gatewayv1.ProbeSourceResponse
	probedKeys   []string
	verifiedKeys []string
}

func (f *fakeAPIProber) ProbeWithQuotaHint(_ context.Context, src config.Source, _ bool, _ *gatewayv1.QuotaProbeHint) *gatewayv1.ProbeSourceResponse {
	f.mu.Lock()
	f.probedKeys = append(f.probedKeys, src.APIKey)
	fn := f.probeResp
	f.mu.Unlock()
	if fn != nil {
		return fn(src)
	}
	return &gatewayv1.ProbeSourceResponse{
		Reachable: true,
		Models:    []string{"gpt-5.4", "deepseek-chat"},
		Quota: []*gatewayv1.QuotaMetric{
			{
				Kind:          gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY,
				AmountDecimal: "12.5",
				Currency:      "USD",
			},
		},
	}
}

func (f *fakeAPIProber) VerifyInvocation(_ context.Context, src config.Source) *gatewayv1.ProbeSourceResponse {
	f.mu.Lock()
	f.verifiedKeys = append(f.verifiedKeys, src.APIKey)
	fn := f.verifyResp
	f.mu.Unlock()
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
				LatencyMs:  240,
			},
		},
	}
}

func TestEngineRequiresUserNameAndSupportsMultipleEncryptedKeysPerURL(t *testing.T) {
	host := newFakeHost()
	email := "le***@example.com"
	cx := fakeCodexReader{
		resp: codex.ReadResponse{
			Status: "available",
			Account: &codex.AccountPayload{
				MaskedEmail: &email,
				Quota: []codex.QuotaMetric{
					{RemainingPercent: &codex.RemainingPercentPayload{Window: codex.WindowFiveHour, Amount: 88}},
					{RemainingPercent: &codex.RemainingPercentPayload{Window: codex.WindowSevenDay, Amount: 76}},
				},
				LastCheckedAt: codex.ISO8601Date(time.Date(2026, 12, 6, 1, 0, 0, 0, time.UTC)),
			},
		},
	}
	prober := &fakeAPIProber{}
	eng := NewEngine(host, cx, prober)
	t.Cleanup(eng.Stop)
	eng.RefreshCodex(context.Background())

	// 1. Reject adding URL without explicit user-provided name.
	badPayload, _ := json.Marshal(map[string]any{
		"values": map[string]any{
			"name":    "   ",
			"baseURL": "https://api.example.com/v1",
			"apiKey":  "sk-secret-key-0001",
		},
	})
	doc := eng.HandleAction(context.Background(), "provider.add", badPayload)
	if len(eng.state.Providers) != 0 {
		t.Fatalf("expected 0 providers when name is blank, got %d", len(eng.state.Providers))
	}
	if len(doc.Blocks) == 0 || doc.Blocks[0].Type != "callout" || !strings.Contains(doc.Blocks[0].Message, "输入名称") {
		t.Fatalf("expected naming validation callout, got %+v", doc.Blocks)
	}

	// 2. Add named URL with 3 keys (1 in SecretField + 2 in multiline + 1 duplicate).
	addPayload, _ := json.Marshal(map[string]any{
		"values": map[string]any{
			"name":          "团队中转站",
			"baseURL":       "api.example.com/v1/chat/completions",
			"apiKey":        "sk-secret-key-0001",
			"extraKeys":     "sk-secret-key-0002\nsk-secret-key-0001\nsk-secret-key-0003",
			"selectedModel": "gpt-5.4",
		},
	})
	doc = eng.HandleAction(context.Background(), "provider.add", addPayload)
	eng.wg.Wait() // wait for background probes to finish

	if len(eng.state.Providers) != 1 {
		t.Fatalf("expected 1 provider, got %d", len(eng.state.Providers))
	}
	p := eng.state.Providers[0]
	if p.Name != "团队中转站" {
		t.Fatalf("unexpected provider name: %q", p.Name)
	}
	if p.BaseURL != "https://api.example.com/v1" {
		t.Fatalf("unexpected normalized URL: %q", p.BaseURL)
	}
	if len(p.Credentials) != 3 {
		t.Fatalf("expected 3 deduplicated keys under same URL, got %d", len(p.Credentials))
	}

	// Verify ZERO plaintext keys appear in host.storage or rendered UI!
	storageRaw := string(host.storage[store.StateStorageKey])
	for _, secret := range []string{"sk-secret-key-0001", "sk-secret-key-0002", "sk-secret-key-0003"} {
		if strings.Contains(storageRaw, secret) {
			t.Fatalf("plaintext secret %q leaked into host.storage!", secret)
		}
	}
	renderedJSON, _ := json.Marshal(eng.RenderPage())
	if strings.Contains(string(renderedJSON), "sk-secret-key-0001") {
		t.Fatal("plaintext secret leaked into declarative page JSON!")
	}
	// Verify all 3 secrets live in host AES-GCM secrets vault under provider_keys:<id>.
	vaultRaw, ok := host.secrets[store.ProviderVaultKey(p.ID)]
	if !ok || !strings.Contains(vaultRaw, "sk-secret-key-0003") {
		t.Fatalf("expected encrypted secrets in host vault, got ok=%v", ok)
	}

	// Verify aggregated quota across 3 keys ($12.5 * 3 = $37.5).
	agg := AggregateProvider(eng.state.Providers[0])
	if agg.Summary != "$37.5" {
		t.Fatalf("expected aggregated USD sum '$37.5', got %q", agg.Summary)
	}

	// 3. Append 1 more key to the SAME URL via provider.addKeys (skipping duplicate).
	appendPayload, _ := json.Marshal(map[string]any{
		"providerId": p.ID,
		"values": map[string]any{
			"apiKey":    "sk-secret-key-0004",
			"extraKeys": "sk-secret-key-0002", // duplicate of existing key in vault
		},
	})
	_ = eng.HandleAction(context.Background(), "provider.addKeys", appendPayload)
	eng.wg.Wait()
	if len(eng.state.Providers[0].Credentials) != 4 {
		t.Fatalf("expected 4 keys after appending unique key, got %d", len(eng.state.Providers[0].Credentials))
	}

	// 4. Explicit invocation verification + switch menu bar focus to Key 1.
	firstCredID := eng.state.Providers[0].Credentials[0].ID
	verifyPayload, _ := json.Marshal(map[string]any{
		"providerId":   p.ID,
		"credentialId": firstCredID,
		"values": map[string]any{
			"enabled":   true,
			"operation": "verify",
		},
	})
	_ = eng.HandleAction(context.Background(), "credential.manage", verifyPayload)
	if eng.state.Providers[0].Credentials[0].InvocationState != "verified" {
		t.Fatalf("expected verified invocation state, got %q", eng.state.Providers[0].Credentials[0].InvocationState)
	}

	// Switch focus to provider (even via legacy focusKind="credential") and verify MenuBar displays the summed multi-key balance ($37.5).
	focusPayload, _ := json.Marshal(map[string]any{
		"focusKind":    "credential",
		"providerId":   p.ID,
		"credentialId": firstCredID,
	})
	_ = eng.HandleAction(context.Background(), "focus.set", focusPayload)

	mb := eng.RenderMenuBar()
	if mb.PluginID != PluginID || mb.CompactText != "$50" || !strings.Contains(mb.StandardText, "团队中转站") || !strings.Contains(mb.StandardText, "$50") {
		t.Fatalf("unexpected focused API menu bar payload (expected summed $50 across 4 keys): %+v", mb)
	}
	if !strings.Contains(mb.DetailedText, "4 Key") {
		t.Fatalf("expected multi-key count in DetailedText, got %q", mb.DetailedText)
	}

	// Switch focus back to Codex and verify MenuBar shows Codex 76% + 5H 88%.
	codexFocus, _ := json.Marshal(map[string]any{"focusKind": "codex"})
	_ = eng.HandleAction(context.Background(), "focus.set", codexFocus)
	mbCodex := eng.RenderMenuBar()
	if mbCodex.CompactText != "76%" || !strings.Contains(mbCodex.DetailedText, "5H 88%") {
		t.Fatalf("unexpected Codex menu bar payload: %+v", mbCodex)
	}

	// Verify popover stays within host 8-block limit and never emits modal forms.
	pop := eng.RenderPopover()
	if len(pop.Blocks) == 0 || len(pop.Blocks) > 8 {
		t.Fatalf("unexpected popover block count: %d", len(pop.Blocks))
	}
	popJSON, _ := json.Marshal(pop)
	if strings.Contains(string(popJSON), `"form"`) {
		t.Fatal("popover must not include modal form actions")
	}

	// 5. Unchecked confirmation toggle preserves provider and secrets.
	cancelDelPayload, _ := json.Marshal(map[string]any{
		"providerId": p.ID,
		"values":     map[string]any{"confirm": false},
	})
	_ = eng.HandleAction(context.Background(), "provider.delete", cancelDelPayload)
	if len(eng.state.Providers) != 1 {
		t.Fatalf("expected provider retained when confirm=false, got %d", len(eng.state.Providers))
	}

	// 6. Delete provider with confirm=true wipes encrypted vault entry completely.
	delPayload, _ := json.Marshal(map[string]any{
		"providerId": p.ID,
		"values":     map[string]any{"confirm": true},
	})
	_ = eng.HandleAction(context.Background(), "provider.delete", delPayload)
	if len(eng.state.Providers) != 0 {
		t.Fatalf("expected 0 providers after delete, got %d", len(eng.state.Providers))
	}
	if _, exists := host.secrets[store.ProviderVaultKey(p.ID)]; exists {
		t.Fatal("expected host secrets vault entry to be wiped on provider deletion")
	}
}

func TestEngineEditProviderRenameMergeSameURLAndSingleKeyDelete(t *testing.T) {
	host := newFakeHost()
	prober := &fakeAPIProber{}
	eng := NewEngine(host, nil, prober)
	t.Cleanup(eng.Stop)
	eng.ApplyOptions(map[string]any{"enableCodex": false})

	addOne, _ := json.Marshal(map[string]any{
		"values": map[string]any{
			"name":    "个人主站",
			"baseURL": "https://api.openai.com/v1",
			"apiKey":  "sk-key-alpha-1111",
		},
	})
	_ = eng.HandleAction(context.Background(), "provider.add", addOne)
	eng.wg.Wait()
	if len(eng.state.Providers) != 1 {
		t.Fatalf("expected 1 provider, got %d", len(eng.state.Providers))
	}
	pid := eng.state.Providers[0].ID

	// Adding same URL via provider.add merges into existing URL pool while keeping user's name.
	addDupURL, _ := json.Marshal(map[string]any{
		"values": map[string]any{
			"name":    "会被忽略的新名",
			"baseURL": "api.openai.com/v1/chat/completions",
			"apiKey":  "sk-key-beta-2222",
		},
	})
	_ = eng.HandleAction(context.Background(), "provider.add", addDupURL)
	eng.wg.Wait()
	if len(eng.state.Providers) != 1 || eng.state.Providers[0].Name != "个人主站" || len(eng.state.Providers[0].Credentials) != 2 {
		t.Fatalf("expected merged pool under original user name, got %+v", eng.state.Providers)
	}

	// Rename rejects blank name.
	badRename, _ := json.Marshal(map[string]any{
		"providerId": pid,
		"values": map[string]any{
			"name":    "   ",
			"baseURL": "https://api.openai.com/v1",
		},
	})
	_ = eng.HandleAction(context.Background(), "provider.edit", badRename)
	if eng.state.Providers[0].Name != "个人主站" {
		t.Fatalf("expected name unchanged on blank edit, got %q", eng.state.Providers[0].Name)
	}

	// Valid rename preserves keys and updates name.
	goodRename, _ := json.Marshal(map[string]any{
		"providerId": pid,
		"values": map[string]any{
			"name":    "生产 OpenAI 池",
			"baseURL": "https://api.openai.com/v1",
		},
	})
	_ = eng.HandleAction(context.Background(), "provider.edit", goodRename)
	if eng.state.Providers[0].Name != "生产 OpenAI 池" {
		t.Fatalf("expected renamed provider, got %q", eng.state.Providers[0].Name)
	}

	// Delete a single key removes only that key from vault and state.
	secondCredID := eng.state.Providers[0].Credentials[1].ID
	delOneKey, _ := json.Marshal(map[string]any{
		"providerId":   pid,
		"credentialId": secondCredID,
		"values":       map[string]any{"operation": "delete"},
	})
	_ = eng.HandleAction(context.Background(), "credential.manage", delOneKey)
	if len(eng.state.Providers[0].Credentials) != 1 {
		t.Fatalf("expected 1 remaining key, got %d", len(eng.state.Providers[0].Credentials))
	}
	vaultJSON := host.secrets[store.ProviderVaultKey(pid)]
	if strings.Contains(vaultJSON, "sk-key-beta-2222") || !strings.Contains(vaultJSON, "sk-key-alpha-1111") {
		t.Fatalf("unexpected vault content after single-key delete: %s", vaultJSON)
	}
}

func TestAggregateProviderNeverCombinesIncompatibleUnitsOrMissingReadings(t *testing.T) {
	// Incompatible currencies: USD + CNY must not be summed.
	pMixed := store.ProviderRecord{
		Name: "混币服务",
		Credentials: []store.CredentialRecord{
			{ID: "1", Enabled: true, Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 10}}},
			{ID: "2", Enabled: true, Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "CNY", Amount: 50}}},
		},
	}
	if agg := AggregateProvider(pMixed); agg.Summary != "口径不一致" {
		t.Fatalf("expected '口径不一致', got %q", agg.Summary)
	}

	// Partial readings: missing key must not be treated as 0.
	pPartial := store.ProviderRecord{
		Name: "部分已读",
		Credentials: []store.CredentialRecord{
			{ID: "1", Enabled: true, Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 10}}},
			{ID: "2", Enabled: true, Quotas: nil},
		},
	}
	if agg := AggregateProvider(pPartial); agg.Summary != "1/2 已读" {
		t.Fatalf("expected '1/2 已读', got %q", agg.Summary)
	}

	// Percent windows take minimum across keys in pool.
	pPct := store.ProviderRecord{
		Name: "周期池",
		Credentials: []store.CredentialRecord{
			{ID: "1", Enabled: true, Quotas: []store.QuotaItem{{Kind: store.QuotaKindPercent, Window: "fiveHour", Amount: 80}}},
			{ID: "2", Enabled: true, Quotas: []store.QuotaItem{{Kind: store.QuotaKindPercent, Window: "fiveHour", Amount: 35}}},
		},
	}
	if agg := AggregateProvider(pPct); agg.Summary != "5H 35%" {
		t.Fatalf("expected '5H 35%%', got %q", agg.Summary)
	}
}

func TestBentoSmallCardsZeroHeroMultiRingAndMoneyCards(t *testing.T) {
	host := newFakeHost()
	fiveH := 82.0
	sevenD := 76.0
	eng := NewEngine(host, nil, nil)
	eng.EnsureLoaded(context.Background())
	eng.mu.Lock()
	eng.state.Codex = store.CodexSnapshot{
		Status:          "available",
		MaskedEmail:     "ze***@gmail.com",
		FiveHourPercent: &fiveH,
		SevenDayPercent: &sevenD,
	}
	eng.state.Providers = []store.ProviderRecord{
		{
			ID:       "p-money",
			Name:     "Iiiiitoken",
			BaseURL:  "https://api.iiiiitoken.com/v1",
			Protocol: store.ProtocolOpenAI,
			Expanded: true,
			Credentials: []store.CredentialRecord{
				{
					ID: "c-m1", Label: "Key 1", MaskedHint: "sk-•••1111", Enabled: true, ConnectionState: "connected",
					Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 12.5}},
				},
			},
		},
		{
			ID:       "p-period",
			Name:     "MiniMax 订阅",
			BaseURL:  "https://api.minimaxi.com/v1",
			Protocol: store.ProtocolOpenAI,
			Credentials: []store.CredentialRecord{
				{
					ID: "c-p1", Label: "Key 1", MaskedHint: "sk-•••2222", Enabled: true, ConnectionState: "connected",
					Quotas: []store.QuotaItem{
						{Kind: store.QuotaKindPercent, Window: "fiveHour", Amount: 90},
						{Kind: store.QuotaKindPercent, Window: "daily", Amount: 64},
						{Kind: store.QuotaKindPercent, Window: "sevenDay", Amount: 52},
						{Kind: store.QuotaKindPercent, Window: "monthly", Amount: 41},
					},
				},
			},
		},
	}
	eng.mu.Unlock()

	// 1. Default host (no ui.rings): ZERO hero, ZERO list, ZERO bars (柱形),
	//    multi-period API renders as compact multi-column numeric small cards (no truncation!).
	page := eng.RenderPage()
	pop := eng.RenderPopover()
	var periodGroupFound bool
	for _, b := range append(page.Blocks, pop.Blocks...) {
		if b.Type == "hero" {
			t.Fatalf("found forbidden hero wide bar block: %s", b.ID)
		}
		if b.Type == "list" && b.ID != "subscriptions-directory" {
			t.Fatalf("found unexpected list block: %s", b.ID)
		}
		if b.Type == "bars" {
			t.Fatalf("found forbidden vertical bars block (user requested zero bars): %s", b.ID)
		}
		if b.Type == "metrics" && b.ID == "card-periods-p-period" {
			periodGroupFound = true
			pItems := b.Items.([]UIMetricItem)
			if len(pItems) != 4 {
				t.Fatalf("expected 4 period small cards (5H, 日, 周, 月), got %d", len(pItems))
			}
		}
	}
	if !periodGroupFound {
		t.Fatal("expected multi-period API service to render as compact numeric small cards on non-ring host")
	}
	if len(page.Blocks) == 0 || page.Blocks[0].Type != "metrics" {
		t.Fatalf("expected leading Bento metrics block, got %+v", page.Blocks)
	}
	items := page.Blocks[0].Items.([]UIMetricItem)
	if len(items) < 3 {
		t.Fatalf("expected >= 3 Bento small cards on main page (Codex 5H, Codex 周, Iiiiitoken), got %d", len(items))
	}
	var moneyCardFound bool
	for _, item := range items {
		if len(item.Rings) > 0 {
			t.Fatalf("must not emit rings when host lacks ui.rings capability: %+v", item)
		}
		if item.ID == "card-provider-p-money" {
			moneyCardFound = true
			if item.Progress != nil {
				t.Fatalf("monetary small metric card must not have progress bar: %+v", item)
			}
			if item.Value != "$12.5" {
				t.Fatalf("unexpected monetary card value: %q", item.Value)
			}
		}
	}
	if !moneyCardFound {
		t.Fatal("expected monetary API service small card in Bento overview")
	}

	// 2. Host advertising ui.rings: Codex emits 2 rings (5H/周) and MiniMax emits 4 rings (5H/日/周/月) in Bento cards!
	eng.ApplyHostCapabilities([]string{"ui.rings"})
	ringPage := eng.RenderPage()
	ringItems := ringPage.Blocks[0].Items.([]UIMetricItem)
	var codexRings, minimaxRings int
	for _, item := range ringItems {
		switch item.ID {
		case "card-codex-rings":
			codexRings = len(item.Rings)
			if item.Progress != nil {
				t.Fatal("ring card should not duplicate horizontal progress bar")
			}
		case "card-provider-p-period":
			minimaxRings = len(item.Rings)
			if item.Progress != nil {
				t.Fatal("periodic ring card should not duplicate horizontal progress bar")
			}
		case "card-provider-p-money":
			if len(item.Rings) != 0 || item.Progress != nil {
				t.Fatalf("monetary card must stay pure small metric card even with ui.rings: %+v", item)
			}
		}
	}
	if codexRings != 2 {
		t.Fatalf("expected 2 Codex rings (5H, 周), got %d", codexRings)
	}
	if minimaxRings != 4 {
		t.Fatalf("expected 4 periodic rings (5H, 日, 周, 月), got %d", minimaxRings)
	}

	// 3. Unified header manage & focus.next actions work cleanly without any list rows.
	_ = eng.HandleAction(context.Background(), "focus.next", nil)
	if eng.state.Focus.Kind != "provider" || eng.state.Focus.ProviderID != "p-money" {
		t.Fatalf("expected focus.next to cycle to first enabled API provider, got %+v", eng.state.Focus)
	}
	renamePayload, _ := json.Marshal(map[string]any{
		"values": map[string]any{
			"target":         "cred:p-money:c-m1",
			"operation":      "save",
			"enabled":        true,
			"renameProvider": "主站中转",
		},
	})
	_ = eng.HandleAction(context.Background(), "subscription.manage", renamePayload)
	if eng.state.Providers[0].Name != "主站中转" {
		t.Fatalf("expected unified manage rename to update provider name, got %q", eng.state.Providers[0].Name)
	}
}

func TestLegacyProviderMigrationGatedByHostCapability(t *testing.T) {
	host := newFakeHost()
	enabled := true
	host.legacyExport = &hostrpc.LegacyProvidersExport{
		Providers: []hostrpc.LegacyProviderExport{
			{
				Name:     "Iiiiitoken",
				BaseURL:  "https://api.iiiiitoken.com/v1",
				Protocol: "openai",
				Credentials: []hostrpc.LegacyCredentialExport{
					{Label: "Key 1", APIKey: "sk-legacy-secret-0001", Enabled: &enabled, SelectedModel: "gpt-5.4"},
					{Label: "Key 2", APIKey: "sk-legacy-secret-0002", Enabled: &enabled, SelectedModel: "gpt-5.4"},
				},
			},
		},
	}

	eng := NewEngine(host, nil, nil)
	// Without host.legacyProviders capability -> strict no-op, never calls host RPC.
	eng.maybeMigrateLegacyProviders(context.Background())
	if host.legacyExportCalled != 0 || len(eng.state.Providers) != 0 {
		t.Fatalf("expected no migration without host capability, called=%d providers=%d", host.legacyExportCalled, len(eng.state.Providers))
	}

	// With host.legacyProviders capability -> migrates once into AES-GCM secrets vault, zero plaintext in storage.
	eng.ApplyHostCapabilities([]string{"host.legacyProviders"})
	eng.maybeMigrateLegacyProviders(context.Background())
	if host.legacyExportCalled != 1 || len(eng.state.Providers) != 1 || len(eng.state.Providers[0].Credentials) != 2 {
		t.Fatalf("expected 1 migrated provider with 2 keys, called=%d providers=%+v", host.legacyExportCalled, eng.state.Providers)
	}
	if !eng.state.LegacyMigrated {
		t.Fatal("expected LegacyMigrated flag persisted")
	}
	storageRaw := string(host.storage[store.StateStorageKey])
	if strings.Contains(storageRaw, "sk-legacy-secret-0001") {
		t.Fatal("plaintext legacy key leaked into host.storage!")
	}
	pid := eng.state.Providers[0].ID
	if !strings.Contains(host.secrets[store.ProviderVaultKey(pid)], "sk-legacy-secret-0002") {
		t.Fatal("expected legacy keys persisted in encrypted host secrets vault")
	}

	// Second call is idempotent no-op.
	eng.maybeMigrateLegacyProviders(context.Background())
	if host.legacyExportCalled != 1 {
		t.Fatalf("expected one-time migration only, got called=%d", host.legacyExportCalled)
	}
}

func TestBentoGroupingAndCopyDeduplication(t *testing.T) {
	host := newFakeHost()
	eng := NewEngine(host, nil, nil)
	eng.ApplyHostCapabilities([]string{"ui.rings", "ui.bentoMetrics"})

	sevenDay := 76.0
	checkedAt := "2026-12-06T02:12:00Z"
	eng.mu.Lock()
	eng.state.Codex = store.CodexSnapshot{
		Status:          "available",
		MaskedEmail:     "ze***@gmail.com",
		SevenDayPercent: &sevenDay,
		SevenDayResetAt: "2026-12-10T07:26:00Z",
	}
	eng.state.Providers = []store.ProviderRecord{
		{
			ID:      "p-hi",
			Name:    "Hi Models",
			BaseURL: "https://hi.example.com/v1",
			Credentials: []store.CredentialRecord{
				{
					ID:              "c-hi-1",
					Label:           "Key 1",
					MaskedHint:      "sk-•••70a6",
					Enabled:         true,
					SelectedModel:   "MiniMax-H3",
					ConnectionState: "connected",
					LastCheckedAt:   checkedAt,
					Quotas:          []store.QuotaItem{{Kind: store.QuotaKindPoints, Amount: 4_980_000}},
				},
			},
		},
		{
			ID:      "p-woyao",
			Name:    "WOYAO.PRO",
			BaseURL: "https://api.iiiiitoken.com/v1",
			Credentials: []store.CredentialRecord{
				{
					ID:              "c-w1",
					Label:           "Key 1",
					MaskedHint:      "sk-•••306e",
					Enabled:         true,
					ConnectionState: "connected",
					LastCheckedAt:   checkedAt,
					Quotas:          []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 31.97}},
				},
				{
					ID:              "c-w2",
					Label:           "Key 2",
					MaskedHint:      "sk-•••55df",
					Enabled:         true,
					ConnectionState: "connected",
					LastCheckedAt:   checkedAt,
					Quotas:          []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 278.73}},
				},
				{
					ID:              "c-w3",
					Label:           "Key 3",
					MaskedHint:      "sk-•••f06b",
					Enabled:         true,
					ConnectionState: "connected",
					LastCheckedAt:   checkedAt,
					Quotas:          []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 500}},
				},
			},
		},
		{
			ID:      "p-kodo",
			Name:    "openkodo",
			BaseURL: "https://api.openkodo.dev",
			Credentials: []store.CredentialRecord{
				{
					ID:              "c-k1",
					Label:           "Key 1",
					MaskedHint:      "ok_•••tkmQ",
					Enabled:         true,
					SelectedModel:   "claude-opus-5-5",
					ConnectionState: "connected",
					LastCheckedAt:   checkedAt,
					Quotas: []store.QuotaItem{
						{Kind: store.QuotaKindPercent, Window: "fiveHour", Amount: 100},
						{Kind: store.QuotaKindPercent, Window: "sevenDay", Amount: 51.73},
						{Kind: store.QuotaKindPercent, Window: "monthly", Amount: 80.81},
					},
				},
			},
		},
	}
	eng.mu.Unlock()

	// Main page splits 2 ring cards ("周期额度"), 2 balance/points cards ("余额与积分"), and the per-subscription directory.
	page := eng.RenderPage()
	if len(page.Blocks) != 3 {
		t.Fatalf("expected 3 blocks on main page (rings, balance, subscriptions-directory), got %d (%+v)", len(page.Blocks), page.Blocks)
	}
	if page.Blocks[2].ID != "subscriptions-directory" || page.Blocks[2].Type != "list" {
		t.Fatalf("expected third block to be subscriptions-directory list, got id=%q type=%q", page.Blocks[2].ID, page.Blocks[2].Type)
	}
	if page.Blocks[0].ID != "sub-cards-rings" || page.Blocks[0].Title != "周期额度" {
		t.Fatalf("unexpected first block: id=%q title=%q", page.Blocks[0].ID, page.Blocks[0].Title)
	}
	if page.Blocks[1].ID != "sub-cards-balance" || page.Blocks[1].Title != "余额与积分" {
		t.Fatalf("unexpected second block: id=%q title=%q", page.Blocks[1].ID, page.Blocks[1].Title)
	}

	ringItems := page.Blocks[0].Items.([]UIMetricItem)
	balItems := page.Blocks[1].Items.([]UIMetricItem)
	if len(ringItems) != 2 || len(balItems) != 2 {
		t.Fatalf("expected 2 ring cards and 2 balance cards, got %d and %d", len(ringItems), len(balItems))
	}
	if ringItems[0].ID != "card-codex-rings" || ringItems[1].ID != "card-provider-p-kodo" {
		t.Fatalf("unexpected ring card ordering: %+v", ringItems)
	}
	if balItems[0].ID != "card-provider-p-hi" || balItems[1].ID != "card-provider-p-woyao" {
		t.Fatalf("unexpected balance card ordering: %+v", balItems)
	}

	// Zero model names, zero URLs, and zero duplicate status/key-count copy on page API cards!
	if strings.Contains(ringItems[1].Detail, "claude-opus-5-5") || strings.Contains(ringItems[1].Detail, "openkodo.dev") {
		t.Fatalf("openkodo page card must not expose model name or URL, got %q", ringItems[1].Detail)
	}
	if balItems[0].Badge != "" || strings.Contains(balItems[0].Detail, "正常") ||
		strings.Contains(balItems[0].Detail, "MiniMax-H3") || strings.Contains(balItems[0].Detail, "hi.example.com") {
		t.Fatalf("Hi Models page card must stay quiet when healthy and omit model/URL: badge=%q detail=%q", balItems[0].Badge, balItems[0].Detail)
	}
	if balItems[1].Badge != "3 把 Key" || strings.Contains(balItems[1].Detail, "3 把 Key") ||
		strings.Contains(balItems[1].Detail, "正常") || strings.Contains(balItems[1].Detail, "iiiiitoken.com") {
		t.Fatalf("WOYAO.PRO page detail must not show URL or duplicate badge/'正常': badge=%q detail=%q", balItems[1].Badge, balItems[1].Detail)
	}

	// Compact popover keeps a single 2x2 Bento grid ordered [ring, ring, numeric, numeric] with zero model/URL clutter.
	pop := eng.RenderPopover()
	if len(pop.Blocks) < 2 || pop.Blocks[0].ID != "pop-bento-cards" {
		t.Fatalf("expected leading pop-bento-cards block + quick actions, got %+v", pop.Blocks)
	}
	popItems := pop.Blocks[0].Items.([]UIMetricItem)
	if len(popItems) != 4 {
		t.Fatalf("expected 4 popover cards, got %d", len(popItems))
	}
	if popItems[0].ID != "card-codex-rings" || popItems[1].ID != "card-provider-p-kodo" ||
		popItems[2].ID != "card-provider-p-hi" || popItems[3].ID != "card-provider-p-woyao" {
		t.Fatalf("expected popover ordered [rings..., numeric...] for height-matched 2x2 rows, got %+v", popItems)
	}
	if strings.Contains(popItems[0].Detail, "ze***@gmail.com") || !strings.Contains(popItems[0].Detail, "重置") {
		t.Fatalf("compact Codex ring detail should prioritize reset clock over email, got %q", popItems[0].Detail)
	}
	if strings.Contains(popItems[1].Detail, "claude-opus-5-5") || strings.Contains(popItems[1].Detail, "openkodo.dev") {
		t.Fatalf("compact openkodo popover card must omit model & URL for clean display, got %q", popItems[1].Detail)
	}
	if strings.Contains(popItems[2].Detail, "MiniMax-H3") || strings.Contains(popItems[2].Detail, "hi.example.com") || strings.Contains(popItems[2].Detail, "正常") {
		t.Fatalf("compact Hi Models popover card must omit model, URL & duplicate '正常', got %q", popItems[2].Detail)
	}
	if strings.Contains(popItems[3].Detail, "3 把 Key") || strings.Contains(popItems[3].Detail, "正常") || strings.Contains(popItems[3].Detail, "iiiiitoken.com") {
		t.Fatalf("compact WOYAO.PRO popover card must omit URL & duplicate '3 把 Key · 正常', got %q", popItems[3].Detail)
	}

	// Popover omits redundant refresh button (host footer owns refresh) and shows uniform secondary pin switch;
	// triggering refresh.all still emits ZERO explanation callout banner!
	actionItems := pop.Blocks[1].Items.([]UIAction)
	if len(actionItems) != 1 || actionItems[0].ID != "focus.next" || actionItems[0].Style != "secondary" {
		t.Fatalf("expected uniform secondary focus.next action without duplicate refresh button, got %+v", actionItems)
	}
	eng.EnsureLoaded(context.Background())
	afterRefresh := eng.HandleAction(context.Background(), "refresh.all", nil)
	for _, b := range afterRefresh.Blocks {
		if b.Type == "callout" {
			t.Fatalf("refresh.all must NOT emit verbose refresh explanation banner, got %+v", b)
		}
	}
	if strings.Contains(afterRefresh.Subtitle, "刷新中") {
		t.Fatalf("page subtitle must not show verbose refresh status copy, got %q", afterRefresh.Subtitle)
	}
}

func TestMenuBarAggregatesMultiKeyProviderAndCyclesByProvider(t *testing.T) {
	host := newFakeHost()
	eng := NewEngine(host, nil, nil)
	eng.EnsureLoaded(context.Background())
	defer eng.Stop()
	sevenDay := 76.0
	eng.mu.Lock()
	eng.state.Codex = store.CodexSnapshot{
		Status:          "available",
		SevenDayPercent: &sevenDay,
	}
	eng.state.Providers = []store.ProviderRecord{
		{
			ID:      "p-woyao",
			Name:    "WOYAO.PRO",
			BaseURL: "https://api.iiiiitoken.com/v1",
			Credentials: []store.CredentialRecord{
				{
					ID:              "c-w1",
					Label:           "Key 1",
					Enabled:         true,
					ConnectionState: "connected",
					Quotas:          []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 31.97}},
				},
				{
					ID:              "c-w2",
					Label:           "Key 2",
					Enabled:         true,
					ConnectionState: "connected",
					Quotas:          []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 278.73}},
				},
				{
					ID:              "c-w3",
					Label:           "Key 3",
					Enabled:         true,
					ConnectionState: "connected",
					Quotas:          []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 500}},
				},
			},
		},
		{
			ID:      "p-kodo",
			Name:    "openkodo",
			BaseURL: "https://api.openkodo.dev",
			Credentials: []store.CredentialRecord{
				{
					ID:              "c-k1",
					Label:           "Key 1",
					Enabled:         true,
					ConnectionState: "connected",
					Quotas: []store.QuotaItem{
						{Kind: store.QuotaKindPercent, Window: "fiveHour", Amount: 100},
						{Kind: store.QuotaKindPercent, Window: "sevenDay", Amount: 51.73},
						{Kind: store.QuotaKindPercent, Window: "monthly", Amount: 80.81},
					},
				},
			},
		},
	}
	// EnsureLoaded publishes readiness before the initial menu push completes.
	// Snapshot under the same lock as RenderMenuBar, including in tests.
	targets := countSwitchableFocusTargets(eng.state, eng.options)
	eng.mu.Unlock()
	focus := func() store.FocusTarget {
		eng.mu.RLock()
		defer eng.mu.RUnlock()
		return eng.state.Focus
	}

	// Switchable targets: Codex, WOYAO.PRO (1 summed target, NOT 3!), openkodo -> total 3!
	if got := targets; got != 3 {
		t.Fatalf("expected 3 provider-level focus targets, got %d", got)
	}

	// Cycle 1: Codex -> WOYAO.PRO (must show summed $810.7, NOT Key 1's $31.97!)
	_ = eng.HandleAction(context.Background(), "focus.next", nil)
	if current := focus(); current.Kind != "provider" || current.ProviderID != "p-woyao" {
		t.Fatalf("expected focus on p-woyao provider, got %+v", current)
	}
	mb := eng.RenderMenuBar()
	if mb.CompactText != "$810.7" {
		t.Fatalf("expected compact menu bar sum '$810.7', got %q", mb.CompactText)
	}
	if mb.StandardText != "WOYAO.PRO $810.7" {
		t.Fatalf("expected standard menu bar 'WOYAO.PRO $810.7', got %q", mb.StandardText)
	}
	if mb.DetailedText != "WOYAO.PRO $810.7 · 3 Key" {
		t.Fatalf("expected detailed menu bar 'WOYAO.PRO $810.7 · 3 Key', got %q", mb.DetailedText)
	}
	if !strings.Contains(mb.Tooltip, "Key 1: $31.97") || !strings.Contains(mb.Tooltip, "Key 3: $500") {
		t.Fatalf("expected per-key breakdown inside menu bar tooltip, got %q", mb.Tooltip)
	}

	// Cycle 2: WOYAO.PRO -> openkodo directly (never steps through Key 2 / Key 3!)
	_ = eng.HandleAction(context.Background(), "focus.next", nil)
	if current := focus(); current.Kind != "provider" || current.ProviderID != "p-kodo" {
		t.Fatalf("expected focus.next to skip individual keys and move directly to p-kodo, got %+v", current)
	}
	mbKodo := eng.RenderMenuBar()
	if mbKodo.CompactText != "52%" || mbKodo.GaugeFraction == nil || mbKodo.SecondaryGaugeFraction == nil {
		t.Fatalf("expected dual-gauge periodic menu bar for openkodo, got %+v", mbKodo)
	}

	// Cycle 3: openkodo -> back to Codex!
	_ = eng.HandleAction(context.Background(), "focus.next", nil)
	if current := focus(); current.Kind != "codex" {
		t.Fatalf("expected focus.next to wrap cleanly back to codex, got %+v", current)
	}

	// Manage action selecting merged provider target OR any individual key focuses the summed provider.
	managePayload, _ := json.Marshal(map[string]any{
		"values": map[string]any{
			"target":    "provider:p-woyao",
			"operation": "focus",
		},
	})
	_ = eng.HandleAction(context.Background(), "subscription.manage", managePayload)
	if current := focus(); current.Kind != "provider" || current.ProviderID != "p-woyao" {
		t.Fatalf("expected provider:p-woyao focus to succeed, got %+v", current)
	}

	// Legacy persisted credential-level focus is automatically normalized to provider sum on LoadState.
	eng.mu.Lock()
	eng.state.Focus = store.FocusTarget{Kind: "credential", ProviderID: "p-woyao", CredentialID: "c-w1"}
	state := cloneState(eng.state)
	eng.mu.Unlock()
	if err := store.SaveState(context.Background(), host, state); err != nil {
		t.Fatal(err)
	}
	loaded, err := store.LoadState(context.Background(), host)
	if err != nil {
		t.Fatalf("LoadState failed: %v", err)
	}
	if loaded.Focus.Kind != "provider" || loaded.Focus.ProviderID != "p-woyao" || loaded.Focus.CredentialID != "" {
		t.Fatalf("expected legacy credential focus upgraded to provider focus, got %+v", loaded.Focus)
	}

	// Deleting Key 1 while WOYAO.PRO is focused keeps displaying the remaining 2 keys' sum ($778.73).
	eng.deleteSingleCredential(context.Background(), "p-woyao", "c-w1")
	mbAfterDel := eng.RenderMenuBar()
	if mbAfterDel.CompactText != "$778.73" || mbAfterDel.DetailedText != "WOYAO.PRO $778.73 · 2 Key" {
		t.Fatalf("expected remaining 2-key sum '$778.73' after deleting Key 1, got %+v", mbAfterDel)
	}
}

type fakeLocalScanner struct {
	snaps []store.LocalSubSnapshot
}

func (f *fakeLocalScanner) ScanAll(context.Context) []store.LocalSubSnapshot {
	out := make([]store.LocalSubSnapshot, 0, len(f.snaps))
	for _, s := range f.snaps {
		if s.Status == "available" && len(s.Quotas) > 0 {
			out = append(out, s)
		}
	}
	return out
}

func (f *fakeLocalScanner) ScanOne(_ context.Context, id string) (store.LocalSubSnapshot, bool) {
	for _, s := range f.snaps {
		if s.ID == id {
			return s, true
		}
	}
	return store.LocalSubSnapshot{}, false
}

func TestAutoDetectLocalSubscriptionsAndHideUnavailable(t *testing.T) {
	host := newFakeHost()
	eng := NewEngine(host, nil, nil)
	eng.ApplyHostCapabilities([]string{"ui.rings", "ui.bentoMetrics"})
	eng.EnsureLoaded(context.Background())

	// 1. When Codex is signedOut / unavailable and no local subs or APIs exist -> Codex card is HIDDEN,
	//    no warning badge, clean empty state instead of "Codex 未登录".
	eng.mu.Lock()
	eng.state.Codex = store.CodexSnapshot{Status: "signedOut"}
	eng.mu.Unlock()

	emptyPage := eng.RenderPage()
	for _, b := range emptyPage.Blocks {
		if b.Type == "metrics" {
			t.Fatalf("signedOut Codex must be hidden, not rendered as a metrics card: %+v", b)
		}
	}
	if badge := eng.ComputeBadge(); badge != nil {
		t.Fatalf("hidden/signedOut Codex must not produce an attention badge, got %+v", badge)
	}
	emptyMenu := eng.RenderMenuBar()
	if emptyMenu.NeedsAttention || strings.Contains(emptyMenu.StandardText, "未登录") {
		t.Fatalf("menu bar must stay calm when Codex is hidden, got %+v", emptyMenu)
	}

	// 2. Attach read-only local scanner returning MiniMax Code (credits) + Droid (5H/周 rings),
	//    while absent tools (WorkBuddy/ZCode) are excluded.
	scanner := &fakeLocalScanner{
		snaps: []store.LocalSubSnapshot{
			{
				ID:     "minimax-code",
				Name:   "MiniMax Code",
				Symbol: "sparkles",
				Status: "available",
				Quotas: []store.QuotaItem{{Kind: store.QuotaKindPoints, Amount: 4600}},
			},
			{
				ID:     "droid",
				Name:   "Droid",
				Symbol: "cpu",
				Status: "available",
				Quotas: []store.QuotaItem{
					{Kind: store.QuotaKindPercent, Window: "fiveHour", Amount: 75},
					{Kind: store.QuotaKindPercent, Window: "sevenDay", Amount: 60},
				},
			},
			{
				ID:     "workbuddy",
				Name:   "WorkBuddy",
				Status: "absent",
			},
		},
	}
	eng.SetLocalScanner(scanner)
	eng.RefreshLocalSubs(context.Background())

	// Menu bar auto-falls-back from hidden Codex to first available local subscription (MiniMax Code).
	mbFallback := eng.RenderMenuBar()
	if mbFallback.CompactText != "4.6k 积分" || !strings.Contains(mbFallback.StandardText, "MiniMax Code") {
		t.Fatalf("expected menu bar fallback to MiniMax Code 4.6k 积分, got %+v", mbFallback)
	}

	// Page & popover render ONLY available local subs (MiniMax Code + Droid), NEVER signedOut Codex or absent WorkBuddy!
	page := eng.RenderPage()
	rawPage, _ := json.Marshal(page)
	pageStr := string(rawPage)
	if strings.Contains(pageStr, "Codex") || strings.Contains(pageStr, "WorkBuddy") {
		t.Fatalf("unavailable tools (Codex/WorkBuddy) must stay completely hidden, got %s", pageStr)
	}
	if !strings.Contains(pageStr, "MiniMax Code") || !strings.Contains(pageStr, "4.6k 积分") || !strings.Contains(pageStr, "Droid") {
		t.Fatalf("expected available MiniMax Code and Droid cards on page, got %s", pageStr)
	}

	// focus.next cycles strictly across available local subs (MiniMax Code -> Droid -> MiniMax Code), skipping hidden Codex!
	_ = eng.HandleAction(context.Background(), "focus.next", nil)
	if eng.state.Focus.Kind != "local" || eng.state.Focus.LocalID != "minimax-code" {
		t.Fatalf("expected focus on minimax-code, got %+v", eng.state.Focus)
	}
	_ = eng.HandleAction(context.Background(), "focus.next", nil)
	if eng.state.Focus.Kind != "local" || eng.state.Focus.LocalID != "droid" {
		t.Fatalf("expected focus on droid, got %+v", eng.state.Focus)
	}
	mbDroid := eng.RenderMenuBar()
	if mbDroid.CompactText != "60%" || mbDroid.GaugeFraction == nil || mbDroid.SecondaryGaugeFraction == nil {
		t.Fatalf("expected dual-gauge periodic menu bar for Droid (7D 60%%, 5H 75%%), got %+v", mbDroid)
	}

	// Disabling enableLocalAutoDetect hides local subs immediately.
	eng.ApplyOptions(map[string]any{"enableLocalAutoDetect": false})
	offPage := eng.RenderPage()
	rawOff, _ := json.Marshal(offPage)
	if strings.Contains(string(rawOff), "MiniMax Code") || strings.Contains(string(rawOff), "Droid") {
		t.Fatalf("expected local subs hidden when enableLocalAutoDetect=false, got %s", string(rawOff))
	}
}

func TestBilingualEnglishRenderingAndHeaderActionCap(t *testing.T) {
	host := newFakeHost()
	eng := NewEngine(host, nil, nil)
	eng.EnsureLoaded(context.Background())
	eng.SetLocale("en")

	fiveH := 88.0
	sevenD := 64.0
	eng.mu.Lock()
	eng.state.Codex = store.CodexSnapshot{
		Status:          "available",
		FiveHourPercent: &fiveH,
		SevenDayPercent: &sevenD,
	}
	eng.state.Providers = []store.ProviderRecord{
		{
			ID:      "p-en",
			Name:    "OpenRouter",
			BaseURL: "https://openrouter.ai/api/v1",
			Credentials: []store.CredentialRecord{
				{
					ID:              "c-1",
					Label:           "Key 1",
					MaskedHint:      "sk-•••1234",
					Enabled:         true,
					ConnectionState: "connected",
					Quotas:          []store.QuotaItem{{Kind: store.QuotaKindPoints, Amount: 2400}},
				},
			},
		},
	}
	eng.mu.Unlock()

	page := eng.RenderPage()
	if page.Title != "AI Subscriptions" {
		t.Fatalf("expected English page title 'AI Subscriptions', got %q", page.Title)
	}
	if len(page.HeaderActions) > 2 {
		t.Fatalf("header actions must be capped at <= 2, got %d (%+v)", len(page.HeaderActions), page.HeaderActions)
	}
	if page.HeaderActions[0].Style != "primary" || page.HeaderActions[0].Title != "Add" {
		t.Fatalf("expected primary 'Add' header action, got %+v", page.HeaderActions[0])
	}
	rawPage, _ := json.Marshal(page)
	if strings.Contains(string(rawPage), "周期额度") || strings.Contains(string(rawPage), "余额与积分") || strings.Contains(string(rawPage), "积分") {
		t.Fatalf("English page leaked Chinese strings: %s", string(rawPage))
	}

	mb := eng.RenderMenuBar()
	if mb.StandardText != "Codex 7D 64%" {
		t.Fatalf("expected English menu bar text 'Codex 7D 64%%', got %q", mb.StandardText)
	}
	if strings.Contains(mb.Tooltip, "剩余") || strings.Contains(mb.Tooltip, "5小时") {
		t.Fatalf("English tooltip leaked Chinese strings: %q", mb.Tooltip)
	}
}

func TestSubscriptionEditPageFullAPILifecycle(t *testing.T) {
	ctx := context.Background()
	host := newFakeHost()
	eng := NewEngine(host, nil, nil)
	eng.EnsureLoaded(ctx)

	// 1. Add an initial API provider with 1 key
	addPayload, _ := json.Marshal(map[string]any{
		"values": map[string]any{
			"name":    "MyGateway",
			"baseURL": "https://api.example.com/v1",
			"apiKey":  "sk-initial-key-111111",
		},
	})
	mainPage := eng.HandleAction(ctx, "provider.add", addPayload)
	eng.mu.RLock()
	if len(eng.state.Providers) != 1 {
		eng.mu.RUnlock()
		t.Fatalf("expected 1 provider after add, got %d", len(eng.state.Providers))
	}
	pid := eng.state.Providers[0].ID
	cid1 := eng.state.Providers[0].Credentials[0].ID
	eng.mu.RUnlock()

	// Verify main page directory has an edit.open action for this provider
	var foundDirRow bool
	for _, b := range mainPage.Blocks {
		if b.ID == "subscriptions-directory" {
			for _, r := range b.Rows {
				if r.ID == "dir-provider-"+pid && r.Action != nil && r.Action.ID == "edit.open" {
					foundDirRow = true
				}
			}
		}
	}
	if !foundDirRow {
		t.Fatalf("expected subscriptions-directory row with edit.open for provider %s", pid)
	}

	// 2. Click into the dedicated API Edit Page
	openPayload, _ := json.Marshal(map[string]any{
		"focusKind":  "provider",
		"providerId": pid,
	})
	editPage := eng.HandleAction(ctx, "edit.open", openPayload)
	if editPage.Title != "MyGateway" {
		t.Fatalf("expected edit page title 'MyGateway', got %q", editPage.Title)
	}
	if len(editPage.HeaderActions) != 2 || editPage.HeaderActions[0].ID != "edit.close" || editPage.HeaderActions[1].ID != "provider.addKeys" {
		t.Fatalf("unexpected edit page headerActions: %+v", editPage.HeaderActions)
	}

	// 3. Edit service name & URL from the Edit Page
	editInfoPayload, _ := json.Marshal(map[string]any{
		"providerId": pid,
		"values": map[string]any{
			"name":    "RenamedGateway",
			"baseURL": "https://new.example.com/v1",
		},
	})
	afterInfo := eng.HandleAction(ctx, "provider.edit", editInfoPayload)
	if afterInfo.Title != "RenamedGateway" {
		t.Fatalf("expected edit page to stay open with updated name 'RenamedGateway', got %q", afterInfo.Title)
	}
	eng.mu.RLock()
	if eng.state.Providers[0].BaseURL != "https://new.example.com/v1" {
		eng.mu.RUnlock()
		t.Fatalf("expected updated BaseURL, got %q", eng.state.Providers[0].BaseURL)
	}
	eng.mu.RUnlock()

	// 4. Append a second API key via provider.addKeys
	addKeyPayload, _ := json.Marshal(map[string]any{
		"providerId": pid,
		"values": map[string]any{
			"apiKey": "sk-second-key-222222",
		},
	})
	afterAppend := eng.HandleAction(ctx, "provider.addKeys", addKeyPayload)
	if afterAppend.Title != "RenamedGateway" {
		t.Fatalf("expected to remain on edit page after appending key, got %q", afterAppend.Title)
	}
	eng.mu.RLock()
	if len(eng.state.Providers[0].Credentials) != 2 {
		eng.mu.RUnlock()
		t.Fatalf("expected 2 credentials after append, got %d", len(eng.state.Providers[0].Credentials))
	}
	cid2 := eng.state.Providers[0].Credentials[1].ID
	eng.mu.RUnlock()

	// 5. Replace Key 1's encrypted secret + rename label + toggle disabled
	editCredPayload, _ := json.Marshal(map[string]any{
		"providerId":   pid,
		"credentialId": cid1,
		"values": map[string]any{
			"label":     "主账号 Key",
			"newApiKey": "sk-replaced-key-999999",
			"enabled":   false,
			"operation": "save",
		},
	})
	eng.HandleAction(ctx, "credential.edit", editCredPayload)
	secrets, err := store.LoadProviderSecrets(ctx, host, pid)
	if err != nil {
		t.Fatalf("LoadProviderSecrets failed: %v", err)
	}
	if secrets[cid1] != "sk-replaced-key-999999" {
		t.Fatalf("expected replaced secret in vault, got %q", secrets[cid1])
	}
	eng.mu.RLock()
	c1 := eng.state.Providers[0].Credentials[0]
	eng.mu.RUnlock()
	if c1.Label != "主账号 Key" || c1.Enabled != false || !strings.HasSuffix(c1.MaskedHint, "9999") {
		t.Fatalf("unexpected updated credential metadata: %+v", c1)
	}

	// 6. Attempt replacing Key 2 with a duplicate of Key 1 -> must reject without overwriting vault
	dupPayload, _ := json.Marshal(map[string]any{
		"providerId":   pid,
		"credentialId": cid2,
		"values": map[string]any{
			"label":     "Key 2",
			"newApiKey": "sk-replaced-key-999999",
			"enabled":   true,
			"operation": "save",
		},
	})
	eng.HandleAction(ctx, "credential.edit", dupPayload)
	secretsAfterDup, _ := store.LoadProviderSecrets(ctx, host, pid)
	if secretsAfterDup[cid2] != "sk-second-key-222222" {
		t.Fatalf("duplicate key replacement must not overwrite vault, got %q", secretsAfterDup[cid2])
	}

	// 7. Delete Key 2 from credential.edit
	delKeyPayload, _ := json.Marshal(map[string]any{
		"providerId":   pid,
		"credentialId": cid2,
		"values": map[string]any{
			"operation": "delete",
		},
	})
	eng.HandleAction(ctx, "credential.edit", delKeyPayload)
	eng.mu.RLock()
	if len(eng.state.Providers[0].Credentials) != 1 {
		eng.mu.RUnlock()
		t.Fatalf("expected 1 credential after deleting Key 2, got %d", len(eng.state.Providers[0].Credentials))
	}
	eng.mu.RUnlock()

	// 8. Delete the entire subscription -> clears vault & returns to main page
	delProvPayload, _ := json.Marshal(map[string]any{
		"providerId": pid,
		"values": map[string]any{
			"confirm": true,
		},
	})
	afterDelete := eng.HandleAction(ctx, "provider.delete", delProvPayload)
	if afterDelete.Title != PluginName {
		t.Fatalf("expected to return to main page '%s' after deleting provider, got %q", PluginName, afterDelete.Title)
	}
	eng.mu.RLock()
	if len(eng.state.Providers) != 0 {
		eng.mu.RUnlock()
		t.Fatalf("expected 0 providers after delete, got %d", len(eng.state.Providers))
	}
	eng.mu.RUnlock()

	eng.Stop()
}

func TestCompactQuotaReadingsShareRawThresholds(t *testing.T) {
	for value, want := range map[float64]string{
		0: "0", 0.001: "<0.01", -0.001: ">-0.01", 5.20: "5.2", 999: "999", 999.999: "999.99",
		1_000: "1k", 1_005: "1.01k", -1_005: "-1.01k", 556_320: "556.32k", 999_999: "999.99k",
		1_000_000: "1M", 14_264_228: "14.26M", 13_707_908: "13.71M", 999_999_999: "999.99M",
		1_000_000_000: "1B", 5_840_000_000: "5.84B", 1_000_000_000_000: "1000B",
	} {
		for _, fixture := range []struct {
			quota store.QuotaItem
			label string
		}{
			{store.QuotaItem{Kind: store.QuotaKindMoney, Currency: "USD", Amount: value}, "$" + want},
			{store.QuotaItem{Kind: store.QuotaKindPoints, Amount: value}, want + " 积分"},
			{store.QuotaItem{Kind: store.QuotaKindQuantity, Unit: "tokens", Amount: value}, want + " tokens"},
		} {
			if got := formatQuotaCompact(fixture.quota); got != fixture.label {
				t.Errorf("value %v: got %q, want %q", value, got, fixture.label)
			}
		}
	}
}

// Most rendering fixtures examine just the document. The wire contract tests
// exercise DispatchAction directly, including rejection and transport status.
func (e *Engine) HandleAction(ctx context.Context, actionID string, payload json.RawMessage) PageDocument {
	doc, _ := e.DispatchAction(ctx, actionID, payload)
	return doc
}

func TestRejectedActionPreservesBannerAndDoesNotEchoPayload(t *testing.T) {
	for _, caps := range [][]string{nil, {"ui.metric.selection"}} {
		e := NewEngine(newFakeHost(), nil, nil)
		e.loadedFlag.Store(true)
		e.ApplyHostCapabilities(caps)
		message := &statusBanner{Title: "keep", Tone: "warning"}
		e.setBanner(message)
		for _, payload := range []json.RawMessage{nil, []byte(`["unexpected"]`)} {
			if doc, err := e.DispatchAction(context.Background(), "audit.unsupported", payload); err != ErrInvalidAction || len(doc.Blocks) != 0 || e.banner != message {
				t.Fatal("unknown action changed state or returned a success document")
			}
		}
		e.Stop()
	}
}
