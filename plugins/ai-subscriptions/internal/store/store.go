package store

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"strconv"
	"strings"
	"time"
	"unicode"

	"aibro.plugins/ai-subscriptions/internal/endpoint"
	"aibro.plugins/ai-subscriptions/internal/hostrpc"
)

const (
	StateStorageKey    = "state.v1"
	MaxProviders       = 120
	MaxKeysPerProvider = 64
	MaxTotalKeys       = 254
	MaxURLBytes        = 8 * 1024
	MaxNameBytes       = 512
	MaxModelBytes      = 4 * 1024
	MaxKeyBytes        = 4 * 1024
	MaxHistoryPoints   = 60
)

// Protocol constants aligned with gatewayv1.ProviderProtocol.
const (
	ProtocolOpenAI    = "openai"
	ProtocolAnthropic = "anthropic"
	ProtocolGemini    = "gemini"
)

// QuotaKind constants.
const (
	QuotaKindPercent  = "percent"
	QuotaKindMoney    = "money"
	QuotaKindPoints   = "points"
	QuotaKindQuantity = "quantity"
)

// QuotaScope distinguishes account-wide shared wallets from per-key independent token pools.
const (
	QuotaScopeAccount = "account"
	QuotaScopeKey     = "key"
)

// QuotaAggregation controls how multiple enabled credentials under one URL combine non-percent balances.
const (
	QuotaAggAuto   = ""       // Automatic: account-scoped endpoints share balance; key-scoped endpoints sum
	QuotaAggShared = "shared" // Shared account balance (never sum across keys)
	QuotaAggSum    = "sum"    // Independent keys / distinct accounts (sum across keys)
)

// QuotaItem represents one normalized quota reading.
type QuotaItem struct {
	Scope     string  `json:"scope,omitempty"` // Optional entitlement role. Legacy request counters are excluded from live projections.
	Pool      string  `json:"pool,omitempty"`  // Factory Standard and Droid Core have independent windows
	Unlimited bool    `json:"unlimited,omitempty"`
	Kind      string  `json:"kind"`               // percent | money | points | quantity
	Window    string  `json:"window,omitempty"`   // fiveHour | daily | sevenDay | monthly | overall
	Currency  string  `json:"currency,omitempty"` // USD | CNY | ...
	Unit      string  `json:"unit,omitempty"`
	Amount    float64 `json:"amount"`
	ResetAt   string  `json:"resetAt,omitempty"`
}

// CredentialRecord stores non-secret metadata and cached diagnostics for one API key under a URL.
// Raw API keys are NEVER placed in this struct; they live strictly in host AES-GCM secrets vault.
type CredentialRecord struct {
	ID                  string      `json:"id"`
	Label               string      `json:"label"`
	MaskedHint          string      `json:"maskedHint"`
	Enabled             bool        `json:"enabled"`
	SelectedModel       string      `json:"selectedModel,omitempty"`
	Models              []string    `json:"models,omitempty"`
	ModelsCheckedAt     string      `json:"modelsCheckedAt,omitempty"`
	ConnectionState     string      `json:"connectionState"` // untested | connected | failed
	ConnectionError     string      `json:"connectionError,omitempty"`
	ConnectionErrorCode string      `json:"connectionErrorCode,omitempty"`
	Quotas              []QuotaItem `json:"quotas,omitempty"`
	LastBalance         *QuotaItem  `json:"lastBalance,omitempty"`
	LastBalanceAt       string      `json:"lastBalanceAt,omitempty"`
	QuotaScope          string      `json:"quotaScope,omitempty"` // "" | account | key
	QuotaHintBackend    int32       `json:"quotaHintBackend,omitempty"`
	QuotaHintPath       string      `json:"quotaHintPath,omitempty"`
	QuotaError          string      `json:"quotaError,omitempty"`
	QuotaUnsupported    bool        `json:"quotaUnsupported,omitempty"`
	QuotaNotEntitled    bool        `json:"quotaNotEntitled,omitempty"`
	InvocationState     string      `json:"invocationState,omitempty"` // "" | verified | failed
	InvocationModel     string      `json:"invocationModel,omitempty"`
	InvocationDetail    string      `json:"invocationDetail,omitempty"`
	InvocationCheckedAt string      `json:"invocationCheckedAt,omitempty"`
	LastCheckedAt       string      `json:"lastCheckedAt,omitempty"`
	History             []float64   `json:"history,omitempty"`
	HistoryAt           []string    `json:"historyAt,omitempty"`
	BalanceHistory      []float64   `json:"balanceHistory,omitempty"`
	BalanceHistoryAt    []string    `json:"balanceHistoryAt,omitempty"`
	ConsecutiveFailures int         `json:"consecutiveFailures,omitempty"`
	BackoffUntil        string      `json:"backoffUntil,omitempty"`
}

// ProviderRecord represents one user-named API base URL with 1..N encrypted API keys.
type ProviderRecord struct {
	ID               string             `json:"id"`
	Name             string             `json:"name"`
	BaseURL          string             `json:"baseURL"`
	Protocol         string             `json:"protocol"`
	Expanded         bool               `json:"expanded"`
	ShowKeyBreakdown bool               `json:"showKeyBreakdown,omitempty"`
	QuotaAggregation string             `json:"quotaAggregation,omitempty"` // "" (auto) | shared | sum
	CreatedAt        string             `json:"createdAt"`
	Credentials      []CredentialRecord `json:"credentials"`
}

// CodexSnapshot caches the latest read-only official Codex quota result.
type CodexSnapshot struct {
	Status            string    `json:"status"` // idle | available | freePlan | signedOut | applicationMissing | unavailable
	MaskedEmail       string    `json:"maskedEmail,omitempty"`
	PlanType          string    `json:"planType,omitempty"` // free | go | plus | pro | team | business | enterprise | edu
	FiveHourPercent   *float64  `json:"fiveHourPercent,omitempty"`
	SevenDayPercent   *float64  `json:"sevenDayPercent,omitempty"`
	MonthlyPercent    *float64  `json:"monthlyPercent,omitempty"`
	FiveHourResetAt   string    `json:"fiveHourResetAt,omitempty"`
	SevenDayResetAt   string    `json:"sevenDayResetAt,omitempty"`
	MonthlyResetAt    string    `json:"monthlyResetAt,omitempty"`
	LastCheckedAt     string    `json:"lastCheckedAt,omitempty"`
	HistoryFiveHour   []float64 `json:"historyFiveHour,omitempty"`
	HistoryFiveHourAt []string  `json:"historyFiveHourAt,omitempty"`
	HistorySevenDay   []float64 `json:"historySevenDay,omitempty"`
	HistoryMonthly    []float64 `json:"historyMonthly,omitempty"`
	HistorySevenDayAt []string  `json:"historySevenDayAt,omitempty"`
	HistoryMonthlyAt  []string  `json:"historyMonthlyAt,omitempty"`
}

// LocalSubSnapshot stores a strictly read-only, non-secret quota snapshot detected from a local AI tool
// (e.g., MiniMax Code, Droid, Grok Build, WorkBuddy, ZCode, Claude Code, Kimi Code, GitHub Copilot).
// Tools that are absent, Keychain-locked, or report no quota remain hidden.
type LocalSubSnapshot struct {
	FactoryIdentity *FactoryIdentity `json:"factoryIdentity,omitempty"`
	ID              string           `json:"id"`
	Name            string           `json:"name"`
	Symbol          string           `json:"symbol"`
	Status          string           `json:"status"` // available | absent
	Plan            string           `json:"plan,omitempty"`
	Quotas          []QuotaItem      `json:"quotas,omitempty"`
	LastCheckedAt   string           `json:"lastCheckedAt,omitempty"`
}

// FocusTarget identifies which subscription drives the menu bar.
// API focus operates at the provider (URL) level so multi-key services display their aggregated sum.
type FocusTarget struct {
	Kind         string `json:"kind"` // codex | local | provider (legacy "credential" is upgraded to "provider")
	LocalID      string `json:"localId,omitempty"`
	ProviderID   string `json:"providerId,omitempty"`
	CredentialID string `json:"credentialId,omitempty"`
}

// State is the complete non-secret persisted state stored via host.storage.
type RemovedService struct {
	Provider  ProviderRecord `json:"provider"`
	Position  int            `json:"position"`
	Focus     *FocusTarget   `json:"focus,omitempty"`
	ExpiresAt time.Time      `json:"expiresAt"`
	Receipt   string         `json:"receipt"`
}

type State struct {
	// A short-lived recovery record never includes an API key. The owner vault retains the original key until expiry.
	RemovedServices   []RemovedService   `json:"removedServices,omitempty"`
	ServiceRevision   uint64             `json:"-"`
	Factory           FactoryState       `json:"-"` // independently persisted, so a concurrent provider refresh cannot revert an account change
	SchemaVersion     int                `json:"schemaVersion"`
	LegacyMigrated    bool               `json:"legacyMigrated,omitempty"`
	LastFullRefreshAt string             `json:"lastFullRefreshAt,omitempty"`
	Codex             CodexSnapshot      `json:"codex"`
	LocalSubs         []LocalSubSnapshot `json:"localSubs,omitempty"`
	Providers         []ProviderRecord   `json:"providers"`
	Focus             FocusTarget        `json:"focus"`
	QuotaThreshold    int                `json:"quotaThreshold,omitempty"`
	MuteQuotaAlerts   bool               `json:"muteQuotaAlerts,omitempty"`
	PageFilter        string             `json:"pageFilter,omitempty"` // "" (all) | attention | periodic | balance
}

// NewDefaultState creates an empty initial state with Codex as default focus.
func NewDefaultState() State {
	return State{
		SchemaVersion: 1,
		Codex:         CodexSnapshot{Status: "idle"},
		LocalSubs:     []LocalSubSnapshot{},
		Providers:     []ProviderRecord{},
		Factory:       FactoryState{SchemaVersion: FactorySchemaVersionV2},
		Focus:         FocusTarget{Kind: "codex"},
	}
}

// NewID generates a random 16-byte lowercase hex identifier safe for vault/storage keys.
func NewID() string {
	var buf [16]byte
	rand.Read(buf[:]) // Go 1.27 fills the entire slice or stops. Never reuse a fallback ID.
	return hex.EncodeToString(buf[:])
}

// ProviderVaultKey returns the namespaced vault key storing all encrypted API keys for one URL provider.
func ProviderVaultKey(providerID string) string {
	return "provider_keys:" + providerID
}

// LoadState reads State from host scoped storage.
func LoadState(ctx context.Context, host hostrpc.HostClient) (State, error) {
	st := NewDefaultState()
	if host == nil {
		return st, nil
	}
	exists, err := host.StorageGet(ctx, StateStorageKey, &st)
	if err != nil {
		return st, err
	}
	if !exists {
		st = NewDefaultState()
	}
	var loadedFactory FactoryState
	factoryExists, err := host.StorageGet(ctx, FactoryStorageKey, &loadedFactory)
	if err != nil {
		return st, err
	}
	if factoryExists {
		st.Factory = loadedFactory
	} else {
		st.Factory = FactoryState{SchemaVersion: FactorySchemaVersionV2}
	}
	if err := st.validateIdentity(); err != nil {
		return st, err
	}
	if st.SchemaVersion == 0 {
		st.SchemaVersion = 1
	}
	if st.Codex.Status == "" {
		st.Codex.Status = "idle"
	}
	if st.Focus.Kind == "credential" && st.Focus.ProviderID != "" {
		st.Focus = FocusTarget{
			Kind:       "provider",
			ProviderID: st.Focus.ProviderID,
		}
	} else if st.Focus.Kind != "codex" && st.Focus.Kind != "provider" && !(st.Focus.Kind == "local" && st.Focus.LocalID != "") {
		st.Focus = FocusTarget{Kind: "codex"}
	}
	if st.LocalSubs == nil {
		st.LocalSubs = []LocalSubSnapshot{}
	}
	if st.Providers == nil {
		st.Providers = []ProviderRecord{}
	}
	return st, nil
}

// SaveState persists non-secret State via host scoped storage.
func SaveState(ctx context.Context, host hostrpc.HostClient, st State) error {
	if host == nil {
		return nil
	}
	st.SchemaVersion = 1
	return host.StorageSet(ctx, StateStorageKey, st)
}

// LoadProviderSecrets loads the map[credentialID]rawAPIKey for a provider from the host AES-GCM vault.
func LoadProviderSecrets(ctx context.Context, host hostrpc.HostClient, providerID string) (map[string]string, error) {
	if host == nil {
		return map[string]string{}, nil
	}
	raw, exists, err := host.SecretGet(ctx, ProviderVaultKey(providerID))
	if err != nil {
		return nil, err
	}
	if !exists {
		return map[string]string{}, nil
	}
	var out map[string]string
	if err := json.Unmarshal([]byte(raw), &out); err != nil {
		return nil, err
	}
	if out == nil {
		return nil, errors.New("invalid provider vault record")
	}
	return out, nil
}

// SaveProviderSecrets persists map[credentialID]rawAPIKey for a provider in the host AES-GCM vault.
func SaveProviderSecrets(ctx context.Context, host hostrpc.HostClient, providerID string, secrets map[string]string) error {
	if host == nil {
		return nil
	}
	if len(secrets) == 0 {
		return host.SecretDelete(ctx, ProviderVaultKey(providerID))
	}
	encoded, err := json.Marshal(secrets)
	if err != nil {
		return err
	}
	return host.SecretSet(ctx, ProviderVaultKey(providerID), string(encoded))
}

// DeleteProviderSecrets wipes all encrypted keys for a provider from the host AES-GCM vault.
func DeleteProviderSecrets(ctx context.Context, host hostrpc.HostClient, providerID string) error {
	if host == nil {
		return nil
	}
	return host.SecretDelete(ctx, ProviderVaultKey(providerID))
}

// ValidateProviderName enforces that every URL has an explicit, valid user-provided name.
func ValidateProviderName(raw string) (string, error) {
	if strings.ContainsAny(raw, "\x00\r\n") {
		return "", errors.New("服务名称不能包含换行或控制字符。")
	}
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "", errors.New("请为这个 API 地址输入名称。")
	}
	if len(trimmed) > MaxNameBytes {
		return "", errors.New("服务名称过长，请缩短至 512 字节以内。")
	}
	return trimmed, nil
}

// ValidateOptionalModel validates an optional user-entered model name.
func ValidateOptionalModel(raw string) (string, error) {
	if strings.ContainsAny(raw, "\x00\r\n") {
		return "", errors.New("模型名称不能包含换行或控制字符。")
	}
	trimmed := strings.TrimSpace(raw)
	if len(trimmed) > MaxModelBytes {
		return "", errors.New("模型名称过长。")
	}
	return trimmed, nil
}

// NormalizeBaseURL normalizes a user-pasted URL and infers its protocol (openai / anthropic / gemini),
// accepting only remote HTTPS API endpoints.
func NormalizeBaseURL(raw string) (string, string, error) {
	value := strings.TrimSpace(raw)
	value = strings.Trim(value, `"'`+"`")
	value = strings.TrimSpace(value)
	if value == "" || len(value) > MaxURLBytes {
		return "", "", endpoint.Invalid
	}
	if strings.ContainsAny(value, "\x00\r\n\t ") {
		return "", "", errors.New("API 地址不能包含空白或控制字符。")
	}
	if !strings.Contains(value, "://") {
		value = "https://" + value
	}
	u, err := url.Parse(value)
	if err != nil || u == nil {
		return "", "", endpoint.Invalid
	}
	if u.User != nil {
		return "", "", errors.New("API 地址中不允许嵌入账号密码。")
	}
	if err := endpoint.Validate(u); err != nil {
		return "", "", err
	}
	host := strings.ToLower(u.Hostname())
	port := u.Port()
	if port == "443" {
		port = ""
	}
	if port != "" {
		if strings.Contains(host, ":") {
			u.Host = "[" + host + "]:" + port
		} else {
			u.Host = host + ":" + port
		}
	} else {
		if strings.Contains(host, ":") {
			u.Host = "[" + host + "]"
		} else {
			u.Host = host
		}
	}
	u.Scheme = "https"
	u.RawQuery = ""
	u.Fragment = ""

	path := u.Path
	for len(path) > 1 && strings.HasSuffix(path, "/") {
		path = path[:len(path)-1]
	}

	proto := inferProtocol(host, path)

	if proto == ProtocolGemini {
		if idx := strings.Index(strings.ToLower(path), "/models/"); idx >= 0 {
			path = path[:idx]
		}
	}
	lowerPath := strings.ToLower(path)
	for _, suffix := range []string{"/chat/completions", "/responses", "/completions", "/embeddings", "/models", "/messages"} {
		if strings.HasSuffix(lowerPath, suffix) {
			path = path[:len(path)-len(suffix)]
			break
		}
	}
	if path == "" || path == "/" {
		if proto == ProtocolGemini {
			path = "/v1beta"
		} else {
			path = "/v1"
		}
	}
	for len(path) > 1 && strings.HasSuffix(path, "/") {
		path = path[:len(path)-1]
	}
	u.Path = path
	u.RawPath = ""

	return u.String(), proto, nil
}

func inferProtocol(host, path string) string {
	lowerHost := strings.ToLower(host)
	lowerPath := strings.ToLower(path)
	if lowerHost == "api.anthropic.com" || strings.HasSuffix(lowerHost, ".anthropic.com") || strings.HasSuffix(lowerPath, "/messages") {
		return ProtocolAnthropic
	}
	if lowerHost == "generativelanguage.googleapis.com" ||
		strings.Contains(lowerPath, "/v1beta/models/") ||
		strings.Contains(lowerPath, ":generatecontent") ||
		strings.Contains(lowerPath, ":streamgeneratecontent") {
		return ProtocolGemini
	}
	return ProtocolOpenAI
}

// ParseAPIKeys extracts, normalizes, validates, and deduplicates one or multiple API keys
// from the single masked SecretField plus optional multiline TextEditor input.
func ParseAPIKeys(singleKey, multilineKeys string) ([]string, int, error) {
	var rawLines []string
	if strings.TrimSpace(singleKey) != "" {
		rawLines = append(rawLines, strings.Split(singleKey, "\n")...)
	}
	if strings.TrimSpace(multilineKeys) != "" {
		rawLines = append(rawLines, strings.Split(multilineKeys, "\n")...)
	}

	seen := make(map[string]struct{}, len(rawLines))
	keys := make([]string, 0, len(rawLines))
	duplicates := 0

	for _, line := range rawLines {
		cleaned := cleanSingleAPIKey(line)
		if cleaned == "" {
			continue
		}
		if err := ValidateAPIKey(cleaned); err != nil {
			return nil, 0, err
		}
		if _, exists := seen[cleaned]; exists {
			duplicates++
			continue
		}
		seen[cleaned] = struct{}{}
		keys = append(keys, cleaned)
	}

	if len(keys) == 0 {
		return nil, 0, errors.New("请至少录入一把有效的 API Key（可在加密框输入，或在多行框每行粘贴一把）。")
	}
	if len(keys) > MaxKeysPerProvider {
		return nil, 0, fmt.Errorf("同一 API 地址最多录入 %d 把 Key。", MaxKeysPerProvider)
	}
	return keys, duplicates, nil
}

func cleanSingleAPIKey(line string) string {
	s := strings.TrimSpace(line)
	s = strings.Trim(s, `"'`+"`,;")
	s = strings.TrimSpace(s)
	if len(s) >= 7 && strings.EqualFold(s[:7], "bearer ") {
		s = strings.TrimSpace(s[7:])
	}
	return s
}

// ValidateAPIKey ensures a single key is syntactically safe for HTTP headers and vault storage.
func ValidateAPIKey(key string) error {
	if len(key) < 4 {
		return errors.New("API Key 长度过短，请检查后重试。")
	}
	if len(key) > MaxKeyBytes {
		return errors.New("API Key 超过长度上限。")
	}
	for _, r := range key {
		if r <= 0x20 || r == 0x7f || unicode.IsSpace(r) {
			return errors.New("API Key 包含空白或无效控制字符，请检查是否误粘了额外文本。")
		}
	}
	return nil
}

// MaskAPIKey returns a safe non-secret hint for display in UI lists.
func MaskAPIKey(raw string) string {
	r := []rune(raw)
	if len(r) >= 10 {
		return string(r[:3]) + "•••" + string(r[len(r)-4:])
	}
	if len(r) >= 4 {
		return "•••" + string(r[len(r)-2:])
	}
	return "••••"
}

// AppendHistory appends a clamped [0, 1] fraction point to a sparkline ring buffer.
func AppendHistory(existing []float64, fraction float64) []float64 {
	if fraction < 0 {
		fraction = 0
	}
	if fraction > 1 {
		fraction = 1
	}
	out := append(existing, fraction)
	if len(out) > MaxHistoryPoints {
		out = out[len(out)-MaxHistoryPoints:]
	}
	return out
}

// AppendTimedHistory appends a raw numeric sample and its timestamp to aligned ring buffers.
// Existing samples without prior timestamps are zero-padded so vals and times always match in length.
func AppendTimedHistory(vals []float64, times []string, val float64, ts string) ([]float64, []string) {
	alignedTimes := append([]string(nil), times...)
	if len(alignedTimes) < len(vals) {
		pad := make([]string, len(vals)-len(alignedTimes))
		alignedTimes = append(pad, alignedTimes...)
	} else if len(alignedTimes) > len(vals) {
		alignedTimes = alignedTimes[len(alignedTimes)-len(vals):]
	}
	outVals := append(append([]float64(nil), vals...), val)
	outTimes := append(alignedTimes, ts)
	if len(outVals) > MaxHistoryPoints {
		cut := len(outVals) - MaxHistoryPoints
		outVals = outVals[cut:]
		outTimes = outTimes[cut:]
	}
	return outVals, outTimes
}

// AppendTimedPercentHistory appends a clamped [0, 1] fraction sample and aligned timestamp.
func AppendTimedPercentHistory(vals []float64, times []string, fraction float64, ts string) ([]float64, []string) {
	if fraction < 0 {
		fraction = 0
	}
	if fraction > 1 {
		fraction = 1
	}
	return AppendTimedHistory(vals, times, fraction, ts)
}

// TotalCredentialCount returns total stored API keys across all providers.
func (s *State) TotalCredentialCount() int {
	total := 0
	for _, p := range s.Providers {
		total += len(p.Credentials)
	}
	return total
}

// FindProviderByID locates a provider index by ID.
func (s *State) FindProviderByID(id string) int {
	for i := range s.Providers {
		if s.Providers[i].ID == id {
			return i
		}
	}
	return -1
}

// CanonicalURL normalizes a URL to its site-level canonical form for cross-protocol URL deduplication.
func CanonicalURL(raw string) string {
	if norm, _, err := NormalizeBaseURL(raw); err == nil {
		return norm
	}
	return strings.TrimSpace(raw)
}

// InferQuotaScopeFromURL returns QuotaScopeAccount for well-known official APIs whose quota endpoints
// report an account/organization-wide shared balance across all API keys under that account.
func InferQuotaScopeFromURL(raw string) string {
	canon := CanonicalURL(raw)
	if canon == "" {
		return ""
	}
	u, err := url.Parse(canon)
	if err != nil || u == nil {
		return ""
	}
	host := strings.ToLower(u.Hostname())
	switch {
	case host == "api.deepseek.com",
		host == "api.openai.com",
		host == "api.openkodo.dev",
		host == "openkodo.dev",
		host == "opencode.ai" && strings.HasPrefix(strings.ToLower(u.Path), "/zen/go"),
		host == "api.minimax.io", host == "api.minimax.chat", host == "api.minimaxi.chat",
		host == "api.minimaxi.com", host == "api.minimax.cn", host == "api.minimaxi.cn",
		strings.HasSuffix(host, ".minimax.chat"), strings.HasSuffix(host, ".minimaxi.chat"),
		strings.HasSuffix(host, ".minimaxi.com"),
		strings.HasSuffix(host, ".minimax.cn"), strings.HasSuffix(host, ".minimaxi.cn"):
		return QuotaScopeAccount
	}
	return ""
}

// SameCanonicalURL reports whether two URLs resolve to the same canonical base URL.
func SameCanonicalURL(a, b string) bool {
	ca, cb := CanonicalURL(a), CanonicalURL(b)
	return ca != "" && ca == cb
}

// FindProviderByCanonicalURL locates an existing provider sharing the same canonical URL regardless of protocol.
func (s *State) FindProviderByCanonicalURL(baseURL string) int {
	target := CanonicalURL(baseURL)
	if target == "" {
		return -1
	}
	for i := range s.Providers {
		if CanonicalURL(s.Providers[i].BaseURL) == target {
			return i
		}
	}
	return -1
}

// FindProviderByURL locates an existing provider sharing the same canonical URL (preferring exact protocol match).
func (s *State) FindProviderByURL(baseURL, proto string) int {
	for i := range s.Providers {
		if s.Providers[i].BaseURL == baseURL && s.Providers[i].Protocol == proto {
			return i
		}
	}
	return s.FindProviderByCanonicalURL(baseURL)
}

// NextKeyNumber returns the next sequential Key label number for a provider.
func NextKeyNumber(creds []CredentialRecord) int {
	maxNum := len(creds)
	for _, c := range creds {
		if strings.HasPrefix(c.Label, "Key ") {
			if n, err := strconv.Atoi(strings.TrimSpace(c.Label[4:])); err == nil && n > maxNum {
				maxNum = n
			}
		}
	}
	return maxNum + 1
}

// Storage with unknown semantics or ambiguous ownership must stay untouched.
// The same uniqueness check covers active services and records awaiting undo.
func (s State) validateIdentity() error {
	if s.SchemaVersion < 0 || s.SchemaVersion > 1 || s.Factory.SchemaVersion < 0 || s.Factory.SchemaVersion > FactorySchemaVersionV2 {
		return errors.New("unsupported subscription state version")
	}
	providers, credentials, receipts, accounts := map[string]bool{}, map[string]bool{}, map[string]bool{}, map[string]bool{}
	unique := func(set map[string]bool, id string) bool {
		if id == "" || strings.TrimSpace(id) != id || set[id] {
			return false
		}
		set[id] = true
		return true
	}
	validProvider := func(p ProviderRecord) bool {
		if !unique(providers, p.ID) {
			return false
		}
		for _, c := range p.Credentials {
			if !unique(credentials, c.ID) {
				return false
			}
		}
		return true
	}
	for _, p := range s.Providers {
		if !validProvider(p) {
			return errors.New("ambiguous provider identity")
		}
	}
	for _, r := range s.RemovedServices {
		if !validProvider(r.Provider) || !unique(receipts, r.Receipt) || r.ExpiresAt.IsZero() {
			return errors.New("ambiguous removal record")
		}
	}
	for _, a := range s.Factory.Accounts {
		if !unique(accounts, a.ID) {
			return errors.New("ambiguous Factory identity")
		}
	}
	return nil
}
