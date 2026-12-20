package service

import (
	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/hostrpc"
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

func currentPeriodHost(e *Engine) {
	e.ApplyHostCapabilities([]string{"ui.metric.selection", "ui.metric.tabs", "ui.metric.periodDetails", "ui.instrument", "ui.page.transient", "ui.form.alternative", "host.menubar.sidebar"})
}

func TestVisibleWindowsKeepTheirOwnReadingAndDeadline(t *testing.T) {
	now := time.Date(2026, 12, 20, 1, 9, 0, 0, time.Local)
	e := NewEngine(newFakeHost(), nil, nil)
	defer e.Stop()
	e.loadedFlag.Store(true)
	e.now = func() time.Time { return now }
	currentPeriodHost(e)
	st := store.NewDefaultState()
	checked := now.Format(time.RFC3339)
	day := now.Add(24 * time.Hour).Format(time.RFC3339)
	week := now.Add(5 * 24 * time.Hour).Format(time.RFC3339)
	st.Codex = store.CodexSnapshot{Status: "available", PlanType: "pro", LastCheckedAt: checked, SevenDayPercent: rawFloatPtr(60), SevenDayResetAt: week, FiveHourPercent: rawFloatPtr(0), FiveHourResetAt: checked}
	item := func(w, s string, x float64, at string) store.QuotaItem {
		return store.QuotaItem{Kind: store.QuotaKindPercent, Window: w, Scope: s, Amount: x, ResetAt: at}
	}
	periods := []store.QuotaItem{item("fiveHour", "", 99.4781, day), item("sevenDay", "", 97.0888, week), item("monthly", "", 65.0831, ""), item("fiveHour", "requests", 0, ""), item("overall", "modelRequests", 1, "")}
	st.Providers = []store.ProviderRecord{{ID: "kodo", Name: "OpenKodo", BaseURL: "https://api.openkodo.dev/v1", Credentials: []store.CredentialRecord{{ID: "1", Enabled: true, LastCheckedAt: checked, Quotas: periods, SelectedModel: "example", Models: []string{"a", "b"}}}}}
	st.Focus = store.FocusTarget{Kind: "provider", ProviderID: "kodo"}
	e.state = st
	e.expandedService = "kodo"
	for _, lang := range []string{"zh-Hans", "en"} {
		e.SetLocale(lang)
		en := lang == "en"
		page := e.RenderPage()
		mini := e.RenderPopover()
		writeServiceFixture(t, "periods"+tr(en, "", "-en"), page)
		writeServiceFixture(t, "periods-mini"+tr(en, "", "-en"), mini)
		for i, doc := range []PageDocument{page, {Blocks: mini.Blocks}} {
			c := subscriptionCards(doc)
			if len(c) != 2 || len(c[0].Rings) != 1 || c[0].Rings[0].Value != "60%" || len(c[1].Rings) != 3 || c[1].Rings[0].Value != "99%" || c[1].Rings[1].Value != "97%" || c[1].Rings[2].Value != "65%" || c[1].Badge != "" {
				t.Errorf("window count or expired reading %d", len(c))
				continue
			}
			wire := string(mustJSON(t, c[1]))
			if strings.Contains(wire, "次数") || strings.Contains(wire, "req") || strings.Contains(wire, "modelRequests") {
				t.Error("a counter leaked")
			}
			if i == 0 && (c[1].Detail != "" || c[1].Rings[0].Detail == "" || c[1].Rings[1].Detail == "" || c[1].Rings[2].Detail != "" ||
				!strings.Contains(wire, "service.remove") || !strings.Contains(wire, tr(en, "移除服务", "Remove service"))) {
				t.Error("main row must own all reset times and its removal")
			}
			if i == 1 && (!strings.HasPrefix(c[1].Detail, "5H") || strings.Contains(wire, "service.remove")) {
				t.Error("menu only gives nearest reset")
			}
		}
		var menu map[string]any
		_ = json.Unmarshal(mustJSON(t, e.RenderMenuBar()), &menu)
		if menu["sidebarText"] != "" || menu["sidebarAttention"] != false || menu["needsAttention"] != false || e.ComputeBadge() != nil {
			t.Error("hidden counter or stale warning still drives status")
		}
	}
	if len(e.state.Providers[0].Credentials[0].Quotas) != 5 {
		t.Fatal("render mutated persisted facts")
	}
	e.SetLocale("zh-Hans")
	periods[0].Amount = 19.9
	periods[1].Amount = 20
	periods[2].Unlimited = true
	c := subscriptionCards(e.RenderPage())
	if len(c) != 2 || c[1].Rings[0].Tone != "critical" || c[1].Rings[0].Value != "<20%" || c[1].Rings[1].Tone == "critical" || c[1].Rings[2].Value != "∞" {
		t.Error("threshold must bind unrounded amount and distinguish infinity")
	}
	periods[0].Amount = 0
	periods[1].Amount = 101
	periods[2].Unlimited = false
	periods[2].Amount = -2
	c = subscriptionCards(e.RenderPage())
	if len(c) != 2 || len(c[1].Rings) != 1 || c[1].Rings[0].Value != "0%" {
		t.Error("only true zero should remain")
	}
	e.state.MuteQuotaAlerts = true
	if e.ComputeBadge() != nil {
		t.Error("saved mute ignored")
	}
	now = now.Add(time.Hour)
	if len(subscriptionCards(e.RenderPage())) != 0 || strings.Contains(string(mustJSON(t, e.RenderPopover())), "%") || !strings.Contains(string(mustJSON(t, e.RenderPage())), "service.remove") {
		t.Error("expired cache cannot act as live, saved service must remain removable")
	}
}

func TestServicePoolsAndSpecializedWindowsStayIdentifiable(t *testing.T) {
	now := time.Date(2026, 12, 20, 1, 9, 0, 0, time.Local)
	e := NewEngine(newFakeHost(), nil, nil)
	defer e.Stop()
	e.loadedFlag.Store(true)
	e.now = func() time.Time { return now }
	currentPeriodHost(e)
	st := store.NewDefaultState()
	at := now.Format(time.RFC3339)
	st.LocalSubs = []store.LocalSubSnapshot{{ID: "claude-code", Status: "available", Name: "Claude", LastCheckedAt: at, Quotas: []store.QuotaItem{
		{Kind: store.QuotaKindPercent, Window: "sevenDay", Amount: 56}, {Kind: store.QuotaKindPercent, Window: "sevenDay", Scope: "fable", Amount: 10}}}}
	for _, mode := range []string{"sum", "shared"} {
		p := store.ProviderRecord{ID: mode, Name: mode, BaseURL: "https://" + mode + ".example/v1", QuotaAggregation: mode}
		for _, id := range []string{"1", "2", "3"} {
			p.Credentials = append(p.Credentials, store.CredentialRecord{ID: mode + id, Enabled: true, LastCheckedAt: at, Models: []string{"same", id}, Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Amount: 15, Currency: "USD"}}})
		}
		st.Providers = append(st.Providers, p)
	}
	e.state = st
	e.expandedService = "sum"
	for _, lang := range []string{"zh-Hans", "en"} {
		e.SetLocale(lang)
		en := lang == "en"
		page := e.RenderPage()
		cards := subscriptionCards(page)
		if len(cards) != 2 || cards[0].Badge != "" || len(cards[0].Rings) != 1 || cards[1].Rings[0].Value != "10%" {
			t.Error("model shortage polluted base plan")
		}
		for i, doc := range []any{page, e.RenderPopover()} {
			text := string(mustJSON(t, doc))
			for _, sample := range []string{tr(en, "专项额度", "Special allowances"), "Fable", "$45", "$15", tr(en, "独立合计", "Independent total"), tr(en, "账号共享", "Shared account")} {
				if !strings.Contains(text, sample) {
					t.Errorf("missing pool %s", sample)
				}
			}
			if i == 0 && (!strings.Contains(text, tr(en, "移除服务（3 把 Key）", "Remove service (3 keys)")) || !strings.Contains(text, tr(en, "4 个模型", "4 models"))) {
				t.Error("detail must identify the union and the affected credentials")
			}
		}
	}
}

func TestPickerIsBoundToCurrentVisit(t *testing.T) {
	probe := &fakeAPIProber{probeResp: func(config.Source) *gatewayv1.ProbeSourceResponse {
		return &gatewayv1.ProbeSourceResponse{Reachable: false}
	}}
	e := NewEngine(newFakeHost(), nil, probe)
	defer e.Stop()
	e.loadedFlag.Store(true)
	e.SetLocalAPIScanner(&explicitScanner{})
	currentPeriodHost(e)
	page := e.HandleAction(context.Background(), "service.discover", nil)
	if e.scanSession == nil {
		t.Fatal("no session")
	}
	id := e.scanSession.ID
	if !strings.Contains(string(mustJSON(t, page)), `"transientSession":"`+id+`"`) {
		t.Error("page not tied to scan")
	}
	candidate := e.scanSession.Candidates[0].Keys[0].KeyID
	page = e.HandleAction(context.Background(), "service.import", mustJSON(t, actionPayload{CandidateID: candidate}))
	if len(page.Blocks) != 1 || page.Blocks[0].Panel == nil {
		t.Fatal("failed candidate vanished")
	}
	rows := page.Blocks[0].Panel["items"].([]map[string]any)
	if len(rows) != 2 || rows[0]["tone"] != "warning" || rows[1]["tone"] != nil || strings.Contains(rows[0]["subtitle"].(string), "检查 URL 和 Key") {
		t.Fatal("unrelated or speculative warning")
	}
	e.DismissPage("previous")
	if e.scanSession == nil {
		t.Fatal("previous dismissal closed new picker")
	}
	saved := e.scanSession
	e.DismissPage(id)
	e.HandleAction(context.Background(), "service.import", mustJSON(t, actionPayload{CandidateID: candidate}))
	if e.scanSession != nil || saved.Candidates[0].Keys[0].RawKey != "" || len(probe.probedKeys) != 1 {
		t.Fatal("stale import")
	}
}

func TestServiceRemovalRequiresTheShownKeyCount(t *testing.T) {
	ctx := context.Background()
	host := newFakeHost()
	e := NewEngine(host, nil, nil)
	defer e.Stop()
	e.loadedFlag.Store(true)
	currentPeriodHost(e)
	now := time.Date(2026, 12, 20, 1, 9, 0, 0, time.Local)
	e.now = func() time.Time { return now }
	p := store.ProviderRecord{ID: "wallet", Name: "Wallet", BaseURL: "https://wallet.example/v1", Credentials: []store.CredentialRecord{{ID: "one", Enabled: true}, {ID: "two", Enabled: true}}}
	if err := store.SaveProviderSecrets(ctx, host, p.ID, map[string]string{"one": "fixture-key1", "two": "fixture-key2"}); err != nil {
		t.Fatal(err)
	}
	e.state = store.NewDefaultState()
	e.state.Providers = []store.ProviderRecord{{ID: "first", BaseURL: "https://first.example/v1"}, p, {ID: "last", BaseURL: "https://last.example/v1"}}
	e.expandedService = p.ID
	act := func(count string) {
		e.HandleAction(ctx, "service.remove", mustJSON(t, actionPayload{ProviderID: p.ID, KeyCount: count}))
	}
	act("1")
	if len(e.state.Providers) != 3 || len(e.state.RemovedServices) != 0 {
		t.Fatal("an obsolete removal affected another key")
	}
	if !strings.Contains(string(mustJSON(t, e.RenderPage())), `"keyCount":"2"`) {
		t.Fatal("no count binding")
	}
	act("2")
	if len(e.state.Providers) != 2 || len(e.state.RemovedServices) != 1 {
		t.Fatal("current row failed to remove")
	}
	now = now.Add(29 * time.Second)
	e.HandleAction(ctx, "service.undo", mustJSON(t, actionPayload{Receipt: e.state.RemovedServices[0].Receipt}))
	if len(e.state.Providers) != 3 || e.state.Providers[1].ID != p.ID || len(e.state.Providers[1].Credentials) != 2 {
		t.Fatal("did not restore service at original position")
	}
	if secrets, err := store.LoadProviderSecrets(ctx, host, p.ID); err != nil || len(secrets) != 2 {
		t.Fatal("undo did not retain both credentials")
	}
}

func TestPeriodStalenessIsPerAccountWithoutMutatingOriginal(t *testing.T) {
	now := time.Date(2026, 12, 20, 1, 9, 0, 0, time.Local)
	e := NewEngine(newFakeHost(), nil, nil)
	defer e.Stop()
	e.loadedFlag.Store(true)
	e.now = func() time.Time { return now }
	currentPeriodHost(e)
	st := subscriptionFixtureState()
	a := &st.Factory.Accounts[0]
	a.CheckedAt = now.Format(time.RFC3339)
	a.Quotas[0].ResetAt = now.Format(time.RFC3339)
	st.Factory.Accounts[1].CheckedAt = now.Add(time.Hour).Format(time.RFC3339)
	st.Factory.Accounts[1].Status = "session_expired"
	st.Factory.Accounts[1].Renewal = "missing_refresh"
	e.state = st
	for _, doc := range []any{e.RenderPage(), e.RenderPopover()} {
		s := string(mustJSON(t, doc))
		if !strings.Contains(s, "Droid") || strings.Contains(s, "100%") || strings.Contains(s, "factory.select") || strings.Contains(s, "Codex Pro") || strings.Contains(s, "$0") {
			t.Fatal("stale, wrong account or missing login direction")
		}
	}
	if e.state.Factory.Accounts[0].Quotas[0].Window != "fiveHour" || len(e.state.Factory.Accounts[0].Quotas) != 4 {
		t.Fatal("display changed original account data")
	}
	e.SetLocalAPIScanner(&explicitScanner{})
	blank := store.NewDefaultState()
	e.state = blank
	add := e.RenderPopover().Blocks[0].Action
	if add == nil || !add.OpenInWindow || add.Form == nil || add.Form.Alternative == nil {
		t.Fatal("empty menu must open the same complete form in the app")
	}
}

func TestExpiredPeriodIsNotCoveredByFreshGlobalRefresh(t *testing.T) {
	now := time.Date(2026, 12, 20, 12, 0, 0, 0, time.UTC)
	for _, scheduled := range []bool{true, false} {
		host := newFakeHost()
		host.scheduleList = []hostrpc.ScheduleListItem{{ID: hostScheduleRefreshID, Kind: "interval", EverySeconds: 300}}
		e := NewEngine(host, nil, nil)
		defer e.Stop()
		e.now = func() time.Time { return now }
		e.loadedFlag.Store(true)
		caps := []string{"ui.metric.periodDetails", "host.menubar.sidebar"}
		if scheduled {
			caps = append(caps, "host.schedule")
		}
		e.ApplyHostCapabilities(caps)
		e.ApplyOptions(map[string]any{"refreshIntervalSeconds": 300})
		at := func(s int) string { return now.Add(time.Duration(s) * time.Second).Format(time.RFC3339) }
		e.state = store.NewDefaultState()
		e.state.LastFullRefreshAt = at(-50)
		e.state.Codex = store.CodexSnapshot{Status: "available", PlanType: "pro", LastCheckedAt: at(-60),
			FiveHourPercent: rawFloatPtr(46), FiveHourResetAt: at(60), SevenDayPercent: rawFloatPtr(77), SevenDayResetAt: at(3600)}
		for _, tc := range []struct {
			checked, reset int
			need           bool
		}{{-60, 60, false}, {-60, 0, true}, {-60, -1, true}, {-301, 3600, true}} {
			e.state.Codex.FiveHourResetAt = at(tc.reset)
			e.state.Codex.LastCheckedAt = at(tc.checked)
			active, refresh := e.syncHostScheduleOnStartup(t.Context())
			shown := e.displayStateSummaryLocked().Codex.FiveHourPercent != nil
			if active != scheduled || (refresh == refreshExpired) != tc.need || refresh == refreshEverything || shown == tc.need {
				t.Errorf("scheduled %t, case %+v: active %t, refresh %v, visible %t", scheduled, tc, active, refresh, shown)
			}
		}
		if scheduled {
			host.scheduleList[0].MissedSlots = 1
			host.scheduleList[0].PendingDelivery = true
			if active, refresh := e.syncHostScheduleOnStartup(t.Context()); !active || refresh != refreshNothing {
				t.Fatal("queued delivery already owns this refresh")
			}
		}
	}
}

func TestRenderRechecksOnlyTheExpiredAccountOnce(t *testing.T) {
	now := time.Date(2026, 12, 20, 10, 0, 0, 0, time.UTC)
	host := newFakeHost()
	probes := &fakeAPIProber{}
	e := NewEngine(host, nil, probes)
	defer e.Stop()
	e.now = func() time.Time { return now }
	currentPeriodHost(e)
	e.loadedFlag.Store(true)
	e.options.RefreshIntervalSeconds = 300
	e.state = store.NewDefaultState()
	previous := now.Add(-time.Minute).Format(time.RFC3339)
	e.state.LastFullRefreshAt = previous
	item := func(id string, until int) store.CredentialRecord {
		q := store.QuotaItem{Kind: store.QuotaKindPercent, Window: "fiveHour", Amount: 53,
			ResetAt: now.Add(time.Duration(until) * time.Second).Format(time.RFC3339)}
		week := q
		week.Window = "sevenDay"
		return store.CredentialRecord{ID: id, Enabled: true, ConnectionState: "connected", LastCheckedAt: previous, Quotas: []store.QuotaItem{q, week}}
	}
	p := store.ProviderRecord{ID: "svc", Name: "Service", BaseURL: "https://api.example.org/v1", Protocol: store.ProtocolOpenAI,
		Credentials: []store.CredentialRecord{item("expire", 1), item("current", 600), item("off", 1), item("limited", 1)}}
	p.Credentials[2].Enabled = false
	p.Credentials[3].BackoffUntil = now.Add(time.Hour).Format(time.RFC3339)
	e.state.Providers = []store.ProviderRecord{p}
	if err := store.SaveProviderSecrets(t.Context(), host, p.ID, map[string]string{"expire": "one", "current": "two", "off": "three", "limited": "four"}); err != nil {
		t.Fatal(err)
	}
	if len(e.claimExpired(false)) != 0 {
		t.Fatal("pre-empted future reset")
	}
	now = now.Add(time.Second)
	if len(e.claimExpired(true)) != 0 {
		t.Fatal("render raced initialization")
	}
	e.startupChecked = true
	e.pendingIntervalUntil = now.Add(time.Minute)
	if len(e.claimExpired(true)) != 0 {
		t.Fatal("duplicated queued delivery")
	}
	e.pendingIntervalUntil = time.Time{}
	e.credentialOrders["expire"] = 1
	if len(e.claimExpired(true)) != 0 {
		t.Fatal("duplicated in-flight read")
	}
	delete(e.credentialOrders, "expire")
	for range 10 {
		e.RecheckExpiredReadings()
	}
	e.wg.Wait()
	if len(probes.probedKeys) != 1 || probes.probedKeys[0] != "one" || len(probes.verifiedKeys) != 0 {
		t.Fatal("recheck must read only the expired credential once")
	}
	st := e.state
	if st.LastFullRefreshAt != previous || st.Providers[0].Credentials[0].LastCheckedAt != now.Format(time.RFC3339) ||
		st.Providers[0].Credentials[1].LastCheckedAt != previous {
		t.Fatal("wrong account acquired a new timestamp")
	}
}

func TestExpiredReadingsStayScopedDuringActivity(t *testing.T) {
	e := NewEngine(newFakeHost(), nil, nil)
	defer e.Stop()
	now := time.Date(2026, 12, 20, 10, 0, 0, 0, time.UTC)
	e.now = func() time.Time { return now }
	e.loadedFlag.Store(true)
	e.startupChecked = true
	e.options = Options{RefreshIntervalSeconds: 300, EnableLocalAutoDetect: true, EnableCodex: true}
	stamp := now.Add(-time.Minute).Format(time.RFC3339)
	window := store.QuotaItem{Kind: store.QuotaKindPercent, Window: "fiveHour", Amount: 10, ResetAt: stamp}
	counter := window
	counter.Scope = "requests"
	e.state = store.NewDefaultState()
	e.state.Codex = store.CodexSnapshot{Status: "available", LastCheckedAt: stamp, SevenDayPercent: rawFloatPtr(0), SevenDayResetAt: stamp}
	e.state.LocalSubs = []store.LocalSubSnapshot{
		{ID: "local", Status: "available", LastCheckedAt: stamp, Quotas: []store.QuotaItem{window}},
		{ID: "old", Status: "available", LastCheckedAt: stamp, Quotas: []store.QuotaItem{counter}},
	}
	e.state.Factory.Accounts = []store.FactoryAccount{
		{ID: "account", Status: "available", CheckedAt: stamp, Quotas: []store.QuotaItem{window}},
		{ID: "retired", Status: "session_expired", Renewal: "invalid_grant", CheckedAt: stamp, Quotas: []store.QuotaItem{window}},
	}
	if len(e.claimExpired(true)) != 0 {
		t.Fatal("legacy host")
	}
	currentPeriodHost(e)
	group := e.claimExpired(true)
	if len(group) != 3 || group[0].kind != "codex" || group[1].id != "local" || group[2].id != "account" {
		t.Fatal("unexpected targets")
	}
	e.codexBusy, e.localBusy, e.busyFactory["account"] = true, true, true
	if len(e.claimExpired(true)) != 0 {
		t.Fatal("duplicated active probes")
	}
	e.codexBusy, e.localBusy, e.busyFactory["account"] = false, false, false
	if len(e.claimExpired(true)) != 0 {
		t.Fatal("transient busy state must not lose reservations")
	}
	now = now.Add(300 * time.Second)
	e.options.EnableLocalAutoDetect = false
	e.options.EnableCodex = false
	if g := e.claimExpired(true); len(g) != 1 || g[0].id != "account" {
		t.Fatal("stale reservation, disabled source or retired session")
	}
}

func TestFreshReadingCanReachAnotherResetBeforeTheNextTick(t *testing.T) {
	// A five-hour and a weekly window may reset seconds apart. The interim
	// result must release the first reservation even if there was no render.
	now := time.Date(2026, 12, 20, 10, 0, 0, 0, time.UTC)
	e := NewEngine(newFakeHost(), nil, nil)
	defer e.Stop()
	e.now = func() time.Time { return now }
	e.options = Options{EnableLocalAutoDetect: true, RefreshIntervalSeconds: 300}
	e.loadedFlag.Store(true)
	currentPeriodHost(e)
	snapshot := func(short, long int) store.LocalSubSnapshot {
		at := func(n int) string { return now.Add(time.Duration(n) * time.Second).Format(time.RFC3339) }
		return store.LocalSubSnapshot{ID: "sample", Status: "available", LastCheckedAt: at(0), Quotas: []store.QuotaItem{
			{Kind: store.QuotaKindPercent, Window: "fiveHour", Amount: 14, ResetAt: at(short)},
			{Kind: store.QuotaKindPercent, Window: "sevenDay", Amount: 32, ResetAt: at(long)},
		}}
	}
	e.state = store.NewDefaultState()
	e.state.LastFullRefreshAt = now.Add(-time.Minute).Format(time.RFC3339)
	e.state.LocalSubs = []store.LocalSubSnapshot{snapshot(0, 10)}
	e.localScanner = &fakeLocalScanner{snaps: []store.LocalSubSnapshot{snapshot(18000, 10)}}
	e.refreshExpiredReadings(t.Context())
	if len(e.expiredSourcesLocked(now)) != 0 {
		t.Fatal("account did not receive the new quota window")
	}
	e.startupChecked = true
	now = now.Add(10 * time.Second)
	if batch := e.claimExpired(true); len(batch) != 1 || batch[0].id != "sample" {
		t.Fatal("previous window hid a later weekly reset")
	}
}
