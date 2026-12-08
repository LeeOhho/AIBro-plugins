package probe

import (
	"net"
	"net/url"
	"strings"
)

// guardEndpointScheme enforces plugin-protocol §2.4 at request time: outbound
// calls must use TLS. Cleartext HTTP is tolerated only for a loopback host,
// which is how a user points the plugin at a local model server
// (LM Studio / Ollama / llama.cpp). Input validation alone is not enough — a
// value written by an older build, a restored backup or the host's storage can
// still carry a remote http:// URL, and that request would put
// `Authorization: Bearer <key>` on the wire in the clear.
func guardEndpointScheme(target *url.URL) error {
	if target == nil || target.Host == "" {
		return probeError{code: "invalid_endpoint"}
	}
	switch strings.ToLower(target.Scheme) {
	case "https":
		return nil
	case "http":
		if isLoopbackEndpointHost(target.Hostname()) {
			return nil
		}
		return probeError{code: "insecure_endpoint"}
	default:
		return probeError{code: "invalid_endpoint"}
	}
}

// isLoopbackEndpointHost reports whether host resolves lexically to the local
// machine. Name lookups are deliberately avoided: the check must not depend on
// a resolver that an /etc/hosts entry or search domain can redirect.
func isLoopbackEndpointHost(host string) bool {
	lower := strings.ToLower(strings.TrimSuffix(host, "."))
	if lower == "localhost" || strings.HasSuffix(lower, ".localhost") {
		return true
	}
	if ip := net.ParseIP(lower); ip != nil {
		return ip.IsLoopback()
	}
	return false
}
