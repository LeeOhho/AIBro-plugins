package probe

import (
	"context"
	"encoding/json"
	"net/http"
	"net/url"
	"testing"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/testhttp"
)

func TestInvocationRequiresRealOutputAndRecordsActualEndpoints(t *testing.T) {
	for _, scenario := range []string{"responses only", "both", "empty", "revoked"} {
		t.Run(scenario, func(t *testing.T) {
			calls := 0
			server := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				calls++
				switch scenario {
				case "revoked":
					w.WriteHeader(401)
					return
				case "empty":
					w.Write([]byte(`{"choices":[]}`))
					return
				case "responses only":
					if r.URL.Path == "/v1/chat/completions" {
						w.WriteHeader(404)
						return
					}
				}
				if r.URL.Path == "/v1/responses" {
					w.Write([]byte(`{"status":"completed","error":null,"output":[{"content":[{"text":"OK"}]}]}`))
				} else {
					w.Write([]byte(`{"choices":[{"message":{"content":"OK"}}]}`))
				}
			}))
			defer server.Close()
			base, _ := url.Parse(server.URL + "/v1")
			s := NewServiceWithClient(server.Client(), time.Now)
			result := s.VerifyInvocation(context.Background(), config.Source{BaseURL: base, APIKey: "fixture", UpstreamModel: "fixture-model", Protocol: config.ProtocolOpenAI})
			check := result.Invocation
			if scenario == "empty" || scenario == "revoked" {
				if check.Result.State != gatewayv1.InvocationCheckState_INVOCATION_CHECK_STATE_FAILED || len(check.Endpoints) != 0 || calls != 1 {
					t.Fatal("empty or rejected output accepted, or retried")
				}
			} else {
				want := 2
				if scenario == "responses only" {
					want = 1
				}
				if check.Result.State != gatewayv1.InvocationCheckState_INVOCATION_CHECK_STATE_PASSED || len(check.Endpoints) != want || calls != 2 {
					t.Fatal("endpoint capabilities are inaccurate")
				}
			}
			if result.Reachable || result.Models != nil || result.Quota != nil {
				t.Fatal("invocation overwrote independent discovery facts")
			}
		})
	}
}

func TestOrdinaryNativeAPIDiagnosticsWithoutProxyAdapters(t *testing.T) {
	for _, protocol := range []config.Protocol{config.ProtocolAnthropic, config.ProtocolGemini} {
		for _, valid := range []bool{true, false} {
			calls := 0
			server := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				calls++
				if r.Method != http.MethodPost || r.Header.Get("X-Workspace") != "fixture" {
					t.Error("diagnostic method or custom header lost")
				}
				var body map[string]any
				if json.NewDecoder(r.Body).Decode(&body) != nil {
					t.Error("invalid diagnostic JSON")
				}
				if protocol == config.ProtocolAnthropic {
					if r.URL.Path != "/v1/messages" || r.Header.Get("x-api-key") != "fixture-key" || body["model"] != "test-model" || body["max_tokens"] != float64(32) {
						t.Error("incorrect Anthropic diagnostic")
					}
					if valid {
						w.Write([]byte(`{"content":[{"type":"text","text":"OK"}]}`))
					} else {
						w.Write([]byte(`{"content":[{"type":"thinking","thinking":"private"}]}`))
					}
				} else {
					if r.URL.Path != "/v1beta/models/test-model:generateContent" || r.Header.Get("x-goog-api-key") != "fixture-key" || body["contents"] == nil || r.URL.RawQuery != "" {
						t.Error("incorrect Gemini diagnostic")
					}
					if valid {
						w.Write([]byte(`{"candidates":[{"content":{"parts":[{"text":"OK"}]}}]}`))
					} else {
						w.Write([]byte(`{"candidates":[{"content":{"parts":[{"text":"thinking only","thought":true}]}}]}`))
					}
				}
			}))
			basePath, endpoint := "/v1", "/v1/messages"
			if protocol == config.ProtocolGemini {
				basePath, endpoint = "/v1beta", "generateContent"
			}
			base, _ := url.Parse(server.URL + basePath)
			service := NewServiceWithClient(server.Client(), time.Now)
			result := service.VerifyInvocation(context.Background(), config.Source{BaseURL: base, APIKey: "fixture-key", UpstreamModel: "test-model", Protocol: protocol, CustomHeaders: map[string]string{"X-Workspace": "fixture"}})
			server.Close()
			if calls != 1 || (result.Invocation.Result.State == gatewayv1.InvocationCheckState_INVOCATION_CHECK_STATE_PASSED) != valid {
				t.Fatal("diagnostic retried or output validation incorrect")
			}
			if valid && (len(result.Invocation.Endpoints) != 1 || result.Invocation.Endpoints[0] != endpoint) {
				t.Fatal("native endpoint evidence missing")
			}
			if !valid && len(result.Invocation.Endpoints) != 0 {
				t.Fatal("empty output counted as verification")
			}
		}
	}
}
