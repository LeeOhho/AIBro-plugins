package opencode

import (
	"net/url"
	"testing"
)

func TestIsGoKeepsExactOfficialBoundary(t *testing.T) {
	t.Parallel()
	if IsGo(nil) {
		t.Fatal("nil URL matched OpenCode Go")
	}
	for _, test := range []struct {
		url  string
		want bool
	}{
		{"https://opencode.ai/zen/go/v1", true},
		{"https://OPENCODE.AI/zen/go/v1/", true},
		{"http://opencode.ai/zen/go/v1", false},
		{"https://opencode.ai:8443/zen/go/v1", false},
		{"https://opencode.example/zen/go/v1", false},
		{"https://opencode.ai.example/zen/go/v1", false},
		{"https://opencode.ai/zen/v1", false},
		{"https://opencode.ai/zen/go/v1/models", false},
	} {
		t.Run(test.url, func(t *testing.T) {
			parsed, err := url.Parse(test.url)
			if err != nil {
				t.Fatal(err)
			}
			if IsGo(parsed) != test.want {
				t.Fatalf("IsGo(%q) = %v", test.url, !test.want)
			}
		})
	}
}
