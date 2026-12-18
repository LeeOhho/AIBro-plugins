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
	// /api/user/self returns the current wallet. used_quota has already been debited.
	if got := result.GetQuota()[0]; got.GetAmountDecimal() != "1000000" || got.GetKind() != gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_QUANTITY {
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
	if result.GetQuota()[0].GetAmountDecimal() != "82.4" || result.GetQuota()[1].GetAmountDecimal() != "61.5" {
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
	if result.GetQuota()[0].GetAmountDecimal() != "73.6" || result.GetQuota()[1].GetAmountDecimal() != "41.2" {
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

func TestMiniMaxPlanEndpointCompatibility(t *testing.T) {
	const current = "/backend/account/token_plan/remains_percent"
	for _, status := range []int{200, 404, 401, 403, 429, 500} {
		var paths []string
		svc := NewServiceWithClient(&http.Client{Transport: roundTripFunc(func(r *http.Request) (*http.Response, error) {
			if r.URL.Host != "api.minimax.io" || r.Method != "GET" {
				t.Fatalf("bad target %s %s", r.Method, r.URL.Host)
			}
			paths = append(paths, r.URL.Path)
			if r.URL.Path == current {
				return jsonResponse(`{"model_remains":[{"model_name":"general","current_interval_status":3,"current_weekly_used_percent":"20%","current_weekly_total_percent":"125%","weekly_end_time":1798761600000}]}`), nil
			}
			return statusJSONResponse(status, `{}`), nil
		})}, time.Now)
		src := protocolSource(t, config.ProtocolOpenAI, "https://api.minimax.io/v1")
		result, err := svc.readQuota(context.Background(), src, nil)
		if status == 404 || status == 200 {
			if err != nil || len(paths) != 2 || len(result.metrics) != 1 || result.metrics[0].GetWindow() != gatewayv1.QuotaWindow_QUOTA_WINDOW_SEVEN_DAY || result.metrics[0].GetAmountDecimal() != "84" || result.metrics[0].GetResetAt() != "2027-01-01T00:00:00Z" {
				t.Fatalf("status %d: %v %v, %v", status, result, paths, err)
			}
			_, err = svc.readQuota(context.Background(), src, &gatewayv1.QuotaProbeHint{Backend: result.backend, EndpointPath: result.endpointPath})
			if err != nil || len(paths) != 3 || paths[2] != current {
				t.Fatalf("did not reuse working endpoint: %v", paths)
			}
		} else if err == nil || len(paths) != 1 {
			t.Fatalf("status %d tried %v", status, paths)
		}
	}
}

func TestOpenCodeGoPartialWindowsAndResets(t *testing.T) {
	got, err := parseOpenCodeGoQuota([]byte(`{"usage":{"rolling":{"status":"ok","percent":0,"resetsAt":"2027-01-01T00:00:00Z"},"weekly":{"status":"ok","resetsAt":"2027-01-02T00:00:00Z"},"monthly":{"status":"ok","percent":"12.5%","resetsAt":"2027-01-05T08:00:00+08:00"}}}`))
	if err != nil || len(got) != 2 || got[0].GetAmountDecimal() != "100" || got[0].GetResetAt() != "" || got[1].GetWindow() != gatewayv1.QuotaWindow_QUOTA_WINDOW_MONTHLY || got[1].GetAmountDecimal() != "87.5" || got[1].GetResetAt() != "2027-01-05T00:00:00Z" {
		t.Fatalf("partial Go: %v %v", got, err)
	}
	got, err = parseOpenCodeGoQuota([]byte(`{"usage":{"rolling":false,"weekly":{"status":"rate-limited","resetsAt":1798761600000},"monthly":{"status":"ok","percent":-1}}}`))
	if err != nil || len(got) != 1 || got[0].GetAmountDecimal() != "0" || got[0].GetResetAt() != "2027-01-01T00:00:00Z" {
		t.Fatalf("limited Go: %v %v", got, err)
	}
	if _, err := parseOpenCodeGoQuota([]byte(`{"usage":{"rolling":{"status":"ok","percent":null}}}`)); err == nil {
		t.Fatal("absent percent became 100%")
	}
}

func TestOpenKodoScopeAndCompleteness(t *testing.T) {
	got, err := parseOpenKodoQuota([]byte(`{"credits_per_5h_micros":200,"cost_5h_micros":25,"credits_per_week_micros":400,"credits_included_micros":300,"credits_remaining_micros":240,"model_window":{"limit":10,"used":8,"reset_at":"1798761600000"},"requests_5h":5,"requests_limit_5h":20}`))
	if err != nil || len(got) != 4 || got[0].GetAmountDecimal() != "87.5" || got[0].GetScope() != "" || got[1].GetWindow() != gatewayv1.QuotaWindow_QUOTA_WINDOW_MONTHLY || got[1].GetAmountDecimal() != "80" || got[2].GetScope() != "modelRequests" || got[2].GetAmountDecimal() != "20" || got[2].GetResetAt() != "2027-01-01T00:00:00Z" || got[3].GetScope() != "requests" || got[3].GetAmountDecimal() != "75" {
		t.Fatalf("scoped readings %v, %v", got, err)
	}
	for _, raw := range []string{
		`{"credits_per_5h_micros":100,"credits_per_week_micros":100,"model_window":{"limit":10},"requests_limit_5h":50}`,
		`{"credits_per_5h_micros":100,"cost_5h_micros":null,"cost_7d_micros":1}`,
		`{"credits_per_5h_micros":100,"cost_5h_micros":-5}`,
		`{"credits_included_micros":"invalid","credits_remaining_micros":500}`,
	} {
		if got, err := parseOpenKodoQuota([]byte(raw)); err == nil || len(got) > 0 {
			t.Errorf("false allowance %v", got)
		}
	}
	q, err := parseOpenKodoQuota([]byte(`{"credits_per_5h_micros":100,"cost_5h_micros":0,"credits_per_week_micros":100,"cost_7d_micros":100}`))
	if err != nil || len(q) != 2 || q[0].GetAmountDecimal() != "100" || q[1].GetAmountDecimal() != "0" {
		t.Fatalf("zeros: %v", q)
	}
}

func TestBalancesAndUnitSemantics(t *testing.T) {
	const money = gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY
	const points = gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_POINTS
	const units = gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_QUANTITY
	for _, tc := range []struct {
		parse                  quotaParser
		response               string
		kind                   gatewayv1.QuotaMetricKind
		amount, currency, unit string
	}{
		{parseDeepSeekQuota, `{"is_available":false,"balance_infos":[{"currency":"CNY","total_balance":"0","granted_balance":"0","topped_up_balance":"0"}]}`, money, "0", "CNY", ""},
		{parseDeepSeekQuota, `{"balance_infos":[{"currency":"USD","total_balance":"18","granted_balance":"3","topped_up_balance":"15"}]}`, money, "18", "USD", ""},
		{parseDeepSeekQuota, `{"balance_infos":[{"currency":"CNY","granted_balance":"4.5","topped_up_balance":"6"}]}`, money, "10.5", "CNY", ""},
		{parseDeepSeekQuota, `{"balance_infos":[{"currency":"CNY","granted_balance":"0.1","topped_up_balance":"0.2"}]}`, money, "0.3", "CNY", ""},
		{parseOpenAIOfficialQuota, `{"total_available":"5.50","currency":"EUR"}`, money, "5.5", "EUR", ""},
		{parseDeepSeekQuota, `{"balance":200}`, units, "200", "", "额度"},
		{parseOpenAIOfficialQuota, `{"total_available":"12.25","total_granted":500,"total_used":487.75}`, money, "12.25", "USD", ""},
		{parseNewAPIAccountQuota, `{"data":{"quota":75,"used_quota":25}}`, units, "75", "", "额度"},
		{parseNewAPIQuota, `{"data":{"total_granted":100,"total_used":25}}`, units, "75", "", "额度"},
		{parseNewAPIQuota, `{"data":{"total_available":0,"total_granted":200,"total_used":50}}`, units, "0", "", "额度"},
		{parseNewAPIQuota, `{"unit":"credits","available_quota":1200}`, points, "1200", "", ""},
		{parseNewAPIQuota, `{"unit":"tokens","remaining_quota":77}`, units, "77", "", "tok"},
		{parseSub2APIQuota, `{"quota":{"remaining":20}}`, units, "20", "", "额度"},
		{parseSub2APIQuota, `{"unit":"requests","remaining":3}`, units, "3", "", "requests"},
		{parseOpenAICompatibleQuota, `{"quota":{"remaining":75,"unit":"RMB"},"used_tokens":999}`, money, "75", "CNY", ""},
	} {
		got, err := tc.parse([]byte(tc.response))
		if err != nil || len(got) != 1 || got[0].Kind != tc.kind || got[0].AmountDecimal != tc.amount || got[0].Currency != tc.currency || got[0].Unit != tc.unit {
			t.Errorf("wrong metric %s: %v %v", tc.response, got, err)
		}
	}
}

func TestConsumptionAndUnverifiedBalancesAreNotSpendable(t *testing.T) {
	for _, tc := range []struct {
		parse    quotaParser
		response string
	}{
		{parseDeepSeekQuota, `{"is_available":true,"balance_infos":[{"currency":"CNY","granted_balance":"2.00"}]}`},
		{parseDeepSeekQuota, `{"balance_infos":[{"currency":"CNY","total_balance":"bad","topped_up_balance":2,"granted_balance":4}]}`},
		{parseOpenAIOfficialQuota, `{"total_granted":150,"total_used":100}`},
		{parseOpenAIOfficialQuota, `{"total_available":"NaN"}`},
		{parseNewAPIQuota, `{"total":200}`},
		{parseNewAPIQuota, `{"unlimited_quota":true,"total_available":0}`},
		{parseNewAPIQuota, `{"unlimited_quota":true,"total_available":0,"user_quota":{"total_used":25}}`},
		{parseSub2APIQuota, `{"data":{"object":"token_usage","unlimited_quota":true,"total_available":0}}`},
		{parseDeepSeekQuota, `{"data":{"success":false,"total_balance":50}}`},
		{parseDeepSeekQuota, `{"balance_infos":[{"error":"disabled","total_balance":50}]}`},
		{parseNewAPIQuota, `{"total_quota":2000,"used_tokens":50}`},
		{parseNewAPIQuota, `{"code":403,"data":{"total_available":100}}`},
		{parseSub2APIQuota, `{"total_tokens":500,"used_tokens":500}`},
		{parseSub2APIQuota, `{"soft_limit_usd":100,"total_usage":3}`},
		{parseOpenAICompatibleQuota, `{"usage":{"total_tokens":1205}}`},
	} {
		if m, e := tc.parse([]byte(tc.response)); e == nil || len(m) != 0 {
			t.Errorf("false balance: %s gave %v", tc.response, m)
		}
	}
}

func TestSub2APIIndependentResetsAndPriority(t *testing.T) {
	got, err := parseSub2APIQuota([]byte(`{"rate_limits":[{"window":"daily","limit":20,"remaining":0,"reset_at":1798761600000},{"period":"weekly","remaining_percent":"33.25%","resetsAt":"2027-01-04T00:00:00Z"},{"period":"5h","remaining_percent":120}],"subscription":{"weekly_limit_usd":200,"weekly_usage_usd":10,"monthly_limit_usd":200,"monthly_usage_usd":100,"monthly_reset_at":1801440000}}`))
	if err != nil || len(got) != 3 || got[0].Window != gatewayv1.QuotaWindow_QUOTA_WINDOW_DAILY || got[0].AmountDecimal != "0" || got[0].ResetAt != "2027-01-01T00:00:00Z" || got[1].AmountDecimal != "33.25" || got[1].ResetAt != "2027-01-04T00:00:00Z" || got[2].AmountDecimal != "50" || got[2].ResetAt != "2027-02-01T00:00:00Z" {
		t.Fatalf("rate limits %v %v", got, err)
	}
}

func TestGeminiAndAnthropicAreNotSubscriptionBalanceSources(t *testing.T) {
	svc := NewServiceWithClient(&http.Client{Transport: roundTripFunc(func(*http.Request) (*http.Response, error) {
		t.Fatal("official API must not probe a subscription endpoint")
		return nil, nil
	})}, time.Now)
	for _, host := range []string{"https://generativelanguage.googleapis.com/v1beta", "https://api.anthropic.com/v1"} {
		src := protocolSource(t, config.ProtocolOpenAI, host)
		got, err := svc.readQuota(context.Background(), src, nil)
		if err == nil || err.Error() != "quota_unsupported" || len(got.metrics) != 0 {
			t.Fatalf("official API %s: %v %v", host, got, err)
		}
	}
}
