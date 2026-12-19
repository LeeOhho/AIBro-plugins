package service

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/store"
)

func writeServiceFixture(t *testing.T, name string, doc any) {
	t.Helper()
	raw := mustJSON(t, doc)
	if len(raw) > 4194304 {
		t.Fatal("oversized document")
	}
	if dir := os.Getenv("AIBRO_REVIEW_DIR"); dir != "" {
		if err := os.WriteFile(filepath.Join(dir, name+".json"), raw, 0600); err != nil {
			t.Fatal(err)
		}
	}
}

var tabHost = renderCapabilities{metricTabs: true}

func subscriptionCards(doc PageDocument) []UIMetricItem {
	var cards []UIMetricItem
	for _, block := range doc.Blocks {
		if block.Type == "metrics" {
			cards = append(cards, block.Items.([]UIMetricItem)...)
		}
	}
	return cards
}

func TestFactorySixWindowsAtPopoverWidth(t *testing.T) {
	now := time.Date(2026, 12, 18, 8, 0, 0, 0, time.Local)
	week := time.Date(2026, 12, 23, 11, 17, 0, 0, time.Local).Format(time.RFC3339)
	month := time.Date(2027, 1, 5, 10, 26, 0, 0, time.Local).Format(time.RFC3339)
	st := subscriptionFixtureState()
	st.Codex.FiveHourPercent = nil
	st.Codex.SevenDayPercent = rawFloatPtr(48)
	st.Codex.SevenDayResetAt = time.Date(2026, 12, 22, 9, 3, 0, 0, time.Local).Format(time.RFC3339)
	st.Factory.Accounts = st.Factory.Accounts[:1]
	st.Factory.Accounts[0].Quotas = []store.QuotaItem{
		{Kind: store.QuotaKindPercent, Pool: "core", Window: "monthly", Amount: 63, ResetAt: month},
		{Kind: store.QuotaKindPercent, Pool: "standard", Window: "monthly", Amount: 86, ResetAt: month},
		{Kind: store.QuotaKindPercent, Pool: "standard", Window: "sevenDay", Amount: 99, ResetAt: week},
		{Kind: store.QuotaKindPercent, Pool: "core", Window: "sevenDay", Amount: 100},
		{Kind: store.QuotaKindPercent, Pool: "standard", Window: "fiveHour", Amount: 100, ResetAt: now.Add(-time.Hour).Format(time.RFC3339)},
		{Kind: store.QuotaKindPercent, Pool: "core", Window: "fiveHour", Amount: 100},
		{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 0},
	}
	for _, en := range []bool{false, true} {
		labels := []string{"5H", tr(en, "周", "7D"), tr(en, "月", "Mo")}
		for _, mini := range []bool{false, true} {
			for i, group := range []struct {
				pool, fixture, detail string
				values                []string
			}{
				{"", "quota-six", labels[1] + " · " + formatResetClockLocalized(week, en), []string{"100%", "99%", "86%"}},
				{"core", "quota-core", labels[2] + " · " + formatResetClockLocalized(month, en), []string{"100%", "100%", "63%"}},
			} {
				st.Factory.ViewedPool = group.pool
				page := tabHost.simpleServices(st, DefaultOptions(), renderActivity{}, "", nil, mini, en, now)
				name := group.fixture
				if mini {
					name += "-mini"
				}
				if en {
					name += "-en"
				}
				writeServiceFixture(t, name, page)
				cards := subscriptionCards(page)
				if len(cards) != 3 || cards[0].Label != "Factory" || cards[1].Label != "Codex Pro" || cards[2].Label != "openkodo" {
					t.Fatal("exactly one Factory card must precede other services")
				}
				c := cards[0]
				if len(c.Choices) != 0 || len(c.Tabs) != 2 || c.Tabs[0].Title != "Standard" || c.Tabs[1].Title != "Core" || c.Tabs[i].Style != "primary" || c.Tabs[1-i].Style != "quiet" {
					t.Fatal("single account should only show a two-way pool switch")
				}
				if mini && (c.Span == nil || *c.Span != 2 || cards[1].Span != nil || cards[2].Span != nil) {
					t.Fatal("only Factory should have a full row")
				}
				if c.Detail != group.detail || len(c.Rings) != 3 || c.Rings[0].Detail != "" || c.Rings[2].Detail != formatResetClockLocalized(month, en) {
					t.Fatalf("wrong windows or reset: %#v", c)
				}
				if cards[1].Detail != formatResetClockLocalized(st.Codex.SevenDayResetAt, en) {
					t.Error("single period reset duplicated")
				}
				seen := map[string]bool{}
				for _, card := range cards {
					if seen[card.ID] {
						t.Fatal("duplicate card")
					}
					seen[card.ID] = true
					for _, ring := range card.Rings {
						if seen[ring.ID] {
							t.Fatal("duplicate window")
						}
						seen[ring.ID] = true
					}
				}
				for j, ring := range c.Rings {
					if ring.Label != labels[j] || ring.Value != group.values[j] || ring.Tone != "success" {
						t.Errorf("wrong window in %s: %#v", group.fixture, ring)
					}
				}
				rows := page.Blocks[len(page.Blocks)-1].Panel["items"].([]map[string]any)
				if len(rows) != 2 || rows[0]["title"] != "MiniMax Code" || rows[1]["title"] != "OpenAI API" || rows[1]["value"] != "$12.84" {
					t.Fatalf("expected only unrelated credits and balance: %#v", rows)
				}
			}
		}
	}
}

func TestFactorySubscriptionDoesNotExposeExtraUsageBalance(t *testing.T) {
	opts := DefaultOptions()
	opts.EnableCodex = false
	opts.EnableLocalAutoDetect = true
	now := time.Date(2026, 12, 18, 8, 0, 0, 0, time.Local)
	for _, local := range []bool{false, true} {
		for _, amount := range []float64{0, 37.58} {
			st := store.NewDefaultState()
			quotas := []store.QuotaItem{
				{Kind: store.QuotaKindMoney, Currency: "USD", Amount: amount},
				{Kind: store.QuotaKindPercent, Pool: "standard", Window: "sevenDay", Amount: 72},
			}
			if local {
				st.LocalSubs = []store.LocalSubSnapshot{{ID: store.FactoryLocalID, Status: "available", Quotas: quotas}}
			} else {
				st.Factory.Accounts = []store.FactoryAccount{{ID: "fa-1", Status: "available", Quotas: quotas}}
			}
			for _, en := range []bool{false, true} {
				locals := visibleLocalSubscriptions(st, opts, en)
				if len(locals) != 1 || len(locals[0].Quotas) != 1 || locals[0].Quotas[0].Kind != store.QuotaKindPercent {
					t.Fatal("subscription must project just the plan windows")
				}
				mb := factoryMenuBar(locals[0], false, en)
				if mb.CompactText != "72%" || strings.Contains(string(mustJSON(t, mb)), "$") {
					t.Fatal("the menu or tooltip exposed extra usage as subscription quota")
				}
				for _, mini := range []bool{false, true} {
					doc := tabHost.simpleServices(st, opts, renderActivity{}, "", nil, mini, en, now)
					cards := subscriptionCards(doc)
					if len(doc.Blocks) != 1 || len(cards) != 1 || len(cards[0].Rings) != 1 || cards[0].Rings[0].Value != "72%" || strings.Contains(string(mustJSON(t, doc)), "$") {
						t.Fatal("Factory alone must not create a balance section")
					}
				}
			}
			if quotas[0].Kind != store.QuotaKindMoney || quotas[0].Amount != amount {
				t.Fatal("projection modified stored readings")
			}
		}
	}
}

func TestExtraUsageAloneCannotDisplaceFactoryPlan(t *testing.T) {
	st := subscriptionFixtureState()
	st.Factory.Accounts[0].Quotas = []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 37.58}}
	view := readableFactoryView(st, DefaultOptions(), false)
	if view.Selected.ID != st.Factory.Accounts[1].ID || len(factoryChoices(view.Accounts, view.Selected.ID, false)) != 0 {
		t.Fatal("a wallet without periods must not replace or compete with a readable plan")
	}
}

func TestFourWindowsNeedFullWidthAwayFromFirstPosition(t *testing.T) {
	st := subscriptionFixtureState()
	now := time.Date(2026, 12, 18, 8, 0, 0, 0, time.Local)
	st.Factory = store.FactoryState{}
	q := &st.Providers[0].Credentials[0].Quotas
	*q = append(*q, store.QuotaItem{Kind: store.QuotaKindPercent, Window: "daily", Unlimited: true})
	for _, en := range []bool{false, true} {
		suffix := tr(en, "", "-en")
		doc := tabHost.simpleServices(st, DefaultOptions(), renderActivity{}, "", nil, true, en, now)
		writeServiceFixture(t, "quota-four-mini"+suffix, doc)
		writeServiceFixture(t, "quota-four"+suffix, tabHost.simpleServices(st, DefaultOptions(), renderActivity{}, "", nil, false, en, now))
		if doc.Blocks[0].Type != "metrics" {
			t.Fatal("a freshly observed unlimited window must not prompt a cached quota warning")
		}
		cards := subscriptionCards(doc)
		if len(cards) != 2 || cards[1].Label != "openkodo" || cards[1].Span == nil || *cards[1].Span != 2 || len(cards[1].Rings) != 4 || cards[1].Rings[1].Label != tr(en, "日", "1D") || cards[1].Rings[1].Value != "∞" {
			t.Fatalf("four periods require a full row: %#v", cards)
		}
	}
}

func TestQuotaFreshnessIndependentOfLowBalanceAndModelStatus(t *testing.T) {
	now := time.Date(2026, 12, 18, 8, 0, 0, 0, time.Local)
	st := subscriptionFixtureState()
	c := &st.Providers[0].Credentials[0]
	c.Quotas[0].Amount = 3
	c.InvocationState = "failed"
	for _, mini := range []bool{false, true} {
		c.QuotaError = ""
		doc := tabHost.simpleServices(st, DefaultOptions(), renderActivity{}, "", nil, mini, false, now)
		if doc.Blocks[0].Type != "metrics" {
			t.Fatal("fresh low reading marked stale")
		}
		var low bool
		for _, card := range subscriptionCards(doc) {
			if card.Label == "openkodo" {
				low = card.Badge == "告急" && card.Rings[0].Tone == "critical" && card.Rings[1].Tone == "success"
			}
		}
		if !low {
			t.Fatal("low period lost its own alert")
		}
		c.QuotaError = "fixture unavailable"
		doc = tabHost.simpleServices(st, DefaultOptions(), renderActivity{}, "", nil, mini, false, now)
		for _, card := range subscriptionCards(doc) {
			if card.Label == "openkodo" {
				t.Fatal("a failed refresh must not make an old value appear fresh")
			}
		}
		raw := string(mustJSON(t, doc))
		if strings.Contains(raw, "部分额度未更新") || strings.Contains(raw, "3%\"") || strings.Contains(raw, "openkodo") == mini {
			t.Fatalf("failed provider must stay removable without a stale reading, mini=%v: %s", mini, raw)
		}
		if c.Quotas[0].Amount != 3 {
			t.Fatal("rendering modified the stored reading")
		}
	}
}

func TestSharedQuotaFreshnessFollowsDisplayedReading(t *testing.T) {
	p := subscriptionFixtureState().Providers[0]
	p.QuotaAggregation = store.QuotaAggShared
	old := p.Credentials[0]
	old.ID, old.QuotaError, old.LastCheckedAt = "older", "failed", "2026-12-17T08:00:00Z"
	p.Credentials[0].LastCheckedAt = "2026-12-18T08:00:00Z"
	p.Credentials = append(p.Credentials, old)
	if AggregateProvider(p).UsesCachedQuota {
		t.Fatal("an unused stale key marked the fresh shared reading stale")
	}
	p.Credentials[0].LastCheckedAt = "2026-12-16T08:00:00Z"
	if !AggregateProvider(p).UsesCachedQuota {
		t.Fatal("stale shared reading presented as fresh")
	}
}

func TestSimpleSubscriptionDocuments(t *testing.T) {
	now := time.Date(2026, 12, 17, 8, 0, 0, 0, time.UTC)
	st := subscriptionFixtureState()
	st.Providers[1].Credentials[0].SelectedModel = "GPT-5.4"
	for _, en := range []bool{false, true} {
		suffix := ""
		if en {
			suffix = "-en"
		}
		for _, mini := range []bool{false, true} {
			page := tabHost.simpleServices(st, DefaultOptions(), renderActivity{}, "", nil, mini, en, now)
			name := "quota"
			if mini {
				name += "-mini"
			}
			writeServiceFixture(t, name+suffix, page)
			raw := string(mustJSON(t, page))
			for _, banned := range []string{"view.directory", "scan.localAPIs", "factory.switchLocal", "factory.add", "view.alerts", "edit.open", "focus.set", "盯盘", "批量", "extraKeys", "API Key", "管理订阅", "@example.com", "手动"} {
				if strings.Contains(raw, banned) {
					t.Errorf("unexpected choice %s", banned)
				}
			}
			if len(page.Blocks) != 2 || page.Blocks[0].Type != "metrics" || page.Blocks[1].ID != "balances-0" {
				t.Fatal("expected periods and balances")
			}
			if page.Blocks[0].Title != tr(en, "剩余额度", "Remaining quota") {
				t.Fatalf("missing remaining quota heading, mini=%v en=%v", mini, en)
			}
			cards := subscriptionCards(page)
			if len(cards) != 3 || cards[0].Label != "Factory" {
				t.Fatal("expected one Factory, Codex and openkodo")
			}
			for _, card := range cards {
				if len(card.Rings) == 0 || (card.Visual != nil && card.Visual.Form != "") {
					t.Fatal("an explicit scalar form overrides the periodic rings")
				}
				if card.Label == "Factory" {
					if len(card.Tabs) != 2 || card.Tabs[0].Style != "primary" || len(card.Choices) != 2 || len(card.Rings) != 3 || card.Badge != "" || card.Rings[0].Value != "100%" {
						t.Fatal("missing standard windows, account selector or unexpected alert")
					}
					if card.Rings[0].Tone != "success" || strings.Contains(card.Rings[0].Label, tr(en, "告急", "Low")) {
						t.Fatal("alert bled into healthy period")
					}
				} else if len(card.Choices) > 0 {
					t.Fatal("single account has picker")
				}
				if card.Label == "Codex Pro" && strings.Contains(card.Detail, "12-12") {
					t.Fatal("expired reset was displayed")
				}
			}
			if mini && (cards[0].Span == nil || *cards[0].Span != 2) {
				t.Fatal("account selector did not fit compact first row")
			}
			other := st
			other.Factory.ViewedPool = "core"
			low := tabHost.simpleServices(other, DefaultOptions(), renderActivity{}, "", nil, mini, en, now)
			nameLow := "quota-low"
			if mini {
				nameLow += "-mini"
			}
			writeServiceFixture(t, nameLow+suffix, low)
			core := subscriptionCards(low)[0]
			if core.Label != "Factory" || len(core.Choices) != 2 || len(core.Tabs) != 2 || core.Tabs[1].Style != "primary" || len(core.Rings) != 1 || core.Rings[0].Value != "11%" || core.Rings[0].Label != tr(en, "周", "7D") || core.Rings[0].Tone != "critical" || core.Badge != tr(en, "告急", "Low") {
				t.Fatal("Core's weekly limit must keep its own label and low marker")
			}
			if !mini {
				if len(page.HeaderActions) != 1 {
					t.Fatal("extra header action")
				}
				form := page.HeaderActions[0].Form
				if len(form.Fields) != 3 || form.Fields[0].Label != "URL" || form.Fields[1].Label != "Key" || form.Fields[1].Kind != "secret" || form.Fields[2].Key != "selectedModel" {
					t.Fatal("unexpected fields")
				}
				writeServiceFixture(t, "quota-add"+suffix, form)
			}
			balances := page.Blocks[len(page.Blocks)-1].Panel["items"].([]map[string]any)
			if len(balances) != 2 || balances[0]["action"] != nil {
				t.Fatal("local entries are read-only")
			}
		}
		opened := tabHost.simpleServices(st, DefaultOptions(), renderActivity{}, "p-wallet", nil, false, en, now)
		raw := string(mustJSON(t, opened))
		if !strings.Contains(raw, "https://api.example.com/v1") || !strings.Contains(raw, "GPT-5.4") || strings.Count(raw, "service.remove") != 1 {
			t.Fatal("selected provider needs address, model and a single removal button")
		}
		writeServiceFixture(t, "quota-detail"+suffix, opened)
		blank := tabHost.simpleServices(store.NewDefaultState(), DefaultOptions(), renderActivity{}, "", nil, false, en, now)
		if len(blank.Blocks) != 1 || blank.Blocks[0].Type != "empty" || blank.Blocks[0].Action.ID != "service.add" || len(blank.HeaderActions) > 0 {
			t.Fatal("empty state duplicated actions")
		}
		writeServiceFixture(t, "quota-empty"+suffix, blank)
	}
}

type serviceFailHost struct {
	*fakeHostClient
	failSet bool
}

func (h *serviceFailHost) StorageSet(ctx context.Context, key string, value any) error {
	if h.failSet {
		return errors.New("fixture write denied")
	}
	return h.fakeHostClient.StorageSet(ctx, key, value)
}

func TestNewServiceTransactionAndSingleUseUndo(t *testing.T) {
	h := &serviceFailHost{fakeHostClient: newFakeHost()}
	prober := &fakeAPIProber{}
	e := NewEngine(h, nil, prober)
	e.loadedFlag.Store(true)
	now := time.Date(2026, 12, 17, 0, 0, 0, 0, time.UTC)
	e.now = func() time.Time { return now }
	e.ApplyHostCapabilities([]string{"ui.metric.selection"})
	ctx := context.Background()
	act := func(id string, p actionPayload) PageDocument { return e.HandleAction(ctx, id, mustJSON(t, p)) }
	fields := map[string]any{"baseURL": "https://api.example.com/v1", "apiKey": "fixture-store-only-1", "selectedModel": "gpt-5.4"}
	add := func() PageDocument { return act("service.add", actionPayload{Values: fields}) }
	fields["baseURL"] = "http://localhost:8000"
	if add().FormError == "" || len(prober.probedKeys) > 0 {
		t.Fatal("disallowed endpoint was probed")
	}
	fields["baseURL"] = "https://api.example.com/v1"
	prober.probeResp = func(config.Source) *gatewayv1.ProbeSourceResponse {
		return &gatewayv1.ProbeSourceResponse{Reachable: false}
	}
	if add().FormError == "" || len(h.secrets) > 0 || len(e.state.Providers) != 0 {
		t.Fatal("network failure persisted incomplete provider")
	}
	prober.probeResp = nil
	h.failSet = true
	if add().FormError == "" || len(h.secrets) > 0 || len(e.state.Providers) != 0 {
		t.Fatal("vault not rolled back")
	}
	h.failSet = false
	first := add()
	if first.FormError != "" || len(e.state.Providers) != 1 {
		t.Fatal("save failed")
	}
	id := e.state.Providers[0].ID
	if add().FormError == "" || len(e.state.Providers) != 1 || len(e.state.Providers[0].Credentials) != 1 {
		t.Fatal("duplicate added")
	}
	fields["apiKey"] = "fixture-store-only-2"
	h.failSet = true
	if add().FormError == "" {
		t.Fatal("metadata failure not reported")
	}
	stored, err := store.LoadProviderSecrets(ctx, h, id)
	if err != nil || len(stored) != 1 || len(e.state.Providers[0].Credentials) != 1 {
		t.Fatal("failed second key damaged original")
	}
	h.failSet = false
	if add().FormError != "" || len(e.state.Providers) != 1 || len(e.state.Providers[0].Credentials) != 2 {
		t.Fatal("new key must join existing URL")
	}
	if len(prober.verifiedKeys) > 0 || strings.Contains(string(h.storage[store.StateStorageKey]), "fixture-store-only") || strings.Contains(string(mustJSON(t, first)), "fixture-store-only") {
		t.Fatal("unexpected user data or model invocation")
	}
	provider := actionPayload{ProviderID: id}
	act("provider.delete", provider)
	act("service.remove", provider)
	if len(e.state.Providers) != 1 {
		t.Fatal("removed without an expanded service")
	}
	act("service.detail", provider)
	h.failSet = true
	act("service.remove", provider)
	if len(e.state.Providers) != 1 || len(h.secrets) != 1 {
		t.Fatal("storage failure removed service")
	}
	h.failSet = false
	stale := cloneState(e.state)
	removed := act("service.remove", provider)
	if len(e.state.Providers) != 0 || len(e.state.RemovedServices) != 1 || len(h.secrets) != 1 {
		t.Fatal("remove did not retain undo")
	}
	writeServiceFixture(t, "quota-removed", removed)
	if err := e.saveState(ctx, stale); err != nil {
		t.Fatal(err)
	}
	persisted, err := store.LoadState(ctx, h)
	if err != nil || len(persisted.Providers) != 0 || len(persisted.RemovedServices) != 1 {
		t.Fatal("background save resurrected service")
	}
	receipt := persisted.RemovedServices[0].Receipt
	if e.finishRemoval(ctx, receipt) {
		t.Fatal("expired before undo deadline")
	}
	act("service.undo", actionPayload{Receipt: receipt})
	if len(e.state.Providers) != 1 || len(e.state.Providers[0].Credentials) != 2 || len(e.state.RemovedServices) != 0 {
		t.Fatal("undo did not restore both keys")
	}
	act("service.detail", provider)
	act("service.remove", provider)
	act("service.undo", actionPayload{Receipt: receipt})
	if len(e.state.Providers) > 0 {
		t.Fatal("old receipt restored another operation")
	}
	receipt = e.state.RemovedServices[0].Receipt
	now = now.Add(serviceUndoDuration + time.Second)
	if !e.finishRemoval(ctx, receipt) || len(e.state.RemovedServices) > 0 || len(h.secrets) != 0 {
		t.Fatal("expiry did not dispose of removed credentials")
	}
}

func TestPoolSwitchUsesStoredReadingsAndPersistsOnlyTheView(t *testing.T) {
	h := &serviceFailHost{fakeHostClient: newFakeHost()}
	e := NewEngine(h, nil, nil)
	e.ApplyHostCapabilities([]string{"ui.metric.selection", "ui.metric.tabs"})
	e.loadedFlag.Store(true)
	e.state = subscriptionFixtureState()
	e.factoryActiveReader = nil
	ctx := context.Background()
	apply := func(action UIAction) PageDocument {
		return e.HandleAction(ctx, action.ID, mustJSON(t, action.Payload))
	}
	initial := subscriptionCards(e.RenderPage())[0]
	if len(initial.Tabs) != 2 || len(initial.Choices) != 2 {
		t.Fatal("pool and account controls should be independent")
	}
	h.failSet = true
	rejected := apply(initial.Tabs[1])
	if subscriptionCards(rejected)[0].Tabs[0].Style != "primary" || e.state.Factory.ViewedPool != "" {
		t.Fatal("failed write changed active pool")
	}
	h.failSet = false
	changed := apply(initial.Tabs[1])
	for _, doc := range []PageDocument{changed, e.RenderPage(), {Blocks: e.RenderPopover().Blocks}} {
		c := subscriptionCards(doc)[0]
		if c.Tabs[1].Style != "primary" || c.Choices[0].Style != "primary" || len(c.Rings) != 1 || c.Rings[0].Value != "11%" || c.Badge != "告急" {
			t.Fatal("window and popover must switch together")
		}
	}
	loaded, err := store.LoadState(ctx, h)
	if err != nil || loaded.Factory.ViewedPool != "core" || loaded.Factory.Selected != "fa-1" || len(h.secrets) > 0 || len(h.storage) != 1 {
		t.Fatal("unexpected persistence or login change")
	}
	back := apply(initial.Tabs[0])
	if c := subscriptionCards(back)[0]; c.Tabs[0].Style != "primary" || len(c.Rings) != 3 || c.Badge != "" {
		t.Fatal("switch back kept Core status")
	}
	for _, p := range []actionPayload{{AccountID: "fa-1", Pool: "other"}, {AccountID: "fa-2", Pool: "core"}, {Pool: "core"}} {
		e.HandleAction(ctx, "factory.pool", mustJSON(t, p))
		if e.state.Factory.ViewedPool != "standard" {
			t.Fatal("invalid or stale switch accepted")
		}
	}
	apply(initial.Choices[1])
	stale := apply(initial.Tabs[1])
	card := subscriptionCards(stale)[0]
	if len(card.Tabs) != 0 || card.Label != "Factory Standard" || card.Choices[1].Style != "primary" || e.state.Factory.ViewedPool != "standard" {
		t.Fatal("stale click changed a different account")
	}
}

func TestFactoryOnlyPoolAndCompatiblePicker(t *testing.T) {
	st := subscriptionFixtureState()
	now := time.Date(2026, 12, 17, 8, 0, 0, 0, time.UTC)
	legacy := renderCapabilities{}
	page := legacy.simpleServices(st, DefaultOptions(), renderActivity{}, "", nil, true, false, now)
	if page.Blocks[0].ID != "factory-pools" || len(subscriptionCards(page)) != 3 || len(subscriptionCards(page)[0].Choices) != 2 {
		t.Fatal("missing fallback control for older host")
	}
	st.Factory.Accounts = st.Factory.Accounts[:1]
	card := subscriptionCards(legacy.simpleServices(st, DefaultOptions(), renderActivity{}, "", nil, true, false, now))[0]
	if len(card.Tabs) > 0 || len(card.Choices) != 2 || card.Choices[1].ID != "factory.pool" {
		t.Fatal("older host did not get its existing picker")
	}
	st.Factory.Accounts[0].Quotas = st.Factory.Accounts[0].Quotas[3:]
	card = subscriptionCards(tabHost.simpleServices(st, DefaultOptions(), renderActivity{}, "", nil, true, false, now))[0]
	if card.Label != "Factory Core" || len(card.Tabs) != 0 || len(card.Choices) != 0 || len(card.Rings) != 1 || card.Rings[0].Value != "11%" {
		t.Fatal("only available pool must show without a selector")
	}
}

func TestViewFactoryAccountWithoutLoginSwitch(t *testing.T) {
	for _, locale := range []string{"zh-Hans", "en"} {
		suffix := tr(locale == "en", "", "-en")
		h := newFakeHost()
		e := NewEngine(h, nil, nil)
		e.SetLocale(locale)
		e.ApplyHostCapabilities([]string{"ui.metric.selection", "ui.metric.tabs"})
		e.loadedFlag.Store(true)
		e.state = subscriptionFixtureState()
		e.now = func() time.Time { return time.Date(2026, 12, 17, 8, 0, 0, 0, time.UTC) }
		e.factoryActiveReader = nil
		ctx := context.Background()
		payload := mustJSON(t, actionPayload{AccountID: "fa-2"})
		e.HandleAction(ctx, "factory.switchLocal", payload)
		if e.state.Factory.Selected != "fa-1" {
			t.Fatal("retired action changed account")
		}
		page := e.HandleAction(ctx, "factory.select", payload)
		if e.state.Factory.Selected != "fa-2" || len(h.secrets) > 0 {
			t.Fatal("account selection affected login or failed")
		}
		popover := e.RenderPopover()
		writeServiceFixture(t, "quota-switched"+suffix, page)
		writeServiceFixture(t, "quota-switched-mini"+suffix, popover)
		for _, blocks := range [][]UIBlock{page.Blocks, popover.Blocks} {
			cards := blocks[0].Items.([]UIMetricItem)
			found := false
			for _, card := range cards {
				if card.Label == "Factory Core" {
					t.Fatal("previous account's Core windows survived the switch")
				}
				if card.Label == "Factory Standard" {
					found = true
					if len(card.Tabs) != 0 || len(card.Rings) != 1 || card.Rings[0].Value != "100%" || card.Rings[0].Label != "5H" || len(card.Choices) != 2 || card.Choices[1].Style != "primary" {
						t.Fatal("account views diverged")
					}
				}
			}
			if !found {
				t.Fatal("missing Factory card")
			}
		}
	}
}
