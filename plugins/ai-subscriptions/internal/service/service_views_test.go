package service

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/store"
)

func writeServiceFixture(t *testing.T, name string, doc any) {
	t.Helper()
	raw := mustJSON(t, doc)
	if len(raw) > 4194304 {
		t.Fatal("oversized document")
	}
	if dir := os.Getenv("AIBRO_REVIEW_DIR"); dir != "" {
		if err := os.WriteFile(filepath.Join(dir, name+".json"), raw, 0600); err != nil {
			t.Fatal(err)
		}
	}
}

func TestSimpleSubscriptionDocuments(t *testing.T) {
	now := time.Date(2026, 12, 17, 8, 0, 0, 0, time.UTC)
	st := subscriptionFixtureState()
	st.Providers[1].Credentials[0].SelectedModel = "GPT-5.4"
	for _, en := range []bool{false, true} {
		suffix := ""
		if en {
			suffix = "-en"
		}
		for _, mini := range []bool{false, true} {
			page := simpleServices(st, DefaultOptions(), renderActivity{}, "", nil, mini, en, now)
			name := "quota"
			if mini {
				name += "-mini"
			}
			writeServiceFixture(t, name+suffix, page)
			raw := string(mustJSON(t, page))
			for _, banned := range []string{"view.directory", "scan.localAPIs", "factory.switchLocal", "factory.add", "view.alerts", "edit.open", "focus.set", "盯盘", "批量", "extraKeys", "API Key", "管理订阅", "@example.com", "手动"} {
				if strings.Contains(raw, banned) {
					t.Errorf("unexpected choice %s", banned)
				}
			}
			if len(page.Blocks) != 2 || page.Blocks[0].Type != "metrics" {
				t.Fatal("expected periods and balances")
			}
			cards := page.Blocks[0].Items.([]UIMetricItem)
			if len(cards) != 3 {
				t.Fatal("expected 3 periodic accounts")
			}
			for _, card := range cards {
				if len(card.Rings) == 0 || (card.Visual != nil && card.Visual.Form != "") {
					t.Fatal("an explicit scalar form overrides the periodic rings")
				}
				if card.Label == "Factory" {
					if len(card.Choices) != 2 || len(card.Rings) != 4 || card.Rings[3].Value != "11%" || card.Rings[3].Label != "Core" || card.Rings[3].Tone != "critical" || card.Badge != tr(en, "告急", "Low") {
						t.Fatal("missing separate Factory pools or low marker")
					}
					if card.Rings[0].Tone != "success" || strings.Contains(card.Rings[0].Label, tr(en, "告急", "Low")) {
						t.Fatal("alert bled into healthy period")
					}
				} else if len(card.Choices) > 0 {
					t.Fatal("single account has picker")
				}
				if card.Label == "Codex Pro" && strings.Contains(card.Detail, "12-12") {
					t.Fatal("expired reset was displayed")
				}
			}
			if mini && cards[0].Label != "Factory" {
				t.Fatal("account selector did not fit compact first row")
			}
			if !mini {
				if len(page.HeaderActions) != 1 {
					t.Fatal("extra header action")
				}
				form := page.HeaderActions[0].Form
				if len(form.Fields) != 3 || form.Fields[0].Label != "URL" || form.Fields[1].Label != "Key" || form.Fields[1].Kind != "secret" || form.Fields[2].Key != "selectedModel" {
					t.Fatal("unexpected fields")
				}
				writeServiceFixture(t, "quota-add"+suffix, form)
			}
			balances := page.Blocks[1].Panel["items"].([]map[string]any)
			if len(balances) != 2 || balances[0]["action"] != nil {
				t.Fatal("local entries are read-only")
			}
		}
		opened := simpleServices(st, DefaultOptions(), renderActivity{}, "p-wallet", nil, false, en, now)
		raw := string(mustJSON(t, opened))
		if !strings.Contains(raw, "https://api.example.com/v1") || !strings.Contains(raw, "GPT-5.4") || strings.Count(raw, "service.remove") != 1 {
			t.Fatal("selected provider needs address, model and a single removal button")
		}
		writeServiceFixture(t, "quota-detail"+suffix, opened)
		blank := simpleServices(store.NewDefaultState(), DefaultOptions(), renderActivity{}, "", nil, false, en, now)
		if len(blank.Blocks) != 1 || blank.Blocks[0].Type != "empty" || blank.Blocks[0].Action.ID != "service.add" || len(blank.HeaderActions) > 0 {
			t.Fatal("empty state duplicated actions")
		}
		writeServiceFixture(t, "quota-empty"+suffix, blank)
	}
}

type serviceFailHost struct {
	*fakeHostClient
	failSet bool
}

func (h *serviceFailHost) StorageSet(ctx context.Context, key string, value any) error {
	if h.failSet {
		return errors.New("fixture write denied")
	}
	return h.fakeHostClient.StorageSet(ctx, key, value)
}

func TestNewServiceTransactionAndSingleUseUndo(t *testing.T) {
	h := &serviceFailHost{fakeHostClient: newFakeHost()}
	prober := &fakeAPIProber{}
	e := NewEngine(h, nil, prober)
	e.loadedFlag.Store(true)
	now := time.Date(2026, 12, 17, 0, 0, 0, 0, time.UTC)
	e.now = func() time.Time { return now }
	e.ApplyHostCapabilities([]string{"ui.metric.selection"})
	ctx := context.Background()
	act := func(id string, p actionPayload) PageDocument { return e.HandleAction(ctx, id, mustJSON(t, p)) }
	fields := map[string]any{"baseURL": "https://api.example.com/v1", "apiKey": "fixture-store-only-1", "selectedModel": "gpt-5.4"}
	add := func() PageDocument { return act("service.add", actionPayload{Values: fields}) }
	fields["baseURL"] = "http://localhost:8000"
	if add().FormError == "" || len(prober.probedKeys) > 0 {
		t.Fatal("disallowed endpoint was probed")
	}
	fields["baseURL"] = "https://api.example.com/v1"
	prober.probeResp = func(config.Source) *gatewayv1.ProbeSourceResponse {
		return &gatewayv1.ProbeSourceResponse{Reachable: false}
	}
	if add().FormError == "" || len(h.secrets) > 0 || len(e.state.Providers) != 0 {
		t.Fatal("network failure persisted incomplete provider")
	}
	prober.probeResp = nil
	h.failSet = true
	if add().FormError == "" || len(h.secrets) > 0 || len(e.state.Providers) != 0 {
		t.Fatal("vault not rolled back")
	}
	h.failSet = false
	first := add()
	if first.FormError != "" || len(e.state.Providers) != 1 {
		t.Fatal("save failed")
	}
	id := e.state.Providers[0].ID
	if add().FormError == "" || len(e.state.Providers) != 1 || len(e.state.Providers[0].Credentials) != 1 {
		t.Fatal("duplicate added")
	}
	fields["apiKey"] = "fixture-store-only-2"
	h.failSet = true
	if add().FormError == "" {
		t.Fatal("metadata failure not reported")
	}
	stored, err := store.LoadProviderSecrets(ctx, h, id)
	if err != nil || len(stored) != 1 || len(e.state.Providers[0].Credentials) != 1 {
		t.Fatal("failed second key damaged original")
	}
	h.failSet = false
	if add().FormError != "" || len(e.state.Providers) != 1 || len(e.state.Providers[0].Credentials) != 2 {
		t.Fatal("new key must join existing URL")
	}
	if len(prober.verifiedKeys) > 0 || strings.Contains(string(h.storage[store.StateStorageKey]), "fixture-store-only") || strings.Contains(string(mustJSON(t, first)), "fixture-store-only") {
		t.Fatal("unexpected user data or model invocation")
	}
	provider := actionPayload{ProviderID: id}
	act("provider.delete", provider)
	act("service.remove", provider)
	if len(e.state.Providers) != 1 {
		t.Fatal("removed without an expanded service")
	}
	act("service.detail", provider)
	h.failSet = true
	act("service.remove", provider)
	if len(e.state.Providers) != 1 || len(h.secrets) != 1 {
		t.Fatal("storage failure removed service")
	}
	h.failSet = false
	stale := cloneState(e.state)
	removed := act("service.remove", provider)
	if len(e.state.Providers) != 0 || len(e.state.RemovedServices) != 1 || len(h.secrets) != 1 {
		t.Fatal("remove did not retain undo")
	}
	writeServiceFixture(t, "quota-removed", removed)
	if err := e.saveState(ctx, stale); err != nil {
		t.Fatal(err)
	}
	persisted, err := store.LoadState(ctx, h)
	if err != nil || len(persisted.Providers) != 0 || len(persisted.RemovedServices) != 1 {
		t.Fatal("background save resurrected service")
	}
	receipt := persisted.RemovedServices[0].Receipt
	if e.finishRemoval(ctx, receipt) {
		t.Fatal("expired before undo deadline")
	}
	act("service.undo", actionPayload{Receipt: receipt})
	if len(e.state.Providers) != 1 || len(e.state.Providers[0].Credentials) != 2 || len(e.state.RemovedServices) != 0 {
		t.Fatal("undo did not restore both keys")
	}
	act("service.detail", provider)
	act("service.remove", provider)
	act("service.undo", actionPayload{Receipt: receipt})
	if len(e.state.Providers) > 0 {
		t.Fatal("old receipt restored another operation")
	}
	receipt = e.state.RemovedServices[0].Receipt
	now = now.Add(serviceUndoDuration + time.Second)
	if !e.finishRemoval(ctx, receipt) || len(e.state.RemovedServices) > 0 || len(h.secrets) != 0 {
		t.Fatal("expiry did not dispose of removed credentials")
	}
}

func TestViewFactoryAccountWithoutLoginSwitch(t *testing.T) {
	h := newFakeHost()
	e := NewEngine(h, nil, nil)
	e.ApplyHostCapabilities([]string{"ui.metric.selection"})
	e.loadedFlag.Store(true)
	e.state = subscriptionFixtureState()
	e.factoryActiveReader = nil
	ctx := context.Background()
	payload := mustJSON(t, actionPayload{AccountID: "fa-2"})
	e.HandleAction(ctx, "factory.switchLocal", payload)
	if e.state.Factory.Selected != "fa-1" {
		t.Fatal("retired action changed account")
	}
	page := e.HandleAction(ctx, "factory.select", payload)
	if e.state.Factory.Selected != "fa-2" || len(h.secrets) > 0 {
		t.Fatal("account selection affected login or failed")
	}
	for _, blocks := range [][]UIBlock{page.Blocks, e.RenderPopover().Blocks} {
		cards := blocks[0].Items.([]UIMetricItem)
		found := false
		for _, card := range cards {
			if card.Label == "Factory" {
				found = true
				if len(card.Rings) != 1 || card.Choices[1].Style != "primary" {
					t.Fatal("account views diverged")
				}
			}
		}
		if !found {
			t.Fatal("missing Factory card")
		}
	}
}
