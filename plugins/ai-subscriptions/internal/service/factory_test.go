package service

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"aibro.plugins/ai-subscriptions/internal/hostrpc"
	"aibro.plugins/ai-subscriptions/internal/localsubs"
	"aibro.plugins/ai-subscriptions/internal/store"
)

type factoryTransportFunc func(*http.Request) (*http.Response, error)

func (f factoryTransportFunc) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func makeFactoryTestJWT(sub, email, orgID, clientID string, exp time.Time) string {
	hdr := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"RS256","typ":"JWT"}`))
	raw, _ := json.Marshal(map[string]any{
		"sub":       sub,
		"email":     email,
		"org_id":    orgID,
		"client_id": clientID,
		"iss":       "https://api.workos.com/user_management/" + clientID,
		"exp":       exp.Unix(),
	})
	body := base64.RawURLEncoding.EncodeToString(raw)
	return hdr + "." + body + ".fixtureSig"
}

func makeEncryptedFactoryBlob(t *testing.T, key []byte, accessToken, refreshToken, activeOrgID, region string) []byte {
	t.Helper()
	fields := map[string]json.RawMessage{
		"access_token":           json.RawMessage(`"` + accessToken + `"`),
		"refresh_token":          json.RawMessage(`"` + refreshToken + `"`),
		"active_organization_id": json.RawMessage(`"` + activeOrgID + `"`),
		"whoami":                 json.RawMessage(fmt.Sprintf(`{"inferenceRegion":%q,"isEnterprise":false}`, region)),
	}
	blob, err := localsubs.EncryptDroidAuthBlob(fields, key)
	if err != nil {
		t.Fatalf("EncryptDroidAuthBlob failed: %v", err)
	}
	return blob
}

type factoryFixture struct {
	t            *testing.T
	mu           sync.Mutex
	key          []byte
	bodies       map[string]string // accessToken -> billing limits JSON
	refreshMap   map[string]struct{ access, refresh string }
	revokedRTs   map[string]bool
	calls        map[string]int
	beforeLimits func(string)
	clock        time.Time
}

func factoryFixtureBody(used, core, cents int) string {
	return fmt.Sprintf(`{"limits":{"standard":{"fiveHour":{"usedPercent":%d,"windowEnd":"2026-12-18T04:10:00Z"},"weekly":{"usedPercent":1},"monthly":{"usedPercent":0,"unlimited":true}},"core":{"fiveHour":{"usedPercent":%d},"weekly":{"usedPercent":0},"monthly":{"usedPercent":1}}},"extraUsageBalanceCents":%d}`, used, core, cents)
}

func newFactoryFixture(t *testing.T) *factoryFixture {
	t.Helper()
	key := make([]byte, 32)
	if _, err := rand.Read(key); err != nil {
		t.Fatal(err)
	}
	return &factoryFixture{
		t:          t,
		key:        key,
		bodies:     map[string]string{},
		refreshMap: map[string]struct{ access, refresh string }{},
		revokedRTs: map[string]bool{},
		calls:      map[string]int{},
		clock:      time.Date(2026, 12, 11, 8, 0, 0, 0, time.UTC),
	}
}

func (f *factoryFixture) engine(h hostrpc.HostClient) *Engine {
	e := NewEngine(h, nil, nil)
	e.now = func() time.Time {
		f.mu.Lock()
		defer f.mu.Unlock()
		return f.clock
	}
	e.factoryClient.Client = &http.Client{Transport: factoryTransportFunc(f.roundTrip)}
	e.factoryClient.Now = e.now
	e.SetFactoryKeyProvider(func() ([]byte, error) {
		return append([]byte(nil), f.key...), nil
	})
	e.factoryBindPollEvery = 12 * time.Millisecond
	e.factoryBindTimeout = 3 * time.Second
	e.ApplyOptions(map[string]any{"enableLocalAutoDetect": false})
	e.ApplyHostCapabilities([]string{"ui.rings", "ui.form", "ui.activityState", "host.secrets", "host.storage"})
	return e
}

func (f *factoryFixture) roundTrip(r *http.Request) (*http.Response, error) {
	if r.URL.Path == "/user_management/authenticate" && r.Method == http.MethodPost {
		if err := r.ParseForm(); err != nil || r.PostForm.Get("grant_type") != "refresh_token" || r.PostForm.Get("client_id") == "" || r.URL.RawQuery != "" {
			f.t.Error("invalid WorkOS form")
		}
		rt := r.PostForm.Get("refresh_token")
		f.mu.Lock()
		f.calls["refresh:"+rt]++
		revoked := f.revokedRTs[rt]
		next, ok := f.refreshMap[rt]
		f.mu.Unlock()
		if revoked || !ok {
			return &http.Response{
				StatusCode: http.StatusBadRequest,
				Header:     make(http.Header),
				Body:       io.NopCloser(strings.NewReader(`{"error":"invalid_grant","secret_leak":"private diagnostic"}`)),
				Request:    r,
			}, nil
		}
		raw, _ := json.Marshal(map[string]string{
			"access_token":  next.access,
			"refresh_token": next.refresh,
		})
		return &http.Response{
			StatusCode: http.StatusOK,
			Header:     make(http.Header),
			Body:       io.NopCloser(bytes.NewReader(raw)),
			Request:    r,
		}, nil
	}

	tok := strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")
	f.mu.Lock()
	body, ok := f.bodies[tok]
	hook := f.beforeLimits
	f.calls[tok+r.URL.Path]++
	f.mu.Unlock()

	if r.URL.Path != "/api/billing/limits" || r.Method != http.MethodGet || r.URL.Scheme != "https" {
		f.t.Errorf("unexpected Factory request: %s %s", r.Method, r.URL.String())
		return &http.Response{StatusCode: 404, Header: make(http.Header), Body: io.NopCloser(strings.NewReader("")), Request: r}, nil
	}
	if hook != nil {
		hook(tok)
	}
	if !ok {
		return &http.Response{
			StatusCode: http.StatusUnauthorized,
			Header:     make(http.Header),
			Body:       io.NopCloser(strings.NewReader("private diagnostic " + tok)),
			Request:    r,
		}, nil
	}
	return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(body)), Request: r}, nil
}

func factoryAction(t *testing.T, e *Engine, id string, p map[string]any) PageDocument {
	t.Helper()
	return e.HandleAction(context.Background(), id, mustJSON(t, p))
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

func TestFactoryV190MigrationWipesLegacyAPIKeysAndAutoImportsLocal(t *testing.T) {
	host := newFakeHost()
	api := newFactoryFixture(t)
	now := api.clock

	// Seed legacy v1.8.x storage (SchemaVersion == 0) + legacy fk-... API keys in vault!
	host.storage[store.FactoryStorageKey] = mustJSON(t, map[string]any{
		"selected": "old1",
		"accounts": []map[string]any{
			{"id": "old1", "label": "OldKeyAccount1", "region": "global", "identity": map[string]any{"userId": "u-old1", "orgId": "o-1"}, "status": "available"},
			{"id": "old2", "label": "OldKeyAccount2", "region": "eu", "identity": map[string]any{"userId": "u-old2", "orgId": "o-2"}, "status": "available"},
		},
	})
	host.secrets[store.FactoryVaultKey("old1")] = "fk-legacy-secret-1"
	host.secrets[store.FactoryVaultKey("old2")] = "fk-legacy-secret-2"
	host.secrets["factory_key:orphan"] = "fk-legacy-orphan"
	host.secrets["provider_keys:p1"] = `{"c1":"sk-keep-unrelated-provider-key"}`

	// Seed a real encrypted local ~/.factory/auth.v2.loginkeychain in an isolated temp dir.
	fakeHome := t.TempDir()
	fdir := filepath.Join(fakeHome, ".factory")
	if err := os.MkdirAll(fdir, 0o700); err != nil {
		t.Fatal(err)
	}
	tokA := makeFactoryTestJWT("user-alpha", "zen.alpha@example.com", "org-workos-1", "client-cli", now.Add(2*time.Hour))
	blobA := makeEncryptedFactoryBlob(t, api.key, tokA, "rt-alpha-1", "org-fire-1", "global")
	if err := os.WriteFile(filepath.Join(fdir, "auth.v2.loginkeychain"), blobA, 0o600); err != nil {
		t.Fatal(err)
	}
	env := localsubs.Env{HomeDir: fakeHome, Getenv: func(string) string { return "" }}

	e := api.engine(host)
	defer e.Stop()
	e.SetFactoryEnv(env)
	e.SetFactoryActiveReader(func() *store.FactoryActiveSession { return localsubs.ReadFactoryActiveSession(env) })
	e.ApplyOptions(map[string]any{"enableLocalAutoDetect": true})
	e.EnsureLoaded(context.Background())

	// 1. ALL legacy factory_key:* records must be wiped while non-Factory provider keys remain intact!
	for k := range host.secrets {
		if strings.HasPrefix(k, "factory_key:") {
			t.Fatalf("legacy Factory API key was not wiped during v1.9.0 migration: %s", k)
		}
	}
	if host.secrets["provider_keys:p1"] == "" {
		t.Fatalf("unrelated custom API provider key was unexpectedly removed")
	}

	// 2. Old key-based accounts were wiped, SchemaVersion upgraded to 2, and current local login was auto-imported!
	f := e.factoryCopy()
	if f.SchemaVersion != store.FactorySchemaVersionV2 || !f.AutoImportedLocal {
		t.Fatalf("expected v2 schema + AutoImportedLocal=true, got %+v", f)
	}
	if len(f.Accounts) != 1 || f.Accounts[0].Label != "zen.alpha@example.com" || f.Accounts[0].Identity.UserID != "user-alpha" {
		t.Fatalf("expected current local login auto-imported cleanly, got %+v", f.Accounts)
	}
	if host.secrets[store.FactoryAuthSnapVaultKey(f.Accounts[0].ID)] != base64.StdEncoding.EncodeToString(blobA) {
		t.Fatalf("expected auto-imported encrypted snapshot saved in vault")
	}

	// 3. If user explicitly removes that auto-imported account, restarting must NOT re-import it uninvited.
	factoryAction(t, e, "factory.remove", map[string]any{"accountId": f.Accounts[0].ID, "values": map[string]any{"confirm": true}})
	if len(e.factoryCopy().Accounts) != 0 {
		t.Fatalf("expected account removed")
	}
	restarted := api.engine(host)
	defer restarted.Stop()
	restarted.SetFactoryEnv(env)
	restarted.SetFactoryActiveReader(func() *store.FactoryActiveSession { return localsubs.ReadFactoryActiveSession(env) })
	restarted.ApplyOptions(map[string]any{"enableLocalAutoDetect": true})
	restarted.EnsureLoaded(context.Background())
	if len(restarted.factoryCopy().Accounts) != 0 {
		t.Fatalf("restarted engine re-imported explicitly removed account: %+v", restarted.factoryCopy().Accounts)
	}
}

func TestFactoryKeylessMultiAccountLifecycleRefreshAndSwitch(t *testing.T) {
	host := newFakeHost()
	api := newFactoryFixture(t)
	now := api.clock

	fakeHome := t.TempDir()
	fdir := filepath.Join(fakeHome, ".factory")
	cacheDir := filepath.Join(fdir, "cache")
	if err := os.MkdirAll(cacheDir, 0o700); err != nil {
		t.Fatal(err)
	}

	// Account A: currently active on disk with an EXPIRED access_token (tests Droid-locked WorkOS refresh!).
	tokAExpired := makeFactoryTestJWT("person-A", "zen.alpha@example.com", "org-w1", "client-cli", now.Add(-10*time.Minute))
	tokAFresh := makeFactoryTestJWT("person-A", "zen.alpha@example.com", "org-w1", "client-cli", now.Add(2*time.Hour))
	blobAExpired := makeEncryptedFactoryBlob(t, api.key, tokAExpired, "rt-A-1", "same-org", "global")

	// Account B: added via isolated Terminal login with an EXPIRED access_token (tests vault-only WorkOS refresh!).
	tokBExpired := makeFactoryTestJWT("person-B", "ysq.beta@example.com", "org-w1", "client-cli", now.Add(-20*time.Minute))
	tokBFresh := makeFactoryTestJWT("person-B", "ysq.beta@example.com", "org-w1", "client-cli", now.Add(2*time.Hour))
	blobBExpired := makeEncryptedFactoryBlob(t, api.key, tokBExpired, "rt-B-1", "same-org", "eu")

	api.bodies[tokAFresh] = factoryFixtureBody(70, 87, 0)
	api.bodies[tokBFresh] = factoryFixtureBody(20, 40, 1250)
	api.refreshMap["rt-A-1"] = struct{ access, refresh string }{access: tokAFresh, refresh: "rt-A-2"}
	api.refreshMap["rt-B-1"] = struct{ access, refresh string }{access: tokBFresh, refresh: "rt-B-2"}

	authPath := filepath.Join(fdir, "auth.v2.loginkeychain")
	ffPath := filepath.Join(cacheDir, "feature-flags.json")
	ffInitial := []byte(fmt.Sprintf(`{"userId":"person-A","orgId":"same-org","providedFlagsAt":%d}`, now.UnixMilli()))
	if err := os.WriteFile(authPath, blobAExpired, 0o600); err != nil {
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

	e := api.engine(host)
	defer e.Stop()
	e.SetFactoryEnv(env)
	e.SetFactoryActiveReader(func() *store.FactoryActiveSession { return localsubs.ReadFactoryActiveSession(env) })
	e.ApplyOptions(map[string]any{"enableLocalAutoDetect": true})
	e.EnsureLoaded(context.Background())

	// Empty main page never exposes a legacy API key form; it exposes keyless factory.addLogin.
	accs := e.factoryCopy().Accounts
	if len(accs) != 1 || accs[0].Label != "zen.alpha@example.com" {
		t.Fatalf("expected Account A auto-imported, got %+v", accs)
	}
	idA := accs[0].ID

	// 1. Refresh Account A: expires -> acquires Droid refresh/write locks -> calls WorkOS -> writes rotated
	//    encrypted blob to BOTH ~/.factory/auth.v2.loginkeychain AND vault -> fetches 30% Standard / 13% Core!
	e.refreshFactoryAccount(context.Background(), idA)
	diskAfterRefreshA, _ := os.ReadFile(authPath)
	pDiskA, err := localsubs.DecryptDroidAuthBlob(diskAfterRefreshA, api.key)
	if err != nil || pDiskA.RefreshToken != "rt-A-2" || pDiskA.AccessToken != tokAFresh {
		t.Fatalf("expected active Account A refreshed atomically on disk with rt-A-2, got %+v err=%v", pDiskA, err)
	}
	if host.secrets[store.FactoryAuthSnapVaultKey(idA)] != base64.StdEncoding.EncodeToString(diskAfterRefreshA) {
		t.Fatalf("expected rotated Account A snapshot also synced to vault")
	}

	// 2. Add Account B via keyless isolated Terminal login (factory.addLogin -> /quit)!
	var stagedRoot string
	e.factoryLoginLauncher = func(label string, en bool) (*localsubs.DroidLoginSession, error) {
		root := t.TempDir()
		stagedRoot = root
		sdir := filepath.Join(root, ".factory")
		if err := os.MkdirAll(sdir, 0o700); err != nil {
			return nil, err
		}
		if err := os.WriteFile(filepath.Join(sdir, "auth.v2.loginkeychain"), blobBExpired, 0o600); err != nil {
			return nil, err
		}
		return &localsubs.DroidLoginSession{
			RootDir:       root,
			DoneMarker:    filepath.Join(root, ".login-done"),
			MissingMarker: filepath.Join(root, ".droid-missing"),
			StartedAt:     now,
		}, nil
	}

	addingPage := factoryAction(t, e, "factory.addLogin", nil)
	jsonContainsAll(t, addingPage, []string{`"id":"factory.cancelBind"`, "已打开终端登录 Factory"}, "Factory API Key")
	if err := os.WriteFile(filepath.Join(stagedRoot, ".login-done"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	e.wg.Wait()
	if _, err := os.Stat(stagedRoot); !os.IsNotExist(err) {
		t.Fatalf("expected temporary login staging dir cleaned up, err=%v", err)
	}

	accs = e.factoryCopy().Accounts
	if len(accs) != 2 || accs[1].Label != "ysq.beta@example.com" || accs[1].Region != "eu" || accs[1].Status != "available" {
		t.Fatalf("expected Account B auto-identified (eu, ysq.beta@example.com) and refreshed via WorkOS, got %+v", accs)
	}
	idB := accs[1].ID
	// Account B's vault snapshot was rotated to rt-B-2 WITHOUT touching ~/.factory/auth.v2.loginkeychain!
	bVaultBytes, _ := base64.StdEncoding.DecodeString(host.secrets[store.FactoryAuthSnapVaultKey(idB)])
	pVaultB, err := localsubs.DecryptDroidAuthBlob(bVaultBytes, api.key)
	if err != nil || pVaultB.RefreshToken != "rt-B-2" {
		t.Fatalf("expected inactive Account B rotated to rt-B-2 in vault, got %+v err=%v", pVaultB, err)
	}
	// Active disk file is still Account A!
	diskStillA, _ := os.ReadFile(authPath)
	if !bytes.Equal(diskStillA, diskAfterRefreshA) {
		t.Fatalf("adding/refreshing inactive Account B must not touch live ~/.factory/auth.v2.loginkeychain")
	}

	// 3. Factory detail page shows BOTH accounts with 5H/7天/30天 + Core, '当前' on A, and 1-click '切换' on B!
	detailPage := e.RenderPage()
	rows := factoryBlock(t, detailPage, "factory-accounts").Rows
	if rows[0].Badge != "当前" || rows[0].Symbol != "person.crop.circle.fill" || !strings.Contains(rows[0].Subtitle, "5H 30%") {
		t.Fatalf("unexpected Account A row: %+v", rows[0])
	}
	if rows[1].Action == nil || rows[1].Action.ID != "factory.switchLocal" || rows[1].Action.Title != "切换" || !strings.Contains(rows[1].Subtitle, "5H 80%") {
		t.Fatalf("unexpected Account B row: %+v", rows[1])
	}

	// 4. Click '切换' on Account B -> swaps ~/.factory/auth.v2.loginkeychain to Account B's rotated blob,
	//    leaves feature-flags.json untouched, marks Account B '当前', updates menu bar to 80%!
	factoryAction(t, e, "focus.set", map[string]any{"focusKind": "local", "localId": store.FactoryLocalID})
	switchedPage := factoryAction(t, e, "factory.switchLocal", map[string]any{"accountId": idB})
	diskAfterB, _ := os.ReadFile(authPath)
	if !bytes.Equal(diskAfterB, bVaultBytes) {
		t.Fatalf("expected Account B's rotated blob on disk after switch")
	}
	ffAfterB, _ := os.ReadFile(ffPath)
	if !bytes.Equal(ffAfterB, ffInitial) {
		t.Fatalf("cache/feature-flags.json must NOT be modified on switch")
	}
	rowsB := factoryBlock(t, switchedPage, "factory-accounts").Rows
	if rowsB[1].Badge != "当前" || rowsB[0].Action == nil || rowsB[0].Action.ID != "factory.switchLocal" {
		t.Fatalf("expected B active and A switchable after switch, got %+v", rowsB)
	}
	if mb := e.RenderMenuBar(); mb.CompactText != "80%" {
		t.Fatalf("expected menu bar 80%% after switching to B, got %+v", mb)
	}

	// 5. Busy lock guard: while auth.v2.refresh.lock exists, switching back reports busy without mutating disk.
	lockDir := filepath.Join(fdir, "auth.v2.refresh.lock")
	if err := os.Mkdir(lockDir, 0o700); err != nil {
		t.Fatal(err)
	}
	busyPage := factoryAction(t, e, "factory.switchLocal", map[string]any{"accountId": idA})
	jsonContainsAll(t, busyPage, []string{"Droid 正在更新凭证"})
	if cur, _ := os.ReadFile(authPath); !bytes.Equal(cur, bVaultBytes) {
		t.Fatalf("disk changed during busy lock")
	}
	_ = os.Remove(lockDir)

	// 6. Switch back to Account A!
	factoryAction(t, e, "factory.switchLocal", map[string]any{"accountId": idA})
	if cur, _ := os.ReadFile(authPath); !bytes.Equal(cur, diskAfterRefreshA) {
		t.Fatalf("disk did not restore Account A blob on switch back")
	}
	if mb := e.RenderMenuBar(); mb.CompactText != "30%" {
		t.Fatalf("expected menu bar back to 30%%, got %+v", mb)
	}

	// 7. Expired session (WorkOS returns invalid_grant) shows '重新登录' action without leaking upstream error text.
	api.mu.Lock()
	delete(api.bodies, tokBFresh)
	api.revokedRTs["rt-B-2"] = true
	api.mu.Unlock()
	e.refreshFactoryAccount(context.Background(), idB)
	expiredPage := e.RenderPage()
	rowsExp := factoryBlock(t, expiredPage, "factory-accounts").Rows
	if rowsExp[1].Badge != "已过期" || rowsExp[1].Action == nil || rowsExp[1].Action.ID != "factory.addLogin" || rowsExp[1].Action.Title != "重新登录" {
		t.Fatalf("expected expired Account B row to offer '重新登录', got %+v", rowsExp[1])
	}

	// 8. Zero token / refresh_token / base64 snapshot leakage across all surfaces, storage, and logs!
	e.SetLocale("en")
	enPage := e.RenderPage()
	secretsToHide := []string{tokAExpired, tokAFresh, tokBExpired, tokBFresh, "rt-A-1", "rt-A-2", "rt-B-1", "rt-B-2", "private diagnostic", base64.StdEncoding.EncodeToString(bVaultBytes)}
	jsonContainsAll(t, enPage, []string{"Active", "Sign in"}, secretsToHide...)
	jsonContainsAll(t, e.RenderPopover(), nil, append([]string{"factory.switchLocal", "factory.select"}, secretsToHide...)...)
	host.mu.Lock()
	for _, v := range []any{host.storage, host.logs, host.menuBarPushes, host.badges} {
		jsonContainsAll(t, v, nil, secretsToHide...)
	}
	host.mu.Unlock()

	// 9. Removing Account B deletes its vault snapshot cleanly!
	factoryAction(t, e, "factory.remove", map[string]any{"values": map[string]any{"accountId": idB, "confirm": true}})
	if _, ok := host.secrets[store.FactoryAuthSnapVaultKey(idB)]; ok {
		t.Fatalf("expected Account B vault snapshot deleted on remove")
	}
	if len(e.factoryCopy().Accounts) != 1 || e.factoryCopy().Accounts[0].ID != idA {
		t.Fatalf("expected only Account A remaining after removal")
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

func TestFactoryStorageFailureRollbackAndCancelLogin(t *testing.T) {
	host := &factoryFailingKV{fakeHostClient: newFakeHost(), fail: false}
	api := newFactoryFixture(t)
	e := api.engine(host)
	defer e.Stop()

	fakeHome := t.TempDir()
	fdir := filepath.Join(fakeHome, ".factory")
	_ = os.MkdirAll(fdir, 0o700)
	tokA := makeFactoryTestJWT("person-A", "studio@example.com", "org-1", "client-cli", api.clock.Add(2*time.Hour))
	blobA := makeEncryptedFactoryBlob(t, api.key, tokA, "rt-1", "org-1", "global")
	_ = os.WriteFile(filepath.Join(fdir, "auth.v2.loginkeychain"), blobA, 0o600)
	env := localsubs.Env{HomeDir: fakeHome, Getenv: func(string) string { return "" }}
	e.SetFactoryEnv(env)
	e.EnsureLoaded(context.Background())

	// Failed KV commit on import must not leave orphaned vault snapshot.
	host.fail = true
	factoryAction(t, e, "factory.importCurrent", nil)
	if len(host.secrets) != 0 || len(e.factoryCopy().Accounts) != 0 {
		t.Fatalf("failed import left secret or account behind")
	}

	// Succeed import, then fail KV commit on remove -> both account and snapshot must be restored!
	host.fail = false
	factoryAction(t, e, "factory.importCurrent", nil)
	id := e.factoryCopy().Accounts[0].ID
	host.fail = true
	factoryAction(t, e, "factory.remove", map[string]any{"accountId": id, "values": map[string]any{"confirm": true}})
	if len(e.factoryCopy().Accounts) != 1 || host.secrets[store.FactoryAuthSnapVaultKey(id)] == "" {
		t.Fatalf("failed remove did not restore both account and encrypted login snapshot")
	}

	// Cancel active login cleans up temp staging dir immediately.
	var staged string
	e.factoryLoginLauncher = func(string, bool) (*localsubs.DroidLoginSession, error) {
		root := t.TempDir()
		staged = root
		return &localsubs.DroidLoginSession{RootDir: root, DoneMarker: filepath.Join(root, ".login-done")}, nil
	}
	factoryAction(t, e, "factory.addLogin", nil)
	factoryAction(t, e, "factory.cancelBind", nil)
	e.wg.Wait()
	if _, err := os.Stat(staged); !os.IsNotExist(err) {
		t.Fatalf("expected cancelled login temp dir removed, err=%v", err)
	}
}

func TestFactoryModeAAutoFollowAndPopoverRetention(t *testing.T) {
	host := newFakeHost()
	api := newFactoryFixture(t)
	e := api.engine(host)
	defer e.Stop()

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
	e.EnsureLoaded(context.Background())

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
		SchemaVersion: store.FactorySchemaVersionV2,
		Selected:      "fa0",
		Accounts: []store.FactoryAccount{
			{
				ID: "fa0", Label: "longaccountone@example.com", Region: "global",
				Identity: store.FactoryIdentity{UserID: "u0", OrgID: "org-shared"}, Status: "available", HasLocalAuth: true,
				Quotas: []store.QuotaItem{
					{Kind: store.QuotaKindPercent, Pool: "standard", Window: "fiveHour", Amount: 100},
					{Kind: store.QuotaKindPercent, Pool: "standard", Window: "sevenDay", Amount: 52},
					{Kind: store.QuotaKindPercent, Pool: "standard", Window: "monthly", Amount: 86},
					{Kind: store.QuotaKindPercent, Pool: "core", Window: "sevenDay", Amount: 11},
				},
			},
			{
				ID: "fa1", Label: "longaccounttwo@example.com", Region: "global",
				Identity: store.FactoryIdentity{UserID: "u1", OrgID: "org-shared"}, Status: "available", HasLocalAuth: true,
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

	// 1. Global popover quick actions must NOT contain Factory-specific switch buttons.
	pop0 := e.RenderPopover()
	jsonContainsAll(t, pop0, []string{"long…one"}, "factory.switchLocal", "factory.select")

	// 2. Switching locally to u1 auto-follows fa1, promotes Factory into Bento, and invalidates "page" once.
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
	api.mu.Lock()
	api.clock = api.clock.Add(5 * time.Second)
	api.mu.Unlock()

	popAuto := e.RenderPopover()
	host.mu.Lock()
	targets := append([]string(nil), host.invalidateTargets...)
	host.invalidateTargets = nil
	host.mu.Unlock()
	if len(targets) != 1 || targets[0] != "page" {
		t.Fatalf("expected RenderPopover local switch to invalidate 'page', got %v", targets)
	}
	_ = e.RenderPage()
	host.mu.Lock()
	pingPong := append([]string(nil), host.invalidateTargets...)
	host.mu.Unlock()
	if len(pingPong) != 0 {
		t.Fatalf("expected zero ping-pong invalidates, got %v", pingPong)
	}
	found := false
	for _, it := range popAuto.Blocks[0].Items.([]UIMetricItem) {
		if it.ID == "card-local-droid" && it.Label == "Factory" && strings.Contains(it.Detail, "long…two") && it.Value == "100%" && it.Badge == "使用中" {
			found = true
		}
	}
	if !found {
		t.Fatalf("expected promoted healthy Factory card in pop-bento-cards, got %+v", popAuto.Blocks[0].Items)
	}

	// 3. Unmatched local active account offers 1-click '收录当前账号' callout on Factory page!
	factoryAction(t, e, "edit.open", map[string]any{"focusKind": "local", "localId": store.FactoryLocalID})
	activeMu.Lock()
	active = &store.FactoryActiveSession{
		Identity: store.FactoryIdentity{UserID: "u3", OrgID: "org-other"},
		Tier:     "enterprise",
		Source:   "org_settings",
	}
	activeMu.Unlock()
	api.mu.Lock()
	api.clock = api.clock.Add(5 * time.Second)
	api.mu.Unlock()
	unmatchedPage := e.RenderPage()
	jsonContainsAll(t, unmatchedPage, []string{"factory-local-unmatched", "factory.importCurrent", "收录当前账号"})

	// 4. Compact popover keeps crisp "Factory" header (account handle shown in full-width Detail);
	// main-page cards show abbreviated handle in header.
	if got := factoryCardLabel("Factory · alice@example.com", true); got != "Factory" {
		t.Fatalf("expected compact Factory header without truncation risk, got %q", got)
	}
	if got := factoryAccountShortHandle("Factory · alice@example.com"); got != "alice" {
		t.Fatalf("expected short email handle, got %q", got)
	}
	if got := factoryAccountShortHandle("Factory · longaccountone@example.com"); got != "long…one" {
		t.Fatalf("expected abbreviated email handle, got %q", got)
	}
	if got := factoryCardLabel("Factory · longaccountone@example.com", false); got != "Factory · long…one" {
		t.Fatalf("expected main-page abbreviated email handle, got %q", got)
	}
}

func TestFactorySavedOrganizationAndRegionIsolation(t *testing.T) {
	ctx := context.Background()
	host := newFakeHost()
	f := newFactoryFixture(t)
	e := f.engine(host)
	defer e.Stop()
	e.SetFactoryEnv(localsubs.Env{HomeDir: t.TempDir(), Getenv: func(string) string { return "" }})
	e.SetFactoryActiveReader(func() *store.FactoryActiveSession { return nil })
	e.loadInitialState(ctx)
	type wanted struct{ org, host string }
	byToken := map[string]wanted{}
	var ids []string
	for i, org := range []string{"factory-a", "factory-b", ""} {
		id := fmt.Sprintf("f-%d", i)
		region, destination := "global", "api.factory.ai"
		if i == 1 {
			region, destination = "eu", "api.eu.factory.ai"
		}
		tok := makeFactoryTestJWT("user-"+id, "", "workos-claim", "client", f.clock.Add(time.Hour))
		byToken[tok] = wanted{org, destination}
		blob := makeEncryptedFactoryBlob(t, f.key, tok, "", org, region)
		if err := host.SecretSet(ctx, store.FactoryAuthSnapVaultKey(id), base64.StdEncoding.EncodeToString(blob)); err != nil {
			t.Fatal(err)
		}
		ids = append(ids, id)
		e.state.Factory.Accounts = append(e.state.Factory.Accounts, store.FactoryAccount{ID: id, Identity: store.FactoryIdentity{UserID: "user-" + id, OrgID: org}, Region: region, HasLocalAuth: true})
	}
	e.factoryClient.Client = &http.Client{Transport: factoryTransportFunc(func(r *http.Request) (*http.Response, error) {
		v, ok := byToken[strings.TrimPrefix(r.Header.Get("Authorization"), "Bearer ")]
		if !ok || r.URL.Host != v.host || r.URL.Path != "/api/billing/limits" || r.Header.Get("X-Factory-Org-Id") != v.org || r.Header.Get("X-Factory-Client") != "cli" {
			t.Error("wrong saved session organization, client or region")
		}
		return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(factoryFixtureBody(20, 30, 0)))}, nil
	})}
	var wg sync.WaitGroup
	for _, id := range ids {
		wg.Add(1)
		go func() { defer wg.Done(); e.refreshFactoryAccount(ctx, id) }()
	}
	wg.Wait()
	for _, a := range e.factoryCopy().Accounts {
		if a.Status != "available" || len(a.Quotas) < 1 || a.Quotas[0].Amount != 80 {
			t.Fatalf("missing reading: %s", a.Status)
		}
	}
}
