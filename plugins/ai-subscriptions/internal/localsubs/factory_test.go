package localsubs

import (
	"context"
	"net/http"
	"testing"

	"aibro.plugins/ai-subscriptions/internal/testhttp"
)

func TestFactoryDocumentedAccountAndPools(t *testing.T) {
	const reset = "2026-12-17T12:34:56Z"
	srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "GET" || r.URL.RawQuery != "" || r.Header.Get("Authorization") != "Bearer fixture" {
			t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
		}
		switch r.URL.Path {
		case "/api/cli/whoami":
			_, _ = w.Write([]byte(`{"userId":"user","orgId":"org","other":"ignored"}`))
		case "/api/billing/limits":
			_, _ = w.Write([]byte(`{"usesTokenRateLimitsBilling":true,"limits":{"standard":{"fiveHour":{"usedPercent":0,"windowEnd":null},"weekly":{"usedPercent":100,"windowEnd":"` + reset + `"},"monthly":{"unlimited":true,"usedPercent":0}},"core":{"fiveHour":{"usedPercent":50},"weekly":{"usedPercent":12},"monthly":{"usedPercent":1}}},"extraUsageAllowed":true,"extraUsageBalanceCents":0}`))
		default:
			t.Errorf("unexpected route %s", r.URL.Path)
		}
	}))
	defer srv.Close()
	client := FactoryClient{base: srv.URL, Client: srv.Client()}
	id, status := client.Identify(context.Background(), "fixture", "")
	if status != "available" || id.UserID != "user" || id.OrgID != "org" {
		t.Fatalf("identity %v %s", id, status)
	}
	q, status := client.Limits(context.Background(), "fixture", "")
	if status != "available" || len(q) != 7 {
		t.Fatalf("limits %v %s", q, status)
	}
	for i, pct := range []float64{100, 0, 100, 50, 88, 99} {
		pool := "standard"
		if i >= 3 {
			pool = "core"
		}
		if q[i].Pool != pool || q[i].Amount != pct || q[i].Window != []string{"fiveHour", "sevenDay", "monthly"}[i%3] {
			t.Fatalf("window %d = %#v", i, q[i])
		}
	}
	if q[0].ResetAt != "" || q[1].ResetAt != reset || !q[2].Unlimited || q[0].Unlimited || q[6].Kind != "money" || q[6].Amount != 0 {
		t.Fatalf("zero, reset or unlimited lost: %#v", q)
	}
}

func TestFactoryAbsentAndDeniedAreNotZero(t *testing.T) {
	cases := []struct {
		name, body, status string
		httpStatus, n      int
	}{
		{"missing entitlement", `{"hasActiveSubscription":false,"usesTokenRateLimitsBilling":false}`, "no_limits", 200, 0},
		{"unreadable", `{"error":"anything"}`, "unavailable", 200, 0},
		{"malformed", `not json`, "unavailable", 200, 0},
		{"no extra balance visibility", `{"limits":{"core":{"weekly":{"usedPercent":0}}}}`, "available", 200, 1},
		{"std without windows", `{"limits":{"standard":{},"core":{"monthly":{"usedPercent":14}}}}`, "available", 200, 1},
		{"out of bounds", `{"limits":{"standard":{"monthly":{"usedPercent":101}}}}`, "unavailable", 200, 0},
		{"unauthorized", `private failure detail`, "invalid_key", 401, 0},
		{"forbidden", `private failure detail`, "forbidden", 403, 0},
		{"limited", `private failure detail`, "rate_limited", 429, 0},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				w.WriteHeader(tc.httpStatus)
				_, _ = w.Write([]byte(tc.body))
			}))
			defer srv.Close()
			client := FactoryClient{base: srv.URL, Client: srv.Client()}
			q, status := client.Limits(context.Background(), "fixture", "")
			if status != tc.status || len(q) != tc.n {
				t.Fatalf("got %s %#v", status, q)
			}
		})
	}
}
