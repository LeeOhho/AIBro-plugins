// Package testhttp supplies an isolated HTTPS provider for plugin tests.
package testhttp

import (
	"context"
	"fmt"
	"net"
	"net/http"
	"net/http/httptest"
)

// Use a remote HTTPS origin in requests. Only the test transport dials the
// fixture listener, using httptest's certificate for example.com.
func NewServer(handler http.Handler) *httptest.Server {
	srv := httptest.NewTLSServer(handler)
	srv.URL = "https://example.com"
	tr := srv.Client().Transport.(*http.Transport)
	tr.DialContext = func(ctx context.Context, network, address string) (net.Conn, error) {
		if address != "example.com:443" {
			return nil, fmt.Errorf("unexpected fixture address %q", address)
		}
		return (&net.Dialer{}).DialContext(ctx, network, srv.Listener.Addr().String())
	}
	return srv
}
