package localsubs

import (
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

const (
	maxFactoryMetaBytes = 512 << 10 // 512 KiB bound for local cache metadata
	factoryAuthSkew     = 30 * time.Second
)

type factoryFileStatSig struct {
	exists  bool
	size    int64
	modNano int64
}

type factoryActiveStatSig struct {
	hasEnvKey bool
	authKC    factoryFileStatSig
	authFile  factoryFileStatSig
	authJSON  factoryFileStatSig
	ffCache   factoryFileStatSig
	orgCache  factoryFileStatSig
	hostMeta  factoryFileStatSig
}

type cachedFactoryActiveEntry struct {
	sig     factoryActiveStatSig
	session *store.FactoryActiveSession
}

var (
	factoryActiveCacheMu sync.RWMutex
	factoryActiveCache   = map[string]cachedFactoryActiveEntry{}
)

func statFileSig(path string) factoryFileStatSig {
	info, err := os.Stat(path)
	if err != nil || info.IsDir() {
		return factoryFileStatSig{}
	}
	return factoryFileStatSig{
		exists:  true,
		size:    info.Size(),
		modNano: info.ModTime().UnixNano(),
	}
}

func cloneFactoryActiveSession(s *store.FactoryActiveSession) *store.FactoryActiveSession {
	if s == nil {
		return nil
	}
	cp := *s
	return &cp
}

// FactoryActiveReader reads non-secret local metadata to identify which Factory
// account is currently active on this Mac without ever touching macOS Keychain.
type FactoryActiveReader func() *store.FactoryActiveSession

// DefaultFactoryActiveReader inspects ~/.factory non-secret caches in strictly read-only mode.
func DefaultFactoryActiveReader() *store.FactoryActiveSession {
	return ReadFactoryActiveSession(Env{})
}

// ReadFactoryActiveSession identifies the currently active local Factory account from
// non-secret metadata files and the opaque SHA-256 of auth.v2.loginkeychain. Uses an
// mtime+size stat cache so steady-state renders do zero file reads or JSON parsing.
func ReadFactoryActiveSession(env Env) *store.FactoryActiveSession {
	factoryRoot := resolveFactoryRoot(env)
	if factoryRoot == "" {
		return nil
	}

	ffPath := filepath.Join(factoryRoot, "cache", "feature-flags.json")
	orgPath := filepath.Join(factoryRoot, "org-managed-settings.cache.json")
	hostPath := filepath.Join(factoryRoot, "host.json")
	sig := factoryActiveStatSig{
		hasEnvKey: strings.HasPrefix(strings.TrimSpace(env.getenv("FACTORY_API_KEY")), "fk-"),
		authKC:    statFileSig(filepath.Join(factoryRoot, droidAuthFileName)),
		authFile:  statFileSig(filepath.Join(factoryRoot, "auth.v2.file")),
		authJSON:  statFileSig(filepath.Join(factoryRoot, "auth.json")),
		ffCache:   statFileSig(ffPath),
		orgCache:  statFileSig(orgPath),
		hostMeta:  statFileSig(hostPath),
	}

	factoryActiveCacheMu.RLock()
	if cached, ok := factoryActiveCache[factoryRoot]; ok && cached.sig == sig {
		factoryActiveCacheMu.RUnlock()
		return cloneFactoryActiveSession(cached.session)
	}
	factoryActiveCacheMu.RUnlock()

	result := computeFactoryActiveSession(env, factoryRoot, ffPath, orgPath, hostPath, sig)

	factoryActiveCacheMu.Lock()
	if len(factoryActiveCache) > 16 {
		clear(factoryActiveCache)
	}
	factoryActiveCache[factoryRoot] = cachedFactoryActiveEntry{
		sig:     sig,
		session: cloneFactoryActiveSession(result),
	}
	factoryActiveCacheMu.Unlock()
	return result
}

func computeFactoryActiveSession(
	env Env,
	factoryRoot, ffPath, orgPath, hostPath string,
	sig factoryActiveStatSig,
) *store.FactoryActiveSession {
	hasAuth := sig.hasEnvKey
	var authMtime time.Time
	for _, fs := range []factoryFileStatSig{sig.authKC, sig.authFile, sig.authJSON} {
		if !fs.exists || fs.size == 0 {
			continue
		}
		hasAuth = true
		mt := time.Unix(0, fs.modNano)
		if mt.After(authMtime) {
			authMtime = mt
		}
	}
	if !hasAuth {
		return nil
	}
	authHash := ""
	if sig.authKC.exists && sig.authKC.size >= minAuthBlobBytes {
		authHash = HashLocalDroidAuthFile(env)
	}

	type candidate struct {
		identity   store.FactoryIdentity
		tier       string
		source     string
		observedAt time.Time
	}

	var best *candidate
	consider := func(c candidate) {
		if c.identity.UserID == "" || c.identity.OrgID == "" {
			return
		}
		if best == nil || c.observedAt.After(best.observedAt) {
			cp := c
			best = &cp
		}
	}

	var ff *factoryMetaReading
	if sig.ffCache.exists && sig.ffCache.size > 0 {
		ff = readFactoryFeatureFlagsMeta(ffPath)
	}
	if ff != nil {
		consider(candidate{
			identity:   ff.identity,
			source:     "feature_flags",
			observedAt: ff.observedAt,
		})
	}

	var orgMeta *factoryMetaReading
	if sig.orgCache.exists && sig.orgCache.size > 0 {
		orgMeta = readFactoryOrgSettingsMeta(orgPath)
	}
	if orgMeta != nil {
		consider(candidate{
			identity:   orgMeta.identity,
			tier:       orgMeta.tier,
			source:     "org_settings",
			observedAt: orgMeta.observedAt,
		})
	}

	if best == nil && sig.hostMeta.exists && sig.hostMeta.size > 0 {
		if hostMeta := readFactoryHostMeta(hostPath); hostMeta != nil {
			consider(candidate{
				identity:   hostMeta.identity,
				source:     "host_registration",
				observedAt: hostMeta.observedAt,
			})
		}
	}

	if best == nil {
		if authHash != "" {
			return &store.FactoryActiveSession{
				Source:         "auth_blob_hash",
				AuthBlobSHA256: authHash,
			}
		}
		return nil
	}

	// If the local auth file was replaced significantly after the freshest cache file
	// was written, the user likely just switched accounts and the cache still reflects
	// the previous session; fall back to matching the opaque auth blob SHA-256 rather than
	// misattributing the stale cache identity.
	if !authMtime.IsZero() && !best.observedAt.IsZero() && authMtime.After(best.observedAt.Add(factoryAuthSkew)) {
		if authHash != "" {
			return &store.FactoryActiveSession{
				Source:         "auth_blob_hash",
				AuthBlobSHA256: authHash,
			}
		}
		return nil
	}

	tier := best.tier
	if tier == "" && orgMeta != nil && orgMeta.identity == best.identity {
		tier = orgMeta.tier
	}

	obsISO := ""
	if !best.observedAt.IsZero() {
		obsISO = best.observedAt.UTC().Format(time.RFC3339)
	}
	return &store.FactoryActiveSession{
		Identity:       best.identity,
		Tier:           tier,
		Source:         best.source,
		ObservedAt:     obsISO,
		AuthBlobSHA256: authHash,
	}
}

func resolveFactoryRoot(env Env) string {
	if override := strings.TrimSpace(env.getenv("FACTORY_HOME_OVERRIDE")); override != "" {
		return filepath.Join(override, ".factory")
	}
	home := env.home()
	if home == "" {
		return ""
	}
	return filepath.Join(home, ".factory")
}

// detectFactoryLocalAuthPresence checks ONLY for the existence and mtime of Factory
// credential indicators; it NEVER reads auth.v2.loginkeychain or invokes Keychain APIs.
func detectFactoryLocalAuthPresence(env Env, factoryRoot string) (bool, time.Time) {
	if fk := strings.TrimSpace(env.getenv("FACTORY_API_KEY")); strings.HasPrefix(fk, "fk-") {
		return true, time.Time{}
	}
	found := false
	var latest time.Time
	for _, name := range []string{"auth.v2.loginkeychain", "auth.v2.file", "auth.json"} {
		info, err := os.Stat(filepath.Join(factoryRoot, name))
		if err != nil || info.IsDir() || info.Size() == 0 {
			continue
		}
		found = true
		if info.ModTime().After(latest) {
			latest = info.ModTime()
		}
	}
	return found, latest
}

type factoryMetaReading struct {
	identity   store.FactoryIdentity
	tier       string
	observedAt time.Time
}

func readBoundedJSONFile(path string, maxBytes int64) ([]byte, time.Time, bool) {
	f, err := os.Open(path)
	if err != nil {
		return nil, time.Time{}, false
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil || info.IsDir() || info.Size() == 0 || info.Size() > maxBytes {
		return nil, time.Time{}, false
	}
	data, err := io.ReadAll(io.LimitReader(f, maxBytes))
	if err != nil {
		return nil, time.Time{}, false
	}
	return data, info.ModTime(), true
}

func parseEpochMillisOrFallback(ms int64, fallback time.Time) time.Time {
	if ms <= 0 {
		return fallback
	}
	if ms < 1_000_000_000_000 {
		return time.Unix(ms, 0)
	}
	return time.UnixMilli(ms)
}

func readFactoryFeatureFlagsMeta(path string) *factoryMetaReading {
	raw, mtime, ok := readBoundedJSONFile(path, maxFactoryMetaBytes)
	if !ok {
		return nil
	}
	var doc struct {
		UserID          string `json:"userId"`
		OrgID           string `json:"orgId"`
		ProvidedFlagsAt int64  `json:"providedFlagsAt"`
	}
	if json.Unmarshal(raw, &doc) != nil {
		return nil
	}
	uid, oid := strings.TrimSpace(doc.UserID), strings.TrimSpace(doc.OrgID)
	if uid == "" || oid == "" {
		return nil
	}
	return &factoryMetaReading{
		identity:   store.FactoryIdentity{UserID: uid, OrgID: oid},
		observedAt: parseEpochMillisOrFallback(doc.ProvidedFlagsAt, mtime),
	}
}

func readFactoryOrgSettingsMeta(path string) *factoryMetaReading {
	raw, mtime, ok := readBoundedJSONFile(path, 128<<10)
	if !ok {
		return nil
	}
	var doc struct {
		UserID      string `json:"userId"`
		OrgID       string `json:"orgId"`
		FactoryTier string `json:"factoryTier"`
		CachedAt    int64  `json:"cachedAt"`
	}
	if json.Unmarshal(raw, &doc) != nil {
		return nil
	}
	uid, oid := strings.TrimSpace(doc.UserID), strings.TrimSpace(doc.OrgID)
	if uid == "" || oid == "" {
		return nil
	}
	return &factoryMetaReading{
		identity:   store.FactoryIdentity{UserID: uid, OrgID: oid},
		tier:       strings.TrimSpace(doc.FactoryTier),
		observedAt: parseEpochMillisOrFallback(doc.CachedAt, mtime),
	}
}

func readFactoryHostMeta(path string) *factoryMetaReading {
	raw, mtime, ok := readBoundedJSONFile(path, 64<<10)
	if !ok {
		return nil
	}
	var doc struct {
		ComputerRegistration *struct {
			UserID         string `json:"userId"`
			FirestoreOrgID string `json:"firestoreOrgId"`
			RegisteredAt   int64  `json:"registeredAt"`
		} `json:"computerRegistration"`
	}
	if json.Unmarshal(raw, &doc) != nil || doc.ComputerRegistration == nil {
		return nil
	}
	uid := strings.TrimSpace(doc.ComputerRegistration.UserID)
	oid := strings.TrimSpace(doc.ComputerRegistration.FirestoreOrgID)
	if uid == "" || oid == "" {
		return nil
	}
	return &factoryMetaReading{
		identity:   store.FactoryIdentity{UserID: uid, OrgID: oid},
		observedAt: parseEpochMillisOrFallback(doc.ComputerRegistration.RegisteredAt, mtime),
	}
}
