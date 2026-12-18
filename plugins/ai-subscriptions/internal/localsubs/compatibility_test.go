package localsubs

import (
	"context"
	"encoding/json"
	"net/http"
	"testing"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
	"aibro.plugins/ai-subscriptions/internal/testhttp"
)

func TestFactoryIndependentWindowsAndAliases(t *testing.T) {
	now := time.Date(2027, 1, 1, 0, 0, 0, 0, time.UTC)
	srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Write([]byte(`{"limits":{"standard":{"fiveHour":{"usedPercent":"15%","windowEnd":"2026-12-01T00:00:00Z","secondsRemaining":"3600"},"weekly":{"usedPercent":"broken"},"monthly":{"unlimited":true}},"core":{"weekly":{"usedPercent":0}},"droidCore":{"weekly":{"usedPercent":51},"monthly":{"usedPercent":100,"secondsRemaining":1e26}}},"extraUsageBalanceCents":"bad"}`))
	}))
	defer srv.Close()
	c := FactoryClient{base: srv.URL, Client: srv.Client(), Now: func() time.Time { return now }}
	got, status := c.Limits(context.Background(), "fixture", "")
	if status != "available" || len(got) != 4 || got[0].Amount != 85 || got[0].ResetAt != "2027-01-01T01:00:00Z" || !got[1].Unlimited || got[2].Pool != "core" || got[2].Amount != 100 || got[3].Amount != 0 || got[3].ResetAt != "" {
		t.Fatalf("%s %+v", status, got)
	}
}

func TestClaudeModelWindowsAndUnknownBilling(t *testing.T) {
	q := parseClaudeOAuthUsage([]byte(`{"five_hour":{"utilization":"2%","resets_at":1798761600000},"seven_day":{"utilization":47},"seven_day_opus":{"utilization":100},"seven_day_sonnet":{"utilization":35},"seven_day_overage_included":{"utilization":30},"extra_usage":{"is_enabled":true,"used_credits":9999},"seven_day_unknown":{"utilization":0}}`))
	if len(q) != 5 || q[0].Amount != 98 || q[0].ResetAt != "2027-01-01T00:00:00Z" || q[1].Amount != 53 || q[2].Scope != "opus" || q[2].Amount != 0 || q[3].Scope != "sonnet" || q[4].Scope != "fable" {
		t.Fatalf("independent model scopes: %+v", q)
	}
	for _, m := range q {
		if m.Kind != store.QuotaKindPercent {
			t.Fatal("extra usage must not create balance")
		}
	}
}

func TestKimiCountedAndSharedWindows(t *testing.T) {
	for _, tc := range []struct {
		in     string
		want   []string
		values []float64
	}{
		{`{"limits":[{"window":{"time_unit":"TIME_UNIT_SECOND","duration":"18000"},"detail":{"used":2,"limit":4,"reset_at":1798761600000}},{"window":{"timeUnit":"WEEK","duration":1},"detail":{"limit":100,"remaining":0}}]}`, []string{"fiveHour", "sevenDay"}, []float64{50, 0}},
		{`{"usage":{"limit":100,"used":60},"limits":[{"window":{"timeUnit":"TIME_UNIT_HOUR","duration":5},"detail":{"limit":10,"used":9}}],"usages":{"limit5h":{"usedRatio":0.2,"resetTime":"2027-01-01T08:00:00+08:00"},"limit_month_total":{"used_ratio":0.4},"limitMonthCode":{"used_ratio":0.25}}}`, []string{"fiveHour", "monthly"}, []float64{80, 75}},
		{`{"usage":{"limit":100,"used":60},"usages":{"limit_5h":{"used_ratio":0.1,"reset_at":"1798761600"}}}`, []string{"fiveHour"}, []float64{90}},
		{`{"usage":{"limit":100,"used":60}}`, []string{"overall"}, []float64{40}},
		{`{"usages":{"limit7d":{"usedRatio":0.15}}}`, []string{"sevenDay"}, []float64{85}},
		{`{"limits":[{"window":{"duration":300,"timeUnit":"MINUTE","limit":100,"remaining":75,"reset_time":"2027-01-01T00:00:00Z"}}]}`, []string{"fiveHour"}, []float64{75}},
		{`{"limits":[{"window":{"timeUnit":"MINUTE","duration":5},"detail":{"limit":10,"used":5}},{"window":{"duration":1,"timeUnit":"OTHER"},"detail":{"limit":20,"used":2}}]}`, nil, nil},
	} {
		got := parseKimiUsages([]byte(tc.in))
		if len(got) != len(tc.want) {
			t.Fatalf("unexpected windows %+v for %s", got, tc.in)
		}
		for i, w := range tc.want {
			if got[i].Window != w || got[i].Amount != tc.values[i] || w == "fiveHour" && got[i].ResetAt != "2027-01-01T00:00:00Z" {
				t.Errorf("bad %s reading %+v", w, got[i])
			}
		}
	}
}

func TestCopilotPersonalManagedAndLegacy(t *testing.T) {
	for _, tc := range []struct {
		body, scope string
		left        float64
	}{
		{`{"token_based_billing":true,"quota_reset_date":"2027-01-01","quota_snapshots":{"premium_interactions":{"has_quota":false,"entitlement":100,"remaining":1,"quota_remaining":"1.25","percent_remaining":1}}}`, "credits", 1.25},
		{`{"copilot_plan":"business","quota_reset_date_utc":"2027-01-01T00:00:00Z","quota_snapshots":{"premium_interactions":{"unlimited":true,"has_quota":false,"credits_used":50}}}`, "shared", 0},
		{`{"copilot_plan":"enterprise","quota_snapshots":{"premium_interactions":{"unlimited":true,"has_quota":true,"percent_remaining":100}}}`, "", 0},
		{`{"copilot_plan":"enterprise","quota_snapshots":{"premium_interactions":{"percent_remaining":"80%","quota_reset_at":"1798761600"}}}`, "shared", 80},
		{`{"quota_snapshots":{"premium_interactions":{"entitlement":0,"percent_remaining":100},"chat":{"percent_remaining":40,"quota_reset_at":"2027-01-01"}}}`, "chat", 40},
		{`{"limited_user_reset_date":"2027-01-01","monthly_quotas":{"chat":50},"limited_user_quotas":{"chat":25}}`, "chat", 50},
		{`{"quota_reset_date_utc":"2030-01-01","quota_snapshots":{"premium_interactions":{"quota_reset_at":"2027-01-01","percent_remaining":34}}}`, "premium", 34},
	} {
		q := parseCopilotUserQuota([]byte(tc.body))
		if tc.scope == "" {
			if len(q) != 0 {
				t.Fatalf("false reading %+v", q)
			}
			continue
		}
		if len(q) != 1 || q[0].Scope != tc.scope || q[0].Amount != tc.left || q[0].Window != "monthly" || q[0].Kind != store.QuotaKindPercent || q[0].ResetAt != "2027-01-01T00:00:00Z" {
			t.Errorf("snapshot %s: %+v", tc.scope, q)
		}
	}
}

func TestGrokNoInferredPeriodOrBillingReset(t *testing.T) {
	for _, body := range []string{
		`{"config":{"creditUsagePercent":35,"billingPeriodEnd":"2027-01-01T00:00:00Z"}}`,
		`{"config":{"creditUsagePercent":"35%","currentPeriod":{"type":"OTHER","end":1798761600},"onDemandCap":{"val":9000}}}`,
	} {
		q := parseGrokBilling([]byte(body))
		if len(q) != 1 || q[0].Amount != 65 || q[0].Window != "overall" || q[0].ResetAt != "" {
			t.Errorf("invented weekly period %+v", q)
		}
	}
	q := parseGrokBilling([]byte(`{"config":{"creditUsagePercent":100,"billingPeriodEnd":"2027-02-01","currentPeriod":{"type":"DAILY","end":1798761600000}}}`))
	if len(q) != 1 || q[0].Amount != 0 || q[0].Window != "daily" || q[0].ResetAt != "2027-01-01T00:00:00Z" {
		t.Fatalf("period %+v", q)
	}
}

func TestWorkBuddyActivePackagesSeatAndSummary(t *testing.T) {
	now := time.Date(2027, 1, 1, 0, 0, 0, 0, time.UTC)
	q := workBuddySummaryAt([]byte(`{"data":{"Packages":[{"CycleRemainCapacity":"1,025.5","ExpiredTime":"2027-01-01 08:00:01"},{"CycleTotalCapacity":25,"CycleUsedCapacity":20},{"CycleRemainCapacity":100,"DeductionEndTime":1798761600000},{"CycleRemainCapacity":200,"CycleEndTime":"2026-12-31T12:00:00Z"},{"CycleTotalCapacity":200}],"CreditGroups":[{"CycleTotalCapacity":10000,"CycleUsedCapacity":1}],"limitNum":600,"credit":500}}`), now)
	if len(q) != 1 || q[0].Amount != 1030.5 || q[0].ResetAt != "" || q[0].Scope != "" {
		t.Fatalf("duplicate or expired credits: %+v", q)
	}
	q = parseWorkBuddyEnterpriseUsage([]byte(`{"data":{"limitNum":100,"credit":100}}`))
	if len(q) != 1 || q[0].Amount != 0 || q[0].Scope != "seat" {
		t.Fatalf("seat: %+v", q)
	}
}

func TestZCodeUnitsAndLiveBalances(t *testing.T) {
	ws := parseZhipuQuotaLimit([]byte(`{"data":{"limits":[{"unit":88,"percentage":3},{"type":"CREDIT_LIMIT","unit":3,"percentage":11},{"unit":4,"number":1,"percentage":"20%"},{"unit":5,"number":1,"usage":1000,"remaining":450,"nextResetTime":1798761600000},{"unit":6,"number":"1","usage":200,"currentValue":"150"},{"type":"TIME_LIMIT","unit":5,"percentage":80}]}}`))
	if len(ws) != 4 || ws[0].Window != "fiveHour" || ws[0].Amount != 89 || ws[1].Window != "daily" || ws[1].Amount != 80 || ws[2].Window != "monthly" || ws[2].Amount != 45 || ws[2].ResetAt != "2027-01-01T00:00:00Z" || ws[3].Window != "sevenDay" || ws[3].Amount != 25 {
		t.Fatalf("ZCode periods: %+v", ws)
	}
	if zhipuWindowName(1, 300) != "fiveHour" || zhipuWindowName(1, 30) != "" || zhipuWindowName(3, 2) != "" {
		t.Fatal("misclassified minute/hour window")
	}
	q := parseZCodeStartPlanBalance([]byte(`{"data":{"server_time":1798761600,"plans":[{"user_plan_id":"a","status":"active","ends_at":1799000000},{"user_plan_id":"b","status":"expired"},{"user_plan_id":"c","status":"active","starts_at":1798761601}],"balances":[{"user_plan_id":"a","remaining_units":75},{"user_plan_id":"a","total_units":100,"used_units":80},{"user_plan_id":"a","remaining_units":10,"expires_at":1798761600000},{"user_plan_id":"b","remaining_units":20},{"user_plan_id":"c","remaining_units":30},{"user_plan_id":"d","remaining_units":10}]}}`), time.Unix(1, 0))
	if len(q) != 1 || q[0].Amount != 95 || q[0].Kind != store.QuotaKindPoints {
		t.Fatalf("start plan points: %+v", q)
	}
}

func TestLocalBadOrIncompleteMeasurements(t *testing.T) {
	for _, tc := range []struct {
		parse    func([]byte) []store.QuotaItem
		response string
	}{
		{parseClaudeOAuthUsage, `{"five_hour":{"utilization":"bad"},"seven_day":{"utilization":110}}`},
		{parseMiniMaxPlanRemains, `{"model_remains":[{"model_name":"general","current_weekly_total_percent":"100%"}]}`},
		{parseKimiUsages, `{"usages":{"limit_7d":{"used_ratio":90}}}`},
		{parseZhipuQuotaLimit, `{"limits":[{"type":"TIME_LIMIT","percentage":60,"unit":5},{"unit":77,"percentage":0},{"unit":3,"usage":0,"percentage":100}]}`},
		{parseGrokBilling, `{"config":{"onDemandCap":{"val":25}}}`},
		{parseWorkBuddySummary, `{"Packages":[{"CycleTotalCapacity":100}]}`},
		{parseWorkBuddyEnterpriseUsage, `{"data":{"limitNum":100}}`},
		{parseCopilotUserQuota, `{"quota_snapshots":{"premium_interactions":{"percent_remaining":-3}}}`},
	} {
		for _, body := range []string{tc.response, "invalid", "null", "{}"} {
			if got := tc.parse([]byte(body)); len(got) != 0 {
				t.Errorf("unreadable data presented as quota %+v", got)
			}
		}
	}
}

func TestMiniMaxPersonalWorkspaceMembership(t *testing.T) {
	srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case "/matrix/api/v1/user/get_user_extra_info":
			w.Write([]byte(`{"data":{"workspaces":[{"workspace_type":1,"workspace_id":1,"op_group_id":"team","has_token_plan":true},{"workspace_type":0,"workspace_id":2,"op_group_id":"mine","has_token_plan":false,"opcredit_balance":700}]}}`))
		case "/matrix/api/v1/commerce/get_membership_info":
			var m map[string]any
			if json.NewDecoder(r.Body).Decode(&m) != nil || m["workspace_id"] != float64(2) {
				t.Error("workspace mismatch")
			}
			w.Write([]byte(`{"data":{"op_group_id":"other","has_token_plan":true,"token_plan_tier":"Scale","op_credit_summary":{"total_remaining_amount":"0"}}}`))
		case "/minimax-cloud/api/v1/credit/details":
			w.Write([]byte(`{"data":{"details":[{"credit_id":"a","credit_type":1,"granted_amount":100,"remaining_amount":0},{"credit_id":"b","credit_type":2,"granted_amount":900,"remaining_amount":450,"expire_at_ms":1798761600000}]}}`))
		default:
			t.Errorf("unexpected call %s", r.URL.Path)
		}
	}))
	defer srv.Close()
	now := time.Unix(1798761600, 0)
	site := minimaxSite{agent: srv.URL, region: "cn"}
	group, plan, tier, credit := fetchMiniMaxMembership(context.Background(), srv.Client(), site, "fixture", "example", now)
	if group != "mine" || !plan || tier != "Scale" || credit != 0 {
		t.Fatalf("wrong group/tier/credits %s %v %s %v", group, plan, tier, credit)
	}
	if n, ok := fetchMiniMaxActiveCredits(context.Background(), srv.Client(), site, "fixture", "example", now); !ok || n != 0 {
		t.Fatalf("zero is an observed value: %v %v", n, ok)
	}
}
