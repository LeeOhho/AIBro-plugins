package localsubs

import (
	"bufio"
	"context"
	"encoding/json"
	"net/url"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"

	"aibro.plugins/ai-subscriptions/internal/store"
	"gopkg.in/yaml.v3"
)

const (
	maxConfigFileBytes = 4 * 1024 * 1024
	maxScanProfiles    = 64
)

// DiscoveredAPIKey represents one deduplicated custom API key discovered across local AI tool configs.
// RawKey MUST stay strictly in memory inside the plugin process and NEVER be persisted to storage,
// written to logs, or rendered in declarative UI documents.
type DiscoveredAPIKey struct {
	RawKey         string
	MaskedHint     string
	Sources        []string
	ProtocolHint   string
	SuggestedModel string
}

// DiscoveredAPIURL aggregates all deduplicated custom API keys discovered for one canonical BaseURL.
type DiscoveredAPIURL struct {
	BaseURL        string
	Protocol       string
	Sources        []string
	SuggestedNames []string
	Keys           []DiscoveredAPIKey
}

// APIScanner performs strictly read-only, non-Keychain discovery of user-configured custom API
// endpoints and keys across installed local AI coding tools.
type APIScanner struct {
	env Env
}

// NewDefaultAPIScanner constructs a scanner backed by the host OS filesystem and environment.
func NewDefaultAPIScanner() *APIScanner {
	return &APIScanner{env: Env{}}
}

// NewAPIScanner constructs a scanner with an isolated Env for unit tests.
func NewAPIScanner(env Env) *APIScanner {
	return &APIScanner{env: env}
}

type rawAPIHit struct {
	sourceTool     string
	rawURL         string
	rawKey         string
	protoHint      string
	suggestedName  string
	suggestedModel string
}

// ScanLocalAPIs scans all supported local AI tools in strictly read-only mode (zero Keychain,
// zero external mutations, zero network calls) and returns URL-grouped, key-deduplicated candidates.
func (s *APIScanner) ScanLocalAPIs(ctx context.Context) []DiscoveredAPIURL {
	if s == nil {
		return nil
	}
	if ctx != nil && ctx.Err() != nil {
		return nil
	}

	var hits []rawAPIHit
	collectors := []func(Env) []rawAPIHit{
		scanZCodeAPIs,
		scanWorkBuddyAPIs,
		scanDSHAPIs,
		scanMiniMaxAPIs,
		scanHermesAPIs,
		scanClaudeCodeAPIs,
		scanCodexCLIAPIs,
		scanOpenCodeAPIs,
		scanDroidAPIs,
		scanPiAPIs,
	}
	for _, fn := range collectors {
		if ctx != nil && ctx.Err() != nil {
			break
		}
		hits = append(hits, fn(s.env)...)
	}
	return aggregateAPIHits(hits)
}

func aggregateAPIHits(hits []rawAPIHit) []DiscoveredAPIURL {
	type keyAcc struct {
		rawKey         string
		maskedHint     string
		sources        map[string]struct{}
		protoHint      string
		suggestedModel string
	}
	type urlAcc struct {
		baseURL        string
		hasOpenAI      bool
		proto          string
		sources        map[string]struct{}
		suggestedNames map[string]struct{}
		nameOrder      []string
		keysByRaw      map[string]*keyAcc
		keyOrder       []string
	}

	byURL := make(map[string]*urlAcc)

	for _, h := range hits {
		cleanedKey, ok := sanitizeCustomAPIKey(h.rawKey)
		if !ok {
			continue
		}
		canonicalURL, proto, ok := normalizeCustomAPIURL(h.rawURL, h.protoHint)
		if !ok {
			continue
		}

		ua, exists := byURL[canonicalURL]
		if !exists {
			ua = &urlAcc{
				baseURL:        canonicalURL,
				proto:          proto,
				sources:        make(map[string]struct{}),
				suggestedNames: make(map[string]struct{}),
				keysByRaw:      make(map[string]*keyAcc),
			}
			byURL[canonicalURL] = ua
		}
		if proto == store.ProtocolOpenAI {
			ua.hasOpenAI = true
			ua.proto = store.ProtocolOpenAI
		} else if !ua.hasOpenAI && ua.proto == "" {
			ua.proto = proto
		}
		if h.sourceTool != "" {
			ua.sources[h.sourceTool] = struct{}{}
		}
		if cleanName := sanitizeSuggestedName(h.suggestedName); cleanName != "" {
			lower := strings.ToLower(cleanName)
			if _, seen := ua.suggestedNames[lower]; !seen {
				ua.suggestedNames[lower] = struct{}{}
				ua.nameOrder = append(ua.nameOrder, cleanName)
			}
		}

		ka, kExists := ua.keysByRaw[cleanedKey]
		if !kExists {
			ka = &keyAcc{
				rawKey:         cleanedKey,
				maskedHint:     store.MaskAPIKey(cleanedKey),
				sources:        make(map[string]struct{}),
				protoHint:      proto,
				suggestedModel: sanitizeSuggestedModel(h.suggestedModel),
			}
			ua.keysByRaw[cleanedKey] = ka
			ua.keyOrder = append(ua.keyOrder, cleanedKey)
		} else {
			if proto == store.ProtocolOpenAI {
				ka.protoHint = store.ProtocolOpenAI
			}
			if ka.suggestedModel == "" {
				ka.suggestedModel = sanitizeSuggestedModel(h.suggestedModel)
			}
		}
		if h.sourceTool != "" {
			ka.sources[h.sourceTool] = struct{}{}
		}
	}

	urls := make([]string, 0, len(byURL))
	for u := range byURL {
		urls = append(urls, u)
	}
	sort.Strings(urls)

	out := make([]DiscoveredAPIURL, 0, len(urls))
	for _, u := range urls {
		ua := byURL[u]
		keys := make([]DiscoveredAPIKey, 0, len(ua.keyOrder))
		for _, rawK := range ua.keyOrder {
			ka := ua.keysByRaw[rawK]
			keys = append(keys, DiscoveredAPIKey{
				RawKey:         ka.rawKey,
				MaskedHint:     ka.maskedHint,
				Sources:        sortedSetKeys(ka.sources),
				ProtocolHint:   ka.protoHint,
				SuggestedModel: ka.suggestedModel,
			})
		}
		sort.SliceStable(keys, func(i, j int) bool {
			if len(keys[i].Sources) != len(keys[j].Sources) {
				return len(keys[i].Sources) > len(keys[j].Sources)
			}
			return keys[i].MaskedHint < keys[j].MaskedHint
		})
		out = append(out, DiscoveredAPIURL{
			BaseURL:        ua.baseURL,
			Protocol:       ua.proto,
			Sources:        sortedSetKeys(ua.sources),
			SuggestedNames: ua.nameOrder,
			Keys:           keys,
		})
	}
	return out
}

// MARK: - Tool 1: ZCode (~/.zcode/v2/provider_config.json + v2/config.json + cli/config.json)

func scanZCodeAPIs(env Env) []rawAPIHit {
	home := env.home()
	if home == "" {
		return nil
	}
	roots := []string{filepath.Join(home, ".zcode")}
	if rawSetting, ok := readBoundedFile(filepath.Join(home, ".zcode", "v2", "setting.json")); ok {
		var s struct {
			DataBaseDir string `json:"dataBaseDir"`
		}
		if json.Unmarshal(rawSetting, &s) == nil {
			if base := strings.TrimSpace(s.DataBaseDir); filepath.IsAbs(base) {
				roots = append(roots, filepath.Join(base, ".zcode"))
			}
		}
	}
	roots = dedupResolvedPaths(roots)

	var hits []rawAPIHit
	for _, root := range roots {
		type zcodeCfgMeta struct {
			name    string
			baseURL string
			apiKey  string
			kind    string
			model   string
		}
		cfgByID := make(map[string]zcodeCfgMeta)

		for _, cfgRel := range []string{filepath.Join("v2", "config.json"), filepath.Join("cli", "config.json")} {
			raw, ok := readBoundedFile(filepath.Join(root, cfgRel))
			if !ok {
				continue
			}
			var doc map[string]any
			if json.Unmarshal(raw, &doc) != nil {
				continue
			}
			providers, _ := doc["provider"].(map[string]any)
			for pid, pv := range providers {
				pm, ok := pv.(map[string]any)
				if !ok {
					continue
				}
				opts, _ := pm["options"].(map[string]any)
				meta := zcodeCfgMeta{
					name:    firstNonEmptyString(pm, "name", "displayName"),
					kind:    firstNonEmptyString(pm, "kind", "npm", "api"),
					baseURL: firstNonEmptyString(opts, "baseURL", "baseUrl", "base_url", "url"),
					apiKey:  firstNonEmptyString(opts, "apiKey", "api_key", "key"),
					model:   firstMapKey(pm["models"]),
				}
				if _, exists := cfgByID[pid]; !exists || meta.apiKey != "" {
					cfgByID[pid] = meta
				}
				if meta.baseURL != "" && meta.apiKey != "" {
					hits = append(hits, rawAPIHit{
						sourceTool:     "ZCode",
						rawURL:         meta.baseURL,
						rawKey:         meta.apiKey,
						protoHint:      normalizeProtoHint(meta.kind),
						suggestedName:  meta.name,
						suggestedModel: meta.model,
					})
				}
			}
		}

		if rawProv, ok := readBoundedFile(filepath.Join(root, "v2", "provider_config.json")); ok {
			var doc struct {
				Config struct {
					ProviderConfigRules struct {
						ProviderRules []struct {
							ProviderID   string `json:"providerId"`
							ProviderName string `json:"providerName"`
							Config       struct {
								Access map[string]any `json:"access"`
								API    map[string]any `json:"api"`
							} `json:"config"`
						} `json:"providerRules"`
					} `json:"providerConfigRules"`
				} `json:"config"`
			}
			if json.Unmarshal(rawProv, &doc) == nil {
				for _, rule := range doc.Config.ProviderConfigRules.ProviderRules {
					accessType := strings.ToLower(firstNonEmptyString(rule.Config.Access, "type"))
					if accessType != "" && accessType != "api-key" && accessType != "apikey" {
						continue
					}
					apiKey := firstNonEmptyString(rule.Config.Access, "apiKey", "api_key", "key")
					baseURL := firstNonEmptyString(rule.Config.API, "baseUrl", "baseURL", "base_url", "url")
					apiType := firstNonEmptyString(rule.Config.API, "type", "protocol")
					name := strings.TrimSpace(rule.ProviderName)
					model := ""
					if meta, ok := cfgByID[rule.ProviderID]; ok {
						if baseURL == "" {
							baseURL = meta.baseURL
						}
						if apiKey == "" {
							apiKey = meta.apiKey
						}
						if apiType == "" {
							apiType = meta.kind
						}
						if name == "" {
							name = meta.name
						}
						model = meta.model
					}
					if baseURL == "" || apiKey == "" {
						continue
					}
					hits = append(hits, rawAPIHit{
						sourceTool:     "ZCode",
						rawURL:         baseURL,
						rawKey:         apiKey,
						protoHint:      normalizeProtoHint(apiType),
						suggestedName:  name,
						suggestedModel: model,
					})
				}
			}
		}
	}
	return hits
}

// MARK: - Tool 2: WorkBuddy (~/.workbuddy/models.json, ~/.workbuddy-ai/models.json)

func scanWorkBuddyAPIs(env Env) []rawAPIHit {
	home := env.home()
	if home == "" {
		return nil
	}
	files := dedupResolvedPaths([]string{
		filepath.Join(home, ".workbuddy", "models.json"),
		filepath.Join(home, ".workbuddy-ai", "models.json"),
	})

	var hits []rawAPIHit
	for _, fp := range files {
		raw, ok := readBoundedFile(fp)
		if !ok {
			continue
		}
		var parsed any
		if json.Unmarshal(raw, &parsed) != nil {
			continue
		}
		var items []any
		switch v := parsed.(type) {
		case []any:
			items = v
		case map[string]any:
			for _, k := range []string{"models", "data", "items"} {
				if arr, ok := v[k].([]any); ok {
					items = arr
					break
				}
			}
		}
		for _, item := range items {
			m, ok := item.(map[string]any)
			if !ok {
				continue
			}
			rawURL := firstNonEmptyString(m, "url", "baseURL", "baseUrl", "base_url", "endpoint", "apiBase")
			rawKey := firstNonEmptyString(m, "apiKey", "api_key", "key")
			if rawURL == "" || rawKey == "" {
				continue
			}
			protoHint := firstNonEmptyString(m, "protocol", "apiType", "api", "providerType")
			name := firstNonEmptyString(m, "providerName", "vendor")
			model := firstNonEmptyString(m, "id", "model", "name")
			hits = append(hits, rawAPIHit{
				sourceTool:     "WorkBuddy",
				rawURL:         rawURL,
				rawKey:         rawKey,
				protoHint:      normalizeProtoHint(protoHint),
				suggestedName:  name,
				suggestedModel: model,
			})
		}
	}
	return hits
}

// MARK: - Tool 3: DSH (~/.dsh/profiles/*/cordis*.yml + .credentials.yaml refs + .env)

func scanDSHAPIs(env Env) []rawAPIHit {
	home := env.home()
	if home == "" {
		return nil
	}
	root := filepath.Join(home, ".dsh")
	if _, err := os.Stat(root); err != nil {
		return nil
	}

	// Only read non-OAuth user secret refs (`refs:` in .credentials.yaml) and `.env`.
	secretMaps := make([]map[string]string, 0, 2)
	if rawCred, ok := readBoundedFile(filepath.Join(root, ".credentials.yaml")); ok {
		var credDoc struct {
			Refs map[string]any `yaml:"refs"`
		}
		if yaml.Unmarshal(rawCred, &credDoc) == nil && len(credDoc.Refs) > 0 {
			m := make(map[string]string, len(credDoc.Refs))
			for k, v := range credDoc.Refs {
				if s, ok := v.(string); ok && strings.TrimSpace(s) != "" {
					m[strings.TrimSpace(k)] = strings.TrimSpace(s)
				}
			}
			secretMaps = append(secretMaps, m)
		}
	}
	if dotEnv := parseDotEnvFile(filepath.Join(root, ".env")); len(dotEnv) > 0 {
		secretMaps = append(secretMaps, dotEnv)
	}

	profilesDir := filepath.Join(root, "profiles")
	entries, err := os.ReadDir(profilesDir)
	if err != nil {
		return nil
	}

	var files []string
	count := 0
	for _, entry := range entries {
		if !entry.IsDir() {
			continue
		}
		count++
		if count > maxScanProfiles {
			break
		}
		for _, fname := range []string{"cordis.patch.yml", "cordis.patch.yaml", "cordis.yml", "cordis.yaml"} {
			fp := filepath.Join(profilesDir, entry.Name(), fname)
			if _, err := os.Stat(fp); err == nil {
				files = append(files, fp)
			}
		}
	}
	files = dedupResolvedPaths(files)

	var hits []rawAPIHit
	for _, fp := range files {
		raw, ok := readBoundedFile(fp)
		if !ok {
			continue
		}
		var doc any
		if yaml.Unmarshal(raw, &doc) != nil {
			continue
		}
		var nodes []map[string]any
		switch v := doc.(type) {
		case []any:
			for _, elem := range v {
				if m, ok := asStringMap(elem); ok {
					nodes = append(nodes, m)
				}
			}
		case map[string]any:
			nodes = append(nodes, v)
		}

		for _, node := range nodes {
			if disabled, ok := node["disabled"].(bool); ok && disabled {
				continue
			}
			cfg, ok := asStringMap(node["config"])
			if !ok {
				continue
			}
			providers, ok := asStringMap(cfg["providers"])
			if !ok {
				continue
			}
			for pid, pv := range providers {
				pm, ok := asStringMap(pv)
				if !ok {
					continue
				}
				rawURL := firstNonEmptyString(pm, "baseURL", "baseUrl", "base_url", "url")
				if rawURL == "" {
					continue
				}
				rawKey := resolveSecretValue(firstNonEmptyString(pm, "apiKey", "api_key", "key"), secretMaps, env)
				if rawKey == "" {
					if envName := firstNonEmptyString(pm, "apiKeyEnv", "api_key_env", "keyEnv", "key_env"); envName != "" {
						rawKey = lookupSecretVar(envName, secretMaps, env)
					}
				}
				if rawKey == "" {
					continue
				}
				name := firstNonEmptyString(pm, "displayName", "name")
				if name == "" {
					name = pid
				}
				protoHint := firstNonEmptyString(pm, "api", "protocol", "type")
				model := firstModelIDFromSliceOrMap(pm["models"])
				hits = append(hits, rawAPIHit{
					sourceTool:     "DSH",
					rawURL:         rawURL,
					rawKey:         rawKey,
					protoHint:      normalizeProtoHint(protoHint),
					suggestedName:  name,
					suggestedModel: model,
				})
			}
		}
	}
	return hits
}

// MARK: - Tool 4: MiniMax Code (~/.minimax/config.yaml custom_provider)

func scanMiniMaxAPIs(env Env) []rawAPIHit {
	home := env.home()
	var roots []string
	for _, k := range []string{"MINIMAX_DATA_DIR", "MAVIS_DATA_DIR", "MCODE_HOME"} {
		if v := strings.TrimSpace(env.getenv(k)); v != "" {
			roots = append(roots, v)
		}
	}
	if home != "" {
		roots = append(roots,
			filepath.Join(home, ".minimax"),
			filepath.Join(home, ".mavis"),
			filepath.Join(home, ".minimax-code"),
		)
		if entries, err := os.ReadDir(home); err == nil {
			added := 0
			for _, e := range entries {
				if e.IsDir() && strings.HasPrefix(e.Name(), ".minimax-") {
					roots = append(roots, filepath.Join(home, e.Name()))
					added++
					if added >= 32 {
						break
					}
				}
			}
		}
	}

	var configFiles []string
	for _, root := range roots {
		for _, name := range []string{"config.yaml", "config.yml"} {
			fp := filepath.Join(root, name)
			if _, err := os.Stat(fp); err == nil {
				configFiles = append(configFiles, fp)
			}
		}
	}
	configFiles = dedupResolvedPaths(configFiles)

	var hits []rawAPIHit
	for _, fp := range configFiles {
		raw, ok := readBoundedFile(fp)
		if !ok {
			continue
		}
		var doc map[string]any
		if yaml.Unmarshal(raw, &doc) != nil {
			continue
		}
		// Strictly scan `custom_provider` (skip built-in official `provider.minimax`).
		customProviders, ok := asStringMap(doc["custom_provider"])
		if !ok {
			continue
		}
		for pid, pv := range customProviders {
			pm, ok := asStringMap(pv)
			if !ok {
				continue
			}
			if enabled, has := pm["enabled"].(bool); has && !enabled {
				continue
			}
			opts, ok := asStringMap(pm["options"])
			if !ok {
				continue
			}
			authMode := strings.ToLower(firstNonEmptyString(opts, "authMode", "auth_mode"))
			if authMode != "" && authMode != "api-key" && authMode != "apikey" {
				continue
			}
			rawURL := firstNonEmptyString(opts, "baseURL", "baseUrl", "base_url", "url")
			rawKey := resolveSecretValue(firstNonEmptyString(opts, "apiKey", "api_key", "key"), nil, env)
			if rawURL == "" || rawKey == "" {
				continue
			}
			name := firstNonEmptyString(pm, "name", "displayName")
			if name == "" {
				name = pid
			}
			protoHint := firstNonEmptyString(pm, "api", "npm", "protocol")
			model := firstModelIDFromSliceOrMap(pm["models"])
			hits = append(hits, rawAPIHit{
				sourceTool:     "MiniMax Code",
				rawURL:         rawURL,
				rawKey:         rawKey,
				protoHint:      normalizeProtoHint(protoHint),
				suggestedName:  name,
				suggestedModel: model,
			})
		}
	}
	return hits
}

// MARK: - Tool 5: Hermes (~/.hermes/config.yaml + .env)

func scanHermesAPIs(env Env) []rawAPIHit {
	home := env.home()
	root := strings.TrimSpace(env.getenv("HERMES_HOME"))
	if root == "" && home != "" {
		root = filepath.Join(home, ".hermes")
	}
	if root == "" {
		return nil
	}
	raw, ok := readBoundedFile(filepath.Join(root, "config.yaml"))
	if !ok {
		raw, ok = readBoundedFile(filepath.Join(root, "config.yml"))
		if !ok {
			return nil
		}
	}
	var doc map[string]any
	if yaml.Unmarshal(raw, &doc) != nil {
		return nil
	}

	var secretMaps []map[string]string
	if dotEnv := parseDotEnvFile(filepath.Join(root, ".env")); len(dotEnv) > 0 {
		secretMaps = append(secretMaps, dotEnv)
	}

	var hits []rawAPIHit
	emitFromMap := func(nameFallback string, m map[string]any) {
		rawURL := firstNonEmptyString(m, "base_url", "baseURL", "baseUrl", "endpoint", "url")
		if rawURL == "" {
			return
		}
		rawKey := resolveSecretValue(firstNonEmptyString(m, "api_key", "apiKey", "key"), secretMaps, env)
		if rawKey == "" {
			if envName := firstNonEmptyString(m, "key_env", "api_key_env", "apiKeyEnv"); envName != "" {
				rawKey = lookupSecretVar(envName, secretMaps, env)
			}
		}
		if rawKey == "" {
			return
		}
		name := firstNonEmptyString(m, "name", "display_name", "displayName")
		if name == "" {
			name = nameFallback
		}
		protoHint := firstNonEmptyString(m, "api", "protocol", "provider")
		model := firstNonEmptyString(m, "model", "default_model")
		hits = append(hits, rawAPIHit{
			sourceTool:     "Hermes",
			rawURL:         rawURL,
			rawKey:         rawKey,
			protoHint:      normalizeProtoHint(protoHint),
			suggestedName:  name,
			suggestedModel: model,
		})
	}

	if providers, ok := asStringMap(doc["providers"]); ok {
		for pid, pv := range providers {
			if pm, ok := asStringMap(pv); ok {
				emitFromMap(pid, pm)
			}
		}
	}
	if customProviders, ok := asStringMap(doc["custom_providers"]); ok {
		for pid, pv := range customProviders {
			if pm, ok := asStringMap(pv); ok {
				emitFromMap(pid, pm)
			}
		}
	} else if arr, ok := doc["custom_providers"].([]any); ok {
		for _, item := range arr {
			if pm, ok := asStringMap(item); ok {
				emitFromMap("", pm)
			}
		}
	}
	if modelSec, ok := asStringMap(doc["model"]); ok {
		emitFromMap(firstNonEmptyString(modelSec, "provider"), modelSec)
	}
	return hits
}

// MARK: - Tool 6: Claude Code (~/.claude/settings.json + ~/.claude-*/settings.json)

func scanClaudeCodeAPIs(env Env) []rawAPIHit {
	home := env.home()
	if home == "" {
		return nil
	}
	paths := []string{filepath.Join(home, ".claude", "settings.json")}
	if entries, err := os.ReadDir(home); err == nil {
		added := 0
		for _, e := range entries {
			if e.IsDir() && strings.HasPrefix(e.Name(), ".claude-") {
				paths = append(paths, filepath.Join(home, e.Name(), "settings.json"))
				added++
				if added >= 32 {
					break
				}
			}
		}
	}
	paths = dedupResolvedPaths(paths)

	var hits []rawAPIHit
	for _, fp := range paths {
		raw, ok := readBoundedFile(fp)
		if !ok {
			continue
		}
		var doc struct {
			Env map[string]any `json:"env"`
		}
		if json.Unmarshal(raw, &doc) != nil || len(doc.Env) == 0 {
			continue
		}
		rawURL := firstNonEmptyString(doc.Env, "ANTHROPIC_BASE_URL")
		rawKey := firstNonEmptyString(doc.Env, "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_API_KEY")
		if rawURL == "" || rawKey == "" {
			continue
		}
		model := firstNonEmptyString(doc.Env, "ANTHROPIC_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL", "ANTHROPIC_DEFAULT_OPUS_MODEL")
		hits = append(hits, rawAPIHit{
			sourceTool:     "Claude Code",
			rawURL:         rawURL,
			rawKey:         rawKey,
			protoHint:      store.ProtocolAnthropic,
			suggestedModel: model,
		})
	}
	return hits
}

// MARK: - Tool 7: Codex CLI (~/.codex/config.toml + auth.json)

func scanCodexCLIAPIs(env Env) []rawAPIHit {
	home := env.home()
	root := strings.TrimSpace(env.getenv("CODEX_HOME"))
	if root == "" && home != "" {
		root = filepath.Join(home, ".codex")
	}
	if root == "" {
		return nil
	}
	rawToml, ok := readBoundedFile(filepath.Join(root, "config.toml"))
	if !ok {
		return nil
	}

	authMap := make(map[string]string)
	if rawAuth, ok := readBoundedFile(filepath.Join(root, "auth.json")); ok {
		var authDoc map[string]any
		if json.Unmarshal(rawAuth, &authDoc) == nil {
			for k, v := range authDoc {
				if s, ok := v.(string); ok && strings.TrimSpace(s) != "" {
					authMap[strings.TrimSpace(k)] = strings.TrimSpace(s)
				}
			}
		}
	}
	var secretMaps []map[string]string
	if len(authMap) > 0 {
		secretMaps = append(secretMaps, authMap)
	}

	sections := parseSimpleTOMLSections(string(rawToml))
	var hits []rawAPIHit
	for sectionName, fields := range sections {
		if !strings.HasPrefix(sectionName, "model_providers.") {
			continue
		}
		pid := strings.Trim(strings.TrimPrefix(sectionName, "model_providers."), `"'`)
		if pid == "" || strings.Contains(pid, ".") {
			continue
		}
		rawURL := strings.TrimSpace(fields["base_url"])
		if rawURL == "" {
			continue
		}
		rawKey := resolveSecretValue(firstNonEmpty(fields["api_key"], fields["experimental_bearer_token"]), secretMaps, env)
		if rawKey == "" {
			if envKey := strings.TrimSpace(fields["env_key"]); envKey != "" {
				rawKey = lookupSecretVar(envKey, secretMaps, env)
			} else if k := authMap["OPENAI_API_KEY"]; k != "" {
				rawKey = k
			}
		}
		if rawKey == "" {
			continue
		}
		name := strings.TrimSpace(fields["name"])
		if name == "" {
			name = pid
		}
		hits = append(hits, rawAPIHit{
			sourceTool:    "Codex CLI",
			rawURL:        rawURL,
			rawKey:        rawKey,
			protoHint:     normalizeProtoHint(fields["wire_api"]),
			suggestedName: name,
		})
	}
	return hits
}

// MARK: - Tool 8: OpenCode (~/.config/opencode/opencode.json + ~/.local/share/opencode/auth.json)

func scanOpenCodeAPIs(env Env) []rawAPIHit {
	home := env.home()
	var cfgPaths, authPaths []string
	if xdgCfg := strings.TrimSpace(env.getenv("XDG_CONFIG_HOME")); xdgCfg != "" {
		cfgPaths = append(cfgPaths, filepath.Join(xdgCfg, "opencode", "opencode.json"))
	}
	if xdgData := strings.TrimSpace(env.getenv("XDG_DATA_HOME")); xdgData != "" {
		authPaths = append(authPaths, filepath.Join(xdgData, "opencode", "auth.json"))
	}
	if home != "" {
		cfgPaths = append(cfgPaths,
			filepath.Join(home, ".config", "opencode", "opencode.json"),
			filepath.Join(home, ".opencode", "opencode.json"),
		)
		authPaths = append(authPaths,
			filepath.Join(home, ".local", "share", "opencode", "auth.json"),
		)
	}
	cfgPaths = dedupResolvedPaths(cfgPaths)
	authPaths = dedupResolvedPaths(authPaths)

	authByProvider := make(map[string]string)
	for _, ap := range authPaths {
		raw, ok := readBoundedFile(ap)
		if !ok {
			continue
		}
		var doc map[string]any
		if json.Unmarshal(raw, &doc) != nil {
			continue
		}
		for pid, v := range doc {
			switch tv := v.(type) {
			case string:
				if strings.TrimSpace(tv) != "" {
					authByProvider[pid] = strings.TrimSpace(tv)
				}
			case map[string]any:
				authType := strings.ToLower(firstNonEmptyString(tv, "type"))
				if authType != "" && authType != "api" && authType != "api-key" {
					continue
				}
				if k := firstNonEmptyString(tv, "key", "apiKey", "api_key", "token"); k != "" {
					authByProvider[pid] = k
				}
			}
		}
	}

	var hits []rawAPIHit
	for _, cp := range cfgPaths {
		raw, ok := readBoundedFile(cp)
		if !ok {
			continue
		}
		var doc map[string]any
		if json.Unmarshal(raw, &doc) != nil {
			continue
		}
		providers, ok := doc["provider"].(map[string]any)
		if !ok {
			continue
		}
		for pid, pv := range providers {
			pm, ok := pv.(map[string]any)
			if !ok {
				continue
			}
			opts, _ := pm["options"].(map[string]any)
			rawURL := firstNonEmptyString(opts, "baseURL", "baseUrl", "base_url", "url")
			if rawURL == "" {
				rawURL = firstNonEmptyString(pm, "api", "baseURL", "baseUrl")
			}
			if rawURL == "" {
				continue
			}
			rawKey := resolveSecretValue(firstNonEmptyString(opts, "apiKey", "api_key", "key"), nil, env)
			if rawKey == "" {
				rawKey = authByProvider[pid]
			}
			if rawKey == "" {
				continue
			}
			name := firstNonEmptyString(pm, "name", "displayName")
			if name == "" {
				name = pid
			}
			protoHint := firstNonEmptyString(pm, "npm", "protocol")
			model := firstMapKey(pm["models"])
			hits = append(hits, rawAPIHit{
				sourceTool:     "OpenCode",
				rawURL:         rawURL,
				rawKey:         rawKey,
				protoHint:      normalizeProtoHint(protoHint),
				suggestedName:  name,
				suggestedModel: model,
			})
		}
	}
	return hits
}

// MARK: - Tool 9: Droid / Factory (~/.factory/settings.json custom_models)

func scanDroidAPIs(env Env) []rawAPIHit {
	home := env.home()
	factoryRoot := ""
	if override := strings.TrimSpace(env.getenv("FACTORY_HOME_OVERRIDE")); override != "" {
		factoryRoot = filepath.Join(override, ".factory")
	} else if home != "" {
		factoryRoot = filepath.Join(home, ".factory")
	}
	if factoryRoot == "" {
		return nil
	}
	raw, ok := readBoundedFile(filepath.Join(factoryRoot, "settings.json"))
	if !ok {
		return nil
	}
	var doc map[string]any
	if json.Unmarshal(raw, &doc) != nil {
		return nil
	}
	var entries []any
	for _, k := range []string{"custom_models", "customModels"} {
		if arr, ok := doc[k].([]any); ok {
			entries = append(entries, arr...)
		}
	}
	var hits []rawAPIHit
	for _, elem := range entries {
		m, ok := elem.(map[string]any)
		if !ok {
			continue
		}
		rawURL := firstNonEmptyString(m, "base_url", "baseURL", "baseUrl", "url")
		rawKey := resolveSecretValue(firstNonEmptyString(m, "api_key", "apiKey", "key"), nil, env)
		if rawURL == "" || rawKey == "" {
			continue
		}
		protoHint := firstNonEmptyString(m, "provider", "protocol", "api")
		model := firstNonEmptyString(m, "model", "id")
		name := firstNonEmptyString(m, "provider_name", "providerName")
		hits = append(hits, rawAPIHit{
			sourceTool:     "Droid",
			rawURL:         rawURL,
			rawKey:         rawKey,
			protoHint:      normalizeProtoHint(protoHint),
			suggestedName:  name,
			suggestedModel: model,
		})
	}
	return hits
}

// MARK: - Tool 10: Pi (~/.pi/agent/models-store.json + models.json + auth.json)

func scanPiAPIs(env Env) []rawAPIHit {
	home := env.home()
	agentDir := strings.TrimSpace(env.getenv("PI_CODING_AGENT_DIR"))
	if agentDir == "" && home != "" {
		agentDir = filepath.Join(home, ".pi", "agent")
	}
	if agentDir == "" {
		return nil
	}

	authByProvider := make(map[string]string)
	if rawAuth, ok := readBoundedFile(filepath.Join(agentDir, "auth.json")); ok {
		var authDoc map[string]any
		if json.Unmarshal(rawAuth, &authDoc) == nil {
			for pid, v := range authDoc {
				switch tv := v.(type) {
				case string:
					if strings.TrimSpace(tv) != "" {
						authByProvider[pid] = strings.TrimSpace(tv)
					}
				case map[string]any:
					authType := strings.ToLower(firstNonEmptyString(tv, "type"))
					if authType != "" && authType != "api_key" && authType != "api-key" && authType != "api" {
						continue
					}
					if k := firstNonEmptyString(tv, "key", "apiKey", "api_key"); k != "" {
						authByProvider[pid] = k
					}
				}
			}
		}
	}

	var hits []rawAPIHit
	for _, fname := range []string{"models-store.json", "models.json"} {
		raw, ok := readBoundedFile(filepath.Join(agentDir, fname))
		if !ok {
			continue
		}
		var doc map[string]any
		if json.Unmarshal(raw, &doc) != nil || len(doc) == 0 {
			continue
		}
		providers, ok := doc["providers"].(map[string]any)
		if !ok {
			providers = doc
		}
		for pid, pv := range providers {
			pm, ok := pv.(map[string]any)
			if !ok {
				continue
			}
			rawURL := firstNonEmptyString(pm, "baseUrl", "baseURL", "base_url", "url")
			if rawURL == "" {
				continue
			}
			rawKeyField := firstNonEmptyString(pm, "apiKey", "api_key", "key")
			rawKey := resolveSecretValue(rawKeyField, nil, env)
			if rawKey == "" {
				rawKey = authByProvider[pid]
			}
			if rawKey == "" && isEnvVarIdentifier(rawKeyField) {
				rawKey = lookupSecretVar(rawKeyField, nil, env)
			}
			if rawKey == "" {
				continue
			}
			name := firstNonEmptyString(pm, "name", "displayName")
			if name == "" {
				name = pid
			}
			protoHint := firstNonEmptyString(pm, "api", "protocol")
			model := firstModelIDFromSliceOrMap(pm["models"])
			hits = append(hits, rawAPIHit{
				sourceTool:     "Pi",
				rawURL:         rawURL,
				rawKey:         rawKey,
				protoHint:      normalizeProtoHint(protoHint),
				suggestedName:  name,
				suggestedModel: model,
			})
		}
	}
	return hits
}

// MARK: - Shared Sanitization, Normalization & Parsing Helpers

var envVarNameRE = regexp.MustCompile(`^[A-Za-z_][A-Za-z0-9_]*$`)

func isEnvVarIdentifier(s string) bool {
	s = strings.TrimSpace(s)
	return len(s) >= 2 && len(s) <= 128 && strings.Contains(s, "_") && strings.ToUpper(s) == s && envVarNameRE.MatchString(s)
}

func resolveSecretValue(raw string, secretMaps []map[string]string, env Env) string {
	s := strings.TrimSpace(raw)
	if s == "" {
		return ""
	}
	// {env:VAR}
	if strings.HasPrefix(s, "{env:") && strings.HasSuffix(s, "}") {
		varName := strings.TrimSpace(s[5 : len(s)-1])
		return lookupSecretVar(varName, secretMaps, env)
	}
	// ${VAR}
	if strings.HasPrefix(s, "${") && strings.HasSuffix(s, "}") {
		varName := strings.TrimSpace(s[2 : len(s)-1])
		return lookupSecretVar(varName, secretMaps, env)
	}
	// $VAR
	if strings.HasPrefix(s, "$") && !strings.HasPrefix(s, "$wbEncrypted") && envVarNameRE.MatchString(s[1:]) {
		return lookupSecretVar(s[1:], secretMaps, env)
	}
	// Bare env-var names ending in _KEY / _TOKEN / _SECRET (e.g. "OPENAI_API_KEY" in Pi/YAML configs):
	// resolve if present in local secret maps or env, otherwise drop so the placeholder name is never imported as a key.
	if isEnvVarIdentifier(s) && looksLikeEnvVarSecretName(s) {
		return lookupSecretVar(s, secretMaps, env)
	}
	return s
}

func looksLikeEnvVarSecretName(s string) bool {
	for _, suffix := range []string{"_API_KEY", "_KEY", "_TOKEN", "_SECRET", "_AUTH"} {
		if strings.HasSuffix(s, suffix) {
			return true
		}
	}
	return false
}

func lookupSecretVar(varName string, secretMaps []map[string]string, env Env) string {
	name := strings.TrimSpace(varName)
	if name == "" || !envVarNameRE.MatchString(name) {
		return ""
	}
	for _, m := range secretMaps {
		if v := strings.TrimSpace(m[name]); v != "" {
			return v
		}
	}
	return strings.TrimSpace(env.getenv(name))
}

var placeholderKeys = map[string]bool{
	"dummy": true, "test": true, "none": true, "null": true, "empty": true,
	"placeholder": true, "changeme": true, "replace-me": true, "replace_me": true,
	"your-api-key": true, "your_api_key": true, "api-key": true, "api_key": true,
	"not-needed": true, "not_needed": true, "ollama": true, "lm-studio": true,
	"lmstudio": true, "sk-test": true, "sk-dummy": true, "sk-xxx": true,
	"sk-xxxx": true, "sk-1234": true, "sk-123456": true, "sk-12345678": true,
	"sk-ant-xxx": true, "sk-proj-xxx": true, "sk-placeholder": true,
}

func sanitizeCustomAPIKey(raw string) (string, bool) {
	s := strings.TrimSpace(raw)
	s = strings.Trim(s, `"'`+"`,;")
	s = strings.TrimSpace(s)
	if len(s) >= 7 && strings.EqualFold(s[:7], "bearer ") {
		s = strings.TrimSpace(s[7:])
	}
	if len(s) < 8 || store.ValidateAPIKey(s) != nil {
		return "", false
	}
	lower := strings.ToLower(s)
	for _, bannedPrefix := range []string{
		"enc:v1:", "enc:v2:", "$wbencrypted", "safestorage:", "op://", "keychain:", "${", "{env:", "$", "<", "[",
	} {
		if strings.HasPrefix(lower, bannedPrefix) {
			return "", false
		}
	}
	if placeholderKeys[lower] {
		return "", false
	}
	return s, true
}

var ignoredInternalAPIHosts = map[string]bool{
	"agent.minimax.cn":     true,
	"agent.minimaxi.com":   true,
	"agent.minimax.io":     true,
	"copilot.tencent.com":  true,
	"www.workbuddy.cn":     true,
	"workbuddy.cn":         true,
	"www.workbuddy.ai":     true,
	"workbuddy.ai":         true,
	"wb.tencentbuddy.com":  true,
	"zcode.z.ai":           true,
}

func normalizeCustomAPIURL(rawURL, protoHint string) (string, string, bool) {
	canonical, inferredProto, err := store.NormalizeBaseURL(rawURL)
	if err != nil {
		return "", "", false
	}
	u, err := url.Parse(canonical)
	if err != nil || u == nil {
		return "", "", false
	}
	// Strictly HTTPS remote endpoints only (filters http://127.0.0.1 / localhost local proxies).
	if !strings.EqualFold(u.Scheme, "https") {
		return "", "", false
	}
	host := strings.ToLower(u.Hostname())
	if host == "" || isLoopbackTarget(host) || host == "0.0.0.0" || strings.HasSuffix(host, ".local") {
		return "", "", false
	}
	if ignoredInternalAPIHosts[host] {
		return "", "", false
	}

	proto := inferredProto
	// Official Anthropic / Gemini hosts keep their strict inferred protocol;
	// third-party relays adopt protoHint when provided.
	if host != "api.anthropic.com" && !strings.HasSuffix(host, ".anthropic.com") &&
		host != "generativelanguage.googleapis.com" {
		if p := normalizeProtoHint(protoHint); p != "" {
			proto = p
		}
	}
	return canonical, proto, true
}

func normalizeProtoHint(raw string) string {
	s := strings.ToLower(strings.TrimSpace(raw))
	if s == "" {
		return ""
	}
	switch {
	case strings.Contains(s, "anthropic") || strings.Contains(s, "claude"):
		return store.ProtocolAnthropic
	case strings.Contains(s, "gemini") || strings.Contains(s, "google"):
		return store.ProtocolGemini
	case strings.Contains(s, "openai") || strings.Contains(s, "responses") || strings.Contains(s, "chat-completion"):
		return store.ProtocolOpenAI
	default:
		return ""
	}
}

func sanitizeSuggestedName(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" || len(s) > 64 || strings.ContainsAny(s, "\x00\r\n") {
		return ""
	}
	switch strings.ToLower(s) {
	case "custom", "default", "new provider", "new-provider", "新供应商", "openai", "anthropic":
		return ""
	}
	return s
}

func sanitizeSuggestedModel(raw string) string {
	s := strings.TrimSpace(raw)
	if s == "" || len(s) > 256 || strings.ContainsAny(s, "\x00\r\n") {
		return ""
	}
	return s
}

func readBoundedFile(path string) ([]byte, bool) {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() || info.Size() <= 0 || info.Size() > maxConfigFileBytes {
		return nil, false
	}
	raw, err := os.ReadFile(path)
	if err != nil || len(raw) == 0 {
		return nil, false
	}
	return raw, true
}

func dedupResolvedPaths(paths []string) []string {
	seen := make(map[string]struct{}, len(paths))
	out := make([]string, 0, len(paths))
	for _, p := range paths {
		if strings.TrimSpace(p) == "" {
			continue
		}
		clean := filepath.Clean(p)
		key := clean
		if resolved, err := filepath.EvalSymlinks(clean); err == nil {
			key = resolved
		}
		if _, exists := seen[key]; exists {
			continue
		}
		seen[key] = struct{}{}
		out = append(out, clean)
	}
	return out
}

func parseDotEnvFile(path string) map[string]string {
	raw, ok := readBoundedFile(path)
	if !ok {
		return nil
	}
	out := make(map[string]string)
	sc := bufio.NewScanner(strings.NewReader(string(raw)))
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "export ") {
			line = strings.TrimSpace(line[7:])
		}
		eq := strings.IndexByte(line, '=')
		if eq <= 0 {
			continue
		}
		key := strings.TrimSpace(line[:eq])
		val := strings.TrimSpace(line[eq+1:])
		if !envVarNameRE.MatchString(key) || val == "" {
			continue
		}
		if len(val) >= 2 && ((val[0] == '"' && val[len(val)-1] == '"') || (val[0] == '\'' && val[len(val)-1] == '\'')) {
			val = val[1 : len(val)-1]
		} else if idx := strings.Index(val, " #"); idx >= 0 {
			val = strings.TrimSpace(val[:idx])
		}
		if val != "" {
			out[key] = val
		}
	}
	return out
}

func parseSimpleTOMLSections(text string) map[string]map[string]string {
	sections := make(map[string]map[string]string)
	current := ""
	sc := bufio.NewScanner(strings.NewReader(text))
	for sc.Scan() {
		line := strings.TrimSpace(sc.Text())
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if strings.HasPrefix(line, "[") && !strings.HasPrefix(line, "[[") {
			if closeIdx := strings.IndexByte(line, ']'); closeIdx > 1 {
				current = strings.TrimSpace(line[1:closeIdx])
				if _, ok := sections[current]; !ok {
					sections[current] = make(map[string]string)
				}
			}
			continue
		}
		if current == "" {
			continue
		}
		eq := strings.IndexByte(line, '=')
		if eq <= 0 {
			continue
		}
		k := strings.Trim(strings.TrimSpace(line[:eq]), `"'`)
		v := strings.TrimSpace(line[eq+1:])
		if k == "" || v == "" {
			continue
		}
		if v[0] == '"' {
			if end := strings.IndexByte(v[1:], '"'); end >= 0 {
				v = v[1 : 1+end]
			}
		} else if v[0] == '\'' {
			if end := strings.IndexByte(v[1:], '\''); end >= 0 {
				v = v[1 : 1+end]
			}
		} else {
			if hash := strings.IndexByte(v, '#'); hash >= 0 {
				v = strings.TrimSpace(v[:hash])
			}
		}
		sections[current][k] = v
	}
	return sections
}

func asStringMap(v any) (map[string]any, bool) {
	if v == nil {
		return nil, false
	}
	if m, ok := v.(map[string]any); ok {
		return m, true
	}
	if m, ok := v.(map[any]any); ok {
		out := make(map[string]any, len(m))
		for k, val := range m {
			if ks, ok := k.(string); ok {
				out[ks] = val
			}
		}
		return out, true
	}
	return nil, false
}

func firstMapKey(v any) string {
	m, ok := asStringMap(v)
	if !ok || len(m) == 0 {
		return ""
	}
	keys := make([]string, 0, len(m))
	for k := range m {
		if strings.TrimSpace(k) != "" {
			keys = append(keys, strings.TrimSpace(k))
		}
	}
	sort.Strings(keys)
	if len(keys) == 0 {
		return ""
	}
	return keys[0]
}

func firstModelIDFromSliceOrMap(v any) string {
	if arr, ok := v.([]any); ok {
		for _, elem := range arr {
			if s, ok := elem.(string); ok && strings.TrimSpace(s) != "" {
				return strings.TrimSpace(s)
			}
			if m, ok := asStringMap(elem); ok {
				if id := firstNonEmptyString(m, "id", "model", "name"); id != "" {
					return id
				}
			}
		}
	}
	return firstMapKey(v)
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if t := strings.TrimSpace(v); t != "" {
			return t
		}
	}
	return ""
}

func sortedSetKeys(m map[string]struct{}) []string {
	out := make([]string, 0, len(m))
	for k := range m {
		out = append(out, k)
	}
	sort.Strings(out)
	return out
}
