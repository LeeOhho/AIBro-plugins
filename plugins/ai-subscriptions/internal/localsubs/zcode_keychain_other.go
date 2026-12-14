//go:build !darwin

package localsubs

import "errors"

var ErrZCodeKeychainUnavailable = errors.New("zcode keychain encryption key unavailable")

func DefaultZCodeKeychainKey(string) ([]byte, error) {
	return nil, ErrZCodeKeychainUnavailable
}

type CachedZCodeKeyProvider struct{}

func NewCachedZCodeKeyProvider(func(string) ([]byte, error)) *CachedZCodeKeyProvider {
	return &CachedZCodeKeyProvider{}
}

func (*CachedZCodeKeyProvider) Get(string) ([]byte, error) {
	return nil, ErrZCodeKeychainUnavailable
}
