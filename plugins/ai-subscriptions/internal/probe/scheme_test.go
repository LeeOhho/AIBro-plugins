package probe

import (
	"net/url"
	"testing"
)

// plugin-protocol §2.4: outbound traffic must be TLS. Cleartext HTTP is only
// tolerable for a loopback target (local model servers), never for a remote host
// — otherwise `Authorization: Bearer <key>` would travel in the clear.
func TestGuardEndpointScheme(t *testing.T) {
	cases := []struct {
		raw     string
		wantErr string
	}{
		{"https://api.example.com/v1", ""},
		{"http://127.0.0.1:1234/v1", ""},
		{"http://localhost:3000/v1", ""},
		{"http://[::1]:8080/v1", ""},
		{"http://api.example.com/v1", "insecure_endpoint"},
		{"http://10.0.0.5:1234/v1", "insecure_endpoint"},
		{"ftp://api.example.com/v1", "invalid_endpoint"},
	}
	for _, tc := range cases {
		target, err := url.Parse(tc.raw)
		if err != nil {
			t.Fatalf("parse %q: %v", tc.raw, err)
		}
		got := guardEndpointScheme(target)
		if tc.wantErr == "" {
			if got != nil {
				t.Errorf("%s: expected acceptance, got %v", tc.raw, got)
			}
			continue
		}
		var typed probeError
		if !asProbeError(got, &typed) || typed.code != tc.wantErr {
			t.Errorf("%s: expected %s, got %v", tc.raw, tc.wantErr, got)
		}
	}
}

func asProbeError(err error, target *probeError) bool {
	if typed, ok := err.(probeError); ok {
		*target = typed
		return true
	}
	return false
}
