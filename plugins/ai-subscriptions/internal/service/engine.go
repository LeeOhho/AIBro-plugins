package service

import (
	"aibro.plugins/ai-subscriptions/internal/reading"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/codex"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/endpoint"
	"aibro.plugins/ai-subscriptions/internal/hostrpc"
	"aibro.plugins/ai-subscriptions/internal/localsubs"
	"aibro.plugins/ai-subscriptions/internal/store"
)

// CodexReader abstracts official Codex quota reads for testability.
type CodexReader interface {
	Read(ctx context.Context) codex.ReadResponse
}

// LocalSubsScanner abstracts strictly read-only auto-detection of local AI tool quotas.
type LocalSubsScanner interface {
	ScanAll(ctx context.Context) []store.LocalSubSnapshot
	ScanOne(ctx context.Context, id string) (store.LocalSubSnapshot, bool)
}

// APIProber abstracts probe.Service for testability.
type APIProber interface {
	ProbeWithQuotaHint(ctx context.Context, source config.Source, includeQuota bool, hint *gatewayv1.QuotaProbeHint) *gatewayv1.ProbeSourceResponse
	VerifyInvocation(ctx context.Context, source config.Source) *gatewayv1.ProbeSourceResponse
}

type quotaOnlyProber interface {
	ProbeQuotaOnly(ctx context.Context, source config.Source, hint *gatewayv1.QuotaProbeHint) *gatewayv1.ProbeSourceResponse
}

// Options mirrors manifest.json optionsSchema.
type Options struct {
	RefreshIntervalSeconds int
	EnableCodex            bool
	EnableLocalAutoDetect  bool
}

func DefaultOptions() Options {
	return Options{
		RefreshIntervalSeconds: 300,
		EnableCodex:            true,
		EnableLocalAutoDetect:  true,
	}
}

type statusBanner struct {
	Title         string
	TitleEn       string // optional English title kept across locale changes
	Message       string
	MessageEn     string // optional English text for notices kept across locale changes
	Tone          string // accent | success | warning | critical | neutral
	ShowInPopover bool   // surface feedback callout inside 380pt popover too (e.g. one-time keychain import)
}

type editTarget struct {
	Kind       string // provider | codex | local
	ProviderID string
	LocalID    string
}

const (
	hostScheduleRefreshID    = "quota-refresh"
	invalidateCoalesceWindow = 180 * time.Millisecond
	factoryPopoverPinWindow  = 10 * time.Minute
	modelsRefreshTTL         = 12 * time.Hour
	maxConcurrentProbes      = 6
	maxConcurrentPerHost     = 2
)

// ScheduleFiredEvent carries host v2.0.0+ / v2.7.1+ plugin.scheduleFired metadata.
type ScheduleFiredEvent struct {
	ID            string
	ScheduledFor  string
	LateBySeconds float64
	MissedSlots   int
	Coalesced     bool
}

// Engine owns state, encrypted secret persistence, refresh scheduling, action handling, and declarative rendering.
type Engine struct {
	serviceMu              sync.Mutex
	savedServiceRevision   uint64
	expandedService        string
	showDirectory          bool
	host                   hostrpc.HostClient
	codex                  CodexReader
	prober                 APIProber
	localScanner           LocalSubsScanner
	localAPIScanner        LocalAPIScanner
	factoryClient          localsubs.FactoryClient
	factoryActiveReader    localsubs.FactoryActiveReader
	factoryKeyProvider     *localsubs.CachedDroidKeyProvider
	factoryEnv             localsubs.Env
	factoryLoginLauncher   func(accountLabel string, en bool) (*localsubs.DroidLoginSession, error)
	factoryBindPollEvery   time.Duration
	factoryBindTimeout     time.Duration
	factoryMu              sync.Mutex                    // serialize Factory vault and metadata commits, never network probes
	pendingFactory         map[string]pendingFactorySave // factoryMu, encrypted only
	busyFactory            map[string]bool
	bindingFactoryID       string
	bindCancel             context.CancelFunc
	bindSession            *localsubs.DroidLoginSession
	factoryActiveAt        time.Time
	factoryPopoverPinUntil time.Time
	factorySwitchNote      string
	factorySwitchNoteEn    string
	now                    func() time.Time

	mu                       sync.RWMutex
	usingHostFactoryVault    bool
	factoryVaultKeyState     atomic.Int32
	zcodeVaultKeyState       atomic.Int32
	localKeychainProbe       LocalKeychainProbe
	localKeychainProbeAt     time.Time
	cachedHasFactoryFile     bool
	cachedHasZCodeOSFile     bool
	onZCodeKeyImported       func()
	state                    store.State
	options                  Options
	locale                   string
	hostCapabilities         map[string]bool
	hostScheduleActive       bool
	lastScheduledSeconds     int
	banner                   *statusBanner
	editingTarget            *editTarget
	scanSession              *scanSession
	popoverExpandedProviders map[string]bool
	closed                   bool
	discoveryOrder           uint64
	loadedCh                 chan struct{}
	loadedClose              sync.Once
	loadedFlag               atomic.Bool
	loadingFlag              atomic.Bool
	refreshing               bool
	startupChecked           bool
	pendingIntervalUntil     time.Time
	intervalReceived         bool
	recheckAfter             map[quotaSource]time.Time
	codexBusy                bool
	localBusy                bool
	busyCredIDs              map[string]bool
	requestOrder             uint64 // allocated under mu before blocking reads
	detectionEpoch           uint64
	localScanOrder           uint64
	localOverrides           map[string]uint64
	credentialOrders         map[string]uint64
	factoryReadOrder         uint64
	lastUpdated              time.Time

	sem        chan struct{}
	hostSemMu  sync.Mutex
	hostSems   map[string]chan struct{}
	optionsCh  chan struct{}
	rootCtx    context.Context
	rootCancel context.CancelFunc
	wg         sync.WaitGroup

	// Persistence dirty-checking to avoid redundant host.storage.set writes / SQLite WAL bloat.
	saveMu               sync.Mutex
	lastSavedStateJSON   string
	lastSavedFactoryJSON string
	endpointPolicyCache  sync.Map // baseURL string -> cachedEndpointPolicy

	// Push deduplication & invalidate coalescing (aligns with host v2.7.1 180ms tail-merge).
	pushMu            sync.Mutex
	lastMenuBarSig    string
	lastBadgeSig      string
	pendingInvalidate string
	invalidateTimer   *time.Timer
	lastInvalidateAt  time.Time
	stopping          bool
}

// NewEngine creates a new AI Subscriptions plugin engine.
func NewEngine(host hostrpc.HostClient, codexReader CodexReader, prober APIProber) *Engine {
	return &Engine{
		host:                 host,
		codex:                codexReader,
		prober:               prober,
		factoryLoginLauncher: localsubs.LaunchIsolatedDroidLogin,
		factoryBindPollEvery: 400 * time.Millisecond,
		factoryBindTimeout:   5 * time.Minute,
		now:                  time.Now,
		state:                store.NewDefaultState(),
		options:              DefaultOptions(),
		locale:               "zh-Hans",
		hostCapabilities:     make(map[string]bool),
		loadedCh:             make(chan struct{}),
		busyCredIDs:          make(map[string]bool),
		credentialOrders:     make(map[string]uint64), localOverrides: make(map[string]uint64),
		busyFactory:              make(map[string]bool),
		popoverExpandedProviders: make(map[string]bool),
		sem:                      make(chan struct{}, maxConcurrentProbes),
		hostSems:                 make(map[string]chan struct{}),
		optionsCh:                make(chan struct{}, 1),
	}
}

// SetLocalScanner attaches a strictly read-only scanner for local AI tools (MiniMax Code, Droid, Grok Build, etc.).
func (e *Engine) SetLocalScanner(scanner LocalSubsScanner) {
	e.mu.Lock()
	e.detectionEpoch++
	e.localScanner = scanner
	e.mu.Unlock()
}

// SetLocalAPIScanner attaches a user-triggered read-only scanner for custom API URLs and keys across local AI tools.
func (e *Engine) SetLocalAPIScanner(scanner LocalAPIScanner) {
	e.mu.Lock()
	e.localAPIScanner = scanner
	e.mu.Unlock()
}

// SetFactoryActiveReader attaches a strictly read-only, non-Keychain reader that identifies
// which Factory account is currently active on this Mac.
func (e *Engine) SetFactoryActiveReader(reader localsubs.FactoryActiveReader) {
	e.mu.Lock()
	e.factoryReadOrder++
	e.factoryActiveReader = reader
	e.factoryActiveAt = time.Time{}
	e.mu.Unlock()
}

// SetFactoryEnv overrides the Factory home environment used for local snapshot capture & switching.
func (e *Engine) SetFactoryEnv(env localsubs.Env) {
	e.mu.Lock()
	e.factoryEnv = env
	e.mu.Unlock()
}

// SetFactoryKeyProvider overrides the Droid AES-256 encryption key provider (used in unit tests).
func (e *Engine) SetFactoryKeyProvider(loader localsubs.DroidKeyProvider) {
	e.mu.Lock()
	e.usingHostFactoryVault = false
	e.factoryKeyProvider = localsubs.NewCachedDroidKeyProvider(loader)
	e.mu.Unlock()
}

const factoryActiveRefreshTTL = 2 * time.Second

// refreshFactoryLocalActive updates the ephemeral local active Factory identity from
// non-secret ~/.factory metadata caches without ever touching macOS Keychain.
func (e *Engine) refreshFactoryLocalActive(force bool) bool {
	now := e.now()
	e.mu.Lock()
	reader := e.factoryActiveReader
	if !e.options.EnableLocalAutoDetect || reader == nil {
		changed := e.state.Factory.LocalActive != nil
		e.factoryReadOrder++
		e.state.Factory.LocalActive = nil
		e.factoryActiveAt = now
		e.mu.Unlock()
		return changed
	}
	if !force && !e.factoryActiveAt.IsZero() && now.Sub(e.factoryActiveAt) < factoryActiveRefreshTTL {
		e.mu.Unlock()
		return false
	}
	e.factoryReadOrder++
	order := e.factoryReadOrder
	e.mu.Unlock()
	next := reader()
	e.mu.Lock()
	if e.factoryReadOrder != order || !e.options.EnableLocalAutoDetect || (e.rootCtx != nil && e.rootCtx.Err() != nil) {
		e.mu.Unlock()
		return false
	}
	prevActive := e.state.Factory.LocalActive
	changed := !sameFactoryActiveSession(prevActive, next)
	if prevActive != nil && next != nil {
		prevMatch := matchFactoryActiveSessionID(e.state.Factory.Accounts, prevActive)
		nextMatch := matchFactoryActiveSessionID(e.state.Factory.Accounts, next)
		if (prevMatch != "" || nextMatch != "") && prevMatch != nextMatch {
			e.factoryPopoverPinUntil = now.Add(factoryPopoverPinWindow)
		} else if prevMatch == "" && nextMatch == "" && prevActive.Identity != next.Identity {
			e.factoryPopoverPinUntil = now.Add(factoryPopoverPinWindow)
		}
	}
	e.state.Factory.LocalActive = next
	e.factoryActiveAt = now
	recoverLogin := changed && !force && next != nil && !e.refreshing && e.rootCtx != nil && e.rootCtx.Err() == nil
	e.mu.Unlock()
	if recoverLogin {
		e.launchBackground(func(ctx context.Context) {
			if e.recoverChangedFactoryLogin(ctx) {
				e.pushLiveUpdates()
			}
		})
	}
	return changed
}

func sameFactoryActiveSession(a, b *store.FactoryActiveSession) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return a.Identity == b.Identity && a.Tier == b.Tier && a.Source == b.Source && a.AuthBlobSHA256 == b.AuthBlobSHA256
}

// SetLocale switches the active UI locale ("zh-Hans" or "en") and pushes live invalidation.
func (e *Engine) SetLocale(locale string) {
	trimmed := strings.TrimSpace(locale)
	if trimmed == "" {
		return
	}
	e.mu.Lock()
	changed := e.locale != trimmed
	e.locale = trimmed
	started := e.rootCtx != nil
	e.mu.Unlock()
	if changed && started {
		e.pushLiveUpdates()
	}
}

func (e *Engine) isEnglish() bool {
	e.mu.RLock()
	loc := e.locale
	e.mu.RUnlock()
	return isEnglishLocale(loc)
}

func isEnglishLocale(locale string) bool {
	return strings.HasPrefix(strings.ToLower(strings.TrimSpace(locale)), "en")
}

// ApplyHostCapabilities records capabilities advertised by the host during plugin.handshake
// (e.g. "ui.rings", "host.legacyProviders") for strict backward-compatible feature gating.
func (e *Engine) ApplyHostCapabilities(caps []string) {
	m := make(map[string]bool, len(caps))
	for _, c := range caps {
		c = strings.TrimSpace(c)
		if c != "" {
			m[c] = true
		}
	}
	e.mu.Lock()
	e.hostCapabilities = m
	e.mu.Unlock()
}

func (e *Engine) hasHostCapability(cap string) bool {
	e.mu.RLock()
	ok := e.hostCapabilities[cap]
	e.mu.RUnlock()
	return ok
}

// ApplyOptions applies handshake or live option updates from the host.
func (e *Engine) ApplyOptions(raw map[string]any) {
	if len(raw) == 0 {
		return
	}
	e.mu.Lock()
	previous := e.options
	if v, ok := raw["refreshIntervalSeconds"]; ok {
		if sec, ok := parseOptionInt(v); ok {
			if sec < 60 {
				sec = 60
			}
			if sec > 3600 {
				sec = 3600
			}
			e.options.RefreshIntervalSeconds = sec
		}
	}
	if v, ok := raw["enableLocalAutoDetect"].(bool); ok {
		// 单一「本机 AI 工具探测」总开关：同时约束 Codex 官方额度读取与本地工具扫描。
		// plugin-visual-spec §4.1.4 要求同类探测开关收敛为一个，不再分别暴露。
		e.options.EnableLocalAutoDetect = v
		e.options.EnableCodex = v
	}
	// 旧宿主可能仍在下发已废弃的 enableCodex，保持兼容但不作为独立开关呈现。
	if v, ok := raw["enableCodex"].(bool); ok {
		if _, merged := raw["enableLocalAutoDetect"]; !merged {
			e.options.EnableCodex = v
		}
	}
	if previous.EnableLocalAutoDetect != e.options.EnableLocalAutoDetect || previous.EnableCodex != e.options.EnableCodex {
		e.detectionEpoch++
	}
	e.mu.Unlock()
	e.refreshFactoryLocalActive(true)

	select {
	case e.optionsCh <- struct{}{}:
	default:
	}

	e.pushLiveUpdates()
}

func parseOptionInt(raw any) (int, bool) {
	switch v := raw.(type) {
	case float64:
		return int(v), true
	case int:
		return v, true
	case int64:
		return int(v), true
	case json.Number:
		if n, err := v.Int64(); err == nil {
			return int(n), true
		}
	case string:
		if n, err := strconv.Atoi(strings.TrimSpace(v)); err == nil {
			return n, true
		}
	}
	return 0, false
}

// Start loads persisted state and launches the resident background refresh loop.
func (e *Engine) Start(ctx context.Context) {
	e.mu.Lock()
	if e.rootCtx != nil || e.closed {
		e.mu.Unlock()
		return
	}
	e.rootCtx, e.rootCancel = context.WithCancel(ctx)
	runCtx := e.rootCtx
	e.wg.Add(1)
	e.mu.Unlock()
	go func() {
		defer e.wg.Done()
		e.loadInitialState(runCtx)
		e.maybeMigrateLegacyProviders(runCtx)
		scheduled, action := e.syncHostScheduleOnStartup(runCtx)
		if action == refreshEverything {
			e.RefreshAll(runCtx)
		} else {
			// A fresh aggregate cache can outlive the local Droid sign-in.
			e.recoverChangedFactoryLogin(runCtx)
			if action == refreshExpired {
				e.refreshExpiredReadings(runCtx)
			}
			e.pushLiveUpdates()
		}
		e.mu.Lock()
		e.startupChecked = true
		e.mu.Unlock()

		if scheduled {
			for {
				select {
				case <-runCtx.Done():
					return
				case <-e.optionsCh:
					if !e.syncHostSchedule(runCtx) {
						goto localTimerLoop
					}
				}
			}
		}

	localTimerLoop:
		for {
			interval := e.refreshInterval()
			timer := time.NewTimer(interval)
			select {
			case <-runCtx.Done():
				timer.Stop()
				return
			case <-e.optionsCh:
				timer.Stop()
				if e.syncHostSchedule(runCtx) {
					for {
						select {
						case <-runCtx.Done():
							return
						case <-e.optionsCh:
							if !e.syncHostSchedule(runCtx) {
								goto localTimerLoop
							}
						}
					}
				}
				continue
			case <-timer.C:
				e.RefreshAllRoutine(runCtx)
			}
		}
	}()
}

// syncHostScheduleOnStartup reconciles host.schedule registration for on-demand wake-ups
// without resetting host v2.7.1 lastFiredAt / missedSlots bookkeeping.
// Returns (hostScheduleActive, shouldRefreshNow).
func (e *Engine) syncHostScheduleOnStartup(ctx context.Context) (bool, startupRefresh) {
	interval := e.refreshInterval()
	if e.host == nil || !e.hasHostCapability("host.schedule") {
		e.mu.Lock()
		e.hostScheduleActive = false
		e.lastScheduledSeconds = 0
		e.mu.Unlock()
		return false, e.startupRefreshPlan(interval)
	}

	sec := int(interval / time.Second)
	if sec < 60 {
		sec = 60
	}
	if sec > 604800 {
		sec = 604800
	}

	// Inspect existing host schedules first so an on-demand wake-up preserves lastFiredAt /
	// missedSlots (calling host.schedule.set unconditionally resets that bookkeeping).
	listCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	items, err := e.host.ScheduleList(listCtx)
	cancel()
	if err == nil {
		for _, item := range items {
			if item.ID == hostScheduleRefreshID && item.Kind == "interval" {
				// Older hosts omit the interval. Replace only confirmed drift.
				if item.EverySeconds > 0 && item.EverySeconds != sec {
					break
				}
				e.mu.Lock()
				e.hostScheduleActive = true
				e.lastScheduledSeconds = sec
				e.mu.Unlock()
				// A queued interval already covers this startup. Older hosts omit the flag.
				if item.PendingDelivery {
					e.mu.Lock()
					if !e.intervalReceived {
						e.pendingIntervalUntil = e.now().Add(interval)
					}
					e.mu.Unlock()
					return true, refreshNothing
				}
				if item.MissedSlots > 0 {
					return true, refreshEverything
				}
				return true, e.startupRefreshPlan(interval)
			}
		}
	}

	scheduled := e.syncHostSchedule(ctx)
	return scheduled, e.startupRefreshPlan(interval)
}

type startupRefresh uint8

const (
	refreshNothing startupRefresh = iota
	refreshExpired
	refreshEverything
)

func (e *Engine) startupRefreshPlan(maxAge time.Duration) startupRefresh {
	now := e.now()
	e.mu.RLock()
	defer e.mu.RUnlock()
	st := e.state

	// Never let another credential suppress first-time discovery.
	for _, p := range st.Providers {
		if _, err := endpoint.Parse(p.BaseURL); err != nil {
			continue
		}
		for _, c := range p.Credentials {
			if c.Enabled && c.ConnectionState == "untested" {
				return refreshEverything
			}
		}
	}
	for _, a := range st.Factory.Accounts {
		if a.CheckedAt == "" {
			return refreshEverything
		}
	}
	latest := newestStateRefreshTime(st)
	if latest.IsZero() || now.Before(latest) || now.Sub(latest) >= maxAge {
		return refreshEverything
	}
	if len(e.expiredSourcesLocked(now)) != 0 {
		return refreshExpired
	}
	return refreshNothing
}

func newestStateRefreshTime(st store.State) time.Time {
	best := parseRFC3339OrZero(st.LastFullRefreshAt)
	if !best.IsZero() {
		return best
	}
	consider := func(iso string) {
		if t := parseRFC3339OrZero(iso); t.After(best) {
			best = t
		}
	}
	consider(st.Codex.LastCheckedAt)
	for _, ls := range st.LocalSubs {
		consider(ls.LastCheckedAt)
	}
	for _, a := range st.Factory.Accounts {
		consider(a.CheckedAt)
	}
	for _, p := range st.Providers {
		for _, c := range p.Credentials {
			consider(c.LastCheckedAt)
		}
	}
	return best
}

func (e *Engine) syncHostSchedule(ctx context.Context) bool {
	if e.host == nil || !e.hasHostCapability("host.schedule") {
		e.mu.Lock()
		e.hostScheduleActive = false
		e.lastScheduledSeconds = 0
		e.mu.Unlock()
		return false
	}
	sec := int(e.refreshInterval() / time.Second)
	if sec < 60 {
		sec = 60
	}
	if sec > 604800 {
		sec = 604800
	}
	e.mu.RLock()
	alreadySynced := e.hostScheduleActive && e.lastScheduledSeconds == sec
	e.mu.RUnlock()
	if alreadySynced {
		return true
	}
	callCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	err := e.host.ScheduleSet(callCtx, hostrpc.ScheduleSetRequest{
		ID:           hostScheduleRefreshID,
		Kind:         "interval",
		EverySeconds: sec,
	})
	if err != nil {
		e.host.Log("warning", "注册宿主定时失败，已回退本地定时器："+err.Error())
		e.mu.Lock()
		e.hostScheduleActive = false
		e.lastScheduledSeconds = 0
		e.mu.Unlock()
		return false
	}
	e.mu.Lock()
	e.hostScheduleActive = true
	e.lastScheduledSeconds = sec
	e.mu.Unlock()
	return true
}

// HandleScheduleFired responds to host v2.0.0+ plugin.scheduleFired notifications.
func (e *Engine) HandleScheduleFired(ctx context.Context, scheduleID, scheduledFor string, lateBySeconds float64) {
	e.HandleScheduleFiredEvent(ctx, ScheduleFiredEvent{
		ID:            scheduleID,
		ScheduledFor:  scheduledFor,
		LateBySeconds: lateBySeconds,
	})
}

// HandleScheduleFiredEvent handles host v2.0.0+ / v2.7.1+ plugin.scheduleFired notifications
// including missedSlots and coalesced metadata.
func (e *Engine) HandleScheduleFiredEvent(_ context.Context, ev ScheduleFiredEvent) {
	if ev.ID != hostScheduleRefreshID {
		return
	}
	e.mu.Lock()
	e.intervalReceived = true
	e.pendingIntervalUntil = e.now().Add(time.Duration(max(60, e.options.RefreshIntervalSeconds)) * time.Second)
	e.mu.Unlock()
	e.launchBackground(func(bgCtx context.Context) {
		e.RefreshAllRoutine(bgCtx)
		e.mu.Lock()
		e.pendingIntervalUntil = time.Time{}
		e.mu.Unlock()
	})
}

// Stop cancels all background work cleanly and wipes ephemeral scan secrets from memory.
func (e *Engine) Stop() {
	e.pushMu.Lock()
	e.stopping = true
	if e.invalidateTimer != nil {
		e.invalidateTimer.Stop()
		e.invalidateTimer = nil
	}
	e.pendingInvalidate = ""
	e.pushMu.Unlock()

	e.mu.Lock()
	e.closed = true
	e.detectionEpoch++
	e.factoryReadOrder++
	clear(e.credentialOrders)
	clear(e.busyCredIDs)
	cancel := e.rootCancel
	bindCancel := e.bindCancel
	bindSess := e.bindSession
	e.bindingFactoryID = ""
	e.bindCancel = nil
	e.bindSession = nil
	e.clearScanSessionLocked()
	e.mu.Unlock()
	if bindCancel != nil {
		bindCancel()
	}
	if cancel != nil {
		cancel()
	}
	e.wg.Wait()
	if bindSess != nil {
		bindSess.Cleanup()
	}
}

func (e *Engine) refreshInterval() time.Duration {
	e.mu.RLock()
	sec := e.options.RefreshIntervalSeconds
	e.mu.RUnlock()
	if sec < 60 {
		sec = 60
	}
	return time.Duration(sec) * time.Second
}

// errStateNotLoaded blocks persistence until the initial host.storage read has
// succeeded. Without it a single failed/slow host.storage.get leaves the engine
// on the in-memory default state, and the next automatic save would overwrite
// the user's real provider list with an empty one (orphaning vault secrets).
var errStateNotLoaded = errors.New("plugin state not loaded yet")

// saveState persists only after the initial load succeeded. Without that gate a
// failed host.storage.get leaves the engine on the default in-memory state, and
// the next automatic save would overwrite the user's real provider list with an
// empty one (orphaning the vault secrets behind it).
func (e *Engine) saveState(ctx context.Context, snapshot store.State) error {
	if e.host != nil && !e.loadedFlag.Load() {
		return errStateNotLoaded
	}
	snapshot.SchemaVersion = 1
	raw, err := json.Marshal(snapshot)
	// Host KV values are capped at 256 KiB. A 2 MiB model catalog is a
	// refetchable cache. Drop whole catalogs, never truncate user records.
	if len(raw) > 256<<10 {
		snapshot = cloneStateSummary(snapshot)
		for i := range snapshot.Providers {
			for j := range snapshot.Providers[i].Credentials {
				snapshot.Providers[i].Credentials[j].ModelsCheckedAt = ""
			}
		}
		for i := range snapshot.RemovedServices {
			p := &snapshot.RemovedServices[i].Provider
			p.Credentials = append([]store.CredentialRecord(nil), p.Credentials...)
			for j := range p.Credentials {
				p.Credentials[j].Models = nil
				p.Credentials[j].ModelsCheckedAt = ""
			}
		}
		raw, err = json.Marshal(snapshot)
	}
	if err != nil {
		return err
	}
	sig := string(raw)

	e.saveMu.Lock()
	defer e.saveMu.Unlock()
	// A refresh which started before a user action must never resurrect a deleted provider or overwrite an undo.
	if snapshot.ServiceRevision < e.savedServiceRevision {
		return nil
	}
	if sig == e.lastSavedStateJSON {
		e.savedServiceRevision = snapshot.ServiceRevision
		return nil
	}
	if err := store.SaveState(ctx, e.host, snapshot); err != nil {
		return err
	}
	e.lastSavedStateJSON = sig
	e.savedServiceRevision = snapshot.ServiceRevision
	return nil
}

func (e *Engine) seedSavedSignatures(st store.State) {
	stCopy := st
	stCopy.SchemaVersion = 1
	rawState, _ := json.Marshal(stCopy)
	rawFactory, _ := json.Marshal(st.Factory)
	e.saveMu.Lock()
	e.lastSavedStateJSON = string(rawState)
	e.lastSavedFactoryJSON = string(rawFactory)
	e.saveMu.Unlock()
}

func (e *Engine) acquireHostPermit(ctx context.Context, hostKey string) (func(), bool) {
	key := strings.ToLower(strings.TrimSpace(hostKey))
	if key == "" {
		return func() {}, true
	}
	e.hostSemMu.Lock()
	ch, ok := e.hostSems[key]
	if !ok {
		ch = make(chan struct{}, maxConcurrentPerHost)
		e.hostSems[key] = ch
	}
	e.hostSemMu.Unlock()
	select {
	case ch <- struct{}{}:
		return func() { <-ch }, true
	case <-ctx.Done():
		return nil, false
	}
}

// Only a successful read stores a per-key quota hint. A sibling's hint
// is passed to the probe but never saved until this key returns a reading.
func hasQuotaRoute(c *store.CredentialRecord) bool {
	return c.QuotaHintBackend != 0 && c.QuotaHintPath != ""
}

func recoverQuotaRoutes(st *store.State) {
	for _, p := range st.Providers {
		for j := range p.Credentials {
			c := &p.Credentials[j]
			if c.QuotaUnsupported && !c.QuotaNotEntitled && hasQuotaRoute(c) {
				c.QuotaUnsupported = false
				c.QuotaError = formatProbeError("quota_unavailable", "")
				c.ConsecutiveFailures, c.BackoffUntil = 0, ""
			}
		}
	}
}

func (e *Engine) loadInitialState(ctx context.Context) {
	if e.host == nil {
		// No host transport (in-memory engine): state is owned by this process,
		// so there is nothing to load and nothing to overwrite.
		return
	}
	if e.loadedFlag.Load() || !e.loadingFlag.CompareAndSwap(false, true) {
		return
	}
	defer e.loadingFlag.Store(false)

	st, err := store.LoadState(ctx, e.host)
	if ctx.Err() != nil {
		return
	}
	if err == nil {
		recoverQuotaRoutes(&st)
		e.mu.Lock()
		if e.closed {
			e.mu.Unlock()
			return
		}
		prevLocalActive := e.state.Factory.LocalActive
		e.state = st
		e.state.Factory.LocalActive = prevLocalActive
		if e.lastUpdated.IsZero() {
			if t := newestStateRefreshTime(st); !t.IsZero() {
				e.lastUpdated = t
			}
		}
		e.mu.Unlock()
		e.refreshFactoryLocalActive(true)
		e.probeImportedKeyVaultState(ctx)
		e.seedSavedSignatures(st)
		e.loadedFlag.Store(true)
		e.startRemovalCleanup(st.RemovedServices)
		e.migrateFactoryToLoginSnapshots(ctx)
		e.markLoaded()
	} else if e.host != nil {
		e.host.Log("warning", "加载插件状态失败，已暂停写入以保护现有配置，将在下次重试："+err.Error())
	}
	e.pushLiveUpdates()
}

// markLoaded closes the ready channel exactly once so waiters unblock.
func (e *Engine) markLoaded() {
	e.loadedClose.Do(func() { close(e.loadedCh) })
}

// EnsureLoaded kicks the initial state load and waits briefly. The wait is
// capped so a slow or failing host.storage.get delays a render instead of
// hanging it; a failed load is retried by the next call (guarded so at most one
// load is in flight) and writes stay blocked until it succeeds.
func (e *Engine) EnsureLoaded(ctx context.Context) {
	if e.host == nil || e.loadedFlag.Load() {
		return
	}
	e.launchBackground(func(lifetime context.Context) {
		loadCtx, cancel := context.WithCancel(ctx)
		defer cancel()
		stop := context.AfterFunc(lifetime, cancel)
		defer stop()
		e.loadInitialState(loadCtx)
	})
	select {
	case <-e.loadedCh:
	case <-ctx.Done():
	case <-time.After(1500 * time.Millisecond):
	}
}

func (e *Engine) ensureLoaded(ctx context.Context) {
	e.EnsureLoaded(ctx)
}

// Publish each provider only after both its encrypted keys and metadata are durable.
// A restart can deduplicate the successful providers and resume the remaining work.
func (e *Engine) maybeMigrateLegacyProviders(ctx context.Context) {
	if e.host == nil || !e.hasHostCapability("host.legacyProviders") {
		return
	}
	if !e.loadedFlag.Load() {
		e.loadInitialState(ctx)
	}
	if !e.loadedFlag.Load() || ctx.Err() != nil {
		return
	}
	e.serviceMu.Lock()
	defer e.serviceMu.Unlock()
	e.mu.RLock()
	done := e.state.LegacyMigrated
	e.mu.RUnlock()
	if done {
		return
	}
	exported, err := e.host.ExportLegacyProviders(ctx)
	if err != nil || exported == nil {
		return
	}
	for _, p := range exported.Providers {
		if ctx.Err() != nil || !e.migrateProvider(ctx, p) {
			return
		}
	}
	e.mu.Lock()
	next := cloneState(e.state)
	next.LegacyMigrated = true
	committed := e.commitServicesLocked(ctx, next)
	e.mu.Unlock()
	if committed && len(exported.Providers) > 0 {
		e.pushLiveUpdates()
	}
}

// Called under serviceMu. Invalid, retired endpoints are never probed or copied.
func (e *Engine) migrateProvider(ctx context.Context, p hostrpc.LegacyProviderExport) bool {
	base, proto, err := store.NormalizeBaseURL(p.BaseURL)
	if err != nil {
		return true
	}
	switch candidate := strings.ToLower(strings.TrimSpace(p.Protocol)); candidate {
	case store.ProtocolOpenAI, store.ProtocolAnthropic, store.ProtocolGemini:
		proto = candidate
	}
	name, err := store.ValidateProviderName(p.Name)
	if err != nil {
		name = hostDisplayName(base)
	}
	e.mu.RLock()
	current := cloneState(e.state)
	e.mu.RUnlock()
	for _, removed := range current.RemovedServices {
		if removed.Provider.BaseURL == base {
			return true
		}
	}
	existing := current.FindProviderByURL(base, proto)
	provider := store.ProviderRecord{ID: store.NewID(), Name: name, BaseURL: base, Protocol: proto, CreatedAt: e.now().UTC().Format(time.RFC3339)}
	previous := map[string]string{}
	if existing >= 0 {
		provider = current.Providers[existing]
		previous, err = store.LoadProviderSecrets(ctx, e.host, provider.ID)
		if err != nil {
			return false
		}
		for _, c := range provider.Credentials {
			if previous[c.ID] == "" {
				return false
			}
		}
	}
	secrets := make(map[string]string, len(previous))
	seen := map[string]bool{}
	for id, k := range previous {
		secrets[id] = k
		seen[k] = true
	}
	var added []store.CredentialRecord
	start := store.NextKeyNumber(provider.Credentials)
	for _, c := range p.Credentials {
		k := strings.TrimSpace(c.APIKey)
		if seen[k] || store.ValidateAPIKey(k) != nil || strings.Contains(base, k) {
			continue
		}
		seen[k] = true
		if strings.Contains(provider.Name, k) {
			provider.Name = hostDisplayName(base)
		}
		label, err := store.ValidateProviderName(c.Label)
		if existing >= 0 || err != nil || strings.Contains(label, k) {
			label = fmt.Sprintf("Key %d", start+len(added))
		}
		model, _ := store.ValidateOptionalModel(c.SelectedModel)
		if strings.Contains(model, k) {
			model = ""
		}
		var models []string
		for _, m := range c.Models {
			if clean, err := store.ValidateOptionalModel(m); err == nil && clean != "" && !strings.Contains(clean, k) {
				models = append(models, clean)
			}
		}
		id := store.NewID()
		secrets[id] = k
		added = append(added, store.CredentialRecord{ID: id, Label: label, MaskedHint: store.MaskAPIKey(k),
			Enabled: c.Enabled == nil || *c.Enabled, SelectedModel: model, Models: models, ConnectionState: "untested"})
	}
	if len(added) == 0 {
		return true
	}
	if current.TotalCredentialCount()+len(added) > store.MaxTotalKeys || len(secrets) > store.MaxKeysPerProvider ||
		(existing < 0 && len(current.Providers) >= store.MaxProviders) {
		return false
	}
	if err := store.SaveProviderSecrets(ctx, e.host, provider.ID, secrets); err != nil {
		return false
	}
	e.mu.Lock()
	next := cloneState(e.state)
	if existing < 0 {
		provider.Credentials = added
		provider.Expanded = len(added) > 1
		next.Providers = append(next.Providers, provider)
	} else {
		next.Providers[existing].Credentials = append(next.Providers[existing].Credentials, added...)
	}
	saved := e.commitServicesLocked(ctx, next)
	e.mu.Unlock()
	if !saved {
		rollback, stop := context.WithTimeout(context.WithoutCancel(ctx), 2*time.Second)
		defer stop()
		if err := store.SaveProviderSecrets(rollback, e.host, provider.ID, previous); err != nil {
			e.host.Log("warning", "Provider migration rollback pending")
		}
	}
	return saved
}

// Capture a revision under mu, not when the asynchronous writer finally runs.
// All state writers share the sequence, including two ordinary quota refreshes.
func (e *Engine) snapshotForSaveLocked() store.State {
	e.state.ServiceRevision++
	return cloneState(e.state)
}

func (e *Engine) pushLiveUpdates() {
	if e.host == nil {
		return
	}
	e.pushMenuBarIfChanged()
	e.pushBadgeIfChanged()
	e.invalidateUI("all", false)
}

// pushAfterSyncPageAction syncs MenuBar, Badge, and Popover after a synchronous HandleAction
// without emitting a redundant immediate "page" invalidation (since HandleAction already
// returns the refreshed PageDocument to the host).
func (e *Engine) pushAfterSyncPageAction() {
	if e.host == nil {
		return
	}
	e.pushMenuBarIfChanged()
	e.pushBadgeIfChanged()
	e.invalidateUI("popover", false)
}

func (e *Engine) pushProgressUpdate(target string) {
	if e.host == nil {
		return
	}
	e.pushMenuBarIfChanged()
	e.pushBadgeIfChanged()
	e.invalidateUI(target, true)
}

func (e *Engine) pushPageProgress() {
	if e.host == nil {
		return
	}
	e.invalidateUI("page", true)
}

func (e *Engine) pushMenuBarIfChanged() {
	if e.host == nil {
		return
	}
	mb := e.RenderMenuBar()
	raw, err := json.Marshal(mb)
	sig := string(raw)
	e.pushMu.Lock()
	if e.stopping || (err == nil && e.lastMenuBarSig == sig) {
		e.pushMu.Unlock()
		return
	}
	e.lastMenuBarSig = sig
	e.pushMu.Unlock()
	e.host.PushMenuBar(mb)
}

func (e *Engine) pushBadgeIfChanged() {
	if e.host == nil {
		return
	}
	badge := e.ComputeBadge()
	var sig string
	if badge == nil {
		sig = "nil"
	} else if raw, err := json.Marshal(badge); err == nil {
		sig = string(raw)
	}
	e.pushMu.Lock()
	if e.stopping || (sig != "" && e.lastBadgeSig == sig) {
		e.pushMu.Unlock()
		return
	}
	e.lastBadgeSig = sig
	e.pushMu.Unlock()
	e.host.PushBadge(badge)
}

func mergeInvalidateTarget(a, b string) string {
	if a == "" {
		return b
	}
	if b == "" {
		return a
	}
	if a == b {
		return a
	}
	return "all"
}

func (e *Engine) invalidateUI(target string, coalesce bool) {
	if e.host == nil {
		return
	}
	if target == "" {
		target = "all"
	}
	now := e.now()

	e.pushMu.Lock()
	if e.stopping {
		e.pushMu.Unlock()
		return
	}
	merged := mergeInvalidateTarget(e.pendingInvalidate, target)
	if !coalesce {
		if e.invalidateTimer != nil {
			e.invalidateTimer.Stop()
			e.invalidateTimer = nil
		}
		e.pendingInvalidate = ""
		e.lastInvalidateAt = now
		e.pushMu.Unlock()
		e.host.InvalidateUI(merged)
		return
	}

	if e.invalidateTimer == nil && (e.lastInvalidateAt.IsZero() || now.Sub(e.lastInvalidateAt) >= invalidateCoalesceWindow) {
		e.pendingInvalidate = ""
		e.lastInvalidateAt = now
		e.pushMu.Unlock()
		e.host.InvalidateUI(merged)
		return
	}

	e.pendingInvalidate = merged
	if e.invalidateTimer == nil {
		wait := invalidateCoalesceWindow - now.Sub(e.lastInvalidateAt)
		if wait < 25*time.Millisecond || wait > invalidateCoalesceWindow {
			wait = invalidateCoalesceWindow
		}
		e.invalidateTimer = time.AfterFunc(wait, func() {
			e.pushMu.Lock()
			if e.stopping || e.pendingInvalidate == "" {
				e.invalidateTimer = nil
				e.pushMu.Unlock()
				return
			}
			emit := e.pendingInvalidate
			e.pendingInvalidate = ""
			e.invalidateTimer = nil
			e.lastInvalidateAt = e.now()
			e.pushMu.Unlock()
			e.host.InvalidateUI(emit)
		})
	}
	e.pushMu.Unlock()
}

// RefreshAll performs a user-initiated / startup full refresh across Codex, local tools,
// Factory accounts, and all enabled API credentials (bypassing routine backoff and updating models).
func (e *Engine) RefreshAll(ctx context.Context) {
	e.refreshAll(ctx, false)
}

// RefreshAllQuickWait launches a full refresh in the background and waits up to maxWait
// for fast endpoints to settle before returning so slow third-party APIs never block
// page.render / popover.render UI responsiveness.
func (e *Engine) RefreshAllQuickWait(ctx context.Context, maxWait time.Duration) {
	done := make(chan struct{})
	e.launchBackground(func(bgCtx context.Context) {
		defer close(done)
		e.RefreshAll(bgCtx)
	})
	if maxWait <= 0 {
		return
	}
	timer := time.NewTimer(maxWait)
	defer timer.Stop()
	select {
	case <-done:
	case <-timer.C:
	case <-ctx.Done():
	}
}

// RefreshAllRoutine performs a scheduled background refresh with quota-only polling,
// shared-account key deduplication, failure backoff, and single-write batched persistence.
func (e *Engine) RefreshAllRoutine(ctx context.Context) {
	e.refreshAll(ctx, true)
}

func (e *Engine) refreshAll(ctx context.Context, routine bool) {
	e.ensureLoaded(ctx)
	e.mu.Lock()
	if e.refreshing {
		e.mu.Unlock()
		return
	}
	e.refreshing = true
	enableCodex := e.options.EnableCodex
	enableLocal := e.options.EnableLocalAutoDetect && e.localScanner != nil
	providerIDs := make([]string, 0, len(e.state.Providers))
	for _, p := range e.state.Providers {
		providerIDs = append(providerIDs, p.ID)
	}
	accounts := append([]store.FactoryAccount(nil), e.state.Factory.Accounts...)
	notifyRunning := e.hostCapabilities["ui.activityState"]
	e.mu.Unlock()

	if notifyRunning {
		e.invalidateUI("all", true)
	}
	e.refreshFactoryLocalActive(true)

	defer func() {
		now := e.now()
		e.mu.Lock()
		e.refreshing = false
		e.lastUpdated = now
		var snapshot *store.State
		if ctx.Err() == nil {
			e.state.LastFullRefreshAt = now.UTC().Format(time.RFC3339)
			cp := e.snapshotForSaveLocked()
			snapshot = &cp
		}
		e.mu.Unlock()
		if snapshot != nil {
			_ = e.saveState(ctx, *snapshot)
		}
		if len(accounts) > 0 && ctx.Err() == nil {
			e.factoryMu.Lock()
			if !e.commitFactory(ctx, e.factoryCopy()) {
				e.factoryNotice("未能保存此次额度刷新。", "Could not save the refreshed quota.")
			}
			e.factoryMu.Unlock()
		}
		e.pushLiveUpdates()
	}()

	var wg sync.WaitGroup
	if enableCodex {
		wg.Add(1)
		go func() {
			defer wg.Done()
			e.RefreshCodex(ctx)
		}()
	}
	if enableLocal {
		wg.Add(1)
		go func() {
			defer wg.Done()
			e.RefreshLocalSubs(ctx)
		}()
	}
	for _, account := range accounts {
		wg.Add(1)
		go func(id string) {
			defer wg.Done()
			e.refreshFactoryAccountInternal(ctx, id, true)
		}(account.ID)
	}
	for _, pid := range providerIDs {
		wg.Add(1)
		go func(providerID string) {
			defer wg.Done()
			e.refreshProviderWithMode(ctx, providerID, routine)
		}(pid)
	}
	wg.Wait()
}

// RefreshLocalSubs probes all supported local AI tools in strictly read-only mode (zero Keychain, zero mutations).
// Only tools that return readable quotas are retained; absent or unavailable tools stay completely hidden.
func (e *Engine) RefreshLocalSubs(ctx context.Context) {
	// Same invariant as RefreshCodex: never merge a partial snapshot into a
	// state that has not been loaded from the host yet.
	e.ensureLoaded(ctx)
	e.mu.Lock()
	scanner := e.localScanner
	if !e.options.EnableLocalAutoDetect || e.localBusy || scanner == nil {
		e.mu.Unlock()
		return
	}
	e.localBusy = true
	e.requestOrder++
	order, epoch := e.requestOrder, e.detectionEpoch
	e.localScanOrder = order
	clear(e.localOverrides)
	e.mu.Unlock()
	qCtx, cancel := context.WithTimeout(ctx, 18*time.Second)
	defer cancel()
	found := scanner.ScanAll(qCtx)
	e.mu.RLock()
	alreadyBatch := e.refreshing
	e.mu.RUnlock()
	if !alreadyBatch && qCtx.Err() == nil {
		e.refreshFactoryLocalActive(true)
	}
	e.mu.Lock()
	e.localBusy = false
	if qCtx.Err() != nil || epoch != e.detectionEpoch || !e.options.EnableLocalAutoDetect {
		e.mu.Unlock()
		return
	}
	// An individual read that started later owns just that tool.
	merged := make([]store.LocalSubSnapshot, 0, len(found))
	for _, item := range found {
		if e.localOverrides[item.ID] <= order {
			merged = append(merged, item)
		}
	}
	for _, item := range e.state.LocalSubs {
		if e.localOverrides[item.ID] > order {
			merged = append(merged, item)
		}
	}
	e.publishLocalLocked(ctx, merged)
}

// RefreshSingleLocalSub probes one detected local tool by ID.
func (e *Engine) RefreshSingleLocalSub(ctx context.Context, localID string) {
	e.ensureLoaded(ctx)
	e.mu.Lock()
	scanner := e.localScanner
	if !e.options.EnableLocalAutoDetect || scanner == nil || localID == "" || ctx.Err() != nil {
		e.mu.Unlock()
		return
	}
	e.requestOrder++
	order, epoch := e.requestOrder, e.detectionEpoch
	e.localOverrides[localID] = order
	e.mu.Unlock()
	qCtx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()
	snap, matched := scanner.ScanOne(qCtx, localID)
	e.mu.Lock()
	if !matched || qCtx.Err() != nil || epoch != e.detectionEpoch || e.localOverrides[localID] != order || e.localScanOrder > order || (snap.ID != "" && snap.ID != localID) {
		e.mu.Unlock()
		return
	}
	available := snap.Status == "available" && len(snap.Quotas) > 0 && snap.ID == localID
	var updated []store.LocalSubSnapshot
	for _, cur := range e.state.LocalSubs {
		if cur.ID != localID {
			updated = append(updated, cur)
			continue
		}
		if available {
			updated = append(updated, snap)
			available = false
		}
	}
	if available {
		updated = append(updated, snap)
	}
	e.publishLocalLocked(ctx, updated)
}

func (e *Engine) publishLocalLocked(ctx context.Context, items []store.LocalSubSnapshot) {
	e.state.LocalSubs = items
	if e.refreshing {
		e.mu.Unlock()
		e.pushProgressUpdate("all")
		return
	}
	snapshot := e.snapshotForSaveLocked()
	e.mu.Unlock()
	_ = e.saveState(ctx, snapshot)
	e.pushLiveUpdates()
}

// RefreshCodex performs a read-only official Codex quota query.
func (e *Engine) RefreshCodex(ctx context.Context) {
	// A refresh must never run against a not-yet-loaded state: the merge would
	// write a Codex-only snapshot back over the user's provider list.
	e.ensureLoaded(ctx)
	e.mu.Lock()
	if !e.options.EnableCodex || e.codexBusy || e.codex == nil {
		e.mu.Unlock()
		return
	}
	e.codexBusy = true
	epoch := e.detectionEpoch
	inBatchRefresh := e.refreshing
	notifyRunning := e.hostCapabilities["ui.activityState"] && !inBatchRefresh
	e.mu.Unlock()
	if notifyRunning {
		e.invalidateUI("all", true)
	}
	if !inBatchRefresh {
		e.refreshFactoryLocalActive(true)
	}

	qCtx, cancel := context.WithTimeout(ctx, 16*time.Second)
	defer cancel()

	resp := e.codex.Read(qCtx)
	nowISO := e.now().UTC().Format(time.RFC3339)

	isFreeResp := resp.Status == "freePlan" || (resp.Account != nil && codex.IsFreePlan(resp.Account.PlanType))

	// Read-only CLI fallback: when ChatGPT.app is missing/signedOut, try ~/.codex/auth.json
	// strictly read-only (access_token only, NEVER refreshes tokens) if local auto-detect is active.
	// Never run fallback when ChatGPT.app explicitly reported a free-tier subscription.
	if resp.Status != "available" && !isFreeResp {
		e.mu.RLock()
		allowFallback := e.options.EnableLocalAutoDetect && e.localScanner != nil
		e.mu.RUnlock()
		if allowFallback {
			account, plan := localsubs.ProbeCodexAuthJSON(qCtx, localsubs.Env{}, "")
			if codex.IsFreePlan(plan) {
				resp = codex.ReadResponse{Status: "freePlan"}
			} else if account != nil {
				resp = codex.ReadResponse{Status: "available", Account: account}
			}
		}
	}
	e.mu.Lock()
	e.codexBusy = false
	if qCtx.Err() != nil || e.detectionEpoch != epoch || !e.options.EnableCodex {
		e.mu.Unlock()
		return
	}
	e.state.Codex = codexSnapshot(e.state.Codex, resp, nowISO)
	inBatch := e.refreshing
	snapshot := e.snapshotForSaveLocked()
	e.mu.Unlock()

	if inBatch {
		e.pushProgressUpdate("all")
	} else {
		_ = e.saveState(ctx, snapshot)
		e.pushLiveUpdates()
	}
}

// Build each reading from the current account. An absent window cannot carry
// a reset, a value or a chart from a different plan into this response.
func codexSnapshot(previous store.CodexSnapshot, resp codex.ReadResponse, at string) store.CodexSnapshot {
	next := store.CodexSnapshot{Status: resp.Status, LastCheckedAt: at}
	a := resp.Account
	if resp.Status == "freePlan" || a != nil && codex.IsFreePlan(a.PlanType) {
		next.Status = "freePlan"
		next.PlanType = "free"
		return next
	}
	if resp.Status != "available" || a == nil {
		return next
	}
	next.PlanType = codex.NormalizePlanType(a.PlanType)
	if a.MaskedEmail != nil {
		next.MaskedEmail = *a.MaskedEmail
	}
	if previous.PlanType != next.PlanType || previous.MaskedEmail != next.MaskedEmail {
		previous = store.CodexSnapshot{}
	}
	for _, m := range a.Quota {
		pct := m.RemainingPercent
		if pct == nil || !(pct.Amount >= 0 && pct.Amount <= 100) {
			continue
		}
		val := pct.Amount
		var reset string
		if ts, ok := a.ResetDates[pct.Window]; ok && !ts.IsZero() {
			reset = ts.UTC().Format(time.RFC3339)
		}
		switch pct.Window {
		case codex.WindowFiveHour:
			next.FiveHourPercent = &val
			next.FiveHourResetAt = reset
			next.HistoryFiveHour, next.HistoryFiveHourAt = store.AppendTimedPercentHistory(previous.HistoryFiveHour, previous.HistoryFiveHourAt, val/100, at)
		case codex.WindowSevenDay:
			next.SevenDayPercent = &val
			next.SevenDayResetAt = reset
			next.HistorySevenDay, next.HistorySevenDayAt = store.AppendTimedPercentHistory(previous.HistorySevenDay, previous.HistorySevenDayAt, val/100, at)
		case codex.WindowMonthly:
			next.MonthlyPercent = &val
			next.MonthlyResetAt = reset
			next.HistoryMonthly, next.HistoryMonthlyAt = store.AppendTimedPercentHistory(previous.HistoryMonthly, previous.HistoryMonthlyAt, val/100, at)
		}
	}
	return next
}

// RefreshProvider refreshes all enabled credentials under one URL provider with bounded concurrency.
func (e *Engine) RefreshProvider(ctx context.Context, providerID string) {
	e.refreshProviderWithMode(ctx, providerID, false)
}

func (e *Engine) refreshProviderWithMode(ctx context.Context, providerID string, routine bool, requested ...string) {
	e.mu.Lock()
	pIdx := e.state.FindProviderByID(providerID)
	if e.closed || ctx.Err() != nil || pIdx < 0 || e.prober == nil {
		e.mu.Unlock()
		return
	}
	provider := e.state.Providers[pIdx]
	enabledCreds := make([]store.CredentialRecord, 0, len(provider.Credentials))
	for _, c := range provider.Credentials {
		if c.Enabled && (len(requested) == 0 || slices.Contains(requested, c.ID)) {
			enabledCreds = append(enabledCreds, c)
		}
	}
	if len(enabledCreds) == 0 {
		e.mu.Unlock()
		return
	}
	// Older installations may have saved a loopback provider. Keep its
	// configuration and vault entry intact without reading its keys to refresh.
	if _, err := endpoint.Parse(provider.BaseURL); err != nil {
		e.mu.Unlock()
		return
	}

	// On routine background ticks, avoid hitting the same shared account wallet N times
	// across multiple keys (prevents 429 rate-limits on official APIs like DeepSeek).
	// Manual refreshes always probe every enabled credential.
	targetCreds := enabledCreds
	if routine && len(enabledCreds) >= 2 && resolveProviderQuotaShared(provider, enabledCreds) {
		var readable []store.CredentialRecord
		for _, c := range enabledCreds {
			if len(c.Quotas) > 0 && c.ConnectionState == "connected" {
				readable = append(readable, c)
			}
		}
		if len(readable) > 0 {
			rep := pickRepresentativeSharedCredential(readable)
			targetCreds = []store.CredentialRecord{rep}
		}
	}

	// Reserve the request order before the first asynchronous call. A slow
	// vault reply must not start a newer probe with old credentials.
	e.requestOrder++
	order := e.requestOrder
	for _, c := range targetCreds {
		e.credentialOrders[c.ID] = order
	}
	e.mu.Unlock()
	defer func() {
		e.mu.Lock()
		defer e.mu.Unlock()
		for _, c := range targetCreds {
			if e.credentialOrders[c.ID] == order {
				e.retireProbeLocked(c.ID)
			}
		}
	}()
	secrets, err := store.LoadProviderSecrets(ctx, e.host, providerID)
	if err != nil {
		if e.host != nil {
			e.host.Log("error", fmt.Sprintf("读取「%s」加密凭据失败：%v", provider.Name, err))
		}
		return
	}

	var wg sync.WaitGroup
	for _, c := range targetCreds {
		rawKey := secrets[c.ID]
		wg.Add(1)
		go func(credID, apiKey string) {
			defer wg.Done()
			e.probeSingleCredentialMode(ctx, providerID, credID, apiKey, routine, order)
		}(c.ID, rawKey)
	}
	wg.Wait()
}

func (e *Engine) probeSingleCredentialMode(ctx context.Context, providerID, credID, rawKey string, routine bool, order uint64) {
	now := e.now()
	e.mu.Lock()
	pIdx := e.state.FindProviderByID(providerID)
	if pIdx < 0 {
		e.mu.Unlock()
		return
	}
	provider := e.state.Providers[pIdx]
	cIdx := findCredIndex(provider.Credentials, credID)
	if cIdx < 0 || !provider.Credentials[cIdx].Enabled {
		e.mu.Unlock()
		return
	}
	cred := provider.Credentials[cIdx]
	if routine && cred.BackoffUntil != "" {
		if until := parseRFC3339OrZero(cred.BackoffUntil); !until.IsZero() && now.Before(until) {
			e.mu.Unlock()
			return
		}
	}
	if e.credentialOrders[credID] != order || ctx.Err() != nil {
		e.mu.Unlock()
		return
	}

	// Resolve cached quota endpoint hint from this credential or a sibling credential sharing the same URL.
	hintBackend, hintPath := cred.QuotaHintBackend, cred.QuotaHintPath
	if hintPath == "" {
		for _, sib := range provider.Credentials {
			if sib.QuotaHintPath != "" && sib.QuotaHintBackend != 0 {
				hintBackend, hintPath = sib.QuotaHintBackend, sib.QuotaHintPath
				break
			}
		}
	}
	e.mu.Unlock()

	parsedURL, err := endpoint.Parse(provider.BaseURL)
	if err != nil {
		return
	}

	select {
	case e.sem <- struct{}{}:
		defer func() { <-e.sem }()
	case <-ctx.Done():
		return
	}
	releaseHost, ok := e.acquireHostPermit(ctx, parsedURL.Hostname())
	if !ok {
		return
	}
	defer releaseHost()

	e.mu.Lock()
	if e.credentialOrders[credID] != order || ctx.Err() != nil {
		e.mu.Unlock()
		return
	}
	e.busyCredIDs[credID] = true
	notifyRunning := e.hostCapabilities["ui.activityState"] && !e.refreshing
	e.mu.Unlock()
	if notifyRunning {
		e.invalidateUI("page", true)
	}

	nowISO := e.now().UTC().Format(time.RFC3339)
	if strings.TrimSpace(rawKey) == "" {
		e.applyCredentialMissingSecret(ctx, providerID, credID, nowISO, order)
		return
	}

	src := config.Source{
		ID:            cred.ID,
		DisplayName:   provider.Name,
		BaseURL:       parsedURL,
		APIKey:        rawKey,
		UpstreamModel: cred.SelectedModel,
		Protocol:      toConfigProtocol(provider.Protocol),
	}

	var hint *gatewayv1.QuotaProbeHint
	if hintPath != "" && hintBackend != 0 {
		hint = &gatewayv1.QuotaProbeHint{
			Backend:      gatewayv1.QuotaBackend(hintBackend),
			EndpointPath: hintPath,
		}
	}

	probeCtx, cancel := context.WithTimeout(ctx, 22*time.Second)
	defer cancel()

	// Skip redundant /v1/models calls on routine background ticks when models were recently cached
	// and the credential is already connected & quota-readable.
	modelsFresh := len(cred.Models) > 0 && !parseRFC3339OrZero(cred.ModelsCheckedAt).IsZero() && now.Sub(parseRFC3339OrZero(cred.ModelsCheckedAt)) < modelsRefreshTTL
	useQuotaOnly := routine && modelsFresh && cred.ConnectionState == "connected" && !cred.QuotaUnsupported && !cred.QuotaNotEntitled

	var resp *gatewayv1.ProbeSourceResponse
	didFetchModels := false
	if useQuotaOnly {
		if qProber, ok := e.prober.(quotaOnlyProber); ok {
			resp = qProber.ProbeQuotaOnly(probeCtx, src, hint)
			didFetchModels = len(resp.GetModels()) > 0
		} else {
			resp = e.prober.ProbeWithQuotaHint(probeCtx, src, true, hint)
			didFetchModels = true
		}
	} else {
		resp = e.prober.ProbeWithQuotaHint(probeCtx, src, true, hint)
		didFetchModels = true
	}

	e.mu.Lock()
	if ctx.Err() != nil || e.credentialOrders[credID] != order {
		e.mu.Unlock()
		return
	}
	pIdx = e.state.FindProviderByID(providerID)
	if pIdx < 0 {
		e.mu.Unlock()
		return
	}
	// Ensure URL did not change while probe was in flight.
	if e.state.Providers[pIdx].BaseURL != provider.BaseURL {
		e.mu.Unlock()
		return
	}
	cIdx = findCredIndex(e.state.Providers[pIdx].Credentials, credID)
	if cIdx < 0 {
		e.mu.Unlock()
		return
	}
	target := &e.state.Providers[pIdx].Credentials[cIdx]
	if !target.Enabled || target.MaskedHint != cred.MaskedHint || e.state.Providers[pIdx].Protocol != provider.Protocol {
		e.mu.Unlock()
		return
	}
	previousCheck := target.LastCheckedAt
	target.LastCheckedAt = nowISO

	if resp.GetReachable() {
		target.ConnectionState = "connected"
		target.ConnectionError = ""
		target.ConnectionErrorCode = ""
		if didFetchModels && len(resp.GetModels()) > 0 {
			target.Models = resp.GetModels()
			target.ModelsCheckedAt = nowISO
			if target.SelectedModel == "" {
				target.SelectedModel = target.Models[0]
			}
		}
	} else if didFetchModels || !useQuotaOnly || resp.GetErrorCode() == string(endpoint.Local) {
		target.ConnectionState = "failed"
		target.ConnectionErrorCode = resp.GetErrorCode()
		target.ConnectionError = formatProbeError(resp.GetErrorCode(), resp.GetErrorMessage())
	}

	items := convertProtoQuotas(resp.GetQuota())
	if len(items) > 0 {
		target.Quotas = items
		target.LastBalance, target.LastBalanceAt = nil, ""
		target.QuotaScope = quotaScopeFromProbe(provider.BaseURL, resp)
		if resp.GetQuotaEndpointPath() != "" && resp.GetQuotaBackend() != 0 {
			target.QuotaHintBackend = int32(resp.GetQuotaBackend())
			target.QuotaHintPath = resp.GetQuotaEndpointPath()
		}
		target.QuotaError = ""
		target.QuotaUnsupported = false
		target.QuotaNotEntitled = false
		target.ConsecutiveFailures = 0
		target.BackoffUntil = ""
		if frac := fractionFromQuota(items); frac != nil {
			target.History, target.HistoryAt = store.AppendTimedPercentHistory(target.History, target.HistoryAt, *frac, nowISO)
		} else if numeric := extractNumericQuotas(items); len(numeric) > 0 {
			target.BalanceHistory, target.BalanceHistoryAt = store.AppendTimedHistory(target.BalanceHistory, target.BalanceHistoryAt, numeric[0].Amount, nowISO)
		}
	} else {
		code := resp.GetQuotaErrorCode()
		if code == "" {
			code = resp.GetErrorCode()
		}
		if code == "" {
			code = "invalid_quota_response"
		}
		if (code == "quota_unsupported" || code == "unsupported") && hasQuotaRoute(target) {
			code = "quota_unavailable"
		}
		// A previous absolute balance is useful in detail, never in live totals,
		// shared-wallet selection, low-quota alerts or a current-period gauge.
		if len(target.Quotas) == 1 && len(extractNumericQuotas(target.Quotas)) == 1 && previousCheck != "" {
			balance := target.Quotas[0]
			target.LastBalance, target.LastBalanceAt = &balance, previousCheck
		}
		target.Quotas = nil
		target.QuotaUnsupported = code == "quota_unsupported" || code == "unsupported"
		target.QuotaNotEntitled = code == "quota_not_entitled"
		target.QuotaError = ""
		if !target.QuotaUnsupported && !target.QuotaNotEntitled {
			target.QuotaError = formatProbeError(code, resp.GetQuotaErrorMessage())
		}
		target.ConsecutiveFailures++
		target.BackoffUntil = computeCredentialBackoff(e.now(), code, target.ConsecutiveFailures)
	}
	delete(e.busyCredIDs, credID)
	inBatch := e.refreshing
	snapshot := e.snapshotForSaveLocked()
	e.mu.Unlock()

	if inBatch {
		e.pushProgressUpdate("all")
	} else {
		_ = e.saveState(ctx, snapshot)
		e.pushLiveUpdates()
	}
}

func computeCredentialBackoff(now time.Time, errCode string, failures int) string {
	switch errCode {
	case "auth_failed", "authentication_failed", "unauthorized", "invalid_api_key", "forbidden":
		dur := 30 * time.Minute
		if failures >= 2 {
			dur = 2 * time.Hour
		}
		return now.Add(dur).UTC().Format(time.RFC3339)
	case "rate_limited":
		return now.Add(10 * time.Minute).UTC().Format(time.RFC3339)
	case "quota_unsupported", "unsupported", "quota_not_entitled":
		dur := time.Hour
		if failures >= 2 {
			dur = 2 * time.Hour
		}
		return now.Add(dur).UTC().Format(time.RFC3339)
	default:
		if failures >= 3 {
			dur := 10 * time.Minute
			if failures >= 5 {
				dur = 30 * time.Minute
			}
			return now.Add(dur).UTC().Format(time.RFC3339)
		}
		return ""
	}
}

func (e *Engine) applyCredentialMissingSecret(ctx context.Context, providerID, credID, nowISO string, order uint64) {
	e.mu.Lock()
	if ctx.Err() != nil || e.credentialOrders[credID] != order {
		e.mu.Unlock()
		return
	}
	pIdx := e.state.FindProviderByID(providerID)
	if pIdx >= 0 {
		cIdx := findCredIndex(e.state.Providers[pIdx].Credentials, credID)
		if cIdx >= 0 {
			c := &e.state.Providers[pIdx].Credentials[cIdx]
			c.ConnectionState = "failed"
			c.ConnectionError = "加密凭据缺失，请删除后重新录入该 Key"
			c.LastCheckedAt = nowISO
		}
	}
	snapshot := e.snapshotForSaveLocked()
	e.mu.Unlock()
	_ = e.saveState(ctx, snapshot)
	e.pushLiveUpdates()
}

// VerifyCredential runs an explicit, short model invocation diagnostic for a single credential.
func (e *Engine) VerifyCredential(ctx context.Context, providerID, credID string) (string, bool) {
	if e.prober == nil {
		return "探测服务不可用", false
	}
	e.mu.RLock()
	pIdx := e.state.FindProviderByID(providerID)
	if pIdx < 0 {
		e.mu.RUnlock()
		return "服务已不存在", false
	}
	provider := e.state.Providers[pIdx]
	cIdx := findCredIndex(provider.Credentials, credID)
	if cIdx < 0 {
		e.mu.RUnlock()
		return "Key 已不存在", false
	}
	cred := provider.Credentials[cIdx]
	e.mu.RUnlock()

	parsedURL, err := endpoint.Parse(provider.BaseURL)
	if err != nil {
		return apiAddressMessage(err, e.isEnglish()), false
	}
	if !cred.Enabled {
		return "该 Key 已停用，请先启用后再验证调用", false
	}
	if strings.TrimSpace(cred.SelectedModel) == "" {
		return "请先选择或填写一个模型名称后再验证调用", false
	}

	secrets, err := store.LoadProviderSecrets(ctx, e.host, providerID)
	if err != nil {
		return "读取加密凭据失败：" + err.Error(), false
	}
	rawKey := secrets[credID]
	if strings.TrimSpace(rawKey) == "" {
		return "该 Key 的加密凭据缺失，请重新录入", false
	}

	src := config.Source{
		ID:            cred.ID,
		DisplayName:   provider.Name,
		BaseURL:       parsedURL,
		APIKey:        rawKey,
		UpstreamModel: cred.SelectedModel,
		Protocol:      toConfigProtocol(provider.Protocol),
	}

	vCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()

	e.mu.Lock()
	e.busyCredIDs[credID] = true
	notifyRunning := e.hostCapabilities["ui.activityState"]
	e.mu.Unlock()
	if notifyRunning {
		e.invalidateUI("page", false)
	}
	defer func() {
		e.mu.Lock()
		delete(e.busyCredIDs, credID)
		e.mu.Unlock()
	}()

	resp := e.prober.VerifyInvocation(vCtx, src)
	nowISO := e.now().UTC().Format(time.RFC3339)

	passed := false
	detail := "调用未返回有效响应"
	if inv := resp.GetInvocation(); inv != nil && inv.GetResult() != nil {
		res := inv.GetResult()
		if res.GetState() == gatewayv1.InvocationCheckState_INVOCATION_CHECK_STATE_PASSED {
			passed = true
			detail = fmt.Sprintf("调用通过（%d ms）", res.GetLatencyMs())
		} else if res.GetCode() == string(endpoint.Local) {
			detail = endpoint.Local.Message(e.isEnglish())
		} else {
			detail = formatProbeError(res.GetCode(), fmt.Sprintf("HTTP %d", res.GetHttpStatus()))
		}
	} else if resp.GetErrorCode() != "" {
		detail = formatProbeError(resp.GetErrorCode(), resp.GetErrorMessage())
	}

	e.mu.Lock()
	pIdx = e.state.FindProviderByID(providerID)
	if pIdx >= 0 && e.state.Providers[pIdx].BaseURL == provider.BaseURL {
		cIdx = findCredIndex(e.state.Providers[pIdx].Credentials, credID)
		if cIdx >= 0 && e.state.Providers[pIdx].Credentials[cIdx].SelectedModel == cred.SelectedModel {
			target := &e.state.Providers[pIdx].Credentials[cIdx]
			if passed {
				target.InvocationState = "verified"
			} else {
				target.InvocationState = "failed"
			}
			target.InvocationModel = cred.SelectedModel
			target.InvocationDetail = detail
			target.InvocationCheckedAt = nowISO
		}
	}
	delete(e.busyCredIDs, credID)
	snapshot := e.snapshotForSaveLocked()
	e.mu.Unlock()

	_ = e.saveState(ctx, snapshot)
	e.pushLiveUpdates()
	return detail, passed
}

// MARK: - Declarative Action Dispatcher

type actionPayload struct {
	KeyCount     string         `json:"keyCount,omitempty"`
	Pool         string         `json:"pool,omitempty"`
	Receipt      string         `json:"receipt,omitempty"`
	AccountID    string         `json:"accountId,omitempty"`
	ProviderID   string         `json:"providerId,omitempty"`
	CredentialID string         `json:"credentialId,omitempty"`
	LocalID      string         `json:"localId,omitempty"`
	FocusKind    string         `json:"focusKind,omitempty"`
	CandidateID  string         `json:"candidateId,omitempty"`
	Filter       string         `json:"filter,omitempty"`
	Profile      string         `json:"profile,omitempty"`
	Force        bool           `json:"force,omitempty"`
	Values       map[string]any `json:"values,omitempty"`
}

var (
	ErrInvalidAction     = errors.New("invalid page action")
	ErrActionUnavailable = errors.New("page action unavailable")
)

// DispatchAction returns a document only for understood requests. A form error
// is handled by the host in place. An unknown ID must not acknowledge a click.
func (e *Engine) DispatchAction(ctx context.Context, actionID string, rawPayload json.RawMessage) (PageDocument, error) {
	e.ensureLoaded(ctx)
	var p actionPayload
	if len(rawPayload) > 0 && string(rawPayload) != "null" {
		if json.Unmarshal(rawPayload, &p) != nil {
			return PageDocument{}, ErrInvalidAction
		}
	}

	e.mu.RLock()
	simple, closed := e.hostCapabilities["ui.metric.selection"], e.closed
	e.mu.RUnlock()
	if closed || ctx.Err() != nil {
		return PageDocument{}, ErrActionUnavailable
	}
	if simple {
		return e.handleServiceAction(ctx, actionID, p)
	}
	if (e.host != nil && !e.loadedFlag.Load()) || !e.serviceMu.TryLock() {
		return PageDocument{}, ErrActionUnavailable
	}
	defer e.serviceMu.Unlock()

	switch actionID {
	case "banner.dismiss":
		e.setBanner(nil)

	case "keychain.importOnce":
		e.handleKeychainImportOnce(ctx, p)

	case "refresh.all":
		e.setBanner(nil)
		e.launchBackground(func(bgCtx context.Context) {
			e.RefreshAll(bgCtx)
		})

	case "codex.refresh":
		e.launchBackground(func(bgCtx context.Context) {
			e.RefreshCodex(bgCtx)
		})

	case "local.refresh":
		lid := p.LocalID
		if lid != "" {
			e.launchBackground(func(bgCtx context.Context) {
				e.RefreshSingleLocalSub(bgCtx, lid)
			})
		}

	case "edit.open":
		e.handleOpenEdit(p)

	case "edit.close":
		e.mu.Lock()
		e.editingTarget = nil
		e.banner = nil
		e.factorySwitchNote = ""
		e.factorySwitchNoteEn = ""
		e.mu.Unlock()

	case "factory.add", "factory.addLogin", "factory.importCurrent", "factory.select",
		"factory.remove", "factory.refresh", "factory.switchLocal", "factory.captureCurrent",
		"factory.bindLogin", "factory.cancelBind":
		e.handleFactoryAction(ctx, actionID, p)

	case "scan.localAPIs":
		e.handleScanLocalAPIs(ctx)

	case "scan.close":
		e.handleScanClose()

	case "scan.importURL":
		cid := p.CandidateID
		if cid == "" {
			cid = stringField(p.Values, "candidateId")
		}
		e.handleScanImportURL(ctx, cid, p.Values)

	case "focus.set":
		e.handleFocusSet(ctx, p)

	case "focus.next":
		e.handleFocusNext(ctx)

	case "view.alerts":
		e.setQuotaAlerts(ctx, p.Values)
	case "view.quotas":
		e.mu.Lock()
		e.showDirectory = false
		e.mu.Unlock()
	case "view.directory":
		e.mu.Lock()
		e.showDirectory = true
		e.mu.Unlock()
	case "view.setFilter":
		e.handleSetPageFilter(ctx, p.Filter)

	case "subscription.manage":
		e.handleManageSubscription(ctx, p.Values)

	case "provider.quickAdd":
		e.quickAdd(ctx, p.Values)

	case "provider.add":
		e.handleAddProvider(ctx, p.Values)

	case "provider.addKeys":
		pid := p.ProviderID
		if pid == "" {
			pid = stringField(p.Values, "providerId")
		}
		e.handleAddKeys(ctx, pid, p.Values)

	case "provider.edit":
		e.handleEditProvider(ctx, p.ProviderID, p.Values)

	case "provider.setAggregation":
		e.handleSetProviderAggregation(ctx, p.ProviderID, p.Values)

	case "provider.toggleExpand":
		e.handleToggleExpand(ctx, p.ProviderID)

	case "popover.provider.toggleExpand":
		e.handlePopoverToggleExpand(p.ProviderID)

	case "provider.refresh":
		pid := p.ProviderID
		e.launchBackground(func(bgCtx context.Context) {
			e.RefreshProvider(bgCtx, pid)
		})

	case "provider.delete":
		e.handleDeleteProvider(ctx, p.ProviderID, p.Values)

	case "credential.manage":
		e.handleManageCredential(ctx, p.ProviderID, p.CredentialID, p.Values)

	case "credential.edit":
		e.handleEditCredential(ctx, p.ProviderID, p.CredentialID, p.Values)
	default:
		return PageDocument{}, ErrInvalidAction
	}
	return e.RenderPage(), nil
}

// No Add may race Stop's Wait after the engine has closed.
func (e *Engine) launchBackground(fn func(context.Context)) {
	e.mu.Lock()
	if e.closed {
		e.mu.Unlock()
		return
	}
	runCtx := e.rootCtx
	if runCtx == nil {
		runCtx = context.Background()
	}
	e.wg.Add(1)
	e.mu.Unlock()
	go func() {
		defer e.wg.Done()
		if runCtx.Err() == nil {
			fn(runCtx)
		}
	}()
}

func (e *Engine) setBanner(b *statusBanner) {
	e.mu.Lock()
	e.banner = b
	e.mu.Unlock()
}

// Call with mu held. Older hosts use multi-key forms. Keep a draft invisible
// to concurrent refreshes until both the vault and metadata have committed.
func (e *Engine) commitLegacyLocked(ctx context.Context, draft store.State, providerID string, before, after map[string]string) bool {
	en := isEnglishLocale(e.locale)
	if after != nil {
		if err := store.SaveProviderSecrets(ctx, e.host, providerID, after); err != nil {
			e.banner = &statusBanner{Title: tr(en, "保存凭据失败", "Failed to Save Credentials"), Tone: "critical"}
			return false
		}
	}
	if e.commitServicesLocked(ctx, draft) {
		return true
	}
	e.banner = &statusBanner{Title: tr(en, "保存配置失败", "Failed to Save"), Tone: "critical"}
	if after != nil {
		rollback, cancel := context.WithTimeout(context.WithoutCancel(ctx), 2*time.Second)
		defer cancel()
		if err := store.SaveProviderSecrets(rollback, e.host, providerID, before); err != nil {
			e.banner.Title = tr(en, "保存中断，请重新打开后核对服务。", "Save interrupted. Reopen to check the service.")
		}
	}
	return false
}

func (e *Engine) retireProbeLocked(id string) {
	delete(e.credentialOrders, id)
	delete(e.busyCredIDs, id)
}

// Evidence belongs to one exact URL and credential, even when two keys
// display the same masked hint. Preserve only deliberate user choices.
func resetReadings(c *store.CredentialRecord) {
	*c = store.CredentialRecord{ID: c.ID, Label: c.Label, Enabled: c.Enabled, MaskedHint: c.MaskedHint, SelectedModel: c.SelectedModel, ConnectionState: "untested"}
}

func (e *Engine) handleFocusSet(ctx context.Context, p actionPayload) {
	e.mu.Lock()
	draft := cloneState(e.state)
	switch p.FocusKind {
	case "codex":
		draft.Focus = store.FocusTarget{Kind: "codex"}
	case "local":
		if p.LocalID != "" {
			draft.Focus = store.FocusTarget{
				Kind:    "local",
				LocalID: p.LocalID,
			}
		}
	case "provider", "credential":
		if p.ProviderID != "" {
			draft.Focus = store.FocusTarget{
				Kind:       "provider",
				ProviderID: p.ProviderID,
			}
		}
	}
	ok := e.commitLegacyLocked(ctx, draft, "", nil, nil)
	e.mu.Unlock()
	if !ok {
		return
	}
	e.pushAfterSyncPageAction()
}

func (e *Engine) handleFocusNext(ctx context.Context) {
	e.mu.Lock()
	draft := cloneState(e.state)
	var targets []store.FocusTarget
	if e.options.EnableCodex && isCodexVisible(e.state.Codex) {
		targets = append(targets, store.FocusTarget{Kind: "codex"})
	}
	for _, ls := range visibleLocalSubscriptions(e.state, e.options, isEnglishLocale(e.locale)) {
		targets = append(targets, store.FocusTarget{Kind: "local", LocalID: ls.ID})
	}
	for _, p := range e.state.Providers {
		if providerHasEnabledCredential(p) {
			targets = append(targets, store.FocusTarget{
				Kind:       "provider",
				ProviderID: p.ID,
			})
		}
	}
	if len(targets) == 0 {
		e.mu.Unlock()
		return
	}
	curIdx := -1
	for i, t := range targets {
		if sameFocusTarget(t, e.state.Focus) {
			curIdx = i
			break
		}
	}
	next := targets[(curIdx+1)%len(targets)]
	draft.Focus = next
	ok := e.commitLegacyLocked(ctx, draft, "", nil, nil)
	e.mu.Unlock()
	if !ok {
		return
	}
	e.pushAfterSyncPageAction()
}

func (e *Engine) handleSetPageFilter(ctx context.Context, raw string) {
	filter := strings.ToLower(strings.TrimSpace(raw))
	switch filter {
	case "attention", "periodic", "balance":
	default:
		filter = ""
	}
	e.mu.Lock()
	if e.state.PageFilter != filter {
		draft := cloneState(e.state)
		draft.PageFilter = filter
		e.commitLegacyLocked(ctx, draft, "", nil, nil)
	}
	e.mu.Unlock()
}

func (e *Engine) focusProvider(ctx context.Context, providerID string) {
	e.mu.Lock()
	draft := cloneState(e.state)
	pIdx := e.state.FindProviderByID(providerID)
	if pIdx < 0 {
		e.mu.Unlock()
		return
	}
	p := e.state.Providers[pIdx]
	if len(p.Credentials) == 0 {
		e.mu.Unlock()
		en := e.isEnglish()
		e.setBanner(&statusBanner{
			Title:   tr(en, "无法盯盘", "Cannot Pin"),
			Message: tr(en, "该服务下尚无可用 Key。", "No keys configured for this service."),
			Tone:    "warning",
		})
		return
	}
	draft.Focus = store.FocusTarget{
		Kind:       "provider",
		ProviderID: providerID,
	}
	providerName := p.Name
	keyCount := len(p.Credentials)
	ok := e.commitLegacyLocked(ctx, draft, "", nil, nil)
	e.mu.Unlock()
	if !ok {
		return
	}
	_ = keyCount
	_ = providerName
	e.setBanner(nil)
	e.pushLiveUpdates()
}

func providerHasEnabledCredential(p store.ProviderRecord) bool {
	for _, c := range p.Credentials {
		if c.Enabled {
			return true
		}
	}
	return false
}

func sameFocusTarget(a, b store.FocusTarget) bool {
	if a.Kind == "codex" && b.Kind == "codex" {
		return true
	}
	if a.Kind == "local" && b.Kind == "local" {
		return a.LocalID != "" && a.LocalID == b.LocalID
	}
	aIsProvider := a.Kind == "provider" || a.Kind == "credential"
	bIsProvider := b.Kind == "provider" || b.Kind == "credential"
	return aIsProvider && bIsProvider && a.ProviderID != "" && a.ProviderID == b.ProviderID
}

func (e *Engine) handleManageSubscription(ctx context.Context, values map[string]any) {
	target := strings.TrimSpace(stringField(values, "target"))
	op := strings.TrimSpace(stringField(values, "operation"))
	if op == "" {
		op = "focus"
	}

	if target == "codex" {
		switch op {
		case "focus":
			e.handleFocusSet(ctx, actionPayload{FocusKind: "codex"})
			e.setBanner(nil)
			e.pushLiveUpdates()
		case "refresh":
			e.setBanner(nil)
			e.launchBackground(func(bgCtx context.Context) {
				e.RefreshCodex(bgCtx)
				e.pushLiveUpdates()
			})
		default:
			en := e.isEnglish()
			e.setBanner(&statusBanner{
				Title:   tr(en, "提示", "Note"),
				Message: tr(en, "Codex 支持设为盯盘与刷新，可在插件设置中开关。", "Codex supports pinning and refresh; toggle it in Plugin Settings."),
				Tone:    "neutral",
			})
		}
		return
	}

	if strings.HasPrefix(target, "local:") {
		localID := strings.TrimPrefix(target, "local:")
		switch op {
		case "focus":
			e.handleFocusSet(ctx, actionPayload{FocusKind: "local", LocalID: localID})
			e.setBanner(nil)
			e.pushLiveUpdates()
		case "refresh":
			e.setBanner(nil)
			e.launchBackground(func(bgCtx context.Context) {
				e.RefreshSingleLocalSub(bgCtx, localID)
				e.pushLiveUpdates()
			})
		default:
			en := e.isEnglish()
			e.setBanner(&statusBanner{
				Title:   tr(en, "提示", "Note"),
				Message: tr(en, "本机只读订阅仅支持设为盯盘与刷新。", "Local read-only subscriptions support pinning and refresh."),
				Tone:    "neutral",
			})
		}
		return
	}

	var providerID, credID string
	if strings.HasPrefix(target, "cred:") {
		parts := strings.SplitN(strings.TrimPrefix(target, "cred:"), ":", 2)
		if len(parts) == 2 {
			providerID = parts[0]
			credID = parts[1]
		}
	} else if strings.HasPrefix(target, "provider:") {
		providerID = strings.TrimPrefix(target, "provider:")
	}
	if providerID == "" {
		e.setBanner(&statusBanner{Title: "未选择目标", Message: "请先选择要管理的订阅或 Key。", Tone: "warning"})
		return
	}

	switch op {
	case "deleteProvider":
		e.handleDeleteProvider(ctx, providerID, values)
		return
	case "deleteKey":
		if credID == "" {
			e.setBanner(&statusBanner{Title: "请选择具体 Key", Message: "删除单把 Key 时请从列表选择具体某把 Key，或选择「移除整个 API 服务」。", Tone: "warning"})
			return
		}
		e.deleteSingleCredential(ctx, providerID, credID)
		return
	case "refresh":
		e.setBanner(nil)
		e.launchBackground(func(bgCtx context.Context) {
			e.RefreshProvider(bgCtx, providerID)
			e.pushLiveUpdates()
		})
		return
	case "toggleBreakdown":
		e.mu.Lock()
		draft := cloneState(e.state)
		idx := draft.FindProviderByID(providerID)
		if idx < 0 {
			e.mu.Unlock()
			return
		}
		draft.Providers[idx].ShowKeyBreakdown = !draft.Providers[idx].ShowKeyBreakdown
		ok := e.commitLegacyLocked(ctx, draft, "", nil, nil)
		e.mu.Unlock()
		if ok {
			e.pushLiveUpdates()
		}
		return
	case "focus":
		e.focusProvider(ctx, providerID)
		return
	case "verify":
		if credID == "" {
			en := e.isEnglish()
			e.setBanner(&statusBanner{
				Title:   tr(en, "请选择具体 Key", "Select a Key"),
				Message: tr(en, "请从列表选择具体的一把 Key 后再验证调用。", "Select a specific key from the list before verifying."),
				Tone:    "warning",
			})
			return
		}
		verifyVals := map[string]any{"operation": "verify"}
		if m := strings.TrimSpace(stringField(values, "manualModel")); m != "" {
			verifyVals["manualModel"] = m
		}
		e.handleManageCredential(ctx, providerID, credID, verifyVals)
		return
	default:
		rename := strings.TrimSpace(stringField(values, "renameProvider"))
		editURL := strings.TrimSpace(stringField(values, "editBaseURL"))
		if rename != "" || editURL != "" {
			e.mu.RLock()
			idx := e.state.FindProviderByID(providerID)
			var curName, curURL string
			if idx >= 0 {
				curName = e.state.Providers[idx].Name
				curURL = e.state.Providers[idx].BaseURL
			}
			e.mu.RUnlock()
			if rename == "" {
				rename = curName
			}
			if editURL == "" {
				editURL = curURL
			}
			e.handleEditProvider(ctx, providerID, map[string]any{
				"name":    rename,
				"baseURL": editURL,
			})
		}
		if credID != "" {
			credVals := map[string]any{"operation": "save"}
			if v, ok := values["enabled"].(bool); ok {
				credVals["enabled"] = v
			}
			if m := strings.TrimSpace(stringField(values, "manualModel")); m != "" {
				credVals["manualModel"] = m
			}
			e.handleManageCredential(ctx, providerID, credID, credVals)
		}
	}
}

func (e *Engine) handleAddProvider(ctx context.Context, values map[string]any) {
	nameRaw := stringField(values, "name")
	urlRaw := stringField(values, "baseURL")
	singleKey := stringField(values, "apiKey")
	extraKeys := stringField(values, "extraKeys")
	modelRaw := stringField(values, "selectedModel")

	en := e.isEnglish()
	// Enforce explicit user naming for every URL!
	name, err := store.ValidateProviderName(nameRaw)
	if err != nil {
		e.setBanner(&statusBanner{Title: tr(en, "无法添加服务", "Cannot Add Service"), Message: err.Error(), Tone: "warning"})
		return
	}
	baseURL, proto, err := store.NormalizeBaseURL(urlRaw)
	if err != nil {
		e.setBanner(&statusBanner{Title: tr(en, "API 地址无效", "Invalid API URL"), Message: apiAddressMessage(err, en), Tone: "warning"})
		return
	}
	selectedModel, err := store.ValidateOptionalModel(modelRaw)
	if err != nil {
		e.setBanner(&statusBanner{Title: tr(en, "模型名称无效", "Invalid Model"), Message: err.Error(), Tone: "warning"})
		return
	}
	keys, dupInBatch, err := store.ParseAPIKeys(singleKey, extraKeys)
	if err != nil {
		e.setBanner(&statusBanner{Title: tr(en, "API Key 无效", "Invalid API Key"), Message: err.Error(), Tone: "warning"})
		return
	}

	e.mu.RLock()
	existingIdx := e.state.FindProviderByURL(baseURL, proto)
	totalKeys := e.state.TotalCredentialCount()
	providerCount := len(e.state.Providers)
	var existingProvider store.ProviderRecord
	if existingIdx >= 0 {
		existingProvider = e.state.Providers[existingIdx]
	}
	e.mu.RUnlock()

	// If URL already exists, append unique keys into that URL's pool (preserving existing user name).
	if existingIdx >= 0 {
		e.appendKeysToProvider(ctx, existingProvider.ID, keys, selectedModel, dupInBatch, true)
		return
	}

	if providerCount >= store.MaxProviders {
		e.setBanner(&statusBanner{
			Title:   tr(en, "已达服务数量上限", "Service Limit Reached"),
			Message: tr(en, fmt.Sprintf("最多支持 %d 个独立服务。", store.MaxProviders), fmt.Sprintf("Up to %d services are supported.", store.MaxProviders)),
			Tone:    "warning",
		})
		return
	}
	if totalKeys+len(keys) > store.MaxTotalKeys {
		e.setBanner(&statusBanner{
			Title:   tr(en, "Key 总数超出上限", "Key Limit Reached"),
			Message: tr(en, fmt.Sprintf("全部服务最多保存 %d 把 Key。", store.MaxTotalKeys), fmt.Sprintf("Up to %d keys total are supported.", store.MaxTotalKeys)),
			Tone:    "warning",
		})
		return
	}

	providerID := store.NewID()
	nowISO := e.now().UTC().Format(time.RFC3339)
	creds := make([]store.CredentialRecord, 0, len(keys))
	secretMap := make(map[string]string, len(keys))
	for i, rawKey := range keys {
		cid := store.NewID()
		creds = append(creds, store.CredentialRecord{
			ID:              cid,
			Label:           fmt.Sprintf("Key %d", i+1),
			MaskedHint:      store.MaskAPIKey(rawKey),
			Enabled:         true,
			SelectedModel:   selectedModel,
			ConnectionState: "untested",
		})
		secretMap[cid] = rawKey
	}

	newProvider := store.ProviderRecord{
		ID:          providerID,
		Name:        name,
		BaseURL:     baseURL,
		Protocol:    proto,
		Expanded:    len(creds) > 1,
		CreatedAt:   nowISO,
		Credentials: creds,
	}

	e.mu.Lock()
	draft := cloneState(e.state)
	draft.Providers = append(draft.Providers, newProvider)
	saved := e.commitLegacyLocked(ctx, draft, providerID, nil, secretMap)
	if saved {
		e.clearScanSessionLocked()
	}
	e.mu.Unlock()
	if !saved {
		return
	}
	if dupInBatch > 0 {
		e.setBanner(&statusBanner{
			Title: tr(en, "已添加服务", "Service Added"),
			Message: tr(
				en,
				fmt.Sprintf("已添加「%s」（%d 把 Key，已跳过 %d 把重复）。", name, len(creds), dupInBatch),
				fmt.Sprintf("Added %s (%d keys, %d duplicate skipped).", name, len(creds), dupInBatch),
			),
			Tone: "success",
		})
	} else {
		e.setBanner(nil)
	}
	if e.host != nil {
		e.host.Log("info", fmt.Sprintf("已添加服务「%s」（%d 把 Key）", name, len(creds)))
	}
	e.pushLiveUpdates()

	e.launchBackground(func(bgCtx context.Context) {
		e.RefreshProvider(bgCtx, providerID)
	})
}

func (e *Engine) handleAddKeys(ctx context.Context, providerID string, values map[string]any) {
	singleKey := stringField(values, "apiKey")
	extraKeys := stringField(values, "extraKeys")
	modelRaw := stringField(values, "selectedModel")

	en := e.isEnglish()
	selectedModel, err := store.ValidateOptionalModel(modelRaw)
	if err != nil {
		e.setBanner(&statusBanner{Title: tr(en, "模型名称无效", "Invalid Model"), Message: err.Error(), Tone: "warning"})
		return
	}
	keys, dupInBatch, err := store.ParseAPIKeys(singleKey, extraKeys)
	if err != nil {
		e.setBanner(&statusBanner{Title: tr(en, "API Key 无效", "Invalid API Key"), Message: err.Error(), Tone: "warning"})
		return
	}
	e.appendKeysToProvider(ctx, providerID, keys, selectedModel, dupInBatch, false)
}

func (e *Engine) appendKeysToProvider(
	ctx context.Context,
	providerID string,
	incomingKeys []string,
	selectedModel string,
	dupInBatch int,
	mergedBySameURL bool,
) {
	en := e.isEnglish()
	e.mu.RLock()
	pIdx := e.state.FindProviderByID(providerID)
	if pIdx < 0 {
		e.mu.RUnlock()
		e.setBanner(&statusBanner{
			Title:   tr(en, "服务不存在", "Service Not Found"),
			Message: tr(en, "目标服务已被移除。", "This service was removed."),
			Tone:    "warning",
		})
		return
	}
	provider := e.state.Providers[pIdx]
	provider.Credentials = append([]store.CredentialRecord(nil), provider.Credentials...)
	totalKeys := e.state.TotalCredentialCount()
	e.mu.RUnlock()

	existingSecrets, err := store.LoadProviderSecrets(ctx, e.host, providerID)
	if err != nil {
		e.setBanner(&statusBanner{Title: tr(en, "读取凭据失败", "Failed to Load Credentials"), Message: err.Error(), Tone: "critical"})
		return
	}
	existingValues := make(map[string]struct{}, len(existingSecrets))
	for _, v := range existingSecrets {
		existingValues[v] = struct{}{}
	}

	var uniqueNew []string
	dupExisting := 0
	for _, k := range incomingKeys {
		if _, exists := existingValues[k]; exists {
			dupExisting++
			continue
		}
		uniqueNew = append(uniqueNew, k)
	}
	if len(uniqueNew) == 0 {
		e.setBanner(&statusBanner{
			Title:   tr(en, "无新增 Key", "No New Keys"),
			Message: tr(en, fmt.Sprintf("「%s」已包含这些 Key。", provider.Name), fmt.Sprintf("%s already contains these keys.", provider.Name)),
			Tone:    "warning",
		})
		return
	}
	if len(provider.Credentials)+len(uniqueNew) > store.MaxKeysPerProvider {
		e.setBanner(&statusBanner{
			Title: tr(en, "超出单服务上限", "Key Limit Reached"),
			Message: tr(
				en,
				fmt.Sprintf("「%s」最多保存 %d 把 Key，还可新增 %d 把。", provider.Name, store.MaxKeysPerProvider, max(0, store.MaxKeysPerProvider-len(provider.Credentials))),
				fmt.Sprintf("%s allows up to %d keys (%d remaining).", provider.Name, store.MaxKeysPerProvider, max(0, store.MaxKeysPerProvider-len(provider.Credentials))),
			),
			Tone: "warning",
		})
		return
	}
	if totalKeys+len(uniqueNew) > store.MaxTotalKeys {
		e.setBanner(&statusBanner{
			Title:   tr(en, "Key 总数超出上限", "Total Key Limit Reached"),
			Message: tr(en, fmt.Sprintf("全部服务最多保存 %d 把 Key。", store.MaxTotalKeys), fmt.Sprintf("Up to %d keys total are supported.", store.MaxTotalKeys)),
			Tone:    "warning",
		})
		return
	}

	nextNum := store.NextKeyNumber(provider.Credentials)
	newCreds := make([]store.CredentialRecord, 0, len(uniqueNew))
	updatedSecrets := make(map[string]string, len(existingSecrets)+len(uniqueNew))
	for k, v := range existingSecrets {
		updatedSecrets[k] = v
	}
	for i, rawKey := range uniqueNew {
		cid := store.NewID()
		newCreds = append(newCreds, store.CredentialRecord{
			ID:              cid,
			Label:           fmt.Sprintf("Key %d", nextNum+i),
			MaskedHint:      store.MaskAPIKey(rawKey),
			Enabled:         true,
			SelectedModel:   selectedModel,
			ConnectionState: "untested",
		})
		updatedSecrets[cid] = rawKey
	}

	e.mu.Lock()
	draft := cloneState(e.state)
	pIdx = draft.FindProviderByID(providerID)
	if pIdx < 0 {
		e.mu.Unlock()
		return
	}
	p := &draft.Providers[pIdx]
	p.Credentials = append(p.Credentials, newCreds...)
	p.Expanded = true
	providerName := p.Name
	saved := e.commitLegacyLocked(ctx, draft, providerID, existingSecrets, updatedSecrets)
	e.mu.Unlock()
	if !saved {
		return
	}
	totalDups := dupInBatch + dupExisting
	if mergedBySameURL || totalDups > 0 {
		var msgZH, msgEN string
		if mergedBySameURL {
			msgZH = fmt.Sprintf("相同地址，已将 %d 把新 Key 合并至「%s」", len(newCreds), providerName)
			msgEN = fmt.Sprintf("Same URL detected; merged %d new keys into %s", len(newCreds), providerName)
		} else {
			msgZH = fmt.Sprintf("已为「%s」追加 %d 把 Key", providerName, len(newCreds))
			msgEN = fmt.Sprintf("Added %d keys to %s", len(newCreds), providerName)
		}
		if totalDups > 0 {
			msgZH += fmt.Sprintf("（跳过 %d 把重复）", totalDups)
			msgEN += fmt.Sprintf(" (%d duplicate skipped)", totalDups)
		}
		e.setBanner(&statusBanner{
			Title:   tr(en, "已更新 Key 池", "Keys Updated"),
			Message: tr(en, msgZH+"。", msgEN+"."),
			Tone:    "success",
		})
	} else {
		e.setBanner(nil)
	}
	e.pushLiveUpdates()

	e.launchBackground(func(bgCtx context.Context) {
		ids := make([]string, 0, len(newCreds))
		for _, c := range newCreds {
			ids = append(ids, c.ID)
		}
		e.refreshProviderWithMode(bgCtx, providerID, false, ids...)
	})
}

func (e *Engine) handleEditProvider(ctx context.Context, providerID string, values map[string]any) {
	en := e.isEnglish()
	name, err := store.ValidateProviderName(stringField(values, "name"))
	if err != nil {
		e.setBanner(&statusBanner{Title: tr(en, "名称无效", "Invalid Name"), Message: err.Error(), Tone: "warning"})
		return
	}
	baseURL, proto, err := store.NormalizeBaseURL(stringField(values, "baseURL"))
	if err != nil {
		e.setBanner(&statusBanner{Title: tr(en, "API 地址无效", "Invalid API URL"), Message: apiAddressMessage(err, en), Tone: "warning"})
		return
	}

	urlChanged := false
	e.mu.Lock()
	draft := cloneState(e.state)
	pIdx := e.state.FindProviderByID(providerID)
	if pIdx < 0 {
		e.mu.Unlock()
		return
	}
	for i, other := range e.state.Providers {
		if i != pIdx && store.SameCanonicalURL(other.BaseURL, baseURL) {
			e.mu.Unlock()
			e.setBanner(&statusBanner{
				Title:   tr(en, "地址冲突", "URL Conflict"),
				Message: tr(en, fmt.Sprintf("该 URL 已被「%s」使用。", other.Name), fmt.Sprintf("This URL is already used by %s.", other.Name)),
				Tone:    "warning",
			})
			return
		}
	}
	target := &draft.Providers[pIdx]
	target.Name = name
	if target.BaseURL != baseURL || target.Protocol != proto {
		urlChanged = true
		target.BaseURL = baseURL
		target.Protocol = proto
		// Clear stale catalog/quota/invocation evidence after URL change.
		for i := range target.Credentials {
			c := &target.Credentials[i]
			resetReadings(c)
		}
	}
	ok := e.commitLegacyLocked(ctx, draft, "", nil, nil)
	if ok && urlChanged {
		for _, c := range target.Credentials {
			e.retireProbeLocked(c.ID)
		}
	}
	e.mu.Unlock()
	if !ok {
		return
	}
	e.setBanner(nil)
	e.pushLiveUpdates()

	if urlChanged {
		e.launchBackground(func(bgCtx context.Context) {
			e.RefreshProvider(bgCtx, providerID)
		})
	}
}

func (e *Engine) handleSetProviderAggregation(ctx context.Context, providerID string, values map[string]any) {
	rawMode := strings.ToLower(strings.TrimSpace(stringField(values, "mode")))
	var mode string
	switch rawMode {
	case "shared":
		mode = store.QuotaAggShared
	case "sum":
		mode = store.QuotaAggSum
	default:
		mode = store.QuotaAggAuto
	}

	e.mu.Lock()
	draft := cloneState(e.state)
	pIdx := e.state.FindProviderByID(providerID)
	if pIdx < 0 {
		e.mu.Unlock()
		return
	}
	draft.Providers[pIdx].QuotaAggregation = mode
	ok := e.commitLegacyLocked(ctx, draft, "", nil, nil)
	if ok && mode == store.QuotaAggShared {
		delete(e.popoverExpandedProviders, providerID)
	}
	e.mu.Unlock()
	if !ok {
		return
	}
	e.setBanner(nil)
	e.pushLiveUpdates()
}

func (e *Engine) handleToggleExpand(ctx context.Context, providerID string) {
	e.mu.Lock()
	draft := cloneState(e.state)
	if idx := e.state.FindProviderByID(providerID); idx >= 0 {
		draft.Providers[idx].Expanded = !e.state.Providers[idx].Expanded
	}
	ok := e.commitLegacyLocked(ctx, draft, "", nil, nil)
	e.mu.Unlock()
	if !ok {
		return
	}
	e.pushLiveUpdates()
}

func (e *Engine) handlePopoverToggleExpand(providerID string) {
	if strings.TrimSpace(providerID) == "" {
		return
	}
	e.mu.Lock()
	if e.state.FindProviderByID(providerID) < 0 {
		e.mu.Unlock()
		return
	}
	if e.popoverExpandedProviders == nil {
		e.popoverExpandedProviders = make(map[string]bool)
	}
	if e.popoverExpandedProviders[providerID] {
		delete(e.popoverExpandedProviders, providerID)
	} else {
		e.popoverExpandedProviders[providerID] = true
	}
	e.mu.Unlock()
	e.invalidateUI("popover", false)
}

func (e *Engine) snapshotPopoverExpandedLocked() map[string]bool {
	if len(e.popoverExpandedProviders) == 0 {
		return nil
	}
	out := make(map[string]bool, len(e.popoverExpandedProviders))
	for id, expanded := range e.popoverExpandedProviders {
		if expanded {
			out[id] = true
		}
	}
	return out
}

func (e *Engine) handleDeleteProvider(ctx context.Context, providerID string, values map[string]any) {
	if confirmed, _ := values["confirm"].(bool); !confirmed {
		return
	}
	e.removeLegacyCredential(ctx, providerID, "")
}

func (e *Engine) handleManageCredential(ctx context.Context, providerID, credID string, values map[string]any) {
	op := stringField(values, "operation")
	if op == "" {
		op = "save"
	}

	if op == "delete" {
		e.deleteSingleCredential(ctx, providerID, credID)
		return
	}

	manualModel, err := store.ValidateOptionalModel(stringField(values, "manualModel"))
	if err != nil {
		en := e.isEnglish()
		e.setBanner(&statusBanner{Title: tr(en, "模型名称无效", "Invalid Model"), Message: err.Error(), Tone: "warning"})
		return
	}
	chosenModel, err := store.ValidateOptionalModel(stringField(values, "selectedModel"))
	if err != nil {
		return
	}
	finalModel := chosenModel
	if manualModel != "" {
		finalModel = manualModel
	}
	enabledProvided := false
	enabledVal := true
	if v, ok := values["enabled"].(bool); ok {
		enabledProvided = true
		enabledVal = v
	}

	e.mu.Lock()
	draft := cloneState(e.state)
	pIdx := e.state.FindProviderByID(providerID)
	if pIdx < 0 {
		e.mu.Unlock()
		return
	}
	cIdx := findCredIndex(e.state.Providers[pIdx].Credentials, credID)
	if cIdx < 0 {
		e.mu.Unlock()
		return
	}
	target := &draft.Providers[pIdx].Credentials[cIdx]
	if enabledProvided {
		target.Enabled = enabledVal
	}
	if finalModel != "" && finalModel != target.SelectedModel {
		target.SelectedModel = finalModel
		// Do not reuse mismatched invocation evidence after switching model.
		target.InvocationState = ""
		target.InvocationModel = ""
		target.InvocationDetail = ""
		target.InvocationCheckedAt = ""
	}
	if op == "focus" {
		draft.Focus = store.FocusTarget{
			Kind:       "provider",
			ProviderID: providerID,
		}
	}
	credLabel := target.Label
	providerName := e.state.Providers[pIdx].Name
	keyCount := len(e.state.Providers[pIdx].Credentials)
	ok := e.commitLegacyLocked(ctx, draft, "", nil, nil)
	if ok && !target.Enabled {
		e.retireProbeLocked(credID)
	}
	e.mu.Unlock()
	if !ok {
		return
	}

	switch op {
	case "focus":
		_ = keyCount
		_ = providerName
		e.setBanner(nil)
		e.pushLiveUpdates()
	case "refresh":
		e.setBanner(nil)
		e.launchBackground(func(bgCtx context.Context) {
			e.refreshProviderWithMode(bgCtx, providerID, false, credID)
			e.pushLiveUpdates()
		})
	case "verify":
		detail, ok := e.VerifyCredential(ctx, providerID, credID)
		en := e.isEnglish()
		if ok {
			e.setBanner(&statusBanner{
				Title:   tr(en, "验证通过", "Verified"),
				Message: fmt.Sprintf("%s · %s: %s", providerName, credLabel, detail),
				Tone:    "success",
			})
		} else {
			e.setBanner(&statusBanner{
				Title:   tr(en, "验证失败", "Verification Failed"),
				Message: fmt.Sprintf("%s · %s: %s", providerName, credLabel, detail),
				Tone:    "warning",
			})
		}
		e.pushLiveUpdates()
	default:
		e.setBanner(nil)
		e.pushLiveUpdates()
	}
}

func (e *Engine) deleteSingleCredential(ctx context.Context, providerID, credID string) {
	if credID != "" {
		e.removeLegacyCredential(ctx, providerID, credID)
	}
}

// Older hosts do not have undo. Keep credentials intact until metadata commits
// and restore the old record if the vault refuses the removal.
func (e *Engine) removeLegacyCredential(ctx context.Context, providerID, credID string) {
	e.mu.Lock()
	next := cloneState(e.state)
	idx := next.FindProviderByID(providerID)
	if idx < 0 || ctx.Err() != nil {
		e.mu.Unlock()
		return
	}
	var secrets map[string]string
	if credID == "" {
		next.Providers = append(next.Providers[:idx], next.Providers[idx+1:]...)
		if isProviderFocused(next.Focus, providerID) {
			next.Focus = store.FocusTarget{Kind: "codex"}
		}
	} else {
		creds := next.Providers[idx].Credentials
		ci := findCredIndex(creds, credID)
		if ci < 0 {
			e.mu.Unlock()
			return
		}
		var err error
		secrets, err = store.LoadProviderSecrets(ctx, e.host, providerID)
		if err != nil {
			e.mu.Unlock()
			return
		}
		delete(secrets, credID)
		next.Providers[idx].Credentials = append(creds[:ci], creds[ci+1:]...)
	}
	before := e.state
	if !e.commitServicesLocked(ctx, next) {
		e.mu.Unlock()
		return
	}
	if err := store.SaveProviderSecrets(ctx, e.host, providerID, secrets); err != nil {
		rollback, cancel := context.WithTimeout(context.WithoutCancel(ctx), 2*time.Second)
		before.ServiceRevision = e.state.ServiceRevision
		e.commitServicesLocked(rollback, before)
		cancel()
		e.mu.Unlock()
		return
	}
	if credID == "" {
		if e.editingTarget != nil && e.editingTarget.Kind == "provider" && e.editingTarget.ProviderID == providerID {
			e.editingTarget = nil
		}
		delete(e.popoverExpandedProviders, providerID)
	}
	e.banner = nil
	e.mu.Unlock()
	e.pushLiveUpdates()
}

func (e *Engine) handleOpenEdit(p actionPayload) {
	kind := strings.TrimSpace(p.FocusKind)
	var next *editTarget
	switch kind {
	case "codex":
		next = &editTarget{Kind: "codex"}
	case "local":
		if strings.TrimSpace(p.LocalID) != "" {
			next = &editTarget{Kind: "local", LocalID: strings.TrimSpace(p.LocalID)}
		}
	case "provider":
		if strings.TrimSpace(p.ProviderID) != "" {
			next = &editTarget{Kind: "provider", ProviderID: strings.TrimSpace(p.ProviderID)}
		}
	}
	e.mu.Lock()
	e.editingTarget = next
	e.banner = nil
	e.factorySwitchNote = ""
	e.factorySwitchNoteEn = ""
	e.mu.Unlock()
}

// handleEditCredential updates a single API key's label, encrypted secret value, enabled toggle,
// or performs verification / deletion from the dedicated subscription edit page.
func (e *Engine) handleEditCredential(ctx context.Context, providerID, credID string, values map[string]any) {
	en := e.isEnglish()
	op := strings.TrimSpace(stringField(values, "operation"))
	if op == "" {
		op = "save"
	}
	if op == "delete" {
		e.deleteSingleCredential(ctx, providerID, credID)
		return
	}

	newLabelRaw := strings.TrimSpace(stringField(values, "label"))
	if newLabelRaw != "" && len(newLabelRaw) > store.MaxNameBytes {
		e.setBanner(&statusBanner{
			Title:   tr(en, "名称过长", "Name Too Long"),
			Message: tr(en, "Key 名称长度超出限制。", "Key label exceeds maximum length."),
			Tone:    "warning",
		})
		return
	}

	newKeyRaw := strings.TrimSpace(stringField(values, "newApiKey"))
	var replacementKey string
	if newKeyRaw != "" {
		parsed, _, err := store.ParseAPIKeys(newKeyRaw, "")
		if err != nil || len(parsed) != 1 || strings.ContainsAny(newKeyRaw, "\r\n") {
			msg := tr(en, "请输入有效的 API Key。", "Please enter a valid API Key.")
			if err != nil {
				msg = err.Error()
			}
			e.setBanner(&statusBanner{
				Title:   tr(en, "API Key 无效", "Invalid API Key"),
				Message: msg,
				Tone:    "warning",
			})
			return
		}
		replacementKey = parsed[0]
	}

	enabledProvided := false
	enabledVal := true
	if v, ok := values["enabled"].(bool); ok {
		enabledProvided = true
		enabledVal = v
	}

	var prevSecrets, updatedSecrets map[string]string
	keyReplaced := false
	if replacementKey != "" {
		existingSecrets, err := store.LoadProviderSecrets(ctx, e.host, providerID)
		if err != nil {
			e.setBanner(&statusBanner{
				Title:   tr(en, "读取凭据失败", "Failed to Load Credentials"),
				Message: err.Error(),
				Tone:    "critical",
			})
			return
		}
		for existingCID, existingVal := range existingSecrets {
			if existingCID != credID && existingVal == replacementKey {
				e.setBanner(&statusBanner{
					Title:   tr(en, "Key 重复", "Duplicate Key"),
					Message: tr(en, "该服务下已存在相同的 API Key。", "This API key already exists under this service."),
					Tone:    "warning",
				})
				return
			}
		}
		prevSecrets = make(map[string]string, len(existingSecrets))
		updatedSecrets = make(map[string]string, len(existingSecrets)+1)
		for k, v := range existingSecrets {
			prevSecrets[k] = v
			updatedSecrets[k] = v
		}
		updatedSecrets[credID] = replacementKey
		keyReplaced = true
	}

	e.mu.Lock()
	pIdx := e.state.FindProviderByID(providerID)
	if pIdx < 0 {
		e.mu.Unlock()
		return
	}
	cIdx := findCredIndex(e.state.Providers[pIdx].Credentials, credID)
	if cIdx < 0 {
		e.mu.Unlock()
		return
	}
	draft := cloneState(e.state)
	target := &draft.Providers[pIdx].Credentials[cIdx]
	if newLabelRaw != "" {
		target.Label = newLabelRaw
	}
	if enabledProvided {
		target.Enabled = enabledVal
	}
	if keyReplaced {
		target.MaskedHint = store.MaskAPIKey(replacementKey)
		resetReadings(target)
	} else if enabledProvided && enabledVal {
		target.ConsecutiveFailures = 0
		target.BackoffUntil = ""
	}
	credLabel := target.Label
	providerName := e.state.Providers[pIdx].Name
	saved := e.commitLegacyLocked(ctx, draft, providerID, prevSecrets, updatedSecrets)
	if saved && (keyReplaced || !target.Enabled) {
		e.retireProbeLocked(credID)
	}
	e.mu.Unlock()
	if !saved {
		return
	}
	if op == "verify" {
		detail, ok := e.VerifyCredential(ctx, providerID, credID)
		if ok {
			e.setBanner(&statusBanner{
				Title:   tr(en, "验证通过", "Verified"),
				Message: fmt.Sprintf("%s · %s: %s", providerName, credLabel, detail),
				Tone:    "success",
			})
		} else {
			e.setBanner(&statusBanner{
				Title:   tr(en, "验证失败", "Verification Failed"),
				Message: fmt.Sprintf("%s · %s: %s", providerName, credLabel, detail),
				Tone:    "warning",
			})
		}
		e.pushLiveUpdates()
		return
	}

	e.setBanner(nil)
	e.pushLiveUpdates()
	if keyReplaced {

		e.launchBackground(func(bgCtx context.Context) {
			e.refreshProviderWithMode(bgCtx, providerID, false, credID)
			e.pushLiveUpdates()
		})
	}
}

// MARK: - Helpers

func findCredIndex(creds []store.CredentialRecord, credID string) int {
	for i := range creds {
		if creds[i].ID == credID {
			return i
		}
	}
	return -1
}

func stringField(values map[string]any, key string) string {
	if values == nil {
		return ""
	}
	v, ok := values[key]
	if !ok || v == nil {
		return ""
	}
	if s, ok := v.(string); ok {
		return s
	}
	return fmt.Sprintf("%v", v)
}

func toConfigProtocol(proto string) config.Protocol {
	switch proto {
	case store.ProtocolAnthropic:
		return config.ProtocolAnthropic
	case store.ProtocolGemini:
		return config.ProtocolGemini
	default:
		return config.ProtocolOpenAI
	}
}

func convertProtoQuotas(raw []*gatewayv1.QuotaMetric) []store.QuotaItem {
	out := make([]store.QuotaItem, 0, len(raw))
	for _, m := range raw {
		if m == nil {
			continue
		}
		amt, ok := reading.Number(m.GetAmountDecimal())
		if !ok {
			continue
		}
		item := store.QuotaItem{
			Currency: m.GetCurrency(),
			Scope:    m.GetScope(), ResetAt: reading.Timestamp(m.GetResetAt()),
			Unit:   m.GetUnit(),
			Amount: amt,
		}
		switch m.GetKind() {
		case gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_REMAINING_PERCENT:
			// Preserve source semantics in the probe, never copy request counts into a plan.
			if isRequestCounter(m.GetScope()) || amt < 0 || amt > 100 {
				continue
			}
			item.Kind = store.QuotaKindPercent
			item.Window = protoWindowName(m.GetWindow())
			if item.Window == "" {
				continue
			}
		case gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY:
			item.Kind = store.QuotaKindMoney
		case gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_POINTS:
			item.Kind = store.QuotaKindPoints
		case gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_QUANTITY:
			item.Kind = store.QuotaKindQuantity
		default:
			continue
		}
		out = append(out, item)
	}
	return out
}

func quotaScopeFromProbe(baseURL string, resp *gatewayv1.ProbeSourceResponse) string {
	if metrics := resp.GetQuota(); len(metrics) == 1 && metrics[0].GetScope() == store.QuotaScopeAccount {
		return store.QuotaScopeAccount
	}
	backend, endpointPath := resp.GetQuotaBackend(), resp.GetQuotaEndpointPath()
	if inferred := store.InferQuotaScopeFromURL(baseURL); inferred != "" {
		return inferred
	}
	ep := strings.ToLower(strings.TrimSpace(endpointPath))
	switch {
	case strings.HasSuffix(ep, "/api/user/self"):
		return store.QuotaScopeAccount
	case strings.HasSuffix(ep, "/api/usage/token"),
		strings.HasSuffix(ep, "/api/usage/token/"),
		strings.HasSuffix(ep, "/api/open/usage/token"),
		strings.HasSuffix(ep, "/api/open/usage/token/"),
		strings.HasSuffix(ep, "/api/token/usage"):
		return store.QuotaScopeKey
	}
	switch backend {
	case gatewayv1.QuotaBackend_QUOTA_BACKEND_OPENAI_OFFICIAL,
		gatewayv1.QuotaBackend_QUOTA_BACKEND_MINIMAX_TOKEN_PLAN,
		gatewayv1.QuotaBackend_QUOTA_BACKEND_OPENCODE_GO_USAGE:
		return store.QuotaScopeAccount
	case gatewayv1.QuotaBackend_QUOTA_BACKEND_NEW_API_TOKEN_USAGE,
		gatewayv1.QuotaBackend_QUOTA_BACKEND_SUB2_API_USAGE:
		return store.QuotaScopeKey
	}
	return ""
}

func protoWindowName(w gatewayv1.QuotaWindow) string {
	switch w {
	case gatewayv1.QuotaWindow_QUOTA_WINDOW_FIVE_HOUR:
		return "fiveHour"
	case gatewayv1.QuotaWindow_QUOTA_WINDOW_SEVEN_DAY:
		return "sevenDay"
	case gatewayv1.QuotaWindow_QUOTA_WINDOW_MONTHLY:
		return "monthly"
	case gatewayv1.QuotaWindow_QUOTA_WINDOW_DAILY:
		return "daily"
	case gatewayv1.QuotaWindow_QUOTA_WINDOW_OVERALL:
		return "overall"
	default:
		return ""
	}
}

func apiAddressMessage(err error, en bool) string {
	var policy endpoint.Error
	if errors.As(err, &policy) {
		return policy.Message(en)
	}
	return err.Error()
}

func formatProbeError(code, message string) string {
	switch code {
	case "auth_failed", "unauthorized", "invalid_api_key":
		return "Key 鉴权失败，请检查 Key 是否有效"
	case "forbidden":
		return "权限不足（403）"
	case "rate_limited":
		return "触发限流（429），稍后重试"
	case "timeout":
		return "请求超时"
	case "network_error", "network_unavailable", "unreachable":
		return "无法连接到服务地址"
	case "quota_unavailable":
		return "额度暂不可用，请刷新重试"
	case "invalid_quota_response":
		return "额度接口返回格式无法识别"
	case "model_not_found":
		return "所选模型不可用"
	default:
		if strings.TrimSpace(message) != "" {
			return message
		}
		if code != "" {
			return code
		}
		return "读取失败"
	}
}

func cloneState(st store.State) store.State {
	return cloneStateInternal(st, true)
}

func cloneStateSummary(st store.State) store.State {
	return cloneStateInternal(st, false)
}

func cloneStateInternal(st store.State, includeModels bool) store.State {
	cp := st
	// Removed entries are immutable until restored.
	cp.RemovedServices = append([]store.RemovedService(nil), st.RemovedServices...)
	cp.Factory = st.Factory.Clone()
	if st.Codex.FiveHourPercent != nil {
		v := *st.Codex.FiveHourPercent
		cp.Codex.FiveHourPercent = &v
	}
	if st.Codex.SevenDayPercent != nil {
		v := *st.Codex.SevenDayPercent
		cp.Codex.SevenDayPercent = &v
	}
	if st.Codex.MonthlyPercent != nil {
		v := *st.Codex.MonthlyPercent
		cp.Codex.MonthlyPercent = &v
	}
	cp.Codex.HistoryFiveHour = append([]float64(nil), st.Codex.HistoryFiveHour...)
	cp.Codex.HistoryFiveHourAt = append([]string(nil), st.Codex.HistoryFiveHourAt...)
	cp.Codex.HistorySevenDay = append([]float64(nil), st.Codex.HistorySevenDay...)
	cp.Codex.HistorySevenDayAt = append([]string(nil), st.Codex.HistorySevenDayAt...)
	cp.Codex.HistoryMonthly = append([]float64(nil), st.Codex.HistoryMonthly...)
	cp.Codex.HistoryMonthlyAt = append([]string(nil), st.Codex.HistoryMonthlyAt...)
	cp.LocalSubs = make([]store.LocalSubSnapshot, len(st.LocalSubs))
	for i, ls := range st.LocalSubs {
		lsCopy := ls
		lsCopy.Quotas = append([]store.QuotaItem(nil), ls.Quotas...)
		cp.LocalSubs[i] = lsCopy
	}
	cp.Providers = make([]store.ProviderRecord, len(st.Providers))
	for i, p := range st.Providers {
		pCopy := p
		pCopy.Credentials = make([]store.CredentialRecord, len(p.Credentials))
		for j, c := range p.Credentials {
			cCopy := c
			if includeModels {
				cCopy.Models = append([]string(nil), c.Models...)
			} else {
				cCopy.Models = nil
			}
			cCopy.Quotas = append([]store.QuotaItem(nil), c.Quotas...)
			cCopy.History = append([]float64(nil), c.History...)
			cCopy.HistoryAt = append([]string(nil), c.HistoryAt...)
			cCopy.BalanceHistory = append([]float64(nil), c.BalanceHistory...)
			cCopy.BalanceHistoryAt = append([]string(nil), c.BalanceHistoryAt...)
			pCopy.Credentials[j] = cCopy
		}
		cp.Providers[i] = pCopy
	}
	return cp
}
