package service

import (
	"context"
	"encoding/base64"
	"errors"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/localsubs"
	"aibro.plugins/ai-subscriptions/internal/store"
)

// Never serialize the session. A failed save only retains the native encrypted
// envelope in memory, and can replace only the vault version it came from.
type factoryLogin struct {
	auth            *localsubs.DroidAuthPayload
	key, blob       []byte
	hash, vaultHash string
	live            bool
	superseded      bool
}

type pendingFactorySave struct {
	previous string
	blob     []byte
}

func (e *Engine) factoryVaultBlob(ctx context.Context, id string) ([]byte, string) {
	raw, ok, err := e.host.SecretGet(ctx, store.FactoryAuthSnapVaultKey(id))
	if err != nil {
		return nil, "vault_unavailable"
	}
	if !ok || strings.TrimSpace(raw) == "" {
		return nil, "missing_snapshot"
	}
	b, err := base64.StdEncoding.DecodeString(strings.TrimSpace(raw))
	if err != nil || len(b) == 0 {
		return nil, "snapshot_invalid"
	}
	return b, "available"
}

// Caller holds factoryMu. A new capture or an independent rotation wins.
func (e *Engine) flushFactorySaveLocked(ctx context.Context, id string) bool {
	p, ok := e.pendingFactory[id]
	if !ok {
		return true
	}
	key := store.FactoryAuthSnapVaultKey(id)
	for i := 0; i < 3 && ctx.Err() == nil; i++ {
		b, status := e.factoryVaultBlob(ctx, id)
		if status == "vault_unavailable" {
			continue
		}
		if localsubs.HashAuthBlob(b) != p.previous {
			delete(e.pendingFactory, id)
			return localsubs.HashAuthBlob(b) == localsubs.HashAuthBlob(p.blob)
		}
		if e.host.SecretSet(ctx, key, base64.StdEncoding.EncodeToString(p.blob)) == nil {
			delete(e.pendingFactory, id)
			return true
		}
	}
	return false
}

func (e *Engine) saveFactoryLogin(ctx context.Context, a store.FactoryAccount, login *factoryLogin) {
	if login.hash == login.vaultHash {
		return
	}
	// The HTTP request may have used the rest of its deadline. A successful
	// rotation still needs to be committed even if that request was cancelled.
	saveCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 3*time.Second)
	defer cancel()
	e.factoryMu.Lock()
	defer e.factoryMu.Unlock()
	current := e.factoryCopy()
	i := current.Index(a.ID)
	if i < 0 || current.Accounts[i].AuthBlobSHA256 != a.AuthBlobSHA256 || current.Accounts[i].Identity != a.Identity {
		return
	}
	if e.pendingFactory == nil {
		e.pendingFactory = make(map[string]pendingFactorySave)
	}
	previous := login.vaultHash
	if pending, ok := e.pendingFactory[a.ID]; ok {
		previous = pending.previous
	}
	e.pendingFactory[a.ID] = pendingFactorySave{previous: previous, blob: login.blob}
	if e.flushFactorySaveLocked(saveCtx, a.ID) {
		login.vaultHash = login.hash
	} else if _, pending := e.pendingFactory[a.ID]; !pending {
		login.superseded = true
	}
}

func (e *Engine) decodeFactoryLogin(a store.FactoryAccount, blob []byte, live bool) (*factoryLogin, string) {
	p, key, err := e.decryptDroidBlobWithRetry(blob)
	if errors.Is(err, localsubs.ErrFactoryKeychainUnavailable) {
		return nil, "keychain_unavailable"
	}
	if err != nil {
		return nil, "snapshot_invalid"
	}
	hash := localsubs.HashAuthBlob(blob)
	if (a.Identity.UserID != "" && a.Identity.UserID != p.UserID) ||
		(a.Identity.OrgID != "" && a.Identity.OrgID != p.OrgID) ||
		(live && hash != a.AuthBlobSHA256 && (a.Identity.UserID == "" || a.Identity.OrgID != p.OrgID)) {
		return nil, "unverified"
	}
	return &factoryLogin{auth: p, key: key, blob: blob, hash: hash, live: live}, "available"
}

// Read both owned sources. A Droid refresh can change the file hash without
// updating any of Droid's optional organization caches. Never rely on them
// to choose a refresh token.
func (e *Engine) loadFactoryLogin(ctx context.Context, a store.FactoryAccount) (*factoryLogin, string) {
	e.factoryMu.Lock()
	e.flushFactorySaveLocked(ctx, a.ID)
	pending, unsaved := e.pendingFactory[a.ID]
	e.factoryMu.Unlock()
	saved, status := e.factoryVaultBlob(ctx, a.ID)
	vaultHash := localsubs.HashAuthBlob(saved)
	if unsaved && (status == "vault_unavailable" || vaultHash == pending.previous) {
		saved, status = pending.blob, "available"
	}
	var local *factoryLogin
	if blob, _, err := localsubs.ReadDroidAuthSnapshotNoLock(e.getFactoryEnv()); err == nil {
		local, _ = e.decodeFactoryLogin(a, blob, true)
	}
	if local != nil && local.hash == localsubs.HashAuthBlob(saved) {
		local.vaultHash = vaultHash
		return local, "available"
	}
	var vault *factoryLogin
	if status == "available" {
		vault, status = e.decodeFactoryLogin(a, saved, false)
		if vault != nil {
			vault.vaultHash = vaultHash
		}
	}
	if local == nil {
		return vault, status
	}
	local.vaultHash = vaultHash
	// If both copies were verified identical at rejection, a replacement
	// in the vault is usable even when two JWTs have the same expiry second.
	replacedInVault := (syncedFactoryRejection(a.Renewal) && local.hash == a.AuthBlobSHA256) ||
		(a.Renewal == "adopted_from_vault" && vault != nil && vault.hash == a.AuthBlobSHA256)
	if vault != nil && vault.auth.SameSessionOwner(local.auth) && vault.auth.RefreshToken != "" &&
		vault.auth.RefreshToken != local.auth.RefreshToken && (newerFactoryToken(vault.auth, local.auth) ||
		replacedInVault && !newerFactoryToken(local.auth, vault.auth)) {
		return vault, "available"
	}
	return local, "available"
}

func newerFactoryToken(next, prior *localsubs.DroidAuthPayload) bool {
	if !next.IssuedAt.IsZero() && !prior.IssuedAt.IsZero() && !next.IssuedAt.Equal(prior.IssuedAt) {
		return next.IssuedAt.After(prior.IssuedAt)
	}
	return !prior.ExpiresAt.IsZero() && next.ExpiresAt.After(prior.ExpiresAt)
}

// The request can race a Droid sign-in, a vault rotation or another refresh.
// Wait outside both Droid locks. Never retry a credential rejected by WorkOS.
func factoryRetryDelay(ctx context.Context, attempt int) bool {
	if attempt >= 3 || ctx.Err() != nil {
		return false
	}
	select {
	case <-ctx.Done():
		return false
	case <-time.After(time.Duration(attempt+1) * 250 * time.Millisecond):
		return true
	}
}

func (e *Engine) replacementFactoryLogin(ctx context.Context, a store.FactoryAccount, old *factoryLogin) *factoryLogin {
	for attempt := 0; ctx.Err() == nil; attempt++ {
		next, _ := e.loadFactoryLogin(ctx, a)
		if next != nil && old.auth.SameSessionOwner(next.auth) && next.auth.RefreshToken != "" && next.auth.RefreshToken != old.auth.RefreshToken &&
			(!newerFactoryToken(old.auth, next.auth) || next.live && !old.live) {
			return next
		}
		if !factoryRetryDelay(ctx, attempt) {
			break
		}
	}
	return nil
}

func (e *Engine) renewFactoryLogin(ctx context.Context, a store.FactoryAccount, login *factoryLogin, force bool) (string, string) {
	var usedDefault bool
	refresh := func(p *localsubs.DroidAuthPayload) (string, string, string) {
		usedDefault = p.ClientID == ""
		return e.factoryClient.RefreshOAuthToken(ctx, p.ClientID, p.RefreshToken, p.Issuer)
	}
	var next *localsubs.DroidAuthPayload
	var blob []byte
	var err error
	outcome := "renewed"
	if login.live {
		var status string
		var refreshed bool
		for attempt := 0; ; attempt++ {
			blob, next, refreshed, status, err = localsubs.RefreshLocalDroidAuthUnderLock(e.getFactoryEnv(), login.auth, login.key, e.now(), force, refresh)
			if !errors.Is(err, localsubs.ErrFactoryAuthBusy) || !factoryRetryDelay(ctx, attempt) {
				break
			}
		}
		if err != nil && !refreshed {
			if next != nil {
				login.auth, login.blob, login.hash = next, blob, localsubs.HashAuthBlob(blob)
			}
			return status, status
		}
		if !refreshed {
			outcome = "adopted"
		}
		if status == "write_failed" {
			login.live = false
			outcome = "saved_to_vault"
		}
	} else {
		access, rotated, status := refresh(login.auth)
		if status != "available" {
			return status, status
		}
		blob, next, err = localsubs.UpdateAndReencryptDroidAuth(login.auth, access, rotated, login.key)
		if err != nil {
			return "unavailable", "invalid_response"
		}
	}
	if usedDefault && outcome == "renewed" {
		outcome = "renewed_droid_client"
	}
	login.auth, login.blob, login.hash = next, blob, localsubs.HashAuthBlob(blob)
	e.saveFactoryLogin(ctx, a, login)
	return "available", outcome
}

func (e *Engine) readFactoryLimits(ctx context.Context, a store.FactoryAccount, login *factoryLogin, renewal string) ([]store.QuotaItem, string, string) {
	limits := func() ([]store.QuotaItem, string) {
		return e.factoryClient.SessionLimits(ctx, login.auth, login.auth.Region)
	}
	force := false
	if !login.auth.IsExpiredAt(e.now()) {
		e.saveFactoryLogin(ctx, a, login)
		if login.superseded {
			return nil, "account_switched", renewal
		}
		quotas, status := limits()
		if status != "session_expired" {
			return quotas, status, renewal
		}
		force = true
	}
	// Do not replay a terminal grant at every scheduled reading. New
	// snapshots are still detected and adopted before this check.
	if (renewal == "invalid_grant" || syncedFactoryRejection(renewal) || renewal == "missing_refresh") && login.hash == a.AuthBlobSHA256 {
		if renewal != "missing_refresh" {
			renewal = login.rejection()
		}
		if !force && login.auth.ExpiresAt.After(e.now()) {
			q, s := limits()
			return q, s, renewal
		}
		return nil, "session_expired", renewal
	}
	retriedNetwork, adopted := false, false
	for {
		status, outcome := e.renewFactoryLogin(ctx, a, login, force)
		if status == "available" {
			// A quota 401 does not invalidate a fresh grant.
			q, s := limits()
			if s == "session_expired" {
				s = "unverified"
			}
			return q, s, outcome
		}
		if status == "busy" || status == "account_switched" {
			return nil, status, renewal
		}
		terminal := status == "session_expired" || status == "missing_refresh"
		transient := status == "temporarily_unavailable" || status == "transport_error"
		var next *factoryLogin
		if terminal && !adopted {
			next = e.replacementFactoryLogin(ctx, a, login)
		} else if transient && !retriedNetwork && (force || !login.auth.ExpiresAt.After(e.now())) && factoryRetryDelay(ctx, 0) {
			// Re-read before a bounded network retry. Another process may
			// have committed the response while the connection was lost.
			retriedNetwork = true
			current, _ := e.loadFactoryLogin(ctx, a)
			if current != nil && login.auth.SameSessionOwner(current.auth) {
				next = current
			}
		}
		if next != nil {
			changed := next.auth.AccessToken != login.auth.AccessToken || next.auth.RefreshToken != login.auth.RefreshToken
			*login = *next
			if changed {
				adopted = true
				force = false
				if next.auth.ExpiresAt.IsZero() || next.auth.ExpiresAt.After(e.now()) {
					e.saveFactoryLogin(ctx, a, login)
					q, s := limits()
					if s != "session_expired" {
						return q, s, "adopted"
					}
					force = true
				}
			}
			continue
		}
		if terminal {
			if ctx.Err() != nil {
				return nil, "unavailable", "interrupted"
			}
			if status == "session_expired" {
				outcome = login.rejection()
			}
			status = "session_expired"
		}
		// A failed early renewal does not invalidate an unexpired access token.
		if !force && login.auth.ExpiresAt.After(e.now()) {
			if q, s := limits(); s != "session_expired" {
				return q, s, outcome
			}
		}
		if status != "session_expired" && status != "rate_limited" {
			status = "unavailable"
		}
		return nil, status, outcome
	}
}

// A synchronized rejection is stronger than a stale copy in just one store.
// Scope it to a verified matching snapshot using the official Droid client.
// Older installations only recorded "invalid_grant". Recheck locally without
// exchanging that same refresh token a second time.
const (
	droidRejected        = "invalid_grant_droid"
	droidRejectedDefault = "invalid_grant_droid_default"
)

func syncedFactoryRejection(status string) bool {
	return status == droidRejected || status == droidRejectedDefault
}
func (l *factoryLogin) rejection() string {
	if !l.live || l.hash == "" || l.hash != l.vaultHash || !l.auth.UsesDroidClient() {
		return "invalid_grant"
	}
	if l.auth.ClientID == "" {
		return droidRejectedDefault
	}
	return droidRejected
}

// Called only on a new local observation or a cached startup. Match the
// decrypted identity rather than stale feature-flag metadata. A new login
// should be usable without a manual refresh or waiting for the next poll.
func (e *Engine) recoverChangedFactoryLogin(ctx context.Context) bool {
	if ctx.Err() != nil || !e.loadedFlag.Load() {
		return false
	}
	f := e.factoryCopy()
	if f.LocalActive == nil || f.LocalActive.AuthBlobSHA256 == "" {
		return false
	}
	for _, a := range f.Accounts {
		if a.Status == "available" {
			continue
		}
		if a.AuthBlobSHA256 == f.LocalActive.AuthBlobSHA256 && a.Renewal != "invalid_grant" && !(a.Renewal == "" && a.Status == "session_expired") {
			continue
		}
		blob, hash, err := localsubs.ReadDroidAuthSnapshotNoLock(e.getFactoryEnv())
		if err != nil || hash != f.LocalActive.AuthBlobSHA256 {
			return false
		}
		if login, _ := e.decodeFactoryLogin(a, blob, true); login != nil {
			e.refreshFactoryAccount(ctx, a.ID)
			return true
		}
	}
	return false
}
