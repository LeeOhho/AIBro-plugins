//go:build darwin

package localsubs

import (
	"context"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"os/exec"
	"strings"
	"time"
)

const (
	droidKeychainService = "Factory CLI"
)

var droidKeychainAccounts = []string{
	"auth-encryption-key-security-cli",
	"auth-encryption-key",
}

// DefaultDroidKeychainKey reads Droid CLI's AES-256 encryption key strictly in memory
// from the macOS login keychain via /usr/bin/security (the same binary Droid uses when
// creating the item). Never writes the key to disk, logs, or environment variables.
func DefaultDroidKeychainKey() ([]byte, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 4*time.Second)
	defer cancel()

	for _, acct := range droidKeychainAccounts {
		cmd := exec.CommandContext(
			ctx,
			"/usr/bin/security",
			"find-generic-password",
			"-s", droidKeychainService,
			"-a", acct,
			"-w",
		)
		out, err := cmd.Output()
		if err != nil {
			continue
		}
		if key, ok := decodeDroidAES256Key(strings.TrimSpace(string(out))); ok {
			return key, nil
		}
	}
	return nil, ErrFactoryKeychainUnavailable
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
		// macOS `security -w` hex-encodes items when they contain non-UTF-8/trailing bytes.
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

// ErrFactoryKeychainUnavailable indicates Droid's macOS login keychain encryption key could not be read.
var ErrFactoryKeychainUnavailable = errors.New("factory keychain encryption key unavailable")
