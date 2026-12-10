package store

const (
	FactoryLocalID    = "droid" // Preserve old menu pins and cached local subscriptions.
	FactoryStorageKey = "factory.accounts.v1"
)

type FactoryIdentity struct {
	UserID string `json:"userId"`
	OrgID  string `json:"orgId"`
}

type FactoryAccount struct {
	ID        string          `json:"id"`
	Label     string          `json:"label"`
	Region    string          `json:"region"`
	Identity  FactoryIdentity `json:"identity"`
	Status    string          `json:"status"`
	Quotas    []QuotaItem     `json:"quotas,omitempty"`
	CheckedAt string          `json:"checkedAt,omitempty"`
}

type FactoryState struct {
	Selected string           `json:"selected,omitempty"`
	Accounts []FactoryAccount `json:"accounts,omitempty"`
}

func (s FactoryState) Index(id string) int {
	for i, a := range s.Accounts {
		if a.ID == id {
			return i
		}
	}
	return -1
}

// Account readings are replaced as a whole. No caller mutates a shared quota slice.
func (s FactoryState) Clone() FactoryState {
	s.Accounts = append([]FactoryAccount(nil), s.Accounts...)
	return s
}

func FactoryVaultKey(accountID string) string { return "factory_key:" + accountID }
