package service

import (
	"context"
	"encoding/json"
	"reflect"
	"strings"
	"testing"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/endpoint"
	"aibro.plugins/ai-subscriptions/internal/localsubs"
	"aibro.plugins/ai-subscriptions/internal/store"
)

type countingVault struct {
	*fakeHostClient
	reads int
}

func (h *countingVault) SecretGet(ctx context.Context, key string) (string, bool, error) {
	h.reads++
	return h.fakeHostClient.SecretGet(ctx, key)
}

func TestLocalRelayRejectedAndLegacyRecordRemainsEditable(t *testing.T) {
	ctx := context.Background()
	host := &countingVault{fakeHostClient: newFakeHost()}
	seed := store.NewDefaultState()
	seed.Providers = []store.ProviderRecord{{
		ID: "old", Name: "Legacy", BaseURL: "http://localhost:8080/v1", Protocol: store.ProtocolOpenAI,
		Credentials: []store.CredentialRecord{{ID: "c1", Enabled: true, SelectedModel: "example",
			ConnectionState: "connected", Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 12345}}}},
	}}
	if err := store.SaveState(ctx, host, seed); err != nil {
		t.Fatal(err)
	}
	if err := store.SaveProviderSecrets(ctx, host, "old", map[string]string{"c1": "fixture-key"}); err != nil {
		t.Fatal(err)
	}
	prober := &fakeAPIProber{}
	e := NewEngine(host, nil, prober)
	defer e.Stop()
	e.EnsureLoaded(ctx)
	for _, locale := range []string{"en", "zh-Hans"} {
		e.SetLocale(locale)
		want := endpoint.Local.Message(locale == "en")
		for _, action := range []string{"provider.add", "provider.edit"} {
			doc := e.HandleAction(ctx, action, mustJSON(t, map[string]any{"providerId": "old", "values": map[string]any{
				"name": "Attempt", "baseURL": "https://[::1]:8080/v1", "apiKey": "fixture-never-saved",
			}}))
			if doc.Blocks[0].Message != want {
				t.Fatalf("%s %s: %q", locale, action, doc.Blocks[0].Message)
			}
		}
		e.HandleAction(ctx, "banner.dismiss", nil)
		e.RefreshProvider(ctx, "old")
		if msg, ok := e.VerifyCredential(ctx, "old", "c1"); ok || msg != want {
			t.Fatalf("verify: %q %v", msg, ok)
		}
		e.HandleAction(ctx, "edit.open", mustJSON(t, map[string]any{"focusKind": "provider", "providerId": "old"}))
		doc, err := json.Marshal(e.RenderPage())
		if err != nil || !strings.Contains(string(doc), want) || strings.Contains(string(doc), "12345") {
			t.Fatalf("legacy record did not display the localized restriction or still showed a cached quota")
		}
		e.HandleAction(ctx, "edit.close", nil)
	}
	e.SetLocalAPIScanner(&fakeLocalAPIScanner{results: []localsubs.DiscoveredAPIURL{{
		BaseURL: seed.Providers[0].BaseURL, Keys: []localsubs.DiscoveredAPIKey{{RawKey: "fixture-never-imported"}},
	}}})
	e.HandleAction(ctx, "scan.localAPIs", nil)
	if e.scanSession == nil || len(e.scanSession.Candidates) != 0 {
		t.Fatal("local relay offered for import")
	}
	e.HandleAction(ctx, "scan.close", nil)
	if host.reads != 0 || len(prober.probedKeys) != 0 || len(prober.verifiedKeys) != 0 {
		t.Fatal("blocked relay fetched secrets or invoked a provider")
	}
	saved, err := store.LoadState(ctx, host)
	if err != nil || !reflect.DeepEqual(saved.Providers, seed.Providers) || len(host.secrets) != 1 {
		t.Fatal("legacy configuration or vault changed")
	}
	// Correcting the URL reuses the existing record and restores normal refresh.
	e.HandleAction(ctx, "provider.edit", mustJSON(t, map[string]any{"providerId": "old", "values": map[string]any{
		"name": "Corrected", "baseURL": "https://api.example.invalid/v1",
	}}))
	e.wg.Wait()
	if len(prober.probedKeys) != 1 || prober.probedKeys[0] != "fixture-key" || len(e.state.Providers) != 1 || e.state.Providers[0].ID != "old" {
		t.Fatal("correcting the address did not restore the original provider")
	}
}

func TestScanDropsCandidateReportedAsLocalBeforeImport(t *testing.T) {
	e := NewEngine(newFakeHost(), nil, nil)
	e.scanSession = &scanSession{ID: "scan", Candidates: []scanURLCandidate{{CandidateID: "local-alias", Keys: []scanKeyCandidate{{KeyID: "key"}}}, {CandidateID: "remote"}}}
	e.applyScanProbeResult("scan", "local-alias", "key", &gatewayv1.ProbeSourceResponse{ErrorCode: string(endpoint.Local)}, "")
	if got := e.scanSession.Candidates; len(got) != 1 || got[0].CandidateID != "remote" {
		t.Fatal("blocked API remained available for import or an unrelated candidate was lost")
	}
}
