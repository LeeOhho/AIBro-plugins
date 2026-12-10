// Package endpoint enforces the host contract for subscription API destinations.
package endpoint

import (
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strings"
	"syscall"
)

type Error string

const (
	Invalid  Error = "invalid_endpoint"
	Insecure Error = "insecure_endpoint"
	Local    Error = "local_endpoint"
)

func (e Error) Error() string { return e.Message(true) }

func (e Error) Message(en bool) string {
	switch e {
	case Local:
		if en {
			return "Local API addresses are not supported. Use a remote HTTPS address."
		}
		return "不支持本机 API 地址，请使用远程 HTTPS 地址。"
	case Insecure:
		if en {
			return "The API address must use HTTPS."
		}
		return "API 地址必须使用 HTTPS。"
	default:
		if en {
			return "Invalid API address."
		}
		return "API 地址无效。"
	}
}

func Parse(raw string) (*url.URL, error) {
	u, err := url.Parse(raw)
	if err != nil {
		return nil, Invalid
	}
	if err := Validate(u); err != nil {
		return nil, err
	}
	return u, nil
}

func Validate(u *url.URL) error {
	if u == nil || u.Hostname() == "" || u.User != nil {
		return Invalid
	}
	if strings.Count(u.Host, ":") > 1 && !strings.HasPrefix(u.Host, "[") {
		return Invalid // IPv6 URL authorities must use brackets.
	}
	host := strings.TrimSuffix(strings.ToLower(u.Hostname()), ".")
	if host == "localhost" || strings.HasSuffix(host, ".localhost") {
		return Local
	}
	if addr, err := netip.ParseAddr(host); err == nil && localAddress(addr) {
		return Local
	}
	switch strings.ToLower(u.Scheme) {
	case "https":
		return nil
	case "http":
		return Insecure
	default:
		return Invalid
	}
}

func localAddress(addr netip.Addr) bool {
	addr = addr.WithZone("").Unmap()
	return addr.IsLoopback() || addr.IsUnspecified()
}

// A direct connection must check the actual resolved IP before connecting, even
// when the configured hostname looks remote. A configured transport proxy is a
// separate hop and keeps its existing transport and TLS behavior.
func Transport(base *http.Transport, dialer net.Dialer) http.RoundTripper {
	direct := base.Clone()
	direct.Proxy = nil
	dialer.Control = func(_, address string, _ syscall.RawConn) error {
		peer, err := netip.ParseAddrPort(address)
		if err != nil {
			return Invalid
		}
		if localAddress(peer.Addr()) {
			return Local
		}
		return nil
	}
	direct.DialContext = dialer.DialContext
	if base.Proxy == nil {
		return direct
	}
	return proxyOrDirect{base, direct}
}

type proxyOrDirect struct{ original, direct *http.Transport }

func (t proxyOrDirect) RoundTrip(req *http.Request) (*http.Response, error) {
	proxy, err := t.original.Proxy(req)
	if err != nil {
		return nil, err
	}
	if proxy != nil {
		return t.original.RoundTrip(req)
	}
	return t.direct.RoundTrip(req)
}
