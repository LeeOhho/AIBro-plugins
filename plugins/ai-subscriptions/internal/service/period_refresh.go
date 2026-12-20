package service

import (
	"context"
	"slices"
	"sync"
	"time"

	"aibro.plugins/ai-subscriptions/internal/endpoint"
)

// A request can return several windows. Group by the actual read operation,
// never by a display name or by the percentage in one of those windows.
type quotaSource struct {
	kind, id, credentialID string
}

func (e *Engine) expiredSourcesLocked(now time.Time) []quotaSource {
	if !e.hostCapabilities["ui.metric.periodDetails"] {
		return nil
	}
	clock := readingClock{now, time.Duration(max(60, e.options.RefreshIntervalSeconds)) * time.Second}
	var sources []quotaSource
	c := e.state.Codex
	expired := func(v *float64, reset string) bool { return validPercent(v) && !clock.current(c.LastCheckedAt, reset) }
	if e.options.EnableCodex && c.Status == "available" &&
		(expired(c.FiveHourPercent, c.FiveHourResetAt) || expired(c.SevenDayPercent, c.SevenDayResetAt) || expired(c.MonthlyPercent, c.MonthlyResetAt)) {
		sources = append(sources, quotaSource{kind: "codex"})
	}
	if e.options.EnableLocalAutoDetect {
		for _, local := range e.state.LocalSubs {
			if local.ID != "" && local.Status == "available" && clock.due(local.Quotas, local.LastCheckedAt, false) {
				sources = append(sources, quotaSource{kind: "local", id: local.ID})
			}
		}
	}
	for _, account := range e.state.Factory.Accounts {
		if account.ID != "" && account.Status == "available" && clock.due(account.Quotas, account.CheckedAt, true) {
			sources = append(sources, quotaSource{kind: "factory", id: account.ID})
		}
	}
	for _, p := range e.state.Providers {
		for _, k := range p.Credentials {
			if !k.Enabled || k.ID == "" ||
				parseRFC3339OrZero(k.BackoffUntil).After(now) || !clock.due(k.Quotas, k.LastCheckedAt, false) {
				continue
			}
			if _, err := endpoint.Parse(p.BaseURL); err != nil {
				break
			}
			sources = append(sources, quotaSource{kind: "provider", id: p.ID, credentialID: k.ID})
		}
	}
	return sources
}

func (e *Engine) sourceBusyLocked(q quotaSource) bool {
	switch q.kind {
	case "codex":
		return e.codexBusy
	case "local":
		return e.localBusy
	case "factory":
		return e.busyFactory[q.id]
	case "provider":
		return e.busyCredIDs[q.credentialID] || e.credentialOrders[q.credentialID] != 0
	}
	return false
}

// A render can be followed by a menu invalidation and a second render.
// Reserve before launching work. Failed reads wait for the regular interval.
// The next clean read releases the reservation, even for a short new window.
func (e *Engine) claimExpired(onRender bool) []quotaSource {
	e.mu.Lock()
	defer e.mu.Unlock()
	now := e.now()
	if e.closed || !e.loadedFlag.Load() || (onRender && !e.startupChecked) ||
		e.refreshing || now.Before(e.pendingIntervalUntil) {
		return nil
	}
	sources := e.expiredSourcesLocked(now)
	if len(sources) == 0 {
		e.recheckAfter = nil
		return nil
	}
	next := make(map[quotaSource]time.Time, len(sources))
	var batch []quotaSource
	for _, source := range sources {
		if _, ok := next[source]; ok {
			continue
		}
		due := e.recheckAfter[source]
		if !now.Before(due) && !e.sourceBusyLocked(source) {
			batch = append(batch, source)
			due = now.Add(time.Duration(max(60, e.options.RefreshIntervalSeconds)) * time.Second)
		}
		next[source] = due
	}
	e.recheckAfter = next
	return batch
}

// RecheckExpiredReadings is called on a user-visible render. It cannot block
// rendering on I/O, register another timer, or advance LastFullRefreshAt.
func (e *Engine) RecheckExpiredReadings() {
	if batch := e.claimExpired(true); len(batch) > 0 {
		e.launchBackground(func(ctx context.Context) { e.recheckSources(ctx, batch) })
	}
}

func (e *Engine) refreshExpiredReadings(ctx context.Context) {
	e.recheckSources(ctx, e.claimExpired(false))
}

func (e *Engine) recheckSources(ctx context.Context, batch []quotaSource) {
	if len(batch) == 0 || ctx.Err() != nil {
		return
	}
	providers := make(map[string][]string)
	var wg sync.WaitGroup
	for _, source := range batch {
		switch source.kind {
		case "codex":
			wg.Go(func() { e.RefreshCodex(ctx) })
		case "local":
			wg.Go(func() { e.RefreshSingleLocalSub(ctx, source.id) })
		case "factory":
			wg.Go(func() { e.refreshFactoryAccount(ctx, source.id) })
		case "provider":
			providers[source.id] = append(providers[source.id], source.credentialID)
		}
	}
	for id, keys := range providers {
		wg.Go(func() { e.refreshProviderWithMode(ctx, id, true, keys...) })
	}
	wg.Wait()
	// There may be no intervening render between this response and the
	// next reset. Retain throttling only for readings which are still stale.
	e.mu.Lock()
	defer e.mu.Unlock()
	stale := e.expiredSourcesLocked(e.now())
	for _, source := range batch {
		if !slices.Contains(stale, source) {
			delete(e.recheckAfter, source)
		}
	}
}
