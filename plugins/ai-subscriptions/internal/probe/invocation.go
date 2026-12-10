package probe

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"math"
	"net/http"
	"strconv"
	"strings"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/endpoint"
)

// VerifyInvocation is never called by model/usage refresh. It sends only this
// fixed diagnostic, at most once per distinct upstream endpoint, on user action.
func (s *Service) VerifyInvocation(ctx context.Context, source config.Source) *gatewayv1.ProbeSourceResponse {
	started := s.now()
	check := &gatewayv1.ModelInvocationCheck{Model: source.UpstreamModel, Protocol: gatewayv1.UpstreamProtocol(source.Protocol),
		Result: &gatewayv1.InvocationCheckResult{State: gatewayv1.InvocationCheckState_INVOCATION_CHECK_STATE_FAILED, Code: "not_checked"}}
	result := &gatewayv1.ProbeSourceResponse{Invocation: check}
	defer func() {
		result.ObservedUnixMs = s.now().UnixMilli()
		check.Result.LatencyMs = elapsedMilliseconds(started, s.now())
	}()
	if source.UpstreamModel == "" {
		check.Result.Code = "no_model"
		return result
	}
	paths := []string{"/v1/chat/completions"}
	if source.Protocol == config.ProtocolAnthropic {
		paths = []string{"/v1/messages"}
	}
	if source.Protocol == config.ProtocolGemini {
		paths = []string{"generateContent"}
	}
	if source.Protocol == config.ProtocolOpenAI {
		paths = append(paths, "/v1/responses")
		if strings.Contains(strings.ToLower(source.UpstreamModel), "embed") {
			paths = []string{"/v1/embeddings"}
		}
	}
	for _, path := range paths {
		payload := map[string]any{"model": source.UpstreamModel, "messages": []map[string]string{{"role": "user", "content": "Reply only OK."}}, "max_tokens": 32, "stream": false}
		if path == "/v1/responses" {
			payload = map[string]any{"model": source.UpstreamModel, "input": "Reply only OK.", "max_output_tokens": 32, "stream": false}
		}
		if path == "/v1/embeddings" {
			payload = map[string]any{"model": source.UpstreamModel, "input": "OK"}
		}
		body, _ := json.Marshal(payload)
		r, err := diagnosticRequest(ctx, source, path, body)
		if err != nil {
			check.Result.Code = "invalid_endpoint"
			var policy endpoint.Error
			if errors.As(err, &policy) {
				check.Result.Code = string(policy)
			}
			break
		}
		response, err := s.client.Do(r)
		if err != nil {
			check.Result.Code = "network_error"
			if errors.Is(err, endpoint.Local) {
				check.Result.Code = string(endpoint.Local)
			}
			break
		}
		check.Result.HttpStatus = uint32(response.StatusCode)
		if response.StatusCode < 200 || response.StatusCode >= 300 {
			_ = response.Body.Close()
			switch response.StatusCode {
			case 401:
				check.Result.Code = "unauthorized"
			case 403:
				check.Result.Code = "access_denied"
			case 402:
				check.Result.Code = "quota_exhausted"
			case 429:
				check.Result.Code = "rate_limited"
				check.RetryAfterUnixMs = invocationRetryAfter(response.Header.Get("Retry-After"), s.now()).UnixMilli()
			case 400, 404, 405, 422:
				check.Result.Code = "unsupported_endpoint"
				continue
			default:
				check.Result.Code = "upstream_error"
			}
			break
		}
		data, readErr := io.ReadAll(io.LimitReader(response.Body, maximumResponseBytes+1))
		_ = response.Body.Close()
		if readErr != nil || len(data) > maximumResponseBytes {
			check.Result.Code = "invalid_response"
			break
		}
		if !validDiagnosticOutput(data, path) {
			check.Result.Code = "empty_inference_response"
			break
		}
		check.Endpoints = append(check.Endpoints, path)
	}
	if len(check.Endpoints) > 0 {
		check.Result.State = gatewayv1.InvocationCheckState_INVOCATION_CHECK_STATE_PASSED
		check.Result.Code = "ok"
		if len(check.Endpoints) < len(paths) {
			check.Result.Code = "partial"
		}
	}
	return result
}

func invocationRetryAfter(raw string, now time.Time) time.Time {
	if seconds, err := strconv.ParseInt(strings.TrimSpace(raw), 10, 64); err == nil && seconds >= 0 && seconds <= 86400 {
		return now.Add(time.Duration(seconds) * time.Second)
	}
	if parsed, err := http.ParseTime(raw); err == nil && parsed.After(now) {
		if maximum := now.Add(24 * time.Hour); parsed.After(maximum) {
			return maximum
		}
		return parsed
	}
	return now.Add(time.Minute)
}

func validInvocationOutput(data []byte, path string) bool {
	var envelope map[string]json.RawMessage
	if json.Unmarshal(data, &envelope) != nil || (len(envelope["error"]) > 0 && !bytes.Equal(bytes.TrimSpace(envelope["error"]), []byte("null"))) {
		return false
	}
	if path == "/v1/embeddings" {
		var values struct {
			Data []struct {
				Embedding []float64 `json:"embedding"`
			} `json:"data"`
		}
		if json.Unmarshal(data, &values) != nil || len(values.Data) == 0 || len(values.Data[0].Embedding) == 0 {
			return false
		}
		for _, value := range values.Data[0].Embedding {
			if math.IsNaN(value) || math.IsInf(value, 0) {
				return false
			}
		}
		return true
	}
	if path == "/v1/responses" {
		var value struct {
			Status     string `json:"status"`
			OutputText string `json:"output_text"`
			Output     []struct {
				Content []struct {
					Text string `json:"text"`
				} `json:"content"`
			} `json:"output"`
		}
		if json.Unmarshal(data, &value) != nil || (value.Status != "" && value.Status != "completed") {
			return false
		}
		if strings.TrimSpace(value.OutputText) != "" {
			return true
		}
		for _, item := range value.Output {
			for _, part := range item.Content {
				if strings.TrimSpace(part.Text) != "" {
					return true
				}
			}
		}
		return false
	}
	var value struct {
		Choices []struct {
			Message struct {
				Content json.RawMessage `json:"content"`
			} `json:"message"`
		} `json:"choices"`
	}
	if json.Unmarshal(data, &value) != nil {
		return false
	}
	for _, choice := range value.Choices {
		var content string
		if json.Unmarshal(choice.Message.Content, &content) == nil && strings.TrimSpace(content) != "" {
			return true
		}
		var parts []struct {
			Text string `json:"text"`
		}
		if json.Unmarshal(choice.Message.Content, &parts) == nil {
			for _, part := range parts {
				if strings.TrimSpace(part.Text) != "" {
					return true
				}
			}
		}
	}
	return false
}

// Build only the fixed, explicit diagnostic. This is not a generic proxy adapter.
func diagnosticRequest(ctx context.Context, source config.Source, endpointPath string, openAIBody []byte) (*http.Request, error) {
	if err := endpoint.Validate(source.BaseURL); err != nil {
		return nil, err
	}
	target := *source.BaseURL
	body := openAIBody
	headers := make(http.Header)
	headers.Set("Content-Type", "application/json")
	headers.Set("User-Agent", "AIBroGateway/1")
	switch source.Protocol {
	case config.ProtocolAnthropic:
		target.Path = strings.TrimSuffix(target.Path, "/") + "/messages"
		body, _ = json.Marshal(map[string]any{"model": source.UpstreamModel, "max_tokens": 32, "messages": []map[string]string{{"role": "user", "content": "Reply only OK."}}})
		headers.Set("x-api-key", source.APIKey)
		headers.Set("anthropic-version", "2023-06-01")
	case config.ProtocolGemini:
		target.Path = strings.TrimSuffix(target.Path, "/") + "/models/" + strings.TrimPrefix(source.UpstreamModel, "models/") + ":generateContent"
		body = []byte(`{"contents":[{"role":"user","parts":[{"text":"Reply only OK."}]}],"generationConfig":{"maxOutputTokens":32}}`)
		headers.Set("x-goog-api-key", source.APIKey)
	default:
		target.Path = strings.TrimSuffix(target.Path, "/") + strings.TrimPrefix(endpointPath, "/v1")
		headers.Set("Authorization", "Bearer "+source.APIKey)
	}
	target.RawPath = ""
	for name, value := range source.CustomHeaders {
		headers.Set(name, value)
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, target.String(), bytes.NewReader(body))
	if err != nil {
		return nil, err
	}
	request.Header = headers
	return request, nil
}

func validDiagnosticOutput(data []byte, endpoint string) bool {
	if endpoint != "/v1/messages" && endpoint != "generateContent" {
		return validInvocationOutput(data, endpoint)
	}
	var result struct {
		Error   json.RawMessage `json:"error"`
		Content []struct {
			Type string `json:"type"`
			Text string `json:"text"`
		} `json:"content"`
		Candidates []struct {
			Content struct {
				Parts []struct {
					Text    string `json:"text"`
					Thought bool   `json:"thought"`
				} `json:"parts"`
			} `json:"content"`
		} `json:"candidates"`
	}
	if json.Unmarshal(data, &result) != nil || (len(result.Error) > 0 && string(bytes.TrimSpace(result.Error)) != "null") {
		return false
	}
	if endpoint == "/v1/messages" {
		for _, part := range result.Content {
			if part.Type == "text" && strings.TrimSpace(part.Text) != "" {
				return true
			}
		}
	} else {
		for _, candidate := range result.Candidates {
			for _, part := range candidate.Content.Parts {
				if !part.Thought && strings.TrimSpace(part.Text) != "" {
					return true
				}
			}
		}
	}
	return false
}
