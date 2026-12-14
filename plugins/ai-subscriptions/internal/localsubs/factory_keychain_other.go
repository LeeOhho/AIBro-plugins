//go:build !darwin

package localsubs

import "errors"

// ErrFactoryKeychainUnavailable indicates Droid's keychain encryption key is unavailable on this OS.
var ErrFactoryKeychainUnavailable = errors.New("factory keychain encryption key unavailable")

// DefaultDroidKeychainKey is only supported via AI Bro Host vault/broker.
func DefaultDroidKeychainKey() ([]byte, error) {
	return nil, ErrFactoryKeychainUnavailable
}

func DecodeDroidAES256Key(string) ([]byte, bool) {
	return nil, false
}
