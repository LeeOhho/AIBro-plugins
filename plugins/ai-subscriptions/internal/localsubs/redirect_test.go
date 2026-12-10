package localsubs

import (
	"context"

	"aibro.plugins/ai-subscriptions/internal/endpoint"
	"net/http"
	"net/url"
	"testing"
)

// A redirect must not be allowed to downgrade TLS on the same host: the followed
// request would resend the local tool's OAuth bearer over cleartext.
func TestRedirectPolicyRejectsTLSDowngrade(t *testing.T) {
	client := defaultNoCrossHostRedirectClient()
	check := client.CheckRedirect
	if check == nil {
		t.Fatal("expected a redirect policy")
	}

	original, err := url.Parse("https://api.factory.ai/api/usage")
	if err != nil {
		t.Fatalf("parse original: %v", err)
	}
	via := []*http.Request{{URL: original}}

	newRequest := func(raw string) *http.Request {
		u, parseErr := url.Parse(raw)
		if parseErr != nil {
			t.Fatalf("parse %q: %v", raw, parseErr)
		}
		return &http.Request{URL: u}
	}

	if got := check(newRequest("http://api.factory.ai/api/usage"), via); got != http.ErrUseLastResponse {
		t.Errorf("same-host https -> http must be refused, got %v", got)
	}
	if got := check(newRequest("https://api.factory.ai/api/usage/next"), via); got != nil {
		t.Errorf("same-host https redirect should be followed, got %v", got)
	}
	if got := check(newRequest("https://other.example.com/x"), via); got != http.ErrUseLastResponse {
		t.Errorf("cross-host redirect must be refused, got %v", got)
	}
	if got := check(newRequest("http://127.0.0.1:8080/x"), via); got != http.ErrUseLastResponse {
		t.Errorf("cross-host loopback redirect must still be refused, got %v", got)
	}
}

func TestSubscriptionRequestsRejectLocalOrigins(t *testing.T) {
	for _, raw := range []string{"https://localhost/v1", "http://127.0.0.1/v1", "https://[::1]/v1"} {
		req, err := http.NewRequest(http.MethodGet, raw, nil)
		if err != nil {
			t.Fatal(err)
		}
		if _, _, err := doJSONRequest(context.Background(), nil, req); err != endpoint.Local {
			t.Fatalf("initial request %s: %v", raw, err)
		}
		if got := defaultNoCrossHostRedirectClient().CheckRedirect(req, []*http.Request{req}); got != http.ErrUseLastResponse {
			t.Fatalf("local redirect %s: %v", raw, got)
		}
	}
}
