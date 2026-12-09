package localsubs

import (
	"context"
	"os"
	"path/filepath"
	"reflect"
	"testing"

	"aibro.plugins/ai-subscriptions/internal/store"
)

func writeTestFile(t *testing.T, path, content string) {
	t.Helper()
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		t.Fatalf("mkdir %s: %v", path, err)
	}
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatalf("write %s: %v", path, err)
	}
}

func TestAPIScannerDiscoversAndDeduplicatesAcrossAllLocalTools(t *testing.T) {
	home := t.TempDir()

	// 1. ZCode: provider_config.json (OpenAI + Anthropic same relay, plus another relay + sealed/incomplete entries)
	writeTestFile(t, filepath.Join(home, ".zcode", "v2", "provider_config.json"), `{
		"schemaVersion": 1,
		"config": {
			"providerConfigRules": {
				"providerRules": [
					{
						"providerId": "p1",
						"providerName": "云桥一号",
						"config": {
							"access": {"type": "api-key", "apiKey": "yq-shared-relay-key-11111111"},
							"api": {"type": "openai-chat-completions", "baseUrl": "https://api.relay.example/v1"}
						}
					},
					{
						"providerId": "p2",
						"providerName": "云桥Claude",
						"config": {
							"access": {"type": "api-key", "apiKey": "yq-shared-relay-key-11111111"},
							"api": {"type": "anthropic-messages", "baseUrl": "https://api.relay.example"}
						}
					},
					{
						"providerId": "p3",
						"providerName": "OpenKodo",
						"config": {
							"access": {"type": "api-key", "apiKey": "ok_kodo_secret_key_22222222"},
							"api": {"type": "anthropic-messages", "baseUrl": "https://api.openkodo.dev"}
						}
					},
					{
						"providerId": "p-sealed",
						"providerName": "Sealed",
						"config": {
							"access": {"type": "api-key", "apiKey": "enc:v2:os:abcdef123456"},
							"api": {"type": "openai-chat-completions", "baseUrl": "https://sealed.example/v1"}
						}
					},
					{
						"providerId": "p-empty",
						"providerName": "新供应商",
						"config": {"access": {"type": "api-key"}}
					}
				]
			}
		}
	}`)
	writeTestFile(t, filepath.Join(home, ".zcode", "v2", "config.json"), `{
		"provider": {
			"p1": {
				"name": "云桥一号",
				"kind": "openai-compatible",
				"options": {"baseURL": "https://api.relay.example/v1"},
				"models": {"deepseek-flash": {}}
			},
			"p-direct": {
				"name": "DirectSite",
				"kind": "anthropic",
				"options": {"baseURL": "https://direct.example/v1", "apiKey": "sk-direct-key-33333333"},
				"models": {"claude-opus": {}}
			}
		}
	}`)

	// 2. WorkBuddy: models.json with multiple models reusing the same URL + key, plus built-in/sealed noise
	writeTestFile(t, filepath.Join(home, ".workbuddy", "models.json"), `[
		{
			"id": "gemini-3.8-flash",
			"vendor": "Custom",
			"url": "https://api.relay.example/v1/chat/completions",
			"apiKey": "yq-shared-relay-key-11111111"
		},
		{
			"id": "deepseek-flash",
			"vendor": "Custom",
			"url": "https://api.relay.example/v1/chat/completions",
			"apiKey": "yq-shared-relay-key-11111111"
		},
		{
			"id": "second-key-model",
			"vendor": "Custom",
			"url": "https://api.relay.example/v1/chat/completions",
			"apiKey": "yq-second-relay-key-99999999"
		},
		{
			"id": "internal-wb",
			"vendor": "Tencent",
			"url": "https://copilot.tencent.com/v1/chat/completions",
			"apiKey": "sk-internal-should-ignore-12345"
		},
		{
			"id": "sealed-wb",
			"vendor": "Custom",
			"url": "https://wb-sealed.example/v1",
			"apiKey": "$wbEncrypted:deadbeef"
		}
	]`)

	// 3. DSH: profiles/desktop/cordis.patch.yml + .credentials.yaml (flow map refs) + .env
	writeTestFile(t, filepath.Join(home, ".dsh", ".credentials.yaml"), `version: 1
records:
  deepseek-account-platform/default:
    kind: grant
    payload:
      token: ZQ1-oauth-must-not-be-imported
refs: { YQ_API_KEY: "yq-shared-relay-key-11111111", WOYAO_API_KEY: "sk-woyao-key-44444444" }
`)
	writeTestFile(t, filepath.Join(home, ".dsh", ".env"), `YQ_API_KEY=yq-shared-relay-key-11111111
EXTRA_DSH_KEY="sk-dsh-env-key-55555555"
`)
	writeTestFile(t, filepath.Join(home, ".dsh", "profiles", "desktop", "cordis.patch.yml"), `- id: llm-deepseek
  disabled: true
- id: llm-pi-ai
  name: "@deepseek-ai/dsh-llm-pi-ai"
  config:
    providers:
      yq:
        displayName: 云桥
        apiKeyEnv: YQ_API_KEY
        api: openai-completions
        baseURL: https://api.relay.example/v1
        models:
          - id: deepseek-flash
      yq-claude:
        displayName: 云桥 Claude
        apiKeyEnv: YQ_API_KEY
        api: anthropic-messages
        baseURL: https://api.relay.example
      woyao:
        displayName: woyao
        apiKeyEnv: WOYAO_API_KEY
        api: anthropic-messages
        baseURL: https://api.woyao.example
`)

	// 4. MiniMax Code: config.yaml with built-in provider.minimax (ignored!) + custom_provider + ~/.mavis symlink dedup
	writeTestFile(t, filepath.Join(home, ".minimax", "config.yaml"), `logLevel: info
provider:
  minimax:
    name: MiniMax
    npm: "@ai-sdk/anthropic"
    options:
      apiKey: sk-123
      baseURL: https://agent.minimax.cn/mavis/api/v1/llm/v1
custom_provider:
  provider-1:
    name: 云桥
    enabled: true
    api: openai-completions
    options:
      baseURL: https://api.relay.example/v1
      authMode: api-key
      apiKey: yq-shared-relay-key-11111111
  provider-disabled:
    name: DisabledRelay
    enabled: false
    api: openai-completions
    options:
      baseURL: https://disabled.example/v1
      authMode: api-key
      apiKey: sk-disabled-key-00000000
  niu:
    name: niu
    enabled: true
    api: anthropic-messages
    options:
      baseURL: https://api.woyao.example
      authMode: api-key
      apiKey: sk-woyao-key-44444444
`)
	if err := os.Symlink(filepath.Join(home, ".minimax"), filepath.Join(home, ".mavis")); err != nil {
		t.Fatalf("symlink .mavis: %v", err)
	}

	// 5. Hermes: config.yaml + .env
	writeTestFile(t, filepath.Join(home, ".hermes", ".env"), `HERMES_CUSTOM_YUNQIAO_API_KEY=yq-shared-relay-key-11111111
`)
	writeTestFile(t, filepath.Join(home, ".hermes", "config.yaml"), `providers:
  yunqiao:
    base_url: https://api.relay.example/v1
    key_env: HERMES_CUSTOM_YUNQIAO_API_KEY
    model: gemini-3.8-flash
`)

	// 6. Claude Code: one local proxy (must be ignored!) and one profile with remote HTTPS relay (must be scanned!)
	writeTestFile(t, filepath.Join(home, ".claude", "settings.json"), `{
		"env": {
			"ANTHROPIC_BASE_URL": "http://127.0.0.1:3425",
			"ANTHROPIC_AUTH_TOKEN": "magpie-local-proxy-token"
		}
	}`)
	writeTestFile(t, filepath.Join(home, ".claude-work", "settings.json"), `{
		"env": {
			"ANTHROPIC_BASE_URL": "https://claude-relay.example",
			"ANTHROPIC_AUTH_TOKEN": "sk-claude-relay-66666666",
			"ANTHROPIC_MODEL": "claude-sonnet-4"
		}
	}`)

	// 7. Codex CLI: local proxy ignored + remote provider resolved from auth.json
	writeTestFile(t, filepath.Join(home, ".codex", "config.toml"), `
[model_providers.magpie]
base_url = "http://127.0.0.1:3425/v1"

[model_providers.team]
name = "TeamCodex"
base_url = "https://codex-relay.example/v1"
env_key = "TEAM_CODEX_KEY"
`)
	writeTestFile(t, filepath.Join(home, ".codex", "auth.json"), `{
		"TEAM_CODEX_KEY": "sk-codex-team-77777777"
	}`)

	// 8. OpenCode: opencode.json + auth.json
	writeTestFile(t, filepath.Join(home, ".config", "opencode", "opencode.json"), `{
		"provider": {
			"myoc": {
				"name": "MyOpenCode",
				"npm": "@ai-sdk/openai-compatible",
				"options": {"baseURL": "https://oc-relay.example/v1"}
			}
		}
	}`)
	writeTestFile(t, filepath.Join(home, ".local", "share", "opencode", "auth.json"), `{
		"myoc": {"type": "api", "key": "sk-opencode-88888888"}
	}`)

	// 9. Droid / Factory: settings.json custom_models
	writeTestFile(t, filepath.Join(home, ".factory", "settings.json"), `{
		"custom_models": [
			{
				"model": "gpt-5.4",
				"base_url": "https://droid-relay.example/v1",
				"api_key": "sk-droid-99999999",
				"provider": "openai"
			}
		]
	}`)

	// 10. Pi: models-store.json + auth.json
	writeTestFile(t, filepath.Join(home, ".pi", "agent", "models-store.json"), `{
		"providers": {
			"my-pi": {
				"baseUrl": "https://pi-relay.example/v1",
				"api": "openai-completions",
				"apiKey": "PI_CUSTOM_API_KEY"
			}
		}
	}`)

	envMap := map[string]string{
		"PI_CUSTOM_API_KEY": "sk-pi-env-aaaaaaaa",
	}
	scanner := NewAPIScanner(Env{
		HomeDir: home,
		Getenv:  func(k string) string { return envMap[k] },
	})

	results := scanner.ScanLocalAPIs(context.Background())
	byURL := make(map[string]DiscoveredAPIURL, len(results))
	for _, r := range results {
		byURL[r.BaseURL] = r
	}

	// Verify noisy/sealed/loopback/disabled/internal URLs are completely absent.
	for _, forbidden := range []string{
		"http://127.0.0.1:3425/v1",
		"https://agent.minimax.cn/mavis/api/v1/llm/v1",
		"https://copilot.tencent.com/v1",
		"https://sealed.example/v1",
		"https://wb-sealed.example/v1",
		"https://disabled.example/v1",
	} {
		if _, exists := byURL[forbidden]; exists {
			t.Fatalf("forbidden/filtered URL %q must not be discovered", forbidden)
		}
	}

	// Verify cross-tool URL + Key dedup for https://api.relay.example/v1:
	// Appeared in ZCode (openai + anthropic), WorkBuddy (2 models + 2nd key), DSH (openai + anthropic),
	// MiniMax Code (+ .mavis symlink), and Hermes -> MUST collapse into 1 URL with 2 unique keys!
	relay, ok := byURL["https://api.relay.example/v1"]
	if !ok {
		t.Fatalf("expected https://api.relay.example/v1 in results, got keys: %v", results)
	}
	if relay.Protocol != store.ProtocolOpenAI {
		t.Fatalf("expected OpenAI protocol preference when both OpenAI and Anthropic seen, got %q", relay.Protocol)
	}
	wantSources := []string{"DSH", "Hermes", "MiniMax Code", "WorkBuddy", "ZCode"}
	if !reflect.DeepEqual(relay.Sources, wantSources) {
		t.Fatalf("relay sources = %v, want %v", relay.Sources, wantSources)
	}
	if len(relay.Keys) != 2 {
		t.Fatalf("expected 2 deduplicated keys under relay URL, got %d (%+v)", len(relay.Keys), relay.Keys)
	}
	// First key (most sources = 5) is the shared key; second key is WorkBuddy-only.
	if relay.Keys[0].RawKey != "yq-shared-relay-key-11111111" || !reflect.DeepEqual(relay.Keys[0].Sources, wantSources) {
		t.Fatalf("unexpected primary deduplicated key: %+v", relay.Keys[0])
	}
	if relay.Keys[1].RawKey != "yq-second-relay-key-99999999" || !reflect.DeepEqual(relay.Keys[1].Sources, []string{"WorkBuddy"}) {
		t.Fatalf("unexpected secondary key: %+v", relay.Keys[1])
	}

	// Verify cross-tool dedup for https://api.woyao.example/v1 (DSH + MiniMax Code, same key).
	woyao, ok := byURL["https://api.woyao.example/v1"]
	if !ok || len(woyao.Keys) != 1 || !reflect.DeepEqual(woyao.Sources, []string{"DSH", "MiniMax Code"}) {
		t.Fatalf("unexpected woyao candidate: %+v", woyao)
	}
	if woyao.Protocol != store.ProtocolAnthropic {
		t.Fatalf("expected anthropic protocol for woyao, got %q", woyao.Protocol)
	}

	// Verify all remaining tool discoveries succeeded.
	for _, wantURL := range []string{
		"https://api.openkodo.dev/v1",
		"https://direct.example/v1",
		"https://claude-relay.example/v1",
		"https://codex-relay.example/v1",
		"https://oc-relay.example/v1",
		"https://droid-relay.example/v1",
		"https://pi-relay.example/v1",
	} {
		if c, ok := byURL[wantURL]; !ok || len(c.Keys) != 1 {
			t.Fatalf("expected 1 key for %q, got ok=%v cand=%+v", wantURL, ok, c)
		}
	}
}
