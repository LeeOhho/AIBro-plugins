//go:build darwin

package localsubs

import (
	"encoding/base64"
	"encoding/hex"
	"errors"
	"strings"
)

// DefaultDroidKeychainKey intentionally never spawns /usr/bin/security or touches macOS Keychain
// directly. Per AI Bro v3.2.0 Host Permission Ownership, all macOS Keychain lookups are mediated
// exclusively by the signed AI Bro Host via `host.keychain.importOnce` into the plugin AES-GCM vault.
func DefaultDroidKeychainKey() ([]byte, error) {
	return nil, ErrFactoryKeychainUnavailable
}

// DecodeDroidAES256Key normalizes a 32-byte Droid AES-256 encryption key encoded as raw bytes,
// Base64, hex, or hex-wrapped Base64/hex.
func DecodeDroidAES256Key(raw string) ([]byte, bool) {
	return decodeDroidAES256Key(raw)
}

func decodeDroidAES256Key(raw string) ([]byte, bool) {
	if raw == "" {
		return nil, false
	}
	if b, err := base64.StdEncoding.DecodeString(raw); err == nil && len(b) == 32 {
		return b, true
	}
	if b, err := base64.RawStdEncoding.DecodeString(raw); err == nil && len(b) == 32 {
		return b, true
	}
	if b, err := hex.DecodeString(raw); err == nil {
		if len(b) == 32 {
			return b, true
		}
		inner := strings.TrimSpace(string(b))
		if b2, err := base64.StdEncoding.DecodeString(inner); err == nil && len(b2) == 32 {
			return b2, true
		}
		if b2, err := hex.DecodeString(inner); err == nil && len(b2) == 32 {
			return b2, true
		}
	}
	if len(raw) == 32 {
		return []byte(raw), true
	}
	return nil, false
}

// ErrFactoryKeychainUnavailable indicates Droid's encryption key is not yet imported into AI Bro's AES-GCM vault.
var ErrFactoryKeychainUnavailable = errors.New("factory keychain encryption key unavailable")
