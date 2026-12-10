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
	"aibro.plugins/ai-subscriptions/internal/store"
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
	jsonContainsAll(t, page, []string{"Droid Core remaining", "Unlimited", "$12.50"}, "$0.00", "13%", "30%")
	if mb := e.RenderMenuBar(); mb.CompactText != "80%" || !strings.Contains(mb.Tooltip, "Work") {
		t.Fatalf("pin did not switch: %+v", mb)
	}
	main := factoryAction(t, e, "edit.close", nil)
	jsonContainsAll(t, main, []string{"Factory · Work", "Droid Core 60%", "$12.50"}, keyA, keyB, "Factory · Studio", "30%")
	jsonContainsAll(t, e.RenderPopover(), []string{"factory.select", "Factory · Work", "$12.50"}, "13%")
	// Native choice form supplies its account ID in values, unlike the page row.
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
	jsonContainsAll(t, page, []string{"API Key 已失效"}, keyA, keyB, "private diagnostic", "30%", "79%")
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
	if !strings.Contains(page.Subtitle, "自动跟随本机当前使用账号") || !strings.Contains(page.Subtitle, "Team") {
		t.Fatalf("expected Factory detail subtitle to show auto-follow + Team tier, got %q", page.Subtitle)
	}
	acctRows := factoryBlock(t, page, "factory-accounts").Rows
	if acctRows[1].Badge != "使用中" || acctRows[1].Value != "正在查看" || acctRows[0].Badge != "" {
		t.Fatalf("expected Work row badged '使用中' and viewing, got %+v", acctRows)
	}

	// Main page card & directory show Factory · Work with active indicator.
	mainPage := factoryAction(t, e, "edit.close", nil)
	jsonContainsAll(t, mainPage, []string{"Factory · Work", "使用中", "Work · 使用中"})

	// User switches active account locally in Factory/Droid to person-A!
	// Advance clock past 2s TTL and simply render popover -> must auto-follow to Studio immediately!
	activeMu.Lock()
	active = &store.FactoryActiveSession{
		Identity: store.FactoryIdentity{UserID: "person-A", OrgID: "same-org"},
		Tier:     "pro_monthly",
		Source:   "feature_flags",
	}
	activeMu.Unlock()
	clock = clock.Add(5 * time.Second)

	pop := e.RenderPopover()
	jsonContainsAll(t, pop, []string{"Factory · Studio", "使用中", "自动跟随本机账号（Studio）"})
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
