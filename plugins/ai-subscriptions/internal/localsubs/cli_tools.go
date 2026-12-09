package localsubs

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/codex"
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
	raw, err := os.ReadFile(path)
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
	type win struct {
		Utilization *float64 `json:"utilization"`
		ResetsAt    string   `json:"resets_at"`
	}
	var raw struct {
		FiveHour *win `json:"five_hour"`
		SevenDay *win `json:"seven_day"`
	}
	if json.Unmarshal(body, &raw) != nil {
		return nil
	}
	var out []store.QuotaItem
	if raw.FiveHour != nil && raw.FiveHour.Utilization != nil {
		out = append(out, store.QuotaItem{
			Kind:    store.QuotaKindPercent,
			Window:  "fiveHour",
			Amount:  clampPercent(100.0 - *raw.FiveHour.Utilization),
			ResetAt: parseFlexibleTimeISO(raw.FiveHour.ResetsAt),
		})
	}
	if raw.SevenDay != nil && raw.SevenDay.Utilization != nil {
		out = append(out, store.QuotaItem{
			Kind:    store.QuotaKindPercent,
			Window:  "sevenDay",
			Amount:  clampPercent(100.0 - *raw.SevenDay.Utilization),
			ResetAt: parseFlexibleTimeISO(raw.SevenDay.ResetsAt),
		})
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
		raw, err := os.ReadFile(p)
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

func parseKimiUsages(body []byte) []store.QuotaItem {
	type detail struct {
		Limit     any    `json:"limit"`
		Used      any    `json:"used"`
		Remaining any    `json:"remaining"`
		ResetTime string `json:"resetTime"`
	}
	var raw struct {
		Usage  *detail `json:"usage"`
		Limits []struct {
			Window *struct {
				Duration int64  `json:"duration"`
				TimeUnit string `json:"timeUnit"`
			} `json:"window"`
			Detail *detail `json:"detail"`
		} `json:"limits"`
	}
	if json.Unmarshal(body, &raw) != nil {
		return nil
	}
	calcRem := func(d *detail) (float64, bool) {
		if d == nil {
			return 0, false
		}
		lim, lok := parseFlexibleFloat(d.Limit)
		if !lok || lim <= 0 {
			return 0, false
		}
		if rem, rok := parseFlexibleFloat(d.Remaining); rok {
			return clampPercent(rem / lim * 100.0), true
		}
		if used, uok := parseFlexibleFloat(d.Used); uok {
			return clampPercent((lim - used) / lim * 100.0), true
		}
		return 0, false
	}

	var out []store.QuotaItem
	seen := make(map[string]bool)
	for _, l := range raw.Limits {
		rem, ok := calcRem(l.Detail)
		if !ok {
			continue
		}
		win := "fiveHour"
		if l.Window != nil && l.Window.Duration > 0 {
			unit := strings.ToUpper(l.Window.TimeUnit)
			switch {
			case strings.Contains(unit, "MINUTE"):
				win = windowFromSpanSeconds(l.Window.Duration * 60)
			case strings.Contains(unit, "HOUR"):
				win = windowFromSpanSeconds(l.Window.Duration * 3600)
			case strings.Contains(unit, "DAY"):
				win = windowFromSpanSeconds(l.Window.Duration * 24 * 3600)
			}
		}
		if seen[win] {
			continue
		}
		seen[win] = true
		out = append(out, store.QuotaItem{
			Kind:    store.QuotaKindPercent,
			Window:  win,
			Amount:  rem,
			ResetAt: parseFlexibleTimeISO(l.Detail.ResetTime),
		})
	}
	if rem, ok := calcRem(raw.Usage); ok && !seen["sevenDay"] {
		out = append(out, store.QuotaItem{
			Kind:    store.QuotaKindPercent,
			Window:  "sevenDay",
			Amount:  rem,
			ResetAt: parseFlexibleTimeISO(raw.Usage.ResetTime),
		})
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
		raw, err := os.ReadFile(filepath.Join(home, ".config", "github-copilot", name))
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

func parseCopilotUserQuota(body []byte) []store.QuotaItem {
	type snap struct {
		Unlimited        bool     `json:"unlimited"`
		PercentRemaining *float64 `json:"percent_remaining"`
	}
	var raw struct {
		QuotaResetDateUTC string `json:"quota_reset_date_utc"`
		QuotaResetDate    string `json:"quota_reset_date"`
		QuotaSnapshots    *struct {
			PremiumInteractions *snap `json:"premium_interactions"`
			Chat                *snap `json:"chat"`
		} `json:"quota_snapshots"`
	}
	if json.Unmarshal(body, &raw) != nil || raw.QuotaSnapshots == nil {
		return nil
	}
	reset := parseFlexibleTimeISO(raw.QuotaResetDateUTC)
	if reset == "" {
		reset = parseFlexibleTimeISO(raw.QuotaResetDate)
	}
	for _, cand := range []*snap{raw.QuotaSnapshots.PremiumInteractions, raw.QuotaSnapshots.Chat} {
		if cand == nil || cand.Unlimited || cand.PercentRemaining == nil {
			continue
		}
		return []store.QuotaItem{{
			Kind:    store.QuotaKindPercent,
			Window:  "monthly",
			Amount:  clampPercent(*cand.PercentRemaining),
			ResetAt: reset,
		}}
	}
	return nil
}

// ProbeCodexAuthJSON provides a strictly read-only fallback for Codex CLI users who do not have
// ChatGPT.app installed, reading ~/.codex/auth.json (access_token only, NEVER calls refresh_token)
// and issuing read-only GET https://chatgpt.com/backend-api/wham/usage.
// Free-tier accounts are detected from local JWT claims or live plan_type and return ok=false with planType="free".
func ProbeCodexAuthJSON(ctx context.Context, env Env, endpointOverride string) (fiveH, sevenD *float64, fiveReset, sevenReset, planType string, ok bool) {
	home := env.home()
	if home == "" {
		return nil, nil, "", "", "", false
	}
	raw, err := os.ReadFile(filepath.Join(home, ".codex", "auth.json"))
	if err != nil {
		return nil, nil, "", "", "", false
	}
	var auth struct {
		Tokens *struct {
			AccessToken string `json:"access_token"`
			IDToken     string `json:"id_token"`
			AccountID   string `json:"account_id"`
		} `json:"tokens"`
	}
	if json.Unmarshal(raw, &auth) != nil || auth.Tokens == nil || strings.TrimSpace(auth.Tokens.AccessToken) == "" {
		return nil, nil, "", "", "", false
	}

	jwtPlan := extractCodexJWTPlanType(auth.Tokens.AccessToken)
	if jwtPlan == "" {
		jwtPlan = extractCodexJWTPlanType(auth.Tokens.IDToken)
	}
	if codex.IsFreePlan(jwtPlan) {
		return nil, nil, "", "", jwtPlan, false
	}

	endpoint := "https://chatgpt.com/backend-api/wham/usage"
	if endpointOverride != "" {
		endpoint = endpointOverride
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil {
		return nil, nil, "", "", jwtPlan, false
	}
	req.Header.Set("Authorization", "Bearer "+strings.TrimSpace(auth.Tokens.AccessToken))
	req.Header.Set("Accept", "application/json")
	if acct := strings.TrimSpace(auth.Tokens.AccountID); acct != "" {
		req.Header.Set("ChatGPT-Account-Id", acct)
	}

	status, body, err := doJSONRequest(ctx, env.httpClient(), req)
	if err != nil || status < 200 || status >= 300 {
		return nil, nil, "", "", jwtPlan, false
	}
	type win struct {
		UsedPercent        *float64 `json:"used_percent"`
		LimitWindowSeconds int64    `json:"limit_window_seconds"`
		ResetAt            any      `json:"reset_at"`
	}
	var usage struct {
		PlanType  string `json:"plan_type"`
		RateLimit *struct {
			Primary   *win `json:"primary_window"`
			Secondary *win `json:"secondary_window"`
		} `json:"rate_limit"`
	}
	if json.Unmarshal(body, &usage) != nil {
		return nil, nil, "", "", jwtPlan, false
	}
	resolvedPlan := codex.NormalizePlanType(usage.PlanType)
	if resolvedPlan == "" {
		resolvedPlan = jwtPlan
	}
	if codex.IsFreePlan(resolvedPlan) {
		return nil, nil, "", "", resolvedPlan, false
	}
	if usage.RateLimit == nil {
		return nil, nil, "", "", resolvedPlan, false
	}
	assign := func(w *win) {
		if w == nil || w.UsedPercent == nil {
			return
		}
		rem := clampPercent(100.0 - *w.UsedPercent)
		reset := parseFlexibleTimeISO(w.ResetAt)
		if w.LimitWindowSeconds > 0 && w.LimitWindowSeconds <= 6*3600 {
			fiveH = &rem
			fiveReset = reset
		} else {
			sevenD = &rem
			sevenReset = reset
		}
	}
	assign(usage.RateLimit.Primary)
	assign(usage.RateLimit.Secondary)
	if fiveH == nil && sevenD == nil {
		return nil, nil, "", "", resolvedPlan, false
	}
	return fiveH, sevenD, fiveReset, sevenReset, resolvedPlan, true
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
