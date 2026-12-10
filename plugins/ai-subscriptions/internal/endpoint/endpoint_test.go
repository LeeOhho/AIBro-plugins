package endpoint

import (
	"context"
	"errors"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
	"time"
)

func TestDestinationPolicy(t *testing.T) {
	for _, tc := range []struct {
		raw  string
		want error
	}{
		{"https://api.example.com/v1", nil}, {"https://10.0.0.5/v1", nil},
		{"http://api.example.com/v1", Insecure}, {"http://10.0.0.5/v1", Insecure},
		{"https://::1/v1", Invalid}, {"ftp://api.example.com/v1", Invalid}, {"", Invalid},
		{"http://localhost:8080/v1", Local}, {"https://LocalHost./v1", Local},
		{"https://app.localhost/v1", Local}, {"https://127.0.0.2/v1", Local},
		{"https://[::1]/v1", Local}, {"https://[::ffff:127.0.0.1]/v1", Local},
		{"https://0.0.0.0/v1", Local}, {"https://[::]/v1", Local},
	} {
		if _, err := Parse(tc.raw); err != tc.want {
			t.Errorf("%q: got %v, want %v", tc.raw, err, tc.want)
		}
	}
}

func TestDirectTransportChecksResolvedAddress(t *testing.T) {
	base := http.DefaultTransport.(*http.Transport).Clone()
	base.Proxy = nil
	tr := Transport(base, net.Dialer{Timeout: time.Second}).(*http.Transport)
	ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()
	// Exercise the production dialer independently of the URL check.
	conn, err := tr.DialContext(ctx, "tcp", "localhost:443")
	if conn != nil {
		conn.Close()
	}
	if !errors.Is(err, Local) {
		t.Fatalf("resolved loopback: %v", err)
	}
}

func TestRemoteHTTPSKeepsConfiguredTransportProxy(t *testing.T) {
	called := make(chan string, 1)
	proxy := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		called <- r.Method + " " + r.Host
		w.WriteHeader(http.StatusBadGateway) // Do not forward anything.
	}))
	defer proxy.Close()
	u, err := url.Parse(proxy.URL)
	if err != nil {
		t.Fatal(err)
	}
	base := http.DefaultTransport.(*http.Transport).Clone()
	base.Proxy = http.ProxyURL(u)
	client := &http.Client{Transport: Transport(base, net.Dialer{}), Timeout: 2 * time.Second}
	if resp, err := client.Get("https://api.example.invalid/"); err == nil {
		resp.Body.Close()
		t.Fatal("the fixture proxy should reject the tunnel")
	}
	select {
	case got := <-called:
		if got != "CONNECT api.example.invalid:443" {
			t.Fatal(got)
		}
	default:
		t.Fatal("the configured proxy was not used for the remote HTTPS destination")
	}
}
