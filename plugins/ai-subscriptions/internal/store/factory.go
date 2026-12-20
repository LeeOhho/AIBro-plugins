package store

const (
	FactoryLocalID                 = "droid" // Preserve old menu pins and cached local subscriptions.
	FactoryStorageKey              = "factory.accounts.v1"
	FactorySchemaVersionV2         = 2 // v1.9.0: pure Droid login snapshots (old fk- API key records wiped on upgrade)
	FactorySelectAuto              = "auto"
	FactoryFollowAuto              = ""
	FactoryFollowManual            = "manual"
	FactoryUnmatchedBackupVaultKey = "factory_auth_snap:backup_last_unmatched"
)

type FactoryIdentity struct {
	UserID string `json:"userId"`
	OrgID  string `json:"orgId"`
}

// FactoryActiveSession holds non-secret metadata identifying the Factory account
// currently active on this Mac (read strictly from non-Keychain local files or opaque blob hash).
type FactoryActiveSession struct {
	Identity       FactoryIdentity `json:"identity"`
	Tier           string          `json:"tier,omitempty"`
	Source         string          `json:"source,omitempty"`
	ObservedAt     string          `json:"observedAt,omitempty"`
	AuthBlobSHA256 string          `json:"authBlobSha256,omitempty"`
}

type FactoryAccount struct {
	ID       string          `json:"id"`
	Label    string          `json:"label"`
	Region   string          `json:"region"`
	Identity FactoryIdentity `json:"identity"`
	Status   string          `json:"status"`
	// Fixed local outcome only. A spent grant stays retired until the snapshot changes.
	Renewal         string      `json:"renewal,omitempty"`
	Quotas          []QuotaItem `json:"quotas,omitempty"`
	CheckedAt       string      `json:"checkedAt,omitempty"`
	HistoryStandard []float64   `json:"historyStandard,omitempty"`
	HistoryCore     []float64   `json:"historyCore,omitempty"`
	HistoryAt       []string    `json:"historyAt,omitempty"`
	HasLocalAuth    bool        `json:"hasLocalAuth,omitempty"`
	AuthBlobSHA256  string      `json:"authBlobSha256,omitempty"`
}

type FactoryState struct {
	LegacyCleanupPending bool                  `json:"legacyCleanupPending,omitempty"`
	ViewedPool           string                `json:"viewedPool,omitempty"`        // Display only. Empty selects Standard when available.
	SchemaVersion        int                   `json:"schemaVersion,omitempty"`     // 2 = v1.9.0 pure login-snapshot mode
	AutoImportedLocal    bool                  `json:"autoImportedLocal,omitempty"` // true once local ~/.factory login was auto-imported
	Selected             string                `json:"selected,omitempty"`
	FollowMode           string                `json:"followMode,omitempty"` // "" (auto-follow active local account) | "manual"
	Accounts             []FactoryAccount      `json:"accounts,omitempty"`
	LocalActive          *FactoryActiveSession `json:"-"` // ephemeral live detection from local metadata / decrypted blob identity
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
	accounts := make([]FactoryAccount, len(s.Accounts))
	for i, a := range s.Accounts {
		cp := a
		cp.Quotas = append([]QuotaItem(nil), a.Quotas...)
		cp.HistoryStandard = append([]float64(nil), a.HistoryStandard...)
		cp.HistoryCore = append([]float64(nil), a.HistoryCore...)
		cp.HistoryAt = append([]string(nil), a.HistoryAt...)
		accounts[i] = cp
	}
	s.Accounts = accounts
	if s.LocalActive != nil {
		cp := *s.LocalActive
		s.LocalActive = &cp
	}
	return s
}

func FactoryVaultKey(accountID string) string         { return "factory_key:" + accountID }
func FactoryAuthSnapVaultKey(accountID string) string { return "factory_auth_snap:" + accountID }
