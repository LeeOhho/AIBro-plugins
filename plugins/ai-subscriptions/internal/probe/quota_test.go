package probe

import (
	"context"
	"net/http"
	"net/url"
	"reflect"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
)

func TestProbeReadsOfficialDeepSeekBalancePerKey(t *testing.T) {
	t.Parallel()
	requests := make([]string, 0, 2)
	var requestsMutex sync.Mutex
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		requestsMutex.Lock()
		requests = append(requests, request.URL.String())
		requestsMutex.Unlock()
		if request.Header.Get("Authorization") != "Bearer top-secret-value" {
			t.Fatalf("Authorization = %q", request.Header.Get("Authorization"))
		}
		switch request.URL.Path {
		case "/v1/models":
			return jsonResponse(`{"data":[{"id":"deepseek-chat"}]}`), nil
		case "/user/balance":
			return jsonResponse(`{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"39.06"}]}`), nil
		default:
			t.Fatalf("unexpected path %q", request.URL.Path)
			return nil, nil
		}
	})}
	service := NewServiceWithClient(client, time.Now)

	result := service.Probe(context.Background(), protocolSource(t, config.ProtocolOpenAI, "https://api.deepseek.com/v1"), true)
	if !result.GetReachable() || result.GetQuotaErrorCode() != "" {
		t.Fatalf("result = %#v", result)
	}
	if len(result.GetQuota()) != 1 || result.GetQuota()[0].GetKind() != gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY {
		t.Fatalf("quota = %#v", result.GetQuota())
	}
	if got := result.GetQuota()[0]; got.GetAmountDecimal() != "39.06" || got.GetCurrency() != "CNY" {
		t.Fatalf("money quota = %#v", got)
	}
	slices.Sort(requests)
	if !reflect.DeepEqual(requests, []string{"https://api.deepseek.com/user/balance", "https://api.deepseek.com/v1/models"}) {
		t.Fatalf("requests = %#v", requests)
	}
}

func TestProbeDiscoversSub2APIBalanceAndWindows(t *testing.T) {
	t.Parallel()
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		if request.Header.Get("Authorization") != "Bearer top-secret-value" || request.Header.Get("Cookie") != "" {
			t.Fatalf("headers = %#v", request.Header)
		}
		switch request.URL.Path {
		case "/v1/models":
			return jsonResponse(`{"data":[{"id":"gpt-5.4"}]}`), nil
		case "/v1/usage":
			return jsonResponse(`{"mode":"quota_limited","isValid":true,"remaining":"499.97","unit":"USD","rate_limits":[{"window":"5h","limit":100,"remaining":75},{"window":"7d","limit":200,"remaining":110}]}`), nil
		default:
			return statusJSONResponse(http.StatusNotFound, `{}`), nil
		}
	})}
	service := NewServiceWithClient(client, time.Now)

	result := service.Probe(context.Background(), protocolSource(t, config.ProtocolOpenAI, "https://relay.example/v1"), true)
	if result.GetQuotaErrorCode() != "" || len(result.GetQuota()) != 3 {
		t.Fatalf("quota result = %#v", result)
	}
	wantKinds := []gatewayv1.QuotaMetricKind{
		gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_REMAINING_PERCENT,
		gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_REMAINING_PERCENT,
		gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY,
	}
	for index, want := range wantKinds {
		if result.GetQuota()[index].GetKind() != want {
			t.Fatalf("quota[%d] = %#v", index, result.GetQuota()[index])
		}
	}
	if result.GetQuota()[0].GetAmountDecimal() != "75" || result.GetQuota()[1].GetAmountDecimal() != "55" {
		t.Fatalf("window quota = %#v", result.GetQuota())
	}
	if money := result.GetQuota()[2]; money.GetAmountDecimal() != "499.97" || money.GetCurrency() != "USD" {
		t.Fatalf("money quota = %#v", money)
	}
}

func TestProbeParsesNestedQuotaFromObservedCompatibleUsageShape(t *testing.T) {
	t.Parallel()
	metrics, err := parseSub2APIQuota([]byte(`{
		"status":"ok","isValid":true,"remaining":42.5,"unit":"USD",
		"usage":{"total":{"requests":18,"total_tokens":2048}},
		"quota":{"limit":100,"used":57.5,"remaining":42.5,"unit":"USD"},
		"daily_usage":[{"date":"2026-08-30","requests":3}]
	}`))
	if err != nil || len(metrics) != 1 {
		t.Fatalf("metrics = %#v, err = %v", metrics, err)
	}
	if metric := metrics[0]; metric.GetKind() != gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY ||
		metric.GetAmountDecimal() != "42.5" || metric.GetCurrency() != "USD" {
		t.Fatalf("metric = %#v", metric)
	}
}

func TestProbeParsesObservedCompatibleBalanceShape(t *testing.T) {
	t.Parallel()
	metrics, err := parseDeepSeekQuota([]byte(`{"balance":123.75,"is_active":true,"unit":"credits"}`))
	if err != nil || len(metrics) != 1 {
		t.Fatalf("metrics = %#v, err = %v", metrics, err)
	}
	if metric := metrics[0]; metric.GetKind() != gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_POINTS ||
		metric.GetAmountDecimal() != "123.75" {
		t.Fatalf("metric = %#v", metric)
	}
}

func TestProbeDiscoversCurrentNewAPIKeyQuota(t *testing.T) {
	t.Parallel()
	requestedPaths := make([]string, 0, 2)
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		if request.URL.Path != "/v1/models" {
			requestedPaths = append(requestedPaths, request.URL.Path)
		}
		switch request.URL.Path {
		case "/v1/models":
			return jsonResponse(`{"data":[{"id":"gpt-5.4"}]}`), nil
		case "/v1/usage":
			return statusJSONResponse(http.StatusNotFound, `{}`), nil
		case "/api/usage/token":
			return jsonResponse(`{"code":true,"message":"ok","data":{"object":"token_usage","total_granted":1000000,"total_used":12345,"total_available":987655}}`), nil
		default:
			return statusJSONResponse(http.StatusNotFound, `{}`), nil
		}
	})}
	service := NewServiceWithClient(client, time.Now)

	result := service.Probe(context.Background(), protocolSource(t, config.ProtocolOpenAI, "https://new-api.example/v1"), true)
	if result.GetQuotaErrorCode() != "" || len(result.GetQuota()) != 1 {
		t.Fatalf("quota result = %#v", result)
	}
	metric := result.GetQuota()[0]
	if metric.GetKind() != gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_QUANTITY ||
		metric.GetAmountDecimal() != "987655" || metric.GetUnit() != "额度" {
		t.Fatalf("metric = %#v", metric)
	}
	if strings.Join(requestedPaths, ",") != "/v1/usage,/api/usage/token" {
		t.Fatalf("paths = %#v", requestedPaths)
	}
	if result.GetQuotaBackend() != gatewayv1.QuotaBackend_QUOTA_BACKEND_NEW_API_TOKEN_USAGE ||
		result.GetQuotaEndpointPath() != "/api/usage/token" {
		t.Fatalf("quota evidence = %s %q", result.GetQuotaBackend(), result.GetQuotaEndpointPath())
	}
}

func TestProbeTriesPersistedQuotaHintBeforeGenericDiscovery(t *testing.T) {
	t.Parallel()
	requestedPaths := make([]string, 0, 1)
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		if request.URL.Path != "/v1/models" {
			requestedPaths = append(requestedPaths, request.URL.Path)
		}
		switch request.URL.Path {
		case "/v1/models":
			return jsonResponse(`{"data":[{"id":"gpt-5.4"}]}`), nil
		case "/api/user/self":
			return jsonResponse(`{"success":true,"data":{"quota":1000000,"used_quota":125000}}`), nil
		default:
			t.Fatalf("unexpected path %q", request.URL.Path)
			return nil, nil
		}
	})}
	service := NewServiceWithClient(client, time.Now)

	result := service.ProbeWithQuotaHint(
		context.Background(),
		protocolSource(t, config.ProtocolOpenAI, "https://new-api.example/v1"),
		true,
		&gatewayv1.QuotaProbeHint{
			Backend:      gatewayv1.QuotaBackend_QUOTA_BACKEND_NEW_API_TOKEN_USAGE,
			EndpointPath: "/api/user/self",
		},
	)
	if result.GetQuotaErrorCode() != "" || len(result.GetQuota()) != 1 {
		t.Fatalf("quota result = %#v", result)
	}
	if got := result.GetQuota()[0]; got.GetAmountDecimal() != "875000" {
		t.Fatalf("quota = %#v", got)
	}
	if !reflect.DeepEqual(requestedPaths, []string{"/api/user/self"}) {
		t.Fatalf("paths = %#v", requestedPaths)
	}
}

func TestProbeReadsOfficialMiniMaxPlanWindows(t *testing.T) {
	t.Parallel()
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		switch request.URL.Path {
		case "/v1/models":
			return jsonResponse(`{"data":[{"id":"MiniMax-M2.5"}]}`), nil
		case "/v1/token_plan/remains":
			return jsonResponse(`{"base_resp":{"status_code":0},"model_remains":[{"model_name":"general","current_interval_remaining_percent":82.4,"current_weekly_remaining_percent":61.5}]}`), nil
		default:
			t.Fatalf("unexpected path %q", request.URL.Path)
			return nil, nil
		}
	})}
	service := NewServiceWithClient(client, time.Now)

	result := service.Probe(
		context.Background(),
		protocolSource(t, config.ProtocolOpenAI, "https://api.minimaxi.com/v1"),
		true,
	)
	if result.GetQuotaErrorCode() != "" || len(result.GetQuota()) != 2 {
		t.Fatalf("quota result = %#v", result)
	}
	if result.GetQuota()[0].GetAmountDecimal() != "82" || result.GetQuota()[1].GetAmountDecimal() != "62" {
		t.Fatalf("quota = %#v", result.GetQuota())
	}
	if result.GetQuotaBackend() != gatewayv1.QuotaBackend_QUOTA_BACKEND_MINIMAX_TOKEN_PLAN ||
		result.GetQuotaEndpointPath() != "/v1/token_plan/remains" {
		t.Fatalf("quota evidence = %s %q", result.GetQuotaBackend(), result.GetQuotaEndpointPath())
	}
}

func TestProbeReadsOfficialMiniMaxChinaDomainPlanWindows(t *testing.T) {
	t.Parallel()
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		switch request.URL.Path {
		case "/v1/models":
			return jsonResponse(`{"data":[{"id":"MiniMax-M2.5"}]}`), nil
		case "/v1/token_plan/remains":
			return jsonResponse(`{"base_resp":{"status_code":0},"model_remains":[{"model_name":"general","current_interval_remaining_percent":73.6,"current_weekly_remaining_percent":41.2}]}`), nil
		default:
			t.Fatalf("unexpected path %q", request.URL.Path)
			return nil, nil
		}
	})}
	service := NewServiceWithClient(client, time.Now)

	// 国内站 api.minimax.cn 与国际站共用同一套 token_plan 额度接口。
	result := service.Probe(
		context.Background(),
		protocolSource(t, config.ProtocolOpenAI, "https://api.minimax.cn/v1"),
		true,
	)
	if result.GetQuotaErrorCode() != "" || len(result.GetQuota()) != 2 {
		t.Fatalf("quota result = %#v", result)
	}
	if result.GetQuota()[0].GetAmountDecimal() != "74" || result.GetQuota()[1].GetAmountDecimal() != "41" {
		t.Fatalf("quota = %#v", result.GetQuota())
	}
	if result.GetQuotaBackend() != gatewayv1.QuotaBackend_QUOTA_BACKEND_MINIMAX_TOKEN_PLAN ||
		result.GetQuotaEndpointPath() != "/v1/token_plan/remains" {
		t.Fatalf("quota evidence = %s %q", result.GetQuotaBackend(), result.GetQuotaEndpointPath())
	}
}

func TestProbeReadsCreditsFromCompatibleBalanceEndpoint(t *testing.T) {
	t.Parallel()
	metrics, err := parseDeepSeekQuota([]byte(`{"is_active":true,"balance":4995202,"unit":"credits"}`))
	if err != nil || len(metrics) != 1 {
		t.Fatalf("metrics = %#v, err = %v", metrics, err)
	}
	if metrics[0].GetKind() != gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_POINTS || metrics[0].GetAmountDecimal() != "4995202" {
		t.Fatalf("metric = %#v", metrics[0])
	}
}

func TestQuotaSuccessNeverMasqueradesAsAConnectionSuccess(t *testing.T) {
	t.Parallel()
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		switch request.URL.Path {
		case "/v1/models":
			return statusJSONResponse(http.StatusUnauthorized, `{}`), nil
		case "/user/balance":
			return jsonResponse(`{"is_available":true,"balance_infos":[{"currency":"CNY","total_balance":"8.50"}]}`), nil
		default:
			return statusJSONResponse(http.StatusNotFound, `{}`), nil
		}
	})}
	service := NewServiceWithClient(client, time.Now)

	result := service.Probe(context.Background(), protocolSource(t, config.ProtocolOpenAI, "https://api.deepseek.com/v1"), true)
	if result.GetReachable() || result.GetErrorCode() != "authentication_failed" {
		t.Fatalf("connection result = %#v", result)
	}
	if len(result.GetQuota()) != 1 || result.GetQuota()[0].GetAmountDecimal() != "8.5" {
		t.Fatalf("quota result = %#v", result.GetQuota())
	}
}

func TestProbeMarksUnrecognizedQuotaAsUnsupportedWithoutDiscardingModels(t *testing.T) {
	t.Parallel()
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		if strings.HasSuffix(request.URL.Path, "/models") {
			return jsonResponse(`{"data":[{"id":"qwen-max"}]}`), nil
		}
		return statusJSONResponse(http.StatusNotFound, `{}`), nil
	})}
	service := NewServiceWithClient(client, time.Now)

	result := service.Probe(context.Background(), protocolSource(t, config.ProtocolOpenAI, "https://dashscope.example/v1"), true)
	if !result.GetReachable() || strings.Join(result.GetModels(), ",") != "qwen-max" {
		t.Fatalf("model result = %#v", result)
	}
	if result.GetQuotaErrorCode() != "quota_unsupported" || len(result.GetQuota()) != 0 {
		t.Fatalf("quota result = %#v", result)
	}
}

func TestQuotaTargetsPreserveDeploymentPrefixAndNeverCopyQuery(t *testing.T) {
	t.Parallel()
	base, err := url.Parse("https://relay.example/team/openai/v1?api_key=must-not-copy")
	if err != nil {
		t.Fatal(err)
	}
	targets := quotaTargets(base, "/v1/usage")
	got := make([]string, 0, len(targets))
	for _, target := range targets {
		got = append(got, target.String())
	}
	want := []string{"https://relay.example/team/openai/v1/usage", "https://relay.example/v1/usage"}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("targets = %#v", got)
	}
}

func TestQuotaTargetsPreserveRequiredTrailingSlash(t *testing.T) {
	t.Parallel()
	base, err := url.Parse("https://relay.example/team/openai/v1")
	if err != nil {
		t.Fatal(err)
	}
	targets := quotaTargets(base, "/api/usage/token/")
	got := make([]string, 0, len(targets))
	for _, target := range targets {
		got = append(got, target.String())
	}
	want := []string{
		"https://relay.example/team/openai/api/usage/token/",
		"https://relay.example/api/usage/token/",
	}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("targets = %#v", got)
	}
}

func TestProbeReadsOfficialOpenKodoPlanWindows(t *testing.T) {
	t.Parallel()
	var seenUsageURL string
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		if request.URL.Path == "/v1/models" {
			return jsonResponse(`{"data":[{"id":"claude-opus-5-5"},{"id":"claude-sonnet-5-5"}]}`), nil
		}
		if request.URL.Path == "/api/plugin/usage" {
			seenUsageURL = request.URL.String()
			return jsonResponse(`{
				"plan": "pro",
				"credits_included_micros": 250000000,
				"credits_remaining_micros": 200000000,
				"credits_per_5h_micros": 50000000,
				"cost_5h_micros": 10000000,
				"credits_per_week_micros": 100000000,
				"cost_7d_micros": 25000000
			}`), nil
		}
		return statusJSONResponse(http.StatusNotFound, `{}`), nil
	})}
	service := NewServiceWithClient(client, time.Now)

	result := service.Probe(context.Background(), protocolSource(t, config.ProtocolOpenAI, "https://api.openkodo.dev/v1"), true)
	if !result.GetReachable() || result.GetQuotaErrorCode() != "" {
		t.Fatalf("unexpected openkodo probe result: %#v", result)
	}
	if seenUsageURL != "https://api.openkodo.dev/api/plugin/usage" {
		t.Fatalf("expected official openkodo usage URL, got %q", seenUsageURL)
	}
	if len(result.GetQuota()) != 3 {
		t.Fatalf("expected 3 rolling windows (5h, 7d, monthly), got %#v", result.GetQuota())
	}
	if result.GetQuota()[0].GetWindow() != gatewayv1.QuotaWindow_QUOTA_WINDOW_FIVE_HOUR || result.GetQuota()[0].GetAmountDecimal() != "80" {
		t.Fatalf("unexpected 5h window: %#v", result.GetQuota()[0])
	}
	if result.GetQuota()[1].GetWindow() != gatewayv1.QuotaWindow_QUOTA_WINDOW_SEVEN_DAY || result.GetQuota()[1].GetAmountDecimal() != "75" {
		t.Fatalf("unexpected 7d window: %#v", result.GetQuota()[1])
	}
	if result.GetQuota()[2].GetWindow() != gatewayv1.QuotaWindow_QUOTA_WINDOW_MONTHLY || result.GetQuota()[2].GetAmountDecimal() != "80" {
		t.Fatalf("unexpected monthly window: %#v", result.GetQuota()[2])
	}
}

func TestProbeReadsOpenKodoWelcomeCreditsAndRequestWindow(t *testing.T) {
	t.Parallel()
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		if request.URL.Path == "/v1/models" {
			return jsonResponse(`{"data":[{"id":"deepseek-v4.1-flash-1017"}]}`), nil
		}
		if request.URL.Path == "/api/plugin/usage" {
			return jsonResponse(`{
				"plan": "free",
				"credits_included_micros": 0,
				"credits_remaining_micros": 10000000,
				"credits_per_5h_micros": 0,
				"credits_per_week_micros": 0,
				"requests_5h": 10,
				"requests_limit_5h": 100
			}`), nil
		}
		return statusJSONResponse(http.StatusNotFound, `{}`), nil
	})}
	service := NewServiceWithClient(client, time.Now)

	result := service.Probe(context.Background(), protocolSource(t, config.ProtocolOpenAI, "https://api.openkodo.dev/v1"), true)
	if !result.GetReachable() || result.GetQuotaErrorCode() != "" {
		t.Fatalf("unexpected openkodo free-tier probe result: %#v", result)
	}
	if len(result.GetQuota()) != 2 {
		t.Fatalf("expected remaining credits + 5h request window, got %#v", result.GetQuota())
	}
	if result.GetQuota()[0].GetKind() != gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_POINTS || result.GetQuota()[0].GetAmountDecimal() != "10" {
		t.Fatalf("unexpected welcome credits metric: %#v", result.GetQuota()[0])
	}
	if result.GetQuota()[1].GetWindow() != gatewayv1.QuotaWindow_QUOTA_WINDOW_FIVE_HOUR || result.GetQuota()[1].GetAmountDecimal() != "90" {
		t.Fatalf("unexpected 5h request window metric: %#v", result.GetQuota()[1])
	}
}

func TestIsOfficialOpenKodoRejectsLookalikes(t *testing.T) {
	t.Parallel()
	good, _ := url.Parse("https://api.openkodo.dev/v1")
	goodRoot, _ := url.Parse("https://openkodo.dev/v1")
	badHost, _ := url.Parse("https://api.openkodo.dev.evil.example/v1")
	badScheme, _ := url.Parse("http://api.openkodo.dev/v1")
	if !isOfficialOpenKodo(good) || !isOfficialOpenKodo(goodRoot) {
		t.Fatal("expected official openkodo URLs to match")
	}
	if isOfficialOpenKodo(badHost) || isOfficialOpenKodo(badScheme) {
		t.Fatal("expected lookalike or non-HTTPS openkodo URLs to be rejected")
	}
}

func TestProbeThirdPartyAnthropicRelayReadsQuotaViaBearerAndKeepsOfficialAnthropicStrict(t *testing.T) {
	t.Parallel()

	// 1. Third-party Anthropic-configured relay reads Sub2API/NewAPI quota with Bearer
	//    and falls back to Bearer on /v1/models when relay rejects x-api-key.
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		switch request.URL.Path {
		case "/v1/models":
			if request.Header.Get("Authorization") == "Bearer top-secret-value" {
				return jsonResponse(`{"data":[{"id":"claude-opus-5-5"}]}`), nil
			}
			return statusJSONResponse(http.StatusUnauthorized, `{"error":"bearer required"}`), nil
		case "/v1/usage":
			if request.Header.Get("Authorization") != "Bearer top-secret-value" {
				t.Fatalf("expected Bearer auth on relay quota endpoint, got %#v", request.Header)
			}
			return jsonResponse(`{"isValid":true,"remaining":88.5,"unit":"USD"}`), nil
		default:
			return statusJSONResponse(http.StatusNotFound, `{}`), nil
		}
	})}
	svc := NewServiceWithClient(client, time.Now)
	res := svc.Probe(context.Background(), protocolSource(t, config.ProtocolAnthropic, "https://anthropic-relay.example/v1"), true)
	if !res.GetReachable() || len(res.GetModels()) != 1 || res.GetModels()[0] != "claude-opus-5-5" {
		t.Fatalf("expected relay models via Bearer fallback, got %#v", res)
	}
	if len(res.GetQuota()) != 1 || res.GetQuota()[0].GetAmountDecimal() != "88.5" {
		t.Fatalf("expected relay USD balance quota, got %#v", res.GetQuota())
	}

	// 2. Official api.anthropic.com never receives Bearer headers and reports quota_unsupported.
	officialClient := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		if request.Header.Get("Authorization") != "" {
			t.Fatalf("official Anthropic must never receive Authorization Bearer: %#v", request.Header)
		}
		if request.URL.Path == "/v1/models" {
			return jsonResponse(`{"data":[{"id":"claude-sonnet-4"}]}`), nil
		}
		t.Fatalf("official Anthropic should not probe unexpected quota path %q", request.URL.Path)
		return nil, nil
	})}
	officialSvc := NewServiceWithClient(officialClient, time.Now)
	officialRes := officialSvc.Probe(context.Background(), protocolSource(t, config.ProtocolAnthropic, "https://api.anthropic.com/v1"), true)
	if !officialRes.GetReachable() || officialRes.GetQuotaErrorCode() != "quota_unsupported" {
		t.Fatalf("expected official Anthropic reachable + quota_unsupported, got %#v", officialRes)
	}

	// 3. Official OpenKodo configured as Anthropic still queries /api/plugin/usage with Bearer.
	kodoClient := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		switch request.URL.Path {
		case "/v1/models":
			return jsonResponse(`{"data":[{"id":"claude-opus-5-5"}]}`), nil
		case "/api/plugin/usage":
			if request.Header.Get("Authorization") != "Bearer top-secret-value" {
				t.Fatalf("OpenKodo usage must use Bearer auth, got %#v", request.Header)
			}
			return jsonResponse(`{"credits_per_5h_micros":10000000,"cost_5h_micros":2000000}`), nil
		default:
			return statusJSONResponse(http.StatusNotFound, `{}`), nil
		}
	})}
	kodoRes := NewServiceWithClient(kodoClient, time.Now).Probe(context.Background(), protocolSource(t, config.ProtocolAnthropic, "https://api.openkodo.dev/v1"), true)
	if len(kodoRes.GetQuota()) != 1 || kodoRes.GetQuota()[0].GetAmountDecimal() != "80" {
		t.Fatalf("expected OpenKodo 80%% 5h window even under Anthropic protocol, got %#v", kodoRes.GetQuota())
	}
}
