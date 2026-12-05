package probe

import (
	"context"
	"maps"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"aibro.plugins/ai-subscriptions/internal/opencode"
)

func TestGoProbeSharesTransientSessionWithoutMutatingStoredHeaders(t *testing.T) {
	t.Parallel()
	var mu sync.Mutex
	var sessions []string
	client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
		mu.Lock()
		sessions = append(sessions, request.Header.Get(opencode.SessionHeader))
		mu.Unlock()
		if request.Header.Get("X-Workspace") != "primary" {
			t.Error("lost stored custom header")
		}
		if strings.HasSuffix(request.URL.Path, "/models") {
			return jsonResponse(`{"data":[{"id":"go-model"}]}`), nil
		}
		return jsonResponse(`{"usage":{"rolling":{"status":"ok","percent":10,"resetsAt":"2026-09-05T00:00:00Z"},"weekly":{"status":"ok","percent":20,"resetsAt":"2026-09-06T00:00:00Z"},"monthly":{"status":"ok","percent":30,"resetsAt":"2026-10-01T00:00:00Z"}}}`), nil
	})}
	service := NewServiceWithClient(client, time.Now)
	source := openCodeSource(t)
	source.CustomHeaders = map[string]string{
		"x-opencode-session": "stored-one", "X-Opencode-Session": "stored-two", "X-Workspace": "primary",
	}
	stored := maps.Clone(source.CustomHeaders)
	for index := 0; index < 2; index++ {
		result := service.Probe(context.Background(), source, true)
		if !result.GetReachable() || len(result.GetQuota()) != 3 {
			t.Fatal("probe did not complete both reads")
		}
	}
	if !maps.Equal(source.CustomHeaders, stored) {
		t.Fatal("probe mutated stored headers")
	}
	if len(sessions) != 4 || sessions[0] != sessions[1] || sessions[2] != sessions[3] || sessions[0] == sessions[2] {
		t.Fatalf("probe sessions are not scoped to the operation: %v", sessions)
	}
	for _, session := range sessions {
		if !strings.HasPrefix(session, "aibro-probe-") || len(session) <= len("aibro-probe-") {
			t.Fatalf("missing independent probe identity: %q", session)
		}
	}
}

func TestGoProbeSessionWithNoStoredHeadersAndWithoutQuota(t *testing.T) {
	t.Parallel()
	for _, host := range []string{"opencode.ai", "opencode.example"} {
		t.Run(host, func(t *testing.T) {
			source := openCodeSource(t)
			source.BaseURL.Host = host
			source.CustomHeaders = nil
			client := &http.Client{Transport: roundTripFunc(func(request *http.Request) (*http.Response, error) {
				hasSession := request.Header.Get(opencode.SessionHeader) != ""
				if hasSession != (host == "opencode.ai") {
					t.Error("probe session escaped the official Go boundary or is absent")
				}
				return jsonResponse(`{"data":[{"id":"go-model"}]}`), nil
			})}
			result := NewServiceWithClient(client, time.Now).Probe(context.Background(), source, false)
			if !result.GetReachable() || source.CustomHeaders != nil {
				t.Fatal("probe failed or mutated empty owner headers")
			}
		})
	}
}
