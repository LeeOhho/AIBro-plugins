package localsubs

import (
	"net"
	"strings"
)

// isLoopbackTarget reports whether host names the local machine. Only loopback
// targets may be reached over cleartext HTTP; everything else must stay on TLS.
func isLoopbackTarget(host string) bool {
	lower := strings.ToLower(strings.TrimSuffix(host, "."))
	if lower == "localhost" || strings.HasSuffix(lower, ".localhost") {
		return true
	}
	if ip := net.ParseIP(lower); ip != nil {
		return ip.IsLoopback()
	}
	return false
}
