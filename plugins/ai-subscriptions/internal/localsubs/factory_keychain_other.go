//go:build !darwin

package localsubs

import "errors"

// ErrFactoryKeychainUnavailable indicates Droid's keychain encryption key is unavailable on this OS.
var ErrFactoryKeychainUnavailable = errors.New("factory keychain encryption key unavailable")

// DefaultDroidKeychainKey is only supported on macOS.
func DefaultDroidKeychainKey() ([]byte, error) {
	return nil, ErrFactoryKeychainUnavailable
}
