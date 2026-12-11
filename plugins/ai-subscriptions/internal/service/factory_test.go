package service

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"aibro.plugins/ai-subscriptions/internal/hostrpc"
	"aibro.plugins/ai-subscriptions/internal/localsubs"
	"aibro.plugins/ai-subscriptions/internal/store"
	"encoding/base64"
	"os"
	"path/filepath"
)

type factoryTransportFunc func(*http.Request) (*http.Response, error)

func (f factoryTransportFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

const keyA = "fk-fixture-alpha"
const keyB = "fk-fixture-beta"

type factoryFixture struct {
	t            *testing.T
	mu           sync.Mutex
	identities   map[string]store.FactoryIdentity
	bodies       map[string]string
	calls        map[string]int
	beforeLimits func(string)
}

func factoryFixtureBody(used, core, cents int) string {
	return fmt.Sprintf(`{"limits":{"standard":{"fiveHour":{"usedPercent":%d,"windowEnd":"2026-12-18T04:10:00Z"},"weekly":{"usedPercent":1},"monthly":{"usedPercent":0,"unlimited":true}},"core":{"fiveHour":{"usedPercent":%d},"weekly":{"usedPercent":0},"monthly":{"usedPercent":1}}},"extraUsageBalanceCents":%d}`, used, core, cents)
}
func newFactoryFixture(t *testing.T) *factoryFixture {
	return &factoryFixture{t: t, identities: map[string]store.FactoryIdentity{keyA: {UserID: "person-A", OrgID: "same-org"}, keyB: {UserID: "person-B", OrgID: "same-org"}},
		bodies: map[string]string{keyA: factoryFixtureBody(70, 87, 0), keyB: factoryFixtureBody(20, 40, 1250)}, calls: map[string]int{}}
}
func (f *factoryFixture) engine(h hostrpc.HostClient) *Engine {
	e := NewEngine(h, nil, nil)
	e.factoryClient.Client = &http.Client{Transport: factoryTransportFunc(f.roundTrip)}
	e.ApplyOptions(map[string]any{"enableLocalAutoDetect": false})
	e.ApplyHostCapabilities([]string{"ui.rings", "ui.form", "host.secrets", "host.storage"})
	return e
}
func (f *factoryFixture) roundTrip(r *http.Request) (*http.Response, error) {
	key := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	host := "api.factory.ai"
	if key == keyB {
		host = "api.eu.factory.ai"
	}
	if r.URL.Scheme != "https" || r.URL.Host != host || r.Method != "GET" || r.URL.RawQuery != "" || r.Body != nil || r.Header.Get("X-Factory-Org-Id") != "" {
		f.t.Errorf("unexpected Factory request destination/method: %s %s", r.Method, r.URL.Host)
	}
	f.mu.Lock()
	id, ok := f.identities[key]
	body := f.bodies[key]
	hook := f.beforeLimits
	f.calls[key+r.URL.Path]++
	f.mu.Unlock()
	status := 200
	switch r.URL.Path {
	case "/api/cli/whoami":
		if !ok {
			status = 401
			body = "private diagnostic " + key
		} else {
			raw, _ := json.Marshal(id)
			body = string(raw)
		}
	case "/api/billing/limits":
		if hook != nil {
			hook(key)
		}
	default:
		f.t.Errorf("unexpected endpoint %q", r.URL.Path)
		status = 404
	}
	return &http.Response{StatusCode: status, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(body)), Request: r}, nil
}

func factoryAction(t *testing.T, e *Engine, id string, p map[string]any) PageDocument {
	t.Helper()
	return e.HandleAction(context.Background(), id, mustJSON(t, p))
}
func factoryAdd(t *testing.T, e *Engine, key, label, region string) PageDocument {
	t.Helper()
	return factoryAction(t, e, "factory.add", map[string]any{"values": map[string]any{"label": label, "region": region, "apiKey": key}})
}
func jsonContainsAll(t *testing.T, v any, contains []string, absent ...string) {
	t.Helper()
	raw := string(mustJSON(t, v))
	for _, s := range contains {
		if !strings.Contains(raw, s) {
			t.Errorf("missing %q in %s", s, raw)
		}
	}
	for _, s := range absent {
		if strings.Contains(raw, s) {
			t.Errorf("unexpected %q in document/state", s)
		}
	}
}
func factoryBlock(t *testing.T, p PageDocument, id string) UIBlock {
	t.Helper()
	for _, b := range p.Blocks {
		if b.ID == id {
			return b
		}
	}
	t.Fatalf("missing block %s", id)
	return UIBlock{}
}

func TestFactoryMultiAccountLifecycle(t *testing.T) {
	host := newFakeHost()
	api := newFactoryFixture(t)
	e := api.engine(host)
	ctx := context.Background()
	jsonContainsAll(t, e.RenderPage(), []string{`"id":"factory.add"`, `"key":"apiKey","label":"Factory API Key","kind":"secret"`})
	factoryAdd(t, e, keyA, "Studio", "global")
	page := factoryAdd(t, e, keyB, "Work", "eu")
	f := e.factoryCopy()
	if len(f.Accounts) != 2 || f.Selected != f.Accounts[0].ID {
		t.Fatalf("unexpected saved accounts %v", f)
	}
	a, b := f.Accounts[0].ID, f.Accounts[1].ID
	if len(factoryBlock(t, page, "factory-accounts").Rows) != 2 {
		t.Fatal("two people in the same org must be independently selectable")
	}
	if host.secrets[store.FactoryVaultKey(a)] != keyA || host.secrets[store.FactoryVaultKey(b)] != keyB {
		t.Fatal("keys were not stored separately in the vault")
	}
	if got := factoryBlock(t, page, "factory-pool-standard").Rows; len(got) != 3 || got[0].Value != "30%" || got[0].SecondaryValue == "" || got[2].Value != "不限额" {
		t.Fatalf("bad Standard windows: %v", got)
	}
	if got := factoryBlock(t, page, "factory-pool-core").Rows; len(got) != 3 || got[0].Value != "13%" {
		t.Fatalf("bad Core windows: %v", got)
	}
	if got := factoryBlock(t, page, "factory-extra").Rows[0].Value; got != "$0" && got != "$0.00" {
		t.Fatalf("legitimate zero lost: %q", got)
	}
	jsonContainsAll(t, page, nil, keyA, keyB)
	factoryAdd(t, e, keyA, "duplicate", "global")
	if len(e.factoryCopy().Accounts) != 2 {
		t.Fatal("duplicate identity created a third account")
	}

	e.SetLocale("en")
	factoryAction(t, e, "focus.set", map[string]any{"focusKind": "local", "localId": store.FactoryLocalID})
	page = factoryAction(t, e, "factory.select", map[string]any{"accountId": b})
	if got := factoryBlock(t, page, "factory-pool-standard").Rows[0].Value; got != "80%" {
		t.Fatalf("selected wrong quota: %s", got)
	}
	jsonContainsAll(t, factoryBlock(t, page, "factory-pool-standard"), []string{"80%", "Unlimited"}, "13%", "30%")
	jsonContainsAll(t, factoryBlock(t, page, "factory-pool-core"), []string{"Droid Core remaining"}, "$0.00", "13%", "30%")
	jsonContainsAll(t, factoryBlock(t, page, "factory-extra"), []string{"$12.50"}, "$0.00")
	jsonContainsAll(t, factoryBlock(t, page, "factory-accounts").Rows[0], []string{"5H 30%", "7D 99%", "30D ∞", "Core 13%"})
	if mb := e.RenderMenuBar(); mb.CompactText != "80%" || !strings.Contains(mb.Tooltip, "Work") {
		t.Fatalf("pin did not switch: %+v", mb)
	}
	main := factoryAction(t, e, "edit.close", nil)
	jsonContainsAll(t, main, []string{"Factory · Work", "Droid Core 60%", "$12.50"}, keyA, keyB, "Factory · Studio", "30%")
	jsonContainsAll(t, e.RenderPopover(), []string{"Factory · Work", "$12.50"}, "13%", "factory.select")
	// Factory account switching lives inside the Factory page, while values.accountId remains accepted.
	factoryAction(t, e, "factory.select", map[string]any{"values": map[string]any{"accountId": a}})
	if e.RenderMenuBar().CompactText != "30%" {
		t.Fatal("popover selection not reflected in menu bar")
	}
	factoryAction(t, e, "factory.select", map[string]any{"values": map[string]any{"accountId": b}})
	restarted := api.engine(host)
	restarted.EnsureLoaded(ctx)
	if restarted.RenderMenuBar().CompactText != "80%" || restarted.factoryCopy().Selected != b {
		t.Fatal("selection or quota lost on restart")
	}

	// A failed credential must not stop the other account refreshing, and
	// must not put a previous success or an upstream error body on screen.
	api.mu.Lock()
	delete(api.identities, keyA)
	api.bodies[keyB] = factoryFixtureBody(21, 90, 300)
	api.mu.Unlock()
	restarted.HandleScheduleFired(ctx, hostScheduleRefreshID, "", 0)
	restarted.wg.Wait()
	if restarted.RenderMenuBar().CompactText != "79%" {
		t.Fatal("healthy account did not refresh with auto-detection disabled")
	}
	page = factoryAction(t, restarted, "edit.open", map[string]any{"focusKind": "local", "localId": store.FactoryLocalID})
	page = factoryAction(t, restarted, "factory.select", map[string]any{"accountId": a})
	jsonContainsAll(t, factoryBlock(t, page, "factory-quota-status"), []string{"API Key 已失效"}, keyA, keyB, "private diagnostic", "30%", "79%")
	jsonContainsAll(t, page, []string{"API Key 已失效"}, keyA, keyB, "private diagnostic", "30%", "factory-pool-")
	if restarted.RenderMenuBar().CompactText != "—" {
		t.Fatal("another account's quota appeared on a failed account")
	}
	factoryAction(t, restarted, "factory.remove", map[string]any{"accountId": a, "values": map[string]any{"confirm": false}})
	if len(restarted.factoryCopy().Accounts) != 2 {
		t.Fatal("removed without confirmation")
	}
	factoryAction(t, restarted, "factory.remove", map[string]any{"accountId": a, "values": map[string]any{"confirm": true}})
	if restarted.RenderMenuBar().CompactText != "79%" || len(restarted.factoryCopy().Accounts) != 1 || len(host.secrets) != 1 {
		t.Fatal("removal did not switch to remaining account or delete just its key")
	}
	final := api.engine(host)
	final.EnsureLoaded(ctx)
	if final.factoryCopy().Selected != b {
		t.Fatal("selection not persisted after removing selected account")
	}
	host.mu.Lock()
	for _, v := range []any{host.storage, host.logs, host.menuBarPushes, host.badges} {
		jsonContainsAll(t, v, nil, keyA, keyB, "private diagnostic")
	}
	host.mu.Unlock()
	for _, v := range []any{final.RenderPage(), final.RenderPopover(), final.RenderMenuBar()} {
		jsonContainsAll(t, v, nil, keyA, keyB, "private diagnostic")
	}
}

func TestFactoryLegacyPinAndIdentityDedup(t *testing.T) {
	host := newFakeHost()
	api := newFactoryFixture(t)
	e := api.engine(host)
	st := store.NewDefaultState()
	st.Focus = store.FocusTarget{Kind: "local", LocalID: "droid"}
	legacy := store.LocalSubSnapshot{ID: "droid", Name: "Droid", Status: "available", Quotas: []store.QuotaItem{{Kind: "percent", Window: "fiveHour", Amount: 42}}}
	st.LocalSubs = []store.LocalSubSnapshot{legacy}
	_ = store.SaveState(context.Background(), host, st)
	e.ApplyOptions(map[string]any{"enableLocalAutoDetect": true})
	e.EnsureLoaded(context.Background())
	jsonContainsAll(t, e.RenderMenuBar(), []string{"Factory · 本机 Droid", "42%"})
	factoryAdd(t, e, keyA, "Studio", "global")
	accounts, _ := factoryAccountViews(e.snapshotForTest(), e.options, false)
	if len(accounts) != 2 {
		t.Fatal("unverified local data was attributed to a saved user")
	}
	legacy.FactoryIdentity = &store.FactoryIdentity{UserID: "person-A", OrgID: "same-org"}
	e.SetLocalScanner(&fakeLocalScanner{snaps: []store.LocalSubSnapshot{legacy}})
	e.RefreshLocalSubs(context.Background())
	accounts, _ = factoryAccountViews(e.snapshotForTest(), e.options, false)
	if len(accounts) != 1 {
		t.Fatal("matching local and saved identity counted twice")
	}
	legacy.FactoryIdentity = &store.FactoryIdentity{UserID: "person-A", OrgID: "different-org"}
	e.SetLocalScanner(&fakeLocalScanner{snaps: []store.LocalSubSnapshot{legacy}})
	e.RefreshLocalSubs(context.Background())
	accounts, _ = factoryAccountViews(e.snapshotForTest(), e.options, false)
	if len(accounts) != 2 {
		t.Fatal("same user under two different orgs was conflated")
	}
	e.ApplyOptions(map[string]any{"enableLocalAutoDetect": false})
	accounts, a := factoryAccountViews(e.snapshotForTest(), e.options, false)
	if len(accounts) != 1 || a.Label != "Studio" {
		t.Fatal("disabling local detection hid the saved account")
	}
}

func TestFactoryIdentityMismatchAndLateRefresh(t *testing.T) {
	host := newFakeHost()
	api := newFactoryFixture(t)
	e := api.engine(host)
	factoryAdd(t, e, keyA, "Studio", "global")
	id := e.factoryCopy().Selected
	api.mu.Lock()
	api.identities[keyA] = store.FactoryIdentity{UserID: "person-A", OrgID: "another-org"}
	prior := api.calls[keyA+"/api/billing/limits"]
	api.mu.Unlock()
	e.refreshFactoryAccount(context.Background(), id)
	a := e.factoryCopy().Accounts[0]
	if a.Status != "identity_changed" || len(a.Quotas) != 0 || api.calls[keyA+"/api/billing/limits"] != prior {
		t.Fatal("queried or retained quota for mismatched identity")
	}
	entered, release := make(chan struct{}), make(chan struct{})
	api.mu.Lock()
	api.identities[keyA] = a.Identity
	api.beforeLimits = func(string) { close(entered); <-release }
	api.mu.Unlock()
	done := make(chan struct{})
	go func() { defer close(done); e.refreshFactoryAccount(context.Background(), id) }()
	select {
	case <-entered:
	case <-time.After(time.Second):
		t.Fatal("refresh failed to start")
	}
	factoryAction(t, e, "factory.remove", map[string]any{"accountId": id, "values": map[string]any{"confirm": true}})
	close(release)
	<-done
	restarted := api.engine(host)
	restarted.EnsureLoaded(context.Background())
	if len(restarted.factoryCopy().Accounts) != 0 || len(host.secrets) != 0 {
		t.Fatal("in-flight refresh resurrected a removed account")
	}
}

type factoryFailingKV struct {
	*fakeHostClient
	fail bool
}

func (h *factoryFailingKV) StorageSet(ctx context.Context, key string, value any) error {
	if h.fail && key == store.FactoryStorageKey {
		return errors.New("rejected")
	}
	return h.fakeHostClient.StorageSet(ctx, key, value)
}

func TestFactoryStorageFailuresAndInvalidCredentials(t *testing.T) {
	host := &factoryFailingKV{fakeHostClient: newFakeHost(), fail: true}
	api := newFactoryFixture(t)
	e := api.engine(host)
	factoryAdd(t, e, keyA, "Studio", "global")
	if len(host.secrets) != 0 || len(e.factoryCopy().Accounts) != 0 {
		t.Fatal("failed add left a secret or account")
	}
	host.fail = false
	factoryAdd(t, e, "fk-not-authorized", "Rejected", "global")
	if len(host.secrets) != 0 || len(e.factoryCopy().Accounts) != 0 {
		t.Fatal("unverified identity was stored")
	}
	factoryAdd(t, e, keyA, "Studio", "global")
	id := e.factoryCopy().Selected
	host.fail = true
	factoryAction(t, e, "factory.remove", map[string]any{"accountId": id, "values": map[string]any{"confirm": true}})
	if len(e.factoryCopy().Accounts) != 1 || host.secrets[store.FactoryVaultKey(id)] != keyA {
		t.Fatal("failed remove did not restore both account and credential")
	}
}

func TestFactoryModeAAutoFollowActiveAccountAndManualOverride(t *testing.T) {
	host := newFakeHost()
	api := newFactoryFixture(t)
	e := api.engine(host)
	clock := time.Date(2026, 12, 10, 8, 0, 0, 0, time.UTC)
	e.now = func() time.Time { return clock }

	var activeMu sync.Mutex
	active := &store.FactoryActiveSession{
		Identity: store.FactoryIdentity{UserID: "person-B", OrgID: "same-org"},
		Tier:     "team_annual",
		Source:   "feature_flags",
	}
	e.SetFactoryActiveReader(func() *store.FactoryActiveSession {
		activeMu.Lock()
		defer activeMu.Unlock()
		if active == nil {
			return nil
		}
		cp := *active
		return &cp
	})
	e.ApplyOptions(map[string]any{"enableLocalAutoDetect": true})

	// Add Studio (person-A) first, then Work (person-B).
	factoryAdd(t, e, keyA, "Studio", "global")
	page := factoryAdd(t, e, keyB, "Work", "eu")
	accs := e.factoryCopy().Accounts
	idA, idB := accs[0].ID, accs[1].ID

	// Mode A: even though Studio was added first, local active is person-B -> auto-follows Work!
	if mb := e.RenderMenuBar(); mb.CompactText != "80%" || mb.StandardText != "Factory 80%" || !strings.Contains(mb.DetailedText, "Work") || !strings.Contains(mb.Tooltip, "本机使用中") {
		t.Fatalf("expected Mode A auto-follow Work on menu bar, got %+v", mb)
	}
	if !strings.Contains(page.Subtitle, "自动跟随本机当前账号") || !strings.Contains(page.Subtitle, "Team") {
		t.Fatalf("expected Factory detail subtitle to show auto-follow + Team tier, got %q", page.Subtitle)
	}
	acctRows := factoryBlock(t, page, "factory-accounts").Rows
	if acctRows[1].Badge != "当前" || acctRows[1].Symbol != "person.crop.circle.fill" || acctRows[0].Badge != "" {
		t.Fatalf("expected Work row badged '当前' with filled avatar, got %+v", acctRows)
	}
	if !strings.Contains(acctRows[0].Subtitle, "5H 30%") || !strings.Contains(acctRows[1].Subtitle, "5H 80%") {
		t.Fatalf("expected Factory account rows to show 5H/7D/30D quota summaries instead of raw IDs, got %+v", acctRows)
	}

	// Main page card & directory show Factory · Work with active indicator & total count.
	mainPage := factoryAction(t, e, "edit.close", nil)
	jsonContainsAll(t, mainPage, []string{"Factory · Work", "使用中", "Work · 使用中 · 共 2 个账号", "管理"})

	// User switches active account locally in Factory/Droid to person-A!
	// Advance clock past 2s TTL and simply render popover -> must auto-follow to Studio immediately!
	// Global popover quick actions must NOT contain a Factory-specific switch button.
	activeMu.Lock()
	active = &store.FactoryActiveSession{
		Identity: store.FactoryIdentity{UserID: "person-A", OrgID: "same-org"},
		Tier:     "pro_monthly",
		Source:   "feature_flags",
	}
	activeMu.Unlock()
	clock = clock.Add(5 * time.Second)

	pop := e.RenderPopover()
	jsonContainsAll(t, pop, []string{"Factory · Studio", "使用中"}, "factory.select", "切换账号")
	if mb := e.RenderMenuBar(); mb.CompactText != "30%" || !strings.Contains(mb.DetailedText, "Studio") {
		t.Fatalf("expected auto-follow switch to Studio on menu bar, got %+v", mb)
	}

	// User manually switches to peek at Work -> enters manual override while Studio keeps '使用中'.
	factoryAction(t, e, "edit.open", map[string]any{"focusKind": "local", "localId": store.FactoryLocalID})
	manualPage := factoryAction(t, e, "factory.select", map[string]any{"accountId": idB})
	if e.factoryCopy().FollowMode != store.FactoryFollowManual {
		t.Fatalf("expected FollowMode=manual after selecting non-active account, got %q", e.factoryCopy().FollowMode)
	}
	if mb := e.RenderMenuBar(); mb.CompactText != "80%" || strings.Contains(mb.Tooltip, "本机使用中") {
		t.Fatalf("expected manual override to show Work without active tag, got %+v", mb)
	}
	jsonContainsAll(t, manualPage, []string{"跟随使用中账号", `"accountId":"auto"`})

	// Clicking "auto" snaps right back to active Studio and re-enables auto-follow!
	autoPage := factoryAction(t, e, "factory.select", map[string]any{"accountId": store.FactorySelectAuto})
	if e.factoryCopy().FollowMode != store.FactoryFollowAuto || e.RenderMenuBar().CompactText != "30%" {
		t.Fatalf("expected auto selection to snap back to active Studio, followMode=%q mb=%+v", e.factoryCopy().FollowMode, e.RenderMenuBar())
	}
	_ = autoPage

	// Safe UserID-unique fallback when local cache uses Firestore orgId format while whoami used another orgId.
	activeMu.Lock()
	active = &store.FactoryActiveSession{
		Identity: store.FactoryIdentity{UserID: "person-B", OrgID: "firestore-20char-id"},
		Source:   "feature_flags",
	}
	activeMu.Unlock()
	clock = clock.Add(5 * time.Second)
	if mb := e.RenderMenuBar(); mb.CompactText != "80%" || !strings.Contains(mb.DetailedText, "Work") {
		t.Fatalf("expected unique UserID fallback to match Work, got %+v", mb)
	}

	// Ambiguous same-UserID across 2 orgs must NOT guess when OrgID does not match either!
	ambiguous := []store.FactoryAccount{
		{ID: "x1", Identity: store.FactoryIdentity{UserID: "person-X", OrgID: "org-1"}},
		{ID: "x2", Identity: store.FactoryIdentity{UserID: "person-X", OrgID: "org-2"}},
	}
	if got := matchFactoryAccountID(ambiguous, store.FactoryIdentity{UserID: "person-X", OrgID: "unknown-org"}); got != "" {
		t.Fatalf("ambiguous same-UserID match must return empty, got %q", got)
	}
	if got := matchFactoryAccountID(ambiguous, store.FactoryIdentity{UserID: "person-X", OrgID: "org-2"}); got != "x2" {
		t.Fatalf("exact (UserID, OrgID) must match x2, got %q", got)
	}

	// Unmatched local active account (user logged into a 3rd Factory account not yet added):
	// Factory detail page shows helpful non-intrusive notice!
	activeMu.Lock()
	active = &store.FactoryActiveSession{
		Identity: store.FactoryIdentity{UserID: "person-C", OrgID: "other-org"},
		Tier:     "enterprise",
		Source:   "org_settings",
	}
	activeMu.Unlock()
	clock = clock.Add(5 * time.Second)
	unmatchedPage := e.RenderPage()
	jsonContainsAll(t, unmatchedPage, []string{"factory-local-unmatched", "检测到本机当前使用其他 Factory 账号（Enterprise）"})
	_ = idA
}

func TestFactorySwitchPopoverRetentionFormDedupAndCrossSurfaceSync(t *testing.T) {
	host := newFakeHost()
	api := newFactoryFixture(t)
	e := api.engine(host)
	clock := time.Date(2026, 12, 11, 3, 0, 0, 0, time.UTC)
	e.now = func() time.Time { return clock }
	e.EnsureLoaded(context.Background())
	e.ApplyHostCapabilities([]string{"ui.rings", "ui.visual", "ui.activityState"})

	// Seed realistic 5-subscription setup:
	// Codex Pro (pinned, ring), Factory (2 email accounts, ring), openkodo (0% critical, ring),
	// plus 2 numeric API cards.
	var activeMu sync.Mutex
	active := &store.FactoryActiveSession{
		Identity: store.FactoryIdentity{UserID: "u0", OrgID: "org-shared"},
		Tier:     "pro",
		Source:   "feature_flags",
	}
	e.SetFactoryActiveReader(func() *store.FactoryActiveSession {
		activeMu.Lock()
		defer activeMu.Unlock()
		if active == nil {
			return nil
		}
		cp := *active
		return &cp
	})
	e.ApplyOptions(map[string]any{"enableLocalAutoDetect": true})

	sevenD := 89.0
	e.mu.Lock()
	e.state.Focus = store.FocusTarget{Kind: "codex"}
	e.state.Codex = store.CodexSnapshot{Status: "available", PlanType: "pro", SevenDayPercent: &sevenD}
	e.state.Providers = []store.ProviderRecord{
		{
			ID: "p-kodo", Name: "openkodo", BaseURL: "https://api.openkodo.dev/v1", Protocol: store.ProtocolOpenAI,
			Credentials: []store.CredentialRecord{{
				ID: "c-k1", Label: "Key 1", MaskedHint: "ok_•••tkmQ", Enabled: true, ConnectionState: "connected",
				Quotas: []store.QuotaItem{
					{Kind: store.QuotaKindPercent, Window: "fiveHour", Amount: 100},
					{Kind: store.QuotaKindPercent, Window: "sevenDay", Amount: 0},
					{Kind: store.QuotaKindPercent, Window: "monthly", Amount: 60},
				},
			}},
		},
		{
			ID: "p-hi", Name: "Hi Models", BaseURL: "https://hi.example/v1", Protocol: store.ProtocolOpenAI,
			Credentials: []store.CredentialRecord{{
				ID: "c-h1", Label: "Key 1", MaskedHint: "sk-•••70a6", Enabled: true, ConnectionState: "connected",
				Quotas: []store.QuotaItem{{Kind: store.QuotaKindPoints, Amount: 1_650_000}},
			}},
		},
		{
			ID: "p-wo", Name: "WOYAO.PRO", BaseURL: "https://woyao.example/v1", Protocol: store.ProtocolOpenAI,
			Credentials: []store.CredentialRecord{{
				ID: "c-w1", Label: "Key 1", MaskedHint: "sk-•••1111", Enabled: true, ConnectionState: "connected",
				Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 808.82}},
			}},
		},
	}
	e.state.Factory = store.FactoryState{
		Selected: "fa0",
		Accounts: []store.FactoryAccount{
			{
				ID: "fa0", Label: "longaccountone@example.com", Region: "global",
				Identity: store.FactoryIdentity{UserID: "u0", OrgID: "org-shared"}, Status: "available",
				Quotas: []store.QuotaItem{
					{Kind: store.QuotaKindPercent, Pool: "standard", Window: "fiveHour", Amount: 100},
					{Kind: store.QuotaKindPercent, Pool: "standard", Window: "sevenDay", Amount: 52},
					{Kind: store.QuotaKindPercent, Pool: "standard", Window: "monthly", Amount: 86},
					{Kind: store.QuotaKindPercent, Pool: "core", Window: "sevenDay", Amount: 11},
				},
			},
			{
				ID: "fa1", Label: "longaccounttwo@example.com", Region: "global",
				Identity: store.FactoryIdentity{UserID: "u1", OrgID: "org-shared"}, Status: "available",
				Quotas: []store.QuotaItem{
					{Kind: store.QuotaKindPercent, Pool: "standard", Window: "fiveHour", Amount: 100},
					{Kind: store.QuotaKindPercent, Pool: "standard", Window: "sevenDay", Amount: 100},
					{Kind: store.QuotaKindPercent, Pool: "standard", Window: "monthly", Amount: 100},
					{Kind: store.QuotaKindPercent, Pool: "core", Window: "monthly", Amount: 99},
				},
			},
		},
	}
	e.mu.Unlock()
	e.refreshFactoryLocalActive(true)

	// 1. Popover global quick actions must NOT include a Factory-specific "切换账号" button!
	pop0 := e.RenderPopover()
	for _, b := range pop0.Blocks {
		if b.ID == "pop-quick-actions" {
			for _, act := range b.Items.([]UIAction) {
				if act.ID == "factory.select" {
					t.Fatalf("global popover quick actions must not include Factory-only switch button: %+v", b.Items)
				}
			}
		}
	}

	// 2. Factory detail page shows each account's 5H/7D/30D quota directly (no raw userId/orgId clutter)
	//    and exposes clear '当前' + '收录登录' / '绑定登录' actions before login snapshots are bound.
	detail0 := factoryAction(t, e, "edit.open", map[string]any{"focusKind": "local", "localId": store.FactoryLocalID})
	fRows := factoryBlock(t, detail0, "factory-accounts").Rows
	if fRows[0].Subtitle != "5H 100% · 7天 52% · 30天 86% · Core 11%" || fRows[1].Subtitle != "5H 100% · 7天 100% · 30天 100% · Core 99%" {
		t.Fatalf("expected 5H/7D/30D quota summaries on Factory account rows, got %+v", fRows)
	}
	if fRows[0].Badge != "当前" || fRows[0].Action == nil || fRows[0].Action.ID != "factory.captureCurrent" {
		t.Fatalf("expected active unbound row to show '当前' + 'factory.captureCurrent', got %+v", fRows[0])
	}
	if fRows[1].Action == nil || fRows[1].Action.ID != "factory.bindLogin" || fRows[1].Action.Title != "绑定登录" || fRows[1].Action.Style != "secondary" {
		t.Fatalf("expected inactive unbound row to show secondary '绑定登录' action, got %+v", fRows[1])
	}

	// 3. Legacy factory.select compatibility: switching view to healthy fa1 keeps Factory in pop-bento-cards
	//    with distinguishable email handle and "手动" badge; active row keeps '当前' badge.
	detailManual := factoryAction(t, e, "factory.select", map[string]any{"accountId": "fa1"})
	fRowsManual := factoryBlock(t, detailManual, "factory-accounts").Rows
	if fRowsManual[0].Badge != "当前" {
		t.Fatalf("expected active row to keep '当前' badge during manual override, got %+v", fRowsManual)
	}
	popManual := e.RenderPopover()
	bento := popManual.Blocks[0].Items.([]UIMetricItem)
	var factoryCard *UIMetricItem
	for i := range bento {
		if bento[i].ID == "card-local-droid" {
			factoryCard = &bento[i]
		}
	}
	if factoryCard == nil {
		t.Fatalf("Factory card vanished from pop-bento-cards right after manual switch: %+v", bento)
	}
	if factoryCard.Label != "Factory · lo…wo" || factoryCard.Value != "100%" || factoryCard.Badge != "手动" || factoryCard.Detail != "Droid Core 99%" {
		t.Fatalf("unexpected Factory card after manual switch to fa1: %+v", *factoryCard)
	}

	// 4. Cross-surface sync: restore local active -> switch to fa1 locally ->
	//    RenderPopover detects switch, promotes Factory into Bento, AND invalidates "page" without looping.
	factoryAction(t, e, "factory.select", map[string]any{"accountId": "fa0"})
	if e.factoryCopy().FollowMode != store.FactoryFollowAuto {
		t.Fatalf("selecting active account must restore auto-follow, got %q", e.factoryCopy().FollowMode)
	}

	host.mu.Lock()
	host.invalidateTargets = nil
	host.mu.Unlock()

	activeMu.Lock()
	active = &store.FactoryActiveSession{
		Identity: store.FactoryIdentity{UserID: "u1", OrgID: "org-shared"},
		Tier:     "max",
		Source:   "feature_flags",
	}
	activeMu.Unlock()
	clock = clock.Add(5 * time.Second)

	popAuto1 := e.RenderPopover()
	host.mu.Lock()
	targetsAfterPop := append([]string(nil), host.invalidateTargets...)
	host.invalidateTargets = nil
	host.mu.Unlock()
	if len(targetsAfterPop) != 1 || targetsAfterPop[0] != "page" {
		t.Fatalf("expected RenderPopover local switch to invalidate 'page', got %v", targetsAfterPop)
	}
	// Immediately rendering page after invalidate must NOT emit a ping-pong invalidate!
	_ = e.RenderPage()
	host.mu.Lock()
	targetsAfterPage := append([]string(nil), host.invalidateTargets...)
	host.mu.Unlock()
	if len(targetsAfterPage) != 0 {
		t.Fatalf("expected zero ping-pong invalidates after syncing page, got %v", targetsAfterPage)
	}
	// Healthy fa1 stays promoted in Bento right after auto-switch.
	foundInBento := false
	for _, it := range popAuto1.Blocks[0].Items.([]UIMetricItem) {
		if it.ID == "card-local-droid" && it.Value == "100%" && it.Badge == "使用中" {
			foundInBento = true
		}
	}
	if !foundInBento {
		t.Fatalf("expected newly auto-followed healthy Factory card to stay visible in pop-bento-cards, got %+v", popAuto1.Blocks[0].Items)
	}

	// 5. After 10m pin window expires, normal severity ordering resumes AND overflow row preserves "使用中" badge.
	clock = clock.Add(15 * time.Minute)
	popExpired := e.RenderPopover()
	var overflowFactory *UIRowItem
	for _, b := range popExpired.Blocks {
		if b.ID == "pop-more-subscriptions" {
			for i := range b.Rows {
				if b.Rows[i].ID == "pop-more-card-local-droid" {
					overflowFactory = &b.Rows[i]
				}
			}
		}
	}
	if overflowFactory == nil || overflowFactory.Badge != "使用中" || overflowFactory.Subtitle != "" {
		t.Fatalf("expected expired healthy Factory in overflow list to keep single-line '使用中' badge, got %+v", overflowFactory)
	}

	// 6. RenderPage detecting local switch invalidates "popover"; RenderMenuBar detecting switch invalidates "all".
	host.mu.Lock()
	host.invalidateTargets = nil
	host.mu.Unlock()
	activeMu.Lock()
	active = &store.FactoryActiveSession{
		Identity: store.FactoryIdentity{UserID: "u0", OrgID: "org-shared"},
		Source:   "feature_flags",
	}
	activeMu.Unlock()
	clock = clock.Add(5 * time.Second)
	_ = e.RenderPage()
	host.mu.Lock()
	tPage := append([]string(nil), host.invalidateTargets...)
	host.invalidateTargets = nil
	host.mu.Unlock()
	if len(tPage) != 1 || tPage[0] != "popover" {
		t.Fatalf("expected RenderPage local switch to invalidate 'popover', got %v", tPage)
	}

	activeMu.Lock()
	active = &store.FactoryActiveSession{
		Identity: store.FactoryIdentity{UserID: "u1", OrgID: "org-shared"},
		Source:   "feature_flags",
	}
	activeMu.Unlock()
	clock = clock.Add(5 * time.Second)
	_ = e.RenderMenuBar()
	host.mu.Lock()
	tMB := append([]string(nil), host.invalidateTargets...)
	host.mu.Unlock()
	if len(tMB) != 1 || tMB[0] != "all" {
		t.Fatalf("expected RenderMenuBar local switch to invalidate 'all', got %v", tMB)
	}

	// 7. Short & long email handles remain cleanly distinguishable on both compact and full cards.
	if got := factoryCardLabel("Factory · alice@example.com", true); got != "Factory · alice" {
		t.Fatalf("expected short email prefix on compact Factory card, got %q", got)
	}
	if got := factoryCardLabel("Factory · longaccountone@example.com", true); got != "Factory · lo…ne" {
		t.Fatalf("expected compact abbreviated email handle on Factory card, got %q", got)
	}
	if got := factoryCardLabel("Factory · longaccountone@example.com", false); got != "Factory · long…one" {
		t.Fatalf("expected main-page abbreviated email handle on Factory card, got %q", got)
	}
}

func TestFactoryRealLocalAccountSwitchAndIsolatedBind(t *testing.T) {
	host := newFakeHost()
	api := newFactoryFixture(t)
	e := api.engine(host)
	defer e.Stop()

	clock := time.Date(2026, 12, 11, 8, 0, 0, 0, time.UTC)
	e.now = func() time.Time { return clock }
	e.factoryBindPollEvery = 15 * time.Millisecond
	e.factoryBindTimeout = 3 * time.Second

	// Isolated temporary FACTORY_HOME_OVERRIDE directory (NEVER touches real ~/.factory).
	fakeHome := t.TempDir()
	fdir := filepath.Join(fakeHome, ".factory")
	cacheDir := filepath.Join(fdir, "cache")
	if err := os.MkdirAll(cacheDir, 0o700); err != nil {
		t.Fatal(err)
	}
	blobAv1 := []byte("encrypted-droid-v2-blob-person-A-version-1-abcdef")
	blobAv2 := []byte("encrypted-droid-v2-blob-person-A-refreshed-2-xyz9")
	blobB := []byte("encrypted-droid-v2-blob-person-B-version-1-987654")
	authPath := filepath.Join(fdir, "auth.v2.loginkeychain")
	ffPath := filepath.Join(cacheDir, "feature-flags.json")
	ffInitial := []byte(fmt.Sprintf(`{"userId":"person-A","orgId":"same-org","providedFlagsAt":%d}`, clock.UnixMilli()))
	if err := os.WriteFile(authPath, blobAv1, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(ffPath, ffInitial, 0o600); err != nil {
		t.Fatal(err)
	}

	env := localsubs.Env{
		HomeDir: fakeHome,
		Getenv: func(k string) string {
			if k == "FACTORY_HOME_OVERRIDE" {
				return fakeHome
			}
			return ""
		},
	}
	e.SetFactoryEnv(env)
	e.SetFactoryActiveReader(func() *store.FactoryActiveSession {
		return localsubs.ReadFactoryActiveSession(env)
	})
	e.ApplyOptions(map[string]any{"enableLocalAutoDetect": true})
	e.ApplyHostCapabilities([]string{"ui.rings", "ui.form", "ui.activityState", "host.secrets", "host.storage"})

	// Add Account A (person-A, currently active locally) and Account B (person-B).
	factoryAdd(t, e, keyA, "zen.alpha@example.com", "global")
	page0 := factoryAdd(t, e, keyB, "ysq.beta@example.com", "eu")
	accs := e.factoryCopy().Accounts
	idA, idB := accs[0].ID, accs[1].ID

	// Account A is detected as active ('当前') + offers '收录登录'; Account B offers '绑定登录'.
	rows0 := factoryBlock(t, page0, "factory-accounts").Rows
	if rows0[0].Badge != "当前" || rows0[0].Action == nil || rows0[0].Action.ID != "factory.captureCurrent" {
		t.Fatalf("expected active Account A to offer captureCurrent, got %+v", rows0[0])
	}
	if rows0[1].Badge != "" || rows0[1].Action == nil || rows0[1].Action.ID != "factory.bindLogin" {
		t.Fatalf("expected inactive Account B to offer bindLogin, got %+v", rows0[1])
	}

	// Simulate isolated Terminal login for Account B via injected launcher (no real Terminal opened!).
	var stagedRoot string
	e.factoryLoginLauncher = func(label string, en bool) (*localsubs.DroidLoginSession, error) {
		root := t.TempDir()
		stagedRoot = root
		sdir := filepath.Join(root, ".factory")
		scache := filepath.Join(sdir, "cache")
		if err := os.MkdirAll(scache, 0o700); err != nil {
			return nil, err
		}
		if err := os.WriteFile(filepath.Join(sdir, "auth.v2.loginkeychain"), blobB, 0o600); err != nil {
			return nil, err
		}
		if err := os.WriteFile(filepath.Join(scache, "feature-flags.json"),
			[]byte(fmt.Sprintf(`{"userId":"person-B","orgId":"same-org","providedFlagsAt":%d}`, clock.UnixMilli())), 0o600); err != nil {
			return nil, err
		}
		doneMarker := filepath.Join(root, ".login-done")
		return &localsubs.DroidLoginSession{
			RootDir:       root,
			DoneMarker:    doneMarker,
			MissingMarker: filepath.Join(root, ".droid-missing"),
			StartedAt:     clock,
		}, nil
	}

	// 1. Trigger bindLogin on Account B -> row immediately enters '等待登录' + ActivityRunning + '取消'.
	bindingPage := factoryAction(t, e, "factory.bindLogin", map[string]any{"accountId": idB})
	bRows := factoryBlock(t, bindingPage, "factory-accounts").Rows
	if bRows[1].Badge != "等待登录" || bRows[1].State != ActivityRunning || bRows[1].Action == nil || bRows[1].Action.ID != "factory.cancelBind" {
		t.Fatalf("expected binding row to show waiting + running + cancel, got %+v", bRows[1])
	}

	// Complete login by touching .login-done and wait for watcher to finish & clean up staging dir.
	if err := os.WriteFile(filepath.Join(stagedRoot, ".login-done"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	e.wg.Wait()
	if _, err := os.Stat(stagedRoot); !os.IsNotExist(err) {
		t.Fatalf("expected temporary login staging dir to be deleted after capture, err=%v", err)
	}

	// Verify Account B's encrypted blob is stored in AES-GCM vault and row now offers '切换' (factory.switchLocal)!
	if host.secrets[store.FactoryAuthSnapVaultKey(idB)] != base64.StdEncoding.EncodeToString(blobB) {
		t.Fatalf("expected Account B encrypted blob stored in vault")
	}
	pageAfterBind := e.RenderPage()
	rowsAfterBind := factoryBlock(t, pageAfterBind, "factory-accounts").Rows
	if rowsAfterBind[1].Action == nil || rowsAfterBind[1].Action.ID != "factory.switchLocal" || rowsAfterBind[1].Action.Title != "切换" {
		t.Fatalf("expected bound Account B row to offer '切换' (factory.switchLocal), got %+v", rowsAfterBind[1])
	}

	// Simulate Droid refreshing Account A's token on disk (blobAv1 -> blobAv2) BEFORE switching away!
	if err := os.WriteFile(authPath, blobAv2, 0o600); err != nil {
		t.Fatal(err)
	}

	// 2. Click '切换' on Account B (WITHOUT having clicked '收录登录' on Account A first!):
	//    Must auto-capture Account A's freshest blobAv2 into vault, atomically swap blobB onto disk,
	//    leave cache/feature-flags.json untouched, and immediately show Account B as '当前'!
	pageSwitchedB := factoryAction(t, e, "factory.switchLocal", map[string]any{"accountId": idB})
	diskAfterB, err := os.ReadFile(authPath)
	if err != nil || string(diskAfterB) != string(blobB) {
		t.Fatalf("expected auth.v2.loginkeychain to contain blobB on disk, got %q err=%v", string(diskAfterB), err)
	}
	// cache/feature-flags.json must remain completely untouched (still person-A!).
	ffAfterB, _ := os.ReadFile(ffPath)
	if string(ffAfterB) != string(ffInitial) {
		t.Fatalf("feature-flags.json must NOT be modified on switch")
	}
	// Outgoing Account A's refreshed blobAv2 was auto-saved to vault!
	if host.secrets[store.FactoryAuthSnapVaultKey(idA)] != base64.StdEncoding.EncodeToString(blobAv2) {
		t.Fatalf("expected outgoing Account A's freshest blobAv2 auto-saved to vault")
	}
	rowsSwitchedB := factoryBlock(t, pageSwitchedB, "factory-accounts").Rows
	if rowsSwitchedB[1].Badge != "当前" || rowsSwitchedB[1].Symbol != "person.crop.circle.fill" {
		t.Fatalf("expected Account B to immediately become '当前' via AuthBlobSHA256 even with stale feature-flags, got %+v", rowsSwitchedB[1])
	}
	if rowsSwitchedB[0].Action == nil || rowsSwitchedB[0].Action.ID != "factory.switchLocal" || rowsSwitchedB[0].Action.Title != "切换" {
		t.Fatalf("expected auto-saved Account A to immediately offer 1-click '切换' back, got %+v", rowsSwitchedB[0])
	}
	if mb := e.RenderMenuBar(); mb.CompactText != "80%" {
		t.Fatalf("expected menu bar to immediately reflect switched Account B (80%%), got %+v", mb)
	}

	// 3. Busy Droid lock guard: while auth.v2.refresh.lock exists, clicking '切换' back to A
	//    must return busy warning without mutating auth.v2.loginkeychain!
	refreshLockDir := filepath.Join(fdir, "auth.v2.refresh.lock")
	if err := os.Mkdir(refreshLockDir, 0o700); err != nil {
		t.Fatal(err)
	}
	busyPage := factoryAction(t, e, "factory.switchLocal", map[string]any{"accountId": idA})
	jsonContainsAll(t, busyPage, []string{"Droid 正在更新凭证"})
	diskDuringBusy, _ := os.ReadFile(authPath)
	if string(diskDuringBusy) != string(blobB) {
		t.Fatalf("auth file mutated despite busy Droid refresh lock")
	}
	_ = os.Remove(refreshLockDir)

	// 4. Switch right back to Account A -> disk gets blobAv2, Account A becomes '当前' again!
	pageBackA := factoryAction(t, e, "factory.switchLocal", map[string]any{"accountId": idA})
	diskBackA, _ := os.ReadFile(authPath)
	if string(diskBackA) != string(blobAv2) {
		t.Fatalf("expected auth.v2.loginkeychain restored to blobAv2, got %q", string(diskBackA))
	}
	rowsBackA := factoryBlock(t, pageBackA, "factory-accounts").Rows
	if rowsBackA[0].Badge != "当前" || rowsBackA[1].Action == nil || rowsBackA[1].Action.ID != "factory.switchLocal" {
		t.Fatalf("expected Account A active again and Account B switchable, got %+v", rowsBackA)
	}
	if mb := e.RenderMenuBar(); mb.CompactText != "30%" {
		t.Fatalf("expected menu bar back to Account A (30%%), got %+v", mb)
	}

	// 5. English locale renders cleanly and NEVER leaks raw base64 snapshots or API keys anywhere!
	e.SetLocale("en")
	enPage := e.RenderPage()
	b64A := base64.StdEncoding.EncodeToString(blobAv2)
	b64B := base64.StdEncoding.EncodeToString(blobB)
	jsonContainsAll(t, enPage, []string{"Active", "Switch", "Click Switch to change the active account for new Droid CLI sessions"}, keyA, keyB, b64A, b64B)
	host.mu.Lock()
	for _, v := range []any{host.storage, host.logs, host.menuBarPushes, host.badges} {
		jsonContainsAll(t, v, nil, keyA, keyB, b64A, b64B)
	}
	host.mu.Unlock()
}

func TestFactoryBindIdentityGuardCancelAndRemoveCleanup(t *testing.T) {
	host := newFakeHost()
	api := newFactoryFixture(t)
	e := api.engine(host)
	defer e.Stop()

	clock := time.Date(2026, 12, 11, 9, 0, 0, 0, time.UTC)
	e.now = func() time.Time { return clock }
	e.factoryBindPollEvery = 15 * time.Millisecond
	e.factoryBindTimeout = 3 * time.Second

	fakeHome := t.TempDir()
	fdir := filepath.Join(fakeHome, ".factory")
	if err := os.MkdirAll(fdir, 0o700); err != nil {
		t.Fatal(err)
	}
	env := localsubs.Env{HomeDir: fakeHome, Getenv: func(string) string { return "" }}
	e.SetFactoryEnv(env)
	e.SetFactoryActiveReader(func() *store.FactoryActiveSession { return localsubs.ReadFactoryActiveSession(env) })
	e.ApplyOptions(map[string]any{"enableLocalAutoDetect": true})

	factoryAdd(t, e, keyA, "Studio", "global")
	factoryAdd(t, e, keyB, "Work", "eu")
	accs := e.factoryCopy().Accounts
	idA, idB := accs[0].ID, accs[1].ID

	// Case 1: User clicked '绑定登录' on Work (person-B), but browser SSO signed into Studio (person-A).
	// Must NOT overwrite Work with person-A's blob; instead safely updates Studio and warns user!
	blobFromA := []byte("encrypted-blob-actually-signed-into-person-A-1234")
	var staged1 string
	e.factoryLoginLauncher = func(string, bool) (*localsubs.DroidLoginSession, error) {
		root := t.TempDir()
		staged1 = root
		sdir := filepath.Join(root, ".factory")
		scache := filepath.Join(sdir, "cache")
		_ = os.MkdirAll(scache, 0o700)
		_ = os.WriteFile(filepath.Join(sdir, "auth.v2.loginkeychain"), blobFromA, 0o600)
		_ = os.WriteFile(filepath.Join(scache, "feature-flags.json"),
			[]byte(fmt.Sprintf(`{"userId":"person-A","orgId":"same-org","providedFlagsAt":%d}`, clock.UnixMilli())), 0o600)
		return &localsubs.DroidLoginSession{RootDir: root, DoneMarker: filepath.Join(root, ".login-done"), StartedAt: clock}, nil
	}
	factoryAction(t, e, "factory.bindLogin", map[string]any{"accountId": idB})
	_ = os.WriteFile(filepath.Join(staged1, ".login-done"), nil, 0o600)
	e.wg.Wait()

	afterRedirect := e.factoryCopy()
	if !afterRedirect.Accounts[0].HasLocalAuth || afterRedirect.Accounts[1].HasLocalAuth {
		t.Fatalf("expected Studio updated and Work still unbound after browser SSO mismatch, got %+v", afterRedirect.Accounts)
	}
	if _, ok := host.secrets[store.FactoryAuthSnapVaultKey(idB)]; ok {
		t.Fatalf("Work vault snapshot must NOT receive person-A's blob")
	}
	jsonContainsAll(t, e.RenderPage(), []string{"检测到浏览器登录的是「Studio」而非「Work」"})

	// Case 2: Unmonitored 3rd Factory account must be rejected cleanly.
	var staged2 string
	e.factoryLoginLauncher = func(string, bool) (*localsubs.DroidLoginSession, error) {
		root := t.TempDir()
		staged2 = root
		sdir := filepath.Join(root, ".factory")
		scache := filepath.Join(sdir, "cache")
		_ = os.MkdirAll(scache, 0o700)
		_ = os.WriteFile(filepath.Join(sdir, "auth.v2.loginkeychain"), []byte("encrypted-blob-unknown-person-C-567890"), 0o600)
		_ = os.WriteFile(filepath.Join(scache, "feature-flags.json"),
			[]byte(fmt.Sprintf(`{"userId":"person-C","orgId":"other-org","providedFlagsAt":%d}`, clock.UnixMilli())), 0o600)
		return &localsubs.DroidLoginSession{RootDir: root, DoneMarker: filepath.Join(root, ".login-done"), StartedAt: clock}, nil
	}
	factoryAction(t, e, "factory.bindLogin", map[string]any{"accountId": idB})
	_ = os.WriteFile(filepath.Join(staged2, ".login-done"), nil, 0o600)
	e.wg.Wait()
	if e.factoryCopy().Accounts[1].HasLocalAuth {
		t.Fatalf("unmonitored 3rd account must not bind to Work")
	}
	jsonContainsAll(t, e.RenderPage(), []string{"不匹配，未保存快照"})

	// Case 3: Cancelling an active bind cleans up temp staging dir immediately.
	var staged3 string
	e.factoryLoginLauncher = func(string, bool) (*localsubs.DroidLoginSession, error) {
		root := t.TempDir()
		staged3 = root
		return &localsubs.DroidLoginSession{RootDir: root, DoneMarker: filepath.Join(root, ".login-done"), StartedAt: clock}, nil
	}
	factoryAction(t, e, "factory.bindLogin", map[string]any{"accountId": idB})
	factoryAction(t, e, "factory.cancelBind", map[string]any{"accountId": idB})
	e.wg.Wait()
	if _, err := os.Stat(staged3); !os.IsNotExist(err) {
		t.Fatalf("expected cancelled bind staging dir cleaned up, err=%v", err)
	}

	// Case 4: Removing Studio must delete BOTH its API key AND its saved auth snapshot from vault!
	factoryAction(t, e, "factory.remove", map[string]any{"values": map[string]any{"accountId": idA, "confirm": true}})
	if _, ok := host.secrets[store.FactoryVaultKey(idA)]; ok {
		t.Fatalf("expected Studio API key deleted from vault")
	}
	if _, ok := host.secrets[store.FactoryAuthSnapVaultKey(idA)]; ok {
		t.Fatalf("expected Studio encrypted auth snapshot deleted from vault")
	}
	if len(e.factoryCopy().Accounts) != 1 || e.factoryCopy().Accounts[0].ID != idB {
		t.Fatalf("expected only Work remaining after removing Studio via form accountId")
	}
}
