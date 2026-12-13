package service

import (
	"aibro.plugins/ai-subscriptions/internal/store"
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestInstrumentSubscriptionWindows(t *testing.T) {
	st := store.NewDefaultState()
	st.Codex = store.CodexSnapshot{PlanType: "pro", Status: "available", FiveHourPercent: rawFloatPtr(72), SevenDayPercent: rawFloatPtr(39), FiveHourResetAt: "2026-12-12T13:10:00Z", HistoryFiveHour: []float64{.95, .92, .88, .85, .83, .80, .73, .72}}
	for i, title := range []string{"Claude", "Factory Pro"} {
		st.LocalSubs = append(st.LocalSubs, store.LocalSubSnapshot{ID: title, Name: title, Symbol: "cpu", Plan: "Pro", Status: "available", Quotas: []store.QuotaItem{
			{Kind: store.QuotaKindPercent, Amount: 46 + float64(i)*42, Window: "fiveHour", ResetAt: "2026-12-12T13:45:00Z"},
			{Kind: store.QuotaKindPercent, Amount: 87, Window: "sevenDay", ResetAt: "2026-12-14T13:45:00Z"},
		}})
	}
	for i, title := range []string{"OpenAI API", "Anthropic API"} {
		st.Providers = append(st.Providers, store.ProviderRecord{ID: title, Name: title, BaseURL: "https://api.example.com", Credentials: []store.CredentialRecord{{ID: title, Enabled: true, Models: []string{"a", "b", "a", "c", "d", "e", "f"}[:7-i*2], BalanceHistory: []float64{44, 43, 43, 41, 39, 38, 37, 12.84 + float64(i)*23.36}, Quotas: []store.QuotaItem{{Kind: "money", Currency: "USD", Amount: 12.84 + float64(i)*23.36}}}}})
	}
	opts := Options{EnableCodex: true, EnableLocalAutoDetect: true}
	for _, mini := range []bool{false, true} {
		for _, english := range []bool{false, true} {
			doc, ok := subscriptionInstruments(st, opts, renderActivity{}, "fiveHour", mini, english)
			if !ok || len(doc.Blocks) < 2 || doc.Blocks[0].Panel["layout"] != "dials" || doc.Blocks[1].Panel["layout"] != "services" {
				t.Fatal("Mismatched instrument layout")
			}
			items := doc.Blocks[0].Panel["items"].([]map[string]any)
			if len(items) != 3 || items[0]["value"] != "72" {
				t.Fatal("Bad 5h payload")
			}
			if items[2]["title"] != "Factory" || items[2]["badge"] != "Pro" {
				t.Fatal("Duplicate plan name")
			}
			services := doc.Blocks[1].Panel["items"].([]map[string]any)
			if services[0]["action"] == nil || services[0]["progress"] != nil {
				t.Fatal("Balances have no quota fraction")
			}
			if !english && !mini && services[0]["subtitle"] != "1 把 Key · 6 个模型" {
				t.Fatalf("Unexpected metadata: %q", services[0]["subtitle"])
			}
			if dir := os.Getenv("AIBRO_REVIEW_DIR"); dir != "" {
				name := "quota"
				if mini {
					name += "-mini"
				}
				if english {
					name += "-en"
				}
				raw, err := json.Marshal(doc)
				if err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(filepath.Join(dir, name+".json"), raw, 0600); err != nil {
					t.Fatal(err)
				}
			}
		}
	}
	doc, _ := subscriptionInstruments(st, opts, renderActivity{}, "sevenDay", false, false)
	if doc.Blocks[0].Panel["items"].([]map[string]any)[0]["value"] != "39" {
		t.Fatal("Wrong window")
	}
	st.Codex.FiveHourPercent = nil
	doc, _ = subscriptionInstruments(st, opts, renderActivity{}, "fiveHour", false, false)
	first := doc.Blocks[0].Panel["items"].([]map[string]any)[0]
	if first["progress"] != nil || first["value"] != "—" {
		t.Fatal("No synthetic missing readings")
	}
}

func TestInstrumentAlerts(t *testing.T) {
	e := NewEngine(newFakeHost(), nil, nil)
	e.loadedFlag.Store(true)
	e.options.EnableCodex = true
	e.state.Codex = store.CodexSnapshot{PlanType: "pro", Status: "available", SevenDayPercent: rawFloatPtr(30)}
	if e.ComputeBadge() != nil {
		t.Fatal("Unexpected initial alert")
	}
	e.setQuotaAlerts(context.Background(), map[string]any{"enabled": true, "threshold": "35"})
	if e.ComputeBadge() == nil {
		t.Fatal("Threshold not applied")
	}
	e.setQuotaAlerts(context.Background(), map[string]any{"enabled": false, "threshold": "35"})
	if e.ComputeBadge() != nil {
		t.Fatal("Mute not applied")
	}
	e.setQuotaAlerts(context.Background(), map[string]any{"enabled": true, "threshold": "101"})
	if quotaThreshold(e.state) != 0 {
		t.Fatal("Invalid preference overwrote saved state")
	}
}

func TestWeeklyPlanWithExpiredSessionAndMixedAPIs(t *testing.T) {
	opts := Options{EnableCodex: true, EnableLocalAutoDetect: true}
	st := store.NewDefaultState()
	empty, ok := subscriptionInstruments(st, opts, renderActivity{}, "", false, false)
	if !ok || len(empty.Blocks) != 1 || empty.Blocks[0].Type != "empty" || len(empty.HeaderActions) == 0 {
		t.Fatal("Missing empty account setup")
	}
	st.Codex = store.CodexSnapshot{Status: "available", PlanType: "pro", SevenDayPercent: rawFloatPtr(99), SevenDayResetAt: "2026-12-19T19:08:00Z"}
	st.Factory.Accounts = []store.FactoryAccount{{ID: "login", Label: "Test profile", Status: "session_expired"}}
	st.Providers = []store.ProviderRecord{
		{ID: "catalog", Name: "Model catalog", Credentials: []store.CredentialRecord{{ID: "one", Enabled: true, QuotaUnsupported: true}}},
		{ID: "wallet", Name: "Example balance", Credentials: []store.CredentialRecord{
			{ID: "a", Enabled: true, Models: []string{"model-1", "model-2"}, Quotas: []store.QuotaItem{{Kind: "money", Currency: "USD", Amount: 12}}},
			{ID: "b", Enabled: true, Models: []string{"model-1"}, Quotas: []store.QuotaItem{{Kind: "money", Currency: "USD", Amount: 9}}},
			{ID: "c", Enabled: true, Models: []string{"model-2", "model-3"}, Quotas: []store.QuotaItem{{Kind: "money", Currency: "USD", Amount: 8}}},
		}},
		{ID: "quota", Name: "Example API", Credentials: []store.CredentialRecord{{ID: "q", Enabled: true, Quotas: []store.QuotaItem{
			{Kind: "percent", Window: "fiveHour", Amount: 100}, {Kind: "percent", Window: "sevenDay", Amount: 99}, {Kind: "percent", Window: "monthly", Amount: 60}}}}},
	}
	for _, mini := range []bool{false, true} {
		doc, ok := subscriptionInstruments(st, opts, renderActivity{}, "", mini, false)
		if !ok || len(doc.Blocks) < 2 {
			t.Fatal("Weekly plan must not fall back to legacy cards")
		}
		plans := doc.Blocks[0].Panel["items"].([]map[string]any)
		if len(plans) != 2 || plans[0]["value"] != "99" || plans[1]["status"] != "登录已过期" || plans[1]["progress"] != nil {
			t.Fatal("Missing or stale plan state")
		}
		choices := doc.Blocks[0].Panel["choices"].([]UIAction)
		if len(choices) != 3 || choices[1].Style != "primary" {
			t.Fatal("Local week should be the default window")
		}
		services := doc.Blocks[1].Panel["items"].([]map[string]any)
		if len(services) != 3 || services[0]["value"] != "不支持查额" || services[1]["value"] != "$29" || services[2]["progress"] == nil {
			t.Fatal("Mixed API output")
		}
		if !mini && services[1]["subtitle"] != "3 把 Key · 3 个模型" {
			t.Fatal("Count distinct model IDs per service")
		}
		if root := os.Getenv("AIBRO_REVIEW_DIR"); root != "" {
			name := "quota-weekly"
			if mini {
				name += "-mini"
			}
			raw, err := json.Marshal(doc)
			if err != nil {
				t.Fatal(err)
			}
			if err := os.WriteFile(filepath.Join(root, name+".json"), raw, 0600); err != nil {
				t.Fatal(err)
			}
		}
	}
}

func TestThreeFieldQuickAdd(t *testing.T) {
	action := quickAddAction("secondary", false)
	fields := action.Form.Fields
	if len(fields) != 3 || fields[0].Key != "baseURL" || fields[1].Kind != "secret" ||
		!fields[1].Required || fields[2].Key != "selectedModel" {
		t.Fatal("Unexpected quick-add form")
	}
	host := newFakeHost()
	eng := NewEngine(host, nil, &fakeAPIProber{})
	eng.loadedFlag.Store(true)
	eng.ApplyHostCapabilities([]string{"ui.instrument"})
	input := map[string]any{"baseURL": "https://bad.invalid@api.example.com", "apiKey": "fixture-private-1234"}
	eng.quickAdd(context.Background(), input)
	if len(eng.state.Providers) != 0 {
		t.Fatal("Rejected address produced an alias")
	}
	input["baseURL"] = "api.example.com/v1/chat/completions"
	payload, _ := json.Marshal(map[string]any{"values": input})
	doc := eng.HandleAction(context.Background(), action.ID, payload)
	eng.Stop()
	if len(eng.state.Providers) != 1 || eng.state.Providers[0].Name != "api.example.com" ||
		eng.state.Providers[0].BaseURL != "https://api.example.com/v1" || len(eng.state.Providers[0].Credentials) != 1 {
		t.Fatal("Quick add did not use the normalized host")
	}
	body, _ := json.Marshal(doc)
	if strings.Contains(string(host.storage[store.StateStorageKey]), "fixture-private-1234") ||
		strings.Contains(string(body), "fixture-private-1234") {
		t.Fatal("Private field surfaced")
	}
}
