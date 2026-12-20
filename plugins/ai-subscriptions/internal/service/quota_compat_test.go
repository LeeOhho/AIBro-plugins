package service

import (
	"context"
	"io"
	"net/http"
	"net/url"
	"strings"
	"testing"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/codex"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/probe"
	"aibro.plugins/ai-subscriptions/internal/store"
	"google.golang.org/protobuf/proto"
)

func TestCodexSnapshotDoesNotLeakWindows(t *testing.T) {
	now := time.Date(2026, 12, 18, 12, 0, 0, 0, time.UTC)
	at := now.Format(time.RFC3339)
	prev := store.CodexSnapshot{Status: "available", PlanType: "pro", SevenDayPercent: rawFloatPtr(65), SevenDayResetAt: at, HistorySevenDay: []float64{.7, .65}}
	account := codex.ProjectQuota(map[string]any{"rateLimits": map[string]any{"planType": "go", "primary": map[string]any{"windowDurationMins": 43200, "usedPercent": 30, "resetsAt": now.Add(20 * time.Hour).Unix()}}}, "", now)
	got := codexSnapshot(prev, codex.ReadResponse{Status: "available", Account: account}, at)
	if got.SevenDayPercent != nil || got.SevenDayResetAt != "" || len(got.HistorySevenDay) != 0 || got.MonthlyPercent == nil || *got.MonthlyPercent != 70 || got.MonthlyResetAt == "" || got.PlanType != "go" {
		t.Fatalf("changed plan: %+v", got)
	}
	for _, en := range []bool{false, true} {
		title := tr(en, "月", "Mo")
		mb := renderCodexMenuBar(got, en)
		if mb.StandardText != "Codex "+title+" 70%" || mb.SecondaryGaugeFraction != nil || !strings.Contains(mb.Tooltip, title) {
			t.Fatalf("menu %+v", mb)
		}
		cards := serviceCards("codex", "Codex Go", "", codexQuotaItems(got), .15, en, now)
		if len(cards) != 1 || len(cards[0].Rings) != 1 || cards[0].Rings[0].Label != title || cards[0].Detail == "" {
			t.Fatalf("cards %+v", cards)
		}
	}
	for _, status := range []string{"signedOut", "freePlan", "applicationMissing"} {
		next := codexSnapshot(got, codex.ReadResponse{Status: status}, at)
		if len(codexQuotaItems(next)) != 0 || next.MonthlyResetAt != "" || isCodexVisible(next) {
			t.Fatalf("%s leaked quota", status)
		}
	}
}

type quotaTransport func(*http.Request) (*http.Response, error)

func (r quotaTransport) RoundTrip(req *http.Request) (*http.Response, error) { return r(req) }

// Exercise source routing, parsing, the actual protobuf wire, snapshots and
// both host documents. The transport cannot leave this test process.
func TestSubscriptionAPIToMenuAndPage(t *testing.T) {
	now := time.Date(2026, 12, 18, 5, 0, 0, 0, time.UTC)
	st := store.NewDefaultState()
	st.Codex = store.CodexSnapshot{Status: "available", PlanType: "go", MonthlyPercent: rawFloatPtr(80), MonthlyResetAt: "2027-01-04T00:00:00Z"}
	for _, tc := range []struct {
		name, base, path, body string
		count                  int
	}{
		{"OpenKodo", "https://api.openkodo.dev/v1", "/api/plugin/usage", `{"credits_per_5h_micros":100,"cost_5h_micros":20,"credits_per_week_micros":100,"cost_7d_micros":40,"credits_included_micros":200,"credits_remaining_micros":150,"model_window":{"limit":100,"used":47,"reset_at":1798761600000}}`, 3},
		{"OpenCode Go", "https://opencode.ai/zen/go/v1", "/zen/go/v1/usage", `{"usage":{"rolling":{"percent":0,"status":"ok","resetsAt":"2026-12-18T06:00:00Z"},"weekly":{"percent":10,"status":"ok","resetsAt":"2026-12-21T00:00:00Z"},"monthly":{"percent":56,"status":"ok","resetsAt":"2027-01-07T01:00:00Z"}}}`, 3},
		{"MiniMax", "https://api.minimax.cn/v1", "/v1/token_plan/remains", `{"model_remains":[{"model_name":"general","current_interval_status":3,"current_weekly_used_percent":"8%","current_weekly_total_percent":"100%","weekly_end_time":1798761600000}]}`, 1},
		{"Sub2API", "https://relay.example/v1", "/v1/usage", `{"rate_limits":[{"window":"daily","remaining_percent":"82%","reset_at":1798761600000},{"window":"weekly","remaining_percent":"92%","reset_at":"2027-01-04T00:00:00Z"}]}`, 2},
		{"DeepSeek", "https://api.deepseek.com/v1", "/user/balance", `{"balance_infos":[{"currency":"CNY","total_balance":"14.71","granted_balance":"2.00"}]}`, 1},
		{"OpenAI API", "https://api.openai.com/v1", "/v1/dashboard/billing/credit_grants", `{"total_available":12.84}`, 1},
		{"New API", "https://new.example/v1", "/api/user/self", `{"data":{"quota":6200,"used_quota":3000,"unit":"credits"}}`, 1},
	} {
		base, err := url.Parse(tc.base)
		if err != nil {
			t.Fatal(err)
		}
		svc := probe.NewServiceWithClient(&http.Client{Transport: quotaTransport(func(r *http.Request) (*http.Response, error) {
			if r.Method != "GET" || r.URL.Host != base.Host || r.URL.Path != tc.path {
				t.Fatalf("%s unexpected %s %s", tc.name, r.Method, r.URL.Path)
			}
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(tc.body)), Header: http.Header{"Content-Type": {"application/json"}}}, nil
		})}, func() time.Time { return now })
		var hint *gatewayv1.QuotaProbeHint
		if tc.name == "New API" {
			hint = &gatewayv1.QuotaProbeHint{Backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_NEW_API_TOKEN_USAGE, EndpointPath: tc.path}
		}
		result := svc.ProbeQuotaOnly(context.Background(), config.Source{BaseURL: base, Protocol: config.ProtocolOpenAI, APIKey: "fixture"}, hint)
		wire, err := proto.Marshal(result)
		if err != nil {
			t.Fatal(err)
		}
		var decoded gatewayv1.ProbeSourceResponse
		if err := proto.Unmarshal(wire, &decoded); err != nil {
			t.Fatal(err)
		}
		readings := convertProtoQuotas(decoded.GetQuota())
		if !decoded.GetReachable() || len(readings) != tc.count {
			t.Fatalf("%s readings=%+v code=%s", tc.name, readings, decoded.GetQuotaErrorCode())
		}
		if tc.name == "OpenKodo" && (len(decoded.GetQuota()) != 4 || decoded.GetQuota()[3].GetScope() != "modelRequests" || decoded.GetQuota()[3].GetResetAt() == "" || readings[2].Window != "monthly" || readings[2].Amount != 75 || *fractionFromQuota(readings) != 0.6) {
			t.Fatalf("bad model isolation: %+v", readings)
		}
		if tc.name == "OpenCode Go" && (readings[0].ResetAt != "" || readings[1].ResetAt != "2026-12-21T00:00:00Z") {
			t.Fatalf("bad Go reset %+v", readings)
		}
		id := strings.ReplaceAll(strings.ToLower(tc.name), " ", "-")
		st.Providers = append(st.Providers, store.ProviderRecord{ID: id, Name: tc.name, BaseURL: tc.base, Protocol: store.ProtocolOpenAI, Credentials: []store.CredentialRecord{{ID: "c-" + id, Enabled: true, ConnectionState: "connected", Quotas: readings, QuotaScope: quotaScopeFromProbe(tc.base, &decoded)}}})
	}
	writeServiceFixture(t, "audit-state", st)
	for _, en := range []bool{true, false} {
		var before []string
		for _, mini := range []bool{false, true} {
			page := tabHost.simpleServices(st, DefaultOptions(), renderActivity{}, "", nil, mini, en, now)
			cards := subscriptionCards(page)
			var facts []string
			for _, card := range cards {
				for _, r := range card.Rings {
					facts = append(facts, card.Label+" "+r.Label+" "+r.Value+" "+r.Detail)
				}
				if len(card.Rings) == 4 && mini && (card.Span == nil || *card.Span != 2) {
					t.Fatal("narrow four-dial card")
				}
			}
			doc := string(mustJSON(t, page))
			if len(cards) != 5 || cards[0].Rings[0].Value != "80%" || cards[0].Badge != "" || cards[1].Visual.DialStyle != "arc270" || len(facts) != 10 || !strings.Contains(doc, "¥14.71") || !strings.Contains(doc, "$12.84") || strings.Contains(doc, tr(en, "模型次数", "Model req")) || cards[2].Detail != tr(en, "周", "7D")+" · "+formatResetClockLocalized("2026-12-21T00:00:00Z", en) {
				t.Fatalf("wrong projection: %v", facts)
			}
			if mini && strings.Join(facts, ",") != strings.Join(before, ",") {
				t.Fatal("page/menu facts differ")
			}
			before = facts
			writeServiceFixture(t, "quota-audit"+tr(mini, "", "-mini")+tr(en, "", "-en"), page)
		}
	}
}

func TestScopedAggregationAndResetProvenance(t *testing.T) {
	a, b := "2027-01-01T00:00:00Z", "2027-01-02T00:00:00Z"
	key := func(value, requests float64, at string) store.CredentialRecord {
		return store.CredentialRecord{Enabled: true, QuotaScope: store.QuotaScopeKey, Quotas: []store.QuotaItem{
			{Kind: store.QuotaKindPercent, Window: "fiveHour", Amount: value, ResetAt: at},
			{Kind: store.QuotaKindPercent, Window: "fiveHour", Amount: requests, Scope: "requests", ResetAt: at},
		}}
	}
	p := store.ProviderRecord{Credentials: []store.CredentialRecord{key(65, 10, a), key(35, 99, b)}}
	agg := AggregateProvider(p)
	q := agg.CombinedQuotas
	if len(q) != 2 || q[0].Amount != 35 || q[0].ResetAt != b || q[1].Scope != "requests" || q[1].Amount != 10 || q[1].ResetAt != a || *agg.Fraction != .35 {
		t.Fatalf("reset or metric collision %+v", agg)
	}
	p.Credentials[1].Quotas[0].Amount = 65
	if q := AggregateProvider(p).CombinedQuotas; q[0].ResetAt != "" {
		t.Fatal("cannot choose one reset for a tied minimum")
	}
	p.Credentials[1].QuotaScope = store.QuotaScopeAccount
	if q := AggregateProvider(p).CombinedQuotas; len(q) != 0 {
		t.Fatal("mixed account and key allowance")
	}
}

func TestOnlyRealBalancesGetBalanceRows(t *testing.T) {
	st := store.NewDefaultState()
	st.Providers = []store.ProviderRecord{{Name: "Relay", ID: "relay", BaseURL: "https://relay.example", Credentials: []store.CredentialRecord{{ID: "old", Enabled: true, Quotas: []store.QuotaItem{{Kind: store.QuotaKindQuantity, Amount: 2048, Unit: "已用 tok"}}}}}}
	for _, mini := range []bool{true, false} {
		page := tabHost.simpleServices(st, DefaultOptions(), renderActivity{}, "relay", nil, mini, false, time.Now())
		text := string(mustJSON(t, page))
		if strings.Contains(text, "余额与积分") || strings.Contains(text, "已用 tok") || strings.Contains(text, "暂不可用") || !strings.Contains(text, "Relay") || strings.Contains(text, "no-accounts") || strings.Contains(text, "service.remove") == mini ||
			(mini && (strings.Contains(text, "service.toggle") || strings.Contains(text, "value") || strings.Contains(text, "balances-"))) {
			t.Fatalf("wrong no-balance projection: %s", text)
		}
	}
}

func TestClientScopeReadouts(t *testing.T) {
	st := subscriptionFixtureState()
	st.Providers = nil
	now := time.Date(2026, 12, 18, 5, 0, 0, 0, time.UTC)
	at := "2026-12-23T05:00:00Z"
	percent := func(period, scope string, n float64) store.QuotaItem {
		return store.QuotaItem{Kind: store.QuotaKindPercent, Window: period, Scope: scope, Amount: n, ResetAt: at}
	}
	local := func(id, name string, qs ...store.QuotaItem) {
		st.LocalSubs = append(st.LocalSubs, store.LocalSubSnapshot{ID: id, Name: name, Status: "available", Symbol: "sparkles", Quotas: qs})
	}
	local("claude-code", "Claude Code", percent("fiveHour", "", 84), percent("sevenDay", "", 68), percent("sevenDay", "opus", 71), percent("sevenDay", "sonnet", 31))
	local("copilot", "GitHub Copilot", percent("monthly", "shared", 89))
	local("kimi-code", "Kimi Code", percent("fiveHour", "", 56))
	local("grok-build", "Grok Build", percent("sevenDay", "", 72))
	local("zcode", "ZCode", percent("fiveHour", "", 94), percent("sevenDay", "", 47))
	local("workbuddy", "WorkBuddy", store.QuotaItem{Kind: store.QuotaKindPoints, Scope: "seat", Amount: 925})
	for _, en := range []bool{false, true} {
		for _, mini := range []bool{false, true} {
			page := tabHost.simpleServices(st, DefaultOptions(), renderActivity{}, "", nil, mini, en, now)
			text := string(mustJSON(t, page))
			for _, want := range []string{"Opus", "Sonnet", tr(en, "月 · 共享", "Mo · Shared"), "GitHub Copilot", "WorkBuddy", tr(en, "企业个人额度", "Seat allowance")} {
				if !strings.Contains(text, want) {
					t.Fatalf("missing %q", want)
				}
			}
			writeServiceFixture(t, "quota-clients"+tr(mini, "", "-mini")+tr(en, "", "-en"), page)
		}
	}
}

func TestNewAPIUnlimitedKeysShareExplicitWallet(t *testing.T) {
	for _, path := range []string{"/api/usage/token", "/v1/usage"} {
		base, _ := url.Parse("https://relay.example/v1")
		svc := probe.NewServiceWithClient(&http.Client{Transport: quotaTransport(func(r *http.Request) (*http.Response, error) {
			if r.Method != "GET" || r.URL.Host != base.Host || r.URL.Path != path {
				t.Fatalf("unexpected request %s", r.URL.Path)
			}
			body := `{"success":true,"data":{"object":"token_usage","unlimited_quota":true,"total_available":0,"user_quota":{"unit":"credits","total_available":225,"total_used":115}}}`
			return &http.Response{StatusCode: 200, Body: io.NopCloser(strings.NewReader(body)), Header: http.Header{}}, nil
		})}, time.Now)
		var hint *gatewayv1.QuotaProbeHint
		if path != "/v1/usage" {
			hint = &gatewayv1.QuotaProbeHint{Backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_NEW_API_TOKEN_USAGE, EndpointPath: path}
		}
		result := svc.ProbeQuotaOnly(context.Background(), config.Source{BaseURL: base, Protocol: config.ProtocolOpenAI, APIKey: "fixture"}, hint)
		rec := store.CredentialRecord{Enabled: true, Quotas: convertProtoQuotas(result.GetQuota()), QuotaScope: quotaScopeFromProbe(base.String(), result)}
		if rec.QuotaScope != store.QuotaScopeAccount {
			t.Fatalf("wallet treated as key %s", path)
		}
		p := store.ProviderRecord{BaseURL: base.String(), Credentials: []store.CredentialRecord{rec, rec}}
		for _, mode := range []string{"", store.QuotaAggSum} {
			p.QuotaAggregation = mode
			agg := AggregateProvider(p)
			if !agg.IsSharedQuota || len(agg.CombinedQuotas) != 1 || agg.CombinedQuotas[0].Amount != 225 || agg.CombinedQuotas[0].Kind != store.QuotaKindPoints {
				t.Fatalf("shared wallet %s: %+v", path, agg)
			}
		}
	}
}

func TestFiveDialsAreGroupedByScope(t *testing.T) {
	now := time.Date(2026, 12, 18, 5, 0, 0, 0, time.UTC)
	q := func(period, scope string, n float64) store.QuotaItem {
		return store.QuotaItem{Kind: store.QuotaKindPercent, Window: period, Scope: scope, Amount: n, ResetAt: "2026-12-23T05:00:00Z"}
	}
	st := store.NewDefaultState()
	st.LocalSubs = []store.LocalSubSnapshot{{ID: "claude-code", Name: "Claude Code", Symbol: "sparkles", Status: "available", Quotas: []store.QuotaItem{
		q("fiveHour", "", 84), q("sevenDay", "", 68), q("sevenDay", "opus", 100), q("sevenDay", "sonnet", 31), q("sevenDay", "fable", 10),
	}}}
	st.Providers = []store.ProviderRecord{{ID: "openkodo", Name: "OpenKodo", BaseURL: "https://api.openkodo.dev/v1", Credentials: []store.CredentialRecord{
		{ID: "one", Enabled: true, Quotas: []store.QuotaItem{q("fiveHour", "", 80), q("sevenDay", "", 60), q("monthly", "", 75), q("overall", "modelRequests", 53), q("fiveHour", "requests", 23)}},
	}}}
	for _, en := range []bool{false, true} {
		for _, mini := range []bool{false, true} {
			page := tabHost.simpleServices(st, DefaultOptions(), renderActivity{}, "", nil, mini, en, now)
			cards := subscriptionCards(page)
			if len(cards) != 3 {
				t.Fatalf("count %d", len(cards))
			}
			seen := map[string]bool{}
			for i, want := range []int{2, 3, 3} {
				c := cards[i]
				if len(c.Rings) != want || seen[c.Label] || (c.Badge != "") != (i == 1) {
					t.Fatalf("group %d: %+v", i, c)
				}
				seen[c.Label] = true
			}
			for i, v := range []string{"Opus", "Sonnet", "Fable"} {
				if cards[1].Rings[i].Label != v {
					t.Fatal("model separated from family")
				}
			}
			if !strings.Contains(cards[1].Label, tr(en, "每周", "Weekly")) || cards[1].Rings[2].Value != "10%" || cards[2].Rings[2].Value != "75%" || strings.Contains(string(mustJSON(t, page)), "53%") || strings.Contains(string(mustJSON(t, page)), "23%") {
				t.Fatal("family scope or amount")
			}
			writeServiceFixture(t, "quota-groups"+tr(mini, "", "-mini")+tr(en, "", "-en"), page)
		}
	}
}
func TestActiveSubscriptionExcludesFailedCacheAndRecovers(t *testing.T) {
	now := time.Now()
	e := NewEngine(newFakeHost(), nil, nil)
	defer e.Stop()
	e.loadedFlag.Store(true)
	opts := DefaultOptions()
	cred := store.CredentialRecord{ID: "one", Label: "Key 1", Enabled: true, ConnectionState: "failed", QuotaError: "fixture unavailable", Quotas: []store.QuotaItem{{Kind: store.QuotaKindPercent, Window: "sevenDay", Amount: 8}}}
	p := store.ProviderRecord{ID: "relay", Name: "Relay", BaseURL: "https://relay.example", Credentials: []store.CredentialRecord{cred}}
	s := store.NewDefaultState()
	s.Focus = store.FocusTarget{Kind: "provider", ProviderID: "relay"}
	s.Codex = store.CodexSnapshot{Status: "unavailable", PlanType: "pro", MonthlyPercent: rawFloatPtr(11)}
	s.Providers = []store.ProviderRecord{p}
	e.state = cloneState(s)
	if mb := e.RenderMenuBar(); mb.CompactText != "—" || mb.NeedsAttention || e.ComputeBadge() != nil {
		t.Fatalf("failed cache or phantom alert: %v", mb)
	}
	for _, en := range []bool{true, false} {
		for _, mini := range []bool{true, false} {
			page := tabHost.simpleServices(s, opts, renderActivity{}, "relay", nil, mini, en, now)
			v := string(mustJSON(t, page))
			if strings.Contains(v, "fixture unavailable") || strings.Contains(v, "cached") || strings.Contains(v, "11%") || strings.Contains(v, "8%") || strings.Contains(v, "service.remove") == mini {
				t.Fatalf("failure exposure %s", v)
			}
		}
	}
	good := cred
	good.ID, good.Label, good.ConnectionState, good.QuotaError = "two", "Key 2", "connected", ""
	good.Quotas = []store.QuotaItem{{Kind: store.QuotaKindPercent, Window: "sevenDay", Amount: 81}}
	p.Credentials = append(p.Credentials, good)
	if agg := liveProviderQuota(p, false); len(agg.CombinedQuotas) != 0 {
		t.Fatal("partial pool should not be presented as a total")
	}
	p.QuotaAggregation = store.QuotaAggShared
	e.mu.Lock()
	e.state.Providers = []store.ProviderRecord{p}
	e.mu.Unlock()
	if mb := e.RenderMenuBar(); mb.CompactText != "81%" || mb.NeedsAttention || strings.Contains(mb.Tooltip, "8%") || strings.Contains(mb.Tooltip, "unavailable") || e.ComputeBadge() != nil {
		t.Fatalf("wrong shared reading: %+v", mb)
	}
	if p.Credentials[0].Quotas[0].Amount != 8 {
		t.Fatal("mutated historical data")
	}
}
