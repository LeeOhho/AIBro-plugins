package localsubs

import (
	"crypto/aes"
	"crypto/cipher"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

// DroidKeyProvider retrieves the 32-byte AES-256 key for decrypting/encrypting
// Droid's auth.v2.loginkeychain blobs strictly in memory.
type DroidKeyProvider func() ([]byte, error)

// CachedDroidKeyProvider caches the in-memory 32-byte Droid encryption key read from
// the AI Bro Host AES-GCM vault to avoid redundant host.secrets.get calls on parallel refreshes.
type CachedDroidKeyProvider struct {
	mu     sync.Mutex
	loader DroidKeyProvider
	cached []byte
}

func NewCachedDroidKeyProvider(loader DroidKeyProvider) *CachedDroidKeyProvider {
	if loader == nil {
		loader = DefaultDroidKeychainKey
	}
	return &CachedDroidKeyProvider{loader: loader}
}

func (p *CachedDroidKeyProvider) Get() ([]byte, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if len(p.cached) == 32 {
		cp := append([]byte(nil), p.cached...)
		return cp, nil
	}
	if p.loader == nil {
		return nil, ErrFactoryKeychainUnavailable
	}
	key, err := p.loader()
	if err != nil {
		return nil, err
	}
	if len(key) != 32 {
		return nil, ErrFactoryKeychainUnavailable
	}
	p.cached = append([]byte(nil), key...)
	return append([]byte(nil), key...), nil
}

func (p *CachedDroidKeyProvider) Invalidate() {
	p.mu.Lock()
	for i := range p.cached {
		p.cached[i] = 0
	}
	p.cached = nil
	p.mu.Unlock()
}

// DroidAuthPayload holds the in-memory decrypted Factory Droid session.
// It is NEVER persisted to disk, logged, or serialized to UI/KV documents.
type DroidAuthPayload struct {
	RawFields    map[string]json.RawMessage
	AccessToken  string
	RefreshToken string
	ActiveOrgID  string
	Email        string
	UserID       string
	Subject      string // WorkOS sub, independent of the optional Droid user object
	OrgID        string
	ClientID     string
	Issuer       string
	IssuedAt     time.Time
	ExpiresAt    time.Time
	Region       string // "global" | "eu"
}

func (p *DroidAuthPayload) Identity() store.FactoryIdentity {
	if p == nil {
		return store.FactoryIdentity{}
	}
	return store.FactoryIdentity{UserID: p.UserID, OrgID: p.OrgID}
}

func (p *DroidAuthPayload) DisplayLabel() string {
	if p == nil {
		return ""
	}
	if strings.TrimSpace(p.Email) != "" {
		return strings.TrimSpace(p.Email)
	}
	if strings.TrimSpace(p.UserID) != "" {
		return strings.TrimSpace(p.UserID)
	}
	return "Factory"
}

func (p *DroidAuthPayload) IsExpiredAt(now time.Time) bool {
	if p == nil || p.ExpiresAt.IsZero() {
		return false
	}
	return !p.ExpiresAt.After(now.Add(2 * time.Minute))
}

// SameSessionOwner guards a renewal against a concurrent login or org switch.
// Droid's user.id and the WorkOS JWT subject need not be the same identifier.
func (p *DroidAuthPayload) SameSessionOwner(other *DroidAuthPayload) bool {
	return p != nil && other != nil && p.UserID != "" && p.UserID == other.UserID &&
		p.OrgID == other.OrgID && p.ActiveOrgID == other.ActiveOrgID &&
		(p.Subject == "" || other.Subject == "" || p.Subject == other.Subject)
}

// DecryptDroidAuthBlob decrypts Droid's AES-256-GCM auth.v2.loginkeychain blob strictly in memory.
func DecryptDroidAuthBlob(blob []byte, key []byte) (*DroidAuthPayload, error) {
	if len(key) != 32 {
		return nil, ErrFactoryKeychainUnavailable
	}
	if err := validateEncryptedAuthBlob(blob); err != nil {
		return nil, err
	}
	parts := strings.Split(strings.TrimSpace(string(blob)), ":")
	if len(parts) != 3 {
		return nil, ErrFactoryAuthInvalid
	}
	p0, err0 := base64.StdEncoding.DecodeString(parts[0])
	p1, err1 := base64.StdEncoding.DecodeString(parts[1])
	p2, err2 := base64.StdEncoding.DecodeString(parts[2])
	if err0 != nil || err1 != nil || err2 != nil {
		return nil, ErrFactoryAuthInvalid
	}

	iv := p0
	tag := p1
	ct := p2
	if len(tag) != 16 && len(ct) == 16 {
		// Fallback if ciphertext and tag order were swapped.
		ct, tag = p1, p2
	}
	if len(iv) < 12 || len(tag) != 16 || len(ct) == 0 {
		return nil, ErrFactoryAuthInvalid
	}

	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCMWithNonceSize(block, len(iv))
	if err != nil {
		return nil, ErrFactoryAuthInvalid
	}
	combined := make([]byte, 0, len(ct)+len(tag))
	combined = append(combined, ct...)
	combined = append(combined, tag...)

	plaintext, err := gcm.Open(nil, iv, combined, nil)
	if err != nil {
		return nil, ErrFactoryAuthInvalid
	}
	defer func() {
		for i := range plaintext {
			plaintext[i] = 0
		}
	}()

	return parseDroidAuthPlaintext(plaintext)
}

func parseDroidAuthPlaintext(plaintext []byte) (*DroidAuthPayload, error) {
	var rawFields map[string]json.RawMessage
	if err := json.Unmarshal(plaintext, &rawFields); err != nil || len(rawFields) == 0 {
		return nil, ErrFactoryAuthInvalid
	}
	var doc struct {
		AccessToken    string `json:"access_token"`
		RefreshToken   string `json:"refresh_token"`
		ActiveOrgID    string `json:"active_organization_id"`
		ActiveOrgCamel string `json:"activeOrganizationId"`
		Whoami         struct {
			InferenceRegion string `json:"inferenceRegion"`
		} `json:"whoami"`
		User struct {
			ID    string `json:"id"`
			Email string `json:"email"`
		} `json:"user"`
	}
	if err := json.Unmarshal(plaintext, &doc); err != nil {
		return nil, ErrFactoryAuthInvalid
	}
	accessToken := strings.TrimSpace(doc.AccessToken)
	if accessToken == "" {
		return nil, ErrFactoryAuthInvalid
	}

	out := &DroidAuthPayload{
		RawFields:    rawFields,
		AccessToken:  accessToken,
		RefreshToken: strings.TrimSpace(doc.RefreshToken),
		ActiveOrgID:  strings.TrimSpace(doc.ActiveOrgID),
		Email:        strings.TrimSpace(doc.User.Email),
		UserID:       strings.TrimSpace(doc.User.ID),
		Region:       "global",
	}
	if out.ActiveOrgID == "" {
		out.ActiveOrgID = strings.TrimSpace(doc.ActiveOrgCamel)
	}
	if strings.EqualFold(strings.TrimSpace(doc.Whoami.InferenceRegion), "eu") {
		out.Region = "eu"
	}

	// Decode JWT payload claims (standard WorkOS JWT) for email, userId, orgId, clientId, iss, exp.
	if segs := strings.Split(accessToken, "."); len(segs) == 3 {
		if claimBytes, err := base64.RawURLEncoding.DecodeString(strings.TrimRight(segs[1], "=")); err == nil {
			var claims struct {
				Sub           string `json:"sub"`
				ID            string `json:"id"`
				Email         string `json:"email"`
				OrgID         string `json:"org_id"`
				ExternalOrgID string `json:"external_org_id"`
				ClientID      string `json:"client_id"`
				Iss           string `json:"iss"`
				Iat           int64  `json:"iat"`
				Exp           int64  `json:"exp"`
			}
			if json.Unmarshal(claimBytes, &claims) == nil {
				if out.Email == "" {
					out.Email = strings.TrimSpace(claims.Email)
				}
				if out.UserID == "" {
					out.UserID = strings.TrimSpace(claims.Sub)
				}
				if out.UserID == "" {
					out.UserID = strings.TrimSpace(claims.ID)
				}
				out.Subject = strings.TrimSpace(claims.Sub)
				if claims.Iat > 0 {
					out.IssuedAt = time.Unix(claims.Iat, 0).UTC()
				}
				out.ClientID = strings.TrimSpace(claims.ClientID)
				out.Issuer = strings.TrimSpace(claims.Iss)
				if claims.Exp > 0 {
					out.ExpiresAt = time.Unix(claims.Exp, 0).UTC()
				}
				if out.OrgID == "" {
					out.OrgID = strings.TrimSpace(out.ActiveOrgID)
				}
				if out.OrgID == "" {
					out.OrgID = strings.TrimSpace(claims.OrgID)
				}
				if out.OrgID == "" {
					out.OrgID = strings.TrimSpace(claims.ExternalOrgID)
				}
			}
		}
	}
	if out.OrgID == "" {
		out.OrgID = out.ActiveOrgID
	}
	if out.UserID == "" {
		return nil, ErrFactoryAuthInvalid
	}
	return out, nil
}

// EncryptDroidAuthBlob serializes rawFields and encrypts using Droid's exact AES-256-GCM
// envelope format: base64(16-byte IV):base64(16-byte GCM tag):base64(ciphertext).
func EncryptDroidAuthBlob(rawFields map[string]json.RawMessage, key []byte) ([]byte, error) {
	if len(key) != 32 {
		return nil, ErrFactoryKeychainUnavailable
	}
	plaintext, err := json.Marshal(rawFields)
	if err != nil {
		return nil, err
	}
	defer func() {
		for i := range plaintext {
			plaintext[i] = 0
		}
	}()

	iv := make([]byte, 16)
	if _, err := rand.Read(iv); err != nil {
		return nil, err
	}
	block, err := aes.NewCipher(key)
	if err != nil {
		return nil, err
	}
	gcm, err := cipher.NewGCMWithNonceSize(block, len(iv))
	if err != nil {
		return nil, err
	}
	sealed := gcm.Seal(nil, iv, plaintext, nil)
	if len(sealed) < 16 {
		return nil, ErrFactoryAuthInvalid
	}
	ct := sealed[:len(sealed)-16]
	tag := sealed[len(sealed)-16:]
	encoded := base64.StdEncoding.EncodeToString(iv) + ":" +
		base64.StdEncoding.EncodeToString(tag) + ":" +
		base64.StdEncoding.EncodeToString(ct)
	return []byte(encoded), nil
}

// UpdateAndReencryptDroidAuth rotates access_token (and optional refresh_token) while
// preserving all other fields Droid expects, then re-encrypts into Droid's native envelope.
func UpdateAndReencryptDroidAuth(orig *DroidAuthPayload, newAccessToken, newRefreshToken string, key []byte) ([]byte, *DroidAuthPayload, error) {
	if orig == nil || strings.TrimSpace(newAccessToken) == "" {
		return nil, nil, ErrFactoryAuthInvalid
	}
	merged := make(map[string]json.RawMessage, len(orig.RawFields)+2)
	for k, v := range orig.RawFields {
		merged[k] = append(json.RawMessage(nil), v...)
	}
	atJSON, err := json.Marshal(strings.TrimSpace(newAccessToken))
	if err != nil {
		return nil, nil, err
	}
	merged["access_token"] = atJSON
	if rt := strings.TrimSpace(newRefreshToken); rt != "" {
		rtJSON, err := json.Marshal(rt)
		if err != nil {
			return nil, nil, err
		}
		merged["refresh_token"] = rtJSON
	}

	blob, err := EncryptDroidAuthBlob(merged, key)
	if err != nil {
		return nil, nil, err
	}
	updated, err := DecryptDroidAuthBlob(blob, key)
	if err != nil {
		return nil, nil, err
	}
	if !orig.SameSessionOwner(updated) {
		return nil, nil, ErrFactoryAuthInvalid
	}
	return blob, updated, nil
}

// RefreshLocalDroidAuthUnderLock coordinates an access token refresh for the currently
// active ~/.factory/auth.v2.loginkeychain under Droid 1.23.0's refresh -> write locks.
// If Droid already refreshed the token while we waited for the lock, it returns the
// fresher on-disk blob without calling refresher.
func RefreshLocalDroidAuthUnderLock(
	env Env,
	expected *DroidAuthPayload,
	key []byte,
	now time.Time,
	forceRefresh bool,
	refresher func(payload *DroidAuthPayload) (newAccess, newRefresh, status string),
) (newBlob []byte, payload *DroidAuthPayload, refreshed bool, status string, err error) {
	factoryRoot := resolveFactoryRoot(env)
	if factoryRoot == "" {
		return nil, nil, false, "unavailable", ErrFactoryAuthMissing
	}
	locks, err := AcquireDroidLocks(factoryRoot)
	if err != nil {
		return nil, nil, false, "busy", err
	}
	defer locks.Release()

	authPath := filepath.Join(factoryRoot, droidAuthFileName)
	liveBlob, err := readAuthFileBytes(authPath)
	if err != nil {
		return nil, nil, false, "missing_key", err
	}
	livePayload, err := DecryptDroidAuthBlob(liveBlob, key)
	if err != nil {
		return nil, nil, false, "snapshot_invalid", err
	}
	if !expected.SameSessionOwner(livePayload) {
		return nil, nil, false, "account_switched", errors.New("active local account changed before refresh")
	}
	// A 401 belongs to the token that was sent, never to a replacement
	// obtained while we waited for Droid's locks.
	changed := livePayload.AccessToken != expected.AccessToken || livePayload.RefreshToken != expected.RefreshToken
	if (!forceRefresh && !livePayload.IsExpiredAt(now)) || (changed && (livePayload.ExpiresAt.IsZero() || livePayload.ExpiresAt.After(now))) {
		return liveBlob, livePayload, false, "available", nil
	}
	newAccess, newRefresh, refStatus := refresher(livePayload)
	if refStatus != "available" {
		return liveBlob, livePayload, false, refStatus, errors.New("Factory renewal failed")
	}
	updatedBlob, updatedPayload, err := UpdateAndReencryptDroidAuth(livePayload, newAccess, newRefresh, key)
	if err != nil {
		return nil, nil, false, "unavailable", err
	}
	// Keep the rotated pair even on a local I/O error. The caller can
	// still persist it to the host vault and repair this file later.
	if err := atomicWriteAuthFile(factoryRoot, authPath, updatedBlob); err != nil {
		return updatedBlob, updatedPayload, true, "write_failed", err
	}
	return updatedBlob, updatedPayload, true, "available", nil
}

func atomicWriteAuthFile(factoryRoot, authPath string, data []byte) error {
	tmpToken, err := newRandomUUIDv4()
	if err != nil {
		return err
	}
	tmpPath := filepath.Join(factoryRoot, fmt.Sprintf(".%s.aibro.%s.tmp", droidAuthFileName, tmpToken[:8]))
	f, err := os.OpenFile(tmpPath, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return err
	}
	cleanupTmp := true
	defer func() {
		if cleanupTmp {
			_ = os.Remove(tmpPath)
		}
	}()
	if _, err := f.Write(data); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Sync(); err != nil {
		_ = f.Close()
		return err
	}
	if err := f.Close(); err != nil {
		return err
	}
	if err := os.Rename(tmpPath, authPath); err != nil {
		return err
	}
	cleanupTmp = false
	return nil
}
