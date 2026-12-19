package localsubs

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
	"os"
	"os/user"
	"path/filepath"
	"sort"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/reading"
	"aibro.plugins/ai-subscriptions/internal/store"
)

// MARK: - Droid / Factory (Strictly Non-Keychain, Read-Only GET /api/billing/limits)

type DroidProber struct {
	BaseURLOverride string
}

func (p *DroidProber) ID() string     { return store.FactoryLocalID }
func (p *DroidProber) Name() string   { return "Factory" }
func (p *DroidProber) Symbol() string { return "cpu" }

func (p *DroidProber) Probe(ctx context.Context, env Env) store.LocalSubSnapshot {
	token, orgID, baseURL, ok := loadDroidNonKeychainAuth(env)
	if !ok {
		return absentSnapshot(p)
	}
	if p.BaseURLOverride != "" {
		baseURL = p.BaseURLOverride
	}
	client := FactoryClient{Client: env.httpClient(), base: baseURL, org: orgID, Now: env.now}
	quotas, status := client.Limits(ctx, token, "")
	if status != "available" {
		return absentSnapshot(p)
	}
	snap := store.LocalSubSnapshot{ID: p.ID(), Name: p.Name(), Symbol: p.Symbol(), Status: status,
		Quotas: quotas, LastCheckedAt: env.now().UTC().Format(time.RFC3339)}
	// Older local setups can read limits even when identity cannot be confirmed.
	// They remain a clearly labelled local source and never match a saved account.
	if identity, status := client.Identify(ctx, token, ""); status == "available" {
		snap.FactoryIdentity = &identity
	}
	return snap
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
		raw, err := readLocalConfig(path)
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
		org := firstNonEmptyString(doc, "active_organization_id", "activeOrganizationId", "organizationId", "org_id")
		who, _ := doc["whoami"].(map[string]any)
		region := firstNonEmptyString(who, "inferenceRegion")
		if region == "" {
			region = firstNonEmptyString(doc, "inferenceRegion", "region", "dataRegion")
		}
		if strings.EqualFold(region, "eu") {
			baseURL = "https://api.eu.factory.ai"
		}
		return tok, org, baseURL, true
	}
	return "", "", "", false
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
		raw, err := readLocalConfig(authPath)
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
	cfg, _ := localUsageObject(body)["config"].(map[string]any)
	used, ok := reading.Percent(cfg["creditUsagePercent"])
	if !ok {
		return nil
	}
	period, _ := cfg["currentPeriod"].(map[string]any)
	kind := strings.TrimPrefix(strings.ToUpper(firstNonEmptyString(period, "type")), "USAGE_PERIOD_TYPE_")
	w := map[string]string{"DAILY": "daily", "WEEKLY": "sevenDay", "MONTHLY": "monthly"}[kind]
	var reset string
	if w == "" {
		w = "overall"
	} else {
		reset = reading.Timestamp(period["end"])
	}
	return []store.QuotaItem{{Kind: store.QuotaKindPercent, Window: w, Amount: 100 - used, ResetAt: reset}}
}

// MARK: - WorkBuddy (Read-Only Plain .info / Plugin OAuth -> /billing/meter/get-user-resource-summary)

type WorkBuddyProber struct {
	EndpointOverride string
}

func (p *WorkBuddyProber) ID() string     { return "workbuddy" }
func (p *WorkBuddyProber) Name() string   { return "WorkBuddy" }
func (p *WorkBuddyProber) Symbol() string { return "person.crop.circle.badge.checkmark" }

type workBuddyAuthCandidate struct {
	token        string
	uid          string
	domain       string
	endpoint     string
	enterpriseID string
}

func (p *WorkBuddyProber) Probe(ctx context.Context, env Env) store.LocalSubSnapshot {
	candidates := loadWorkBuddyAuthCandidates(env)
	if len(candidates) == 0 {
		return absentSnapshot(p)
	}
	for _, cand := range candidates {
		endpoint := cand.endpoint
		if p.EndpointOverride != "" {
			endpoint = p.EndpointOverride
		}
		quotas := p.fetchSummary(ctx, env, endpoint, cand)
		if len(quotas) == 0 && cand.enterpriseID != "" {
			quotas = p.fetchEnterpriseUsage(ctx, env, endpoint, cand)
		}
		if len(quotas) > 0 {
			return store.LocalSubSnapshot{
				ID:            p.ID(),
				Name:          p.Name(),
				Symbol:        p.Symbol(),
				Status:        "available",
				Quotas:        sortQuotasCanonical(quotas),
				LastCheckedAt: env.now().UTC().Format(time.RFC3339),
			}
		}
	}
	return absentSnapshot(p)
}

func (p *WorkBuddyProber) applyHeaders(req *http.Request, cand workBuddyAuthCandidate) {
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	req.Header.Set("User-Agent", "WorkBuddy/1.0")
	req.Header.Set("Authorization", "Bearer "+cand.token)
	if cand.uid != "" {
		req.Header.Set("X-User-Id", cand.uid)
	}
	if cand.domain != "" {
		req.Header.Set("X-Domain", cand.domain)
	}
	req.Header.Set("X-Product", "SaaS")
	req.Header.Set("X-IDE-Type", "WorkBuddy")
	if cand.enterpriseID != "" {
		req.Header.Set("X-Enterprise-Id", cand.enterpriseID)
		req.Header.Set("X-Tenant-Id", cand.enterpriseID)
	}
}

func (p *WorkBuddyProber) fetchSummary(ctx context.Context, env Env, endpoint string, cand workBuddyAuthCandidate) []store.QuotaItem {
	req, err := http.NewRequestWithContext(
		ctx,
		http.MethodPost,
		strings.TrimRight(endpoint, "/")+"/billing/meter/get-user-resource-summary",
		bytes.NewReader([]byte("{}")),
	)
	if err != nil {
		return nil
	}
	p.applyHeaders(req, cand)
	status, body, err := doJSONRequest(ctx, env.httpClient(), req)
	if err != nil || status < 200 || status >= 300 {
		return nil
	}
	return workBuddySummaryAt(body, env.now())
}

func (p *WorkBuddyProber) fetchEnterpriseUsage(ctx context.Context, env Env, endpoint string, cand workBuddyAuthCandidate) []store.QuotaItem {
	req, err := http.NewRequestWithContext(
		ctx,
		http.MethodPost,
		strings.TrimRight(endpoint, "/")+"/billing/meter/get-enterprise-user-usage",
		bytes.NewReader([]byte("{}")),
	)
	if err != nil {
		return nil
	}
	p.applyHeaders(req, cand)
	status, body, err := doJSONRequest(ctx, env.httpClient(), req)
	if err != nil || status < 200 || status >= 300 {
		return nil
	}
	return parseWorkBuddyEnterpriseUsage(body)
}

func workBuddyEndpointForDomain(dom, fallback string) string {
	lower := strings.ToLower(strings.TrimSpace(dom))
	switch {
	case strings.Contains(lower, "workbuddy.ai"):
		return "https://www.workbuddy.ai"
	case strings.Contains(lower, "workbuddy.cn"):
		return "https://www.workbuddy.cn"
	case strings.Contains(lower, "tencent.com") || strings.Contains(lower, "codebuddy.cn"):
		return "https://copilot.tencent.com"
	default:
		return fallback
	}
}

func parseWorkBuddyInfoFile(path, defaultDom, defaultEnd string, nowMs int64) (workBuddyAuthCandidate, bool) {
	raw, err := readLocalConfig(path)
	if err != nil || len(raw) > 256*1024 {
		return workBuddyAuthCandidate{}, false
	}
	var obj any
	if json.Unmarshal(raw, &obj) != nil {
		return workBuddyAuthCandidate{}, false
	}
	// Some local_storage entries are JSON-encoded JSON strings.
	if s, isStr := obj.(string); isStr {
		if json.Unmarshal([]byte(s), &obj) != nil {
			return workBuddyAuthCandidate{}, false
		}
	}
	m, isMap := obj.(map[string]any)
	if !isMap {
		return workBuddyAuthCandidate{}, false
	}
	authMap, hasAuth := m["auth"].(map[string]any)
	if !hasAuth {
		return workBuddyAuthCandidate{}, false
	}
	// Strictly skip Keychain/safeStorage-sealed tokens ($wbEncrypted).
	rawTok, isStr := authMap["accessToken"].(string)
	if !isStr || strings.TrimSpace(rawTok) == "" {
		return workBuddyAuthCandidate{}, false
	}
	if isExpiredTimestamp(authMap["expiresAt"], nowMs) {
		return workBuddyAuthCandidate{}, false
	}
	dom := firstNonEmptyString(authMap, "domain")
	if dom == "" {
		dom = defaultDom
	}
	end := workBuddyEndpointForDomain(dom, defaultEnd)
	var acctUID, enterpriseID string
	if acct, ok := m["account"].(map[string]any); ok {
		acctUID = firstNonEmptyString(acct, "uid", "userId")
		enterpriseID = firstNonEmptyString(acct, "enterpriseId", "enterpriseID")
	}
	if enterpriseID == "" {
		enterpriseID = firstNonEmptyString(authMap, "enterpriseId", "enterpriseID")
	}
	return workBuddyAuthCandidate{
		token:        strings.TrimSpace(rawTok),
		uid:          acctUID,
		domain:       dom,
		endpoint:     end,
		enterpriseID: enterpriseID,
	}, true
}

func loadWorkBuddyAuthCandidates(env Env) []workBuddyAuthCandidate {
	home := env.home()
	if home == "" {
		return nil
	}
	nowMs := env.now().UnixMilli()
	var out []workBuddyAuthCandidate
	seen := make(map[string]bool)
	appendCandidate := func(c workBuddyAuthCandidate) {
		if c.token == "" || seen[c.token] {
			return
		}
		seen[c.token] = true
		out = append(out, c)
	}

	dirs := []struct {
		path       string
		defaultDom string
		defaultEnd string
	}{
		{filepath.Join(home, ".workbuddy", "local_storage"), "www.workbuddy.cn", "https://www.workbuddy.cn"},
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
			if cand, ok := parseWorkBuddyInfoFile(filepath.Join(dir.path, e.Name()), dir.defaultDom, dir.defaultEnd, nowMs); ok {
				appendCandidate(cand)
			}
		}
	}

	// Also check WorkBuddy Desktop's auth info file (non-sealed plaintext only; $wbEncrypted is skipped).
	desktopInfo := filepath.Join(home, "Library", "Application Support", "CodeBuddyExtension", "Data", "Public", "auth", "workbuddy-desktop.info")
	if cand, ok := parseWorkBuddyInfoFile(desktopInfo, "www.workbuddy.cn", "https://www.workbuddy.cn", nowMs); ok {
		appendCandidate(cand)
	}

	// Read-only fallback: shared OAuth plugin auth files (Magpie / OpenCode).
	pluginAuthFiles := []string{
		filepath.Join(home, ".config", "magpie", "plugin-auth.json"),
		filepath.Join(home, ".local", "share", "opencode", "auth.json"),
	}
	pluginKeys := []string{"workbuddy", "workbuddy-cn", "workbuddy-ai"}
	for _, path := range pluginAuthFiles {
		raw, err := readLocalConfig(path)
		if err != nil || len(raw) > 512*1024 {
			continue
		}
		var doc map[string]any
		if json.Unmarshal(raw, &doc) != nil {
			continue
		}
		for _, k := range pluginKeys {
			entry, ok := doc[k].(map[string]any)
			if !ok {
				continue
			}
			tok := firstNonEmptyString(entry, "access", "accessToken", "key")
			if tok == "" {
				continue
			}
			if isExpiredTimestamp(entry["expires"], nowMs) || isExpiredTimestamp(entry["expiresAt"], nowMs) {
				continue
			}
			defaultDom := "www.workbuddy.cn"
			defaultEnd := "https://www.workbuddy.cn"
			if strings.Contains(k, "-ai") {
				defaultDom = "www.workbuddy.ai"
				defaultEnd = "https://www.workbuddy.ai"
			}
			dom := firstNonEmptyString(entry, "domain")
			if dom == "" {
				dom = defaultDom
			}
			uid := firstNonEmptyString(entry, "uid", "userId", "accountId")
			if uid == "" && strings.EqualFold(firstNonEmptyString(entry, "type"), "api") && len(tok) >= 8 {
				uid = "anonymous_" + tok[len(tok)-8:]
			}
			appendCandidate(workBuddyAuthCandidate{
				token:        tok,
				uid:          uid,
				domain:       dom,
				endpoint:     workBuddyEndpointForDomain(dom, defaultEnd),
				enterpriseID: firstNonEmptyString(entry, "enterpriseId", "enterpriseID"),
			})
		}
	}
	return out
}

func isExpiredTimestamp(v any, nowMs int64) bool {
	exp, ok := parseFlexibleFloat(v)
	if !ok || exp <= 0 {
		return false
	}
	expMs := int64(exp)
	if exp < 1_000_000_000_000 {
		expMs = int64(exp * 1000)
	}
	return expMs <= nowMs
}

func parseWorkBuddySummary(body []byte) []store.QuotaItem {
	return workBuddySummaryAt(body, time.Now())
}

func workBuddyPackageActive(p map[string]any, now time.Time) bool {
	for _, key := range []string{"DeductionEndTime", "ExpiredTime", "CycleEndTime"} {
		if end, ok := reading.Time(p[key]); ok {
			return end.After(now)
		}
		if raw, ok := p[key].(string); ok {
			if end, err := time.ParseInLocation("2006-01-02 15:04:05", strings.TrimSpace(raw), time.FixedZone("UTC+8", 8*3600)); err == nil {
				return end.After(now)
			}
		}
	}
	return true
}

func workBuddySummaryAt(body []byte, now time.Time) []store.QuotaItem {
	root := localUsageObject(body)
	// Packages and CreditGroups can be two views of the same allowance.
	// Aggregated groups are used only if package counters are unavailable.
	for _, key := range []string{"Packages", "CreditGroups"} {
		rows, _ := root[key].([]any)
		var total float64
		var valid, expired bool
		for _, r := range rows {
			row, ok := r.(map[string]any)
			if !ok {
				continue
			}
			if !workBuddyPackageActive(row, now) {
				expired = true
				continue
			}
			if row["CycleRemainCapacity"] != nil && row["CycleRemainCapacity"] != "" {
				if rem, ok := reading.Number(row["CycleRemainCapacity"]); ok && rem >= 0 {
					total += rem
					valid = true
				}
				continue
			}
			amount, ok := reading.Number(row["CycleTotalCapacity"])
			used, hasUsed := reading.Number(row["CycleUsedCapacity"])
			if ok && amount > 0 && hasUsed && used >= 0 {
				total += max(0, amount-used)
				valid = true
			}
		}
		if valid {
			return []store.QuotaItem{{Kind: store.QuotaKindPoints, Amount: total}}
		}
		if expired {
			return nil
		}
	}
	return nil
}

// /get-enterprise-user-usage is the allocation of this user. Never read the
// organization total or add this fallback to the personal package summary.
func parseWorkBuddyEnterpriseUsage(body []byte) []store.QuotaItem {
	raw := localUsageObject(body)
	limit, ok := reading.Number(raw["limitNum"])
	used, hasUsed := reading.Number(raw["credit"])
	if !ok || limit <= 0 || !hasUsed || used < 0 {
		return nil
	}
	return []store.QuotaItem{{Kind: store.QuotaKindPoints, Amount: max(0, limit-used), Scope: "seat"}}
}

// MARK: - ZCode (Read-Only enc:v1 / enc:v2:env / enc:v2:os Keychain / Plugin OAuth Credentials)

type ZCodeProber struct {
	ZCodeBaseOverride string
	ZAIAPIOverride    string
	BigModelOverride  string
}

func (p *ZCodeProber) ID() string     { return "zcode" }
func (p *ZCodeProber) Name() string   { return "ZCode" }
func (p *ZCodeProber) Symbol() string { return "terminal" }

type zcodeAuth struct {
	apiKey    string
	jwtTok    string
	site      string
	deviceMid string
}

func (p *ZCodeProber) Probe(ctx context.Context, env Env) store.LocalSubSnapshot {
	auth, ok := loadZCodeAuth(env)
	if !ok {
		return absentSnapshot(p)
	}

	var quotas []store.QuotaItem
	if auth.apiKey != "" {
		root := "https://api.z.ai"
		if auth.site == "bigmodel" {
			root = "https://bigmodel.cn"
			if p.BigModelOverride != "" {
				root = p.BigModelOverride
			}
		} else if p.ZAIAPIOverride != "" {
			root = p.ZAIAPIOverride
		}
		quotas = append(quotas, fetchZhipuQuotaLimit(ctx, env, root, auth.apiKey)...)
		if len(quotas) == 0 && !strings.HasPrefix(strings.ToLower(auth.apiKey), "bearer ") {
			quotas = append(quotas, fetchZhipuQuotaLimit(ctx, env, root, "Bearer "+auth.apiKey)...)
		}
	}

	if len(quotas) == 0 && auth.jwtTok != "" {
		root := "https://zcode.z.ai"
		if p.ZCodeBaseOverride != "" {
			root = p.ZCodeBaseOverride
		}
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(root, "/")+"/api/v1/zcode-plan/billing/balance?app_version=4.2.0", nil)
		if err == nil {
			req.Header.Set("Authorization", "Bearer "+auth.jwtTok)
			req.Header.Set("Accept", "application/json")
			req.Header.Set("User-Agent", "ZCode/4.2.0")
			req.Header.Set("X-ZCode-App-Version", "4.2.0")
			if auth.deviceMid != "" {
				req.Header.Set("X-Device-Mid", auth.deviceMid)
			}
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

func fetchZhipuQuotaLimit(ctx context.Context, env Env, root, authHeader string) []store.QuotaItem {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(root, "/")+"/api/monitor/usage/quota/limit", nil)
	if err != nil {
		return nil
	}
	req.Header.Set("Authorization", authHeader)
	req.Header.Set("Accept", "application/json")
	status, body, err := doJSONRequest(ctx, env.httpClient(), req)
	if err != nil || status < 200 || status >= 300 {
		return nil
	}
	return parseZhipuQuotaLimit(body)
}

func resolveZCodeDataRoot(home string) (dataRoot string, site string) {
	dataRoot = home
	settingDir := filepath.Join(home, ".zcode", "v2")
	if rawSetting, err := readLocalConfig(filepath.Join(settingDir, "setting.json")); err == nil {
		var s struct {
			DataBaseDir          string `json:"dataBaseDir"`
			ProviderFamilyDomain string `json:"providerFamilyDomain"`
		}
		if json.Unmarshal(rawSetting, &s) == nil {
			if filepath.IsAbs(strings.TrimSpace(s.DataBaseDir)) {
				dataRoot = strings.TrimSpace(s.DataBaseDir)
			}
			if strings.Contains(strings.ToLower(s.ProviderFamilyDomain), "bigmodel") {
				site = "bigmodel"
			}
		}
	}
	return dataRoot, site
}

// ResolveZCodeOSCredentialsPath inspects zCode's local credentials.json in strictly read-only mode
// (zero Keychain access, zero network) and reports its path and whether any value uses `enc:v2:os:`.
func ResolveZCodeOSCredentialsPath(env Env) (string, bool) {
	home := env.home()
	if home == "" {
		return "", false
	}
	dataRoot, _ := resolveZCodeDataRoot(home)
	credPath := filepath.Join(dataRoot, ".zcode", "v2", "credentials.json")
	raw, err := readLocalConfig(credPath)
	if err != nil || len(raw) > 512*1024 {
		return "", false
	}
	var creds map[string]string
	if json.Unmarshal(raw, &creds) != nil || len(creds) == 0 {
		return "", false
	}
	for _, v := range creds {
		if strings.HasPrefix(strings.TrimSpace(v), "enc:v2:os:") {
			return credPath, true
		}
	}
	return credPath, false
}

func loadZCodeAuth(env Env) (zcodeAuth, bool) {
	home := env.home()
	if home == "" {
		return zcodeAuth{}, false
	}
	dataRoot, site := resolveZCodeDataRoot(home)

	var apiKey, jwtTok string
	credPath := filepath.Join(dataRoot, ".zcode", "v2", "credentials.json")
	if raw, err := readLocalConfig(credPath); err == nil {
		var creds map[string]string
		if json.Unmarshal(raw, &creds) == nil && len(creds) > 0 {
			v1Key := zcodeV1FallbackKey(env, home)
			var osKey []byte
			var osKeyTried bool
			getOSKey := func() ([]byte, bool) {
				if osKeyTried {
					return osKey, len(osKey) == 32
				}
				osKeyTried = true
				if env.ZCodeKeyProvider == nil {
					return nil, false
				}
				k, err := env.ZCodeKeyProvider(credPath)
				if err != nil || len(k) != 32 {
					return nil, false
				}
				osKey = k
				return osKey, true
			}

			decryptValue := func(v string) (string, bool) {
				v = strings.TrimSpace(v)
				if v == "" {
					return "", false
				}
				if strings.HasPrefix(v, "enc:v2:") {
					return decryptZCodeV2(v, env, getOSKey)
				}
				if !strings.HasPrefix(v, "enc:v1:") {
					return v, true
				}
				return decryptZCodeV1(strings.TrimPrefix(v, "enc:v1:"), v1Key)
			}

			if activeRaw, exists := creds["oauth:active_provider"]; exists {
				if dec, ok := decryptValue(activeRaw); ok {
					if strings.Contains(strings.ToLower(dec), "bigmodel") {
						site = "bigmodel"
					} else if strings.Contains(strings.ToLower(dec), "zai") {
						site = "zai"
					}
				}
			}
			if jwtRaw, exists := creds["zcodejwttoken"]; exists {
				if dec, ok := decryptValue(jwtRaw); ok && dec != "" {
					jwtTok = dec
				}
			}

			// Deterministic key traversal for project-key-location:* entries.
			locKeys := make([]string, 0)
			for k := range creds {
				if strings.HasPrefix(k, "project-key-location:") {
					locKeys = append(locKeys, k)
				}
			}
			sort.Strings(locKeys)
			var fallbackAPIKey, fallbackSite string
			for _, k := range locKeys {
				dec, ok := decryptValue(creds[k])
				if !ok || dec == "" {
					continue
				}
				extracted := extractZCodeLocationAPIKey(dec)
				if extracted == "" {
					continue
				}
				keySite := ""
				if strings.Contains(strings.ToLower(k), "bigmodel") {
					keySite = "bigmodel"
				} else if strings.Contains(strings.ToLower(k), "zai") {
					keySite = "zai"
				}
				if site != "" && keySite == site {
					apiKey = extracted
					break
				}
				if fallbackAPIKey == "" {
					fallbackAPIKey = extracted
					fallbackSite = keySite
				}
			}
			if apiKey == "" && fallbackAPIKey != "" {
				apiKey = fallbackAPIKey
				if site == "" && fallbackSite != "" {
					site = fallbackSite
				}
			}

			// Fallback: check oauth:<provider>:access_token when project-key-location yielded no API key.
			if apiKey == "" {
				oauthOrder := []struct {
					key  string
					site string
				}{
					{"oauth:zai:access_token", "zai"},
					{"oauth:bigmodel:access_token", "bigmodel"},
				}
				if site == "bigmodel" {
					oauthOrder[0], oauthOrder[1] = oauthOrder[1], oauthOrder[0]
				}
				for _, item := range oauthOrder {
					if encTok, exists := creds[item.key]; exists {
						if dec, ok := decryptValue(encTok); ok && dec != "" {
							apiKey = dec
							if site == "" {
								site = item.site
							}
							break
						}
					}
				}
			}
		}
	}

	// Read-only fallback: shared OAuth plugin auth files (Magpie / OpenCode).
	if jwtTok == "" {
		nowMs := env.now().UnixMilli()
		pluginAuthFiles := []string{
			filepath.Join(home, ".config", "magpie", "plugin-auth.json"),
			filepath.Join(home, ".local", "share", "opencode", "auth.json"),
		}
		for _, path := range pluginAuthFiles {
			raw, err := readLocalConfig(path)
			if err != nil || len(raw) > 512*1024 {
				continue
			}
			var doc map[string]any
			if json.Unmarshal(raw, &doc) != nil {
				continue
			}
			for _, k := range []string{"zcode", "zcode-cn", "zcode-bigmodel"} {
				entry, ok := doc[k].(map[string]any)
				if !ok {
					continue
				}
				tok := firstNonEmptyString(entry, "access", "accessToken")
				if tok == "" {
					continue
				}
				if isExpiredTimestamp(entry["expires"], nowMs) || isExpiredTimestamp(entry["expiresAt"], nowMs) {
					continue
				}
				jwtTok = tok
				break
			}
			if jwtTok != "" {
				break
			}
		}
	}

	if apiKey == "" && jwtTok == "" {
		return zcodeAuth{}, false
	}
	return zcodeAuth{
		apiKey:    apiKey,
		jwtTok:    jwtTok,
		site:      site,
		deviceMid: loadZCodeDeviceMid(env, dataRoot),
	}, true
}

func extractZCodeLocationAPIKey(dec string) string {
	var loc struct {
		APIKey string `json:"apiKey"`
		Key    string `json:"key"`
	}
	if json.Unmarshal([]byte(dec), &loc) == nil {
		if strings.TrimSpace(loc.APIKey) != "" {
			return strings.TrimSpace(loc.APIKey)
		}
		if strings.TrimSpace(loc.Key) != "" {
			return strings.TrimSpace(loc.Key)
		}
		return ""
	}
	trimmed := strings.TrimSpace(dec)
	if !strings.HasPrefix(trimmed, "{") && !strings.HasPrefix(trimmed, "[") {
		return trimmed
	}
	return ""
}

func decryptZCodeV2(v string, env Env, getOSKey func() ([]byte, bool)) (string, bool) {
	// Format: enc:v2:<source>:<24-hex-fingerprint>:<iv>.<tag>.<ct>
	rest := strings.TrimPrefix(v, "enc:v2:")
	parts := strings.SplitN(rest, ":", 3)
	if len(parts) != 3 {
		return "", false
	}
	source, fp, payload := parts[0], strings.TrimSpace(parts[1]), strings.TrimSpace(parts[2])
	if payload == "" {
		return "", false
	}
	var key []byte
	switch source {
	case "os":
		var ok bool
		key, ok = getOSKey()
		if !ok {
			return "", false
		}
	case "env":
		seed := strings.TrimSpace(env.getenv("ZCODE_CREDENTIAL_SECRET"))
		if seed == "" {
			return "", false
		}
		sum := sha256.Sum256([]byte(seed))
		key = sum[:]
	default:
		return "", false
	}
	if !zcodeKeyFingerprintMatches(key, fp) {
		return "", false
	}
	return decryptZCodeV1(payload, key)
}

func zcodeKeyFingerprintMatches(key []byte, expectedFP string) bool {
	if expectedFP == "" {
		return true
	}
	sum := sha256.Sum256(key)
	actual := hex.EncodeToString(sum[:])
	if len(expectedFP) > len(actual) {
		return false
	}
	return strings.EqualFold(actual[:len(expectedFP)], expectedFP)
}

func loadZCodeDeviceMid(env Env, dataRoot string) string {
	for _, jsonPath := range []string{
		filepath.Join(dataRoot, ".zcode", "v2", "telemetry-state.json"),
		filepath.Join(dataRoot, ".zcode", "v2", "onboarding-record.json"),
	} {
		raw, err := readLocalConfig(jsonPath)
		if err != nil || len(raw) > 64*1024 {
			continue
		}
		var doc map[string]any
		if json.Unmarshal(raw, &doc) == nil {
			if mid := firstNonEmptyString(doc, "deviceMid", "device_mid"); mid != "" {
				return mid
			}
		}
	}
	if home := env.home(); home != "" {
		if raw, err := readLocalConfig(filepath.Join(home, ".config", "magpie", "zcode-device-mid")); err == nil && len(raw) <= 256 {
			if mid := strings.TrimSpace(string(raw)); mid != "" {
				return mid
			}
		}
	}
	return ""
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
	rows, _ := localUsageObject(body)["limits"].([]any)
	seen := map[string]bool{}
	var out []store.QuotaItem
	for _, raw := range rows {
		x, ok := raw.(map[string]any)
		if !ok {
			continue
		}
		switch strings.ToUpper(firstNonEmptyString(x, "type")) {
		case "", "TOKENS_LIMIT", "CREDIT_LIMIT":
		default:
			continue // Includes the separate MCP TIME_LIMIT.
		}
		win := zhipuWindowName(x["unit"], x["number"])
		if win == "" || seen[win] {
			continue
		}
		var left float64
		if x["usage"] != nil {
			if limit, ok := reading.Number(x["usage"]); !ok || limit <= 0 {
				continue
			}
		}
		if x["usage"] != nil && (x["remaining"] != nil || x["currentValue"] != nil) {
			left, ok = reading.Remaining(x["usage"], x["currentValue"], x["remaining"])
			if !ok {
				continue
			}
		} else if used, ok := reading.Percent(x["percentage"]); ok {
			left = 100 - used
		} else {
			continue
		}
		seen[win] = true
		out = append(out, store.QuotaItem{Kind: store.QuotaKindPercent, Window: win, Amount: left, ResetAt: reading.Reset(x, "nextResetTime", "next_reset_time")})
	}
	return out
}

// The monitor endpoint uses minutes, hours, days, months and weeks. A team
// five-hour limit may omit number. No other unknown unit implies five hours.
func zhipuWindowName(unit, number any) string {
	u, ok := reading.Number(unit)
	if !ok {
		return ""
	}
	n, valid := reading.Number(number)
	if number == nil {
		n = 1
		if u == 3 {
			n = 5
		}
	} else if !valid || n <= 0 || n > 44640 || n != float64(int64(n)) {
		return ""
	}
	multiplier := map[float64]int64{1: 60, 3: 3600, 4: 86400, 5: 2592000, 6: 604800}[u]
	return reading.Window(int64(n) * multiplier)
}

func zcodePeriodActive(row map[string]any, now time.Time) bool {
	if status := strings.ToLower(firstNonEmptyString(row, "status")); status != "" && status != "active" {
		return false
	}
	if start, ok := reading.Time(row["starts_at"]); ok && start.After(now) {
		return false
	}
	for _, key := range []string{"ends_at", "expires_at"} {
		if end, ok := reading.Time(row[key]); ok && !end.After(now) {
			return false
		}
	}
	return true
}

func zcodePlanMatches(balance, plan map[string]any) bool {
	for _, key := range []string{"user_plan_id", "plan_id"} {
		a, b := balance[key], plan[key]
		if a == nil || b == nil || a == "" || b == "" {
			continue
		}
		switch a.(type) {
		case string, float64:
			return a == b
		default:
			return false
		}
	}
	return false
}

func parseZCodeStartPlanBalance(body []byte, now time.Time) []store.QuotaItem {
	raw := localUsageObject(body)
	if server, ok := reading.Time(raw["server_time"]); ok {
		now = server
	}
	plans, _ := raw["plans"].([]any)
	balances, _ := raw["balances"].([]any)
	var total float64
	for _, r := range balances {
		b, ok := r.(map[string]any)
		if !ok || !zcodePeriodActive(b, now) {
			continue
		}
		if len(plans) > 0 {
			active := false
			for _, item := range plans {
				p, _ := item.(map[string]any)
				if zcodePlanMatches(b, p) && zcodePeriodActive(p, now) {
					active = true
					break
				}
			}
			if !active {
				continue
			}
		}
		var left float64
		valid := false
		for _, key := range []string{"remaining_units", "remaining", "balance"} {
			if b[key] != nil {
				left, valid = reading.Number(b[key])
				break
			}
		}
		if !valid && b["remaining_units"] == nil {
			n, nok := reading.Number(b["total_units"])
			u, uok := reading.Number(b["used_units"])
			if nok && uok && n > 0 && u >= 0 {
				left, valid = n-u, true
			}
		}
		if valid && left > 0 {
			total += left
		}
	}
	if total <= 0 {
		return nil
	}
	return []store.QuotaItem{{Kind: store.QuotaKindPoints, Amount: total}}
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
