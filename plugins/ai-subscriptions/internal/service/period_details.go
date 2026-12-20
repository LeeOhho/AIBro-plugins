package service

import (
	"fmt"
	"math"
	"slices"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

func isRequestCounter(scope string) bool { return scope == "requests" || scope == "modelRequests" }
func legacyCounter(q store.QuotaItem) bool {
	return q.Kind == store.QuotaKindPercent && isRequestCounter(q.Scope)
}

// Both the rendering and the refresh decision use the same clock. A single
// expired window invalidates that window on screen and requests its account once.
type readingClock struct {
	now    time.Time
	maxAge time.Duration
}

func (c readingClock) current(stamp, reset string) bool {
	at := parseRFC3339OrZero(stamp)
	return !at.IsZero() && !at.After(c.now) && c.now.Sub(at) <= c.maxAge &&
		(reset == "" || parseRFC3339OrZero(reset).After(c.now))
}

// Ignore fields that cannot contribute a reading, even if their reset is old.
func quotaDeadline(q store.QuotaItem) (string, bool) {
	if legacyCounter(q) || math.IsNaN(q.Amount) || math.IsInf(q.Amount, 0) {
		return "", false
	}
	if q.Kind == store.QuotaKindPercent {
		if !validWindow(q.Window) {
			return "", false
		}
		if q.Unlimited {
			return "", true
		}
		if q.Amount < 0 || q.Amount > 100 {
			return "", false
		}
	}
	return q.ResetAt, true
}

func (c readingClock) due(quotas []store.QuotaItem, checked string, factory bool) bool {
	for _, q := range quotas {
		if factory && q.Kind != store.QuotaKindPercent {
			continue
		}
		if reset, ok := quotaDeadline(q); ok && !c.current(checked, reset) {
			return true
		}
	}
	return false
}

func validPercent(v *float64) bool { return v != nil && *v >= 0 && *v <= 100 }

// Display copies only. An expired reset belongs to the preceding window. A
// different credential's successful refresh cannot renew this observation.
func scopeCurrentReadings(st *store.State, now time.Time, opts Options) {
	maxAge := time.Duration(max(60, opts.RefreshIntervalSeconds)) * time.Second
	clock := readingClock{now, maxAge}
	filter := func(all []store.QuotaItem, stamp string) []store.QuotaItem {
		return slices.DeleteFunc(all, func(q store.QuotaItem) bool {
			reset, ok := quotaDeadline(q)
			return !ok || !clock.current(stamp, reset)
		})
	}
	c := &st.Codex
	check := func(v *float64, r string) *float64 {
		if !validPercent(v) || !clock.current(c.LastCheckedAt, r) {
			return nil
		}
		return v
	}
	c.FiveHourPercent = check(c.FiveHourPercent, c.FiveHourResetAt)
	c.SevenDayPercent = check(c.SevenDayPercent, c.SevenDayResetAt)
	c.MonthlyPercent = check(c.MonthlyPercent, c.MonthlyResetAt)
	for i := range st.LocalSubs {
		s := &st.LocalSubs[i]
		s.Quotas = filter(s.Quotas, s.LastCheckedAt)
	}
	for i := range st.Factory.Accounts {
		a := &st.Factory.Accounts[i]
		a.Quotas = slices.DeleteFunc(filter(a.Quotas, a.CheckedAt), func(q store.QuotaItem) bool { return q.Kind != store.QuotaKindPercent })
	}
	for i := range st.Providers {
		p := &st.Providers[i]
		for j := range p.Credentials {
			k := &p.Credentials[j]
			k.Quotas = filter(k.Quotas, k.LastCheckedAt)
		}
	}
}

func modelAllowance(scope string) bool {
	switch scope {
	case "sonnet", "opus", "fable":
		return true
	}
	return false
}

// If just one of several windows has a timestamp it must remain qualified.
// The menu uses the nearest known reset. The page has room for every one.
func periodCaptions(card *UIMetricItem, mini bool) {
	if len(card.Rings) < 2 {
		return
	}
	first := card.Rings[0].Detail
	if first != "" && !slices.ContainsFunc(card.Rings, func(r UIRingItem) bool { return r.Detail != first }) {
		card.Detail = first
	} else if !mini {
		card.Detail = ""
	}
}

func keyPoolLabel(agg ProviderAggregation, en bool) string {
	if agg.EnabledCount < 2 || len(agg.CombinedQuotas) == 0 {
		return ""
	}
	if agg.IsSharedQuota {
		return tr(en, "账号共享", "Shared account")
	}
	if len(extractNumericQuotas(agg.CombinedQuotas)) == 0 {
		return ""
	}
	return tr(en, "独立合计", "Independent total")
}

func expandedService(p store.ProviderRecord, scope string, en bool) map[string]any {
	detail := serviceDetail(p, en)
	info, models := providerModelInfo(p, en)
	if scope != "" {
		info += " · " + scope
	}
	if models != tr(en, "未指定模型", "No model selected") {
		info += " · " + models
	}
	address := detail["subtitle"].(string)
	if len(address) > 512 {
		address = hostDisplayName(address)
	}
	return map[string]any{"title": address, "subtitle": info, "action": detail["actions"].([]UIAction)[0]}
}

func removeLabel(count int, en bool) string {
	if count <= 1 {
		return tr(en, "移除服务", "Remove service")
	}
	return fmt.Sprintf(tr(en, "移除服务（%d 把 Key）", "Remove service (%d keys)"), count)
}

func (e *Engine) DismissPage(session string) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if session != "" && e.scanSession != nil && e.scanSession.perKey && e.scanSession.ID == session {
		e.clearScanSessionLocked()
		e.banner = nil
	}
}
