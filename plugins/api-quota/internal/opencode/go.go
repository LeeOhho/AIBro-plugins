package opencode

import (
	"net/url"
	"path"
	"strings"
)

const SessionHeader = "X-Opencode-Session"

func IsGo(baseURL *url.URL) bool {
	if baseURL == nil || baseURL.Scheme != "https" || baseURL.Port() != "" {
		return false
	}
	return strings.EqualFold(baseURL.Hostname(), "opencode.ai") &&
		path.Clean(baseURL.Path) == "/zen/go/v1"
}
