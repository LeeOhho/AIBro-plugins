package service

import (
	"context"
	"encoding/json"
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

func TestOptionAOneCardPerPeriodicAndUnifiedServices(t *testing.T) {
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

	opts := Options{EnableCodex: true, EnableLocalAutoDetect: true}
	caps := fullV304Caps()

	for _, mini := range []bool{false, true} {
		for _, english := range []bool{false, true} {
			doc, ok := subscriptionInstruments(st, opts, caps, renderActivity{}, keychainImportHints{}, false, false, time.Now(), false, mini, english)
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

			// 2. Unified `services` block merges MiniMax Code (local balance) + OpenAI API (custom balance) — NO 1-row orphan!
			svcBlock := doc.Blocks[1]
			if svcBlock.Type != "instrument" || svcBlock.Panel["layout"] != "services" {
				t.Fatalf("expected unified services block, got %+v", svcBlock)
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
			if !mini {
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
				// Popover: NO edit.open inside popover rows; in-place refresh/pin ONLY + bottom Next Pin action!
				rawSvc, _ := json.Marshal(items)
				if strings.Contains(string(rawSvc), "edit.open") {
					t.Fatalf("popover rows must use in-place refresh/pin actions, never main-window edit.open: %s", rawSvc)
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
