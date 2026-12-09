package codex

import (
	"context"
	"encoding/json"
	"testing"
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
