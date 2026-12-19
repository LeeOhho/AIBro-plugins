package service

import (
	"context"
	"strings"
	"testing"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/localsubs"
	"aibro.plugins/ai-subscriptions/internal/store"
)

type explicitScanner struct{ calls int }

func (s *explicitScanner) ScanLocalAPIs(context.Context) []localsubs.DiscoveredAPIURL {
	s.calls++
	return []localsubs.DiscoveredAPIURL{
		{BaseURL: "https://api.example.com/v1", Keys: []localsubs.DiscoveredAPIKey{
			{RawKey: "fixture-example-1234", Sources: []string{"Codex", "OpenCode"}, SuggestedModel: "gpt-5.4"},
			{RawKey: "fixture-example-5678", Sources: []string{"Droid"}}}},
		{BaseURL: "http://localhost:4000", Keys: []localsubs.DiscoveredAPIKey{{RawKey: "fixture-local-0000"}}},
		{BaseURL: "https://wrong.example/v1/fixture-hidden-0000", Keys: []localsubs.DiscoveredAPIKey{{RawKey: "fixture-hidden-0000"}}},
	}
}

func TestExplicitLocalImportIsOfflineUntilChosen(t *testing.T) {
	for _, lang := range []string{"zh-Hans", "en"} {
		ctx := context.Background()
		host := &serviceFailHost{fakeHostClient: newFakeHost()}
		probe := &fakeAPIProber{}
		scan := &explicitScanner{}
		e := NewEngine(host, nil, probe)
		e.loadedFlag.Store(true)
		e.SetLocalAPIScanner(scan)
		now := time.Date(2026, 12, 18, 8, 0, 0, 0, time.Local)
		e.now = func() time.Time { return now }
		e.SetLocale(lang)
		act := func(id, candidate string) PageDocument {
			return e.HandleAction(ctx, id, mustJSON(t, actionPayload{CandidateID: candidate,
				Values: map[string]any{"apiKey": "fixture-forged-6666", "baseURL": "https://wrong.example/v1"}}))
		}
		e.ApplyHostCapabilities([]string{"ui.metric.selection"})
		act("service.discover", "")
		if scan.calls != 0 || strings.Contains(string(mustJSON(t, e.RenderPage())), "service.discover") {
			t.Fatal("older host must keep manual form")
		}
		e.ApplyHostCapabilities([]string{"ui.metric.selection", "ui.form.alternative", "ui.instrument"})
		blank := e.RenderPage()
		if len(blank.Blocks) != 1 || blank.Blocks[0].Action.Form.Alternative == nil || blank.Blocks[0].Action.Form.Alternative.ID != "service.discover" {
			t.Fatal("missing alternative on empty page")
		}
		suffix := ""
		if lang == "en" {
			suffix = "-en"
		}
		writeServiceFixture(t, "quota-new"+suffix, blank)
		act("scan.localAPIs", "")
		act("scan.importURL", "")
		if scan.calls != 0 || len(probe.probedKeys) != 0 {
			t.Fatal("passive and legacy actions must stay offline")
		}
		list := act("service.discover", "")
		if scan.calls != 1 || len(probe.probedKeys) != 0 || len(host.secrets) != 0 {
			t.Fatal("scanning must not probe or persist")
		}
		writeServiceFixture(t, "quota-import"+suffix, list)
		raw := string(mustJSON(t, list))
		if !strings.Contains(raw, "api.example.com/v1") || !strings.Contains(raw, "•••1234") || strings.Contains(raw, "fixture-") || strings.Contains(raw, "localhost") || strings.Contains(raw, "wrong.example") {
			t.Fatal("invalid projection")
		}
		if pop := string(mustJSON(t, e.RenderPopover())); strings.Contains(pop, "service.discover") || strings.Contains(pop, "service.import") || strings.Contains(pop, "•••1234") {
			t.Fatal("private results in menu")
		}
		first := e.scanSession.Candidates[0].Keys[0].KeyID
		prior := e.scanSession
		act("service.back", "")
		if e.scanSession != nil || prior.Candidates[0].Keys[0].RawKey != "" || len(host.secrets) != 0 {
			t.Fatal("cancel must discard candidates")
		}
		act("service.discover", "")
		act("service.import", first)
		if len(probe.probedKeys) != 0 {
			t.Fatal("old selection must not apply to a new scan")
		}
		current := e.scanSession
		first = current.Candidates[0].Keys[0].KeyID
		now = now.Add(scanSessionTTL)
		act("service.import", first)
		if e.scanSession != nil || len(probe.probedKeys) != 0 || current.Candidates[0].Keys[0].RawKey != "" {
			t.Fatal("expired selection")
		}
		act("service.discover", "")
		first = e.scanSession.Candidates[0].Keys[0].KeyID
		probe.probeResp = func(src config.Source) *gatewayv1.ProbeSourceResponse {
			if src.BaseURL.String() != "https://api.example.com/v1" || src.APIKey != "fixture-example-1234" {
				t.Fatal("input override or unrelated credential was sent")
			}
			return &gatewayv1.ProbeSourceResponse{Reachable: false}
		}
		failed := act("service.import", first)
		if len(host.secrets) != 0 || len(e.state.Providers) != 0 || !strings.Contains(string(mustJSON(t, failed)), "import-notice") {
			t.Fatal("retry must stay on the picker")
		}
		probe.probeResp = nil
		host.failSet = true
		act("service.import", first)
		if len(host.secrets) != 0 || len(e.state.Providers) != 0 {
			t.Fatal("partial vault commit")
		}
		host.failSet = false
		remaining := act("service.import", first)
		if len(e.state.Providers) != 1 || len(host.secrets) != 1 || e.scanSession == nil || e.scanSession.Candidates[0].Keys[0].RawKey != "" || strings.Contains(string(mustJSON(t, remaining)), "•••1234") {
			t.Fatal("imported candidate must disappear")
		}
		if len(probe.probedKeys) != 3 || len(probe.verifiedKeys) != 0 || e.state.Providers[0].Credentials[0].SelectedModel != "gpt-5.4" {
			t.Fatal("model or probe count")
		}
		act("service.import", first)
		if len(probe.probedKeys) != 3 {
			t.Fatal("replay")
		}
		act("service.back", "")
		if page := e.RenderPage(); len(page.HeaderActions) != 1 || page.HeaderActions[0].Form.Alternative == nil {
			t.Fatal("missing alternative on nonempty page")
		}
		again := act("service.discover", "")
		if raw := string(mustJSON(t, again)); strings.Contains(raw, "•••1234") || !strings.Contains(raw, "•••5678") {
			t.Fatal("existing keys must be excluded")
		}
		act("service.import", e.scanSession.Candidates[0].Keys[1].KeyID)
		if len(e.state.Providers) != 1 || len(e.state.Providers[0].Credentials) != 2 || e.scanSession != nil || e.state.Providers[0].Credentials[1].SelectedModel != "" {
			t.Fatal("second key must merge without inventing a model")
		}
		if len(probe.probedKeys) != 4 || len(probe.verifiedKeys) != 0 {
			t.Fatal("extra request or invocation")
		}
		noNew := act("service.discover", "")
		if !strings.Contains(string(mustJSON(t, noNew)), "no-new-services") {
			t.Fatal("no-new case")
		}
		stored, err := store.LoadProviderSecrets(ctx, host, e.state.Providers[0].ID)
		if err != nil || len(stored) != 2 || strings.Contains(string(mustJSON(t, e.state)), "fixture-example-") {
			t.Fatal("key outside vault or wrong key count")
		}
		act("service.back", "")
		e.Stop()
	}
}
