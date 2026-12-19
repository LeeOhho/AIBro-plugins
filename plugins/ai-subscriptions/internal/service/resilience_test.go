package service

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync/atomic"
	"testing"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/hostrpc"
	"aibro.plugins/ai-subscriptions/internal/localsubs"
	"aibro.plugins/ai-subscriptions/internal/store"
)

func TestRejectUnsafeSubscriptionState(t *testing.T) {
	for _, tc := range []struct{ key, value string }{
		{store.StateStorageKey, `{"schemaVersion":42,"providers":[]}`},
		{store.FactoryStorageKey, `{"schemaVersion":42}`},
		{store.StateStorageKey, `{"providers":[{"id":"p"},{"id":"p"}]}`},
		{store.StateStorageKey, `{"providers":[{"id":"p","credentials":[{"id":"c"},{"id":"c"}]}]}`},
		{store.StateStorageKey, `{"providers":[{"id":"p"}],"removedServices":[{"provider":{"id":"p"},"receipt":"undo"}]}`},
		{store.FactoryStorageKey, `{"schemaVersion":2,"accounts":[{"id":"x"},{"id":"x"}]}`},
	} {
		h := newFakeHost()
		h.storage[tc.key] = []byte(tc.value)
		if _, err := store.LoadState(context.Background(), h); err == nil {
			t.Errorf("ambiguous or future record allowed in %s", tc.key)
		}
	}
}

type interruptedHost struct {
	*serviceFailHost
	denySecretWrite  bool
	denySecretDelete bool
}

func (h *interruptedHost) SecretSet(ctx context.Context, key, value string) error {
	if h.denySecretWrite {
		return errors.New("simulated write failure")
	}
	return h.fakeHostClient.SecretSet(ctx, key, value)
}
func (h *interruptedHost) SecretDelete(ctx context.Context, key string) error {
	if h.denySecretDelete {
		return errors.New("simulated deletion failure")
	}
	return h.fakeHostClient.SecretDelete(ctx, key)
}

func TestFactoryMigrationCommitsBeforeCleanup(t *testing.T) {
	h := &interruptedHost{serviceFailHost: &serviceFailHost{fakeHostClient: newFakeHost(), failSet: true}}
	h.storage[store.FactoryStorageKey] = []byte(`{"accounts":[{"id":"old"}]}`)
	h.secrets[store.FactoryVaultKey("old")] = "fixture"
	h.secrets[store.ProviderVaultKey("unrelated")] = "preserve"
	restart := func() *Engine {
		e := NewEngine(h, nil, nil)
		e.options.EnableLocalAutoDetect = false
		e.loadInitialState(context.Background())
		return e
	}
	e := restart()
	if len(e.state.Factory.Accounts) != 1 || len(h.secrets) != 2 {
		t.Fatal("failed metadata write lost a record or an encrypted secret")
	}
	h.failSet = false
	h.denySecretDelete = true
	restart()
	if len(h.secrets) != 2 {
		t.Fatal("expected an outstanding cleanup")
	}
	h.denySecretDelete = false
	e = restart()
	if len(h.secrets) != 1 || h.secrets[store.ProviderVaultKey("unrelated")] != "preserve" || len(e.state.Factory.Accounts) != 0 {
		t.Fatal("restart did not complete only the pending cleanup")
	}
}

func TestLegacyMigrationOnlyMarksDurableImports(t *testing.T) {
	for _, failure := range []string{"vault", "metadata"} {
		t.Run(failure, func(t *testing.T) {
			h := &interruptedHost{serviceFailHost: &serviceFailHost{fakeHostClient: newFakeHost(), failSet: failure == "metadata"}, denySecretWrite: failure == "vault"}
			h.legacyExport = &hostrpc.LegacyProvidersExport{Providers: []hostrpc.LegacyProviderExport{
				{Name: "Example", BaseURL: "https://example.com/v1", Credentials: []hostrpc.LegacyCredentialExport{{Label: "Key", APIKey: "fixture-storage-example"}}}}}
			e := NewEngine(h, nil, nil)
			e.loadedFlag.Store(true)
			e.ApplyHostCapabilities([]string{"host.legacyProviders"})
			ctx := context.Background()
			e.maybeMigrateLegacyProviders(ctx)
			if len(e.state.Providers) != 0 || e.state.LegacyMigrated || len(h.secrets) != 0 {
				t.Fatal("failed migration left a partial account or blocked retry")
			}
			h.denySecretWrite = false
			h.failSet = false
			e.maybeMigrateLegacyProviders(ctx)
			e.maybeMigrateLegacyProviders(ctx)
			st, err := store.LoadState(ctx, h)
			if err != nil || !st.LegacyMigrated || len(st.Providers) != 1 || len(h.secrets) != 1 || st.TotalCredentialCount() != 1 {
				t.Fatal("failed to retry exactly once")
			}
		})
	}
}

func TestQuotaIgnoresLateAndUnmeasuredResults(t *testing.T) {
	h := newFakeHost()
	ctx := context.Background()
	first, release := make(chan struct{}), make(chan struct{})
	var seq atomic.Int32
	prober := &fakeAPIProber{probeResp: func(_ config.Source) *gatewayv1.ProbeSourceResponse {
		amount := "42"
		switch seq.Add(1) {
		case 1:
			close(first)
			<-release
			amount = "1"
		case 3:
			return &gatewayv1.ProbeSourceResponse{Reachable: true}
		}
		return &gatewayv1.ProbeSourceResponse{Reachable: true, Quota: []*gatewayv1.QuotaMetric{{
			Kind: gatewayv1.QuotaMetricKind_QUOTA_METRIC_KIND_MONEY, Currency: "USD", AmountDecimal: amount,
		}}}
	}}
	e := NewEngine(h, nil, prober)
	e.loadedFlag.Store(true)
	e.state.Providers = []store.ProviderRecord{{ID: "p", Name: "example", BaseURL: "https://example.com/v1", Credentials: []store.CredentialRecord{{ID: "c", Enabled: true}}}}
	if err := store.SaveProviderSecrets(ctx, h, "p", map[string]string{"c": "fixture"}); err != nil {
		t.Fatal(err)
	}
	probe := func() { e.RefreshProvider(ctx, "p") }
	done := make(chan struct{})
	go func() { defer close(done); probe() }()
	<-first
	probe()
	close(release)
	<-done
	get := func() store.CredentialRecord { return e.state.Providers[0].Credentials[0] }
	if len(get().Quotas) != 1 || get().Quotas[0].Amount != 42 {
		t.Error("older result overwrote current quota")
	}
	probe()
	if len(get().Quotas) != 0 || get().LastBalance == nil || get().LastBalance.Amount != 42 {
		t.Error("empty reading refreshed a historical balance")
	}
}

type retiringLocalScanner struct{ first, release chan struct{} }

func readingForTest(id string, value float64) store.LocalSubSnapshot {
	return store.LocalSubSnapshot{ID: id, Name: id, Status: "available", Quotas: []store.QuotaItem{{Kind: store.QuotaKindPercent, Amount: value}}}
}
func (r retiringLocalScanner) ScanAll(ctx context.Context) []store.LocalSubSnapshot {
	close(r.first)
	<-r.release
	return []store.LocalSubSnapshot{readingForTest("one", 11), readingForTest("other", 21)}
}
func (r retiringLocalScanner) ScanOne(_ context.Context, id string) (store.LocalSubSnapshot, bool) {
	return readingForTest(id, 73), true
}
func TestLocalSubscriptionLatestRequestWinsPerTool(t *testing.T) {
	for _, mode := range []string{"refresh", "cancel", "disable"} {
		t.Run(mode, func(t *testing.T) {
			r := retiringLocalScanner{make(chan struct{}), make(chan struct{})}
			e := NewEngine(nil, nil, nil)
			e.SetLocalScanner(r)
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			done := make(chan struct{})
			go func() { defer close(done); e.RefreshLocalSubs(ctx) }()
			<-r.first
			switch mode {
			case "refresh":
				e.RefreshSingleLocalSub(ctx, "one")
			case "cancel":
				cancel()
			case "disable":
				e.ApplyOptions(map[string]any{"enableLocalAutoDetect": false})
			}
			close(r.release)
			<-done
			var ids []string
			for _, v := range e.state.LocalSubs {
				ids = append(ids, v.ID)
				if v.ID == "one" && v.Quotas[0].Amount != 73 {
					t.Error("late scan overwrote newer individual result")
				}
			}
			if mode == "refresh" && (len(ids) != 2 || !strings.Contains(strings.Join(ids, " "), "other")) {
				t.Error("unrelated reading was lost")
			}
			if mode != "refresh" && len(ids) != 0 {
				t.Fatal("cancelled query published readings")
			}
		})
	}
}

type blockingDiscovery struct{ started, release chan struct{} }

func (r blockingDiscovery) ScanLocalAPIs(ctx context.Context) []localsubs.DiscoveredAPIURL {
	close(r.started)
	<-r.release
	return (&explicitScanner{}).ScanLocalAPIs(ctx)
}

func TestShutdownDoesNotRecreatePendingImport(t *testing.T) {
	e := NewEngine(newFakeHost(), nil, nil)
	e.loadedFlag.Store(true)
	r := blockingDiscovery{make(chan struct{}), make(chan struct{})}
	e.SetLocalAPIScanner(r)
	done := make(chan struct{})
	go func() { defer close(done); e.collectLocalAPIs(context.Background(), true) }()
	<-r.started
	e.Stop()
	close(r.release)
	<-done
	if e.scanSession != nil {
		t.Error("a stopped collector retained import candidates")
	}
	var ran atomic.Bool
	e.launchBackground(func(ctx context.Context) { ran.Store(true) })
	e.wg.Wait()
	if ran.Load() {
		t.Error("a worker started after shutdown")
	}
}

func TestLegacyDeleteDoesNotOrphanCredentials(t *testing.T) {
	ctx := context.Background()
	for _, mode := range []string{"provider", "key", "uncertain", "no-confirmation"} {
		t.Run(mode, func(t *testing.T) {
			h := &serviceFailHost{fakeHostClient: newFakeHost()}
			e := NewEngine(h, nil, nil)
			e.loadedFlag.Store(true)
			e.state.Providers = []store.ProviderRecord{{ID: "provider", Credentials: []store.CredentialRecord{{ID: "one"}, {ID: "two"}}}}
			if err := store.SaveProviderSecrets(ctx, h, "provider", map[string]string{"one": "first", "two": "second"}); err != nil {
				t.Fatal(err)
			}
			if err := store.SaveState(ctx, h, e.state); err != nil {
				t.Fatal(err)
			}
			h.failSet = mode == "provider" || mode == "key"
			switch mode {
			case "key":
				e.deleteSingleCredential(ctx, "provider", "one")
			case "provider":
				e.handleDeleteProvider(ctx, "provider", map[string]any{"confirm": true})
			case "uncertain":
				e.HandleAction(ctx, "provider.delete", []byte(`{"providerId":"provider","values":{"confirm":true},"localId":1}`))
			default:
				e.handleDeleteProvider(ctx, "provider", nil)
			}
			secrets, err := store.LoadProviderSecrets(ctx, h, "provider")
			if err != nil || len(secrets) != 2 || e.state.TotalCredentialCount() != 2 {
				t.Fatal("failed or unconfirmed deletion lost credentials")
			}
		})
	}
}

type limitedHost struct{ *fakeHostClient }

func (h *limitedHost) StorageSet(ctx context.Context, key string, v any) error {
	raw, err := json.Marshal(v)
	if err != nil || len(raw) > 256*1024 {
		return errors.New("KV record too large")
	}
	return h.fakeHostClient.StorageSet(ctx, key, v)
}
func TestCatalogCacheCannotBlockServicePersistence(t *testing.T) {
	h := &limitedHost{newFakeHost()}
	e := NewEngine(h, nil, nil)
	e.loadedFlag.Store(true)
	model := "chosen"
	c := store.CredentialRecord{ID: "c", SelectedModel: model, Models: []string{model}, ModelsCheckedAt: "2026-12-18T00:00:00Z", Enabled: true}
	for n := 0; n < 3000; n++ {
		c.Models = append(c.Models, fmt.Sprintf("test-%04d-%s", n, strings.Repeat("x", 100)))
	}
	e.state.Providers = []store.ProviderRecord{{ID: "p", Credentials: []store.CredentialRecord{c}}}
	if err := e.saveState(context.Background(), cloneState(e.state)); err != nil {
		t.Fatal(err)
	}
	record, err := store.LoadState(context.Background(), h)
	if err != nil || record.TotalCredentialCount() != 1 {
		t.Fatal("provider not saved")
	}
	saved := record.Providers[0].Credentials[0]
	if saved.SelectedModel != model || len(saved.Models) != 0 || saved.ModelsCheckedAt != "" || len(e.state.Providers[0].Credentials[0].Models) != 3001 {
		t.Fatal("catalog eviction lost model choice or altered live state")
	}
}

func TestLegacyEditsNeverPublishFailedWrites(t *testing.T) {
	ctx := context.Background()
	for _, mode := range []string{"append", "replace", "missing", "model", "rename", "focus", "aggregation", "expand", "filter"} {
		t.Run(mode, func(t *testing.T) {
			h := &serviceFailHost{fakeHostClient: newFakeHost(), failSet: true}
			e := NewEngine(h, nil, nil)
			e.loadedFlag.Store(true)
			e.state.Providers = []store.ProviderRecord{{ID: "p", Name: "name", BaseURL: "https://example.com/v1", Protocol: store.ProtocolOpenAI, Credentials: []store.CredentialRecord{{ID: "c", Enabled: true, SelectedModel: "original", MaskedHint: "hint", Models: []string{"original"}}}}}
			if err := store.SaveProviderSecrets(ctx, h, "p", map[string]string{"c": "original"}); err != nil {
				t.Fatal(err)
			}
			before, err := json.Marshal(e.state)
			if err != nil {
				t.Fatal(err)
			}
			switch mode {
			case "append":
				e.handleAddKeys(ctx, "p", map[string]any{"apiKey": "different"})
			case "replace":
				e.handleEditCredential(ctx, "p", "c", map[string]any{"newApiKey": "different", "label": "edited"})
			case "missing":
				h.failSet = false
				e.handleEditCredential(ctx, "p", "not-in-store", map[string]any{"newApiKey": "different"})
			case "model":
				e.handleManageCredential(ctx, "p", "c", map[string]any{"selectedModel": "other"})
			case "rename":
				e.handleEditProvider(ctx, "p", map[string]any{"name": "edited", "baseURL": "https://example.com/v1"})
			case "focus":
				e.handleFocusSet(ctx, actionPayload{FocusKind: "provider", ProviderID: "p"})
			case "aggregation":
				e.handleSetProviderAggregation(ctx, "p", map[string]any{"mode": "shared"})
			case "expand":
				e.handleToggleExpand(ctx, "p")
			case "filter":
				e.handleSetPageFilter(ctx, "balance")
			}
			e.wg.Wait()
			after, err := json.Marshal(e.state)
			if err != nil || string(after) != string(before) {
				t.Error("a failed edit changed in-memory state")
			}
			secrets, err := store.LoadProviderSecrets(ctx, h, "p")
			if err != nil || len(secrets) != 1 || secrets["c"] != "original" {
				t.Error("stale or rejected edit changed the vault")
			}
		})
	}
}

func TestLegacyScanRequiresCurrentExplicitSelection(t *testing.T) {
	ctx := context.Background()
	h := &serviceFailHost{fakeHostClient: newFakeHost()}
	p := &fakeAPIProber{}
	e := NewEngine(h, nil, p)
	e.loadedFlag.Store(true)
	t.Cleanup(e.Stop)
	e.SetLocalAPIScanner(&fakeLocalAPIScanner{results: []localsubs.DiscoveredAPIURL{
		{BaseURL: "https://a.example.com/v1", Keys: []localsubs.DiscoveredAPIKey{{RawKey: "fixture-one"}}},
		{BaseURL: "https://b.example.com/v1", Keys: []localsubs.DiscoveredAPIKey{{RawKey: "fixture-two"}}},
	}})
	scan := func() string {
		e.HandleAction(ctx, "scan.localAPIs", nil)
		e.wg.Wait()
		return e.scanSession.Candidates[0].CandidateID
	}
	commit := func(id, name string) {
		raw, _ := json.Marshal(map[string]any{"candidateId": id, "values": map[string]any{"name": name}})
		e.HandleAction(ctx, "scan.importURL", raw)
		e.wg.Wait()
	}
	prev, current := scan(), scan()
	commit(prev, "wrong session")
	commit(current, "")
	if len(e.state.Providers) > 0 || len(p.probedKeys) > 0 {
		t.Fatal("discovery, stale session or rejected form contacted a service")
	}
	commit(current, "first")
	if len(p.probedKeys) != 1 || p.probedKeys[0] != "fixture-one" || len(e.state.Providers) != 1 {
		t.Fatal("did not limit the probe to the selected address")
	}
	e.state.Providers[0].Name = "original"
	e.SetLocalAPIScanner(&fakeLocalAPIScanner{results: []localsubs.DiscoveredAPIURL{
		{BaseURL: "https://a.example.com/v1", Keys: []localsubs.DiscoveredAPIKey{{RawKey: "another-fixture"}}},
	}})
	other := scan()
	h.failSet = true
	commit(other, "lost")
	if e.state.TotalCredentialCount() != 1 || e.state.Providers[0].Name != "original" {
		t.Fatal("partial merge after storage failure")
	}
}

type delayedVault struct {
	*fakeHostClient
	first            atomic.Bool
	started, release chan struct{}
}

func (h *delayedVault) SecretGet(ctx context.Context, key string) (string, bool, error) {
	v, ok, err := h.fakeHostClient.SecretGet(ctx, key)
	if h.first.CompareAndSwap(false, true) {
		close(h.started)
		<-h.release
	}
	return v, ok, err
}

func TestVaultDelayCannotReverseRefreshOrder(t *testing.T) {
	ctx := context.Background()
	h := &delayedVault{fakeHostClient: newFakeHost(), started: make(chan struct{}), release: make(chan struct{})}
	p := &fakeAPIProber{}
	e := NewEngine(h, nil, p)
	e.loadedFlag.Store(true)
	e.state.Providers = []store.ProviderRecord{{ID: "p", Name: "test", BaseURL: "https://example.com/v1", Protocol: store.ProtocolOpenAI, Credentials: []store.CredentialRecord{{ID: "a", Enabled: true}}}}
	if err := store.SaveProviderSecrets(ctx, h, "p", map[string]string{"a": "old-fixture"}); err != nil {
		t.Fatal(err)
	}
	done := make(chan struct{})
	go func() { defer close(done); e.RefreshProvider(ctx, "p") }()
	<-h.started
	if err := store.SaveProviderSecrets(ctx, h, "p", map[string]string{"a": "new-fixture"}); err != nil {
		t.Fatal(err)
	}
	e.RefreshProvider(ctx, "p")
	close(h.release)
	<-done
	if len(p.probedKeys) != 1 || p.probedKeys[0] != "new-fixture" {
		t.Error("a stale vault reply triggered a probe")
	}
}
