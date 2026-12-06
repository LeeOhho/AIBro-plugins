package localsubs

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"os"
	"os/user"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

// MARK: - Droid / Factory (Strictly Non-Keychain, Read-Only GET /api/billing/limits)

type DroidProber struct {
	BaseURLOverride string
}

func (p *DroidProber) ID() string     { return "droid" }
func (p *DroidProber) Name() string   { return "Droid" }
func (p *DroidProber) Symbol() string { return "cpu" }

func (p *DroidProber) Probe(ctx context.Context, env Env) store.LocalSubSnapshot {
	token, orgID, baseURL, ok := loadDroidNonKeychainAuth(env)
	if !ok {
		return absentSnapshot(p)
	}
	if p.BaseURLOverride != "" {
		baseURL = p.BaseURLOverride
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(baseURL, "/")+"/api/billing/limits", nil)
	if err != nil {
		return absentSnapshot(p)
	}
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("X-Factory-Client", "cli")
	req.Header.Set("Accept", "application/json")
	if orgID != "" {
		req.Header.Set("X-Factory-Org-Id", orgID)
	}

	status, body, err := doJSONRequest(ctx, env.httpClient(), req)
	if err != nil || status < 200 || status >= 300 {
		return absentSnapshot(p)
	}

	quotas := parseDroidBillingLimits(body)
	if len(quotas) == 0 {
		return absentSnapshot(p)
	}
	return store.LocalSubSnapshot{
		ID:            p.ID(),
		Name:          p.Name(),
		Symbol:        p.Symbol(),
		Status:        "available",
		Quotas:        sortQuotasCanonical(quotas),
		LastCheckedAt: env.now().UTC().Format(time.RFC3339),
	}
}

func loadDroidNonKeychainAuth(env Env) (token, orgID, baseURL string, ok bool) {
	baseURL = "https://api.factory.ai"
	if fk := strings.TrimSpace(env.getenv("FACTORY_API_KEY")); strings.HasPrefix(fk, "fk-") {
		return fk, "", baseURL, true
	}

	home := env.home()
	factoryRoot := filepath.Join(home, ".factory")
	if override := strings.TrimSpace(env.getenv("FACTORY_HOME_OVERRIDE")); override != "" {
		factoryRoot = filepath.Join(override, ".factory")
	}

	// Strictly non-Keychain file stores only (NEVER reads auth.v2.loginkeychain or macOS Keychain!).
	candidates := []string{
		filepath.Join(factoryRoot, "auth.v2.file"),
		filepath.Join(factoryRoot, "auth.json"),
	}
	now := env.now()
	for _, path := range candidates {
		raw, err := os.ReadFile(path)
		if err != nil {
			continue
		}
		var doc map[string]any
		if json.Unmarshal(raw, &doc) != nil {
			continue
		}
		tok := firstNonEmptyString(doc, "access_token", "accessToken", "api_key", "apiKey", "token")
		if tok == "" {
			continue
		}
		if expStr := parseFlexibleTimeISO(doc["expires_at"]); expStr != "" {
			if t, err := time.Parse(time.RFC3339, expStr); err == nil && !t.After(now) {
				continue
			}
		}
		if expMs, ok := parseFlexibleFloat(doc["expiresAt"]); ok && expMs > 0 {
			expTime := time.UnixMilli(int64(expMs))
			if expMs < 1_000_000_000_000 {
				expTime = time.Unix(int64(expMs), 0)
			}
			if !expTime.After(now) {
				continue
			}
		}
		org := firstNonEmptyString(doc, "activeOrganizationId", "organizationId", "org_id")
		if region := strings.ToLower(firstNonEmptyString(doc, "region", "dataRegion")); region == "eu" {
			baseURL = "https://api.eu.factory.ai"
		}
		return tok, org, baseURL, true
	}
	return "", "", "", false
}

func parseDroidBillingLimits(body []byte) []store.QuotaItem {
	type factoryWin struct {
		UsedPercent *float64 `json:"usedPercent"`
		WindowEnd   any      `json:"windowEnd"`
	}
	type factoryPool struct {
		FiveHour *factoryWin `json:"fiveHour"`
		Weekly   *factoryWin `json:"weekly"`
		Monthly  *factoryWin `json:"monthly"`
	}
	var payload struct {
		Limits struct {
			Standard *factoryPool `json:"standard"`
			Core     *factoryPool `json:"core"`
		} `json:"limits"`
		ExtraUsageBalanceCents *float64 `json:"extraUsageBalanceCents"`
		ExtraUsageAllowed      bool     `json:"extraUsageAllowed"`
	}
	if json.Unmarshal(body, &payload) != nil {
		return nil
	}

	pool := payload.Limits.Standard
	if pool == nil {
		pool = payload.Limits.Core
	}
	var out []store.QuotaItem
	if pool != nil {
		addWin := func(w *factoryWin, name string) {
			if w == nil || w.UsedPercent == nil {
				return
			}
			out = append(out, store.QuotaItem{
				Kind:    store.QuotaKindPercent,
				Window:  name,
				Amount:  clampPercent(100.0 - *w.UsedPercent),
				ResetAt: parseFlexibleTimeISO(w.WindowEnd),
			})
		}
		addWin(pool.FiveHour, "fiveHour")
		addWin(pool.Weekly, "sevenDay")
		addWin(pool.Monthly, "monthly")
	}
	if payload.ExtraUsageAllowed && payload.ExtraUsageBalanceCents != nil && *payload.ExtraUsageBalanceCents > 0 {
		out = append(out, store.QuotaItem{
			Kind:     store.QuotaKindMoney,
			Currency: "USD",
			Amount:   *payload.ExtraUsageBalanceCents / 100.0,
		})
	}
	return out
}

// MARK: - Grok Build (Strictly Read-Only ~/.grok/auth.json -> GET /v1/billing?format=credits)

type GrokProber struct {
	BaseURLOverride string
}

func (p *GrokProber) ID() string     { return "grok-build" }
func (p *GrokProber) Name() string   { return "Grok Build" }
func (p *GrokProber) Symbol() string { return "bolt.horizontal.circle" }

func (p *GrokProber) Probe(ctx context.Context, env Env) store.LocalSubSnapshot {
	key, ok := loadGrokLocalAuth(env)
	if !ok {
		return absentSnapshot(p)
	}
	base := "https://cli-chat-proxy.grok.com/v1"
	if p.BaseURLOverride != "" {
		base = p.BaseURLOverride
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(base, "/")+"/billing?format=credits", nil)
	if err != nil {
		return absentSnapshot(p)
	}
	req.Header.Set("Authorization", "Bearer "+key)
	req.Header.Set("Accept", "application/json")

	status, body, err := doJSONRequest(ctx, env.httpClient(), req)
	if err != nil || status < 200 || status >= 300 {
		return absentSnapshot(p)
	}
	quotas := parseGrokBilling(body)
	if len(quotas) == 0 {
		return absentSnapshot(p)
	}
	return store.LocalSubSnapshot{
		ID:            p.ID(),
		Name:          p.Name(),
		Symbol:        p.Symbol(),
		Status:        "available",
		Quotas:        sortQuotasCanonical(quotas),
		LastCheckedAt: env.now().UTC().Format(time.RFC3339),
	}
}

func loadGrokLocalAuth(env Env) (string, bool) {
	grokHome := strings.TrimSpace(env.getenv("GROK_HOME"))
	if grokHome == "" && env.home() != "" {
		grokHome = filepath.Join(env.home(), ".grok")
	}
	if grokHome == "" {
		return "", false
	}
	authPath := filepath.Join(grokHome, "auth.json")
	now := env.now()

	// Brief read-only retry on torn JSON write (NEVER acquires flock or writes).
	for attempt := 0; attempt < 3; attempt++ {
		raw, err := os.ReadFile(authPath)
		if err != nil {
			return "", false
		}
		if len(bytes.TrimSpace(raw)) == 0 {
			time.Sleep(50 * time.Millisecond)
			continue
		}
		var all map[string]struct {
			Key       string `json:"key"`
			ExpiresAt string `json:"expires_at"`
		}
		if json.Unmarshal(raw, &all) != nil {
			time.Sleep(50 * time.Millisecond)
			continue
		}
		keys := make([]string, 0, len(all))
		for k := range all {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for _, k := range keys {
			if strings.HasPrefix(strings.ToLower(k), "cursor::") {
				continue
			}
			entry := all[k]
			tok := strings.TrimSpace(entry.Key)
			if tok == "" {
				continue
			}
			if entry.ExpiresAt != "" {
				if exp, err := time.Parse(time.RFC3339, entry.ExpiresAt); err == nil && !exp.After(now) {
					continue
				}
			}
			return tok, true
		}
		return "", false
	}
	return "", false
}

func parseGrokBilling(body []byte) []store.QuotaItem {
	var raw struct {
		Config *struct {
			CreditUsagePercent *float64 `json:"creditUsagePercent"`
			BillingPeriodEnd   string   `json:"billingPeriodEnd"`
			CurrentPeriod      *struct {
				Type string `json:"type"`
				End  string `json:"end"`
			} `json:"currentPeriod"`
		} `json:"config"`
	}
	if json.Unmarshal(body, &raw) != nil || raw.Config == nil || raw.Config.CreditUsagePercent == nil {
		return nil
	}
	win := "sevenDay"
	end := raw.Config.BillingPeriodEnd
	if raw.Config.CurrentPeriod != nil {
		if raw.Config.CurrentPeriod.End != "" {
			end = raw.Config.CurrentPeriod.End
		}
		switch strings.TrimPrefix(strings.ToUpper(raw.Config.CurrentPeriod.Type), "USAGE_PERIOD_TYPE_") {
		case "DAILY":
			win = "daily"
		case "WEEKLY":
			win = "sevenDay"
		case "MONTHLY":
			win = "monthly"
		}
	}
	return []store.QuotaItem{{
		Kind:    store.QuotaKindPercent,
		Window:  win,
		Amount:  clampPercent(100.0 - *raw.Config.CreditUsagePercent),
		ResetAt: parseFlexibleTimeISO(end),
	}}
}

// MARK: - WorkBuddy (Strictly Non-Sealed .info, Read-Only /billing/meter/get-user-resource-summary)

type WorkBuddyProber struct {
	EndpointOverride string
}

func (p *WorkBuddyProber) ID() string     { return "workbuddy" }
func (p *WorkBuddyProber) Name() string   { return "WorkBuddy" }
func (p *WorkBuddyProber) Symbol() string { return "person.crop.circle.badge.checkmark" }

func (p *WorkBuddyProber) Probe(ctx context.Context, env Env) store.LocalSubSnapshot {
	tok, uid, domain, endpoint, ok := loadWorkBuddyPlainAuth(env)
	if !ok {
		return absentSnapshot(p)
	}
	if p.EndpointOverride != "" {
		endpoint = p.EndpointOverride
	}
	req, err := http.NewRequestWithContext(
		ctx,
		http.MethodPost,
		strings.TrimRight(endpoint, "/")+"/billing/meter/get-user-resource-summary",
		bytes.NewReader([]byte("{}")),
	)
	if err != nil {
		return absentSnapshot(p)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("X-User-Id", uid)
	req.Header.Set("X-Domain", domain)
	req.Header.Set("X-Product", "SaaS")
	req.Header.Set("X-IDE-Type", "WorkBuddy")

	status, body, err := doJSONRequest(ctx, env.httpClient(), req)
	if err != nil || status < 200 || status >= 300 {
		return absentSnapshot(p)
	}
	quotas := parseWorkBuddySummary(body)
	if len(quotas) == 0 {
		return absentSnapshot(p)
	}
	return store.LocalSubSnapshot{
		ID:            p.ID(),
		Name:          p.Name(),
		Symbol:        p.Symbol(),
		Status:        "available",
		Quotas:        sortQuotasCanonical(quotas),
		LastCheckedAt: env.now().UTC().Format(time.RFC3339),
	}
}

func loadWorkBuddyPlainAuth(env Env) (token, uid, domain, endpoint string, ok bool) {
	home := env.home()
	if home == "" {
		return "", "", "", "", false
	}
	nowMs := env.now().UnixMilli()
	dirs := []struct {
		path       string
		defaultDom string
		defaultEnd string
	}{
		{filepath.Join(home, ".workbuddy", "local_storage"), "copilot.tencent.com", "https://copilot.tencent.com"},
		{filepath.Join(home, ".workbuddy-ai", "local_storage"), "www.workbuddy.ai", "https://www.workbuddy.ai"},
	}

	for _, dir := range dirs {
		entries, err := os.ReadDir(dir.path)
		if err != nil {
			continue
		}
		checked := 0
		for _, e := range entries {
			if e.IsDir() || !strings.HasSuffix(e.Name(), ".info") {
				continue
			}
			checked++
			if checked > 64 {
				break
			}
			raw, err := os.ReadFile(filepath.Join(dir.path, e.Name()))
			if err != nil || len(raw) > 256*1024 {
				continue
			}
			var obj any
			if json.Unmarshal(raw, &obj) != nil {
				continue
			}
			// Some local_storage entries are JSON-encoded JSON strings.
			if s, isStr := obj.(string); isStr {
				if json.Unmarshal([]byte(s), &obj) != nil {
					continue
				}
			}
			m, isMap := obj.(map[string]any)
			if !isMap {
				continue
			}
			authMap, hasAuth := m["auth"].(map[string]any)
			if !hasAuth {
				continue
			}
			// Strictly skip Keychain/safeStorage-sealed tokens ($wbEncrypted).
			rawTok, isStr := authMap["accessToken"].(string)
			if !isStr || strings.TrimSpace(rawTok) == "" {
				continue
			}
			if expMs, ok := parseFlexibleFloat(authMap["expiresAt"]); ok && expMs > 0 && int64(expMs) <= nowMs {
				continue
			}
			dom := firstNonEmptyString(authMap, "domain")
			if dom == "" {
				dom = dir.defaultDom
			}
			end := dir.defaultEnd
			if strings.Contains(strings.ToLower(dom), "workbuddy.ai") {
				end = "https://www.workbuddy.ai"
			} else if strings.Contains(strings.ToLower(dom), "tencent.com") || strings.Contains(strings.ToLower(dom), "codebuddy.cn") {
				end = "https://copilot.tencent.com"
			}
			var acctUID string
			if acct, ok := m["account"].(map[string]any); ok {
				acctUID = firstNonEmptyString(acct, "uid")
			}
			return strings.TrimSpace(rawTok), acctUID, dom, end, true
		}
	}
	return "", "", "", "", false
}

func parseWorkBuddySummary(body []byte) []store.QuotaItem {
	var raw struct {
		Data *struct {
			Packages []struct {
				CycleTotalCapacity  any `json:"CycleTotalCapacity"`
				CycleRemainCapacity any `json:"CycleRemainCapacity"`
			} `json:"Packages"`
		} `json:"data"`
		Packages []struct {
			CycleTotalCapacity  any `json:"CycleTotalCapacity"`
			CycleRemainCapacity any `json:"CycleRemainCapacity"`
		} `json:"Packages"`
	}
	if json.Unmarshal(body, &raw) != nil {
		return nil
	}
	pkgs := raw.Packages
	if len(pkgs) == 0 && raw.Data != nil {
		pkgs = raw.Data.Packages
	}
	if len(pkgs) == 0 {
		return nil
	}
	var totalRemain float64
	var anyFound bool
	for _, pkg := range pkgs {
		rem, rok := parseFlexibleFloat(pkg.CycleRemainCapacity)
		if !rok {
			continue
		}
		if rem < 0 {
			rem = 0
		}
		totalRemain += rem
		anyFound = true
	}
	if !anyFound {
		return nil
	}
	return []store.QuotaItem{{
		Kind:   store.QuotaKindPoints,
		Amount: totalRemain,
	}}
}

// MARK: - ZCode (Strictly enc:v1 Non-Keychain Credentials, Read-Only Quota Endpoints)

type ZCodeProber struct {
	ZCodeBaseOverride string
	ZAIAPIOverride    string
	BigModelOverride  string
}

func (p *ZCodeProber) ID() string     { return "zcode" }
func (p *ZCodeProber) Name() string   { return "zCode" }
func (p *ZCodeProber) Symbol() string { return "terminal" }

func (p *ZCodeProber) Probe(ctx context.Context, env Env) store.LocalSubSnapshot {
	apiKey, zcodeJWT, site, ok := loadZCodeV1Auth(env)
	if !ok {
		return absentSnapshot(p)
	}

	var quotas []store.QuotaItem
	if apiKey != "" {
		root := "https://api.z.ai"
		if site == "bigmodel" {
			root = "https://bigmodel.cn"
			if p.BigModelOverride != "" {
				root = p.BigModelOverride
			}
		} else if p.ZAIAPIOverride != "" {
			root = p.ZAIAPIOverride
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(root, "/")+"/api/monitor/usage/quota/limit", nil)
		if err == nil {
			req.Header.Set("Authorization", apiKey)
			req.Header.Set("Accept", "application/json")
			if status, body, err := doJSONRequest(ctx, env.httpClient(), req); err == nil && status >= 200 && status < 300 {
				quotas = append(quotas, parseZhipuQuotaLimit(body)...)
			}
		}
	}

	if len(quotas) == 0 && zcodeJWT != "" {
		root := "https://zcode.z.ai"
		if p.ZCodeBaseOverride != "" {
			root = p.ZCodeBaseOverride
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(root, "/")+"/api/v1/zcode-plan/billing/balance?app_version=4.0.0", nil)
		if err == nil {
			req.Header.Set("Authorization", "Bearer "+zcodeJWT)
			req.Header.Set("Accept", "application/json")
			if status, body, err := doJSONRequest(ctx, env.httpClient(), req); err == nil && status >= 200 && status < 300 {
				quotas = append(quotas, parseZCodeStartPlanBalance(body, env.now())...)
			}
		}
	}

	if len(quotas) == 0 {
		return absentSnapshot(p)
	}
	return store.LocalSubSnapshot{
		ID:            p.ID(),
		Name:          p.Name(),
		Symbol:        p.Symbol(),
		Status:        "available",
		Quotas:        sortQuotasCanonical(quotas),
		LastCheckedAt: env.now().UTC().Format(time.RFC3339),
	}
}

func loadZCodeV1Auth(env Env) (apiKey, jwtTok, site string, ok bool) {
	home := env.home()
	if home == "" {
		return "", "", "", false
	}
	settingDir := filepath.Join(home, ".zcode", "v2")
	dataRoot := home
	if rawSetting, err := os.ReadFile(filepath.Join(settingDir, "setting.json")); err == nil {
		var s struct {
			DataBaseDir string `json:"dataBaseDir"`
		}
		if json.Unmarshal(rawSetting, &s) == nil && filepath.IsAbs(strings.TrimSpace(s.DataBaseDir)) {
			dataRoot = strings.TrimSpace(s.DataBaseDir)
		}
	}

	credPath := filepath.Join(dataRoot, ".zcode", "v2", "credentials.json")
	raw, err := os.ReadFile(credPath)
	if err != nil {
		return "", "", "", false
	}
	var creds map[string]string
	if json.Unmarshal(raw, &creds) != nil || len(creds) == 0 {
		return "", "", "", false
	}

	key := zcodeV1FallbackKey(env, home)
	decryptValue := func(v string) (string, bool) {
		v = strings.TrimSpace(v)
		if v == "" {
			return "", false
		}
		// Strictly skip enc:v2:os: (macOS Keychain-locked)!
		if strings.HasPrefix(v, "enc:v2:") {
			return "", false
		}
		if !strings.HasPrefix(v, "enc:v1:") {
			return v, true
		}
		return decryptZCodeV1(strings.TrimPrefix(v, "enc:v1:"), key)
	}

	if activeRaw, exists := creds["oauth:active_provider"]; exists {
		if dec, ok := decryptValue(activeRaw); ok && strings.Contains(strings.ToLower(dec), "bigmodel") {
			site = "bigmodel"
		}
	}
	if jwtRaw, exists := creds["zcodejwttoken"]; exists {
		if dec, ok := decryptValue(jwtRaw); ok && dec != "" {
			jwtTok = dec
		}
	}
	for k, v := range creds {
		if !strings.HasPrefix(k, "project-key-location:") {
			continue
		}
		if dec, ok := decryptValue(v); ok && dec != "" {
			var loc struct {
				APIKey string `json:"apiKey"`
				Key    string `json:"key"`
			}
			if json.Unmarshal([]byte(dec), &loc) == nil {
				if loc.APIKey != "" {
					apiKey = loc.APIKey
				} else if loc.Key != "" {
					apiKey = loc.Key
				}
			} else if !strings.HasPrefix(dec, "{") {
				apiKey = dec
			}
			if strings.Contains(strings.ToLower(k), "bigmodel") {
				site = "bigmodel"
			}
			if apiKey != "" {
				break
			}
		}
	}

	if apiKey == "" && jwtTok == "" {
		return "", "", "", false
	}
	return apiKey, jwtTok, site, true
}

func zcodeV1FallbackKey(env Env, home string) []byte {
	seed := strings.TrimSpace(env.getenv("ZCODE_CREDENTIAL_SECRET"))
	if seed == "" {
		username := ""
		if u, err := user.Current(); err == nil {
			username = u.Username
		}
		if idx := strings.LastIndex(username, `\`); idx >= 0 {
			username = username[idx+1:]
		}
		seed = "zcode-credential-fallback:darwin:" + home + ":" + username
	}
	sum := sha256.Sum256([]byte(seed))
	return sum[:]
}

func decryptZCodeV1(encoded string, key []byte) (string, bool) {
	parts := strings.Split(encoded, ".")
	if len(parts) != 3 {
		return "", false
	}
	decodePart := func(s string) ([]byte, error) {
		if b, err := base64.RawURLEncoding.DecodeString(s); err == nil {
			return b, nil
		}
		if b, err := base64.StdEncoding.DecodeString(s); err == nil {
			return b, nil
		}
		return base64.RawStdEncoding.DecodeString(s)
	}
	iv, err1 := decodePart(parts[0])
	tag, err2 := decodePart(parts[1])
	ct, err3 := decodePart(parts[2])
	if err1 != nil || err2 != nil || err3 != nil {
		return "", false
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return "", false
	}
	gcm, err := cipher.NewGCMWithNonceSize(block, len(iv))
	if err != nil {
		return "", false
	}
	combined := make([]byte, 0, len(ct)+len(tag))
	combined = append(combined, ct...)
	combined = append(combined, tag...)
	plain, err := gcm.Open(nil, iv, combined, nil)
	if err != nil {
		return "", false
	}
	return strings.TrimSpace(string(plain)), true
}

func parseZhipuQuotaLimit(body []byte) []store.QuotaItem {
	var raw struct {
		Data *struct {
			Limits []zhipuLimitItem `json:"limits"`
		} `json:"data"`
		Limits []zhipuLimitItem `json:"limits"`
	}
	if json.Unmarshal(body, &raw) != nil {
		return nil
	}
	limits := raw.Limits
	if len(limits) == 0 && raw.Data != nil {
		limits = raw.Data.Limits
	}
	var out []store.QuotaItem
	seen := make(map[string]bool)
	for _, x := range limits {
		if strings.EqualFold(x.Type, "TIME_LIMIT") {
			continue
		}
		if x.Usage != nil && *x.Usage == 0 {
			continue
		}
		var usedPct float64
		var hasPct bool
		if x.Usage != nil && *x.Usage > 0 && x.Remaining != nil {
			usedPct = 100.0 * (*x.Usage - *x.Remaining) / *x.Usage
			hasPct = true
		} else if x.Percentage != nil {
			usedPct = *x.Percentage
			hasPct = true
		} else if x.Usage != nil && *x.Usage > 0 && x.CurrentValue != nil {
			usedPct = 100.0 * (*x.CurrentValue) / *x.Usage
			hasPct = true
		}
		if !hasPct {
			continue
		}
		win := zhipuWindowName(x.Unit, x.Number)
		if seen[win] {
			continue
		}
		seen[win] = true
		out = append(out, store.QuotaItem{
			Kind:    store.QuotaKindPercent,
			Window:  win,
			Amount:  clampPercent(100.0 - usedPct),
			ResetAt: parseFlexibleTimeISO(x.NextResetTime),
		})
	}
	return out
}

type zhipuLimitItem struct {
	Type          string   `json:"type"`
	Unit          int      `json:"unit"`
	Number        int      `json:"number"`
	Percentage    *float64 `json:"percentage"`
	Usage         *float64 `json:"usage"`
	Remaining     *float64 `json:"remaining"`
	CurrentValue  *float64 `json:"currentValue"`
	NextResetTime any      `json:"nextResetTime"`
}

func zhipuWindowName(unit, number int) string {
	// Zhipu unit codes: 1=day, 2=month, 3=hour, 5=minute, 6=week
	var spanSec int64
	if number <= 0 {
		number = 1
	}
	switch unit {
	case 3:
		spanSec = int64(number) * 3600
	case 1:
		spanSec = int64(number) * 24 * 3600
	case 6:
		spanSec = int64(number) * 7 * 24 * 3600
	case 2:
		spanSec = int64(number) * 30 * 24 * 3600
	default:
		return "fiveHour"
	}
	return windowFromSpanSeconds(spanSec)
}

func parseZCodeStartPlanBalance(body []byte, now time.Time) []store.QuotaItem {
	var raw struct {
		Balances []struct {
			Remaining any `json:"remaining"`
			ExpiresAt any `json:"expires_at"`
		} `json:"balances"`
	}
	if json.Unmarshal(body, &raw) != nil || len(raw.Balances) == 0 {
		return nil
	}
	nowSec := now.Unix()
	var total float64
	var anyLive bool
	for _, b := range raw.Balances {
		if exp, ok := parseFlexibleFloat(b.ExpiresAt); ok && exp > 0 {
			expSec := int64(exp)
			if exp > 1_000_000_000_000 {
				expSec /= 1000
			}
			if expSec <= nowSec {
				continue
			}
		}
		if rem, ok := parseFlexibleFloat(b.Remaining); ok && rem >= 0 {
			total += rem
			anyLive = true
		}
	}
	if !anyLive || total <= 0 {
		return nil
	}
	return []store.QuotaItem{{
		Kind:   store.QuotaKindPoints,
		Amount: total,
	}}
}

func firstNonEmptyString(m map[string]any, keys ...string) string {
	for _, k := range keys {
		if v, ok := m[k].(string); ok {
			if s := strings.TrimSpace(v); s != "" {
				return s
			}
		}
	}
	return ""
}
