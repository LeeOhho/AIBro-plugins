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
	newBlob, newP, refreshed, status, err := RefreshLocalDroidAuthUnderLock(env, p, key, now, false, func(lp *DroidAuthPayload) (string, string, string) {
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
	_, _, refreshed2, status2, err2 := RefreshLocalDroidAuthUnderLock(env, p, key, now, false, func(lp *DroidAuthPayload) (string, string, string) {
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
		if err := r.ParseForm(); err != nil || r.Header.Get("Content-Type") != "application/x-www-form-urlencoded" || r.URL.RawQuery != "" || len(r.PostForm) != 3 {
			t.Error("expected only the WorkOS refresh form in the POST body")
		}
		if r.PostForm.Get("grant_type") != "refresh_token" || r.PostForm.Get("client_id") != "client_cli" {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		if r.PostForm.Get("refresh_token") == "rt_revoked" {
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

func TestFactoryRegionAndActiveOrganization(t *testing.T) {
	tmp := t.TempDir()
	if err := os.Mkdir(filepath.Join(tmp, ".factory"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(tmp, ".factory", "auth.v2.file"), []byte(`{"access_token":"fixture","active_organization_id":"selected","org_id":"other","whoami":{"inferenceRegion":"eu"}}`), 0600); err != nil {
		t.Fatal(err)
	}
	env := Env{HomeDir: tmp, Getenv: func(string) string { return "" }}
	_, org, base, ok := loadDroidNonKeychainAuth(env)
	if !ok || org != "selected" || base != "https://api.eu.factory.ai" {
		t.Fatal("wrong active organization or region")
	}
	srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-Factory-Org-Id") != "selected" {
			t.Error("missing active org")
		}
		switch r.URL.Path {
		case "/api/cli/whoami":
			if r.Header.Get("X-Factory-Whoami-Extended") != "true" {
				t.Error("missing identity context")
			}
			_, _ = w.Write([]byte(`{"userId":"user","orgId":"selected"}`))
		case "/api/billing/limits":
			if r.Header.Get("X-Factory-Client") != "cli" {
				t.Error("missing billing context")
			}
			_, _ = w.Write([]byte(`{"limits":{"standard":{"weekly":{"usedPercent":20}}}}`))
		default:
			t.Error("unexpected endpoint")
		}
	}))
	defer srv.Close()
	env.Client = srv.Client()
	snap := (&DroidProber{BaseURLOverride: srv.URL}).Probe(context.Background(), env)
	if snap.Status != "available" || snap.FactoryIdentity == nil || snap.FactoryIdentity.OrgID != "selected" || len(snap.Quotas) != 1 || snap.Quotas[0].Amount != 80 {
		t.Fatal("unscoped result")
	}
	camel, err := parseDroidAuthPlaintext([]byte(`{"user":{"id":"user"},"access_token":"fixture","activeOrganizationId":"selected"}`))
	if err != nil || camel.ActiveOrgID != "selected" || camel.OrgID != "selected" {
		t.Fatal("lost org alias")
	}
}

func TestFactoryDroidPublicClientAndGrantErrors(t *testing.T) {
	for _, tc := range []struct {
		code           int
		data, expected string
	}{
		{200, `{"access_token":"ok","refresh_token":"rotated"}`, "available"},
		{200, `{"refresh_token":"no_access"}`, "invalid_response"},
		{400, `{"error":"invalid_grant","error_description":"private detail"}`, "session_expired"},
		{400, `{"error":"invalid_client"}`, "invalid_client"},
		{400, `{"error":"invalid_request"}`, "request_rejected"},
		{401, `{"error":"invalid_grant"}`, "request_rejected"},
		{403, `not a grant error`, "request_rejected"},
		{429, `{"error":"invalid_grant"}`, "rate_limited"},
		{503, `maintenance`, "temporarily_unavailable"},
	} {
		t.Run(tc.expected, func(t *testing.T) {
			calls := 0
			srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				calls++
				if r.Method != "POST" || r.URL.Path != "/user_management/authenticate" || r.URL.RawQuery != "" || r.Header.Get("Accept") != "application/json" ||
					r.ParseForm() != nil || r.PostForm.Get("client_id") != "client_01HNM792M5G5G1A2THWPXKFMXB" ||
					r.PostForm.Get("grant_type") != "refresh_token" || r.PostForm.Get("refresh_token") != "fixture+a&b=c%" || len(r.PostForm) != 3 {
					t.Error("unexpected Droid OAuth form")
				}
				w.WriteHeader(tc.code)
				_, _ = w.Write([]byte(tc.data))
			}))
			defer srv.Close()
			c := FactoryClient{Client: srv.Client(), AuthBase: srv.URL}
			at, rt, status := c.RefreshOAuthToken(context.Background(), "", "fixture+a&b=c%", "https://api.workos.com/user_management/different")
			if status != tc.expected || calls != 1 || (status == "available" && (at != "ok" || rt != "rotated")) || (status != "available" && (at != "" || rt != "")) {
				t.Fatalf("refresh group %d, outcome %q, requests %d", tc.code, status, calls)
			}
			if _, _, s := c.RefreshOAuthToken(context.Background(), "", "", ""); s != "missing_refresh" || calls != 1 {
				t.Error("empty grant must stay local")
			}
		})
	}
	for _, issuer := range []string{"https://site.factory.ai", "https://auth.factory.ai:8443", "https://bad@auth.factory.ai", "http://auth.factory.ai", "https://user.workos.com"} {
		if resolveWorkOSAuthEndpoint("", issuer) != "https://api.workos.com/user_management/authenticate" {
			t.Error("untrusted issuer used for token exchange")
		}
	}
}

func TestFactoryRotationRefusesCrossAccountAndLate401(t *testing.T) {
	now := time.Now()
	key := make([]byte, 32)
	auth := func(subject, org, session string) ([]byte, *DroidAuthPayload) {
		token := makeTestJWT(map[string]any{"sub": subject, "exp": now.Add(time.Hour).Unix(), "iat": now.Unix()})
		blob, err := EncryptDroidAuthBlob(map[string]json.RawMessage{"access_token": json.RawMessage(`"` + token + `"`), "refresh_token": json.RawMessage(`"` + session + `"`), "active_organization_id": json.RawMessage(`"` + org + `"`)}, key)
		if err != nil {
			t.Fatal(err)
		}
		p, err := DecryptDroidAuthBlob(blob, key)
		if err != nil {
			t.Fatal(err)
		}
		return blob, p
	}
	home := t.TempDir()
	env := Env{HomeDir: home, Getenv: func(string) string { return "" }}
	root := filepath.Join(home, ".factory")
	if err := os.Mkdir(root, 0700); err != nil {
		t.Fatal(err)
	}
	_, old := auth("first", "one", "spent")
	for _, tc := range []struct{ user, org, want string }{
		{"first", "one", "available"}, {"first", "two", "account_switched"}, {"second", "one", "account_switched"},
	} {
		fresh, _ := auth(tc.user, tc.org, "new")
		if err := os.WriteFile(filepath.Join(root, droidAuthFileName), fresh, 0600); err != nil {
			t.Fatal(err)
		}
		got, p, changed, status, _ := RefreshLocalDroidAuthUnderLock(env, old, key, now, true, func(*DroidAuthPayload) (string, string, string) {
			t.Error("401 must not consume a replacement grant")
			return "", "", "unavailable"
		})
		if status != tc.want || changed || (status == "available" && (!bytes.Equal(fresh, got) || p.RefreshToken != "new")) {
			t.Fatalf("unexpected lock result %s", status)
		}
	}
	other := makeTestJWT(map[string]any{"sub": "second", "exp": now.Add(time.Hour).Unix()})
	if _, _, err := UpdateAndReencryptDroidAuth(old, other, "rotated", key); err == nil {
		t.Error("accepted a token belonging to another user")
	}
}
