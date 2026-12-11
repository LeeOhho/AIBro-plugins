package localsubs

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"aibro.plugins/ai-subscriptions/internal/testhttp"
)

func TestFactoryDocumentedAccountAndPools(t *testing.T) {
	const reset = "2026-12-17T12:34:56Z"
	now := time.Date(2026, 12, 11, 8, 0, 0, 0, time.UTC)
	srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != "GET" || r.URL.RawQuery != "" || r.Header.Get("Authorization") != "Bearer fixture" {
			t.Errorf("unexpected request %s %s", r.Method, r.URL.Path)
		}
		switch r.URL.Path {
		case "/api/cli/whoami":
			_, _ = w.Write([]byte(`{"userId":"user","orgId":"org","other":"ignored"}`))
		case "/api/billing/limits":
			_, _ = w.Write([]byte(`{"usesTokenRateLimitsBilling":true,"limits":{"standard":{"fiveHour":{"usedPercent":10,"windowEnd":null,"secondsRemaining":3600},"weekly":{"usedPercent":100,"windowEnd":"` + reset + `"},"monthly":{"unlimited":true,"usedPercent":0}},"droidCore":{"fiveHour":{"usedPercent":50},"weekly":{"usedPercent":12},"monthly":{"usedPercent":1}}},"extraUsageAllowed":true,"extraUsageBalanceCents":0}`))
		default:
			t.Errorf("unexpected route %s", r.URL.Path)
		}
	}))
	defer srv.Close()
	client := FactoryClient{base: srv.URL, Client: srv.Client(), Now: func() time.Time { return now }}
	id, status := client.Identify(context.Background(), "fixture", "")
	if status != "available" || id.UserID != "user" || id.OrgID != "org" {
		t.Fatalf("identity %v %s", id, status)
	}
	q, status := client.Limits(context.Background(), "fixture", "")
	if status != "available" || len(q) != 7 {
		t.Fatalf("limits %v %s", q, status)
	}
	for i, pct := range []float64{90, 0, 100, 50, 88, 99} {
		pool := "standard"
		if i >= 3 {
			pool = "core"
		}
		if q[i].Pool != pool || q[i].Amount != pct || q[i].Window != []string{"fiveHour", "sevenDay", "monthly"}[i%3] {
			t.Fatalf("window %d = %#v", i, q[i])
		}
	}
	wantFiveHourReset := now.Add(3600 * time.Second).Format(time.RFC3339)
	if q[0].ResetAt != wantFiveHourReset || q[1].ResetAt != reset || !q[2].Unlimited || q[0].Unlimited || q[6].Kind != "money" || q[6].Amount != 0 {
		t.Fatalf("zero, secondsRemaining fallback, reset or unlimited lost: %#v", q)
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
		{"unauthorized", `private failure detail`, "session_expired", 401, 0},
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

func makeTestJWT(claims map[string]any) string {
	hdr := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"RS256","typ":"JWT"}`))
	raw, _ := json.Marshal(claims)
	body := base64.RawURLEncoding.EncodeToString(raw)
	return hdr + "." + body + ".sig"
}

func TestDroidAuthBlobEncryptDecryptAndRefreshRotation(t *testing.T) {
	key := make([]byte, 32)
	if _, err := rand.Read(key); err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 12, 11, 10, 0, 0, 0, time.UTC)
	jwt1 := makeTestJWT(map[string]any{
		"sub":       "user_alpha",
		"email":     "alpha@example.com",
		"org_id":    "org_workos_1",
		"client_id": "client_factory_cli",
		"iss":       "https://api.workos.com/user_management/client_factory_cli",
		"exp":       now.Add(-5 * time.Minute).Unix(),
	})
	rawFields := map[string]json.RawMessage{
		"access_token":           json.RawMessage(`"` + jwt1 + `"`),
		"refresh_token":          json.RawMessage(`"rt_initial_1"`),
		"active_organization_id": json.RawMessage(`"firestore_org_12345"`),
		"whoami":                 json.RawMessage(`{"inferenceRegion":"eu","isEnterprise":false}`),
		"custom_droid_field":     json.RawMessage(`{"keep":true}`),
	}

	blob, err := EncryptDroidAuthBlob(rawFields, key)
	if err != nil {
		t.Fatalf("EncryptDroidAuthBlob failed: %v", err)
	}
	// Verify Droid's exact 3-part base64 envelope format: iv(16):tag(16):ciphertext.
	parts := strings.Split(string(blob), ":")
	if len(parts) != 3 {
		t.Fatalf("expected 3 colon-separated parts, got %d", len(parts))
	}
	iv, _ := base64.StdEncoding.DecodeString(parts[0])
	tag, _ := base64.StdEncoding.DecodeString(parts[1])
	if len(iv) != 16 || len(tag) != 16 {
		t.Fatalf("expected 16-byte iv and 16-byte tag, got iv=%d tag=%d", len(iv), len(tag))
	}

	p, err := DecryptDroidAuthBlob(blob, key)
	if err != nil {
		t.Fatalf("DecryptDroidAuthBlob failed: %v", err)
	}
	if p.Email != "alpha@example.com" || p.UserID != "user_alpha" || p.OrgID != "firestore_org_12345" || p.Region != "eu" || p.ClientID != "client_factory_cli" || !p.IsExpiredAt(now) {
		t.Fatalf("unexpected decrypted payload: %+v", p)
	}

	// Wrong key must fail cleanly.
	wrongKey := bytes.Repeat([]byte{0x42}, 32)
	if _, err := DecryptDroidAuthBlob(blob, wrongKey); !errors.Is(err, ErrFactoryAuthInvalid) {
		t.Fatalf("expected ErrFactoryAuthInvalid with wrong key, got %v", err)
	}

	// Re-encrypt after WorkOS rotation must preserve unknown fields (custom_droid_field, whoami).
	jwt2 := makeTestJWT(map[string]any{
		"sub":       "user_alpha",
		"email":     "alpha@example.com",
		"org_id":    "org_workos_1",
		"client_id": "client_factory_cli",
		"iss":       "https://api.workos.com/user_management/client_factory_cli",
		"exp":       now.Add(2 * time.Hour).Unix(),
	})
	blob2, p2, err := UpdateAndReencryptDroidAuth(p, jwt2, "rt_rotated_2", key)
	if err != nil {
		t.Fatalf("UpdateAndReencryptDroidAuth failed: %v", err)
	}
	if p2.AccessToken != jwt2 || p2.RefreshToken != "rt_rotated_2" || p2.IsExpiredAt(now) || p2.Region != "eu" {
		t.Fatalf("unexpected rotated payload: %+v", p2)
	}
	if string(p2.RawFields["custom_droid_field"]) != `{"keep":true}` {
		t.Fatalf("unknown Droid field was not preserved: %s", string(p2.RawFields["custom_droid_field"]))
	}

	// Verify RefreshLocalDroidAuthUnderLock acquires locks, rotates expired blob atomically on disk,
	// and skips refresh when already fresh!
	home := t.TempDir()
	fdir := filepath.Join(home, ".factory")
	if err := os.MkdirAll(fdir, 0o700); err != nil {
		t.Fatal(err)
	}
	authPath := filepath.Join(fdir, droidAuthFileName)
	if err := os.WriteFile(authPath, blob, 0o600); err != nil {
		t.Fatal(err)
	}
	env := Env{HomeDir: home, Getenv: func(string) string { return "" }}

	calls := 0
	newBlob, newP, refreshed, status, err := RefreshLocalDroidAuthUnderLock(env, "user_alpha", key, now, false, func(lp *DroidAuthPayload) (string, string, string) {
		calls++
		if _, err := os.Stat(filepath.Join(fdir, droidRefreshLockName)); err != nil {
			t.Errorf("refresh lock must be held during WorkOS token refresh")
		}
		if _, err := os.Stat(filepath.Join(fdir, droidWriteLockName)); err != nil {
			t.Errorf("write lock must be held during WorkOS token refresh")
		}
		return jwt2, "rt_rotated_2", "available"
	})
	if err != nil || !refreshed || status != "available" || calls != 1 || newP.RefreshToken != "rt_rotated_2" {
		t.Fatalf("unexpected local refresh result: refreshed=%v status=%s calls=%d err=%v", refreshed, status, calls, err)
	}
	diskNow, _ := os.ReadFile(authPath)
	if !bytes.Equal(diskNow, newBlob) {
		t.Fatalf("refreshed blob was not atomically written to disk")
	}

	// Second call sees fresh token -> MUST skip WorkOS refresh (calls stays 1)!
	_, _, refreshed2, status2, err2 := RefreshLocalDroidAuthUnderLock(env, "user_alpha", key, now, false, func(lp *DroidAuthPayload) (string, string, string) {
		calls++
		return "", "", "session_expired"
	})
	if err2 != nil || refreshed2 || status2 != "available" || calls != 1 {
		t.Fatalf("expected second refresh to skip WorkOS call when fresh: refreshed=%v status=%s calls=%d err=%v", refreshed2, status2, calls, err2)
	}
	_ = blob2
}

func TestFactoryRefreshOAuthTokenAndIssuerAllowlist(t *testing.T) {
	if got := resolveWorkOSAuthEndpoint("", "https://evil.example.com/auth"); got != "https://api.workos.com/user_management/authenticate" {
		t.Fatalf("untrusted issuer host must fall back to api.workos.com, got %q", got)
	}
	if got := resolveWorkOSAuthEndpoint("", "https://auth.factory.ai/realms/main"); got != "https://auth.factory.ai/user_management/authenticate" {
		t.Fatalf("trusted factory.ai issuer should be accepted, got %q", got)
	}

	srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/user_management/authenticate" {
			t.Errorf("unexpected refresh request %s %s", r.Method, r.URL.Path)
		}
		var req map[string]string
		_ = json.NewDecoder(r.Body).Decode(&req)
		if req["grant_type"] != "refresh_token" || req["client_id"] != "client_cli" {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		if req["refresh_token"] == "rt_revoked" {
			w.WriteHeader(http.StatusBadRequest)
			_, _ = w.Write([]byte(`{"error":"invalid_grant"}`))
			return
		}
		_, _ = w.Write([]byte(`{"access_token":"jwt_new","refresh_token":"rt_new"}`))
	}))
	defer srv.Close()

	client := FactoryClient{Client: srv.Client(), AuthBase: srv.URL}
	at, rt, st := client.RefreshOAuthToken(context.Background(), "client_cli", "rt_ok", "")
	if st != "available" || at != "jwt_new" || rt != "rt_new" {
		t.Fatalf("expected rotated tokens, got at=%q rt=%q st=%q", at, rt, st)
	}
	_, _, stExpired := client.RefreshOAuthToken(context.Background(), "client_cli", "rt_revoked", "")
	if stExpired != "session_expired" {
		t.Fatalf("expected session_expired for invalid_grant, got %q", stExpired)
	}
}
