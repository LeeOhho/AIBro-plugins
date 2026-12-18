package localsubs

import (
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net/http"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
	"aibro.plugins/ai-subscriptions/internal/testhttp"
)

// Keep the same input number across services to expose inverted percentages
// and accidental cross-provider assumptions about absent periods.
func TestLocalSubscriptionQuotaMeaning(t *testing.T) {
	cases := []struct {
		name         string
		parse        func([]byte) []store.QuotaItem
		response     string
		kind, window string
		remaining    float64
	}{
		{"Claude uses utilization", parseClaudeOAuthUsage,
			`{"five_hour":{"utilization":25},"extra_usage":{"used_credits":480}}`, store.QuotaKindPercent, "fiveHour", 75},
		{"Copilot already reports remaining", parseCopilotUserQuota,
			`{"quota_snapshots":{"premium_interactions":{"percent_remaining":25}}}`, store.QuotaKindPercent, "monthly", 25},
		{"Grok uses shared period usage", parseGrokBilling,
			`{"config":{"creditUsagePercent":25,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY"}}}`, store.QuotaKindPercent, "sevenDay", 75},
		{"Kimi without a week", parseKimiUsages,
			`{"limits":[{"window":{"duration":5,"timeUnit":"HOUR"},"detail":{"limit":200,"remaining":50}}]}`, store.QuotaKindPercent, "fiveHour", 25},
		{"MiniMax weekly only", parseMiniMaxPlanRemains,
			`{"model_remains":[{"model_name":"general","current_interval_status":3,"current_interval_remaining_percent":0,"current_weekly_used_percent":25,"current_weekly_total_percent":100}]}`, store.QuotaKindPercent, "sevenDay", 75},
		{"ZCode skips tool calls and uses the real denominator", parseZhipuQuotaLimit,
			`{"limits":[{"type":"TIME_LIMIT","unit":2,"number":1,"percentage":80},{"type":"TOKENS_LIMIT","unit":6,"number":1,"usage":200,"remaining":50}]}`, store.QuotaKindPercent, "sevenDay", 25},
		{"WorkBuddy summary does not double count points", parseWorkBuddySummary,
			`{"Packages":[{"CycleRemainCapacity":25}],"CreditGroups":[{"CycleRemainCapacity":25}]}`, store.QuotaKindPoints, "", 25},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := tc.parse([]byte(tc.response))
			if len(got) != 1 || got[0].Kind != tc.kind || got[0].Window != tc.window || got[0].Amount != tc.remaining {
				t.Fatalf("want one %s %s reading of %v, got %+v", tc.kind, tc.window, tc.remaining, got)
			}
		})
	}
}

func TestMiniMaxProberReadOnlyPlanAndCredits(t *testing.T) {
	tmp := t.TempDir()
	authDir := filepath.Join(tmp, ".minimax", "auth", "prod", "cn", "mcode-public")
	if err := os.MkdirAll(authDir, 0o700); err != nil {
		t.Fatal(err)
	}
	now := time.Date(2026, 12, 6, 8, 0, 0, 0, time.UTC)
	authJSON := map[string]any{
		"schemaVersion": 2,
		"records": map[string]any{
			"com.minimax.mcode.oauth.prod.cn\x00abc": map[string]any{
				"accessToken":  "mm-live-access-token",
				"refreshToken": "mm-must-never-be-sent",
				"expiresAtMs":  now.Add(2 * time.Hour).UnixMilli(),
			},
		},
	}
	raw, _ := json.Marshal(authJSON)
	if err := os.WriteFile(filepath.Join(authDir, "auth.json"), raw, 0o600); err != nil {
		t.Fatal(err)
	}

	var sawRefresh atomic.Bool
	srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/oauth2/token" {
			sawRefresh.Store(true)
			w.WriteHeader(http.StatusForbidden)
			return
		}
		if r.Header.Get("Authorization") != "Bearer mm-live-access-token" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/v1/api/user/info":
			_, _ = w.Write([]byte(`{"statusInfo":{"code":0},"data":{"userInfo":{"realUserID":"uid-123"}}}`))
		case "/matrix/api/v1/user/get_user_extra_info":
			_, _ = w.Write([]byte(`{"statusInfo":{"code":0},"workspaces":[{"workspace_type":0,"op_group_id":"grp-9","has_token_plan":true,"token_plan_tier":"Max"}]}`))
		case "/backend/account/token_plan/remains_percent":
			if r.Header.Get("X-Group-Id") != "grp-9" {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			_, _ = w.Write([]byte(`{"base_resp":{"status_code":0},"model_remains":[{"model_name":"general","current_interval_remaining_percent":82,"current_weekly_remaining_percent":64,"start_time":1796520000000,"end_time":1796538000000,"weekly_end_time":1797100000000}]}`))
		case "/minimax-cloud/api/v1/credit/details":
			_, _ = w.Write([]byte(`{"statusInfo":{"code":0},"data":{"total_count":2,"details":[{"credit_type":2,"granted_amount":"1000.00","remaining_amount":"800.00","expire_at_ms":1899000000000},{"credit_type":1,"granted_amount":"500","remaining_amount":"400","expire_at_ms":1899000000000}]}}`))
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer srv.Close()

	site := minimaxSite{region: "cn", lang: "zh", agent: srv.URL, platform: srv.URL}
	prober := &MiniMaxProber{CNSiteOverride: &site}
	env := Env{HomeDir: tmp, Client: srv.Client(), Now: func() time.Time { return now }, Getenv: func(string) string { return "" }}

	snap := prober.Probe(context.Background(), env)
	if sawRefresh.Load() {
		t.Fatal("MiniMaxProber MUST NEVER call OAuth refresh_token endpoint!")
	}
	if snap.Status != "available" || len(snap.Quotas) != 3 {
		t.Fatalf("expected available MiniMax snapshot with 5H, 7D, and 1200 credits, got %+v", snap)
	}
	if snap.Quotas[0].Window != "fiveHour" || snap.Quotas[0].Amount != 82 {
		t.Fatalf("unexpected 5H quota: %+v", snap.Quotas[0])
	}
	if snap.Quotas[1].Window != "sevenDay" || snap.Quotas[1].Amount != 64 {
		t.Fatalf("unexpected 7D quota: %+v", snap.Quotas[1])
	}
	if snap.Quotas[2].Kind != store.QuotaKindPoints || snap.Quotas[2].Amount != 1200 {
		t.Fatalf("unexpected credits quota: %+v", snap.Quotas[2])
	}

	// Expired accessToken must return absent immediately with ZERO network calls.
	var calls atomic.Int32
	srv2 := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		calls.Add(1)
	}))
	defer srv2.Close()
	site2 := minimaxSite{region: "cn", lang: "zh", agent: srv2.URL, platform: srv2.URL}
	expiredSnap := (&MiniMaxProber{CNSiteOverride: &site2}).Probe(context.Background(), Env{
		HomeDir: tmp,
		Client:  srv2.Client(),
		Now:     func() time.Time { return now.Add(4 * time.Hour) },
		Getenv:  func(string) string { return "" },
	})
	if expiredSnap.Status != "absent" || calls.Load() != 0 {
		t.Fatalf("expired MiniMax token must return absent with zero HTTP calls, got status=%s calls=%d", expiredSnap.Status, calls.Load())
	}
}

func TestDroidGrokWorkBuddyZCodeClaudeKimiCopilotProbers(t *testing.T) {
	now := time.Date(2026, 12, 6, 8, 0, 0, 0, time.UTC)

	t.Run("Droid skips loginkeychain and reads file auth", func(t *testing.T) {
		tmp := t.TempDir()
		_ = os.MkdirAll(filepath.Join(tmp, ".factory"), 0o700)
		// Only loginkeychain -> must return absent with zero network calls.
		_ = os.WriteFile(filepath.Join(tmp, ".factory", "auth.v2.loginkeychain"), []byte("encrypted-blob"), 0o600)
		var calls atomic.Int32
		srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			calls.Add(1)
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"limits":{"standard":{"fiveHour":{"usedPercent":25,"windowEnd":"2026-12-06T12:00:00Z"},"weekly":{"usedPercent":40,"windowEnd":"2026-12-10T00:00:00Z"}}},"extraUsageAllowed":true,"extraUsageBalanceCents":1550}`))
		}))
		defer srv.Close()

		dp := &DroidProber{BaseURLOverride: srv.URL}
		env := Env{HomeDir: tmp, Client: srv.Client(), Now: func() time.Time { return now }, Getenv: func(string) string { return "" }}
		if snap := dp.Probe(context.Background(), env); snap.Status != "absent" || calls.Load() != 0 {
			t.Fatalf("expected absent with zero HTTP calls when only loginkeychain exists, got %+v calls=%d", snap, calls.Load())
		}

		// Plain file auth -> reads 5H 75%, 7D 60%, Extra $15.50.
		_ = os.WriteFile(filepath.Join(tmp, ".factory", "auth.v2.file"), []byte(`{"access_token":"tok-droid","expires_at":"2026-12-07T00:00:00Z"}`), 0o600)
		snap := dp.Probe(context.Background(), env)
		if snap.Status != "available" || len(snap.Quotas) != 3 || snap.Quotas[0].Amount != 75 || snap.Quotas[1].Amount != 60 || snap.Quotas[2].Amount != 15.5 {
			t.Fatalf("unexpected Droid snapshot: %+v", snap)
		}
	})

	t.Run("Grok skips cursor scope and reads xAI billing", func(t *testing.T) {
		tmp := t.TempDir()
		_ = os.MkdirAll(filepath.Join(tmp, ".grok"), 0o700)
		_ = os.WriteFile(filepath.Join(tmp, ".grok", "auth.json"), []byte(`{"cursor::session":{"key":"cursor-bad"},"https://auth.x.ai::u1":{"key":"xai-good","expires_at":"2026-12-07T00:00:00Z"}}`), 0o600)
		srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.Header.Get("Authorization") != "Bearer xai-good" {
				w.WriteHeader(http.StatusUnauthorized)
				return
			}
			_, _ = w.Write([]byte(`{"config":{"creditUsagePercent":18,"currentPeriod":{"type":"USAGE_PERIOD_TYPE_WEEKLY","end":"2026-12-12T00:00:00Z"}}}`))
		}))
		defer srv.Close()

		gp := &GrokProber{BaseURLOverride: srv.URL}
		snap := gp.Probe(context.Background(), Env{HomeDir: tmp, Client: srv.Client(), Now: func() time.Time { return now }, Getenv: func(string) string { return "" }})
		if snap.Status != "available" || len(snap.Quotas) != 1 || snap.Quotas[0].Window != "sevenDay" || snap.Quotas[0].Amount != 82 {
			t.Fatalf("unexpected Grok snapshot: %+v", snap)
		}
	})

	t.Run("WorkBuddy skips $wbEncrypted and reads plain .info", func(t *testing.T) {
		tmp := t.TempDir()
		lsDir := filepath.Join(tmp, ".workbuddy", "local_storage")
		_ = os.MkdirAll(lsDir, 0o700)
		_ = os.WriteFile(filepath.Join(lsDir, "sealed.info"), []byte(`{"auth":{"accessToken":{"$wbEncrypted":true}}}`), 0o600)

		srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != "/billing/meter/get-user-resource-summary" {
				w.WriteHeader(http.StatusForbidden)
				return
			}
			_, _ = w.Write([]byte(`{"Packages":[{"CycleTotalCapacity":500,"CycleRemainCapacity":320.5},{"CycleRemainCapacity":100}]}`))
		}))
		defer srv.Close()

		wp := &WorkBuddyProber{EndpointOverride: srv.URL}
		env := Env{HomeDir: tmp, Client: srv.Client(), Now: func() time.Time { return now }, Getenv: func(string) string { return "" }}
		if snap := wp.Probe(context.Background(), env); snap.Status != "absent" {
			t.Fatalf("sealed WorkBuddy entry must be skipped, got %+v", snap)
		}

		_ = os.WriteFile(filepath.Join(lsDir, "plain.info"), []byte(`{"auth":{"accessToken":"wb-tok","expiresAt":1899000000000,"domain":"copilot.tencent.com"},"account":{"uid":"u1"}}`), 0o600)
		snap := wp.Probe(context.Background(), env)
		if snap.Status != "available" || len(snap.Quotas) != 1 || snap.Quotas[0].Amount != 420.5 {
			t.Fatalf("unexpected WorkBuddy snapshot: %+v", snap)
		}
	})

	t.Run("WorkBuddy reads plugin-auth.json with WorkBuddy User-Agent and sums nested data.Packages", func(t *testing.T) {
		tmp := t.TempDir()
		magpieDir := filepath.Join(tmp, ".config", "magpie")
		_ = os.MkdirAll(magpieDir, 0o700)
		_ = os.WriteFile(filepath.Join(magpieDir, "plugin-auth.json"), []byte(`{
			"workbuddy": {
				"type": "oauth",
				"access": "wb-magpie-tok",
				"uid": "wb-uid-99",
				"domain": "www.workbuddy.cn",
				"expires": 1899000000000
			}
		}`), 0o600)

		var gotUA, gotDomain, gotUID, gotAuth string
		srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			gotUA = r.Header.Get("User-Agent")
			gotDomain = r.Header.Get("X-Domain")
			gotUID = r.Header.Get("X-User-Id")
			gotAuth = r.Header.Get("Authorization")
			_, _ = w.Write([]byte(`{"code":0,"msg":"OK","data":{"Packages":[{"CycleTotalCapacity":"6900","CycleRemainCapacity":"1922.87"},{"CycleTotalCapacity":"500","CycleRemainCapacity":"500"}]}}`))
		}))
		defer srv.Close()

		wp := &WorkBuddyProber{EndpointOverride: srv.URL}
		env := Env{HomeDir: tmp, Client: srv.Client(), Now: func() time.Time { return now }, Getenv: func(string) string { return "" }}
		snap := wp.Probe(context.Background(), env)
		if snap.Status != "available" || len(snap.Quotas) != 1 || snap.Quotas[0].Amount != 2422.87 {
			t.Fatalf("expected 2422.87 WorkBuddy credits from plugin-auth.json, got %+v", snap)
		}
		if gotUA != "WorkBuddy/1.0" || gotDomain != "www.workbuddy.cn" || gotUID != "wb-uid-99" || gotAuth != "Bearer wb-magpie-tok" {
			t.Fatalf("unexpected WorkBuddy headers: ua=%q dom=%q uid=%q auth=%q", gotUA, gotDomain, gotUID, gotAuth)
		}
		if got := workBuddyEndpointForDomain("www.workbuddy.cn", "https://fallback"); got != "https://www.workbuddy.cn" {
			t.Fatalf("expected www.workbuddy.cn endpoint mapping, got %q", got)
		}

		// Expired plugin-auth token must be skipped with zero HTTP calls.
		var calls atomic.Int32
		srv2 := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			calls.Add(1)
		}))
		defer srv2.Close()
		expiredEnv := Env{HomeDir: tmp, Client: srv2.Client(), Now: func() time.Time { return time.UnixMilli(1900000000000) }, Getenv: func(string) string { return "" }}
		if expSnap := (&WorkBuddyProber{EndpointOverride: srv2.URL}).Probe(context.Background(), expiredEnv); expSnap.Status != "absent" || calls.Load() != 0 {
			t.Fatalf("expired WorkBuddy plugin-auth must skip network, got %+v calls=%d", expSnap, calls.Load())
		}
	})

	t.Run("WorkBuddy enterprise fallback and CreditGroups fallback", func(t *testing.T) {
		tmp := t.TempDir()
		magpieDir := filepath.Join(tmp, ".config", "magpie")
		_ = os.MkdirAll(magpieDir, 0o700)
		_ = os.WriteFile(filepath.Join(magpieDir, "plugin-auth.json"), []byte(`{
			"workbuddy": {"type":"oauth","access":"wb-ent-tok","uid":"u-ent","domain":"www.workbuddy.cn","enterpriseId":"ent-42","expires":0}
		}`), 0o600)

		var sawEnterpriseHeader string
		srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			sawEnterpriseHeader = r.Header.Get("X-Enterprise-Id")
			switch r.URL.Path {
			case "/billing/meter/get-user-resource-summary":
				_, _ = w.Write([]byte(`{"code":0,"data":{"Packages":[]}}`))
			case "/billing/meter/get-enterprise-user-usage":
				_, _ = w.Write([]byte(`{"code":0,"data":{"limitNum":"1000","credit":"250.5"}}`))
			default:
				w.WriteHeader(http.StatusNotFound)
			}
		}))
		defer srv.Close()

		wp := &WorkBuddyProber{EndpointOverride: srv.URL}
		snap := wp.Probe(context.Background(), Env{HomeDir: tmp, Client: srv.Client(), Now: func() time.Time { return now }, Getenv: func(string) string { return "" }})
		if snap.Status != "available" || len(snap.Quotas) != 1 || snap.Quotas[0].Amount != 749.5 || sawEnterpriseHeader != "ent-42" {
			t.Fatalf("unexpected WorkBuddy enterprise snapshot: %+v entHeader=%q", snap, sawEnterpriseHeader)
		}

		// CreditGroups fallback when Packages is absent.
		cg := parseWorkBuddySummary([]byte(`{"data":{"CreditGroups":[{"CycleTotalCapacity":"600","CycleUsedCapacity":"125"}]}}`))
		if len(cg) != 1 || cg[0].Amount != 475 {
			t.Fatalf("expected 475 from CreditGroups fallback, got %+v", cg)
		}
	})

	t.Run("ZCode skips enc:v2:os without provider, decrypts enc:v1, enc:v2:os, enc:v2:env, and plugin-auth balance", func(t *testing.T) {
		tmp := t.TempDir()
		zDir := filepath.Join(tmp, ".zcode", "v2")
		_ = os.MkdirAll(zDir, 0o700)
		_ = os.WriteFile(filepath.Join(zDir, "credentials.json"), []byte(`{"zcodejwttoken":"enc:v2:os:abcdef:iv.tag.data"}`), 0o600)

		srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/api/monitor/usage/quota/limit":
				if r.Header.Get("Authorization") == "oauth-need-bearer" {
					_, _ = w.Write([]byte(`{"code":401,"success":false}`))
					return
				}
				_, _ = w.Write([]byte(`{"limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":30,"nextResetTime":1796540000000},{"type":"TOKENS_LIMIT","unit":6,"number":1,"percentage":15}]}`))
			case "/api/v1/zcode-plan/billing/balance":
				if r.Header.Get("X-Device-Mid") != "mid-xyz-123" || r.Header.Get("X-ZCode-App-Version") != "4.2.0" || r.URL.Query().Get("app_version") != "4.2.0" {
					w.WriteHeader(http.StatusBadRequest)
					return
				}
				_, _ = w.Write([]byte(`{"code":0,"msg":"","data":{"server_time":1796540000,"plans":[],"balances":[{"remaining":"120.5","expires_at":1899000000},{"remaining":"999","expires_at":1700000000},{"remaining":"30","expires_at":1899000000}]}}`))
			default:
				w.WriteHeader(http.StatusNotFound)
			}
		}))
		defer srv.Close()

		zp := &ZCodeProber{ZAIAPIOverride: srv.URL, ZCodeBaseOverride: srv.URL}
		env := Env{HomeDir: tmp, Client: srv.Client(), Now: func() time.Time { return now }, Getenv: func(k string) string {
			if k == "ZCODE_CREDENTIAL_SECRET" {
				return "test-zcode-v1-seed"
			}
			return ""
		}}
		if snap := zp.Probe(context.Background(), env); snap.Status != "absent" {
			t.Fatalf("enc:v2:os must be skipped without Keychain provider, got %+v", snap)
		}

		// Encrypt an enc:v1 key and verify non-Keychain decryption & quota parsing.
		key := zcodeV1FallbackKey(env, tmp)
		encVal := encryptTestZCodeV1(`{"apiKey":"zai-key-1"}`, key)
		rawCreds, _ := json.Marshal(map[string]string{
			"project-key-location:v1:zai": "enc:v1:" + encVal,
		})
		_ = os.WriteFile(filepath.Join(zDir, "credentials.json"), rawCreds, 0o600)
		snap := zp.Probe(context.Background(), env)
		if snap.Status != "available" || len(snap.Quotas) != 2 || snap.Quotas[0].Amount != 70 || snap.Quotas[1].Amount != 85 {
			t.Fatalf("unexpected ZCode enc:v1 snapshot: %+v", snap)
		}

		// Encrypt enc:v2:os with matching 24-hex fingerprint -> decrypts via ZCodeKeyProvider and queries data.balances with X-Device-Mid.
		_ = os.WriteFile(filepath.Join(zDir, "telemetry-state.json"), []byte(`{"deviceMid":"mid-xyz-123"}`), 0o600)
		osKeySum := sha256.Sum256([]byte("mock-os-keychain-key"))
		osKey := osKeySum[:]
		fpSum := sha256.Sum256(osKey)
		fp := hex.EncodeToString(fpSum[:])[:24]

		encJWT := "enc:v2:os:" + fp + ":" + encryptTestZCodeV1("zcode-live-jwt", osKey)
		rawV2Creds, _ := json.Marshal(map[string]string{
			"zcodejwttoken": encJWT,
		})
		_ = os.WriteFile(filepath.Join(zDir, "credentials.json"), rawV2Creds, 0o600)

		// Wrong key (fingerprint mismatch) must be rejected cleanly.
		wrongKeySum := sha256.Sum256([]byte("wrong-key"))
		wrongEnv := env
		wrongEnv.ZCodeKeyProvider = func(string) ([]byte, error) { return wrongKeySum[:], nil }
		if wrongSnap := zp.Probe(context.Background(), wrongEnv); wrongSnap.Status != "absent" {
			t.Fatalf("mismatched enc:v2:os fingerprint must be rejected, got %+v", wrongSnap)
		}

		// Matching OS key decrypts JWT and parses nested data.balances (120.5 + 30 = 150.5, skipping expired 999).
		osEnv := env
		osEnv.ZCodeKeyProvider = func(string) ([]byte, error) { return osKey, nil }
		v2Snap := zp.Probe(context.Background(), osEnv)
		if v2Snap.Status != "available" || len(v2Snap.Quotas) != 1 || v2Snap.Quotas[0].Kind != store.QuotaKindPoints || v2Snap.Quotas[0].Amount != 150.5 {
			t.Fatalf("unexpected ZCode enc:v2:os balance snapshot: %+v", v2Snap)
		}

		// enc:v2:env with oauth:zai:access_token fallback + Bearer retry.
		envKeySum := sha256.Sum256([]byte("test-zcode-v1-seed"))
		envFPSum := sha256.Sum256(envKeySum[:])
		envFP := hex.EncodeToString(envFPSum[:])[:24]
		rawEnvCreds, _ := json.Marshal(map[string]string{
			"oauth:zai:access_token": "enc:v2:env:" + envFP + ":" + encryptTestZCodeV1("oauth-need-bearer", envKeySum[:]),
		})
		_ = os.WriteFile(filepath.Join(zDir, "credentials.json"), rawEnvCreds, 0o600)
		oauthSnap := zp.Probe(context.Background(), env)
		if oauthSnap.Status != "available" || len(oauthSnap.Quotas) != 2 || oauthSnap.Quotas[0].Amount != 70 {
			t.Fatalf("unexpected ZCode enc:v2:env oauth fallback snapshot: %+v", oauthSnap)
		}

		// Fallback to ~/.config/magpie/plugin-auth.json["zcode"] with expires=0 when credentials.json is denied/absent.
		_ = os.Remove(filepath.Join(zDir, "credentials.json"))
		_ = os.Remove(filepath.Join(zDir, "telemetry-state.json"))
		magpieDir := filepath.Join(tmp, ".config", "magpie")
		_ = os.MkdirAll(magpieDir, 0o700)
		_ = os.WriteFile(filepath.Join(magpieDir, "plugin-auth.json"), []byte(`{"zcode":{"type":"oauth","access":"magpie-zcode-jwt","expires":0}}`), 0o600)
		_ = os.WriteFile(filepath.Join(magpieDir, "zcode-device-mid"), []byte("mid-xyz-123\n"), 0o600)
		magpieSnap := zp.Probe(context.Background(), env)
		if magpieSnap.Status != "available" || len(magpieSnap.Quotas) != 1 || magpieSnap.Quotas[0].Amount != 150.5 {
			t.Fatalf("unexpected ZCode plugin-auth fallback snapshot: %+v", magpieSnap)
		}
	})

	t.Run("Claude, Kimi, Copilot, and Codex auth.json fallback", func(t *testing.T) {
		tmp := t.TempDir()
		_ = os.MkdirAll(filepath.Join(tmp, ".claude"), 0o700)
		_ = os.WriteFile(filepath.Join(tmp, ".claude", ".credentials.json"), []byte(`{"claudeAiOauth":{"accessToken":"cl-tok","expiresAt":1899000000000}}`), 0o600)
		_ = os.MkdirAll(filepath.Join(tmp, ".kimi"), 0o700)
		_ = os.WriteFile(filepath.Join(tmp, ".kimi", "credentials.json"), []byte(`{"access_token":"km-tok"}`), 0o600)
		_ = os.MkdirAll(filepath.Join(tmp, ".config", "github-copilot"), 0o700)
		_ = os.WriteFile(filepath.Join(tmp, ".config", "github-copilot", "apps.json"), []byte(`{"github.com:Iv1.1":{"oauth_token":"ghu_tok"}}`), 0o600)
		_ = os.MkdirAll(filepath.Join(tmp, ".codex"), 0o700)
		_ = os.WriteFile(filepath.Join(tmp, ".codex", "auth.json"), []byte(`{"tokens":{"access_token":"cx-tok","account_id":"acct-1"}}`), 0o600)

		srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			switch r.URL.Path {
			case "/claude":
				_, _ = w.Write([]byte(`{"five_hour":{"utilization":20,"resets_at":"2026-12-06T12:00:00Z"},"seven_day":{"utilization":35,"resets_at":"2026-12-10T00:00:00Z"}}`))
			case "/kimi":
				_, _ = w.Write([]byte(`{"usage":{"limit":100,"used":10},"limits":[{"window":{"duration":5,"timeUnit":"TIME_UNIT_HOUR"},"detail":{"limit":100,"remaining":88}}]}`))
			case "/copilot":
				_, _ = w.Write([]byte(`{"quota_reset_date_utc":"2027-01-01T00:00:00Z","quota_snapshots":{"premium_interactions":{"unlimited":false,"percent_remaining":91.5}}}`))
			case "/codex":
				_, _ = w.Write([]byte(`{"plan_type":"pro","rate_limit":{"primary_window":{"used_percent":12,"limit_window_seconds":18000,"reset_at":1796540000},"secondary_window":{"used_percent":24,"limit_window_seconds":604800,"reset_at":1796900000}}}`))
			case "/codex-free":
				_, _ = w.Write([]byte(`{"plan_type":"free","rate_limit":{"primary_window":{"used_percent":5,"limit_window_seconds":18000,"reset_at":1796540000}}}`))
			}
		}))
		defer srv.Close()

		env := Env{HomeDir: tmp, Client: srv.Client(), Now: func() time.Time { return now }, Getenv: func(string) string { return "" }}
		scanner := NewScanner(env,
			&ClaudeProber{EndpointOverride: srv.URL + "/claude"},
			&KimiProber{EndpointOverride: srv.URL + "/kimi"},
			&CopilotProber{EndpointOverride: srv.URL + "/copilot"},
			&DroidProber{BaseURLOverride: srv.URL}, // absent -> must be omitted!
		)
		found := scanner.ScanAll(context.Background())
		if len(found) != 3 {
			t.Fatalf("expected exactly 3 available local subs (absent Droid omitted), got %d: %+v", len(found), found)
		}
		if found[0].ID != "claude-code" || found[0].Quotas[0].Amount != 80 || found[0].Quotas[1].Amount != 65 {
			t.Fatalf("unexpected Claude snapshot: %+v", found[0])
		}
		if found[1].ID != "kimi-code" || found[1].Quotas[0].Amount != 88 || found[1].Quotas[1].Amount != 90 {
			t.Fatalf("unexpected Kimi snapshot: %+v", found[1])
		}
		if found[2].ID != "copilot" || found[2].Quotas[0].Amount != 91.5 {
			t.Fatalf("unexpected Copilot snapshot: %+v", found[2])
		}

		account, planType := ProbeCodexAuthJSON(context.Background(), env, srv.URL+"/codex")
		if account == nil || planType != "pro" || len(account.Quota) != 2 || account.Quota[0].RemainingPercent.Amount != 88 || account.Quota[1].RemainingPercent.Amount != 76 {
			t.Fatalf("unexpected Codex auth.json fallback: plan=%q account=%+v", planType, account)
		}
		free, freePlan := ProbeCodexAuthJSON(context.Background(), env, srv.URL+"/codex-free")
		if free != nil || freePlan != "free" {
			t.Fatalf("expected free plan hidden from Codex fallback, got plan=%q account=%+v", freePlan, free)
		}

		// Local JWT with chatgpt_plan_type="free" -> short-circuits with ZERO HTTP calls!
		var freeJWTCalls atomic.Int32
		freeSrv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			freeJWTCalls.Add(1)
		}))
		defer freeSrv.Close()
		freeTmp := t.TempDir()
		_ = os.MkdirAll(filepath.Join(freeTmp, ".codex"), 0o700)
		hdr := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"none"}`))
		pay := base64.RawURLEncoding.EncodeToString([]byte(`{"https://api.openai.com/auth":{"chatgpt_plan_type":"free"}}`))
		fakeFreeJWT := hdr + "." + pay + ".sig"
		_ = os.WriteFile(filepath.Join(freeTmp, ".codex", "auth.json"), []byte(`{"tokens":{"access_token":"`+fakeFreeJWT+`"}}`), 0o600)
		jwtFreeAccount, jwtFreePlan := ProbeCodexAuthJSON(context.Background(), Env{HomeDir: freeTmp, Client: freeSrv.Client()}, freeSrv.URL)
		if jwtFreeAccount != nil || jwtFreePlan != "free" || freeJWTCalls.Load() != 0 {
			t.Fatalf("expected free JWT to short-circuit with zero HTTP calls, got ok=%v plan=%q calls=%d", jwtFreeAccount != nil, jwtFreePlan, freeJWTCalls.Load())
		}
	})
}

func encryptTestZCodeV1(plaintext string, key []byte) string {
	block, _ := aes.NewCipher(key)
	gcm, _ := cipher.NewGCM(block)
	iv := []byte("0123456789ab")
	sealed := gcm.Seal(nil, iv, []byte(plaintext), nil)
	tagStart := len(sealed) - gcm.Overhead()
	ct := sealed[:tagStart]
	tag := sealed[tagStart:]
	return base64.RawURLEncoding.EncodeToString(iv) + "." +
		base64.RawURLEncoding.EncodeToString(tag) + "." +
		base64.RawURLEncoding.EncodeToString(ct)
}

func TestCachedZCodeKeyProviderMemoizesAndCoolsDown(t *testing.T) {
	now := time.Date(2026, 12, 14, 12, 0, 0, 0, time.UTC)
	var calls atomic.Int32
	shouldFail := true
	validKey := sha256.Sum256([]byte("cached-zcode-key"))

	cache := NewCachedZCodeKeyProvider(func(credPath string) ([]byte, error) {
		calls.Add(1)
		if shouldFail {
			return nil, errors.New("user denied keychain")
		}
		return validKey[:], nil
	})
	cache.nowFunc = func() time.Time { return now }

	if _, err := cache.Get("/tmp/a/credentials.json"); err == nil {
		t.Fatal("expected initial failure")
	}
	if calls.Load() != 1 {
		t.Fatalf("expected 1 fetch call, got %d", calls.Load())
	}

	// Within 30-minute cooldown -> MUST NOT re-invoke Keychain fetch.
	now = now.Add(10 * time.Minute)
	if _, err := cache.Get("/tmp/a/credentials.json"); err == nil {
		t.Fatal("expected cached cooldown failure")
	}
	if calls.Load() != 1 {
		t.Fatalf("expected cooldown to prevent repeated keychain fetch, got %d calls", calls.Load())
	}

	// After 30-minute cooldown -> retries and memoizes successful key.
	now = now.Add(25 * time.Minute)
	shouldFail = false
	k1, err := cache.Get("/tmp/a/credentials.json")
	if err != nil || len(k1) != 32 {
		t.Fatalf("expected success after cooldown, got len=%d err=%v", len(k1), err)
	}
	k2, err := cache.Get("/tmp/a/credentials.json")
	if err != nil || len(k2) != 32 {
		t.Fatalf("expected cached key on second read, got len=%d err=%v", len(k2), err)
	}
	if calls.Load() != 2 {
		t.Fatalf("expected exactly 2 total fetch calls (1 denied + 1 cached success), got %d", calls.Load())
	}
}

func TestCodexCLIWindowsMatchNative(t *testing.T) {
	home := t.TempDir()
	if err := os.Mkdir(filepath.Join(home, ".codex"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(home, ".codex", "auth.json"), []byte(`{"tokens":{"access_token":"test-fixture"}}`), 0600); err != nil {
		t.Fatal(err)
	}
	srv := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodGet {
			t.Errorf("unexpected method %s", r.Method)
		}
		w.Write([]byte(`{"plan_type":"go","rate_limit":{"primary_window":{"limit_window_seconds":2592000,"used_percent":25,"reset_at":"1798761600000"},"secondary_window":{"limit_window_seconds":7200,"used_percent":4}}}`))
	}))
	defer srv.Close()
	a, p := ProbeCodexAuthJSON(context.Background(), Env{HomeDir: home, Client: srv.Client()}, srv.URL)
	if p != "go" || a == nil || len(a.Quota) != 1 || a.Quota[0].RemainingPercent.Window != "monthly" || a.Quota[0].RemainingPercent.Amount != 75 || a.ResetDates["monthly"].Unix() != 1798761600 {
		t.Fatalf("plan=%s account=%+v", p, a)
	}
}

func TestMiniMaxCurrentPlanLocal(t *testing.T) {
	got := parseMiniMaxPlanRemains([]byte(`{"model_remains":[{"model_name":"general","current_interval_used_percent":"8%","current_interval_total_percent":"100%","current_interval_status":1,"end_time":1798761600000,"current_weekly_used_percent":"20%","current_weekly_total_percent":"125%","weekly_end_time":"2027-01-04T00:00:00Z"}]}`))
	if len(got) != 2 || got[0].Amount != 92 || got[1].Amount != 84 || got[0].ResetAt != "2027-01-01T00:00:00Z" || got[1].ResetAt != "2027-01-04T00:00:00Z" {
		t.Fatalf("M Plan: %+v", got)
	}
}
