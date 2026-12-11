package localsubs

import (
	"bytes"
	"context"
	"encoding/json"
	"math"
	"net/http"
	"net/url"
	"strings"
	"time"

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
	if c.base != "" {
		req.Header.Set("X-Factory-Client", "cli")
	} // preserve the existing local Droid request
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

func resolveWorkOSAuthEndpoint(authBase, issuer string) string {
	if strings.TrimSpace(authBase) != "" {
		return strings.TrimRight(strings.TrimSpace(authBase), "/") + "/user_management/authenticate"
	}
	if u, err := url.Parse(strings.TrimSpace(issuer)); err == nil && strings.EqualFold(u.Scheme, "https") {
		host := strings.ToLower(u.Hostname())
		if host == "api.workos.com" || strings.HasSuffix(host, ".workos.com") || strings.HasSuffix(host, ".factory.ai") {
			return "https://" + u.Host + "/user_management/authenticate"
		}
	}
	return "https://api.workos.com/user_management/authenticate"
}

// RefreshOAuthToken exchanges a Droid WorkOS refresh_token for a new access_token and
// rotated refresh_token. Callers MUST immediately persist the returned refresh_token.
func (c FactoryClient) RefreshOAuthToken(ctx context.Context, clientID, refreshToken, issuer string) (accessToken, newRefreshToken, status string) {
	clientID = strings.TrimSpace(clientID)
	refreshToken = strings.TrimSpace(refreshToken)
	if clientID == "" || refreshToken == "" {
		return "", "", "session_expired"
	}
	endpointURL := resolveWorkOSAuthEndpoint(c.AuthBase, issuer)
	payload, err := json.Marshal(map[string]string{
		"client_id":     clientID,
		"grant_type":    "refresh_token",
		"refresh_token": refreshToken,
	})
	if err != nil {
		return "", "", "unavailable"
	}
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, endpointURL, bytes.NewReader(payload))
	if err != nil {
		return "", "", "unavailable"
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")

	code, body, err := doJSONRequest(ctx, c.httpClient(), req)
	if err != nil {
		return "", "", "unavailable"
	}
	switch code {
	case http.StatusOK:
		var resp struct {
			AccessToken  string `json:"access_token"`
			RefreshToken string `json:"refresh_token"`
		}
		if json.Unmarshal(body, &resp) != nil || strings.TrimSpace(resp.AccessToken) == "" {
			return "", "", "unavailable"
		}
		return strings.TrimSpace(resp.AccessToken), strings.TrimSpace(resp.RefreshToken), "available"
	case http.StatusBadRequest, http.StatusUnauthorized, http.StatusForbidden:
		return "", "", "session_expired"
	case http.StatusTooManyRequests:
		return "", "", "rate_limited"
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

func (c FactoryClient) Limits(ctx context.Context, key, region string) ([]store.QuotaItem, string) {
	body, status := c.get(ctx, key, region, "/api/billing/limits")
	if status != "available" {
		return nil, status
	}
	type window struct {
		Used             *float64 `json:"usedPercent"`
		End              any      `json:"windowEnd"`
		SecondsRemaining *float64 `json:"secondsRemaining"`
		Unlimited        bool     `json:"unlimited"`
	}
	var data struct {
		Limits    map[string]map[string]*window `json:"limits"`
		HasLimits *bool                         `json:"usesTokenRateLimitsBilling"`
		Balance   *int64                        `json:"extraUsageBalanceCents"`
	}
	if json.Unmarshal(body, &data) != nil {
		return nil, "unavailable"
	}
	if data.HasLimits != nil && !*data.HasLimits {
		return nil, "no_limits"
	}
	now := c.now().UTC()
	var quotas []store.QuotaItem
	for _, poolSpec := range []struct {
		id      string
		aliases []string
	}{
		{id: "standard", aliases: []string{"standard"}},
		{id: "core", aliases: []string{"core", "droidCore"}},
	} {
		var poolMap map[string]*window
		for _, alias := range poolSpec.aliases {
			if m := data.Limits[alias]; len(m) > 0 {
				poolMap = m
				break
			}
		}
		if len(poolMap) == 0 {
			continue
		}
		for _, w := range []struct{ wire, display string }{{"fiveHour", "fiveHour"}, {"weekly", "sevenDay"}, {"monthly", "monthly"}} {
			v := poolMap[w.wire]
			if v == nil || (v.Used == nil && !v.Unlimited) {
				continue
			}
			q := store.QuotaItem{Kind: store.QuotaKindPercent, Pool: poolSpec.id, Window: w.display, Amount: 100, Unlimited: v.Unlimited}
			if !v.Unlimited {
				if *v.Used < 0 || *v.Used > 100 {
					continue
				}
				q.Amount = 100 - *v.Used
				resetISO := parseFlexibleTimeISO(v.End)
				if resetISO == "" && v.SecondsRemaining != nil && *v.SecondsRemaining > 0 && !math.IsNaN(*v.SecondsRemaining) && !math.IsInf(*v.SecondsRemaining, 0) {
					resetISO = now.Add(time.Duration(math.Round(*v.SecondsRemaining)) * time.Second).Format(time.RFC3339)
				}
				q.ResetAt = resetISO
			}
			quotas = append(quotas, q)
		}
	}
	if data.Balance != nil && *data.Balance >= 0 {
		quotas = append(quotas, store.QuotaItem{Kind: store.QuotaKindMoney, Currency: "USD", Amount: float64(*data.Balance) / 100})
	}
	if len(quotas) == 0 {
		return nil, "unavailable"
	}
	return quotas, "available"
}
