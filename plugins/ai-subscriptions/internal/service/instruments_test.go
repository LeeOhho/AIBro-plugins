package service

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

func fullV304Caps() renderCapabilities {
	return renderCapabilities{
		instrument:    true,
		rings:         true,
		visual:        true,
		chartStyles:   true,
		chartRawScale: true,
		composition:   true,
	}
}

func subscriptionFixtureState() store.State {
	st := store.NewDefaultState()
	st.Codex = store.CodexSnapshot{
		PlanType:        "pro",
		Status:          "available",
		FiveHourPercent: rawFloatPtr(72),
		SevenDayPercent: rawFloatPtr(39),
		FiveHourResetAt: "2026-12-12T13:10:00Z",
		SevenDayResetAt: "2026-12-18T13:10:00Z",
	}
	st.Factory = store.FactoryState{
		SchemaVersion: 2,
		Selected:      "fa-1",
		Accounts: []store.FactoryAccount{
			{
				ID:     "fa-1",
				Label:  "alice.work@example.com",
				Status: "available",
				Quotas: []store.QuotaItem{
					{Kind: store.QuotaKindPercent, Pool: "standard", Window: "fiveHour", Amount: 100},
					{Kind: store.QuotaKindPercent, Pool: "standard", Window: "sevenDay", Amount: 52},
					{Kind: store.QuotaKindPercent, Pool: "standard", Window: "monthly", Amount: 86},
					{Kind: store.QuotaKindPercent, Pool: "core", Window: "sevenDay", Amount: 11},
				},
			},
			{
				ID:     "fa-2",
				Label:  "bob@example.com",
				Status: "available",
				Quotas: []store.QuotaItem{
					{Kind: store.QuotaKindPercent, Pool: "standard", Window: "fiveHour", Amount: 100},
				},
			},
		},
	}
	st.LocalSubs = []store.LocalSubSnapshot{
		{
			ID:     "minimax-code",
			Name:   "MiniMax Code",
			Symbol: "sparkles",
			Status: "available",
			Quotas: []store.QuotaItem{{Kind: store.QuotaKindPoints, Amount: 4200}},
		},
	}
	st.Providers = []store.ProviderRecord{
		{
			ID: "p-kodo", Name: "openkodo", BaseURL: "https://api.kodo.example/v1",
			Credentials: []store.CredentialRecord{{
				ID: "c-kodo", Enabled: true, ConnectionState: "connected",
				Quotas: []store.QuotaItem{
					{Kind: store.QuotaKindPercent, Window: "fiveHour", Amount: 100},
					{Kind: store.QuotaKindPercent, Window: "sevenDay", Amount: 99},
					{Kind: store.QuotaKindPercent, Window: "monthly", Amount: 60},
				},
			}},
		},
		{
			ID: "p-wallet", Name: "OpenAI API", BaseURL: "https://api.example.com/v1",
			Credentials: []store.CredentialRecord{{
				ID: "c-w1", Enabled: true, ConnectionState: "connected",
				Models:         []string{"a", "b", "a", "c", "d", "e", "f"},
				BalanceHistory: []float64{44, 43, 41, 39, 37, 12.84},
				Quotas:         []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 12.84}},
			}},
		},
	}

	return st
}

func TestOptionAOneCardPerPeriodicAndUnifiedServices(t *testing.T) {
	st := subscriptionFixtureState()
	opts := Options{EnableCodex: true, EnableLocalAutoDetect: true}
	caps := fullV304Caps()

	for _, mini := range []bool{false, true} {
		for _, english := range []bool{false, true} {
			doc, ok := subscriptionInstruments(st, opts, caps, renderActivity{}, keychainImportHints{}, nil, false, false, time.Now(), false, mini, english)
			if !ok {
				t.Fatalf("expected Option A layout (mini=%v, en=%v)", mini, english)
			}

			// 1. Top block MUST be multi-ring Bento (`metrics`), NEVER exploded `dials`!
			if len(doc.Blocks) < 2 || doc.Blocks[0].Type != "metrics" || doc.Blocks[0].Style != "bento" {
				t.Fatalf("expected top multi-ring Bento block, got %+v", doc.Blocks)
			}
			cards := doc.Blocks[0].Items.([]UIMetricItem)
			// Exactly 1 card per periodic subscription: Codex + Factory + openkodo = 3 cards (NOT 5–8 dials!).
			if len(cards) != 3 {
				t.Fatalf("expected 3 periodic Bento cards (Codex, Factory, openkodo), got %d: %+v", len(cards), cards)
			}
			var facCard *UIMetricItem
			for i := range cards {
				if cards[i].ID == "card-local-"+store.FactoryLocalID {
					facCard = &cards[i]
				}
			}
			if facCard == nil || len(facCard.Rings) != 4 || facCard.Rings[3].Label != "Core" || facCard.Rings[3].Tone != "critical" {
				t.Fatalf("expected Factory 1 card with 3 Standard rings + 4th critical Core ring, got %+v", facCard)
			}
			if !mini && !strings.Contains(facCard.Label, "alice.work") {
				t.Fatalf("expected main-page Factory card to show account handle, got %q", facCard.Label)
			}
			if mini && (facCard.Label != "Factory" || !strings.Contains(facCard.Detail, "alice.work")) {
				t.Fatalf("expected popover Factory card to keep clean title + footer handle, got label=%q detail=%q", facCard.Label, facCard.Detail)
			}

			// 2. Unified balance block merges MiniMax Code (local balance) + OpenAI API (custom balance) — NO 1-row orphan!
			svcBlock := doc.Blocks[1]
			if !mini {
				if svcBlock.Type != "instrument" || svcBlock.Panel["layout"] != "services" {
					t.Fatalf("expected main-window unified services block, got %+v", svcBlock)
				}
				items := svcBlock.Panel["items"].([]map[string]any)
				if len(items) != 2 {
					t.Fatalf("expected MiniMax Code + OpenAI API merged in one services panel, got %d: %+v", len(items), items)
				}
				// Quiet baseline: healthy balance rows must NOT carry green "正常" / "Active" status!
				for _, it := range items {
					if stVal, _ := it["status"].(string); stVal == "正常" || stVal == "Active" {
						t.Fatalf("healthy balance row must stay quiet without green normal badge: %+v", it)
					}
				}
				// Strictly <= 2 header actions on main page + non-empty quiet subtitle + 1-click Factory switch action!
				if len(doc.HeaderActions) != 2 || doc.Subtitle == "" {
					t.Fatalf("expected 2 header actions + summary subtitle on main page, got actions=%d sub=%q", len(doc.HeaderActions), doc.Subtitle)
				}
				if !english && items[1]["subtitle"] != "1 把 Key · 6 个模型" {
					t.Fatalf("expected distinct model count in subtitle, got %q", items[1]["subtitle"])
				}
				if _, ok := items[1]["samples"].([]float64); !ok {
					t.Fatalf("expected 24-pt balance sparkline samples on single-key currency provider")
				}
				rawPanel, _ := json.Marshal(svcBlock.Panel["actions"])
				if !strings.Contains(string(rawPanel), "edit.open") || !strings.Contains(string(rawPanel), "view.alerts") {
					t.Fatalf("expected 1-click Factory account shortcut and alerts action in panel, got %s", rawPanel)
				}
			} else {
				// Popover: clean compact tree list (`list(layout: "compact")`) with zero edit.open
				// and zero noisy per-row Refresh/More buttons on single-key / local rows.
				if svcBlock.Type != "list" || svcBlock.Layout != "compact" || svcBlock.ID != "pop-services" {
					t.Fatalf("expected popover pop-services compact list block, got %+v", svcBlock)
				}
				if len(svcBlock.Rows) != 2 {
					t.Fatalf("expected MiniMax Code + OpenAI API merged in pop-services, got %d: %+v", len(svcBlock.Rows), svcBlock.Rows)
				}
				for _, r := range svcBlock.Rows {
					if r.Badge == "正常" || r.Badge == "Active" {
						t.Fatalf("healthy popover balance row must stay quiet: %+v", r)
					}
					if r.Action != nil {
						t.Fatalf("local/single-key popover rows should have nil Action (no per-row refresh/more clutter): %+v", r)
					}
				}
				rawSvc, _ := json.Marshal(svcBlock.Rows)
				if strings.Contains(string(rawSvc), "edit.open") {
					t.Fatalf("popover rows must never include main-window edit.open: %s", rawSvc)
				}
				if len(doc.Blocks) < 3 || doc.Blocks[2].ID != "pop-quick-actions" {
					t.Fatalf("expected pop-quick-actions (Next Pin) in popover, got %+v", doc.Blocks)
				}
			}
		}
	}
}

func TestInstrumentAlertsSyncCardAndBadge(t *testing.T) {
	e := NewEngine(newFakeHost(), nil, nil)
	e.loadedFlag.Store(true)
	e.ApplyHostCapabilities([]string{"ui.instrument", "ui.rings", "ui.visual", "ui.chartStyles"})
	e.options.EnableCodex = true
	e.state.Codex = store.CodexSnapshot{PlanType: "pro", Status: "available", SevenDayPercent: rawFloatPtr(30)}

	// Default threshold 20%: 30% Codex stays green/healthy with NO sidebar badge.
	if e.ComputeBadge() != nil {
		t.Fatal("unexpected initial alert at 30% with 20% threshold")
	}
	p0 := e.RenderPage()
	if raw, _ := json.Marshal(p0); strings.Contains(string(raw), `"tone":"warning"`) {
		t.Fatalf("30%% card should stay green under 20%% threshold: %s", raw)
	}

	// Raise threshold to 35%: BOTH sidebar badge AND Codex card tone flip to warning!
	e.setQuotaAlerts(context.Background(), map[string]any{"enabled": true, "threshold": "35"})
	if e.ComputeBadge() == nil {
		t.Fatal("threshold 35% not applied to badge")
	}
	p35 := e.RenderPage()
	if raw, _ := json.Marshal(p35); !strings.Contains(string(raw), `"tone":"warning"`) || !strings.Contains(string(raw), "额度提醒 · 35%") {
		t.Fatalf("expected 35%% threshold to flag Codex card warning tone and show threshold on action: %s", raw)
	}

	// Mute alerts: BOTH sidebar badge AND card warning tone clear!
	e.setQuotaAlerts(context.Background(), map[string]any{"enabled": false, "threshold": "35"})
	if e.ComputeBadge() != nil {
		t.Fatal("mute not applied to badge")
	}
	pMuted := e.RenderPage()
	if raw, _ := json.Marshal(pMuted); strings.Contains(string(raw), `"tone":"warning"`) || !strings.Contains(string(raw), "额度提醒 · 已关") {
		t.Fatalf("expected muted alerts to clear card warning tone: %s", raw)
	}

	// Invalid threshold rejected without overwriting saved state.
	e.setQuotaAlerts(context.Background(), map[string]any{"enabled": true, "threshold": "101"})
	if quotaThreshold(e.state) != 0 {
		t.Fatal("invalid preference overwrote saved state")
	}
}

func TestNoQuotaFactoryHiddenEverywhereExceptManageAndFluidBentoSpans(t *testing.T) {
	e := NewEngine(newFakeHost(), nil, nil)
	e.loadedFlag.Store(true)
	e.ApplyHostCapabilities([]string{"ui.instrument", "ui.rings", "ui.visual", "ui.chartStyles"})
	e.options = Options{EnableCodex: true, EnableLocalAutoDetect: true}
	e.state.Codex = store.CodexSnapshot{Status: "available", PlanType: "pro", SevenDayPercent: rawFloatPtr(84)}
	e.state.LocalSubs = []store.LocalSubSnapshot{
		{ID: "minimax-code", Name: "MiniMax Code", Symbol: "sparkles", Status: "available", Quotas: []store.QuotaItem{{Kind: store.QuotaKindPoints, Amount: 4200}}},
		{ID: "workbuddy", Name: "WorkBuddy", Symbol: "person.crop.circle.badge.checkmark", Status: "available", Quotas: []store.QuotaItem{{Kind: store.QuotaKindPoints, Amount: 2422.87}}},
	}
	e.state.Factory = store.FactoryState{
		SchemaVersion: 2,
		Accounts: []store.FactoryAccount{{
			ID: "fa-exp", Label: "user@example.com", Status: "session_expired",
		}},
	}
	e.state.Providers = []store.ProviderRecord{
		{ID: "p-unsup", Name: "CatalogOnly", BaseURL: "https://catalog.example.com/v1", Credentials: []store.CredentialRecord{{ID: "c1", Enabled: true, ConnectionState: "connected", QuotaUnsupported: true}}},
		{ID: "p-usd", Name: "Wallet", BaseURL: "https://wallet.example.com/v1", Credentials: []store.CredentialRecord{{ID: "c2", Enabled: true, ConnectionState: "connected", Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 29}}}}},
	}

	// 1. Main Page: no-quota Factory and CatalogOnly MUST be completely hidden (zero placeholders,
	// zero "登录已过期", zero hardcoded "Factory 账号" button, quiet "余额与积分" header, accurate count).
	page := e.RenderPage()
	rawPage, _ := json.Marshal(page)
	if strings.Contains(string(rawPage), "Factory") || strings.Contains(string(rawPage), "登录已过期") || strings.Contains(string(rawPage), "CatalogOnly") {
		t.Fatalf("no-quota Factory and unsupported provider must not appear on main page: %s", rawPage)
	}
	if !strings.Contains(string(rawPage), "余额与积分") || !strings.Contains(string(rawPage), "WorkBuddy") || !strings.Contains(string(rawPage), "2.42k 积分") {
		t.Fatalf("expected clean '余额与积分' with WorkBuddy 2.42k 积分 on main page: %s", rawPage)
	}
	if page.Subtitle != "3 项本机订阅 · 1 个 API（1 把 Key）" {
		t.Fatalf("expected subtitle to count ONLY visible subs/APIs (3 local, 1 API), got %q", page.Subtitle)
	}

	// 2. Popover & Sidebar Badge: strictly quiet (zero false badge, zero Factory placeholder).
	if badge := e.ComputeBadge(); badge != nil {
		t.Fatalf("expected nil sidebar badge when Factory has no quota and all visible subs are healthy, got %+v", badge)
	}
	pop := e.RenderPopover()
	if pop.Badge != "" {
		t.Fatalf("expected empty popover footer badge, got badge=%q tone=%q", pop.Badge, pop.BadgeTone)
	}
	rawPop, _ := json.Marshal(pop)
	if strings.Contains(string(rawPop), "Factory") || strings.Contains(string(rawPop), "登录已过期") || strings.Contains(string(rawPop), "CatalogOnly") {
		t.Fatalf("no-quota Factory and unsupported provider must not appear in popover: %s", rawPop)
	}

	// 3. Manage Directory: strictly <= 2 header actions, keeps saved expired Factory & CatalogOnly manageable.
	dir := e.HandleAction(context.Background(), "view.directory", nil)
	if len(dir.HeaderActions) != 2 {
		t.Fatalf("manage directory headerActions must be <= 2, got %d", len(dir.HeaderActions))
	}
	rawDir, _ := json.Marshal(dir)
	if !strings.Contains(string(rawDir), "CatalogOnly") || !strings.Contains(string(rawDir), "登录已过期") {
		t.Fatalf("expected Manage directory to keep CatalogOnly and expired Factory manageable: %s", rawDir)
	}

	// 4. Zero Factory accounts -> NO fake "dir-add-factory" placeholder row in Manage directory!
	e.state.Factory.Accounts = nil
	dirNoFactory := e.HandleAction(context.Background(), "view.directory", nil)
	rawNoFactory, _ := json.Marshal(dirNoFactory)
	if strings.Contains(string(rawNoFactory), "dir-add-factory") {
		t.Fatalf("must not emit fake dir-add-factory placeholder row: %s", rawNoFactory)
	}

	// 5. Fluid Bento span packing works dynamically for any card position & count (no hardcoded indices).
	caps := fullV304Caps()
	ring1 := []UIRingItem{{ID: "r1", Label: "周", Fraction: 0.8}}
	ring3 := []UIRingItem{{ID: "r1", Label: "5H", Fraction: 0.9}, {ID: "r2", Label: "周", Fraction: 0.7}, {ID: "r3", Label: "月", Fraction: 0.6}}

	// 2 equal-density multi-ring cards on 3-col grid -> symmetric (no arbitrary 2:1 stretch).
	equal2 := []UIMetricItem{
		{ID: "a", Label: "A", Rings: ring3},
		{ID: "b", Label: "B", Rings: ring3},
	}
	applyBentoSpans(equal2, 3, store.FocusTarget{}, caps)
	if equal2[0].Span != nil || equal2[1].Span != nil {
		t.Fatalf("equal-density 2-card row should stay symmetric, got %+v %+v", equal2[0].Span, equal2[1].Span)
	}

	// 2 unequal-density cards (1 ring vs 3 rings) -> 3-ring card gets span=2 (1+2=3).
	unequal2 := []UIMetricItem{
		{ID: "codex", Label: "Codex", Rings: ring1},
		{ID: "kodo", Label: "openkodo", Rings: ring3},
	}
	applyBentoSpans(unequal2, 3, store.FocusTarget{}, caps)
	if unequal2[0].Span != nil || unequal2[1].Span == nil || *unequal2[1].Span != 2 {
		t.Fatalf("expected denser 3-ring card to take span=2 beside 1-ring card, got %+v %+v", unequal2[0].Span, unequal2[1].Span)
	}

	// 5 cards with dense multi-ring card at index 4 (tail!) -> dynamically packed to exact 3+3 rows!
	five := []UIMetricItem{
		{ID: "s1", Label: "S1", Rings: ring1},
		{ID: "s2", Label: "S2", Rings: ring1},
		{ID: "s3", Label: "S3", Rings: ring1},
		{ID: "s4", Label: "S4", Rings: ring1},
		{ID: "dense", Label: "Dense", Rings: ring3},
	}
	applyBentoSpans(five, 3, store.FocusTarget{}, caps)
	spanSum := 0
	for _, it := range five {
		if it.Span != nil {
			spanSum += *it.Span
		} else {
			spanSum++
		}
	}
	if spanSum != 6 || five[0].ID != "dense" || five[0].Span == nil || *five[0].Span != 2 {
		t.Fatalf("expected 5-card grid to dynamically pack tail dense card into [2+1]+[1+1+1]=6, got sum=%d items=%+v", spanSum, five)
	}

	// 4 cards with dense cards at indices 1 and 3 (NOT hardcoded 0 and 2!) -> exact [2+1]+[2+1]=6!
	four := []UIMetricItem{
		{ID: "s1", Label: "S1", Rings: ring1},
		{ID: "d1", Label: "D1", Rings: ring3},
		{ID: "s2", Label: "S2", Rings: ring1},
		{ID: "d2", Label: "D2", Rings: ring3},
	}
	applyBentoSpans(four, 3, store.FocusTarget{}, caps)
	row1 := 0
	row2 := 0
	for i, it := range four {
		w := 1
		if it.Span != nil {
			w = *it.Span
		}
		if i < 2 {
			row1 += w
		} else {
			row2 += w
		}
	}
	if row1 != 3 || row2 != 3 {
		t.Fatalf("expected 4-card grid to pack dynamically into [2+1]+[2+1], got row1=%d row2=%d items=%+v", row1, row2, four)
	}

	// Single multi-ring card on 2-col Popover -> spans full width (span=2) without empty half-row.
	onePop := []UIMetricItem{{ID: "kodo", Label: "openkodo", Rings: ring3}}
	applyBentoSpans(onePop, 2, store.FocusTarget{}, caps)
	if onePop[0].Span == nil || *onePop[0].Span != 2 {
		t.Fatalf("expected sole multi-ring card in 2-col popover to span=2, got %+v", onePop[0].Span)
	}
}

func TestUnifiedQuickAddForm(t *testing.T) {
	action := quickAddAction("primary", false)
	fields := action.Form.Fields
	if len(fields) != 5 || fields[0].Key != "baseURL" || fields[1].Kind != "secret" || !fields[1].Required || fields[2].Key != "name" || fields[2].Required {
		t.Fatalf("unexpected unified quick-add form fields: %+v", fields)
	}
	host := newFakeHost()
	eng := NewEngine(host, nil, &fakeAPIProber{})
	eng.loadedFlag.Store(true)
	eng.ApplyHostCapabilities([]string{"ui.instrument", "ui.rings"})

	// Reject malformed URL
	input := map[string]any{"baseURL": "https://bad.invalid@api.example.com", "apiKey": "fixture-private-1234"}
	eng.quickAdd(context.Background(), input)
	if len(eng.state.Providers) != 0 {
		t.Fatal("rejected address produced a provider")
	}

	// Blank name -> auto-named from host; private key never leaked to KV or rendered doc.
	input["baseURL"] = "api.example.com/v1/chat/completions"
	payload, _ := json.Marshal(map[string]any{"values": input})
	doc := eng.HandleAction(context.Background(), action.ID, payload)
	body, _ := json.Marshal(doc)

	// Custom name + extra batch keys in the SAME unified form!
	batchPayload, _ := json.Marshal(map[string]any{"values": map[string]any{
		"name":      "CustomRelay",
		"baseURL":   "https://relay.example.com/v1",
		"apiKey":    "fixture-key-alpha-1111",
		"extraKeys": "fixture-key-beta-2222\nfixture-key-gamma-3333",
	}})
	_ = eng.HandleAction(context.Background(), action.ID, batchPayload)
	eng.Stop()

	if len(eng.state.Providers) != 2 {
		t.Fatalf("expected 2 providers, got %+v", eng.state.Providers)
	}
	if eng.state.Providers[0].Name != "api.example.com" ||
		eng.state.Providers[0].BaseURL != "https://api.example.com/v1" || len(eng.state.Providers[0].Credentials) != 1 {
		t.Fatalf("quick add did not auto-name from normalized host: %+v", eng.state.Providers[0])
	}
	if eng.state.Providers[1].Name != "CustomRelay" || len(eng.state.Providers[1].Credentials) != 3 {
		t.Fatalf("expected unified form to support custom name + batch keys, got %+v", eng.state.Providers[1])
	}
	if strings.Contains(string(host.storage[store.StateStorageKey]), "fixture-private-1234") ||
		strings.Contains(string(body), "fixture-private-1234") {
		t.Fatal("private key surfaced in KV or UI doc")
	}
}

func findPopoverServicesBlock(t *testing.T, pop PopoverDocument) UIBlock {
	t.Helper()
	for _, b := range pop.Blocks {
		if b.ID == "pop-services" {
			return b
		}
	}
	t.Fatalf("expected pop-services block in popover, got %+v", pop.Blocks)
	return UIBlock{}
}

func TestPopoverMultiKeyExpandCollapsePureQuota(t *testing.T) {
	host := newFakeHost()
	eng := NewEngine(host, nil, nil)
	eng.loadedFlag.Store(true)
	eng.ApplyHostCapabilities([]string{"ui.instrument", "ui.rings", "ui.visual", "ui.chartStyles", "ui.activityState"})
	eng.options = Options{EnableCodex: false, EnableLocalAutoDetect: true}

	// 1. Multi-key independent USD URL (WOYAOPRO): 3 enabled keys + 1 disabled key; even if persisted
	//    p.Expanded is true, Popover MUST start collapsed showing aggregated total $807.16!
	// 2. Multi-key SHARED-quota URL (DeepSeek): must NOT show an expand button.
	// 3. Single-key URL (SingleAPI): must NOT show an expand button.
	// 4. Multi-key partial-failure URL (PartialAPI): expandable; expanded view reveals healthy key + error key.
	// 5. Multi-key mixed-units URL (MixedAPI): expandable; expanded view reveals USD key + CNY key.
	eng.state.Providers = []store.ProviderRecord{
		{
			ID:       "p-woyaopro",
			Name:     "WOYAOPRO",
			BaseURL:  "https://woyaopro.example.com/v1",
			Expanded: true, // persisted legacy flag must NOT force popover expanded by default
			Credentials: []store.CredentialRecord{
				{ID: "c1", Label: "主号", MaskedHint: "sk-•••1111", Enabled: true, ConnectionState: "connected", InvocationState: "verified", Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 500.00}}},
				{ID: "c2", Label: "sk-•••2222", MaskedHint: "sk-•••2222", Enabled: true, ConnectionState: "connected", Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 275.19}}},
				{ID: "c3", Label: "", MaskedHint: "sk-•••3333", Enabled: true, ConnectionState: "connected", Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 31.97}}},
				{ID: "c4", Label: "停用 Key", MaskedHint: "sk-•••4444", Enabled: false, ConnectionState: "connected", Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 999.00}}},
			},
		},
		{
			ID:               "p-deepseek",
			Name:             "DeepSeek",
			BaseURL:          "https://api.deepseek.com/v1",
			QuotaAggregation: store.QuotaAggShared,
			Credentials: []store.CredentialRecord{
				{ID: "d1", Label: "Key 1", MaskedHint: "sk-•••aaaa", Enabled: true, ConnectionState: "connected", Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "CNY", Amount: 14.71}}},
				{ID: "d2", Label: "Key 2", MaskedHint: "sk-•••bbbb", Enabled: true, ConnectionState: "connected", Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "CNY", Amount: 14.71}}},
			},
		},
		{
			ID:      "p-single",
			Name:    "SingleAPI",
			BaseURL: "https://single.example.com/v1",
			Credentials: []store.CredentialRecord{
				{ID: "s1", Label: "Key 1", MaskedHint: "sk-•••9999", Enabled: true, ConnectionState: "connected", Quotas: []store.QuotaItem{{Kind: store.QuotaKindPoints, Amount: 4200}}},
			},
		},
		{
			ID:      "p-partial",
			Name:    "PartialAPI",
			BaseURL: "https://partial.example.com/v1",
			Credentials: []store.CredentialRecord{
				{ID: "pa1", Label: "可用 Key", MaskedHint: "sk-•••p001", Enabled: true, ConnectionState: "connected", Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 50.00}}},
				{ID: "pa2", Label: "失效 Key", MaskedHint: "sk-•••p002", Enabled: true, ConnectionState: "failed", ConnectionError: "HTTP 401"},
			},
		},
		{
			ID:      "p-mixed",
			Name:    "MixedAPI",
			BaseURL: "https://mixed.example.com/v1",
			Credentials: []store.CredentialRecord{
				{ID: "m1", Label: "USD Key", MaskedHint: "sk-•••m001", Enabled: true, ConnectionState: "connected", Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 20.00}}},
				{ID: "m2", Label: "CNY Key", MaskedHint: "sk-•••m002", Enabled: true, ConnectionState: "connected", Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "CNY", Amount: 50.00}}},
			},
		},
	}

	// Default state: ALL collapsed, showing aggregated sums and zero child rows!
	pop0 := eng.RenderPopover()
	blk0 := findPopoverServicesBlock(t, pop0)
	if blk0.Type != "list" || blk0.Layout != "compact" {
		t.Fatalf("expected pop-services compact list, got type=%q layout=%q", blk0.Type, blk0.Layout)
	}
	if len(blk0.Rows) != 5 {
		t.Fatalf("expected 5 collapsed parent rows (0 child rows), got %d: %+v", len(blk0.Rows), blk0.Rows)
	}
	rowByID := func(rows []UIRowItem, id string) *UIRowItem {
		for i := range rows {
			if rows[i].ID == id {
				return &rows[i]
			}
		}
		return nil
	}

	// Alert provider (PartialAPI) sits first and is expandable.
	if blk0.Rows[0].ID != "pop-provider-p-partial" {
		t.Fatalf("expected alert provider p-partial first, got %q", blk0.Rows[0].ID)
	}
	woyao0 := rowByID(blk0.Rows, "pop-provider-p-woyaopro")
	if woyao0 == nil || woyao0.Value != "$807.16" || woyao0.Subtitle != "3 把 Key" || woyao0.Badge != "" {
		t.Fatalf("unexpected default WOYAOPRO row: %+v", woyao0)
	}
	if woyao0.Action == nil || woyao0.Action.ID != "popover.provider.toggleExpand" || woyao0.Action.Title != "展开" || woyao0.Action.SystemImage != "chevron.down" {
		t.Fatalf("expected collapsed Expand action on WOYAOPRO, got %+v", woyao0.Action)
	}

	// Shared-quota DeepSeek and single-key SingleAPI MUST NOT have expand action.
	if ds := rowByID(blk0.Rows, "pop-provider-p-deepseek"); ds == nil || ds.Action != nil || !strings.Contains(ds.Subtitle, "共享额度") {
		t.Fatalf("shared-quota DeepSeek must not be expandable: %+v", ds)
	}
	if sg := rowByID(blk0.Rows, "pop-provider-p-single"); sg == nil || sg.Action != nil {
		t.Fatalf("single-key SingleAPI must not be expandable: %+v", sg)
	}
	// Mixed-units provider is expandable so users can inspect individual key currencies.
	if mx := rowByID(blk0.Rows, "pop-provider-p-mixed"); mx == nil || mx.Action == nil || mx.Value != "口径不一致" {
		t.Fatalf("mixed-units MixedAPI should be expandable: %+v", mx)
	}

	// Toggle expand on WOYAOPRO: immediate popover invalidation, ZERO storage write, ZERO menubar push!
	payloadWoyao, _ := json.Marshal(map[string]any{"providerId": "p-woyaopro"})
	_ = eng.HandleAction(context.Background(), "popover.provider.toggleExpand", payloadWoyao)
	if len(host.storage) != 0 {
		t.Fatalf("popover expand toggle must be ephemeral in-memory only (0 storage writes), got %+v", host.storage)
	}
	if len(host.menuBarPushes) != 0 {
		t.Fatalf("popover expand toggle must not push menubar updates, got %d", len(host.menuBarPushes))
	}
	if len(host.invalidateTargets) != 1 || host.invalidateTargets[0] != "popover" {
		t.Fatalf("expected immediate single 'popover' invalidation, got %+v", host.invalidateTargets)
	}

	pop1 := eng.RenderPopover()
	blk1 := findPopoverServicesBlock(t, pop1)
	if len(blk1.Rows) != 8 { // 5 parents + 3 enabled WOYAOPRO children (disabled c4 excluded)
		t.Fatalf("expected 8 rows after expanding WOYAOPRO, got %d: %+v", len(blk1.Rows), blk1.Rows)
	}
	woyao1 := rowByID(blk1.Rows, "pop-provider-p-woyaopro")
	if woyao1 == nil || woyao1.Action == nil || woyao1.Action.Title != "收起" || woyao1.Action.SystemImage != "chevron.up" {
		t.Fatalf("expected Collapse action on expanded WOYAOPRO, got %+v", woyao1)
	}
	if rowByID(blk1.Rows, "pop-cred-p-woyaopro-c4") != nil {
		t.Fatal("disabled credential c4 must not appear in expanded popover rows")
	}

	// Verify each expanded child row: indentLevel == 1, pure quota display (Action == nil),
	// quiet baseline (no noisy green checkmark / done state), no duplicated hint subtitle.
	c1 := rowByID(blk1.Rows, "pop-cred-p-woyaopro-c1")
	c2 := rowByID(blk1.Rows, "pop-cred-p-woyaopro-c2")
	c3 := rowByID(blk1.Rows, "pop-cred-p-woyaopro-c3")
	if c1 == nil || c1.IndentLevel == nil || *c1.IndentLevel != 1 || c1.Title != "主号" || c1.Subtitle != "sk-•••1111" || c1.Value != "$500" || c1.Action != nil || c1.Badge != "" || c1.State != "" || c1.Symbol != "" {
		t.Fatalf("unexpected child row c1: %+v", c1)
	}
	if c2 == nil || c2.IndentLevel == nil || *c2.IndentLevel != 1 || c2.Title != "sk-•••2222" || c2.Subtitle != "" || c2.Value != "$275.19" || c2.Action != nil {
		t.Fatalf("expected c2 with label==hint to omit duplicate subtitle, got %+v", c2)
	}
	if c3 == nil || c3.IndentLevel == nil || *c3.IndentLevel != 1 || c3.Title != "sk-•••3333" || c3.Subtitle != "" || c3.Value != "$31.97" || c3.Action != nil {
		t.Fatalf("expected c3 with empty label to fall back to masked hint, got %+v", c3)
	}

	// Expand PartialAPI + MixedAPI and verify English locale labels too.
	payloadPartial, _ := json.Marshal(map[string]any{"providerId": "p-partial"})
	payloadMixed, _ := json.Marshal(map[string]any{"providerId": "p-mixed"})
	_ = eng.HandleAction(context.Background(), "popover.provider.toggleExpand", payloadPartial)
	_ = eng.HandleAction(context.Background(), "popover.provider.toggleExpand", payloadMixed)

	eng.SetLocale("en")
	popEn := eng.RenderPopover()
	blkEn := findPopoverServicesBlock(t, popEn)
	if w := rowByID(blkEn.Rows, "pop-provider-p-woyaopro"); w == nil || w.Action == nil || w.Action.Title != "Collapse" || w.Subtitle != "3 keys" {
		t.Fatalf("unexpected English expanded WOYAOPRO row: %+v", w)
	}
	pa1 := rowByID(blkEn.Rows, "pop-cred-p-partial-pa1")
	pa2 := rowByID(blkEn.Rows, "pop-cred-p-partial-pa2")
	if pa1 == nil || pa1.Value != "$50" || pa1.Badge != "" || pa1.Action != nil {
		t.Fatalf("unexpected healthy partial child pa1: %+v", pa1)
	}
	if pa2 == nil || pa2.Value != "—" || pa2.Badge != "Failed" || pa2.BadgeTone != "critical" || !strings.Contains(pa2.Subtitle, "HTTP 401") || pa2.Action != nil {
		t.Fatalf("unexpected failed partial child pa2: %+v", pa2)
	}
	m1 := rowByID(blkEn.Rows, "pop-cred-p-mixed-m1")
	m2 := rowByID(blkEn.Rows, "pop-cred-p-mixed-m2")
	if m1 == nil || m1.Value != "$20" || m2 == nil || m2.Value != "¥50" {
		t.Fatalf("expected mixed-unit child rows to reveal $20 and ¥50, got m1=%+v m2=%+v", m1, m2)
	}

	// Toggle WOYAOPRO again -> collapses back cleanly!
	_ = eng.HandleAction(context.Background(), "popover.provider.toggleExpand", payloadWoyao)
	popCollapsed := eng.RenderPopover()
	blkCollapsed := findPopoverServicesBlock(t, popCollapsed)
	if rowByID(blkCollapsed.Rows, "pop-cred-p-woyaopro-c1") != nil {
		t.Fatal("WOYAOPRO child rows should disappear after collapsing")
	}
	if w := rowByID(blkCollapsed.Rows, "pop-provider-p-woyaopro"); w == nil || w.Action == nil || w.Action.Title != "Expand" || w.Action.SystemImage != "chevron.down" {
		t.Fatalf("expected WOYAOPRO button to flip back to Expand, got %+v", w)
	}

	// Deleting an expanded provider cleans up in-memory expansion map.
	eng.handleDeleteProvider(context.Background(), "p-partial", map[string]any{"confirm": true})
	if eng.popoverExpandedProviders["p-partial"] {
		t.Fatal("deleting provider should clear its popoverExpandedProviders entry")
	}

	// Protocol 100-row cap safety: flattening large expanded groups never exceeds 100 rows
	// and never emits a partial child subset.
	var huge [][]UIRowItem
	for i := 0; i < 40; i++ {
		pid := fmt.Sprintf("p-%d", i)
		group := []UIRowItem{{
			ID: "pop-provider-" + pid, IndentLevel: intPtr(0), Title: pid,
			Action: &UIAction{ID: "popover.provider.toggleExpand", Title: "收起", SystemImage: "chevron.up", Style: "quiet"},
		}}
		for j := 0; j < 3; j++ {
			group = append(group, UIRowItem{ID: fmt.Sprintf("pop-cred-%s-%d", pid, j), IndentLevel: intPtr(1), Title: fmt.Sprintf("K%d", j)})
		}
		huge = append(huge, group)
	}
	capped := flattenPopoverRowGroups(huge, false)
	if len(capped) > maxPopoverListRows {
		t.Fatalf("flattenPopoverRowGroups exceeded 100-row protocol cap: got %d", len(capped))
	}
	// 40 parents + 20 * 3 children = 100 rows exact; 21st parent reverts to Expand!
	if len(capped) != 100 {
		t.Fatalf("expected exact 100 packed rows (40 parents + 20 expanded groups of 3), got %d", len(capped))
	}
	reverted := rowByID(capped, "pop-provider-p-20")
	if reverted == nil || reverted.Action == nil || reverted.Action.Title != "展开" || reverted.Action.SystemImage != "chevron.down" {
		t.Fatalf("expected unexpanded overflow parent p-20 to revert action to Expand, got %+v", reverted)
	}
}
