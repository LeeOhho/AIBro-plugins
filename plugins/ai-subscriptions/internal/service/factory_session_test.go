package service

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"aibro.plugins/ai-subscriptions/internal/localsubs"
	"aibro.plugins/ai-subscriptions/internal/store"
)

type factorySaveHost struct {
	*fakeHostClient
	failures int
	writes   int
}

func (h *factorySaveHost) SecretSet(ctx context.Context, key, value string) error {
	if key == store.FactoryAuthSnapVaultKey("test") {
		h.writes++
		if h.failures > 0 {
			h.failures--
			return errors.New("temporary vault failure")
		}
	}
	return h.fakeHostClient.SecretSet(ctx, key, value)
}

type renewalFixture struct {
	*factoryFixture
	engine             *Engine
	host               *factorySaveHost
	path               string
	initial, rotated   []byte
	oldToken, newToken string
}

func factoryRenewal(t *testing.T, live bool, ttl time.Duration) *renewalFixture {
	t.Helper()
	f := newFactoryFixture(t)
	h := &factorySaveHost{fakeHostClient: newFakeHost()}
	e := f.engine(h)
	t.Cleanup(e.Stop)
	home := t.TempDir()
	e.SetFactoryEnv(localsubs.Env{HomeDir: home, Getenv: func(string) string { return "" }})
	r := &renewalFixture{factoryFixture: f, engine: e, host: h, path: filepath.Join(home, ".factory", "auth.v2.loginkeychain")}
	if err := os.MkdirAll(filepath.Dir(r.path), 0700); err != nil {
		t.Fatal(err)
	}
	r.oldToken = makeFactoryTestJWT("test", "", "workos", "", f.clock.Add(ttl))
	r.newToken = makeFactoryTestJWT("test", "", "workos", "", f.clock.Add(time.Hour))
	r.initial = makeEncryptedFactoryBlob(t, f.key, r.oldToken, "first+one", "org", "global")
	r.rotated = makeEncryptedFactoryBlob(t, f.key, r.newToken, "rotated+two", "org", "global")
	f.refreshMap["first+one"] = struct{ access, refresh string }{r.newToken, "rotated+two"}
	f.bodies[r.newToken] = factoryFixtureBody(20, 40, 0)
	if live {
		if err := os.WriteFile(r.path, r.initial, 0600); err != nil {
			t.Fatal(err)
		}
	}
	h.secrets[store.FactoryAuthSnapVaultKey("test")] = base64.StdEncoding.EncodeToString(r.initial)
	accounts := []store.FactoryAccount{{ID: "test", Identity: store.FactoryIdentity{UserID: "test", OrgID: "org"}, Status: "session_expired", HasLocalAuth: true, AuthBlobSHA256: localsubs.HashAuthBlob(r.initial)}}
	if err := h.StorageSet(context.Background(), store.FactoryStorageKey, store.FactoryState{SchemaVersion: store.FactorySchemaVersionV2, Accounts: accounts}); err != nil {
		t.Fatal(err)
	}
	e.loadInitialState(context.Background())
	return r
}
func (r *renewalFixture) read() store.FactoryAccount {
	r.engine.refreshFactoryAccount(context.Background(), "test")
	return r.engine.factoryCopy().Accounts[0]
}

func (r *renewalFixture) assertCurrent(t *testing.T, a store.FactoryAccount) {
	t.Helper()
	if a.Status != "available" || len(a.Quotas) != 7 || a.Quotas[0].Amount != 80 {
		t.Fatalf("status=%s outcome=%s readings=%d", a.Status, a.Renewal, len(a.Quotas))
	}
}

func TestFactoryDroidRenewalAndSaveRecovery(t *testing.T) {
	for _, loc := range []string{"active", "saved"} {
		t.Run(loc, func(t *testing.T) {
			r := factoryRenewal(t, loc == "active", -time.Hour)
			r.host.failures = 3
			a := r.read()
			r.assertCurrent(t, a)
			if a.Renewal != "renewed_droid_client" || r.calls["refresh:first+one"] != 1 || r.host.writes != 3 {
				t.Fatal("expected one default-client renewal, with all save retries")
			}
			r.assertCurrent(t, r.read())
			blob, status := r.engine.factoryVaultBlob(context.Background(), "test")
			auth, err := localsubs.DecryptDroidAuthBlob(blob, r.key)
			if status != "available" || err != nil || auth.RefreshToken != "rotated+two" || auth.AccessToken != r.newToken || r.calls["refresh:first+one"] != 1 || r.host.writes != 4 {
				t.Fatal("rotation not recovered before next reading")
			}
			disk, err := os.ReadFile(r.path)
			if loc == "active" && (err != nil || !bytes.Equal(disk, blob)) || loc == "saved" && !os.IsNotExist(err) {
				t.Fatal("rotation crossed storage boundaries")
			}
			for _, out := range []any{r.host.storage, r.host.logs, r.engine.RenderPage(), r.engine.RenderPopover()} {
				jsonContainsAll(t, out, nil, "first+one", "rotated+two", r.oldToken, r.newToken, base64.StdEncoding.EncodeToString(blob))
			}
		})
	}
}

func TestFactoryGrantSettlement(t *testing.T) {
	for _, loc := range []string{"active", "saved"} {
		t.Run(loc, func(t *testing.T) {
			r := factoryRenewal(t, loc == "active", -time.Hour)
			r.revokedRTs["first+one"] = true
			var writer sync.WaitGroup
			r.engine.factoryClient.Client = &http.Client{Transport: factoryTransportFunc(func(req *http.Request) (*http.Response, error) {
				if req.Method == "POST" {
					writer.Add(1)
					go func() {
						defer writer.Done()
						time.Sleep(45 * time.Millisecond)
						if loc == "active" {
							locks, err := localsubs.AcquireDroidLocks(filepath.Dir(r.path))
							if err != nil {
								t.Error("waiting with Droid locks held")
								return
							}
							defer locks.Release()
							if err := os.WriteFile(r.path, r.rotated, 0600); err != nil {
								t.Error(err)
							}
						} else {
							if err := r.host.SecretSet(context.Background(), store.FactoryAuthSnapVaultKey("test"), base64.StdEncoding.EncodeToString(r.rotated)); err != nil {
								t.Error(err)
							}
						}
					}()
				}
				return r.roundTrip(req)
			})}
			a := r.read()
			writer.Wait()
			r.assertCurrent(t, a)
			b, _ := r.engine.factoryVaultBlob(context.Background(), "test")
			if a.Renewal != "adopted" || r.calls["refresh:first+one"] != 1 || r.calls["refresh:rotated+two"] != 0 || !bytes.Equal(b, r.rotated) {
				t.Fatal("stale credential was replayed or replacement was lost")
			}
		})
	}
}

func TestFactoryTransientFailureKeepsValidAccess(t *testing.T) {
	for _, code := range []int{400, 401, 403, 429, 503} {
		r := factoryRenewal(t, true, time.Minute)
		r.bodies[r.oldToken] = factoryFixtureBody(20, 40, 0)
		r.engine.factoryClient.Client = &http.Client{Transport: factoryTransportFunc(func(req *http.Request) (*http.Response, error) {
			if req.Method == "POST" {
				return &http.Response{StatusCode: code, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(`{"error":"custom","error_description":"private diagnostic"}`))}, nil
			}
			return r.roundTrip(req)
		})}
		a := r.read()
		r.assertCurrent(t, a)
		if a.Renewal == "" || a.Renewal == "invalid_grant" || r.host.writes > 0 {
			t.Fatalf("temporary %d treated as an expired sign-in", code)
		}
		jsonContainsAll(t, r.host.storage, nil, "private diagnostic", "first+one")
		r.engine.factoryClient.Client = &http.Client{Transport: factoryTransportFunc(r.roundTrip)}
		r.assertCurrent(t, r.read())
		if r.calls["refresh:first+one"] != 1 {
			t.Fatal("automatic retry not performed")
		}
	}
}

func TestFactoryExpiredGrantRechecksLoginWithoutReplaying(t *testing.T) {
	r := factoryRenewal(t, true, -time.Hour)
	r.revokedRTs["first+one"] = true
	for range 2 {
		a := r.read()
		if a.Status != "session_expired" || a.Renewal != droidRejectedDefault || r.calls["refresh:first+one"] != 1 || r.host.writes != 0 {
			t.Fatal("rejected grant not retired cleanly")
		}
	}
	if err := os.WriteFile(r.path, r.rotated, 0600); err != nil {
		t.Fatal(err)
	}
	r.assertCurrent(t, r.read())
	if r.calls["refresh:first+one"] != 1 || r.calls["refresh:rotated+two"] != 0 {
		t.Fatal("unexpected exchange after Droid sign-in")
	}
}

func TestFactoryTransientNetworkAndLockContention(t *testing.T) {
	t.Run("busy", func(t *testing.T) {
		r := factoryRenewal(t, true, -time.Hour)
		lock, err := localsubs.AcquireDroidLocks(filepath.Dir(r.path))
		if err != nil {
			t.Fatal(err)
		}
		done := make(chan struct{})
		go func() {
			defer close(done)
			defer lock.Release()
			time.Sleep(45 * time.Millisecond)
			if err := os.WriteFile(r.path, r.rotated, 0600); err != nil {
				t.Error(err)
			}
		}()
		a := r.read()
		<-done
		r.assertCurrent(t, a)
		if r.calls["refresh:first+one"] != 0 || r.calls["refresh:rotated+two"] != 0 {
			t.Error("consumed grant despite completed Droid rotation")
		}
	})
	t.Run("temporary", func(t *testing.T) {
		r := factoryRenewal(t, true, -time.Hour)
		posts := 0
		r.engine.factoryClient.Client = &http.Client{Transport: factoryTransportFunc(func(req *http.Request) (*http.Response, error) {
			if req.Method == "POST" {
				posts++
				if posts == 1 {
					return &http.Response{StatusCode: 503, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(""))}, nil
				}
			}
			return r.roundTrip(req)
		})}
		r.assertCurrent(t, r.read())
		if posts != 2 {
			t.Fatalf("wanted one bounded network retry got %d", posts)
		}
	})
}
func TestFactoryLimits401AfterRotationIsNotLogout(t *testing.T) {
	r := factoryRenewal(t, true, time.Minute*15)
	delete(r.bodies, r.newToken)
	a := r.read()
	if a.Status != "unverified" || a.Renewal != "renewed_droid_client" || r.calls["refresh:first+one"] != 1 || r.calls["refresh:rotated+two"] != 0 {
		t.Fatal("a quota failure was treated as a revoked refresh grant")
	}
	r.bodies[r.newToken] = factoryFixtureBody(20, 40, 0)
	r.assertCurrent(t, r.read())
	if r.calls["refresh:rotated+two"] != 0 {
		t.Fatal("spent fresh grant while quota was available")
	}
}

func TestFactoryConcurrentRenewalAndLateRemoval(t *testing.T) {
	for _, scenario := range []string{"manual_and_scheduled", "removed", "replaced"} {
		t.Run(scenario, func(t *testing.T) {
			r := factoryRenewal(t, false, -time.Hour)
			started, finish := make(chan struct{}), make(chan struct{})
			var pause sync.Once
			r.engine.factoryClient.Client = &http.Client{Transport: factoryTransportFunc(func(req *http.Request) (*http.Response, error) {
				if req.Method == "POST" {
					pause.Do(func() { close(started); <-finish })
				}
				return r.roundTrip(req)
			})}
			done := make(chan struct{})
			go func() {
				defer close(done)
				r.engine.refreshFactoryAccountInternal(context.Background(), "test", true)
			}()
			select {
			case <-started:
			case <-time.After(2 * time.Second):
				close(finish)
				<-done
				t.Fatal("background renewal did not start")
			}
			var newer []byte
			switch scenario {
			case "manual_and_scheduled":
				r.engine.refreshFactoryAccount(context.Background(), "test")
			case "removed":
				r.engine.removeFactory(context.Background(), "test")
			case "replaced":
				newer = makeEncryptedFactoryBlob(t, r.key, r.newToken, "already-saved", "org", "global")
				if err := r.host.SecretSet(context.Background(), store.FactoryAuthSnapVaultKey("test"), base64.StdEncoding.EncodeToString(newer)); err != nil {
					t.Error(err)
				}
			}
			close(finish)
			<-done
			if r.calls["refresh:first+one"] != 1 {
				t.Fatal("overlapping refreshes submitted the same grant more than once")
			}
			b, s := r.engine.factoryVaultBlob(context.Background(), "test")
			switch scenario {
			case "manual_and_scheduled":
				r.assertCurrent(t, r.engine.factoryCopy().Accounts[0])
			case "removed":
				if s != "missing_snapshot" || len(r.engine.factoryCopy().Accounts) > 0 {
					t.Fatal("late save resurrected an account")
				}
			case "replaced":
				if !bytes.Equal(b, newer) || r.engine.factoryCopy().Accounts[0].AuthBlobSHA256 != localsubs.HashAuthBlob(r.initial) {
					t.Fatal("late save replaced newer login or published its obsolete result")
				}
			}
		})
	}
}

func TestFactoryRecoveredFromCachedRejection(t *testing.T) {
	r := factoryRenewal(t, true, -time.Hour)
	e := r.engine
	ctx := context.Background()
	e.mu.Lock()
	e.state.Factory.Accounts[0].Renewal = "invalid_grant"
	e.state.Factory.LocalActive = &store.FactoryActiveSession{AuthBlobSHA256: localsubs.HashAuthBlob(r.initial)}
	e.mu.Unlock()
	if !e.recoverChangedFactoryLogin(ctx) || len(r.calls) != 0 || e.factoryCopy().Accounts[0].Renewal != droidRejectedDefault {
		t.Fatal("legacy rejection must be verified locally, without a token exchange")
	}
	if e.recoverChangedFactoryLogin(ctx) {
		t.Error("unchanged rejection cannot retrigger recovery")
	}
	if err := os.WriteFile(r.path, r.rotated, 0600); err != nil {
		t.Fatal(err)
	}
	e.mu.Lock()
	e.state.Factory.LocalActive = &store.FactoryActiveSession{AuthBlobSHA256: localsubs.HashAuthBlob(r.rotated)}
	e.mu.Unlock()
	if !e.recoverChangedFactoryLogin(ctx) {
		t.Fatal("missed Droid sign-in with a fresh application cache")
	}
	r.assertCurrent(t, e.factoryCopy().Accounts[0])
	if r.calls["refresh:first+one"] != 0 || r.calls["refresh:rotated+two"] != 0 {
		t.Fatal("rotated a fresh replacement session")
	}
}
func TestFactoryLiveQuotaSupersedesRejectedDuplicate(t *testing.T) {
	id := store.FactoryIdentity{UserID: "test", OrgID: "org"}
	st := store.NewDefaultState()
	st.Factory.Accounts = []store.FactoryAccount{{ID: "saved", Identity: id, Label: "Factory", Status: "session_expired", Renewal: droidRejected}}
	st.LocalSubs = []store.LocalSubSnapshot{{ID: store.FactoryLocalID, Name: "Factory", FactoryIdentity: &id, Status: "available", LastCheckedAt: "2026-12-18T00:00:00Z", Quotas: []store.QuotaItem{
		{Kind: "percent", Pool: "standard", Window: "fiveHour", Amount: 42}, {Kind: "percent", Pool: "core", Window: "monthly", Amount: 64}, {Kind: "money", Amount: 0},
	}}}
	opts := DefaultOptions()
	opts.EnableLocalAutoDetect = true
	v := readableFactoryView(st, opts, false)
	if len(v.Accounts) != 1 || v.Selected.ID != "saved" || v.Selected.Status != "available" || len(v.Selected.Quotas) != 2 || v.Selected.Quotas[0].Amount != 42 {
		t.Fatal("stored rejection hid verified same-account limits")
	}
	if st.Factory.Accounts[0].Status != "session_expired" || len(st.Factory.Accounts[0].Quotas) != 0 {
		t.Fatal("view fallback must not edit stored account")
	}
	id.OrgID = "other"
	other := readableFactoryView(st, opts, false)
	if len(other.Accounts) != 2 || other.Accounts[0].Status != "session_expired" || other.Selected.ID == "saved" {
		t.Fatal("merged different Factory organizations")
	}
}

func TestFactorySameExpiryVaultReplacement(t *testing.T) {
	r := factoryRenewal(t, true, time.Hour)
	r.engine.mu.Lock()
	r.engine.state.Factory.Accounts[0].Renewal = droidRejectedDefault
	r.engine.mu.Unlock()
	// A second session may be issued in the same second with a different
	// refresh credential and the same JWT expiry.
	if err := r.host.SecretSet(context.Background(), store.FactoryAuthSnapVaultKey("test"), base64.StdEncoding.EncodeToString(r.rotated)); err != nil {
		t.Fatal(err)
	}
	for range 2 {
		r.assertCurrent(t, r.read())
	}
	b, _ := r.engine.factoryVaultBlob(context.Background(), "test")
	if !bytes.Equal(b, r.rotated) || r.calls["refresh:first+one"] > 0 || r.calls["refresh:rotated+two"] > 0 {
		t.Fatal("vault replacement was rolled back")
	}
}

func TestFactoryRejectionRequiresMatchingDroidAndVault(t *testing.T) {
	droid := "client_01HNM792M5G5G1A2THWPXKFMXB"
	for _, tc := range []struct {
		client     string
		live, same bool
		want       string
	}{
		{droid, true, true, droidRejected}, {"", true, true, droidRejectedDefault}, {"different", true, true, "invalid_grant"},
		{droid, false, true, "invalid_grant"}, {droid, true, false, "invalid_grant"},
	} {
		s := &factoryLogin{auth: &localsubs.DroidAuthPayload{ClientID: tc.client}, hash: "a", vaultHash: "b", live: tc.live}
		if tc.same {
			s.vaultHash = s.hash
		}
		if s.rejection() != tc.want {
			t.Fatal("attributed rejection to an unverified source")
		}
	}
}
func TestFactoryVisibleLoginChangeTriggersOneRecovery(t *testing.T) {
	r := factoryRenewal(t, true, -time.Hour)
	e := r.engine
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	e.mu.Lock()
	e.rootCtx = ctx
	e.options.EnableLocalAutoDetect = true
	e.state.Factory.Accounts[0].Renewal = droidRejectedDefault
	e.state.Factory.LocalActive = &store.FactoryActiveSession{AuthBlobSHA256: localsubs.HashAuthBlob(r.initial)}
	e.mu.Unlock()
	e.SetFactoryActiveReader(func() *store.FactoryActiveSession {
		return &store.FactoryActiveSession{AuthBlobSHA256: localsubs.HashAuthBlob(r.rotated)}
	})
	if err := os.WriteFile(r.path, r.rotated, 0600); err != nil {
		t.Fatal(err)
	}
	e.RenderPopover()
	e.wg.Wait()
	r.assertCurrent(t, e.factoryCopy().Accounts[0])
	e.RenderPage()
	e.wg.Wait()
	if r.calls[r.newToken+"/api/billing/limits"] != 1 || r.calls["refresh:first+one"] != 0 {
		t.Error("unexpected refresh on repeated render")
	}
}
