package localsubs

import (
	"context"
	"encoding/json"
	"math"
	"net/http"
	"net/url"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/reading"
	"aibro.plugins/ai-subscriptions/internal/store"
)

// FactoryClient reads only identity, quota limits, and OAuth refresh endpoints.
// No response bodies or transport errors containing upstream text leave this client.
type FactoryClient struct {
	Client   *http.Client
	Now      func() time.Time
	AuthBase string // optional test override for WorkOS token refresh endpoint
	base     string // fixed local scanner endpoint, or a test fixture
	org      string
}

func (c FactoryClient) now() time.Time {
	if c.Now != nil {
		return c.Now()
	}
	return time.Now()
}

func (c FactoryClient) httpClient() *http.Client {
	if c.Client != nil {
		return c.Client
	}
	return defaultNoCrossHostRedirectClient()
}

func (c FactoryClient) get(ctx context.Context, key, region, path string) ([]byte, string) {
	base := c.base
	if base == "" {
		switch region {
		case "global", "":
			base = "https://api.factory.ai"
		case "eu":
			base = "https://api.eu.factory.ai"
		default:
			return nil, "unavailable"
		}
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, base+path, nil)
	if err != nil {
		return nil, "unavailable"
	}
	req.Header.Set("Authorization", "Bearer "+key)
	req.Header.Set("Accept", "application/json")
	if path == "/api/cli/whoami" {
		req.Header.Set("X-Factory-Whoami-Extended", "true")
	} else {
		req.Header.Set("X-Factory-Client", "cli")
	}
	if c.org != "" {
		req.Header.Set("X-Factory-Org-Id", c.org)
	}
	status, body, err := doJSONRequest(ctx, c.httpClient(), req)
	if err != nil {
		return nil, "unavailable"
	}
	switch status {
	case http.StatusOK:
		return body, "available"
	case http.StatusUnauthorized:
		return nil, "session_expired"
	case http.StatusForbidden:
		return nil, "forbidden"
	case http.StatusTooManyRequests:
		return nil, "rate_limited"
	default:
		return nil, "unavailable"
	}
}

// Droid's public WorkOS application ID. Older Droid access tokens may lack
// client_id. The last component of iss is not necessarily the CLI app ID.
const droidWorkOSClient = "client_01HNM792M5G5G1A2THWPXKFMXB"

// UsesDroidClient reports the effective public application, never a token or identifier.
func (p *DroidAuthPayload) UsesDroidClient() bool {
	return p != nil && (p.ClientID == "" || p.ClientID == droidWorkOSClient)
}

func resolveWorkOSAuthEndpoint(authBase, issuer string) string {
	if strings.TrimSpace(authBase) != "" {
		return strings.TrimRight(strings.TrimSpace(authBase), "/") + "/user_management/authenticate"
	}
	// Preserve the known Factory auth domain for legacy clients. Never send
	// a refresh token to an arbitrary subdomain, port or userinfo from iss.
	if u, err := url.Parse(strings.TrimSpace(issuer)); err == nil && u.Scheme == "https" && u.User == nil && strings.EqualFold(u.Host, "auth.factory.ai") {
		return "https://auth.factory.ai/user_management/authenticate"
	}
	return "https://api.workos.com/user_management/authenticate"
}

// RefreshOAuthToken exchanges only a Droid session. Persist a rotated pair
// before reading limits. Only fixed local codes, never vendor text, escape.
func (c FactoryClient) RefreshOAuthToken(ctx context.Context, clientID, refreshToken, issuer string) (accessToken, newRefreshToken, status string) {
	clientID = strings.TrimSpace(clientID)
	refreshToken = strings.TrimSpace(refreshToken)
	if refreshToken == "" {
		return "", "", "missing_refresh"
	}
	if clientID == "" {
		clientID = droidWorkOSClient
	}
	if clientID == droidWorkOSClient {
		issuer = "" // Droid uses the production WorkOS API, independent of iss.
	}
	form := url.Values{
		"client_id":     {clientID},
		"grant_type":    {"refresh_token"},
		"refresh_token": {refreshToken},
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, resolveWorkOSAuthEndpoint(c.AuthBase, issuer), strings.NewReader(form.Encode()))
	if err != nil {
		return "", "", "unavailable"
	}
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")
	client := *c.httpClient()
	client.CheckRedirect = func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }
	code, body, err := doJSONRequest(ctx, &client, req)
	if err != nil {
		return "", "", "transport_error"
	}
	switch code {
	case http.StatusOK:
		var resp struct {
			AccessToken  string `json:"access_token"`
			RefreshToken string `json:"refresh_token"`
		}
		if json.Unmarshal(body, &resp) != nil || strings.TrimSpace(resp.AccessToken) == "" {
			return "", "", "invalid_response"
		}
		return strings.TrimSpace(resp.AccessToken), strings.TrimSpace(resp.RefreshToken), "available"
	case http.StatusBadRequest, http.StatusUnauthorized, http.StatusForbidden:
		var resp struct {
			Error string `json:"error"`
		}
		if json.Unmarshal(body, &resp) == nil {
			if code == http.StatusBadRequest && resp.Error == "invalid_grant" {
				return "", "", "session_expired"
			}
			if resp.Error == "invalid_client" {
				return "", "", "invalid_client"
			}
		}
		return "", "", "request_rejected"
	case http.StatusTooManyRequests:
		return "", "", "rate_limited"
	case http.StatusRequestTimeout, http.StatusInternalServerError, http.StatusBadGateway, http.StatusServiceUnavailable, http.StatusGatewayTimeout:
		return "", "", "temporarily_unavailable"
	default:
		return "", "", "unavailable"
	}
}

func (c FactoryClient) Identify(ctx context.Context, key, region string) (store.FactoryIdentity, string) {
	body, status := c.get(ctx, key, region, "/api/cli/whoami")
	var id store.FactoryIdentity
	if status != "available" {
		return id, status
	}
	if json.Unmarshal(body, &id) != nil || strings.TrimSpace(id.UserID) == "" || strings.TrimSpace(id.OrgID) == "" {
		return store.FactoryIdentity{}, "unverified"
	}
	return id, "available"
}

// SessionLimits receives a copy of the client. Each concurrent read must
// stay in its Droid organization. A WorkOS org claim is not a Factory org ID.
func (c FactoryClient) SessionLimits(ctx context.Context, session *DroidAuthPayload, region string) ([]store.QuotaItem, string) {
	if session == nil || session.AccessToken == "" {
		return nil, "session_expired"
	}
	c.org = strings.TrimSpace(session.ActiveOrgID)
	return c.Limits(ctx, session.AccessToken, region)
}

func (c FactoryClient) Limits(ctx context.Context, key, region string) ([]store.QuotaItem, string) {
	body, status := c.get(ctx, key, region, "/api/billing/limits")
	if status != "available" {
		return nil, status
	}
	data := localUsageObject(body)
	if data == nil {
		return nil, "unavailable"
	}
	if data["usesTokenRateLimitsBilling"] == false {
		return nil, "no_limits"
	}
	limits, _ := data["limits"].(map[string]any)
	now := c.now().UTC()
	var quotas []store.QuotaItem
	for _, pool := range []struct {
		id      string
		aliases []string
	}{
		{"standard", []string{"standard"}}, {"core", []string{"core", "droidCore"}},
	} {
		for _, w := range []struct {
			key, window string
			span        int
		}{
			{"fiveHour", "fiveHour", 18000}, {"weekly", "sevenDay", 604800}, {"monthly", "monthly", 2592000},
		} {
			// A malformed value only invalidates that window. Some replies use
			// both Core aliases while a client is migrating between API versions.
			for _, alias := range pool.aliases {
				bucket, _ := limits[alias].(map[string]any)
				row, ok := bucket[w.key].(map[string]any)
				if !ok {
					continue
				}
				q := store.QuotaItem{Kind: store.QuotaKindPercent, Pool: pool.id, Window: w.window, Amount: 100, Unlimited: row["unlimited"] == true}
				if !q.Unlimited {
					used, ok := reading.Percent(row["usedPercent"])
					if !ok {
						continue
					}
					q.Amount = 100 - used
					if end, ok := reading.Time(row["windowEnd"]); ok && end.After(now) {
						q.ResetAt = end.Format(time.RFC3339)
					} else if seconds, ok := reading.Number(row["secondsRemaining"]); ok && seconds > 0 && seconds <= float64(w.span) {
						q.ResetAt = now.Add(time.Duration(math.Ceil(seconds)) * time.Second).Format(time.RFC3339)
					}
				}
				quotas = append(quotas, q)
				break
			}
		}
	}
	// Preserve upstream extra usage separately for compatibility with old
	// snapshots. Only plan windows are eligible for a subscription view.
	if cents, ok := reading.Number(data["extraUsageBalanceCents"]); ok && cents >= 0 && cents == math.Trunc(cents) && len(quotas) > 0 {
		quotas = append(quotas, store.QuotaItem{Kind: store.QuotaKindMoney, Currency: "USD", Amount: cents / 100})
	}
	if len(quotas) == 0 {
		return nil, "unavailable"
	}
	return quotas, "available"
}
