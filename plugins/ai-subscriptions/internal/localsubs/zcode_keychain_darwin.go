//go:build darwin

package localsubs

import (
	"encoding/base64"
	"encoding/hex"
	"errors"
	"strings"
	"sync"
	"time"
)

// ErrZCodeKeychainUnavailable indicates ZCode's encryption key is not yet imported into AI Bro's AES-GCM vault.
var ErrZCodeKeychainUnavailable = errors.New("zcode keychain encryption key unavailable")

// DefaultZCodeKeychainKey intentionally never spawns /usr/bin/security or touches macOS Keychain
// directly. Per AI Bro v3.2.0 Host Permission Ownership, all macOS Keychain lookups are mediated
// exclusively by the signed AI Bro Host via `host.keychain.importOnce` into the plugin AES-GCM vault.
func DefaultZCodeKeychainKey(_ string) ([]byte, error) {
	return nil, ErrZCodeKeychainUnavailable
}

// DecodeZCodeAES256Key normalizes a 32-byte ZCode AES-256-GCM encryption key encoded as raw bytes,
// Base64/Base64URL, hex, or hex-wrapped Base64.
func DecodeZCodeAES256Key(raw string) ([]byte, bool) {
	return decodeZCodeAES256Key(raw)
}

func decodeZCodeAES256Key(raw string) ([]byte, bool) {
	if raw == "" {
		return nil, false
	}
	for _, dec := range []func(string) ([]byte, error){
		base64.RawURLEncoding.DecodeString,
		base64.URLEncoding.DecodeString,
		base64.StdEncoding.DecodeString,
		base64.RawStdEncoding.DecodeString,
		hex.DecodeString,
	} {
		if b, err := dec(raw); err == nil {
			if len(b) == 32 {
				return b, true
			}
			if inner := strings.TrimSpace(string(b)); inner != "" && inner != raw {
				for _, dec2 := range []func(string) ([]byte, error){
					base64.RawURLEncoding.DecodeString,
					base64.URLEncoding.DecodeString,
					base64.StdEncoding.DecodeString,
					base64.RawStdEncoding.DecodeString,
					hex.DecodeString,
				} {
					if b2, err2 := dec2(inner); err2 == nil && len(b2) == 32 {
						return b2, true
					}
				}
			}
		}
	}
	if len(raw) == 32 {
		return []byte(raw), true
	}
	return nil, false
}

// CachedZCodeKeyProvider memoizes ZCode's AES-256 key in memory per credential path
// and applies a 30-minute cooldown after failures/denials.
type CachedZCodeKeyProvider struct {
	mu      sync.Mutex
	fetch   func(credPath string) ([]byte, error)
	keys    map[string][]byte
	denied  map[string]time.Time
	nowFunc func() time.Time
}

func NewCachedZCodeKeyProvider(fetch func(credPath string) ([]byte, error)) *CachedZCodeKeyProvider {
	return &CachedZCodeKeyProvider{
		fetch:   fetch,
		keys:    make(map[string][]byte),
		denied:  make(map[string]time.Time),
		nowFunc: time.Now,
	}
}

// ClearNegativeCache drops cooldown entries so an explicit user action can retry Host vault import.
func (p *CachedZCodeKeyProvider) ClearNegativeCache() {
	if p == nil {
		return
	}
	p.mu.Lock()
	clear(p.denied)
	p.mu.Unlock()
}

func (p *CachedZCodeKeyProvider) Get(credPath string) ([]byte, error) {
	if p == nil || p.fetch == nil {
		return nil, ErrZCodeKeychainUnavailable
	}
	now := p.nowFunc()
	p.mu.Lock()
	if key, ok := p.keys[credPath]; ok && len(key) == 32 {
		cp := append([]byte(nil), key...)
		p.mu.Unlock()
		return cp, nil
	}
	if until, ok := p.denied[credPath]; ok && now.Before(until) {
		p.mu.Unlock()
		return nil, ErrZCodeKeychainUnavailable
	}
	p.mu.Unlock()

	key, err := p.fetch(credPath)
	p.mu.Lock()
	defer p.mu.Unlock()
	if err != nil || len(key) != 32 {
		p.denied[credPath] = p.nowFunc().Add(30 * time.Minute)
		if err == nil {
			err = ErrZCodeKeychainUnavailable
		}
		return nil, err
	}
	delete(p.denied, credPath)
	p.keys[credPath] = append([]byte(nil), key...)
	return append([]byte(nil), key...), nil
}
