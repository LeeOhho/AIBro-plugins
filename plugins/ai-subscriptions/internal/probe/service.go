package probe

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/endpoint"
	"aibro.plugins/ai-subscriptions/internal/opencode"
)

const maximumResponseBytes = 2 << 20

type Service struct {
	client *http.Client
	now    func() time.Time
}

func NewService() *Service {
	transport := http.DefaultTransport.(*http.Transport).Clone()
	transport.Proxy = nil
	transport.ResponseHeaderTimeout = 10 * time.Second
	transport.IdleConnTimeout = 30 * time.Second
	return NewServiceWithClient(&http.Client{
		Transport: endpoint.Transport(transport, net.Dialer{Timeout: 8 * time.Second, KeepAlive: 20 * time.Second}),
		Timeout:   12 * time.Second,
		CheckRedirect: func(_ *http.Request, _ []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}, time.Now)
}

func NewServiceWithClient(client *http.Client, now func() time.Time) *Service {
	return &Service{client: client, now: now}
}

func (service *Service) Probe(
	ctx context.Context,
	source config.Source,
	includeQuota bool,
) *gatewayv1.ProbeSourceResponse {
	return service.ProbeWithQuotaHint(ctx, source, includeQuota, nil)
}

func (service *Service) ProbeWithQuotaHint(
	ctx context.Context,
	source config.Source,
	includeQuota bool,
	hint *gatewayv1.QuotaProbeHint,
) *gatewayv1.ProbeSourceResponse {
	started := service.now()
	if err := endpoint.Validate(source.BaseURL); err != nil {
		code, message := publicError(err)
		result := &gatewayv1.ProbeSourceResponse{ErrorCode: code, ErrorMessage: message, ObservedUnixMs: started.UnixMilli()}
		if includeQuota {
			result.QuotaErrorCode, result.QuotaErrorMessage = code, message
		}
		return result
	}
	if opencode.IsGo(source.BaseURL) {
		// One read-only probe owns both model and quota requests. Copy the headers
		// so this transient identity never mutates the owner's stored configuration.
		headers := make(map[string]string, len(source.CustomHeaders)+1)
		for name, value := range source.CustomHeaders {
			if !strings.EqualFold(name, opencode.SessionHeader) {
				headers[name] = value
			}
		}
		headers[opencode.SessionHeader] = "aibro-probe-" + rand.Text()
		source.CustomHeaders = headers
	}
	result := &gatewayv1.ProbeSourceResponse{}
	var quota quotaReadResult
	var quotaErr error
	var quotaDone chan struct{}
	if includeQuota {
		quotaDone = make(chan struct{})
		go func() {
			defer close(quotaDone)
			quota, quotaErr = service.readQuota(ctx, source, hint)
		}()
	}

	models, err := service.readModels(ctx, source)
	result.LatencyMs = elapsedMilliseconds(started, service.now())
	if err == nil {
		result.Reachable = true
		result.Models = models
	} else {
		result.ErrorCode, result.ErrorMessage = publicError(err)
	}

	if includeQuota {
		<-quotaDone
		if quotaErr == nil {
			result.Quota = quota.metrics
			result.QuotaBackend = quota.backend
			result.QuotaEndpointPath = quota.endpointPath
		} else {
			result.QuotaErrorCode, result.QuotaErrorMessage = publicError(quotaErr)
		}
	}
	result.ObservedUnixMs = service.now().UnixMilli()
	return result
}

// ProbeQuotaOnly reads quota using the cached endpoint hint without hitting /v1/models on routine
// background ticks. If quota is unsupported or not entitled, it falls back to /v1/models so
// reachability diagnostics remain accurate.
func (service *Service) ProbeQuotaOnly(
	ctx context.Context,
	source config.Source,
	hint *gatewayv1.QuotaProbeHint,
) *gatewayv1.ProbeSourceResponse {
	started := service.now()
	if err := endpoint.Validate(source.BaseURL); err != nil {
		code, message := publicError(err)
		return &gatewayv1.ProbeSourceResponse{
			ErrorCode:         code,
			ErrorMessage:      message,
			QuotaErrorCode:    code,
			QuotaErrorMessage: message,
			ObservedUnixMs:    started.UnixMilli(),
		}
	}
	if opencode.IsGo(source.BaseURL) {
		headers := make(map[string]string, len(source.CustomHeaders)+1)
		for name, value := range source.CustomHeaders {
			if !strings.EqualFold(name, opencode.SessionHeader) {
				headers[name] = value
			}
		}
		headers[opencode.SessionHeader] = "aibro-probe-" + rand.Text()
		source.CustomHeaders = headers
	}
	result := &gatewayv1.ProbeSourceResponse{}
	quota, quotaErr := service.readQuota(ctx, source, hint)
	result.LatencyMs = elapsedMilliseconds(started, service.now())
	if quotaErr == nil {
		result.Reachable = true
		result.Quota = quota.metrics
		result.QuotaBackend = quota.backend
		result.QuotaEndpointPath = quota.endpointPath
		result.ObservedUnixMs = service.now().UnixMilli()
		return result
	}
	code, msg := publicError(quotaErr)
	result.QuotaErrorCode, result.QuotaErrorMessage = code, msg
	if code == "quota_unsupported" || code == "quota_not_entitled" {
		models, err := service.readModels(ctx, source)
		if err == nil {
			result.Reachable = true
			result.Models = models
		} else {
			result.ErrorCode, result.ErrorMessage = publicError(err)
		}
	} else {
		result.ErrorCode, result.ErrorMessage = code, msg
	}
	result.ObservedUnixMs = service.now().UnixMilli()
	return result
}

func (service *Service) readModels(ctx context.Context, source config.Source) ([]string, error) {
	target := *source.BaseURL
	target.Path = strings.TrimSuffix(target.Path, "/") + "/models"
	target.RawPath = ""
	target.RawQuery = ""
	target.Fragment = ""
	body, err := service.getJSON(ctx, &target, source)
	if err != nil {
		// Third-party Anthropic-compatible relays often authenticate /v1/models with Bearer
		// rather than x-api-key. Never send Bearer to official api.anthropic.com.
		if source.Protocol == config.ProtocolAnthropic && !isOfficialAnthropic(source.BaseURL) {
			var typed probeError
			if errors.As(err, &typed) && (typed.code == "authentication_failed" || typed.code == "request_rejected") {
				if fallbackBody, fallbackErr := service.getJSON(ctx, &target, bearerQuotaSource(source)); fallbackErr == nil {
					return parseModels(fallbackBody, config.ProtocolOpenAI)
				}
			}
		}
		return nil, err
	}
	return parseModels(body, source.Protocol)
}

func (service *Service) readOpenCodeGoQuota(
	ctx context.Context,
	source config.Source,
) ([]*gatewayv1.QuotaMetric, error) {
	target := &url.URL{Scheme: "https", Host: "opencode.ai", Path: "/zen/go/v1/usage"}
	body, status, err := service.getJSONWithStatus(ctx, target, source)
	if err != nil {
		return nil, err
	}
	// A valid integration key without an active Go subscription is answered 403:
	// that is a plan fact (notEntitled), not a credential failure.
	if status == http.StatusForbidden {
		return nil, probeError{code: "quota_not_entitled"}
	}
	if status < 200 || status >= 300 {
		return nil, statusError(status)
	}
	return parseOpenCodeGoQuota(body)
}

func (service *Service) getJSON(
	ctx context.Context,
	target *url.URL,
	source config.Source,
) ([]byte, error) {
	body, status, err := service.getJSONWithStatus(ctx, target, source)
	if err != nil {
		return nil, err
	}
	if status < 200 || status >= 300 {
		return nil, statusError(status)
	}
	return body, nil
}

// getJSONWithStatus performs the request and returns the HTTP status for the
// caller to fork a status-specific outcome; only transport/shape failures error.
func (service *Service) getJSONWithStatus(
	ctx context.Context,
	target *url.URL,
	source config.Source,
) ([]byte, int, error) {
	if err := endpoint.Validate(target); err != nil {
		return nil, 0, err
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, target.String(), nil)
	if err != nil {
		return nil, 0, probeError{code: "invalid_endpoint"}
	}
	request.Header.Set("Accept", "application/json")
	switch source.Protocol {
	case config.ProtocolOpenAI:
		request.Header.Set("Authorization", "Bearer "+source.APIKey)
	case config.ProtocolAnthropic:
		request.Header.Set("x-api-key", source.APIKey)
		request.Header.Set("anthropic-version", "2023-06-01")
	case config.ProtocolGemini:
		request.Header.Set("x-goog-api-key", source.APIKey)
	default:
		return nil, 0, probeError{code: "invalid_endpoint"}
	}
	for name, value := range source.CustomHeaders {
		request.Header.Set(name, value)
	}
	request.Header.Set("User-Agent", "AIBroGateway/1")
	response, err := service.client.Do(request)
	if err != nil {
		if errors.Is(err, endpoint.Local) {
			return nil, 0, endpoint.Local
		}
		return nil, 0, probeError{code: "network_unavailable"}
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 300 {
		_, _ = io.Copy(io.Discard, io.LimitReader(response.Body, 64<<10))
		return nil, response.StatusCode, nil
	}
	body, err := io.ReadAll(io.LimitReader(response.Body, maximumResponseBytes+1))
	if err != nil {
		return nil, 0, probeError{code: "invalid_response"}
	}
	if len(body) > maximumResponseBytes {
		return nil, 0, probeError{code: "response_too_large"}
	}
	return body, response.StatusCode, nil
}

func parseModels(body []byte, protocol config.Protocol) ([]string, error) {
	if !utf8.Valid(body) {
		return nil, probeError{code: "invalid_response"}
	}
	var root any
	decoder := json.NewDecoder(strings.NewReader(string(body)))
	decoder.UseNumber()
	if err := decoder.Decode(&root); err != nil {
		return nil, probeError{code: "invalid_response"}
	}
	items := modelItems(root)
	models := make([]string, 0, len(items))
	seen := make(map[string]struct{}, len(items))
	for _, item := range items {
		name := modelName(item)
		if protocol == config.ProtocolGemini {
			name = strings.TrimPrefix(name, "models/")
		}
		if name == "" {
			continue
		}
		// A successful catalog is used for model selection and diagnostics.
		// It must represent the complete validated response, not a truncated list.
		// Keep names within the same bound as config.SourceFromProto;
		// getJSON bounds the complete catalog response to 2 MiB.
		if len(name) > 4<<10 || strings.ContainsAny(name, "\x00\r\n") {
			return nil, probeError{code: "invalid_response"}
		}
		if _, exists := seen[name]; exists {
			continue
		}
		seen[name] = struct{}{}
		models = append(models, name)
	}
	if len(models) == 0 {
		return nil, probeError{code: "models_unavailable"}
	}
	slices.Sort(models)
	return models, nil
}

func modelItems(root any) []any {
	if items, ok := root.([]any); ok {
		return items
	}
	object, ok := root.(map[string]any)
	if !ok {
		return nil
	}
	for _, key := range []string{"data", "models"} {
		if items, ok := object[key].([]any); ok {
			return items
		}
	}
	return nil
}

func modelName(value any) string {
	if text, ok := value.(string); ok {
		return strings.TrimSpace(text)
	}
	object, ok := value.(map[string]any)
	if !ok {
		return ""
	}
	for _, key := range []string{"id", "name"} {
		if text, ok := object[key].(string); ok {
			if trimmed := strings.TrimSpace(text); trimmed != "" {
				return trimmed
			}
		}
	}
	return ""
}

type openCodeGoEnvelope struct {
	Usage struct {
		Rolling openCodeGoWindow `json:"rolling"`
		Weekly  openCodeGoWindow `json:"weekly"`
		Monthly openCodeGoWindow `json:"monthly"`
	} `json:"usage"`
}

type openCodeGoWindow struct {
	Status   string  `json:"status"`
	Percent  float64 `json:"percent"`
	ResetsAt string  `json:"resetsAt"`
}

func parseOpenCodeGoQuota(body []byte) ([]*gatewayv1.QuotaMetric, error) {
	var envelope openCodeGoEnvelope
	if err := json.Unmarshal(body, &envelope); err != nil {
		return nil, probeError{code: "invalid_quota_response"}
	}
	windows := []struct {
		value  openCodeGoWindow
		window gatewayv1.QuotaWindow
	}{
		{envelope.Usage.Rolling, gatewayv1.QuotaWindow_QUOTA_WINDOW_FIVE_HOUR},
		{envelope.Usage.Weekly, gatewayv1.QuotaWindow_QUOTA_WINDOW_SEVEN_DAY},
		{envelope.Usage.Monthly, gatewayv1.QuotaWindow_QUOTA_WINDOW_MONTHLY},
	}
	metrics := make([]*gatewayv1.QuotaMetric, 0, len(windows))
	for _, item := range windows {
		remaining, err := openCodeGoRemaining(item.value)
		if err != nil {
			return nil, err
		}
		metrics = append(metrics, &gatewayv1.QuotaMetric{
			Kind:          gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_REMAINING_PERCENT,
			Window:        item.window,
			AmountDecimal: strconv.FormatFloat(remaining, 'f', -1, 64),
		})
	}
	return metrics, nil
}

func openCodeGoRemaining(window openCodeGoWindow) (float64, error) {
	if window.Status != "ok" && window.Status != "rate-limited" {
		return 0, probeError{code: "invalid_quota_response"}
	}
	if window.Percent < 0 || window.Percent > 100 {
		return 0, probeError{code: "invalid_quota_response"}
	}
	if len(window.ResetsAt) == 0 || len(window.ResetsAt) > 64 {
		return 0, probeError{code: "invalid_quota_response"}
	}
	if _, err := time.Parse(time.RFC3339Nano, window.ResetsAt); err != nil {
		return 0, probeError{code: "invalid_quota_response"}
	}
	if window.Status == "rate-limited" {
		return 0, nil
	}
	remaining, err := strconv.ParseFloat(strconv.FormatFloat(100-window.Percent, 'f', 2, 64), 64)
	if err != nil {
		return 0, probeError{code: "invalid_quota_response"}
	}
	return remaining, nil
}

type probeError struct{ code string }

func (err probeError) Error() string { return err.code }

func statusError(status int) error {
	switch status {
	case http.StatusUnauthorized, http.StatusForbidden:
		return probeError{code: "authentication_failed"}
	case http.StatusTooManyRequests:
		return probeError{code: "rate_limited"}
	case http.StatusNotFound:
		return probeError{code: "endpoint_not_found"}
	default:
		if status >= 500 {
			return probeError{code: "upstream_unavailable"}
		}
		return probeError{code: "request_rejected"}
	}
}

func publicError(err error) (string, string) {
	var policy endpoint.Error
	if errors.As(err, &policy) {
		return string(policy), policy.Message(false)
	}
	var typed probeError
	if !errors.As(err, &typed) {
		return "probe_failed", "无法读取服务状态"
	}
	message := map[string]string{
		"invalid_endpoint":       "API 地址无效",
		"network_unavailable":    "无法连接 API 服务",
		"authentication_failed":  "Key 验证失败",
		"rate_limited":           "请求过于频繁，请稍后再试",
		"endpoint_not_found":     "服务未提供所需接口",
		"upstream_unavailable":   "API 服务暂时不可用",
		"request_rejected":       "API 服务拒绝了请求",
		"response_too_large":     "API 返回内容过大",
		"invalid_response":       "API 返回内容无法识别",
		"models_unavailable":     "没有读取到可用模型",
		"invalid_quota_response": "额度数据无法识别",
		"quota_unsupported":      "此 API 服务暂不支持额度读取",
		"quota_not_entitled":     "API Key 有效，账号未开通订阅",
	}[typed.code]
	if message == "" {
		message = "无法读取服务状态"
	}
	return typed.code, message
}

func elapsedMilliseconds(start time.Time, end time.Time) uint32 {
	duration := end.Sub(start)
	if duration < 0 {
		return 0
	}
	value := duration.Milliseconds()
	if value > int64(^uint32(0)) {
		return ^uint32(0)
	}
	return uint32(value)
}
