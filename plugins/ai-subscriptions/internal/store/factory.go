package store

const (
	FactoryLocalID       = "droid" // Preserve old menu pins and cached local subscriptions.
	FactoryStorageKey    = "factory.accounts.v1"
	FactorySelectAuto    = "auto" // Explicit action value to re-enable auto-following the active local account.
	FactoryFollowAuto    = ""
	FactoryFollowManual  = "manual"
)

type FactoryIdentity struct {
	UserID string `json:"userId"`
	OrgID  string `json:"orgId"`
}

// FactoryActiveSession holds non-secret metadata identifying the Factory account
// currently active on this Mac (read strictly from non-Keychain local files or CLI whoami).
type FactoryActiveSession struct {
	Identity   FactoryIdentity `json:"identity"`
	Tier       string          `json:"tier,omitempty"`
	Source     string          `json:"source,omitempty"`
	ObservedAt string          `json:"observedAt,omitempty"`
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
	Selected    string                `json:"selected,omitempty"`
	FollowMode  string                `json:"followMode,omitempty"` // "" (auto-follow active local account) | "manual"
	Accounts    []FactoryAccount      `json:"accounts,omitempty"`
	LocalActive *FactoryActiveSession `json:"-"` // ephemeral live detection from non-Keychain local metadata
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
	if s.LocalActive != nil {
		cp := *s.LocalActive
		s.LocalActive = &cp
	}
	return s
}

func FactoryVaultKey(accountID string) string { return "factory_key:" + accountID }
