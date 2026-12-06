package localsubs

import (
	"bytes"
	"context"
	"crypto/md5"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

const minimaxSignSecret = "I*7Cf%WZ#S&%1RlZJ&C2"

type minimaxSite struct {
	region        string
	lang          string
	agent         string
	agentFallback string
	platform      string
}

var minimaxSites = map[string]minimaxSite{
	"cn": {
		region:        "cn",
		lang:          "zh",
		agent:         "https://agent.minimaxi.com",
		agentFallback: "https://agent.minimax.cn",
		platform:      "https://www.minimaxi.com",
	},
	"global": {
		region:   "global",
		lang:     "en",
		agent:    "https://agent.minimax.io",
		platform: "https://platform.minimax.io",
	},
}

// MiniMaxProber reads MiniMax Code's local file-backed OAuth accessToken (NEVER touches refreshToken)
// and queries read-only M Plan / Token Plan windows and active credit batches.
type MiniMaxProber struct {
	// Optional test overrides.
	CNSiteOverride     *minimaxSite
	GlobalSiteOverride *minimaxSite
}

func (p *MiniMaxProber) ID() string     { return "minimax-code" }
func (p *MiniMaxProber) Name() string   { return "MiniMax Code" }
func (p *MiniMaxProber) Symbol() string { return "sparkles" }

func (p *MiniMaxProber) Probe(ctx context.Context, env Env) store.LocalSubSnapshot {
	tok, region, ok := loadMiniMaxLocalAccessToken(env)
	if !ok {
		return absentSnapshot(p)
	}
	site := minimaxSites[region]
	if region == "global" && p.GlobalSiteOverride != nil {
		site = *p.GlobalSiteOverride
	} else if region != "global" && p.CNSiteOverride != nil {
		site = *p.CNSiteOverride
	}

	client := env.httpClient()
	now := env.now()

	userID, err := fetchMiniMaxUserID(ctx, client, site, tok, now)
	if err != nil {
		return absentSnapshot(p)
	}

	groupID, hasPlan, planTier, fallbackCredits := fetchMiniMaxMembership(ctx, client, site, tok, userID, now)

	var quotas []store.QuotaItem
	if hasPlan {
		if planQuotas := fetchMiniMaxPlanRemains(ctx, client, site, tok, groupID); len(planQuotas) > 0 {
			quotas = append(quotas, planQuotas...)
		}
	}

	if activeCredits, ok := fetchMiniMaxActiveCredits(ctx, client, site, tok, userID, now); ok && activeCredits > 0 {
		quotas = append(quotas, store.QuotaItem{
			Kind:   store.QuotaKindPoints,
			Amount: activeCredits,
		})
	} else if fallbackCredits > 0 {
		quotas = append(quotas, store.QuotaItem{
			Kind:   store.QuotaKindPoints,
			Amount: fallbackCredits,
		})
	}

	if len(quotas) == 0 {
		return absentSnapshot(p)
	}

	return store.LocalSubSnapshot{
		ID:            p.ID(),
		Name:          p.Name(),
		Symbol:        p.Symbol(),
		Status:        "available",
		Plan:          planTier,
		Quotas:        sortQuotasCanonical(quotas),
		LastCheckedAt: now.UTC().Format(time.RFC3339),
	}
}

func loadMiniMaxLocalAccessToken(env Env) (token string, region string, ok bool) {
	home := env.home()
	var roots []string
	for _, k := range []string{"MINIMAX_DATA_DIR", "MAVIS_DATA_DIR", "MCODE_HOME"} {
		if v := strings.TrimSpace(env.getenv(k)); v != "" {
			roots = append(roots, v)
		}
	}
	if home != "" {
		roots = append(roots,
			filepath.Join(home, ".minimax"),
			filepath.Join(home, ".mavis"),
			filepath.Join(home, ".minimax-code"),
		)
	}

	nowMs := env.now().UnixMilli()
	type candidate struct {
		token     string
		region    string
		expiresMs int64
	}
	var best *candidate

	for _, root := range roots {
		for _, reg := range []string{"cn", "global"} {
			authPath := filepath.Join(root, "auth", "prod", reg, "mcode-public", "auth.json")
			raw, err := os.ReadFile(authPath)
			if err != nil {
				continue
			}
			var doc struct {
				Records map[string]struct {
					AccessToken string `json:"accessToken"`
					ExpiresAtMs int64  `json:"expiresAtMs"`
				} `json:"records"`
			}
			if json.Unmarshal(raw, &doc) != nil {
				continue
			}
			for _, rec := range doc.Records {
				t := strings.TrimSpace(rec.AccessToken)
				if t == "" {
					continue
				}
				// Strictly read-only: NEVER use or refresh an expired access token!
				if rec.ExpiresAtMs > 0 && rec.ExpiresAtMs <= nowMs {
					continue
				}
				if best == nil || rec.ExpiresAtMs > best.expiresMs {
					best = &candidate{token: t, region: reg, expiresMs: rec.ExpiresAtMs}
				}
			}
		}
	}
	if best == nil {
		return "", "", false
	}
	return best.token, best.region, true
}

func minimaxSignedCall(
	ctx context.Context,
	client *http.Client,
	site minimaxSite,
	path string,
	token string,
	userID string,
	bodyObj any,
	extraQuery map[string]string,
	now time.Time,
) (map[string]any, error) {
	origins := []string{site.agent}
	if site.agentFallback != "" && site.agentFallback != site.agent {
		origins = append(origins, site.agentFallback)
	}

	var lastErr error
	for _, origin := range origins {
		res, retryable, err := minimaxSignedCallOnce(ctx, client, site, origin, path, token, userID, bodyObj, extraQuery, now)
		if err == nil {
			return res, nil
		}
		lastErr = err
		if !retryable {
			return nil, err
		}
	}
	return nil, lastErr
}

func minimaxSignedCallOnce(
	ctx context.Context,
	client *http.Client,
	site minimaxSite,
	origin string,
	path string,
	token string,
	userID string,
	bodyObj any,
	extraQuery map[string]string,
	now time.Time,
) (map[string]any, bool, error) {
	nowMs := now.UnixMilli()
	ts := nowMs / 1000
	_, tzOffset := now.Zone()
	uid := strings.TrimSpace(userID)
	if uid == "" {
		uid = "0"
	}

	q := url.Values{}
	q.Set("device_platform", "mcode")
	q.Set("biz_id", "3")
	q.Set("app_id", "3001")
	q.Set("version_code", "22201")
	for k, v := range extraQuery {
		q.Set(k, v)
	}
	q.Set("unix", strconv.FormatInt(nowMs, 10))
	q.Set("timezone_offset", strconv.Itoa(tzOffset))
	q.Set("sys_language", site.lang)
	q.Set("lang", site.lang)
	q.Set("device_id", "0")
	q.Set("os_name", "darwin")
	q.Set("browser_name", "mcode")
	q.Set("user_id", uid)
	q.Set("client", "mcode")

	at := path + "?" + q.Encode()
	var payloadBytes []byte
	payloadStr := "{}"
	method := http.MethodGet
	if bodyObj != nil {
		method = http.MethodPost
		var err error
		payloadBytes, err = json.Marshal(bodyObj)
		if err != nil {
			return nil, false, err
		}
		payloadStr = string(payloadBytes)
	}

	encodedAt := url.QueryEscape(at)
	yy := md5Hex(encodedAt + "_" + payloadStr + md5Hex(strconv.FormatInt(nowMs, 10)) + "ooui")
	sigInput := strconv.FormatInt(ts, 10) + minimaxSignSecret
	if bodyObj != nil {
		sigInput += payloadStr
	}
	sig := md5Hex(sigInput)

	var bodyReader *bytes.Reader
	if payloadBytes != nil {
		bodyReader = bytes.NewReader(payloadBytes)
	}
	var req *http.Request
	var err error
	if bodyReader != nil {
		req, err = http.NewRequestWithContext(ctx, method, strings.TrimRight(origin, "/")+at, bodyReader)
	} else {
		req, err = http.NewRequestWithContext(ctx, method, strings.TrimRight(origin, "/")+at, nil)
	}
	if err != nil {
		return nil, false, err
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("User-Agent", "MiniMaxCode")
	req.Header.Set("Authorization", "Bearer "+token)
	req.Header.Set("yy", yy)
	req.Header.Set("x-timestamp", strconv.FormatInt(ts, 10))
	req.Header.Set("x-signature", sig)

	status, body, err := doJSONRequest(ctx, client, req)
	if err != nil {
		return nil, true, err
	}
	if status < 200 || status >= 300 {
		return nil, false, fmt.Errorf("minimax http %d", status)
	}
	var env map[string]any
	if err := json.Unmarshal(body, &env); err != nil {
		return nil, false, err
	}
	if si, ok := env["statusInfo"].(map[string]any); ok {
		if code, ok := parseFlexibleFloat(si["code"]); ok && code != 0 {
			return nil, false, fmt.Errorf("minimax status %v", code)
		}
	}
	if br, ok := env["base_resp"].(map[string]any); ok {
		if code, ok := parseFlexibleFloat(br["status_code"]); ok && code != 0 {
			return nil, false, fmt.Errorf("minimax base_resp %v", code)
		}
	}
	return env, false, nil
}

func md5Hex(s string) string {
	sum := md5.Sum([]byte(s))
	return hex.EncodeToString(sum[:])
}

func fetchMiniMaxUserID(ctx context.Context, client *http.Client, site minimaxSite, token string, now time.Time) (string, error) {
	env, err := minimaxSignedCall(ctx, client, site, "/v1/api/user/info", token, "0", nil, nil, now)
	if err != nil {
		return "", err
	}
	extract := func(m map[string]any) string {
		if m == nil {
			return ""
		}
		for _, k := range []string{"realUserID", "real_user_id"} {
			if v, ok := m[k]; ok && v != nil {
				s := strings.TrimSpace(fmt.Sprintf("%v", v))
				if s != "" && s != "<nil>" {
					return s
				}
			}
		}
		return ""
	}
	if data, ok := env["data"].(map[string]any); ok {
		for _, subKey := range []string{"userInfo", "user_info"} {
			if sub, ok := data[subKey].(map[string]any); ok {
				if id := extract(sub); id != "" {
					return id, nil
				}
			}
		}
	}
	for _, subKey := range []string{"userInfo", "user_info"} {
		if sub, ok := env[subKey].(map[string]any); ok {
			if id := extract(sub); id != "" {
				return id, nil
			}
		}
	}
	return "", fmt.Errorf("minimax: user id missing")
}

func fetchMiniMaxMembership(
	ctx context.Context,
	client *http.Client,
	site minimaxSite,
	token string,
	userID string,
	now time.Time,
) (groupID string, hasPlan bool, planTier string, fallbackCredits float64) {
	readWorkspace := func(m map[string]any) {
		if m == nil {
			return
		}
		if g, ok := m["op_group_id"].(string); ok && strings.TrimSpace(g) != "" {
			groupID = strings.TrimSpace(g)
		}
		if hp, ok := m["has_token_plan"].(bool); ok {
			hasPlan = hp
		}
		if t, ok := m["token_plan_tier"].(string); ok && strings.TrimSpace(t) != "" {
			planTier = strings.TrimSpace(t)
		}
		if sum, ok := m["op_credit_summary"].(map[string]any); ok {
			if v, ok := parseFlexibleFloat(sum["total_remaining_amount"]); ok && v > 0 {
				fallbackCredits = v
			}
		}
		if fallbackCredits == 0 {
			if v, ok := parseFlexibleFloat(m["opcredit_balance"]); ok && v > 0 {
				fallbackCredits = v
			}
		}
	}

	env, err := minimaxSignedCall(ctx, client, site, "/matrix/api/v1/user/get_user_extra_info", token, userID, map[string]any{}, nil, now)
	if err == nil {
		var workspaces []any
		if list, ok := env["workspaces"].([]any); ok {
			workspaces = list
		} else if data, ok := env["data"].(map[string]any); ok {
			if list, ok := data["workspaces"].([]any); ok {
				workspaces = list
			}
		}
		for _, rawW := range workspaces {
			w, ok := rawW.(map[string]any)
			if !ok {
				continue
			}
			wt, ok := parseFlexibleFloat(w["workspace_type"])
			if !ok || int(wt) != 0 {
				continue
			}
			readWorkspace(w)
			break
		}
		return
	}

	if mem, err2 := minimaxSignedCall(ctx, client, site, "/matrix/api/v1/commerce/get_membership_info", token, userID, map[string]any{}, nil, now); err2 == nil {
		readWorkspace(mem)
		if data, ok := mem["data"].(map[string]any); ok {
			readWorkspace(data)
		}
	}
	return
}

func fetchMiniMaxPlanRemains(
	ctx context.Context,
	client *http.Client,
	site minimaxSite,
	token string,
	groupID string,
) []store.QuotaItem {
	endpoints := []string{
		strings.TrimRight(site.platform, "/") + "/backend/account/token_plan/remains_percent",
		strings.TrimRight(site.platform, "/") + "/v1/api/openplatform/coding_plan/remains",
	}
	for _, endpoint := range endpoints {
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
		if err != nil {
			continue
		}
		req.Header.Set("Accept", "application/json")
		req.Header.Set("Authorization", "Bearer "+token)
		if groupID != "" {
			req.Header.Set("X-Group-Id", groupID)
		}
		status, body, err := doJSONRequest(ctx, client, req)
		if err != nil || status < 200 || status >= 300 {
			continue
		}
		if items := parseMiniMaxPlanRemains(body); len(items) > 0 {
			return items
		}
	}
	return nil
}

func parseMiniMaxPlanRemains(body []byte) []store.QuotaItem {
	var raw struct {
		BaseResp *struct {
			StatusCode int `json:"status_code"`
		} `json:"base_resp"`
		ModelRemains []struct {
			ModelName             string `json:"model_name"`
			IntervalRemainPct     any    `json:"current_interval_remaining_percent"`
			IntervalUsedPct       any    `json:"current_interval_used_percent"`
			IntervalTotalPct      any    `json:"current_interval_total_percent"`
			IntervalStatus        any    `json:"current_interval_status"`
			StartTime             any    `json:"start_time"`
			EndTime               any    `json:"end_time"`
			WeeklyRemainPct       any    `json:"current_weekly_remaining_percent"`
			WeeklyUsedPct         any    `json:"current_weekly_used_percent"`
			WeeklyTotalPct        any    `json:"current_weekly_total_percent"`
			WeeklyStatus          any    `json:"current_weekly_status"`
			WeeklyStartTime       any    `json:"weekly_start_time"`
			WeeklyEndTime         any    `json:"weekly_end_time"`
		} `json:"model_remains"`
	}
	if json.Unmarshal(body, &raw) != nil || len(raw.ModelRemains) == 0 {
		return nil
	}
	if raw.BaseResp != nil && raw.BaseResp.StatusCode != 0 {
		return nil
	}

	seenWindow := make(map[string]bool)
	var out []store.QuotaItem
	for _, entry := range raw.ModelRemains {
		// Prioritize general / text coding plan buckets (avoid duplicate video/audio aside rows).
		nameLower := strings.ToLower(strings.TrimSpace(entry.ModelName))
		if nameLower != "" && nameLower != "general" && !strings.Contains(nameLower, "minimax") && !strings.Contains(nameLower, "text") && len(raw.ModelRemains) > 1 {
			continue
		}

		// 1. Short interval window (usually 5H)
		if st, _ := parseFlexibleFloat(entry.IntervalStatus); int(st) != 3 {
			if rem, ok := computeRemainingPercent(entry.IntervalRemainPct, entry.IntervalUsedPct, entry.IntervalTotalPct, int(st) == 2); ok {
				win := "fiveHour"
				startF, sok := parseFlexibleFloat(entry.StartTime)
				endF, eok := parseFlexibleFloat(entry.EndTime)
				if sok && eok && endF > startF {
					diff := int64(endF - startF)
					if endF > 1_000_000_000_000 {
						diff /= 1000
					}
					win = windowFromSpanSeconds(diff)
				}
				if !seenWindow[win] {
					seenWindow[win] = true
					out = append(out, store.QuotaItem{
						Kind:    store.QuotaKindPercent,
						Window:  win,
						Amount:  clampPercent(rem),
						ResetAt: parseFlexibleTimeISO(entry.EndTime),
					})
				}
			}
		}

		// 2. Weekly window
		if st, _ := parseFlexibleFloat(entry.WeeklyStatus); int(st) != 3 {
			if rem, ok := computeRemainingPercent(entry.WeeklyRemainPct, entry.WeeklyUsedPct, entry.WeeklyTotalPct, int(st) == 2); ok {
				if !seenWindow["sevenDay"] {
					seenWindow["sevenDay"] = true
					out = append(out, store.QuotaItem{
						Kind:    store.QuotaKindPercent,
						Window:  "sevenDay",
						Amount:  clampPercent(rem),
						ResetAt: parseFlexibleTimeISO(entry.WeeklyEndTime),
					})
				}
			}
		}
	}
	return out
}

func computeRemainingPercent(remainRaw, usedRaw, totalRaw any, exhausted bool) (float64, bool) {
	if exhausted {
		return 0, true
	}
	if rem, ok := parseFlexibleFloat(remainRaw); ok {
		return clampPercent(rem), true
	}
	if used, ok := parseFlexibleFloat(usedRaw); ok {
		total := 100.0
		if t, tok := parseFlexibleFloat(totalRaw); tok && t > 0 {
			total = t
		}
		return clampPercent(100.0 - (used/total)*100.0), true
	}
	return 0, false
}

func fetchMiniMaxActiveCredits(
	ctx context.Context,
	client *http.Client,
	site minimaxSite,
	token string,
	userID string,
	now time.Time,
) (float64, bool) {
	nowMs := now.UnixMilli()
	var totalRem float64
	var anyLive bool

	for page := 1; page <= 10; page++ {
		env, err := minimaxSignedCall(
			ctx,
			client,
			site,
			"/minimax-cloud/api/v1/credit/details",
			token,
			userID,
			nil,
			map[string]string{
				"page_number":     strconv.Itoa(page),
				"page_size":       "20",
				"include_expired": "false",
			},
			now,
		)
		if err != nil {
			return 0, false
		}
		container := env
		if data, ok := env["data"].(map[string]any); ok {
			container = data
		}
		details, ok := container["details"].([]any)
		if !ok {
			return 0, false
		}
		for _, itemRaw := range details {
			item, ok := itemRaw.(map[string]any)
			if !ok {
				continue
			}
			ct, ok := parseFlexibleFloat(item["credit_type"])
			if !ok || (int(ct) != 1 && int(ct) != 2) {
				continue
			}
			exp, _ := parseFlexibleFloat(item["expire_at_ms"])
			if exp > 0 && int64(exp) <= nowMs {
				continue
			}
			granted, gok := parseFlexibleFloat(item["granted_amount"])
			rem, rok := parseFlexibleFloat(item["remaining_amount"])
			if !gok || !rok || granted <= 0 {
				continue
			}
			if rem < 0 {
				rem = 0
			}
			if rem > granted {
				rem = granted
			}
			totalRem += rem
			anyLive = true
		}
		totalCount, _ := parseFlexibleFloat(container["total_count"])
		if len(details) < 20 || (totalCount > 0 && float64(page*20) >= totalCount) {
			break
		}
	}
	return totalRem, anyLive
}
