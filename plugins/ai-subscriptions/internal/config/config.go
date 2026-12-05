package config

import (
	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"errors"
	"net"
	"net/url"
	"path"
	"strings"
	"unicode/utf8"
)

type Protocol uint8

const (
	ProtocolOpenAI Protocol = iota + 1
	ProtocolAnthropic
	ProtocolGemini
)

type Source struct {
	ID            string
	DisplayName   string
	BaseURL       *url.URL
	APIKey        string
	UpstreamModel string
	Protocol      Protocol
	CustomHeaders map[string]string
}

// SourceFromProto validates one explicit diagnostic. No route or account pool exists.
func SourceFromProto(raw *gatewayv1.UpstreamSource) (Source, error) {
	return sourceFromProto(raw, true)
}
func ProbeSourceFromProto(raw *gatewayv1.UpstreamSource) (Source, error) {
	return sourceFromProto(raw, false)
}
func sourceFromProto(raw *gatewayv1.UpstreamSource, requireModel bool) (Source, error) {
	if raw == nil {
		return Source{}, errors.New("source is required")
	}
	id, name := strings.TrimSpace(raw.GetId()), strings.TrimSpace(raw.GetDisplayName())
	if id == "" || len(id) > 128 || !utf8.ValidString(id) || strings.ContainsAny(id, "\x00\r\n") {
		return Source{}, errors.New("id is invalid")
	}
	if name == "" || len(name) > 512 || !utf8.ValidString(name) || strings.ContainsAny(name, "\x00\r\n") {
		return Source{}, errors.New("display name is invalid")
	}
	if len(raw.GetBaseUrl()) > 8<<10 {
		return Source{}, errors.New("base URL is too long")
	}
	base, err := normalizeBaseURL(raw.GetBaseUrl())
	if err != nil {
		return Source{}, err
	}
	key := raw.GetApiKey()
	if key == "" || len(key) > 32<<10 || !utf8.ValidString(key) || strings.ContainsAny(key, "\x00\r\n") {
		return Source{}, errors.New("API key is required")
	}
	model := strings.TrimSpace(raw.GetUpstreamModel())
	if (requireModel && model == "") || len(model) > 4<<10 || !utf8.ValidString(model) || strings.ContainsAny(model, "\x00\r\n") {
		return Source{}, errors.New("upstream model is invalid")
	}
	if raw.GetProtocol() < gatewayv1.UpstreamProtocol_UPSTREAM_PROTOCOL_OPENAI || raw.GetProtocol() > gatewayv1.UpstreamProtocol_UPSTREAM_PROTOCOL_GEMINI {
		return Source{}, errors.New("upstream protocol is unsupported")
	}
	protocol := Protocol(raw.GetProtocol())
	headers, err := parseCustomHeaders(raw.GetCustomHeaders())
	if err != nil {
		return Source{}, err
	}
	return Source{ID: id, DisplayName: name, BaseURL: base, APIKey: key, UpstreamModel: model, Protocol: protocol, CustomHeaders: headers}, nil
}
func parseCustomHeaders(raw map[string]string) (map[string]string, error) {
	if len(raw) > 64 {
		return nil, errors.New("custom headers exceed the count limit")
	}
	result := make(map[string]string, len(raw))
	totalBytes := 0
	for name, value := range raw {
		if len(name) == 0 || len(name) > 256 || !validHeaderName(name) {
			return nil, errors.New("custom header name is invalid")
		}
		if len(value) == 0 || len(value) > 8<<10 || !utf8.ValidString(value) || strings.ContainsAny(value, "\x00\r\n") {
			return nil, errors.New("custom header value is invalid")
		}
		switch strings.ToLower(name) {
		case "host", "content-length", "connection", "transfer-encoding", "proxy-authorization", "proxy-authenticate", "upgrade":
			return nil, errors.New("custom header is not permitted")
		}
		totalBytes += len(name) + len(value)
		if totalBytes > 64<<10 {
			return nil, errors.New("custom headers exceed the size limit")
		}
		result[name] = value
	}
	return result, nil
}

func validHeaderName(value string) bool {
	for index := 0; index < len(value); index++ {
		character := value[index]
		if (character >= 'a' && character <= 'z') ||
			(character >= 'A' && character <= 'Z') ||
			(character >= '0' && character <= '9') ||
			strings.ContainsRune("!#$%&'*+-.^_`|~", rune(character)) {
			continue
		}
		return false
	}
	return true
}

func normalizeBaseURL(raw string) (*url.URL, error) {
	trimmed := strings.TrimSpace(raw)
	parsed, err := url.Parse(trimmed)
	if err != nil {
		return nil, errors.New("base URL is invalid")
	}
	if parsed.Scheme != "https" && parsed.Scheme != "http" {
		return nil, errors.New("base URL must use http or https")
	}
	if parsed.Host == "" || parsed.User != nil || parsed.Fragment != "" {
		return nil, errors.New("base URL must contain only a host, path, and optional query")
	}
	host := parsed.Hostname()
	if host == "" {
		return nil, errors.New("base URL host is invalid")
	}
	if parsed.Scheme == "http" && !isLoopbackHost(host) {
		return nil, errors.New("non-loopback base URL must use https")
	}

	cleanedPath := path.Clean("/" + strings.TrimSpace(parsed.Path))
	for _, suffix := range []string{
		"/chat/completions",
		"/responses",
		"/completions",
		"/embeddings",
		"/models",
	} {
		if strings.HasSuffix(cleanedPath, suffix) {
			cleanedPath = strings.TrimSuffix(cleanedPath, suffix)
			break
		}
	}
	if cleanedPath == "/" || cleanedPath == "." {
		cleanedPath = "/v1"
	}
	parsed.Path = strings.TrimSuffix(cleanedPath, "/")
	parsed.RawPath = ""
	return parsed, nil
}

func isLoopbackHost(host string) bool {
	if strings.EqualFold(host, "localhost") || strings.HasSuffix(strings.ToLower(host), ".localhost") {
		return true
	}
	ip := net.ParseIP(host)
	return ip != nil && ip.IsLoopback()
}
