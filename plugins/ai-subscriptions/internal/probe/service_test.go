package probe

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
)

type roundTripFunc func(*http.Request) (*http.Response, error)

func (function roundTripFunc) RoundTrip(request *http.Request) (*http.Response, error) {
	return function(request)
}

func TestProbeReadsModelsAndOfficialOpenCodeGoQuotaPerKey(t *testing.T) {
	t.Parallel()
	requests := make([]string, 0, 2)
	var requestsMutex sync.Mutex
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		requestsMutex.Lock()
		requests = append(requests, request.URL.String())
		requestsMutex.Unlock()
		if got := request.Header.Get("Authorization"); got != "Bearer top-secret-value" {
			t.Fatalf("Authorization = %q", got)
		}
		if request.Header.Get("Cookie") != "" {
			t.Fatal("probe forwarded a Cookie header")
		}
		switch request.URL.Path {
		case "/zen/go/v1/models":
			return jsonResponse(`{"data":[{"id":"kimi-k3"},{"id":"kimi-k3"},{"id":"glm-5"}]}`), nil
		case "/zen/go/v1/usage":
			return jsonResponse(`{"usage":{"rolling":{"status":"ok","percent":12.5,"resetsAt":"2026-08-28T14:00:00.000Z"},"weekly":{"status":"ok","percent":40,"resetsAt":"2026-09-01T00:00:00.000Z"},"monthly":{"status":"rate-limited","percent":99.2,"resetsAt":"2026-09-28T00:00:00.000Z"}}}`), nil
		default:
			t.Fatalf("unexpected path %q", request.URL.Path)
			return nil, nil
		}
	})}
	service := NewServiceWithClient(client, func() time.Time {
		return time.Date(2026, 8, 28, 12, 0, 0, 0, time.UTC)
	})

	result := service.Probe(context.Background(), openCodeSource(t), true)
	if !result.GetReachable() {
		t.Fatalf("reachable = false, error = %s", result.GetErrorCode())
	}
	if got := strings.Join(result.GetModels(), ","); got != "glm-5,kimi-k3" {
		t.Fatalf("models = %q", got)
	}
	if len(result.GetQuota()) != 3 {
		t.Fatalf("quota count = %d", len(result.GetQuota()))
	}
	wantAmounts := []string{"87.5", "60", "0"}
	for index, metric := range result.GetQuota() {
		if metric.GetKind() != gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_REMAINING_PERCENT {
			t.Fatalf("quota[%d] kind = %v", index, metric.GetKind())
		}
		if metric.GetAmountDecimal() != wantAmounts[index] {
			t.Fatalf("quota[%d] amount = %q", index, metric.GetAmountDecimal())
		}
	}
	if len(requests) != 2 || !slices.Contains(requests, "https://opencode.ai/zen/go/v1/usage") {
		t.Fatalf("requests = %#v", requests)
	}
	if strings.Contains(strings.Join(requests, " "), "top-secret-value") {
		t.Fatal("secret appeared in a request URL")
	}
}

func TestProbeNeverReadsOpenCodeQuotaFromLookalikeHost(t *testing.T) {
	t.Parallel()
	requestCount := 0
	requestedPaths := make([]string, 0, 8)
	var requestsMutex sync.Mutex
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		requestsMutex.Lock()
		requestCount++
		requestedPaths = append(requestedPaths, request.URL.Path)
		requestsMutex.Unlock()
		if request.URL.Path == "/zen/go/v1/models" {
			return jsonResponse(`{"models":["kimi-k3"]}`), nil
		}
		return statusJSONResponse(http.StatusNotFound, `{}`), nil
	})}
	service := NewServiceWithClient(client, time.Now)
	source := openCodeSource(t)
	source.BaseURL.Host = "opencode.example"

	result := service.Probe(context.Background(), source, true)
	if !result.GetReachable() || requestCount < 2 {
		t.Fatalf("reachable = %v, requests = %d", result.GetReachable(), requestCount)
	}
	if len(result.GetQuota()) != 0 {
		t.Fatalf("lookalike quota = %#v", result.GetQuota())
	}
	if !slices.Contains(requestedPaths, "/v1/usage") {
		t.Fatalf("generic same-origin discovery did not run: %#v", requestedPaths)
	}
}

func TestProbeRejectsMalformedOpenCodeQuotaWithoutDiscardingModels(t *testing.T) {
	t.Parallel()
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		if strings.HasSuffix(request.URL.Path, "/models") {
			return jsonResponse(`{"data":[{"id":"kimi-k3"}]}`), nil
		}
		return jsonResponse(`{"usage":{"rolling":{"status":"ok","percent":10,"resetsAt":"not-a-time"},"weekly":{},"monthly":{}}}`), nil
	})}
	service := NewServiceWithClient(client, time.Now)

	result := service.Probe(context.Background(), openCodeSource(t), true)
	if !result.GetReachable() || len(result.GetModels()) != 1 {
		t.Fatalf("model probe was discarded: %#v", result)
	}
	if result.GetQuotaErrorCode() != "invalid_quota_response" || len(result.GetQuota()) != 0 {
		t.Fatalf("quota failure = %q, quota = %#v", result.GetQuotaErrorCode(), result.GetQuota())
	}
}

func TestProbeOpenCodeGoWithoutSubscriptionIsNotEntitledNotAuthFailure(t *testing.T) {
	t.Parallel()
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		if strings.HasSuffix(request.URL.Path, "/models") {
			return jsonResponse(`{"data":[{"id":"kimi-k3"}]}`), nil
		}
		return statusJSONResponse(http.StatusForbidden, `{"error":"forbidden"}`), nil
	})}
	service := NewServiceWithClient(client, time.Now)

	result := service.Probe(context.Background(), openCodeSource(t), true)
	if !result.GetReachable() || len(result.GetModels()) != 1 {
		t.Fatalf("model probe was discarded: %#v", result)
	}
	// 有效 Key 未开通 Go 订阅：计划事实，不是凭据失败，Key 仍可读模型目录。
	if result.GetQuotaErrorCode() != "quota_not_entitled" || result.GetQuotaErrorMessage() != "API Key 有效，账号未开通订阅" {
		t.Fatalf("quota failure = %q %q", result.GetQuotaErrorCode(), result.GetQuotaErrorMessage())
	}
	if len(result.GetQuota()) != 0 {
		t.Fatalf("quota = %#v", result.GetQuota())
	}
}

func TestProbeOpenCodeGoOtherForbiddenPathKeepsStatusMapping(t *testing.T) {
	t.Parallel()
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		if strings.HasSuffix(request.URL.Path, "/models") {
			return jsonResponse(`{"data":[{"id":"kimi-k3"}]}`), nil
		}
		return statusJSONResponse(http.StatusTooManyRequests, `{}`), nil
	})}
	service := NewServiceWithClient(client, time.Now)

	result := service.Probe(context.Background(), openCodeSource(t), true)
	if result.GetQuotaErrorCode() != "rate_limited" {
		t.Fatalf("quota failure = %q", result.GetQuotaErrorCode())
	}
}

func TestProbeDoesNotEchoSecretInPublicErrors(t *testing.T) {
	t.Parallel()
	client := &http.Client{Transport: roundTripFunc(func(_ *http.Request) (*http.Response, error) {
		return &http.Response{
			StatusCode: http.StatusUnauthorized,
			Body:       io.NopCloser(strings.NewReader(`{"error":"top-secret-value"}`)),
			Header:     make(http.Header),
		}, nil
	})}
	service := NewServiceWithClient(client, time.Now)

	result := service.Probe(context.Background(), openCodeSource(t), false)
	if result.GetErrorCode() != "authentication_failed" {
		t.Fatalf("error code = %q", result.GetErrorCode())
	}
	if strings.Contains(result.GetErrorMessage(), "top-secret-value") {
		t.Fatal("secret appeared in a public error")
	}
}

func TestProbeUsesAnthropicModelContract(t *testing.T) {
	t.Parallel()
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		if request.URL.String() != "https://api.anthropic.com/v1/models" {
			t.Fatalf("URL = %q", request.URL.String())
		}
		if request.Header.Get("x-api-key") != "top-secret-value" || request.Header.Get("anthropic-version") != "2023-06-01" {
			t.Fatalf("headers = %#v", request.Header)
		}
		if request.Header.Get("Authorization") != "" {
			t.Fatal("Anthropic probe sent a bearer header")
		}
		return jsonResponse(`{"data":[{"id":"claude-sonnet"}]}`), nil
	})}
	service := NewServiceWithClient(client, time.Now)
	result := service.Probe(context.Background(), protocolSource(t, config.ProtocolAnthropic, "https://api.anthropic.com/v1"), false)
	if !result.GetReachable() || strings.Join(result.GetModels(), ",") != "claude-sonnet" {
		t.Fatalf("result = %#v", result)
	}
}

func TestProbeUsesGeminiModelContractAndNormalizesNames(t *testing.T) {
	t.Parallel()
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		if request.URL.String() != "https://generativelanguage.googleapis.com/v1beta/models" {
			t.Fatalf("URL = %q", request.URL.String())
		}
		if request.Header.Get("x-goog-api-key") != "top-secret-value" || request.Header.Get("Authorization") != "" {
			t.Fatalf("headers = %#v", request.Header)
		}
		return jsonResponse(`{"models":[{"name":"models/gemini-3-flash"},{"name":"gemini-3-flash"},{"name":"models/gemini-3-pro"}]}`), nil
	})}
	service := NewServiceWithClient(client, time.Now)
	result := service.Probe(context.Background(), protocolSource(t, config.ProtocolGemini, "https://generativelanguage.googleapis.com/v1beta"), false)
	if !result.GetReachable() || strings.Join(result.GetModels(), ",") != "gemini-3-flash,gemini-3-pro" {
		t.Fatalf("result = %#v", result)
	}
}

func TestProbeReturnsCompleteLargeModelCatalogs(t *testing.T) {
	t.Parallel()
	for _, count := range []int{201, 500} {
		t.Run(fmt.Sprint(count), func(t *testing.T) {
			want := make([]string, count)
			for index := range want {
				want[index] = fmt.Sprintf("model-%03d", index)
			}
			input := slices.Clone(want)
			slices.Reverse(input)
			input = append(input, " model-000 ", want[count-1])
			body, err := json.Marshal(map[string][]string{"models": input})
			if err != nil {
				t.Fatal(err)
			}
			result := probeModelCatalog(t, string(body))
			if !result.GetReachable() || !slices.Equal(result.GetModels(), want) {
				t.Fatalf("catalog reachable = %v, count = %d; want all %d sorted unique models (error %q)",
					result.GetReachable(), len(result.GetModels()), count, result.GetErrorCode())
			}
		})
	}
}

func TestProbePreservesModelNamesWithinRouteContract(t *testing.T) {
	t.Parallel()
	for _, name := range []string{strings.Repeat("m", 257), strings.Repeat("m", 4<<10), strings.Repeat("模", 1_365)} {
		t.Run(fmt.Sprint(len(name)), func(t *testing.T) {
			body, err := json.Marshal(map[string][]string{"models": {name}})
			if err != nil {
				t.Fatal(err)
			}
			result := probeModelCatalog(t, string(body))
			if !result.GetReachable() || !slices.Equal(result.GetModels(), []string{name}) {
				t.Fatalf("model with %d bytes was not preserved (error %q)", len(name), result.GetErrorCode())
			}
		})
	}
}

func TestProbeRejectsInvalidModelNamesWithoutReturningPartialCatalog(t *testing.T) {
	t.Parallel()
	for _, test := range []struct {
		name  string
		model string
	}{
		{name: "nul", model: "model\x00name"},
		{name: "carriage-return", model: "model\rname"},
		{name: "line-feed", model: "model\nname"},
		{name: "too-long", model: strings.Repeat("m", (4<<10)+1)},
		{name: "utf8-byte-limit", model: strings.Repeat("模", 1_366)},
	} {
		t.Run(test.name, func(t *testing.T) {
			body, err := json.Marshal(map[string][]string{"models": {"valid-model", test.model, "another-valid-model"}})
			if err != nil {
				t.Fatal(err)
			}
			result := probeModelCatalog(t, string(body))
			if result.GetReachable() || len(result.GetModels()) != 0 || result.GetErrorCode() != "invalid_response" {
				t.Fatalf("invalid catalog accepted: reachable = %v, models = %d, error = %q",
					result.GetReachable(), len(result.GetModels()), result.GetErrorCode())
			}
		})
	}
}

func TestProbeRejectsInvalidUTF8Catalog(t *testing.T) {
	t.Parallel()
	result := probeModelCatalog(t, "{\"models\":[\"valid-model\",\"invalid-\xff-model\"]}")
	if result.GetReachable() || len(result.GetModels()) != 0 || result.GetErrorCode() != "invalid_response" {
		t.Fatalf("invalid UTF-8 catalog was returned as success: %#v", result)
	}
}

func TestProbeKeepsModelCatalogResponseBound(t *testing.T) {
	t.Parallel()
	body := `{"models":["valid-model"]}`
	body += strings.Repeat(" ", maximumResponseBytes-len(body)+1)
	result := probeModelCatalog(t, body)
	if result.GetReachable() || len(result.GetModels()) != 0 || result.GetErrorCode() != "response_too_large" {
		t.Fatalf("oversized catalog was returned as success: %#v", result)
	}
}

func probeModelCatalog(t *testing.T, body string) *gatewayv1.ProbeSourceResponse {
	t.Helper()
	client := &http.Client{Transport: roundTripFunc(func(_ *http.Request) (*http.Response, error) {
		return jsonResponse(body), nil
	})}
	return NewServiceWithClient(client, time.Now).Probe(context.Background(), openCodeSource(t), false)
}

func openCodeSource(t *testing.T) config.Source {
	t.Helper()
	raw := &gatewayv1.UpstreamSource{
		Id:            "credential-one",
		DisplayName:   "OpenCode · Key 1",
		BaseUrl:       "https://opencode.ai/zen/go/v1",
		ApiKey:        "top-secret-value",
		UpstreamModel: "kimi-k3",
		Protocol:      gatewayv1.UpstreamProtocol_UPSTREAM_PROTOCOL_OPENAI,
	}
	source, err := config.SourceFromProto(raw)
	if err != nil {
		t.Fatalf("SourceFromProto() error = %v", err)
	}
	return source
}

func protocolSource(t *testing.T, protocol config.Protocol, baseURL string) config.Source {
	t.Helper()
	parsed, err := url.Parse(baseURL)
	if err != nil {
		t.Fatal(err)
	}
	return config.Source{
		ID: "credential-one", DisplayName: "Key 1", BaseURL: parsed,
		APIKey: "top-secret-value", UpstreamModel: "model", Protocol: protocol,
	}
}

func jsonResponse(value string) *http.Response {
	return statusJSONResponse(http.StatusOK, value)
}

func statusJSONResponse(status int, value string) *http.Response {
	return &http.Response{
		StatusCode: status,
		Body:       io.NopCloser(strings.NewReader(value)),
		Header:     http.Header{"Content-Type": []string{"application/json"}},
	}
}

func TestRejectAmbiguousOrSensitiveResponses(t *testing.T) {
	for _, body := range []string{`{"balance":6} {}`, `{"balance":6} trailing`, "{\"balance\":1,\"note\":\"\xff\"}"} {
		if _, err := decodeQuotaObject([]byte(body)); err == nil {
			t.Error("accepted malformed quota document")
		}
	}
	for _, body := range []string{`{"data":["valid"]} {}`, `{"success":false,"data":["valid"]}`, `{"code":"access_denied","data":["valid"]}`, `{"data":[{"id":"echo-top-secret-value"}]}`, `{"data":[{"id":"echo-top-secret-\u0076alue"}]}`} {
		client := &http.Client{Transport: roundTripFunc(func(_ *http.Request) (*http.Response, error) {
			return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(body))}, nil
		})}
		svc := NewServiceWithClient(client, time.Now)
		if models, err := svc.readModels(context.Background(), openCodeSource(t)); err == nil || len(models) > 0 {
			t.Error("untrusted catalog was returned")
		}
	}
}

func TestNumericQuotaInputsMatchLocalReaders(t *testing.T) {
	for _, invalid := range []string{"1_0", "0x1.8p2"} {
		if _, ok := parseQuotaNumber(invalid); ok {
			t.Error("non-decimal quota accepted")
		}
	}
	if _, err := parseOpenKodoQuota([]byte(`{"data":{"success":false,"credits_included_micros":10,"credits_remaining_micros":8}}`)); err == nil {
		t.Error("failed subscription marked available")
	}
}
