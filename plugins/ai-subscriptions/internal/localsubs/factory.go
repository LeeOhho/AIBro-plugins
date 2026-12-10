package localsubs

import (
	"context"
	"encoding/json"
	"net/http"
	"strings"

	"aibro.plugins/ai-subscriptions/internal/store"
)

// FactoryClient reads only the identity and quota endpoints. No response bodies or
// transport errors containing upstream text leave this client.
type FactoryClient struct {
	Client    *http.Client
	base, org string // fixed local scanner endpoint/organization, or a test fixture
}

func (c FactoryClient) get(ctx context.Context, key, region, path string) ([]byte, string) {
	base := c.base
	if base == "" {
		switch region {
		case "global":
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
	client := c.Client
	if client == nil {
		client = defaultNoCrossHostRedirectClient()
	}
	status, body, err := doJSONRequest(ctx, client, req)
	if err != nil {
		return nil, "unavailable"
	}
	switch status {
	case http.StatusOK:
		return body, "available"
	case http.StatusUnauthorized:
		return nil, "invalid_key"
	case http.StatusForbidden:
		return nil, "forbidden"
	case http.StatusTooManyRequests:
		return nil, "rate_limited"
	default:
		return nil, "unavailable"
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
		Used      *float64 `json:"usedPercent"`
		End       any      `json:"windowEnd"`
		Unlimited bool     `json:"unlimited"`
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
	var quotas []store.QuotaItem
	for _, pool := range []string{"standard", "core"} {
		for _, w := range []struct{ wire, display string }{{"fiveHour", "fiveHour"}, {"weekly", "sevenDay"}, {"monthly", "monthly"}} {
			v := data.Limits[pool][w.wire]
			if v == nil || (v.Used == nil && !v.Unlimited) {
				continue
			}
			q := store.QuotaItem{Kind: store.QuotaKindPercent, Pool: pool, Window: w.display, Amount: 100, Unlimited: v.Unlimited}
			if !v.Unlimited {
				if *v.Used < 0 || *v.Used > 100 {
					continue
				}
				q.Amount = 100 - *v.Used
				q.ResetAt = parseFlexibleTimeISO(v.End)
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
