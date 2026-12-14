package probe

import (
	"context"
	"encoding/json"
	"errors"
	"math"
	"net/url"
	"path"
	"strconv"
	"strings"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/endpoint"
	"aibro.plugins/ai-subscriptions/internal/opencode"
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
	{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_NEW_API_TOKEN_USAGE, endpoint: "/api/user/self", parse: parseNewAPIQuota},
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
		return service.readQuotaCandidate(ctx, quotaSource,
			&url.URL{Scheme: quotaSource.BaseURL.Scheme, Host: quotaSource.BaseURL.Host, Path: "/v1/token_plan/remains"},
			quotaCandidate{backend: gatewayv1.QuotaBackend_QUOTA_BACKEND_MINIMAX_TOKEN_PLAN, endpoint: "/v1/token_plan/remains", parse: parseMiniMaxQuota},
		)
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
	return host == "api.minimax.chat" || host == "api.minimaxi.chat" || host == "api.minimaxi.com" ||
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

	microsToCredits := func(micros float64) float64 {
		return math.Round(micros/10_000) / 100
	}

	metrics := make([]*gatewayv1.QuotaMetric, 0, 4)
	has5h := false

	// 1. 5-hour rolling credit spend window
	if cap5h, ok := firstQuotaNumber(fields, "credits_per_5h_micros"); ok && cap5h.value > 0 {
		used5h, _ := firstQuotaNumber(fields, "cost_5h_micros")
		remPct := math.Round(math.Max(0, math.Min(100, 100*(1-used5h.value/cap5h.value)))*100) / 100
		metrics = append(metrics, percentMetric(gatewayv1.QuotaWindow_QUOTA_WINDOW_FIVE_HOUR, remPct))
		has5h = true
	}

	// 2. 7-day rolling credit spend window
	if cap7d, ok := firstQuotaNumber(fields, "credits_per_week_micros"); ok && cap7d.value > 0 {
		used7d, _ := firstQuotaNumber(fields, "cost_7d_micros")
		remPct := math.Round(math.Max(0, math.Min(100, 100*(1-used7d.value/cap7d.value)))*100) / 100
		metrics = append(metrics, percentMetric(gatewayv1.QuotaWindow_QUOTA_WINDOW_SEVEN_DAY, remPct))
	}

	// 3. Monthly plan pool vs welcome/wallet credit balance
	included, hasIncluded := firstQuotaNumber(fields, "credits_included_micros")
	remaining, hasRemaining := firstQuotaNumber(fields, "credits_remaining_micros")
	if hasIncluded && included.value > 0 && hasRemaining {
		remPct := math.Round(math.Max(0, math.Min(100, 100*(remaining.value/included.value)))*100) / 100
		metrics = append(metrics, percentMetric(gatewayv1.QuotaWindow_QUOTA_WINDOW_MONTHLY, remPct))
	} else if hasRemaining && remaining.value >= 0 {
		credits := microsToCredits(remaining.value)
		metrics = append(metrics, &gatewayv1.QuotaMetric{
			Kind:          gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_POINTS,
			AmountDecimal: quotaNumberFromFloat(credits).decimal,
		})
	}

	// 4. Fallback 5-hour request guardrail when no 5-hour credit spend window is present
	if !has5h {
		var reqUsed, reqLimit quotaNumber
		var hasLimit bool
		if mw, ok := firstQuotaObject(root, fields, "model_window"); ok {
			reqLimit, hasLimit = firstQuotaNumber(mw, "limit")
			reqUsed, _ = firstQuotaNumber(mw, "used")
		}
		if !hasLimit {
			reqLimit, hasLimit = firstQuotaNumber(fields, "requests_limit_5h")
			reqUsed, _ = firstQuotaNumber(fields, "requests_5h")
		}
		if hasLimit && reqLimit.value > 0 {
			remPct := math.Round(math.Max(0, math.Min(100, 100*(1-reqUsed.value/reqLimit.value)))*100) / 100
			metrics = append(metrics, percentMetric(gatewayv1.QuotaWindow_QUOTA_WINDOW_FIVE_HOUR, remPct))
		}
	}

	if len(metrics) == 0 {
		return nil, probeError{code: "invalid_quota_response"}
	}
	return metrics, nil
}

func parseDeepSeekQuota(body []byte) ([]*gatewayv1.QuotaMetric, error) {
	root, err := decodeQuotaObject(body)
	if err != nil || isQuotaErrorEnvelope(root) {
		return nil, probeError{code: "invalid_quota_response"}
	}
	fields := quotaPayloadFields(root)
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
			amount, ok := firstQuotaNumber(balanceFields,
				"total_balance", "balance", "available_balance", "granted_balance", "remaining_balance")
			if !ok {
				continue
			}
			metrics = append(metrics, measuredQuotaMetric(amount, mergedQuotaFields(fields, balanceFields), "CNY", "额度"))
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
	amount, ok := firstQuotaNumber(balanceFields,
		"total_balance", "balance", "available_balance", "granted_balance", "remaining_balance")
	if !ok {
		return nil, probeError{code: "invalid_quota_response"}
	}
	return []*gatewayv1.QuotaMetric{measuredQuotaMetric(amount, balanceFields, "CNY", "额度")}, nil
}

func parseOpenAIOfficialQuota(body []byte) ([]*gatewayv1.QuotaMetric, error) {
	root, err := decodeQuotaObject(body)
	if err != nil || isQuotaErrorEnvelope(root) {
		return nil, probeError{code: "invalid_quota_response"}
	}
	fields := quotaPayloadFields(root)
	amount, ok := firstQuotaNumber(fields, "total_available", "available", "balance")
	if !ok || amount.value < 0 {
		return nil, probeError{code: "invalid_quota_response"}
	}
	return []*gatewayv1.QuotaMetric{{
		Kind: gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY, AmountDecimal: amount.decimal, Currency: "USD",
	}}, nil
}

func parseOpenAICompatibleQuota(body []byte) ([]*gatewayv1.QuotaMetric, error) {
	root, err := decodeQuotaObject(body)
	if err != nil || isQuotaErrorEnvelope(root) {
		return nil, probeError{code: "invalid_quota_response"}
	}
	fields := quotaPayloadFields(root)
	amount, ok := firstQuotaNumber(fields, "total_tokens", "tokens", "token_usage", "used_tokens")
	if !ok || amount.value < 0 {
		return nil, probeError{code: "invalid_quota_response"}
	}
	return []*gatewayv1.QuotaMetric{quantityQuotaMetric(amount, "已用 tok")}, nil
}

func parseMiniMaxQuota(body []byte) ([]*gatewayv1.QuotaMetric, error) {
	root, err := decodeQuotaObject(body)
	if err != nil || isQuotaErrorEnvelope(root) {
		return nil, probeError{code: "invalid_quota_response"}
	}
	if baseResponse, ok := root["base_resp"].(map[string]any); ok {
		if status, exists := firstQuotaNumber(baseResponse, "status_code"); exists && status.value != 0 {
			return nil, probeError{code: "invalid_quota_response"}
		}
	}
	items, ok := root["model_remains"].([]any)
	if !ok {
		return nil, probeError{code: "invalid_quota_response"}
	}
	for _, item := range items {
		fields, ok := item.(map[string]any)
		if !ok || firstQuotaString(fields, "model_name") != "general" {
			continue
		}
		fiveHour, hasFiveHour := firstQuotaNumber(fields, "current_interval_remaining_percent")
		week, hasWeek := firstQuotaNumber(fields, "current_weekly_remaining_percent")
		if !hasFiveHour || fiveHour.value < 0 || fiveHour.value > 100 ||
			(hasWeek && (week.value < 0 || week.value > 100)) {
			return nil, probeError{code: "invalid_quota_response"}
		}
		metrics := []*gatewayv1.QuotaMetric{
			percentMetric(gatewayv1.QuotaWindow_QUOTA_WINDOW_FIVE_HOUR, math.Round(fiveHour.value)),
		}
		if hasWeek {
			metrics = append(metrics,
				percentMetric(gatewayv1.QuotaWindow_QUOTA_WINDOW_SEVEN_DAY, math.Round(week.value)))
		}
		return metrics, nil
	}
	return nil, probeError{code: "invalid_quota_response"}
}

func parseNewAPIQuota(body []byte) ([]*gatewayv1.QuotaMetric, error) {
	root, err := decodeQuotaObject(body)
	if err != nil || isQuotaErrorEnvelope(root) {
		return nil, probeError{code: "invalid_quota_response"}
	}
	fields := quotaPayloadFields(root)
	if amount, ok := firstQuotaNumber(fields,
		"total_available", "remaining_quota", "remain_quota", "available_quota"); ok {
		return []*gatewayv1.QuotaMetric{measuredQuotaMetric(amount, fields, "", "额度")}, nil
	}
	if amount, ok := firstQuotaNumber(fields, "balance", "available_balance", "money"); ok {
		return []*gatewayv1.QuotaMetric{measuredQuotaMetric(amount, fields, "USD", "额度")}, nil
	}
	total, hasTotal := firstQuotaNumber(fields, "quota", "total_quota", "total", "total_granted")
	used, hasUsed := firstQuotaNumber(fields, "used_quota", "used", "used_tokens", "total_used")
	if hasTotal && hasUsed && total.value >= 0 && used.value >= 0 && total.value >= used.value {
		return []*gatewayv1.QuotaMetric{quantityQuotaMetric(
			quotaNumberFromFloat(total.value-used.value), "额度",
		)}, nil
	}
	if hasTotal {
		return []*gatewayv1.QuotaMetric{quantityQuotaMetric(total, "额度")}, nil
	}
	return nil, probeError{code: "invalid_quota_response"}
}

func parseSub2APIQuota(body []byte) ([]*gatewayv1.QuotaMetric, error) {
	root, err := decodeQuotaObject(body)
	if err != nil || isQuotaErrorEnvelope(root) {
		return nil, probeError{code: "invalid_quota_response"}
	}
	fields := quotaPayloadFields(root)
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

	if subscription, ok := firstQuotaObject(root, fields, "subscription"); ok {
		for _, item := range []struct {
			window gatewayv1.QuotaWindow
			used   string
			limit  string
		}{
			{gatewayv1.QuotaWindow_QUOTA_WINDOW_SEVEN_DAY, "weekly_usage_usd", "weekly_limit_usd"},
			{gatewayv1.QuotaWindow_QUOTA_WINDOW_MONTHLY, "monthly_usage_usd", "monthly_limit_usd"},
		} {
			used, hasUsed := firstQuotaNumber(subscription, item.used)
			limit, hasLimit := firstQuotaNumber(subscription, item.limit)
			if hasUsed && hasLimit && limit.value > 0 {
				windows[item.window] = percentMetric(item.window, 100*(limit.value-used.value)/limit.value)
			}
		}
	}

	var balanceMetric *gatewayv1.QuotaMetric
	if amount, ok := firstQuotaNumber(fields,
		"balance", "available_balance", "remaining_balance", "quota_remaining", "remaining", "remaining_quota"); ok && amount.value >= 0 {
		balanceMetric = measuredQuotaMetric(amount, fields, "USD", "额度")
	} else {
		total, hasTotal := firstQuotaNumber(fields,
			"soft_limit_usd", "hard_limit_usd", "total", "quota_total", "total_quota")
		used, hasUsed := firstQuotaNumber(fields, "used", "used_amount", "total_usage")
		if hasTotal && hasUsed && total.value >= used.value {
			balanceMetric = measuredQuotaMetric(quotaNumberFromFloat(total.value-used.value), fields, "USD", "额度")
		}
	}

	metrics := make([]*gatewayv1.QuotaMetric, 0, 4)
	for _, window := range []gatewayv1.QuotaWindow{
		gatewayv1.QuotaWindow_QUOTA_WINDOW_FIVE_HOUR,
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
		if amount, ok := firstQuotaNumber(fields, "total_tokens", "tokens", "token_usage", "used_tokens"); ok && amount.value >= 0 {
			metrics = append(metrics, quantityQuotaMetric(amount, "已用 tok"))
		}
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
	if value, exists := root["error"]; exists && value != nil {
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
	case unit == "token" || unit == "tokens":
		return quantityQuotaMetric(amount, "tok")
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
	case "7d", "1w", "weekly", "week":
		return gatewayv1.QuotaWindow_QUOTA_WINDOW_SEVEN_DAY, true
	case "monthly", "month", "1m":
		return gatewayv1.QuotaWindow_QUOTA_WINDOW_MONTHLY, true
	default:
		return gatewayv1.QuotaWindow_QUOTA_WINDOW_UNSPECIFIED, false
	}
}

func remainingPercentMetric(fields map[string]any, window gatewayv1.QuotaWindow) *gatewayv1.QuotaMetric {
	if percent, ok := firstQuotaNumber(fields, "remaining_percent", "remaining_percentage"); ok {
		return percentMetric(window, percent.value)
	}
	remaining, hasRemaining := firstQuotaNumber(fields, "remaining")
	limit, hasLimit := firstQuotaNumber(fields, "limit", "total")
	if !hasRemaining || !hasLimit || limit.value <= 0 {
		return nil
	}
	return percentMetric(window, 100*remaining.value/limit.value)
}

func percentMetric(window gatewayv1.QuotaWindow, value float64) *gatewayv1.QuotaMetric {
	value = math.Max(0, math.Min(100, value))
	return &gatewayv1.QuotaMetric{
		Kind:   gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_REMAINING_PERCENT,
		Window: window, AmountDecimal: strconv.FormatFloat(value, 'f', -1, 64),
	}
}
