package localsubs

import (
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

// Loopback targets may stay on cleartext HTTP (local model servers).
func TestLoopbackTargetDetection(t *testing.T) {
	for _, host := range []string{"localhost", "127.0.0.1", "::1", "app.localhost"} {
		if !isLoopbackTarget(host) {
			t.Errorf("%q should be treated as loopback", host)
		}
	}
	for _, host := range []string{"api.factory.ai", "10.0.0.5", ""} {
		if isLoopbackTarget(host) {
			t.Errorf("%q must not be treated as loopback", host)
		}
	}
}
