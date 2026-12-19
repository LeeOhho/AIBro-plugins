package localsubs

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"path/filepath"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/codex"
	"aibro.plugins/ai-subscriptions/internal/reading"
	"aibro.plugins/ai-subscriptions/internal/store"
)

// MARK: - Claude Code (Strictly Non-Keychain ~/.claude/.credentials.json -> Read-Only GET /api/oauth/usage)

type ClaudeProber struct {
	EndpointOverride string
}

func (p *ClaudeProber) ID() string     { return "claude-code" }
func (p *ClaudeProber) Name() string   { return "Claude Code" }
func (p *ClaudeProber) Symbol() string { return "sparkles.rectangle.stack" }

func (p *ClaudeProber) Probe(ctx context.Context, env Env) store.LocalSubSnapshot {
	tok, ok := loadClaudeCredentials(env)
	if !ok {
		return absentSnapshot(p)
	}
	endpoint := "https://api.anthropic.com/api/oauth/usage"
	if p.EndpointOverride != "" {
		endpoint = p.EndpointOverride
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return absentSnapshot(p)
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("anthropic-beta", "oauth-2025-04-20")
	req.Header.Set("Accept", "application/json")

	status, body, err := doJSONRequest(ctx, env.httpClient(), req)
	if err != nil || status < 200 || status >= 300 {
		return absentSnapshot(p)
	}
	quotas := parseClaudeOAuthUsage(body)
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

func loadClaudeCredentials(env Env) (string, bool) {
	home := env.home()
	if home == "" {
		return "", false
	}
	path := filepath.Join(home, ".claude", ".credentials.json")
	raw, err := readLocalConfig(path)
	if err != nil {
		return "", false
	}
	var doc struct {
		ClaudeAiOauth *struct {
			AccessToken string `json:"accessToken"`
			ExpiresAt   int64  `json:"expiresAt"`
		} `json:"claudeAiOauth"`
	}
	if json.Unmarshal(raw, &doc) != nil || doc.ClaudeAiOauth == nil {
		return "", false
	}
	tok := strings.TrimSpace(doc.ClaudeAiOauth.AccessToken)
	if tok == "" {
		return "", false
	}
	if doc.ClaudeAiOauth.ExpiresAt > 0 {
		exp := time.UnixMilli(doc.ClaudeAiOauth.ExpiresAt)
		if doc.ClaudeAiOauth.ExpiresAt < 1_000_000_000_000 {
			exp = time.Unix(doc.ClaudeAiOauth.ExpiresAt, 0)
		}
		if !exp.After(env.now()) {
			return "", false
		}
	}
	return tok, true
}

func parseClaudeOAuthUsage(body []byte) []store.QuotaItem {
	raw := localUsageObject(body)
	var out []store.QuotaItem
	for _, w := range []struct{ key, window, scope string }{
		{"five_hour", "fiveHour", ""}, {"seven_day", "sevenDay", ""},
		{"seven_day_opus", "sevenDay", "opus"}, {"seven_day_sonnet", "sevenDay", "sonnet"},
		{"seven_day_overage_included", "sevenDay", "fable"},
	} {
		row, _ := raw[w.key].(map[string]any)
		if used, ok := reading.Percent(row["utilization"]); ok {
			out = append(out, store.QuotaItem{Kind: store.QuotaKindPercent, Window: w.window, Scope: w.scope, Amount: 100 - used, ResetAt: reading.Timestamp(row["resets_at"])})
		}
	}
	return out
}

// MARK: - Kimi Code (Strictly Non-Keychain ~/.kimi/credentials.json -> Read-Only GET /coding/v1/usages)

type KimiProber struct {
	EndpointOverride string
}

func (p *KimiProber) ID() string     { return "kimi-code" }
func (p *KimiProber) Name() string   { return "Kimi Code" }
func (p *KimiProber) Symbol() string { return "moon.stars" }

func (p *KimiProber) Probe(ctx context.Context, env Env) store.LocalSubSnapshot {
	tok, ok := loadKimiCredentials(env)
	if !ok {
		return absentSnapshot(p)
	}
	endpoint := "https://api.kimi.com/coding/v1/usages"
	if p.EndpointOverride != "" {
		endpoint = p.EndpointOverride
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return absentSnapshot(p)
	}
	req.Header.Set("Authorization", "Bearer "+tok)
	req.Header.Set("Accept", "application/json")

	status, body, err := doJSONRequest(ctx, env.httpClient(), req)
	if err != nil || status < 200 || status >= 300 {
		return absentSnapshot(p)
	}
	quotas := parseKimiUsages(body)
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

func loadKimiCredentials(env Env) (string, bool) {
	home := env.home()
	var paths []string
	if kh := strings.TrimSpace(env.getenv("KIMI_CODE_HOME")); kh != "" {
		paths = append(paths, filepath.Join(kh, "credentials.json"))
	}
	if home != "" {
		paths = append(paths,
			filepath.Join(home, ".kimi-code", "credentials.json"),
			filepath.Join(home, ".kimi", "credentials.json"),
		)
	}
	now := env.now()
	for _, p := range paths {
		raw, err := readLocalConfig(p)
		if err != nil {
			continue
		}
		var doc map[string]any
		if json.Unmarshal(raw, &doc) != nil {
			continue
		}
		tok := firstNonEmptyString(doc, "access_token", "accessToken", "api_key", "apiKey")
		if tok == "" {
			continue
		}
		if expISO := parseFlexibleTimeISO(doc["expires_at"]); expISO != "" {
			if t, err := time.Parse(time.RFC3339, expISO); err == nil && !t.After(now) {
				continue
			}
		}
		return tok, true
	}
	return "", false
}

func kimiWindow(w map[string]any) string {
	n, ok := reading.Number(w["duration"])
	if !ok || n <= 0 || n > 31*86400 || n != float64(int64(n)) {
		return ""
	}
	unit := strings.ToUpper(firstNonEmptyString(w, "timeUnit", "time_unit"))
	unit = strings.TrimSuffix(strings.TrimPrefix(unit, "TIME_UNIT_"), "S")
	multipliers := map[string]int64{"SECOND": 1, "MINUTE": 60, "HOUR": 3600, "DAY": 86400, "WEEK": 604800, "MONTH": 2592000}
	return reading.Window(int64(n) * multipliers[unit])
}

func parseKimiUsages(body []byte) []store.QuotaItem {
	raw := localUsageObject(body)
	byPeriod := map[string]store.QuotaItem{}
	add := func(w string, row map[string]any, ratio bool) {
		if w == "" || byPeriod[w].Kind != "" {
			return
		}
		var amount float64
		if ratio {
			v := row["used_ratio"]
			if v == nil {
				v = row["usedRatio"]
			}
			used, ok := reading.Number(v)
			if !ok || used < 0 || used > 1 {
				return
			}
			amount = 100 - used*100
		} else {
			n, ok := reading.Remaining(row["limit"], row["used"], row["remaining"])
			if !ok {
				return
			}
			amount = n
		}
		byPeriod[w] = store.QuotaItem{Kind: store.QuotaKindPercent, Window: w, Amount: amount, ResetAt: reading.Reset(row, "resetTime", "resetAt", "reset_time", "reset_at")}
	}
	// New usage shares are per period. A top-level aggregate in this
	// response is not evidence of a weekly Kimi Code entitlement.
	shares, _ := raw["usages"].(map[string]any)
	for _, k := range []struct{ wire, camel, window string }{
		{"limit_5h", "limit5h", "fiveHour"}, {"limit_7d", "limit7d", "sevenDay"},
		{"limit_month_code", "limitMonthCode", "monthly"}, {"limit_month_total", "limitMonthTotal", "monthly"},
	} {
		for _, key := range []string{k.wire, k.camel} {
			if row, ok := shares[key].(map[string]any); ok {
				add(k.window, row, true)
			}
		}
	}
	limits, _ := raw["limits"].([]any)
	for _, item := range limits {
		l, _ := item.(map[string]any)
		window, _ := l["window"].(map[string]any)
		detail, ok := l["detail"].(map[string]any)
		if !ok {
			detail = window
		}
		add(kimiWindow(window), detail, false)
	}
	if usage, ok := raw["usage"].(map[string]any); ok {
		if w, ok := usage["window"].(map[string]any); ok {
			add(kimiWindow(w), usage, false)
		} else if raw["usages"] == nil && byPeriod["sevenDay"].Kind == "" {
			// Legacy unscoped counters are useful, but a plan cannot be inferred
			// solely from the presence of usage. Never label this a weekly limit.
			add("overall", usage, false)
		}
	}
	var out []store.QuotaItem
	for _, w := range []string{"fiveHour", "daily", "sevenDay", "monthly", "overall"} {
		if q, ok := byPeriod[w]; ok {
			out = append(out, q)
		}
	}
	return out
}

// MARK: - GitHub Copilot (Strictly Non-Keychain ~/.config/github-copilot/{apps,hosts}.json)

type CopilotProber struct {
	EndpointOverride string
}

func (p *CopilotProber) ID() string     { return "copilot" }
func (p *CopilotProber) Name() string   { return "GitHub Copilot" }
func (p *CopilotProber) Symbol() string { return "chevron.left.forwardslash.chevron.right" }

func (p *CopilotProber) Probe(ctx context.Context, env Env) store.LocalSubSnapshot {
	tok, ok := loadCopilotOAuthToken(env)
	if !ok {
		return absentSnapshot(p)
	}
	endpoint := "https://api.github.com/copilot_internal/user"
	if p.EndpointOverride != "" {
		endpoint = p.EndpointOverride
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return absentSnapshot(p)
	}
	req.Header.Set("Authorization", "token "+tok)
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Editor-Version", "vscode/1.99.0")

	status, body, err := doJSONRequest(ctx, env.httpClient(), req)
	if err != nil || status < 200 || status >= 300 {
		return absentSnapshot(p)
	}
	quotas := parseCopilotUserQuota(body)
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

func loadCopilotOAuthToken(env Env) (string, bool) {
	home := env.home()
	if home == "" {
		return "", false
	}
	for _, name := range []string{"apps.json", "hosts.json"} {
		raw, err := readLocalConfig(filepath.Join(home, ".config", "github-copilot", name))
		if err != nil {
			continue
		}
		var doc map[string]struct {
			OAuthToken string `json:"oauth_token"`
		}
		if json.Unmarshal(raw, &doc) != nil {
			continue
		}
		for k, v := range doc {
			if strings.Contains(strings.ToLower(k), "github.com") && strings.TrimSpace(v.OAuthToken) != "" {
				return strings.TrimSpace(v.OAuthToken), true
			}
		}
	}
	return "", false
}

func copilotReset(row map[string]any, keys ...string) string {
	for _, k := range keys {
		if ts := reading.Timestamp(row[k]); ts != "" {
			return ts
		}
		if day, ok := row[k].(string); ok {
			if t, err := time.Parse(time.DateOnly, day); err == nil && t.Unix() > 0 {
				return t.UTC().Format(time.RFC3339)
			}
		}
	}
	return ""
}

func parseCopilotUserQuota(body []byte) []store.QuotaItem {
	raw := localUsageObject(body)
	snapshots, _ := raw["quota_snapshots"].(map[string]any)
	plan := strings.ToLower(firstNonEmptyString(raw, "copilot_plan"))
	managed := plan == "enterprise" || plan == "business"
	rootReset := copilotReset(raw, "quota_reset_date_utc", "quota_reset_date", "limited_user_reset_date")
	quota := func(n float64, scope, reset string) []store.QuotaItem {
		if reset == "" {
			reset = rootReset
		}
		return []store.QuotaItem{{Kind: store.QuotaKindPercent, Window: "monthly", Scope: scope, Amount: n, ResetAt: reset}}
	}
	for _, kind := range []string{"premium_interactions", "chat"} {
		row, ok := snapshots[kind].(map[string]any)
		if !ok {
			continue
		}
		scope := "premium"
		credits, known := row["token_based_billing"].(bool)
		if !known {
			credits, _ = raw["token_based_billing"].(bool)
		}
		switch {
		case kind == "chat":
			scope = "chat"
		case managed:
			scope = "shared"
		case credits:
			scope = "credits"
		}
		reset := copilotReset(row, "quota_reset_at")
		if row["unlimited"] == true {
			if kind == "premium_interactions" && managed && row["has_quota"] == false {
				return quota(0, scope, reset)
			}
			continue
		}
		if rawLimit := row["entitlement"]; rawLimit != nil {
			limit, ok := reading.Number(rawLimit)
			if !ok || limit <= 0 {
				continue
			}
			remaining := row["quota_remaining"]
			if remaining == nil {
				remaining = row["remaining"]
			}
			if remaining != nil {
				if n, ok := reading.Remaining(limit, nil, remaining); ok {
					return quota(n, scope, reset)
				}
				continue
			}
		}
		if n, ok := reading.Percent(row["percent_remaining"]); ok {
			return quota(n, scope, reset)
		}
	}
	if snapshots == nil {
		monthly, _ := raw["monthly_quotas"].(map[string]any)
		left, _ := raw["limited_user_quotas"].(map[string]any)
		if n, ok := reading.Remaining(monthly["chat"], nil, left["chat"]); ok {
			return quota(n, "chat", rootReset)
		}
	}
	return nil
}

// ProbeCodexAuthJSON provides a strictly read-only fallback for Codex CLI users who do not have
// ChatGPT.app installed, reading ~/.codex/auth.json (access_token only, NEVER calls refresh_token)
// and issuing read-only GET https://chatgpt.com/backend-api/wham/usage.
// Free-tier accounts are detected from local JWT claims or live plan_type and return nil with planType="free".
func ProbeCodexAuthJSON(ctx context.Context, env Env, endpointOverride string) (*codex.AccountPayload, string) {
	home := env.home()
	if home == "" {
		return nil, ""
	}
	raw, err := readLocalConfig(filepath.Join(home, ".codex", "auth.json"))
	if err != nil {
		return nil, ""
	}
	var auth struct {
		Tokens *struct {
			AccessToken string `json:"access_token"`
			IDToken     string `json:"id_token"`
			AccountID   string `json:"account_id"`
		} `json:"tokens"`
	}
	if json.Unmarshal(raw, &auth) != nil || auth.Tokens == nil || strings.TrimSpace(auth.Tokens.AccessToken) == "" {
		return nil, ""
	}

	jwtPlan := extractCodexJWTPlanType(auth.Tokens.AccessToken)
	if jwtPlan == "" {
		jwtPlan = extractCodexJWTPlanType(auth.Tokens.IDToken)
	}
	if codex.IsFreePlan(jwtPlan) {
		return nil, jwtPlan
	}

	endpoint := "https://chatgpt.com/backend-api/wham/usage"
	if endpointOverride != "" {
		endpoint = endpointOverride
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, jwtPlan
	}
	req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(auth.Tokens.AccessToken))
	req.Header.Set("Accept", "application/json")
	if acct := strings.TrimSpace(auth.Tokens.AccountID); acct != "" {
		req.Header.Set("ChatGPT-Account-Id", acct)
	}

	status, body, err := doJSONRequest(ctx, env.httpClient(), req)
	if err != nil || status < 200 || status >= 300 {
		return nil, jwtPlan
	}
	var usage struct {
		PlanType  string         `json:"plan_type"`
		RateLimit map[string]any `json:"rate_limit"`
	}
	if json.Unmarshal(body, &usage) != nil {
		return nil, jwtPlan
	}
	plan := codex.NormalizePlanType(usage.PlanType)
	if plan == "" {
		plan = jwtPlan
	}
	if codex.IsFreePlan(plan) {
		return nil, plan
	}
	now := env.now()
	limits := map[string]any{"planType": plan}
	for _, slot := range []string{"primary", "secondary"} {
		w, ok := usage.RateLimit[slot+"_window"].(map[string]any)
		if !ok {
			continue
		}
		seconds, ok := reading.Number(w["limit_window_seconds"])
		if !ok || seconds <= 0 || seconds > 31*86400 {
			continue
		}
		reset := reading.Timestamp(w["reset_at"])
		if reset == "" {
			if after, ok := reading.Number(w["reset_after_seconds"]); ok && after > 0 && after <= seconds {
				reset = now.Add(time.Duration(after) * time.Second).UTC().Format(time.RFC3339)
			}
		}
		limits[slot] = map[string]any{"windowDurationMins": seconds / 60, "remainingPercent": w["remaining_percent"], "usedPercent": w["used_percent"], "resetsAt": reset}
	}
	return codex.ProjectQuota(map[string]any{"rateLimits": limits}, "", now), plan
}

func extractCodexJWTPlanType(token string) string {
	parts := strings.Split(strings.TrimSpace(token), ".")
	if len(parts) != 3 || parts[1] == "" {
		return ""
	}
	payload, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return ""
	}
	var claims map[string]any
	if json.Unmarshal(payload, &claims) != nil {
		return ""
	}
	if authClaim, ok := claims["https://api.openai.com/auth"].(map[string]any); ok {
		if p, ok := authClaim["chatgpt_plan_type"].(string); ok {
			return codex.NormalizePlanType(p)
		}
	}
	if p, ok := claims["chatgpt_plan_type"].(string); ok {
		return codex.NormalizePlanType(p)
	}
	return ""
}
