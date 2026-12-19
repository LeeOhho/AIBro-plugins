package service

import (
	"strings"
	"testing"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

func TestSavedAccountSurvivesMissingReading(t *testing.T) {
	now := time.Date(2026, 12, 18, 8, 0, 0, 0, time.Local)
	for _, en := range []bool{false, true} {
		for _, mini := range []bool{false, true} {
			st := store.NewDefaultState()
			show := func(busy bool) PageDocument {
				return tabHost.simpleServices(st, DefaultOptions(), renderActivity{enabled: true, busyFactory: map[string]bool{"demo": busy}}, "", nil, mini, en, now)
			}
			if !strings.Contains(string(mustJSON(t, show(false))), "no-accounts") {
				t.Fatal("missing initial account prompt")
			}
			a := store.FactoryAccount{ID: "demo", Label: "Demo@example.invalid", Status: "session_expired", HasLocalAuth: true,
				Identity: store.FactoryIdentity{UserID: "private-id", OrgID: "private-org"}}
			st.Factory.Accounts = []store.FactoryAccount{a}
			st.Factory.Selected = a.ID
			for _, state := range []struct {
				status, renew string
				busy, manual  bool
			}{
				{"session_expired", "", false, false}, {"unavailable", "transport_error", false, false},
				{"unverified", "", false, false}, {"session_expired", droidRejected, true, false},
				{"session_expired", "missing_refresh", false, true}, {"session_expired", "invalid_grant", false, true},
				{"session_expired", droidRejected, false, true},
			} {
				st.Factory.Accounts[0].Status = state.status
				st.Factory.Accounts[0].Renewal = state.renew
				doc := show(state.busy)
				raw := string(mustJSON(t, doc))
				for _, banned := range []string{"no-accounts", "balances-", "0%", "@example", "private-id", "private-org", "factory.switch", "factory.select", "factory.add", "factory.relogin", "invalid_grant"} {
					if strings.Contains(raw, banned) {
						t.Errorf("unexpected field %s", banned)
					}
				}
				if !strings.Contains(raw, "Factory · Demo") || len(subscriptionCards(doc)) != 0 || strings.Contains(raw, "Droid") != (state.manual && !mini) {
					t.Errorf("saved state %+v mini %v", state, mini)
				}
				if state.renew == droidRejected && !state.busy {
					name := "quota-expired"
					if mini {
						name += "-mini"
					}
					if en {
						name += "-en"
					}
					writeServiceFixture(t, name, doc)
				}
			}
			q := []store.QuotaItem{{Kind: store.QuotaKindPercent, Pool: "core", Window: "sevenDay", Amount: 0}}
			st.Factory.Accounts = append(st.Factory.Accounts, store.FactoryAccount{ID: "other", Label: "Other", Status: "available", Quotas: q})
			both := show(false)
			if len(subscriptionCards(both)) != 1 || strings.Contains(string(mustJSON(t, both)), "saved-demo") == mini {
				t.Fatal("mixed accounts show exactly one valid card, retain unavailable objects only in main window")
			}
			st.Factory.Accounts = st.Factory.Accounts[:1]
			st.Factory.Accounts[0].Status = "available"
			st.Factory.Accounts[0].Quotas = q
			recovered := show(false)
			if len(subscriptionCards(recovered)) != 1 || !strings.Contains(string(mustJSON(t, recovered)), "0%") || strings.Contains(string(mustJSON(t, recovered)), "saved-accounts") {
				t.Fatal("recovered account should replace saved row with its real zero")
			}
			st.Factory = store.FactoryState{}
			st.Providers = []store.ProviderRecord{{ID: "demo-api", Name: "Example", BaseURL: "https://example.invalid/v1", Credentials: []store.CredentialRecord{{ID: "example", Enabled: true}}}}
			raw := string(mustJSON(t, show(false)))
			if strings.Contains(raw, "no-accounts") || !strings.Contains(raw, "Example") || strings.Contains(raw, "balances-") {
				t.Fatal("configured services must not be treated as an empty catalog")
			}
		}
	}
}
