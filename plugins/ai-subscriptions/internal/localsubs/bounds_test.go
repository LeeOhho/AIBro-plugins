package localsubs

import (
	"aibro.plugins/ai-subscriptions/internal/testhttp"
	"context"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestRejectPartialLocalInput(t *testing.T) {
	home := t.TempDir()
	dir := filepath.Join(home, ".claude")
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(dir, ".credentials.json")
	text := `{"claudeAiOauth":{"accessToken":"example"}}`
	if err := os.WriteFile(path, []byte(text+strings.Repeat(" ", maxConfigFileBytes)), 0600); err != nil {
		t.Fatal(err)
	}
	if _, ok := loadClaudeCredentials(Env{HomeDir: home}); ok {
		t.Error("oversized configuration accepted")
	}
	if err := os.WriteFile(path, []byte(text), 0600); err != nil {
		t.Fatal(err)
	}
	if _, ok := loadClaudeCredentials(Env{HomeDir: home}); !ok {
		t.Error("valid configuration refused")
	}

	server := testhttp.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = io.WriteString(w, "{}"+strings.Repeat(" ", maxResponseBytes-2))
		if r.URL.Path == "/over" {
			_, _ = io.WriteString(w, "X")
		}
	}))
	defer server.Close()
	for _, test := range []struct {
		path  string
		valid bool
	}{{"/ok", true}, {"/over", false}} {
		req, err := http.NewRequest(http.MethodGet, server.URL+test.path, nil)
		if err != nil {
			t.Fatal(err)
		}
		_, body, err := doJSONRequest(context.Background(), server.Client(), req)
		if (err == nil) != test.valid || !test.valid && len(body) != 0 {
			t.Errorf("%s returned %d bytes, err=%v", test.path, len(body), err)
		}
	}
	for _, body := range []string{`{"status":"failed","data":{"count":12}}`, `{"data":{"code":"UNAUTHORIZED","count":12}}`} {
		if localUsageObject([]byte(body)) != nil {
			t.Error("rejected local result counted as available")
		}
	}
}
