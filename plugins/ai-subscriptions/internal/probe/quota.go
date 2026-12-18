package probe

import (
	"context"
	"encoding/json"
	"errors"
	"math"
	"math/big"
	"net/url"
	"path"
	"strconv"
	"strings"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/endpoint"
	"aibro.plugins/ai-subscriptions/internal/opencode"
	"aibro.plugins/ai-subscriptions/internal/reading"
)

const maximumQuotaMagnitude = 1e18

type quotaParser func([]byte) ([]*gatewayv1.QuotaMetric, error)

type quotaCandidate struct {
	backend  gatewayv1.QuotaBackend
	endpoint string
	parse    quotaParser
}

var genericQuotaCandidates = []quotaCandidate{
	{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_SUB2_API_USAGE, endpoint: "/v1/usage", parse: parseSub2APIQuota},
	{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_NEW_API_TOKEN_USAGE, endpoint: "/api/usage/token", parse: parseNewAPIQuota},
	{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_NEW_API_TOKEN_USAGE, endpoint: "/api/usage/token/", parse: parseNewAPIQuota},
	{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_NEW_API_TOKEN_USAGE, endpoint: "/api/open/usage/token", parse: parseNewAPIQuota},
	{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_NEW_API_TOKEN_USAGE, endpoint: "/api/open/usage/token/", parse: parseNewAPIQuota},
	{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_NEW_API_TOKEN_USAGE, endpoint: "/api/token/usage", parse: parseNewAPIQuota},
	{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_NEW_API_TOKEN_USAGE, endpoint: "/api/user/self", parse: parseNewAPIAccountQuota},
	{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_DEEPSEEK_OFFICIAL, endpoint: "/user/balance", parse: parseDeepSeekQuota},
	{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_OPENAI_COMPATIBLE_USAGE, endpoint: "/api/plugin/usage", parse: parseOpenKodoQuota},
}

var hintedQuotaCandidates = append(append([]quotaCandidate{}, genericQuotaCandidates...),
	quotaCandidate{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_OPENAI_OFFICIAL, endpoint: "/v1/dashboard/billing/credit_grants", parse: parseOpenAIOfficialQuota},
	quotaCandidate{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_OPENAI_COMPATIBLE_USAGE, endpoint: "/v1/usage", parse: parseOpenAICompatibleQuota},
	quotaCandidate{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_OPENCODE_GO_USAGE, endpoint: "/zen/go/v1/usage", parse: parseOpenCodeGoQuota},
	quotaCandidate{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_MINIMAX_TOKEN_PLAN, endpoint: "/v1/token_plan/remains", parse: parseMiniMaxQuota},
)

type quotaReadResult struct {
	metrics      []*gatewayv1.QuotaMetric
	backend      gatewayv1.QuotaBackend
	endpointPath string
}

func (service *Service) readQuota(
	ctx context.Context,
	source config.Source,
	hint *gatewayv1.QuotaProbeHint,
) (quotaReadResult, error) {
	if opencode.IsGo(source.BaseURL) {
		metrics, err := service.readOpenCodeGoQuota(ctx, source)
		return fixedQuotaResult(
			metrics,
			gatewayv1.QuotaBackend_QUOTA_BACKEND_OPENCODE_GO_USAGE,
			"/zen/go/v1/usage",
			err,
		)
	}
	if isOfficialOpenKodo(source.BaseURL) {
		bearerSource := bearerQuotaSource(source)
		return service.readQuotaCandidate(ctx, bearerSource,
			&url.URL{Scheme: "https", Host: "api.openkodo.dev", Path: "/api/plugin/usage"},
			quotaCandidate{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_OPENAI_COMPATIBLE_USAGE, endpoint: "/api/plugin/usage", parse: parseOpenKodoQuota},
		)
	}
	// Official Anthropic and Gemini APIs do not expose API-key quota endpoints.
	// Third-party relays configured with Anthropic/OpenAI protocols share Bearer-authenticated
	// balance/usage endpoints (Sub2API / NewAPI / OpenKodo / DeepSeek-compatible) and are probed below.
	if isOfficialAnthropic(source.BaseURL) || isOfficialGemini(source.BaseURL) {
		return quotaReadResult{}, probeError{code: "quota_unsupported"}
	}
	if source.Protocol == config.ProtocolGemini {
		return quotaReadResult{}, probeError{code: "quota_unsupported"}
	}
	quotaSource := bearerQuotaSource(source)
	if isOfficialDeepSeek(quotaSource.BaseURL) {
		return service.readQuotaCandidate(ctx, quotaSource,
			&url.URL{Scheme: "https", Host: "api.deepseek.com", Path: "/user/balance"},
			quotaCandidate{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_DEEPSEEK_OFFICIAL, endpoint: "/user/balance", parse: parseDeepSeekQuota},
		)
	}
	if isOfficialOpenAI(quotaSource.BaseURL) {
		return service.readQuotaCandidate(ctx, quotaSource,
			&url.URL{Scheme: "https", Host: "api.openai.com", Path: "/v1/dashboard/billing/credit_grants"},
			quotaCandidate{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_OPENAI_OFFICIAL, endpoint: "/v1/dashboard/billing/credit_grants", parse: parseOpenAIOfficialQuota},
		)
	}
	if isOfficialMiniMax(quotaSource.BaseURL) {
		const legacy = "/v1/token_plan/remains"
		const current = "/backend/account/token_plan/remains_percent"
		paths := []string{legacy, current}
		if hint.GetEndpointPath() == current {
			paths[0], paths[1] = paths[1], paths[0]
		}
		for i, path := range paths {
			result, err := service.readQuotaCandidate(ctx, quotaSource,
				&url.URL{Scheme: quotaSource.BaseURL.Scheme, Host: quotaSource.BaseURL.Host, Path: path},
				quotaCandidate{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_MINIMAX_TOKEN_PLAN, endpoint: path, parse: parseMiniMaxQuota})
			if i == 1 || !(errors.Is(err, probeError{code: "invalid_quota_response"}) || errors.Is(err, probeError{code: "endpoint_not_found"})) {
				return result, err
			}
		}
	}

	attempted := make(map[string]struct{})
	var hintFailure error
	if candidate, target, ok := quotaHintTarget(quotaSource.BaseURL, hint); ok {
		attempted[quotaAttemptIdentity(candidate.backend, target.Path)] = struct{}{}
		if result, err := service.readQuotaCandidate(ctx, quotaSource, target, candidate); err == nil {
			return result, nil
		} else if errors.Is(err, endpoint.Local) {
			return quotaReadResult{}, err
		} else if ctx.Err() != nil {
			return quotaReadResult{}, probeError{code: "network_unavailable"}
		} else {
			// A rate limit or an outage at a known route is not a signal to
			// fan out across every other endpoint on the same service.
			switch err {
			case probeError{code: "rate_limited"}, probeError{code: "network_unavailable"}, probeError{code: "upstream_unavailable"}:
				return quotaReadResult{}, err
			case probeError{code: "endpoint_not_found"}:
				// Endpoint migrations still get normal discovery.
			default:
				hintFailure = err
			}
		}
	}
	for _, candidate := range genericQuotaCandidates {
		for _, target := range quotaTargets(quotaSource.BaseURL, candidate.endpoint) {
			identity := quotaAttemptIdentity(candidate.backend, target.Path)
			if _, exists := attempted[identity]; exists {
				continue
			}
			attempted[identity] = struct{}{}
			result, err := service.readQuotaCandidate(ctx, quotaSource, target, candidate)
			if err != nil {
				if errors.Is(err, endpoint.Local) || errors.Is(err, probeError{code: "rate_limited"}) {
					return quotaReadResult{}, err
				}
				if ctx.Err() != nil {
					return quotaReadResult{}, probeError{code: "network_unavailable"}
				}
				continue
			}
			return result, nil
		}
	}
	if hintFailure != nil {
		return quotaReadResult{}, hintFailure
	}
	return quotaReadResult{}, probeError{code: "quota_unsupported"}
}

func (service *Service) readQuotaCandidate(
	ctx context.Context,
	source config.Source,
	target *url.URL,
	candidate quotaCandidate,
) (quotaReadResult, error) {
	body, err := service.getJSON(ctx, target, source)
	if err != nil {
		return quotaReadResult{}, err
	}
	metrics, err := candidate.parse(body)
	if err != nil || len(metrics) == 0 {
		return quotaReadResult{}, probeError{code: "invalid_quota_response"}
	}
	return quotaReadResult{metrics: metrics, backend: candidate.backend, endpointPath: target.Path}, nil
}

func fixedQuotaResult(
	metrics []*gatewayv1.QuotaMetric,
	backend gatewayv1.QuotaBackend,
	endpointPath string,
	err error,
) (quotaReadResult, error) {
	if err != nil {
		return quotaReadResult{}, err
	}
	return quotaReadResult{metrics: metrics, backend: backend, endpointPath: endpointPath}, nil
}

func quotaHintTarget(baseURL *url.URL, hint *gatewayv1.QuotaProbeHint) (quotaCandidate, *url.URL, bool) {
	if baseURL == nil || hint == nil {
		return quotaCandidate{}, nil, false
	}
	endpoint := hint.GetEndpointPath()
	if len(endpoint) == 0 || len(endpoint) > 2048 || !strings.HasPrefix(endpoint, "/") ||
		strings.ContainsAny(endpoint, "?#\x00") {
		return quotaCandidate{}, nil, false
	}
	preserveTrailingSlash := strings.HasSuffix(endpoint, "/")
	cleaned := path.Clean(endpoint)
	if preserveTrailingSlash && cleaned != "/" {
		cleaned += "/"
	}
	if cleaned != endpoint {
		return quotaCandidate{}, nil, false
	}
	for _, candidate := range hintedQuotaCandidates {
		if candidate.backend == hint.GetBackend() && strings.HasSuffix(endpoint, candidate.endpoint) {
			return candidate, &url.URL{Scheme: baseURL.Scheme, Host: baseURL.Host, Path: endpoint}, true
		}
	}
	return quotaCandidate{}, nil, false
}

func quotaAttemptIdentity(backend gatewayv1.QuotaBackend, endpointPath string) string {
	return strconv.Itoa(int(backend)) + "\x00" + endpointPath
}

func quotaTargets(baseURL *url.URL, endpoint string) []*url.URL {
	if baseURL == nil {
		return nil
	}
	prefix := path.Clean(baseURL.Path)
	if prefix == "." || prefix == "/" {
		prefix = ""
	}
	for _, suffix := range []string{"/v1beta", "/v1"} {
		if strings.HasSuffix(strings.ToLower(prefix), suffix) {
			prefix = prefix[:len(prefix)-len(suffix)]
			break
		}
	}
	preserveTrailingSlash := strings.HasSuffix(endpoint, "/")
	rootPath := "/" + strings.TrimPrefix(path.Clean(endpoint), "/")
	if preserveTrailingSlash && rootPath != "/" {
		rootPath += "/"
	}
	paths := make([]string, 0, 2)
	if prefix != "" {
		prefixedPath := "/" + path.Join(strings.Trim(prefix, "/"), strings.Trim(rootPath, "/"))
		if preserveTrailingSlash {
			prefixedPath += "/"
		}
		paths = append(paths, prefixedPath)
	}
	paths = append(paths, rootPath)
	if len(paths) == 2 && paths[0] == paths[1] {
		paths = paths[:1]
	}
	targets := make([]*url.URL, 0, len(paths))
	for _, targetPath := range paths {
		targets = append(targets, &url.URL{
			Scheme: baseURL.Scheme,
			Host:   baseURL.Host,
			Path:   targetPath,
		})
	}
	return targets
}

func bearerQuotaSource(source config.Source) config.Source {
	cp := source
	cp.Protocol = config.ProtocolOpenAI
	return cp
}

func isOfficialAnthropic(baseURL *url.URL) bool {
	if baseURL == nil || baseURL.Scheme != "https" || baseURL.Port() != "" {
		return false
	}
	host := strings.ToLower(baseURL.Hostname())
	return host == "api.anthropic.com" || strings.HasSuffix(host, ".anthropic.com")
}

func isOfficialGemini(baseURL *url.URL) bool {
	return baseURL != nil && baseURL.Scheme == "https" && baseURL.Port() == "" &&
		strings.EqualFold(baseURL.Hostname(), "generativelanguage.googleapis.com")
}

func isOfficialDeepSeek(baseURL *url.URL) bool {
	return baseURL != nil && baseURL.Scheme == "https" && baseURL.Port() == "" &&
		strings.EqualFold(baseURL.Hostname(), "api.deepseek.com")
}

func isOfficialOpenAI(baseURL *url.URL) bool {
	return baseURL != nil && baseURL.Scheme == "https" && baseURL.Port() == "" &&
		strings.EqualFold(baseURL.Hostname(), "api.openai.com")
}

func isOfficialOpenKodo(baseURL *url.URL) bool {
	if baseURL == nil || baseURL.Scheme != "https" || baseURL.Port() != "" {
		return false
	}
	host := strings.ToLower(baseURL.Hostname())
	return host == "api.openkodo.dev" || host == "openkodo.dev"
}

func isOfficialMiniMax(baseURL *url.URL) bool {
	if baseURL == nil || baseURL.Scheme != "https" || baseURL.Port() != "" {
		return false
	}
	host := strings.ToLower(baseURL.Hostname())
	// 国际站 .chat/.com 与国内站 .cn 共用同一套 token_plan 额度接口。
	return host == "api.minimax.io" || host == "api.minimax.chat" || host == "api.minimaxi.chat" || host == "api.minimaxi.com" ||
		host == "api.minimax.cn" || host == "api.minimaxi.cn" ||
		strings.HasSuffix(host, ".minimax.chat") || strings.HasSuffix(host, ".minimaxi.chat") ||
		strings.HasSuffix(host, ".minimaxi.com") ||
		strings.HasSuffix(host, ".minimax.cn") || strings.HasSuffix(host, ".minimaxi.cn")
}

func parseOpenKodoQuota(body []byte) ([]*gatewayv1.QuotaMetric, error) {
	root, err := decodeQuotaObject(body)
	if err != nil || isQuotaErrorEnvelope(root) {
		return nil, probeError{code: "invalid_quota_response"}
	}
	fields := quotaPayloadFields(root)

	var metrics []*gatewayv1.QuotaMetric
	add := func(w gatewayv1.QuotaWindow, scope string, total, used, left any, reset string) {
		remaining, ok := reading.Remaining(total, used, left)
		if !ok {
			return
		}
		m := percentMetric(w, remaining)
		m.Scope, m.ResetAt = scope, reset
		metrics = append(metrics, m)
	}
	const five = gatewayv1.QuotaWindow_QUOTA_WINDOW_FIVE_HOUR
	add(five, "", fields["credits_per_5h_micros"], fields["cost_5h_micros"], nil, reading.Reset(fields, "reset_5h_at", "reset_at_5h"))
	add(gatewayv1.QuotaWindow_QUOTA_WINDOW_SEVEN_DAY, "", fields["credits_per_week_micros"], fields["cost_7d_micros"], nil, reading.Reset(fields, "reset_7d_at", "reset_at_7d"))
	included, hasIncluded := firstQuotaNumber(fields, "credits_included_micros")
	if hasIncluded && included.value > 0 {
		add(gatewayv1.QuotaWindow_QUOTA_WINDOW_MONTHLY, "", included.value, nil, fields["credits_remaining_micros"], reading.Reset(fields, "monthly_reset_at"))
	} else if fields["credits_included_micros"] == nil || hasIncluded && included.value == 0 {
		if remaining, ok := firstQuotaNumber(fields, "credits_remaining_micros"); ok && remaining.value >= 0 {
			metrics = append(metrics, &gatewayv1.QuotaMetric{Kind: gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_POINTS, AmountDecimal: quotaNumberFromFloat(remaining.value / 1000000).decimal})
		}
	}
	// Request counters constrain a different resource. Preserve their scope
	// even when the plan has a cost limit with exactly the same duration.
	if mw, ok := firstQuotaObject(root, fields, "model_window"); ok {
		window, known := sub2APIWindow(firstQuotaString(mw, "window", "period"))
		if !known {
			window = gatewayv1.QuotaWindow_QUOTA_WINDOW_OVERALL
		}
		add(window, "modelRequests", mw["limit"], mw["used"], nil, reading.Reset(mw, "reset_at", "resets_at", "resetAt"))
	}
	add(five, "requests", fields["requests_limit_5h"], fields["requests_5h"], nil, reading.Reset(fields, "requests_reset_5h_at"))
	if len(metrics) == 0 {
		return nil, probeError{code: "invalid_quota_response"}
	}
	return metrics, nil
}

func deepSeekBalance(row map[string]any) (quotaNumber, bool) {
	if isQuotaErrorEnvelope(row) {
		return quotaNumber{}, false
	}
	if n, ok := firstQuotaNumber(row, "total_balance", "balance", "available_balance", "remaining_balance"); ok {
		return n, true
	}
	grant, g := firstQuotaNumber(row, "granted_balance")
	paid, p := firstQuotaNumber(row, "topped_up_balance")
	if !g || !p || row["total_balance"] != nil {
		return quotaNumber{}, false
	}
	// Sum decimal amounts before rounding to the stored float once.
	a, aOK := new(big.Rat).SetString(grant.decimal)
	b, bOK := new(big.Rat).SetString(paid.decimal)
	if !aOK || !bOK {
		return quotaNumber{}, false
	}
	n, _ := a.Add(a, b).Float64()
	return parseQuotaNumber(n)
}

func parseDeepSeekQuota(body []byte) ([]*gatewayv1.QuotaMetric, error) {
	root, err := decodeQuotaObject(body)
	if err != nil || isQuotaErrorEnvelope(root) {
		return nil, probeError{code: "invalid_quota_response"}
	}
	fields := quotaPayloadFields(root)
	if isQuotaErrorEnvelope(fields) {
		return nil, probeError{code: "invalid_quota_response"}
	}
	for _, candidate := range []any{root["balance_infos"], fields["balance_infos"]} {
		items, ok := candidate.([]any)
		if !ok {
			continue
		}
		metrics := make([]*gatewayv1.QuotaMetric, 0, min(len(items), 4))
		for _, item := range items {
			balanceFields, ok := item.(map[string]any)
			if !ok {
				continue
			}
			amount, ok := deepSeekBalance(balanceFields)
			if !ok {
				continue
			}
			metrics = append(metrics, measuredQuotaMetric(amount, mergedQuotaFields(fields, balanceFields), "", "额度"))
			if len(metrics) == 4 {
				break
			}
		}
		if len(metrics) > 0 {
			return metrics, nil
		}
	}

	balanceFields := fields
	for _, candidate := range []any{root["balance_info"], root["balance"], fields["balance_info"], fields["balance"]} {
		if object, ok := candidate.(map[string]any); ok {
			balanceFields = mergedQuotaFields(fields, object)
			break
		}
	}
	amount, ok := deepSeekBalance(balanceFields)
	if !ok {
		return nil, probeError{code: "invalid_quota_response"}
	}
	return []*gatewayv1.QuotaMetric{measuredQuotaMetric(amount, balanceFields, "", "额度")}, nil
}

func parseOpenAIOfficialQuota(body []byte) ([]*gatewayv1.QuotaMetric, error) {
	root, err := decodeQuotaObject(body)
	if err != nil || isQuotaErrorEnvelope(root) {
		return nil, probeError{code: "invalid_quota_response"}
	}
	fields := quotaPayloadFields(root)
	amount, ok := firstQuotaNumber(fields, "total_available", "available", "balance")
	if !ok || amount.value < 0 || isQuotaErrorEnvelope(fields) {
		return nil, probeError{code: "invalid_quota_response"}
	}
	return []*gatewayv1.QuotaMetric{measuredQuotaMetric(amount, fields, "USD", "额度")}, nil
}

// A legacy /v1/usage hint may point to an endpoint reporting consumption
// alone. Only explicit remaining amounts and constraints are spendable.
func parseOpenAICompatibleQuota(body []byte) ([]*gatewayv1.QuotaMetric, error) {
	return parseSub2APIQuota(body)
}

func parseMiniMaxQuota(body []byte) ([]*gatewayv1.QuotaMetric, error) {
	var out []*gatewayv1.QuotaMetric
	for _, w := range reading.MiniMaxPlan(body) {
		window := gatewayv1.QuotaWindow_QUOTA_WINDOW_FIVE_HOUR
		if w.Window == "sevenDay" {
			window = gatewayv1.QuotaWindow_QUOTA_WINDOW_SEVEN_DAY
		}
		metric := percentMetric(window, w.Remaining)
		metric.ResetAt = w.ResetAt
		out = append(out, metric)
	}
	if len(out) == 0 {
		return nil, probeError{code: "invalid_quota_response"}
	}
	return out, nil
}

// New API stores user.quota as the current wallet, with used_quota tracked
// separately. Token billing responses use distinct granted/available fields.
func parseNewAPIAccountQuota(body []byte) ([]*gatewayv1.QuotaMetric, error) {
	return newAPIQuota(body, true)
}
func parseNewAPIQuota(body []byte) ([]*gatewayv1.QuotaMetric, error) {
	return newAPIQuota(body, false)
}
func newAPIQuota(body []byte, account bool) ([]*gatewayv1.QuotaMetric, error) {
	root, err := decodeQuotaObject(body)
	if err != nil || isQuotaErrorEnvelope(root) {
		return nil, probeError{code: "invalid_quota_response"}
	}
	fields := quotaPayloadFields(root)
	if isQuotaErrorEnvelope(fields) {
		return nil, probeError{code: "invalid_quota_response"}
	}
	if flag := fields["unlimited_quota"]; flag != nil && flag != false {
		// New API may expose the account wallet only when the key is
		// permitted to read it. The unlimited token's own zero is a sentinel.
		wallet, ok := fields["user_quota"].(map[string]any)
		if flag != true || !ok || isQuotaErrorEnvelope(wallet) {
			return nil, probeError{code: "invalid_quota_response"}
		}
		n, ok := firstQuotaNumber(wallet, "total_available")
		if !ok {
			return nil, probeError{code: "invalid_quota_response"}
		}
		metric := measuredQuotaMetric(n, mergedQuotaFields(fields, wallet), "", "额度")
		metric.Scope = "account"
		return []*gatewayv1.QuotaMetric{metric}, nil
	}
	output := func(n quotaNumber) ([]*gatewayv1.QuotaMetric, error) {
		return []*gatewayv1.QuotaMetric{measuredQuotaMetric(n, fields, "", "额度")}, nil
	}
	if n, ok := firstQuotaNumber(fields, "total_available", "remaining_quota", "remain_quota", "available_quota", "balance", "available_balance", "money"); ok {
		return output(n)
	}
	if account {
		if n, ok := firstQuotaNumber(fields, "quota"); ok {
			return output(n)
		}
	}
	for _, pair := range [][2]string{{"total_granted", "total_used"}, {"total_quota", "used_quota"}, {"total", "used"}} {
		total, h := firstQuotaNumber(fields, pair[0])
		used, u := firstQuotaNumber(fields, pair[1])
		if h && u && total.value >= 0 && used.value >= 0 && total.value >= used.value {
			return output(quotaNumberFromFloat(total.value - used.value))
		}
	}
	return nil, probeError{code: "invalid_quota_response"}
}

func parseSub2APIQuota(body []byte) ([]*gatewayv1.QuotaMetric, error) {
	root, err := decodeQuotaObject(body)
	if err != nil || isQuotaErrorEnvelope(root) {
		return nil, probeError{code: "invalid_quota_response"}
	}
	fields := quotaPayloadFields(root)
	if isQuotaErrorEnvelope(fields) {
		return nil, probeError{code: "invalid_quota_response"}
	}
	if fields["object"] == "token_usage" || fields["unlimited_quota"] != nil {
		return parseNewAPIQuota(body)
	}
	windows := make(map[gatewayv1.QuotaWindow]*gatewayv1.QuotaMetric)

	for _, candidate := range []any{root["rate_limits"], fields["rate_limits"]} {
		items, ok := candidate.([]any)
		if !ok {
			continue
		}
		for _, item := range items {
			entry, ok := item.(map[string]any)
			if !ok {
				continue
			}
			window, ok := sub2APIWindow(firstQuotaString(entry, "window", "period"))
			if !ok {
				continue
			}
			if metric := remainingPercentMetric(entry, window); metric != nil {
				windows[window] = metric
			}
		}
		break
	}

	if sub, ok := firstQuotaObject(root, fields, "subscription"); ok {
		for _, item := range []struct {
			window gatewayv1.QuotaWindow
			prefix string
		}{
			{gatewayv1.QuotaWindow_QUOTA_WINDOW_DAILY, "daily_"},
			{gatewayv1.QuotaWindow_QUOTA_WINDOW_SEVEN_DAY, "weekly_"},
			{gatewayv1.QuotaWindow_QUOTA_WINDOW_MONTHLY, "monthly_"},
		} {
			if windows[item.window] != nil {
				continue
			}
			if left, valid := reading.Remaining(sub[item.prefix+"limit_usd"], sub[item.prefix+"usage_usd"], nil); valid {
				m := percentMetric(item.window, left)
				m.ResetAt = reading.Reset(sub, item.prefix+"reset_at", item.prefix+"resets_at")
				windows[item.window] = m
			}
		}
	}
	var balanceMetric *gatewayv1.QuotaMetric
	if amount, ok := firstQuotaNumber(fields, "balance", "available_balance", "remaining_balance", "quota_remaining", "remaining", "remaining_quota", "total_available"); ok && amount.value >= 0 {
		balanceMetric = measuredQuotaMetric(amount, fields, "", "额度")
	} else {
		for _, pair := range [][2]string{{"total", "used"}, {"quota_total", "quota_used"}, {"total_quota", "used_quota"}, {"hard_limit_usd", "used_usd"}} {
			total, t := firstQuotaNumber(fields, pair[0])
			used, u := firstQuotaNumber(fields, pair[1])
			if t && u && used.value >= 0 && total.value >= used.value {
				currency := ""
				if strings.HasSuffix(pair[0], "_usd") {
					currency = "USD"
				}
				balanceMetric = measuredQuotaMetric(quotaNumberFromFloat(total.value-used.value), fields, currency, "额度")
				break
			}
		}
	}

	metrics := make([]*gatewayv1.QuotaMetric, 0, 4)
	for _, window := range []gatewayv1.QuotaWindow{
		gatewayv1.QuotaWindow_QUOTA_WINDOW_FIVE_HOUR,
		gatewayv1.QuotaWindow_QUOTA_WINDOW_DAILY,
		gatewayv1.QuotaWindow_QUOTA_WINDOW_SEVEN_DAY,
		gatewayv1.QuotaWindow_QUOTA_WINDOW_MONTHLY,
	} {
		if metric := windows[window]; metric != nil {
			metrics = append(metrics, metric)
		}
	}
	if balanceMetric != nil {
		metrics = append(metrics, balanceMetric)
	}
	if len(metrics) == 0 {
		return nil, probeError{code: "invalid_quota_response"}
	}
	return metrics, nil
}

func decodeQuotaObject(body []byte) (map[string]any, error) {
	decoder := json.NewDecoder(strings.NewReader(string(body)))
	decoder.UseNumber()
	var root any
	if err := decoder.Decode(&root); err != nil {
		return nil, err
	}
	object, ok := root.(map[string]any)
	if !ok {
		return nil, probeError{code: "invalid_quota_response"}
	}
	return object, nil
}

func isQuotaErrorEnvelope(root map[string]any) bool {
	if value, exists := root["error"]; exists && value != nil && value != false && value != "" {
		return true
	}
	if code, ok := reading.Number(root["code"]); ok && (code >= 400 || code < 0) {
		return true
	}
	for _, key := range []string{"success", "ok", "code", "isValid", "is_valid"} {
		if value, exists := root[key]; exists && value == false {
			return true
		}
	}
	status := strings.ToLower(firstQuotaString(root, "status", "state"))
	return status == "error" || status == "failed" || status == "failure"
}

func quotaPayloadFields(root map[string]any) map[string]any {
	fields := mergedQuotaFields(nil, root)
	for range 2 {
		for _, key := range []string{"data", "usage", "quota"} {
			if nested, ok := fields[key].(map[string]any); ok {
				fields = mergedQuotaFields(fields, nested)
			}
		}
	}
	return fields
}

func mergedQuotaFields(left map[string]any, right map[string]any) map[string]any {
	output := make(map[string]any, len(left)+len(right))
	for key, value := range left {
		output[key] = value
	}
	for key, value := range right {
		output[key] = value
	}
	return output
}

type quotaNumber struct {
	value   float64
	decimal string
}

func firstQuotaNumber(fields map[string]any, keys ...string) (quotaNumber, bool) {
	for _, key := range keys {
		if value, ok := parseQuotaNumber(fields[key]); ok {
			return value, true
		}
	}
	return quotaNumber{}, false
}

func parseQuotaNumber(raw any) (quotaNumber, bool) {
	if raw == nil {
		return quotaNumber{}, false
	}
	var text string
	switch value := raw.(type) {
	case json.Number:
		text = value.String()
	case string:
		if value != strings.TrimSpace(value) || len(value) == 0 || len(value) > 128 {
			return quotaNumber{}, false
		}
		text = value
	case float64:
		text = strconv.FormatFloat(value, 'f', -1, 64)
	default:
		return quotaNumber{}, false
	}
	value, err := strconv.ParseFloat(text, 64)
	if err != nil || math.IsNaN(value) || math.IsInf(value, 0) || math.Abs(value) > maximumQuotaMagnitude {
		return quotaNumber{}, false
	}
	return quotaNumber{value: value, decimal: strconv.FormatFloat(value, 'f', -1, 64)}, true
}

func quotaNumberFromFloat(value float64) quotaNumber {
	return quotaNumber{value: value, decimal: strconv.FormatFloat(value, 'f', -1, 64)}
}

func firstQuotaString(fields map[string]any, keys ...string) string {
	for _, key := range keys {
		if value, ok := fields[key].(string); ok && value == strings.TrimSpace(value) && len(value) <= 128 {
			return value
		}
	}
	return ""
}

func firstQuotaObject(root map[string]any, fields map[string]any, key string) (map[string]any, bool) {
	if value, ok := root[key].(map[string]any); ok {
		return value, true
	}
	value, ok := fields[key].(map[string]any)
	return value, ok
}

func measuredQuotaMetric(
	amount quotaNumber,
	fields map[string]any,
	fallbackCurrency string,
	fallbackUnit string,
) *gatewayv1.QuotaMetric {
	unit := strings.ToLower(firstQuotaString(fields, "unit", "quota_unit", "balance_unit"))
	switch {
	case unit == "credit" || unit == "credits" || unit == "point" || unit == "points" || strings.Contains(unit, "积分"):
		return &gatewayv1.QuotaMetric{
			Kind: gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_POINTS, AmountDecimal: amount.decimal,
		}
	case unit == "token" || unit == "tokens" || unit == "tok":
		return quantityQuotaMetric(amount, "tok")
	case unit == "request" || unit == "requests" || unit == "req":
		return quantityQuotaMetric(amount, "requests")
	}
	currency := quotaCurrency(fields)
	if currency == "" {
		currency = fallbackCurrency
	}
	if currency != "" {
		return &gatewayv1.QuotaMetric{
			Kind: gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY, AmountDecimal: amount.decimal, Currency: currency,
		}
	}
	return quantityQuotaMetric(amount, fallbackUnit)
}

func quantityQuotaMetric(amount quotaNumber, unit string) *gatewayv1.QuotaMetric {
	return &gatewayv1.QuotaMetric{
		Kind: gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_QUANTITY, AmountDecimal: amount.decimal, Unit: unit,
	}
}

func quotaCurrency(fields map[string]any) string {
	for _, key := range []string{"currency", "currency_code", "balance_currency", "unit"} {
		value := strings.ToUpper(firstQuotaString(fields, key))
		if value == "RMB" {
			value = "CNY"
		}
		if len(value) == 3 && value[0] >= 'A' && value[0] <= 'Z' &&
			value[1] >= 'A' && value[1] <= 'Z' && value[2] >= 'A' && value[2] <= 'Z' {
			return value
		}
	}
	return ""
}

func sub2APIWindow(value string) (gatewayv1.QuotaWindow, bool) {
	switch strings.ToLower(value) {
	case "5h", "five-hour", "five_hour":
		return gatewayv1.QuotaWindow_QUOTA_WINDOW_FIVE_HOUR, true
	case "24h", "1d", "daily", "day":
		return gatewayv1.QuotaWindow_QUOTA_WINDOW_DAILY, true
	case "7d", "1w", "weekly", "week":
		return gatewayv1.QuotaWindow_QUOTA_WINDOW_SEVEN_DAY, true
	case "monthly", "month", "1m":
		return gatewayv1.QuotaWindow_QUOTA_WINDOW_MONTHLY, true
	default:
		return gatewayv1.QuotaWindow_QUOTA_WINDOW_UNSPECIFIED, false
	}
}

func remainingPercentMetric(fields map[string]any, window gatewayv1.QuotaWindow) *gatewayv1.QuotaMetric {
	var left float64
	var ok bool
	for _, k := range []string{"remaining_percent", "remaining_percentage"} {
		if fields[k] != nil {
			left, ok = reading.Percent(fields[k])
			if !ok {
				return nil
			}
			break
		}
	}
	if !ok {
		total := fields["limit"]
		if total == nil {
			total = fields["total"]
		}
		left, ok = reading.Remaining(total, fields["used"], fields["remaining"])
	}
	if !ok {
		return nil
	}
	metric := percentMetric(window, left)
	metric.ResetAt = reading.Reset(fields, "reset_at", "resets_at", "resetAt", "resetsAt")
	return metric
}

func percentMetric(window gatewayv1.QuotaWindow, value float64) *gatewayv1.QuotaMetric {
	value = math.Round(math.Max(0, math.Min(100, value))*1e8) / 1e8
	return &gatewayv1.QuotaMetric{
		Kind:   gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_REMAINING_PERCENT,
		Window: window, AmountDecimal: strconv.FormatFloat(value, 'f', -1, 64),
	}
}
