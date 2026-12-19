package codex

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"testing/synctest"
	"time"
)

func TestMaskedEmail(t *testing.T) {
	cases := []struct {
		in   string
		want string
	}{
		{"alice@example.com", "al***@example.com"},
		{"a@example.com", "a***@example.com"},
		{"  bob.smith@openai.com ", "bo***@openai.com"},
		{"@example.com", ""},
		{"no-at-sign", ""},
		{"alice@   ", ""},
		{"", ""},
	}
	for _, tc := range cases {
		if got := MaskedEmail(tc.in); got != tc.want {
			t.Fatalf("MaskedEmail(%q) = %q, want %q", tc.in, got, tc.want)
		}
	}
}

func TestProjectQuotaAndSwiftCompatibleJSON(t *testing.T) {
	now := time.Date(2026, 12, 6, 1, 2, 3, 456000000, time.UTC)
	reset5h := time.Date(2026, 12, 6, 5, 0, 0, 0, time.UTC).Unix()
	reset7d := time.Date(2026, 12, 12, 0, 0, 0, 0, time.UTC).Unix()

	raw := map[string]any{
		"rateLimitsByLimitId": map[string]any{
			"other_limit": map[string]any{
				"primary": map[string]any{"remainingPercent": 10, "windowDurationMins": 300},
			},
			"codex_default": map[string]any{
				"primary": map[string]any{
					"usedPercent":        12,
					"windowDurationMins": 300,
					"resetsAt":           reset5h,
				},
				"secondary": map[string]any{
					"remainingPercent":   70,
					"windowDurationMins": 10080,
					"resetsAt":           reset7d,
				},
			},
		},
	}

	payload := ProjectQuota(raw, "lee@example.com", now)
	if payload == nil {
		t.Fatal("expected non-nil payload")
	}
	if payload.MaskedEmail == nil || *payload.MaskedEmail != "le***@example.com" {
		t.Fatalf("unexpected masked email: %v", payload.MaskedEmail)
	}
	if len(payload.Quota) != 2 {
		t.Fatalf("expected 2 quota metrics, got %d", len(payload.Quota))
	}
	if payload.Quota[0].RemainingPercent.Window != WindowFiveHour || payload.Quota[0].RemainingPercent.Amount != 88 {
		t.Fatalf("unexpected fiveHour metric: %+v", payload.Quota[0].RemainingPercent)
	}
	if payload.Quota[1].RemainingPercent.Window != WindowSevenDay || payload.Quota[1].RemainingPercent.Amount != 70 {
		t.Fatalf("unexpected sevenDay metric: %+v", payload.Quota[1].RemainingPercent)
	}

	encoded, err := json.Marshal(ReadResponse{Status: "available", Account: payload})
	if err != nil {
		t.Fatalf("json.Marshal failed: %v", err)
	}

	var decoded map[string]any
	if err := json.Unmarshal(encoded, &decoded); err != nil {
		t.Fatalf("json.Unmarshal failed: %v", err)
	}
	if decoded["status"] != "available" {
		t.Fatalf("expected status available, got %v", decoded["status"])
	}
	acct := decoded["account"].(map[string]any)
	// Verify ISO8601 without fractional seconds for Swift JSONDecoder(.iso8601).
	if acct["lastCheckedAt"] != "2026-12-06T01:02:03Z" {
		t.Fatalf("unexpected lastCheckedAt: %v", acct["lastCheckedAt"])
	}
	// Verify Swift synthesized [QuotaWindow: Date] alternating array format.
	resets, ok := acct["resetDates"].([]any)
	if !ok || len(resets) != 4 {
		t.Fatalf("expected 4-element alternating resetDates array, got %#v", acct["resetDates"])
	}
	if resets[0] != "fiveHour" || resets[1] != "2026-12-06T05:00:00Z" || resets[2] != "sevenDay" || resets[3] != "2026-12-12T00:00:00Z" {
		t.Fatalf("unexpected resetDates encoding: %#v", resets)
	}
}

func TestProjectQuotaWeeklyOnlyIsNotFiveHoursOrCredits(t *testing.T) {
	now := time.Date(2026, 12, 18, 0, 0, 0, 0, time.UTC)
	reset := now.Add(6 * 24 * time.Hour)
	raw := map[string]any{"rateLimits": map[string]any{
		"primary": map[string]any{"windowDurationMins": 10080, "usedPercent": 25, "resetsAt": reset.Unix()},
		"credits": map[string]any{"hasCredits": true, "balance": "8.50"},
	}}
	got := ProjectQuota(raw, "", now)
	if got == nil || len(got.Quota) != 1 || got.Quota[0].RemainingPercent == nil {
		t.Fatalf("expected one percentage window: %+v", got)
	}
	window := got.Quota[0].RemainingPercent
	if window.Window != WindowSevenDay || window.Amount != 75 || len(got.ResetDates) != 1 || !got.ResetDates[WindowSevenDay].Equal(reset) {
		t.Fatalf("the only window is weekly: %+v, resets %+v", window, got.ResetDates)
	}
}

func TestProjectQuotaRejectsInconsistentPercentages(t *testing.T) {
	raw := map[string]any{
		"rateLimits": map[string]any{
			"primary": map[string]any{
				"remainingPercent":   80,
				"usedPercent":        30, // inconsistent: 80 + 30 != 100
				"windowDurationMins": 300,
			},
		},
	}
	if got := ProjectQuota(raw, "user@example.com", time.Now()); got != nil {
		t.Fatalf("expected nil for inconsistent remaining/used percent, got %+v", got)
	}
}

func TestReaderReturnsApplicationMissingForNonexistentApp(t *testing.T) {
	r := &Reader{
		applicationPath: "/nonexistent/ChatGPT.app",
		clientName:      "test",
		clientVersion:   "1.0.0",
		verifyCode:      func(string, bool, string) bool { return false },
	}
	resp := r.Read(context.Background())
	if resp.Status != "applicationMissing" || resp.Account != nil {
		t.Fatalf("expected applicationMissing, got %+v", resp)
	}
}

func TestCodexPlanTypeExtractionAndFreePlanFiltering(t *testing.T) {
	if !IsFreePlan("free") || !IsFreePlan("FREE_WORKSPACE") || !IsFreePlan("none") || !IsFreePlan("unsubscribed") {
		t.Fatal("expected free/unsubscribed variants to be detected as free plans")
	}
	for _, paid := range []string{"", "go", "plus", "pro", "team", "business", "enterprise", "edu"} {
		if IsFreePlan(paid) {
			t.Fatalf("expected %q to NOT be detected as free plan", paid)
		}
	}
	if got := FormatPlanLabel("pro"); got != "Pro" {
		t.Fatalf("FormatPlanLabel(pro) = %q, want Pro", got)
	}
	if got := FormatPlanLabel("plus"); got != "Plus" {
		t.Fatalf("FormatPlanLabel(plus) = %q, want Plus", got)
	}

	raw := map[string]any{
		"rateLimitsByLimitId": map[string]any{
			"codex": map[string]any{
				"planType": "pro",
				"primary":  map[string]any{"usedPercent": 10, "windowDurationMins": 300},
			},
		},
	}
	payload := ProjectQuota(raw, "user@example.com", time.Now())
	if payload == nil || payload.PlanType != "pro" {
		t.Fatalf("expected PlanType=pro extracted from rateLimits, got %+v", payload)
	}
}

func TestCodexActualPeriodAndPrecision(t *testing.T) {
	at := time.Date(2027, 1, 12, 0, 0, 0, 0, time.UTC)
	for _, days := range []int{28, 29, 30, 31} {
		byID := map[string]any{
			"codex_aux":     map[string]any{"primary": map[string]any{"windowDurationMins": 300, "usedPercent": 10}},
			"codex_default": map[string]any{"primary": map[string]any{"windowDurationMins": days * 1440, "usedPercent": "25.5%", "resetsAt": at.UnixMilli()}, "secondary": map[string]any{"windowDurationMins": 301, "usedPercent": 30}},
		}
		a := ProjectQuota(map[string]any{"rateLimitsByLimitId": byID}, "", at)
		if a == nil || len(a.Quota) != 1 || a.Quota[0].RemainingPercent.Window != WindowMonthly || a.Quota[0].RemainingPercent.Amount != 74.5 || !a.ResetDates[WindowMonthly].Equal(at) {
			t.Fatalf("%d-day payload: %+v", days, a)
		}
	}
	for _, m := range []map[string]any{
		{"usedPercent": 100.01, "windowDurationMins": 300},
		{"usedPercent": 99.7, "remainingPercent": 0.4, "windowDurationMins": 300},
		{"remainingPercent": 30, "durationMinutes": 10080, "windowDurationMins": 300},
		{"remainingPercent": 30, "windowDurationMins": 120},
	} {
		if _, _, ok := parseQuotaWindow(m); ok {
			t.Fatalf("accepted invalid window %v", m)
		}
	}
}

func TestRejectPartialCodexReply(t *testing.T) {
	reader := newBoundedLineReader(strings.NewReader("{\"id\":\"init\",\"result\":1} {}\n{\"id\":\"init\",\"result\":2}\n"))
	msg, err := reader.readMessage(context.Background(), "init")
	if err != nil || msg["result"] != json.Number("2") {
		t.Error("partial reply used")
	}
}

func TestCodexReaderStopsAtMessageLimit(t *testing.T) {
	synctest.Test(t, func(t *testing.T) {
		// No consumer until the producer has reached the read limit or stalled.
		reader := newBoundedLineReader(strings.NewReader(strings.Repeat("{}\n", maxMessages*3)))
		synctest.Wait()
		queued := len(reader.lines)
		total := 0
		for range reader.lines {
			total++
		}
		if total != maxMessages || queued != total {
			t.Fatalf("%d of %d messages queued, producer must terminate without a consumer", queued, total)
		}
	})
}
