//go:build darwin

package localsubs

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"os/exec"
	"strings"
	"sync"
	"time"
)

const zcodeKeychainService = "ZCode Credential Encryption"

// ErrZCodeKeychainUnavailable indicates ZCode's macOS login keychain encryption key could not be read.
var ErrZCodeKeychainUnavailable = errors.New("zcode keychain encryption key unavailable")

// DefaultZCodeKeychainKey reads ZCode's AES-256-GCM encryption key strictly in memory
// from the macOS login keychain via /usr/bin/security. The account name is sha256(absCredPath).
// Never writes the key to disk, logs, or environment variables.
func DefaultZCodeKeychainKey(credPath string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()

	var accounts []string
	if credPath != "" {
		sum := sha256.Sum256([]byte(credPath))
		accounts = append(accounts, hex.EncodeToString(sum[:]))
	}

	for _, acct := range accounts {
		cmd := exec.CommandContext(
			ctx,
			"/usr/bin/security",
			"find-generic-password",
			"-s", zcodeKeychainService,
			"-a", acct,
			"-w",
		)
		out, err := cmd.Output()
		if err != nil {
			continue
		}
		if key, ok := decodeZCodeAES256Key(strings.TrimSpace(string(out))); ok {
			return key, nil
		}
	}

	// Fallback: lookup by service alone if ZCode used a canonicalized path variant.
	cmd := exec.CommandContext(
		ctx,
		"/usr/bin/security",
		"find-generic-password",
		"-s", zcodeKeychainService,
		"-w",
	)
	if out, err := cmd.Output(); err == nil {
		if key, ok := decodeZCodeAES256Key(strings.TrimSpace(string(out))); ok {
			return key, nil
		}
	}
	return nil, ErrZCodeKeychainUnavailable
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
			// macOS `security -w` hex-encodes items with non-ASCII/trailing bytes; peel once.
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

// CachedZCodeKeyProvider memoizes ZCode's Keychain key in memory per credential path
// and applies a 30-minute cooldown after failures/denials so macOS Keychain prompts never spam.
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
