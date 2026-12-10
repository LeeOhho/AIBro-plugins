package store

import (
	"strings"
	"testing"
)

func TestValidateProviderNameRequiresExplicitUserInput(t *testing.T) {
	if _, err := ValidateProviderName(""); err == nil {
		t.Fatal("expected error for empty provider name")
	}
	if _, err := ValidateProviderName("   \t "); err == nil {
		t.Fatal("expected error for whitespace-only provider name")
	}
	if _, err := ValidateProviderName("bad\nname"); err == nil {
		t.Fatal("expected error for newline in provider name")
	}
	if _, err := ValidateProviderName(strings.Repeat("a", MaxNameBytes+1)); err == nil {
		t.Fatal("expected error for oversized provider name")
	}
	got, err := ValidateProviderName("  团队中转 OpenAI  ")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if got != "团队中转 OpenAI" {
		t.Fatalf("got %q, want %q", got, "团队中转 OpenAI")
	}
}

func TestNormalizeBaseURL(t *testing.T) {
	cases := []struct {
		in        string
		wantURL   string
		wantProto string
		wantErr   bool
	}{
		{"api.openai.com/v1/chat/completions", "https://api.openai.com/v1", ProtocolOpenAI, false},
		{"https://api.deepseek.com/", "https://api.deepseek.com/v1", ProtocolOpenAI, false},
		{"https://api.anthropic.com/v1/messages", "https://api.anthropic.com/v1", ProtocolAnthropic, false},
		{"https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:generateContent", "https://generativelanguage.googleapis.com/v1beta", ProtocolGemini, false},
		{"localhost:8080/v1", "", "", true},
		{"127.0.0.1:3000", "", "", true},
		{"http://api.example.com/v1", "", "", true}, // all API destinations require HTTPS
		{"https://[::1]:8080/v1", "", "", true},
		{"https://app.localhost./v1", "", "", true},
		{"https://user:pass@api.example.com/v1", "", "", true},
		{"ftp://api.example.com", "", "", true},
	}
	for _, tc := range cases {
		gotURL, gotProto, err := NormalizeBaseURL(tc.in)
		if tc.wantErr {
			if err == nil {
				t.Fatalf("NormalizeBaseURL(%q) expected error, got %q", tc.in, gotURL)
			}
			continue
		}
		if err != nil {
			t.Fatalf("NormalizeBaseURL(%q) unexpected error: %v", tc.in, err)
		}
		if gotURL != tc.wantURL || gotProto != tc.wantProto {
			t.Fatalf("NormalizeBaseURL(%q) = (%q, %q), want (%q, %q)", tc.in, gotURL, gotProto, tc.wantURL, tc.wantProto)
		}
	}
}

func TestParseAPIKeysSupportsSingleAndMultiLineBatchDedup(t *testing.T) {
	keys, dups, err := ParseAPIKeys("Bearer sk-first-111111", "sk-second-222222\n\"sk-first-111111\"\nsk-third-333333\n")
	if err != nil {
		t.Fatalf("unexpected error: %v", err)
	}
	if len(keys) != 3 || dups != 1 {
		t.Fatalf("got len=%d dups=%d keys=%v, want 3 keys and 1 dup", len(keys), dups, keys)
	}
	if keys[0] != "sk-first-111111" || keys[1] != "sk-second-222222" || keys[2] != "sk-third-333333" {
		t.Fatalf("unexpected parsed order: %v", keys)
	}

	// Only multiline input works cleanly too
	keys2, _, err := ParseAPIKeys("", "sk-alpha-1111\nsk-beta-2222")
	if err != nil || len(keys2) != 2 {
		t.Fatalf("expected multiline-only parse to yield 2 keys, got %v err=%v", keys2, err)
	}

	// Empty input rejected
	if _, _, err := ParseAPIKeys("", "  \n  "); err == nil {
		t.Fatal("expected error for empty keys")
	}

	// Masking hides secret body
	if hint := MaskAPIKey("sk-proj-secret-abcdef1234"); hint != "sk-•••1234" {
		t.Fatalf("unexpected masked hint: %q", hint)
	}
}

func TestFindProviderByURLMatchesAcrossProtocolsAndPathVariants(t *testing.T) {
	st := State{
		Providers: []ProviderRecord{
			{
				ID:       "p1",
				Name:     "云桥",
				BaseURL:  "https://api.relay.example",
				Protocol: ProtocolAnthropic,
			},
		},
	}
	if !SameCanonicalURL("https://api.relay.example", "https://api.relay.example/v1/chat/completions") {
		t.Fatal("expected canonical URL match across root and /v1/chat/completions")
	}
	if idx := st.FindProviderByURL("https://api.relay.example/v1", ProtocolOpenAI); idx != 0 {
		t.Fatalf("expected cross-protocol URL match at index 0, got %d", idx)
	}
	if idx := st.FindProviderByCanonicalURL("https://api.relay.example/v1/messages"); idx != 0 {
		t.Fatalf("expected canonical URL match at index 0, got %d", idx)
	}
}
