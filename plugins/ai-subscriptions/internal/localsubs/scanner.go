package localsubs

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"aibro.plugins/ai-subscriptions/internal/endpoint"
	"aibro.plugins/ai-subscriptions/internal/store"
)

const (
	defaultProbeTimeout = 10 * time.Second
	maxResponseBytes    = 2 * 1024 * 1024
)

// Prober inspects a single local AI tool in strictly read-only mode.
// Implementations MUST:
//   - NEVER write, lock, or mutate any external tool file or database
//   - NEVER access macOS Keychain directly except via an injected, memory-cached provider (e.g. Env.ZCodeKeyProvider)
//   - NEVER call OAuth refresh_token endpoints or model inference / check-in mutations
//   - NEVER persist or log external credentials
//   - Return Status="absent" (with zero network calls) when local credentials are missing or expired
type Prober interface {
	ID() string
	Name() string
	Symbol() string
	Probe(ctx context.Context, env Env) store.LocalSubSnapshot
}

// Env isolates filesystem, environment, clock, Keychain, and HTTP dependencies for unit tests.
type Env struct {
	HomeDir          string
	Getenv           func(string) string
	Client           *http.Client
	Now              func() time.Time
	ZCodeKeyProvider func(credPath string) ([]byte, error)
}

func (e Env) home() string {
	if e.HomeDir != "" {
		return e.HomeDir
	}
	h, _ := os.UserHomeDir()
	return h
}

func (e Env) getenv(k string) string {
	if e.Getenv != nil {
		return e.Getenv(k)
	}
	return os.Getenv(k)
}

func (e Env) now() time.Time {
	if e.Now != nil {
		return e.Now()
	}
	return time.Now()
}

func (e Env) httpClient() *http.Client {
	if e.Client != nil {
		return e.Client
	}
	return defaultNoCrossHostRedirectClient()
}

var subscriptionTransport = endpoint.Transport(http.DefaultTransport.(*http.Transport), net.Dialer{
	Timeout: 10 * time.Second, KeepAlive: 30 * time.Second,
})

var sharedNoCrossHostRedirectClient = &http.Client{
	Timeout:   defaultProbeTimeout,
	Transport: subscriptionTransport,
	CheckRedirect: func(req *http.Request, via []*http.Request) error {
		if len(via) >= 5 {
			return errors.New("too many redirects")
		}
		// Never leak Authorization headers across different hosts (e.g., Akamai CN/Global 307 redirects).
		if len(via) > 0 && !strings.EqualFold(req.URL.Host, via[0].URL.Host) {
			return http.ErrUseLastResponse
		}
		if endpoint.Validate(req.URL) != nil {
			return http.ErrUseLastResponse
		}
		return nil
	},
}

func defaultNoCrossHostRedirectClient() *http.Client {
	return sharedNoCrossHostRedirectClient
}

// Scanner runs all built-in read-only local subscription probers with bounded concurrency.
type Scanner struct {
	env     Env
	probers []Prober
}

// NewDefaultScanner constructs a scanner with all built-in read-only local tool probers.
// By default ZCodeKeyProvider returns ErrZCodeKeychainUnavailable (never accesses macOS Keychain directly);
// main.go injects a vault-only provider backed by AI Bro Host's AES-GCM secret store.
func NewDefaultScanner() *Scanner {
	zcodeKeyCache := NewCachedZCodeKeyProvider(DefaultZCodeKeychainKey)
	return NewScanner(Env{ZCodeKeyProvider: zcodeKeyCache.Get}, DefaultProbers()...)
}

// NewScanner constructs a scanner with custom environment and probers (for tests).
func NewScanner(env Env, probers ...Prober) *Scanner {
	return &Scanner{
		env:     env,
		probers: probers,
	}
}

// DefaultProbers returns the ordered set of strictly read-only local subscription probers.
func DefaultProbers() []Prober {
	return []Prober{
		&MiniMaxProber{},
		&DroidProber{},
		&GrokProber{},
		&WorkBuddyProber{},
		&ZCodeProber{},
		&ClaudeProber{},
		&KimiProber{},
		&CopilotProber{},
	}
}

// ScanAll probes all registered local tools concurrently and returns snapshots in deterministic order.
// Tools that are absent, Keychain-locked, expired, or report no quota are omitted or marked absent.
func (s *Scanner) ScanAll(ctx context.Context) []store.LocalSubSnapshot {
	if s == nil || len(s.probers) == 0 {
		return nil
	}
	out := make([]store.LocalSubSnapshot, len(s.probers))
	sem := make(chan struct{}, 4)
	var wg sync.WaitGroup

	for idx, p := range s.probers {
		wg.Add(1)
		go func(i int, pr Prober) {
			defer wg.Done()
			select {
			case sem <- struct{}{}:
			case <-ctx.Done():
				return
			}
			defer func() { <-sem }()

			pCtx, cancel := context.WithTimeout(ctx, defaultProbeTimeout)
			defer cancel()
			snap := pr.Probe(pCtx, s.env)
			if snap.ID == "" {
				snap.ID = pr.ID()
			}
			if snap.Name == "" {
				snap.Name = pr.Name()
			}
			if snap.Symbol == "" {
				snap.Symbol = pr.Symbol()
			}
			if snap.Status == "available" && len(snap.Quotas) == 0 {
				snap.Status = "absent"
			}
			out[i] = snap
		}(idx, p)
	}
	wg.Wait()

	// Keep ONLY available snapshots that actually returned readable quota!
	available := make([]store.LocalSubSnapshot, 0, len(out))
	for _, snap := range out {
		if snap.Status == "available" && len(snap.Quotas) > 0 {
			available = append(available, snap)
		}
	}
	return available
}

// ScanOne probes a single local tool by ID.
func (s *Scanner) ScanOne(ctx context.Context, id string) (store.LocalSubSnapshot, bool) {
	if s == nil {
		return store.LocalSubSnapshot{}, false
	}
	for _, p := range s.probers {
		if p.ID() == id {
			pCtx, cancel := context.WithTimeout(ctx, defaultProbeTimeout)
			defer cancel()
			snap := p.Probe(pCtx, s.env)
			if snap.ID == "" {
				snap.ID = p.ID()
			}
			if snap.Name == "" {
				snap.Name = p.Name()
			}
			if snap.Symbol == "" {
				snap.Symbol = p.Symbol()
			}
			if snap.Status == "available" && len(snap.Quotas) == 0 {
				snap.Status = "absent"
			}
			return snap, true
		}
	}
	return store.LocalSubSnapshot{}, false
}

// MARK: - Shared Pure Read-Only Helpers

func absentSnapshot(p Prober) store.LocalSubSnapshot {
	return store.LocalSubSnapshot{
		ID:     p.ID(),
		Name:   p.Name(),
		Symbol: p.Symbol(),
		Status: "absent",
	}
}

func doJSONRequest(ctx context.Context, client *http.Client, req *http.Request) (int, []byte, error) {
	if err := endpoint.Validate(req.URL); err != nil {
		return 0, nil, err
	}
	resp, err := client.Do(req.WithContext(ctx))
	if err != nil {
		return 0, nil, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxResponseBytes))
	if err != nil {
		return resp.StatusCode, nil, err
	}
	return resp.StatusCode, body, nil
}

func clampPercent(v float64) float64 {
	if v < 0 {
		return 0
	}
	if v > 100 {
		return 100
	}
	return v
}

func parseFlexibleFloat(raw any) (float64, bool) {
	switch v := raw.(type) {
	case float64:
		return v, true
	case int:
		return float64(v), true
	case int64:
		return float64(v), true
	case json.Number:
		f, err := v.Float64()
		return f, err == nil
	case string:
		s := strings.TrimSpace(strings.ReplaceAll(v, ",", ""))
		if s == "" {
			return 0, false
		}
		f, err := strconv.ParseFloat(s, 64)
		return f, err == nil
	default:
		return 0, false
	}
}

func parseFlexibleTimeISO(raw any) string {
	switch v := raw.(type) {
	case string:
		s := strings.TrimSpace(v)
		if s == "" {
			return ""
		}
		if t, err := time.Parse(time.RFC3339Nano, s); err == nil {
			return t.UTC().Format(time.RFC3339)
		}
		if t, err := time.Parse(time.RFC3339, s); err == nil {
			return t.UTC().Format(time.RFC3339)
		}
		if n, err := strconv.ParseInt(s, 10, 64); err == nil && n > 0 {
			return epochToRFC3339(n)
		}
	case float64:
		if v > 0 {
			return epochToRFC3339(int64(v))
		}
	case int64:
		if v > 0 {
			return epochToRFC3339(v)
		}
	case json.Number:
		if n, err := v.Int64(); err == nil && n > 0 {
			return epochToRFC3339(n)
		}
	}
	return ""
}

func epochToRFC3339(v int64) string {
	if v <= 0 {
		return ""
	}
	if v > 1_000_000_000_000 {
		return time.UnixMilli(v).UTC().Format(time.RFC3339)
	}
	return time.Unix(v, 0).UTC().Format(time.RFC3339)
}

func sortQuotasCanonical(items []store.QuotaItem) []store.QuotaItem {
	rankWindow := func(w string) int {
		switch w {
		case "fiveHour":
			return 1
		case "daily":
			return 2
		case "sevenDay":
			return 3
		case "monthly":
			return 4
		default:
			return 5
		}
	}
	sort.SliceStable(items, func(i, j int) bool {
		a, b := items[i], items[j]
		if a.Kind != b.Kind {
			if a.Kind == store.QuotaKindPercent {
				return true
			}
			if b.Kind == store.QuotaKindPercent {
				return false
			}
			return a.Kind < b.Kind
		}
		return rankWindow(a.Window) < rankWindow(b.Window)
	})
	return items
}

func windowFromSpanSeconds(spanSec int64) string {
	switch {
	case spanSec <= 0:
		return "overall"
	case spanSec <= 6*3600:
		return "fiveHour"
	case spanSec <= 36*3600:
		return "daily"
	case spanSec <= 10*24*3600:
		return "sevenDay"
	default:
		return "monthly"
	}
}
