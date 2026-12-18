package service

import (
	"fmt"
	"math"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/codex"
	"aibro.plugins/ai-subscriptions/internal/endpoint"
	"aibro.plugins/ai-subscriptions/internal/store"
)

type renderActivity struct {
	enabled          bool
	codexBusy        bool
	localBusy        bool
	busyCredIDs      map[string]bool
	busyFactory      map[string]bool
	bindingFactoryID string
}

func (e *Engine) snapshotActivityLocked() renderActivity {
	enabled := e.hostCapabilities["ui.activityState"]
	if !enabled {
		return renderActivity{bindingFactoryID: e.bindingFactoryID}
	}
	creds := make(map[string]bool, len(e.busyCredIDs))
	for id, busy := range e.busyCredIDs {
		if busy {
			creds[id] = true
		}
	}
	factory := make(map[string]bool, len(e.busyFactory))
	for id, busy := range e.busyFactory {
		if busy {
			factory[id] = true
		}
	}
	return renderActivity{
		enabled:          true,
		codexBusy:        e.codexBusy,
		localBusy:        e.localBusy,
		busyCredIDs:      creds,
		busyFactory:      factory,
		bindingFactoryID: e.bindingFactoryID,
	}
}

func (a renderActivity) codexState() string {
	if a.enabled && a.codexBusy {
		return ActivityRunning
	}
	return ""
}

func (a renderActivity) localState() string {
	if a.enabled && a.localBusy {
		return ActivityRunning
	}
	return ""
}

func (a renderActivity) factoryAccountState(accountID string) string {
	if !a.enabled || accountID == "" {
		return ""
	}
	if accountID == store.FactoryLocalID {
		if a.localBusy {
			return ActivityRunning
		}
		return ""
	}
	if a.busyFactory[accountID] || a.bindingFactoryID == accountID {
		return ActivityRunning
	}
	return ""
}

func (a renderActivity) providerState(p store.ProviderRecord) string {
	if !a.enabled {
		return ""
	}
	for _, c := range p.Credentials {
		if a.busyCredIDs[c.ID] {
			return ActivityRunning
		}
	}
	return ""
}

func (a renderActivity) credentialState(c store.CredentialRecord) string {
	if !a.enabled {
		return ""
	}
	if a.busyCredIDs[c.ID] {
		return ActivityRunning
	}
	if c.InvocationState == "verified" {
		return ActivityDone
	}
	return ""
}

type cachedEndpointPolicy struct {
	blocked bool
	policy  endpoint.Error
}

func (e *Engine) endpointPolicyForURL(baseURL string) (endpoint.Error, bool) {
	if cached, ok := e.endpointPolicyCache.Load(baseURL); ok {
		cp := cached.(cachedEndpointPolicy)
		return cp.policy, cp.blocked
	}
	_, err := endpoint.Parse(baseURL)
	policy, blocked := err.(endpoint.Error)
	e.endpointPolicyCache.Store(baseURL, cachedEndpointPolicy{blocked: blocked, policy: policy})
	return policy, blocked
}

// Hide obsolete readings for legacy local relays without deleting the user's
// stored data. The service remains in the directory for editing or deletion.
func (e *Engine) displayStateLocked() store.State {
	return e.applyEndpointDisplayMask(cloneState(e.state), isEnglishLocale(e.locale))
}

func (e *Engine) displayStateSummaryLocked() store.State {
	return e.applyEndpointDisplayMask(cloneStateSummary(e.state), isEnglishLocale(e.locale))
}

func (e *Engine) applyEndpointDisplayMask(st store.State, en bool) store.State {
	for i := range st.Providers {
		p := &st.Providers[i]
		urlPolicy, urlBlocked := e.endpointPolicyForURL(p.BaseURL)
		for j := range p.Credentials {
			c := &p.Credentials[j]
			policy := urlPolicy
			blocked := urlBlocked
			if !blocked {
				if c.ConnectionErrorCode != string(endpoint.Local) && c.ConnectionError != endpoint.Local.Message(false) {
					continue
				}
				policy = endpoint.Local // A remote hostname resolved to loopback on the last probe.
			}
			c.ConnectionState = "failed"
			c.ConnectionErrorCode = string(policy)
			c.ConnectionError = policy.Message(en)
			c.Quotas, c.Models, c.History, c.BalanceHistory = nil, nil, nil, nil
			c.LastBalance, c.LastBalanceAt = nil, ""
			c.QuotaError = c.ConnectionError
			c.QuotaUnsupported, c.QuotaNotEntitled = false, false
			c.InvocationState, c.InvocationDetail = "", ""
		}
	}
	return st
}

// MARK: - Declarative Main Page (`page.render`) — 100% Pure Card Components (Zero Hero, Zero Lists)

func (e *Engine) RenderPage() PageDocument {
	if e.refreshFactoryLocalActive(false) {
		e.pushMenuBarIfChanged()
		e.pushBadgeIfChanged()
		e.invalidateUI("popover", false)
	}
	e.mu.RLock()
	st := e.displayStateLocked()
	opts := e.options
	caps := e.snapshotCapabilitiesLocked()
	activity := e.snapshotActivityLocked()
	en := isEnglishLocale(e.locale)
	var bannerCopy *statusBanner
	if e.banner != nil {
		b := *e.banner
		if en {
			if b.TitleEn != "" {
				b.Title = b.TitleEn
			}
			if b.MessageEn != "" {
				b.Message = b.MessageEn
			}
		}
		bannerCopy = &b
	}
	isRefreshing := e.refreshing || e.codexBusy || e.localBusy || len(e.busyCredIDs) > 0 || len(e.busyFactory) > 0
	lastUpdated := e.lastUpdated
	var editCopy *editTarget
	if e.editingTarget != nil {
		et := *e.editingTarget
		editCopy = &et
	}
	switchNote := e.factorySwitchNote
	if en && e.factorySwitchNoteEn != "" {
		switchNote = e.factorySwitchNoteEn
	}
	if e.hostCapabilities["ui.metric.selection"] {
		selected := e.expandedService
		e.mu.RUnlock()
		return simpleServices(st, opts, activity, selected, bannerCopy, false, en, e.now())
	}
	directory := e.showDirectory
	scanCopy := cloneScanSessionForRender(e.scanSession)
	e.mu.RUnlock()

	hints := e.computeKeychainImportHints(st, opts)

	if scanCopy != nil {
		return renderScanResultsPage(scanCopy, bannerCopy, activity.enabled, en)
	}
	if editCopy != nil {
		if editDoc, ok := renderSubscriptionEditPage(st, opts, *editCopy, caps, activity, hints, bannerCopy, switchNote, lastUpdated, en); ok {
			return editDoc
		}
	}

	blocks := make([]UIBlock, 0, 10)

	if bannerCopy != nil {
		blocks = append(blocks, UIBlock{
			Type:    "callout",
			ID:      "status-banner",
			Title:   bannerCopy.Title,
			Message: bannerCopy.Message,
			Tone:    bannerCopy.Tone,
			Action: &UIAction{
				ID:    "banner.dismiss",
				Title: tr(en, "知道了", "Dismiss"),
				Style: "quiet",
			},
		})
	}

	if caps.instrument {
		if doc, ok := subscriptionInstruments(st, opts, caps, activity, hints, nil, directory, isRefreshing, lastUpdated, false, false, en); ok {
			doc.Blocks = append(blocks, doc.Blocks...)
			return doc
		}
	}
	// 1. Primary Bento Small-Card Grid (auto-detected local subscriptions that have readable quota + merged API cards)
	topCards, periodGroups := buildSubscriptionCards(st, opts, caps, activity, false, en)

	activeFilter := ""
	filteredCards := topCards
	if len(topCards) >= mainPageFilterMinSubscriptions {
		activeFilter = normalizePageFilter(st.PageFilter)
		attnCount := 0
		for _, c := range topCards {
			if cardNeedsAttention(c) {
				attnCount++
			}
		}
		blocks = append(blocks, buildMainPageFilterRail(activeFilter, attnCount, en))
		filteredCards = filterMetricCards(topCards, activeFilter)
	}

	if len(filteredCards) > 0 {
		blocks = append(blocks, buildPageSubscriptionBlocks(filteredCards, st.Focus, caps, en)...)
	} else if activeFilter != "" && len(topCards) > 0 {
		blocks = append(blocks, UIBlock{
			Type:        "empty",
			ID:          "filter-empty",
			SystemImage: "line.3.horizontal.decrease.circle",
			Title:       tr(en, "当前筛选下暂无订阅", "No matching subscriptions"),
			Message:     tr(en, "可切换至「全部」查看全部已接入订阅。", "Switch back to All to see every subscription."),
			Action: &UIAction{
				ID:      "view.setFilter",
				Title:   tr(en, "查看全部", "Show All"),
				Style:   "secondary",
				Payload: map[string]any{"filter": ""},
			},
		})
	}

	// 2. Multi-Period Small-Card Grids (when host does not support ui.rings)
	blocks = append(blocks, periodGroups...)

	// 3. Per-Subscription Directory (click "编辑" on any subscription to open its dedicated Edit Page)
	if dirRows := buildSubscriptionDirectoryRows(st, opts, activity, en); len(dirRows) > 0 {
		blocks = append(blocks, UIBlock{
			Type:   "list",
			ID:     "subscriptions-directory",
			Title:  tr(en, "订阅列表", "Subscriptions"),
			Layout: "compact",
			Rows:   dirRows,
		})
	}

	// 4. Empty onboarding card when user has neither detected local subscriptions nor custom API services
	isEmpty := len(topCards) == 0 && len(periodGroups) == 0 && len(st.Providers) == 0
	if isEmpty {
		blocks = append(blocks,
			UIBlock{
				Type:        "empty",
				ID:          "api-empty",
				SystemImage: "key.horizontal",
				Title:       tr(en, "尚未接入额度", "No Quotas Yet"),
				Message:     tr(en, "可一键扫描本机 AI 工具已配置的 API，或手动添加自定义 API。", "Scan APIs already configured in your local AI tools, or add one manually."),
				Action:      scanLocalAPIsAction(tr(en, "扫描本机 API", "Scan Local APIs"), "primary", en),
			},
			UIBlock{
				Type: "actions",
				ID:   "api-empty-actions",
				Items: []UIAction{
					*addProviderAction(tr(en, "手动添加 API", "Add API Manually"), "secondary", en),
					factoryAddAction(en, "secondary"),
				},
			},
		)
	}

	// Header Actions (strictly <= 2 actions, <= 1 primary button)
	var headerActions []UIAction
	if !isEmpty {
		headerActions = append(headerActions,
			*addProviderAction(tr(en, "添加服务", "Add"), "primary", en),
			*scanLocalAPIsAction(tr(en, "扫描本机 API", "Scan Local"), "secondary", en),
		)
	}

	refreshedISO := ""
	if !lastUpdated.IsZero() {
		refreshedISO = lastUpdated.UTC().Format(time.RFC3339)
	}

	return PageDocument{
		Title:         pluginTitle(en),
		Subtitle:      buildPageSubtitle(st, opts, isRefreshing, en),
		HeaderActions: headerActions,
		Blocks:        blocks,
		RefreshedAt:   refreshedISO,
	}
}

func buildSubscriptionCards(
	st store.State,
	opts Options,
	caps renderCapabilities,
	activity renderActivity,
	compact bool,
	en bool,
) ([]UIMetricItem, []UIBlock) {
	metricCards := make([]UIMetricItem, 0, 8)
	barCards := make([]UIBlock, 0, 4)

	if opts.EnableCodex {
		codexCards := buildCodexSmallCards(st, caps, compact, en)
		if state := activity.codexState(); state != "" {
			for i := range codexCards {
				codexCards[i].State = state
			}
		}
		metricCards = append(metricCards, codexCards...)
	}
	factoryView := resolveFactoryView(st, opts, en)
	for _, ls := range visibleLocalSubscriptions(st, opts, en) {
		if ls.ID == store.FactoryLocalID {
			card := factorySummaryWithMode(ls, caps.rings, compact, factoryView.FollowingActive, factoryView.ManualOverride, en)
			if st.Focus.Kind == "local" && st.Focus.LocalID == ls.ID {
				card.Badge, card.BadgeTone = tr(en, "盯盘", "Pinned"), "accent"
				marker := ""
				if factoryView.FollowingActive {
					marker = tr(en, "使用中", "Active")
				} else if factoryView.ManualOverride {
					marker = tr(en, "手动", "Manual")
				}
				if marker != "" && !strings.Contains(card.Detail, marker) {
					detail := strings.Replace(card.Detail, "Droid Core ", "Core ", 1)
					if detail != "" {
						card.Detail = marker + " · " + detail
					} else {
						card.Detail = marker
					}
				}
			}
			decorateRingCardVisual(&card, caps)
			card.State = activity.factoryAccountState(factoryView.Selected.ID)
			metricCards = append(metricCards, card)
			continue
		}
		mItems, barBlock := buildLocalSubCardRepresentation(ls, st.Focus, caps, compact, en)
		if state := activity.localState(); state != "" {
			for i := range mItems {
				mItems[i].State = state
			}
		}
		metricCards = append(metricCards, mItems...)
		if barBlock != nil {
			barCards = append(barCards, *barBlock)
		}
	}

	for _, p := range st.Providers {
		mItems, barBlock := buildProviderCardRepresentation(p, st.Focus, caps, compact, en)
		if state := activity.providerState(p); state != "" {
			for i := range mItems {
				mItems[i].State = state
			}
		}
		metricCards = append(metricCards, mItems...)
		if barBlock != nil {
			barCards = append(barCards, *barBlock)
		}
	}

	return metricCards, barCards
}

func quotaSegmentsVisual(caps renderCapabilities) *UIVisual {
	if !caps.visual {
		return nil
	}
	if caps.chartStyles {
		return &UIVisual{
			Form:     "segments",
			Segments: "auto",
		}
	}
	return &UIVisual{
		Form:     "segments",
		Segments: 16,
	}
}

func explicitQuotaUnit(numeric []store.QuotaItem, supportsVisual bool, en bool) string {
	if !supportsVisual || len(numeric) != 1 {
		return ""
	}
	q := numeric[0]
	switch q.Kind {
	case store.QuotaKindPoints:
		return tr(en, "积分", "pts")
	case store.QuotaKindQuantity:
		u := strings.TrimSpace(q.Unit)
		if u != "" && len([]rune(u)) <= 12 {
			return u
		}
	}
	return ""
}

func isCodexVisible(cx store.CodexSnapshot) bool {
	return cx.Status == "available" &&
		!codex.IsFreePlan(cx.PlanType) &&
		(cx.FiveHourPercent != nil || cx.SevenDayPercent != nil)
}

func isLocalSubVisible(ls store.LocalSubSnapshot) bool {
	return ls.Status == "available" && len(ls.Quotas) > 0
}

func buildCodexSmallCards(st store.State, caps renderCapabilities, compact bool, en bool) []UIMetricItem {
	cx := st.Codex
	if !isCodexVisible(cx) {
		return nil
	}
	isFocused := st.Focus.Kind == "codex"

	codexTitle := codexDisplayName(cx.PlanType)
	codexQuotas := codexQuotaItems(cx)
	if caps.rings && len(codexQuotas) > 0 {
		primaryFrac := codexPrimaryFraction(cx)
		primaryVal := "—"
		if cx.SevenDayPercent != nil {
			primaryVal = formatPercent(*cx.SevenDayPercent)
		} else if cx.FiveHourPercent != nil {
			primaryVal = formatPercent(*cx.FiveHourPercent)
		}
		var detailParts []string
		if r := formatResetClockLocalized(cx.SevenDayResetAt, en); r != "" {
			detailParts = append(detailParts, r)
		} else if r := formatResetClockLocalized(cx.FiveHourResetAt, en); r != "" {
			detailParts = append(detailParts, r)
		}
		// Keep Bento card footer strictly single-line (<= 16 chars): prefer reset clock;
		// only fall back to masked email when no reset timestamp is available (email stays
		// visible in the subscription directory and edit page).
		if len(detailParts) == 0 && cx.MaskedEmail != "" {
			detailParts = append(detailParts, cx.MaskedEmail)
		}
		badge, badgeTone := codexCardBadge(isFocused, primaryFrac, en)
		item := UIMetricItem{
			ID:        "card-codex-rings",
			Label:     codexTitle,
			Value:     primaryVal,
			Detail:    strings.Join(detailParts, " · "),
			Tone:      uiToneForFraction(primaryFrac),
			Symbol:    "chevron.left.forwardslash.chevron.right",
			Badge:     badge,
			BadgeTone: badgeTone,
			Rings:     buildRingsForQuotasLocalized("codex", codexQuotas, en),
		}
		decorateRingCardVisual(&item, caps)
		return []UIMetricItem{item}
	}

	var out []UIMetricItem
	if cx.FiveHourPercent != nil {
		f := floatPtr(*cx.FiveHourPercent / 100.0)
		detail := emptyFallback(formatResetClockLocalized(cx.FiveHourResetAt, en), emptyFallback(cx.MaskedEmail, tr(en, "5 小时窗口", "5h window")))
		item := UIMetricItem{
			ID:       "card-codex-5h",
			Label:    codexTitle + " · 5H",
			Value:    formatPercent(*cx.FiveHourPercent),
			Detail:   detail,
			Progress: f,
			Visual:   quotaSegmentsVisual(caps),
			Tone:     uiToneForFraction(f),
			Symbol:   "chevron.left.forwardslash.chevron.right",
		}
		if hasSparklineVariation(cx.HistoryFiveHour) {
			item.Sparkline = cx.HistoryFiveHour
			item.Visual = nil
		}
		out = append(out, item)
	}
	if cx.SevenDayPercent != nil {
		f := floatPtr(*cx.SevenDayPercent / 100.0)
		var detailParts []string
		if !compact && cx.MaskedEmail != "" {
			detailParts = append(detailParts, cx.MaskedEmail)
		}
		if r := formatResetClockLocalized(cx.SevenDayResetAt, en); r != "" {
			detailParts = append(detailParts, r)
		}
		if len(detailParts) == 0 {
			detailParts = append(detailParts, tr(en, "7 天窗口", "7d window"))
		}
		badge, badgeTone := codexCardBadge(isFocused, f, en)
		item := UIMetricItem{
			ID:        "card-codex-7d",
			Label:     codexTitle + tr(en, " · 周", " · 7D"),
			Value:     formatPercent(*cx.SevenDayPercent),
			Detail:    strings.Join(detailParts, " · "),
			Progress:  f,
			Visual:    quotaSegmentsVisual(caps),
			Tone:      uiToneForFraction(f),
			Symbol:    "chevron.left.forwardslash.chevron.right",
			Badge:     badge,
			BadgeTone: badgeTone,
		}
		if hasSparklineVariation(cx.HistorySevenDay) {
			item.Sparkline = cx.HistorySevenDay
			item.Visual = nil
		}
		out = append(out, item)
	}
	if len(out) == 0 {
		out = append(out, UIMetricItem{
			ID:        "card-codex-empty",
			Label:     codexTitle,
			Value:     tr(en, "已连接", "Connected"),
			Detail:    emptyFallback(cx.MaskedEmail, tr(en, "暂无周期读数", "No quota data")),
			Tone:      "neutral",
			Symbol:    "chevron.left.forwardslash.chevron.right",
			Badge:     codexFocusBadge(isFocused, en),
			BadgeTone: "accent",
		})
	}
	return out
}

func codexDisplayName(planType string) string {
	if plan := codex.FormatPlanLabel(planType); plan != "" {
		return "Codex " + plan
	}
	return "Codex"
}

func codexFocusBadge(isFocused bool, en bool) string {
	if isFocused {
		return tr(en, "盯盘", "Pinned")
	}
	return ""
}

func codexCardBadge(isFocused bool, frac *float64, en bool) (string, string) {
	if isFocused {
		return tr(en, "盯盘", "Pinned"), "accent"
	}
	if frac != nil && *frac < 0.15 {
		return tr(en, "告急", "Critical"), "critical"
	}
	if frac != nil && *frac < 0.40 {
		return tr(en, "偏低", "Low"), "warning"
	}
	return "", ""
}

func hasSparklineVariation(vals []float64) bool {
	if len(vals) < 2 {
		return false
	}
	minV, maxV := vals[0], vals[0]
	for _, v := range vals[1:] {
		if v < minV {
			minV = v
		}
		if v > maxV {
			maxV = v
		}
	}
	return maxV-minV >= 0.005
}

func buildLocalSubCardRepresentation(
	ls store.LocalSubSnapshot,
	focus store.FocusTarget,
	caps renderCapabilities,
	compact bool,
	en bool,
) ([]UIMetricItem, *UIBlock) {
	if !isLocalSubVisible(ls) {
		return nil, nil
	}
	isFocused := focus.Kind == "local" && focus.LocalID == ls.ID
	periodic := extractPeriodicQuotas(ls.Quotas)
	numeric := extractNumericQuotas(ls.Quotas)
	frac := fractionFromQuota(ls.Quotas)

	// Stay quiet on healthy cards (no redundant green "正常" pill); highlight only pinned/warning/plan.
	badge := ""
	badgeTone := ""
	if isFocused {
		badge = tr(en, "盯盘", "Pinned")
		badgeTone = "accent"
	} else if frac != nil && *frac < 0.15 {
		badge = tr(en, "告急", "Critical")
		badgeTone = "critical"
	} else if frac != nil && *frac < 0.40 {
		badge = tr(en, "偏低", "Low")
		badgeTone = "warning"
	} else if p := strings.TrimSpace(ls.Plan); p != "" && len([]rune(p)) <= 8 {
		badge = p
		badgeTone = "neutral"
	}

	var detailParts []string
	if r := firstPeriodicResetClockLocalized(ls.Quotas, en); r != "" {
		detailParts = append(detailParts, r)
	}
	if !compact {
		if t := formatShortClock(ls.LastCheckedAt); t != "" {
			detailParts = append(detailParts, t)
		}
	}
	detail := strings.Join(detailParts, " · ")

	sym := ls.Symbol
	if sym == "" {
		sym = "gauge.with.dots.needle.67percent"
	}

	if len(periodic) >= 2 {
		if caps.rings {
			val := formatPercent(mostConstrainedPercent(periodic))
			if len(numeric) > 0 {
				val = formatQuotaListLocalized(numeric, en)
			}
			item := UIMetricItem{
				ID:        "card-local-" + ls.ID,
				Label:     ls.Name,
				Value:     val,
				Unit:      explicitQuotaUnit(numeric, caps.visual, en),
				Detail:    detail,
				Tone:      uiToneForFraction(frac),
				Symbol:    sym,
				Badge:     badge,
				BadgeTone: badgeTone,
				Rings:     buildRingsForQuotasLocalized("local-"+ls.ID, periodic, en),
			}
			decorateRingCardVisual(&item, caps)
			return []UIMetricItem{item}, nil
		}
		if compact {
			val := formatPercent(mostConstrainedPercent(periodic))
			if len(numeric) > 0 {
				val = formatQuotaListLocalized(numeric, en)
			}
			var wParts []string
			for _, q := range periodic {
				wParts = append(wParts, fmt.Sprintf("%s %s", windowShortLabelLocalized(q.Window, en), formatPercent(q.Amount)))
			}
			return []UIMetricItem{{
				ID:        "card-local-" + ls.ID,
				Label:     ls.Name,
				Value:     val,
				Unit:      explicitQuotaUnit(numeric, caps.visual, en),
				Detail:    strings.Join(wParts, " · "),
				Progress:  frac,
				Visual:    quotaSegmentsVisual(caps),
				Tone:      uiToneForFraction(frac),
				Symbol:    sym,
				Badge:     badge,
				BadgeTone: badgeTone,
			}}, nil
		}
		periodCards := make([]UIMetricItem, 0, len(periodic))
		for idx, q := range periodic {
			f := clampUnitFraction(q.Amount / 100.0)
			fCopy := f
			wDetail := formatResetClockLocalized(q.ResetAt, en)
			cBadge, cBadgeTone := "", ""
			if idx == 0 {
				cBadge, cBadgeTone = badge, badgeTone
			}
			periodCards = append(periodCards, UIMetricItem{
				ID:        fmt.Sprintf("lcard-%s-%s", ls.ID, emptyWindowID(q.Window)),
				Label:     fmt.Sprintf("%s · %s", ls.Name, windowShortLabelLocalized(q.Window, en)),
				Value:     formatPercent(q.Amount),
				Detail:    wDetail,
				Progress:  &fCopy,
				Visual:    quotaSegmentsVisual(caps),
				Tone:      uiToneForFraction(&fCopy),
				Symbol:    sym,
				Badge:     cBadge,
				BadgeTone: cBadgeTone,
			})
		}
		periodBlock := &UIBlock{
			Type:  "metrics",
			ID:    "card-local-periods-" + ls.ID,
			Title: ls.Name,
			Style: "bento",
			Items: periodCards,
		}
		if len(numeric) > 0 {
			return []UIMetricItem{{
				ID:        "card-local-num-" + ls.ID,
				Label:     ls.Name,
				Value:     formatQuotaListLocalized(numeric, en),
				Unit:      explicitQuotaUnit(numeric, caps.visual, en),
				Detail:    detail,
				Tone:      "neutral",
				Symbol:    providerNumericSymbol(numeric),
				Badge:     badge,
				BadgeTone: badgeTone,
			}}, periodBlock
		}
		return nil, periodBlock
	}

	if len(periodic) == 1 {
		q := periodic[0]
		f := clampUnitFraction(q.Amount / 100.0)
		fCopy := f
		val := formatPercent(q.Amount)
		if len(numeric) > 0 {
			val = formatQuotaListLocalized(numeric, en)
		}
		item := UIMetricItem{
			ID:        "card-local-" + ls.ID,
			Label:     ls.Name,
			Value:     val,
			Unit:      explicitQuotaUnit(numeric, caps.visual, en),
			Detail:    detail,
			Tone:      uiToneForFraction(&fCopy),
			Symbol:    sym,
			Badge:     badge,
			BadgeTone: badgeTone,
		}
		if caps.rings {
			item.Rings = buildRingsForQuotasLocalized("local-"+ls.ID, periodic, en)
			decorateRingCardVisual(&item, caps)
		} else {
			item.Progress = &fCopy
			item.Visual = quotaSegmentsVisual(caps)
		}
		return []UIMetricItem{item}, nil
	}

	return []UIMetricItem{{
		ID:        "card-local-" + ls.ID,
		Label:     ls.Name,
		Value:     formatQuotaListLocalized(numeric, en),
		Unit:      explicitQuotaUnit(numeric, caps.visual, en),
		Detail:    detail,
		Tone:      "neutral",
		Symbol:    sym,
		Badge:     badge,
		BadgeTone: badgeTone,
	}}, nil
}

func clampUnitFraction(v float64) float64 {
	if v < 0 {
		return 0
	}
	if v > 1 {
		return 1
	}
	return v
}

func codexQuotaItems(cx store.CodexSnapshot) []store.QuotaItem {
	var out []store.QuotaItem
	if cx.FiveHourPercent != nil {
		out = append(out, store.QuotaItem{
			Kind:    store.QuotaKindPercent,
			Window:  "fiveHour",
			Amount:  *cx.FiveHourPercent,
			ResetAt: cx.FiveHourResetAt,
		})
	}
	if cx.SevenDayPercent != nil {
		out = append(out, store.QuotaItem{
			Kind:    store.QuotaKindPercent,
			Window:  "sevenDay",
			Amount:  *cx.SevenDayPercent,
			ResetAt: cx.SevenDayResetAt,
		})
	}
	return out
}

// buildProviderCardRepresentation maps one API URL cleanly to pure card component(s):
// - Money / points / quantity -> pure numeric small metric card (Progress: nil, ZERO bars!)
// - Single periodic window -> single compact metric card (e.g. "76%" + thin fill)
// - Multi-period windows (5H / 日 / 周 / 月):
//   - When host supports ui.rings -> single Bento small card with multiple rings inside!
//   - On v1.2.2–v1.2.4 host -> compact vertical bar-matrix card (`type: "bars"`) so every window is crisp and never truncated!
func buildProviderCardRepresentation(
	p store.ProviderRecord,
	focus store.FocusTarget,
	caps renderCapabilities,
	compact bool,
	en bool,
) ([]UIMetricItem, *UIBlock) {
	agg := AggregateProviderLocalized(p, en)
	isFocused := isProviderFocused(focus, p.ID)

	badge, badgeTone := providerCardBadge(p, agg, isFocused, en)
	detail := buildProviderCardDetail(p, agg, compact, badge, en)
	periodic := extractPeriodicQuotas(agg.CombinedQuotas)
	numeric := extractNumericQuotas(agg.CombinedQuotas)

	// Case 1: Multi-period windows
	if len(periodic) >= 2 {
		if caps.rings {
			val := formatPercent(mostConstrainedPercent(periodic))
			if len(numeric) > 0 {
				val = formatQuotaListLocalized(numeric, en)
			}
			tone := uiToneForFraction(agg.Fraction)
			if agg.HasAttention && tone != "critical" {
				tone = "warning"
			}
			item := UIMetricItem{
				ID:        "card-provider-" + p.ID,
				Label:     p.Name,
				Value:     val,
				Unit:      explicitQuotaUnit(numeric, caps.visual, en),
				Detail:    detail,
				Tone:      tone,
				Symbol:    "gauge.with.dots.needle.67percent",
				Badge:     badge,
				BadgeTone: badgeTone,
				Rings:     buildRingsForQuotasLocalized("p-"+p.ID, periodic, en),
			}
			decorateRingCardVisual(&item, caps)
			return []UIMetricItem{item}, nil
		}

		if compact {
			val := formatPercent(mostConstrainedPercent(periodic))
			if len(numeric) > 0 {
				val = formatQuotaListLocalized(numeric, en)
			}
			var wParts []string
			for _, q := range periodic {
				wParts = append(wParts, fmt.Sprintf("%s %s", windowShortLabelLocalized(q.Window, en), formatPercent(q.Amount)))
			}
			tone := uiToneForFraction(agg.Fraction)
			if agg.HasAttention && tone != "critical" {
				tone = "warning"
			}
			return []UIMetricItem{{
				ID:        "card-provider-" + p.ID,
				Label:     p.Name,
				Value:     val,
				Unit:      explicitQuotaUnit(numeric, caps.visual, en),
				Detail:    strings.Join(wParts, " · "),
				Progress:  agg.Fraction,
				Visual:    quotaSegmentsVisual(caps),
				Tone:      tone,
				Symbol:    "gauge.with.dots.needle.67percent",
				Badge:     badge,
				BadgeTone: badgeTone,
			}}, nil
		}

		periodCards := make([]UIMetricItem, 0, len(periodic))
		for idx, q := range periodic {
			frac := math.Max(0, math.Min(1, q.Amount/100.0))
			fCopy := frac
			wDetail := periodWindowDescription(q.Window, en)
			if r := formatResetClockLocalized(q.ResetAt, en); r != "" {
				wDetail = r
			} else if idx == len(periodic)-1 && detail != "" {
				wDetail = detail
			}
			cardBadge, cardBadgeTone := "", ""
			if idx == 0 {
				cardBadge, cardBadgeTone = badge, badgeTone
			}
			periodCards = append(periodCards, UIMetricItem{
				ID:        fmt.Sprintf("pcard-%s-%s", p.ID, emptyWindowID(q.Window)),
				Label:     fmt.Sprintf("%s · %s", p.Name, windowShortLabelLocalized(q.Window, en)),
				Value:     formatPercent(q.Amount),
				Detail:    wDetail,
				Progress:  &fCopy,
				Visual:    quotaSegmentsVisual(caps),
				Tone:      uiToneForFraction(&fCopy),
				Symbol:    "gauge.with.dots.needle.67percent",
				Badge:     cardBadge,
				BadgeTone: cardBadgeTone,
			})
		}
		periodBlock := &UIBlock{
			Type:  "metrics",
			ID:    "card-periods-" + p.ID,
			Title: p.Name,
			Style: "bento",
			Items: periodCards,
		}
		if len(numeric) > 0 {
			return []UIMetricItem{{
				ID:        "card-provider-money-" + p.ID,
				Label:     p.Name,
				Value:     formatQuotaListLocalized(numeric, en),
				Unit:      explicitQuotaUnit(numeric, caps.visual, en),
				Detail:    detail,
				Tone:      "neutral",
				Symbol:    providerNumericSymbol(numeric),
				Badge:     badge,
				BadgeTone: badgeTone,
			}}, periodBlock
		}
		return nil, periodBlock
	}

	// Case 2: Single periodic window
	if len(periodic) == 1 && len(numeric) == 0 {
		q := periodic[0]
		f := floatPtr(q.Amount / 100.0)
		tone := uiToneForFraction(f)
		if agg.HasAttention && tone != "critical" {
			tone = "warning"
		}
		item := UIMetricItem{
			ID:        "card-provider-" + p.ID,
			Label:     fmt.Sprintf("%s · %s", p.Name, windowShortLabelLocalized(q.Window, en)),
			Value:     formatPercent(q.Amount),
			Detail:    detail,
			Tone:      tone,
			Symbol:    "gauge.with.dots.needle.67percent",
			Badge:     badge,
			BadgeTone: badgeTone,
		}
		if caps.rings {
			item.Rings = buildRingsForQuotasLocalized("p-"+p.ID, periodic, en)
			decorateRingCardVisual(&item, caps)
		} else {
			item.Progress = f
			item.Visual = quotaSegmentsVisual(caps)
		}
		return []UIMetricItem{item}, nil
	}

	// Case 3: Monetary / points / quantity / status -> clean neutral numeric Bento card.
	// Enforce host v2.8.1 Principle 1: providers with no readable quota and no active failure/probe
	// (e.g., "不支持查额", "未开通", "已停用", "未添加 Key") stay in the bottom directory list rather
	// than occupying a prime Bento KPI slot with long descriptive text.
	// Note: keep partial-read / mixed-unit providers (agg.ReadableCount > 0) visible in Bento!
	if len(numeric) == 0 && agg.ReadableCount == 0 && !agg.HasAttention {
		hasPendingProbe := false
		for _, c := range p.Credentials {
			if c.Enabled && c.ConnectionState == "untested" {
				hasPendingProbe = true
				break
			}
		}
		if !hasPendingProbe {
			return nil, nil
		}
	}
	tone := "neutral"
	val := emptyFallback(agg.Summary, "—")
	if len(numeric) == 0 && agg.ReadableCount == 0 && agg.HasAttention {
		val = "—"
	}
	if agg.HasAttention {
		tone = "warning"
	}
	// Avoid duplicating "已停用" / "Disabled" in both Value and Badge
	if badge == val {
		badge = ""
		badgeTone = ""
	}
	return []UIMetricItem{{
		ID:        "card-provider-" + p.ID,
		Label:     p.Name,
		Value:     val,
		Unit:      explicitQuotaUnit(numeric, caps.visual, en),
		Detail:    detail,
		Tone:      tone,
		Symbol:    providerNumericSymbol(numeric),
		Badge:     badge,
		BadgeTone: badgeTone,
	}}, nil
}

func periodWindowDescription(w string, en bool) string {
	switch w {
	case "fiveHour":
		return tr(en, "5 小时额度", "5h quota")
	case "daily":
		return tr(en, "每日额度", "Daily quota")
	case "sevenDay":
		return tr(en, "7 天额度", "7d quota")
	case "monthly":
		return tr(en, "月度额度", "Monthly quota")
	default:
		return tr(en, "周期额度", "Window quota")
	}
}

func providerNumericSymbol(numeric []store.QuotaItem) string {
	for _, q := range numeric {
		switch q.Kind {
		case store.QuotaKindMoney:
			return "creditcard"
		case store.QuotaKindPoints:
			return "sparkles"
		}
	}
	return "key.horizontal"
}

func providerCardBadge(p store.ProviderRecord, agg ProviderAggregation, isFocused bool, en bool) (string, string) {
	if isFocused {
		return tr(en, "盯盘", "Pinned"), "accent"
	}
	if len(p.Credentials) >= 2 {
		if agg.EnabledCount == 0 {
			return tr(en, "已停用", "Disabled"), "neutral"
		}
		if agg.Fraction != nil && *agg.Fraction < 0.15 {
			return tr(en, "告急", "Critical"), "critical"
		}
		if agg.Fraction != nil && *agg.Fraction < 0.40 {
			return tr(en, "偏低", "Low"), "warning"
		}
		if agg.HasAttention {
			return tr(en, "需关注", "Attention"), "warning"
		}
		if agg.IsSharedQuota {
			return tr(en, "共享额度", "Shared"), "neutral"
		}
		return tr(en, fmt.Sprintf("%d 把 Key", len(p.Credentials)), fmt.Sprintf("%d keys", len(p.Credentials))), "neutral"
	}
	if len(p.Credentials) == 1 {
		c := p.Credentials[0]
		if !c.Enabled {
			return tr(en, "已停用", "Disabled"), "neutral"
		}
		if c.ConnectionState == "failed" || c.QuotaError != "" {
			return tr(en, "异常", "Issue"), "warning"
		}
		if agg.Fraction != nil && *agg.Fraction < 0.15 {
			return tr(en, "告急", "Critical"), "critical"
		}
		if agg.Fraction != nil && *agg.Fraction < 0.40 {
			return tr(en, "偏低", "Low"), "warning"
		}
	}
	return "", ""
}

func buildProviderCardDetail(p store.ProviderRecord, agg ProviderAggregation, compact bool, badge string, en bool) string {
	if len(p.Credentials) == 1 {
		c := p.Credentials[0]
		var parts []string
		if !compact && c.MaskedHint != "" {
			parts = append(parts, c.MaskedHint)
		}
		if c.ConnectionError != "" {
			parts = append(parts, c.ConnectionError)
		} else if c.QuotaError != "" {
			parts = append(parts, c.QuotaError)
		} else if r := firstPeriodicResetClockLocalized(c.Quotas, en); r != "" {
			parts = append(parts, r)
		}
		if !compact {
			if t := formatShortClock(c.LastCheckedAt); t != "" {
				parts = append(parts, t)
			}
		} else if len(parts) == 0 {
			// Keep a consistent 3-zone vertical rhythm (Header -> Visual/Value -> 1-line Footer)
			// across 2-column Bento rows in the 380pt popover so 1-key cards align level with
			// multi-key and reset-clock cards beside them.
			if c.MaskedHint != "" {
				parts = append(parts, c.MaskedHint)
			} else if t := formatShortClock(c.LastCheckedAt); t != "" {
				parts = append(parts, tr(en, t+" 更新", "Updated "+t))
			}
		}
		return strings.Join(parts, " · ")
	}

	var parts []string
	disabledText := tr(en, "已停用", "Disabled")
	hasNumericSum := !agg.IsSharedQuota && len(extractNumericQuotas(agg.CombinedQuotas)) > 0
	keyCountBadge := tr(en, fmt.Sprintf("%d 把 Key", len(p.Credentials)), fmt.Sprintf("%d keys", len(p.Credentials)))
	if agg.EnabledCount == 0 {
		if badge != disabledText && agg.Summary != disabledText {
			parts = append(parts, disabledText)
		}
	} else if agg.EnabledCount < len(p.Credentials) {
		parts = append(parts, tr(en, fmt.Sprintf("%d/%d 启用", agg.EnabledCount, len(p.Credentials)), fmt.Sprintf("%d/%d on", agg.EnabledCount, len(p.Credentials))))
	} else if hasNumericSum {
		if badge == keyCountBadge {
			parts = append(parts, tr(en, "多 Key 合计", "Summed"))
		} else {
			parts = append(parts, tr(en, fmt.Sprintf("%d 把 Key 合计", len(p.Credentials)), fmt.Sprintf("%d keys total", len(p.Credentials))))
		}
	} else if badge != keyCountBadge {
		parts = append(parts, keyCountBadge)
	}
	if !compact {
		if t := latestCheckedClock(p.Credentials); t != "" {
			parts = append(parts, t)
		}
	} else if len(parts) == 0 {
		if r := firstPeriodicResetClockLocalized(agg.CombinedQuotas, en); r != "" {
			parts = append(parts, r)
		} else if t := latestCheckedClock(p.Credentials); t != "" {
			parts = append(parts, tr(en, t+" 更新", "Updated "+t))
		}
	}
	return strings.Join(parts, " · ")
}

func firstPeriodicResetClockLocalized(quotas []store.QuotaItem, en bool) string {
	// Prefer the most constrained periodic window's reset clock first, then fall back to any window.
	if m := mostConstrainedMetric(quotas); m != nil && m.Kind == store.QuotaKindPercent {
		if r := formatResetClockLocalized(m.ResetAt, en); r != "" {
			return r
		}
	}
	for _, q := range quotas {
		if q.Kind == store.QuotaKindPercent {
			if r := formatResetClockLocalized(q.ResetAt, en); r != "" {
				return r
			}
		}
	}
	return ""
}

func latestCheckedClock(creds []store.CredentialRecord) string {
	var latest time.Time
	for _, c := range creds {
		if c.LastCheckedAt == "" {
			continue
		}
		t, err := time.Parse(time.RFC3339, c.LastCheckedAt)
		if err != nil {
			continue
		}
		if t.After(latest) {
			latest = t
		}
	}
	if latest.IsZero() {
		return ""
	}
	return latest.Local().Format("15:04")
}

// buildPageSubscriptionBlocks groups Bento cards by visual morphology when host supports ui.rings:
//   - Keeps stable block IDs ("sub-cards-rings" / "sub-cards-balance") across filter rail switches
//     so host v2.8.1 reuses Bento views in-place with smooth damping transitions.
//   - When both ring cards and balance cards are present (>=2 each), separates them into balanced sections.
func buildPageSubscriptionBlocks(cards []UIMetricItem, focus store.FocusTarget, caps renderCapabilities, en bool) []UIBlock {
	if !caps.rings {
		return chunkMetricsBlocks("sub-cards", "", cards, 6, focus, caps)
	}
	ringCards, otherCards := partitionRingCards(cards)
	if len(ringCards) >= 2 && len(otherCards) >= 2 {
		blocks := chunkMetricsBlocks("sub-cards-rings", tr(en, "周期额度", "Periodic Quotas"), ringCards, 6, focus, caps)
		blocks = append(blocks, chunkMetricsBlocks("sub-cards-balance", balanceSectionTitle(otherCards, en), otherCards, 6, focus, caps)...)
		return blocks
	}
	if len(ringCards) > 0 && len(otherCards) == 0 {
		return chunkMetricsBlocks("sub-cards-rings", "", ringCards, 6, focus, caps)
	}
	if len(otherCards) > 0 && len(ringCards) == 0 {
		return chunkMetricsBlocks("sub-cards-balance", "", otherCards, 6, focus, caps)
	}
	ordered := make([]UIMetricItem, 0, len(cards))
	ordered = append(ordered, ringCards...)
	ordered = append(ordered, otherCards...)
	return chunkMetricsBlocks("sub-cards", "", ordered, 6, focus, caps)
}

func partitionRingCards(cards []UIMetricItem) (ringCards []UIMetricItem, otherCards []UIMetricItem) {
	ringCards = make([]UIMetricItem, 0, len(cards))
	otherCards = make([]UIMetricItem, 0, len(cards))
	for _, item := range cards {
		if len(item.Rings) > 0 {
			ringCards = append(ringCards, item)
		} else {
			otherCards = append(otherCards, item)
		}
	}
	return ringCards, otherCards
}

func isStatusOnlyCard(item UIMetricItem) bool {
	v := strings.TrimSpace(item.Value)
	return v == "" || v == "—"
}

func balanceSectionTitle(otherCards []UIMetricItem, en bool) string {
	hasNumeric := false
	hasStatus := false
	for _, c := range otherCards {
		if isStatusOnlyCard(c) {
			hasStatus = true
		} else {
			hasNumeric = true
		}
	}
	switch {
	case hasNumeric && hasStatus:
		return tr(en, "余额与状态", "Balances & Status")
	case hasStatus && !hasNumeric:
		return tr(en, "待处理", "Needs Attention")
	default:
		return tr(en, "余额与积分", "Balances")
	}
}

func orderRingCardsFirst(cards []UIMetricItem) []UIMetricItem {
	ringCards, otherCards := partitionRingCards(cards)
	ordered := make([]UIMetricItem, 0, len(cards))
	ordered = append(ordered, ringCards...)
	ordered = append(ordered, otherCards...)
	return ordered
}

// balancePopoverRows prevents 2-column Popover Bento rows from pairing a tall multi-ring card
// beside a short text-only balance card (host v2.8.1 Principle 2: Row Weight Parity).
//   - 3 ring cards + 1 text card -> move the lone text card to the top of overflow so the
//     3 ring cards form a clean [span=2] + [1 | 1] grid with zero vertical dead space.
//   - 1 multi-ring card + 3 text cards -> move the 3rd text card to the top of overflow so
//     Row 1 is the full-width multi-ring card [span=2] and Row 2 is 2 equal balance cards.
func balancePopoverRows(selected []UIMetricItem, overflow []UIMetricItem, caps renderCapabilities) ([]UIMetricItem, []UIMetricItem) {
	if !caps.chartStyles || len(selected) != 4 {
		return selected, overflow
	}
	ringCards, otherCards := partitionRingCards(selected)
	if len(ringCards) == 3 && len(otherCards) == 1 {
		hasMulti := false
		for _, r := range ringCards {
			if len(r.Rings) >= 2 {
				hasMulti = true
				break
			}
		}
		if hasMulti {
			nextOverflow := make([]UIMetricItem, 0, len(overflow)+1)
			nextOverflow = append(nextOverflow, otherCards[0])
			nextOverflow = append(nextOverflow, overflow...)
			return ringCards, nextOverflow
		}
	}
	if len(ringCards) == 1 && len(otherCards) == 3 && len(ringCards[0].Rings) >= 2 {
		nextSelected := make([]UIMetricItem, 0, 3)
		nextSelected = append(nextSelected, ringCards[0], otherCards[0], otherCards[1])
		nextOverflow := make([]UIMetricItem, 0, len(overflow)+1)
		nextOverflow = append(nextOverflow, otherCards[2])
		nextOverflow = append(nextOverflow, overflow...)
		return nextSelected, nextOverflow
	}
	return selected, overflow
}

func mostConstrainedPercent(periodic []store.QuotaItem) float64 {
	if len(periodic) == 0 {
		return 0
	}
	best := periodic[0].Amount
	for _, q := range periodic[1:] {
		if q.Amount < best {
			best = q.Amount
		}
	}
	return best
}

func buildCredentialSmallCard(p store.ProviderRecord, c store.CredentialRecord, _ store.FocusTarget, supportsRings bool, includeProviderPrefix bool, en bool) UIMetricItem {
	cardLabel := c.Label
	if includeProviderPrefix {
		cardLabel = fmt.Sprintf("%s · %s", p.Name, c.Label)
	}

	periodic := extractPeriodicQuotas(c.Quotas)
	numeric := extractNumericQuotas(c.Quotas)
	frac := fractionFromQuota(c.Quotas)
	badgeText, badgeTone := credentialStatusBadge(c, frac, en)

	var detailParts []string
	if c.MaskedHint != "" {
		detailParts = append(detailParts, c.MaskedHint)
	}
	if c.ConnectionError != "" {
		detailParts = append(detailParts, c.ConnectionError)
	} else if c.QuotaError != "" {
		detailParts = append(detailParts, c.QuotaError)
	} else if c.InvocationState == "verified" {
		detailParts = append(detailParts, tr(en, "已验证", "Verified"))
	}
	if t := formatShortClock(c.LastCheckedAt); t != "" {
		detailParts = append(detailParts, t)
	}
	detail := strings.Join(detailParts, " · ")

	if len(periodic) > 0 {
		val := formatPercent(mostConstrainedPercent(periodic))
		if len(numeric) > 0 {
			val = formatQuotaListLocalized(numeric, en)
		} else if len(periodic) == 1 {
			val = formatPercent(periodic[0].Amount)
		}
		if len(periodic) >= 2 && !supportsRings {
			var wParts []string
			for _, q := range periodic {
				wParts = append(wParts, fmt.Sprintf("%s %s", windowShortLabelLocalized(q.Window, en), formatPercent(q.Amount)))
			}
			detail = strings.Join(wParts, " · ")
		}
		item := UIMetricItem{
			ID:        "kcard-" + c.ID,
			Label:     cardLabel,
			Value:     val,
			Detail:    detail,
			Tone:      emptyFallback(badgeTone, uiToneForFraction(frac)),
			Symbol:    "key.horizontal",
			Badge:     badgeText,
			BadgeTone: badgeTone,
		}
		if supportsRings {
			item.Rings = buildRingsForQuotasLocalized("c-"+c.ID, periodic, en)
		} else {
			item.Progress = frac
			if hasSparklineVariation(c.History) {
				item.Sparkline = c.History
			}
		}
		return item
	}

	val := formatQuotaListLocalized(c.Quotas, en)
	if val == "" {
		switch {
		case !c.Enabled:
			val = tr(en, "已停用", "Disabled")
		case c.ConnectionState == "untested":
			val = tr(en, "待刷新", "Pending")
		case c.QuotaNotEntitled:
			val = tr(en, "未开通", "Not entitled")
		case c.QuotaUnsupported:
			val = tr(en, "不支持查额", "Unsupported")
		default:
			val = "—"
		}
	}
	// Never repeat Value text inside Badge
	if badgeText == val || (!c.Enabled && val == tr(en, "已停用", "Disabled")) || (c.ConnectionState == "untested" && val == tr(en, "待刷新", "Pending")) {
		badgeText = ""
		badgeTone = ""
	}
	return UIMetricItem{
		ID:        "kcard-" + c.ID,
		Label:     cardLabel,
		Value:     val,
		Detail:    detail,
		Tone:      emptyFallback(badgeTone, "neutral"),
		Symbol:    "key.horizontal",
		Badge:     badgeText,
		BadgeTone: badgeTone,
	}
}

func chunkMetricsBlocks(idPrefix, title string, items []UIMetricItem, chunkSize int, focus store.FocusTarget, caps renderCapabilities) []UIBlock {
	if len(items) == 0 {
		return nil
	}
	if chunkSize <= 0 || chunkSize > 12 {
		chunkSize = 12
	}
	var blocks []UIBlock
	for i := 0; i < len(items); i += chunkSize {
		end := i + chunkSize
		if end > len(items) {
			end = len(items)
		}
		blockID := idPrefix
		blockTitle := title
		if i > 0 {
			blockID = fmt.Sprintf("%s-%d", idPrefix, i/chunkSize+1)
			blockTitle = ""
		}
		chunk := append([]UIMetricItem(nil), items[i:end]...)
		applyBentoSpans(chunk, 3, focus, caps)
		blocks = append(blocks, UIBlock{
			Type:  "metrics",
			ID:    blockID,
			Title: blockTitle,
			Style: "bento",
			Items: chunk,
		})
	}
	return blocks
}

func buildPageSubtitle(st store.State, opts Options, isRefreshing bool, en bool) string {
	var parts []string
	localCount := 0
	if opts.EnableCodex && isCodexVisible(st.Codex) {
		localCount++
	}
	for _, ls := range visibleLocalSubscriptions(st, opts, en) {
		_ = ls
		localCount++
	}
	if localCount > 0 {
		parts = append(parts, tr(en, fmt.Sprintf("%d 项本机订阅", localCount), fmt.Sprintf("%d local", localCount)))
	}
	visibleProviders := 0
	visibleKeys := 0
	for _, p := range st.Providers {
		agg := AggregateProvider(p)
		if agg.EnabledCount == 0 {
			continue
		}
		if agg.ReadableCount == 0 && !agg.HasAttention {
			continue
		}
		visibleProviders++
		visibleKeys += agg.EnabledCount
	}
	if visibleProviders > 0 {
		if en {
			svcUnit := "APIs"
			if visibleProviders == 1 {
				svcUnit = "API"
			}
			keyUnit := "keys"
			if visibleKeys == 1 {
				keyUnit = "key"
			}
			parts = append(parts, fmt.Sprintf("%d %s (%d %s)", visibleProviders, svcUnit, visibleKeys, keyUnit))
		} else {
			parts = append(parts, fmt.Sprintf("%d 个 API（%d 把 Key）", visibleProviders, visibleKeys))
		}
	}
	_ = isRefreshing
	return strings.Join(parts, " · ")
}

func credentialStatusBadge(c store.CredentialRecord, frac *float64, en bool) (string, string) {
	if !c.Enabled {
		return tr(en, "已停用", "Disabled"), "neutral"
	}
	if c.ConnectionState == "failed" {
		return tr(en, "连接失败", "Failed"), "warning"
	}
	if c.InvocationState == "failed" {
		return tr(en, "调用异常", "Call Error"), "warning"
	}
	if frac != nil {
		if *frac < 0.15 {
			return tr(en, "告急", "Critical"), "critical"
		}
		if *frac < 0.40 {
			return tr(en, "偏低", "Low"), "warning"
		}
	}
	if c.QuotaError != "" {
		return tr(en, "额度异常", "Quota Error"), "warning"
	}
	return "", ""
}

// MARK: - Native Modal Forms (`PluginUIAction.form`)

func scanLocalAPIsAction(title, style string, en bool) *UIAction {
	return &UIAction{
		ID:          "scan.localAPIs",
		Title:       title,
		SystemImage: "magnifyingglass",
		Style:       style,
	}
}

func addProviderAction(title, style string, en bool) *UIAction {
	return &UIAction{
		ID:          "provider.add",
		Title:       title,
		SystemImage: "plus",
		Style:       style,
		Form: &UIFormSpec{
			Title:       tr(en, "添加 API 服务", "Add API Service"),
			Subtitle:    tr(en, "同一地址支持录入多把 Key，自动合并并加密保存。", "Multiple keys per URL are merged and stored encrypted."),
			SubmitTitle: tr(en, "保存", "Save"),
			Fields: []UIFormField{
				{
					Key:         "name",
					Label:       tr(en, "名称", "Name"),
					Kind:        "text",
					Placeholder: tr(en, "如 OpenAI、openkodo", "e.g. OpenAI, openkodo"),
					Required:    true,
				},
				{
					Key:         "baseURL",
					Label:       tr(en, "API 地址", "Base URL"),
					Kind:        "text",
					Placeholder: "https://api.example.com/v1",
					Required:    true,
				},
				{
					Key:         "apiKey",
					Label:       "API Key",
					Kind:        "secret",
					Placeholder: "sk-...",
					Required:    false,
				},
				{
					Key:      "extraKeys",
					Label:    tr(en, "批量 Key（可选，每行一把）", "Extra Keys (optional, one per line)"),
					Kind:     "multiline",
					Required: false,
				},
				{
					Key:         "selectedModel",
					Label:       tr(en, "默认模型（可选）", "Default Model (optional)"),
					Kind:        "text",
					Placeholder: tr(en, "留空自动选取", "Auto-selected if empty"),
					Required:    false,
				},
			},
		},
	}
}

func buildSubscriptionDirectoryRows(st store.State, opts Options, activity renderActivity, en bool) []UIRowItem {
	rows := make([]UIRowItem, 0, len(st.Providers)+len(st.LocalSubs)+1)

	if opts.EnableCodex && isCodexVisible(st.Codex) {
		isFocused := st.Focus.Kind == "codex"
		val := "—"
		if st.Codex.SevenDayPercent != nil {
			val = formatPercent(*st.Codex.SevenDayPercent)
		} else if st.Codex.FiveHourPercent != nil {
			val = formatPercent(*st.Codex.FiveHourPercent)
		}
		var subParts []string
		if st.Codex.MaskedEmail != "" {
			subParts = append(subParts, st.Codex.MaskedEmail)
		}
		subParts = append(subParts, tr(en, "本机只读", "Local read-only"))
		sub := strings.Join(subParts, " · ")
		rows = append(rows, UIRowItem{
			ID:        "dir-codex",
			Symbol:    "chevron.left.forwardslash.chevron.right",
			Title:     codexDisplayName(st.Codex.PlanType),
			Subtitle:  sub,
			Value:     val,
			Badge:     codexFocusBadge(isFocused, en),
			BadgeTone: rowBadgeTone(isFocused, false),
			State:     activity.codexState(),
			Action: &UIAction{
				ID:          "edit.open",
				Title:       tr(en, "详情", "Details"),
				SystemImage: "chevron.right",
				Style:       "quiet",
				Payload:     map[string]any{"focusKind": "codex"},
			},
		})
	}

	foundFactory := false
	factoryView := resolveFactoryView(st, opts, en)
	for _, ls := range visibleLocalSubscriptions(st, opts, en) {
		if ls.ID == store.FactoryLocalID {
			isFocused := st.Focus.Kind == "local" && st.Focus.LocalID == ls.ID
			rows = append(rows, factoryDirectoryRow(ls, isFocused, factoryView, activity.factoryAccountState(factoryView.Selected.ID), en))
			foundFactory = true
			continue
		}
		isFocused := st.Focus.Kind == "local" && st.Focus.LocalID == ls.ID
		sym := ls.Symbol
		if sym == "" {
			sym = "sparkles"
		}
		sub := tr(en, "本机只读", "Local read-only")
		if ls.Plan != "" {
			sub = ls.Plan + " · " + sub
		}
		rows = append(rows, UIRowItem{
			ID:        "dir-local-" + ls.ID,
			Symbol:    sym,
			Title:     ls.Name,
			Subtitle:  sub,
			Value:     emptyFallback(formatQuotaListLocalized(ls.Quotas, en), "—"),
			Badge:     codexFocusBadge(isFocused, en),
			BadgeTone: rowBadgeTone(isFocused, false),
			State:     activity.localState(),
			Action: &UIAction{
				ID:          "edit.open",
				Title:       tr(en, "详情", "Details"),
				SystemImage: "chevron.right",
				Style:       "quiet",
				Payload:     map[string]any{"focusKind": "local", "localId": ls.ID},
			},
		})
	}
	// In Manage Subscriptions, keep saved Factory accounts accessible even when expired or
	// currently returning no quota, so users can re-login or remove them cleanly.
	if !foundFactory && factoryView.Selected.ID != "" {
		a := factoryView.Selected
		ls := store.LocalSubSnapshot{
			ID:            store.FactoryLocalID,
			Name:          "Factory · " + a.Label,
			Symbol:        "cpu",
			Status:        a.Status,
			Quotas:        a.Quotas,
			LastCheckedAt: a.CheckedAt,
		}
		isFocused := st.Focus.Kind == "local" && st.Focus.LocalID == store.FactoryLocalID
		rows = append(rows, factoryDirectoryRow(ls, isFocused, factoryView, activity.factoryAccountState(a.ID), en))
		foundFactory = true
	}

	for _, p := range st.Providers {
		agg := AggregateProviderLocalized(p, en)
		isFocused := isProviderFocused(st.Focus, p.ID)
		sub := tr(en, fmt.Sprintf("API · %d 把 Key", len(p.Credentials)), fmt.Sprintf("API · %d keys", len(p.Credentials)))
		if len(p.Credentials) == 0 {
			sub = tr(en, "API · 未添加 Key", "API · No keys")
		} else if len(p.Credentials) >= 2 && agg.IsSharedQuota {
			sub = tr(en, fmt.Sprintf("API · %d 把 Key（共享额度）", len(p.Credentials)), fmt.Sprintf("API · %d keys (shared)", len(p.Credentials)))
		}
		rows = append(rows, UIRowItem{
			ID:        "dir-provider-" + p.ID,
			Symbol:    "key.horizontal",
			Title:     p.Name,
			Subtitle:  sub,
			Value:     emptyFallback(agg.Summary, "—"),
			Badge:     codexFocusBadge(isFocused, en),
			BadgeTone: rowBadgeTone(isFocused, agg.HasAttention),
			State:     activity.providerState(p),
			Action: &UIAction{
				ID:          "edit.open",
				Title:       tr(en, "编辑", "Edit"),
				SystemImage: "chevron.right",
				Style:       "quiet",
				Payload:     map[string]any{"focusKind": "provider", "providerId": p.ID},
			},
		})
	}

	return rows
}

func rowBadgeTone(isFocused bool, hasAttention bool) string {
	if isFocused {
		return "accent"
	}
	if hasAttention {
		return "warning"
	}
	return "neutral"
}

func renderSubscriptionEditPage(
	st store.State,
	opts Options,
	target editTarget,
	caps renderCapabilities,
	activity renderActivity,
	hints keychainImportHints,
	bannerCopy *statusBanner,
	switchNote string,
	lastUpdated time.Time,
	en bool,
) (PageDocument, bool) {
	refreshedISO := ""
	if !lastUpdated.IsZero() {
		refreshedISO = lastUpdated.UTC().Format(time.RFC3339)
	}

	backAction := UIAction{
		ID:          "edit.close",
		Title:       tr(en, "返回", "Back"),
		SystemImage: "chevron.left",
		Style:       "secondary",
	}

	var blocks []UIBlock
	if bannerCopy != nil {
		blocks = append(blocks, UIBlock{
			Type:    "callout",
			ID:      "status-banner",
			Title:   bannerCopy.Title,
			Message: bannerCopy.Message,
			Tone:    bannerCopy.Tone,
			Action: &UIAction{
				ID:    "banner.dismiss",
				Title: tr(en, "知道了", "Dismiss"),
				Style: "quiet",
			},
		})
	}

	switch target.Kind {
	case "provider":
		idx := st.FindProviderByID(target.ProviderID)
		if idx < 0 {
			return PageDocument{}, false
		}
		p := st.Providers[idx]
		isFocused := isProviderFocused(st.Focus, p.ID)

		addKeysAction := UIAction{
			ID:          "provider.addKeys",
			Title:       tr(en, "追加 Key", "Add Key"),
			SystemImage: "plus",
			Style:       "primary",
			Payload:     map[string]any{"providerId": p.ID},
			Form:        addKeysFormSpec(p, en),
		}

		editInfoAction := &UIAction{
			ID:      "provider.edit",
			Title:   tr(en, "修改", "Edit"),
			Style:   "quiet",
			Payload: map[string]any{"providerId": p.ID},
			Form:    editProviderFormSpec(p, en),
		}

		focusRow := UIRowItem{
			ID:        "edit-provider-focus",
			Symbol:    "menubar.rectangle",
			Title:     tr(en, "菜单栏盯盘", "Menu Bar Pin"),
			Value:     tr(en, "未盯盘", "Not pinned"),
			BadgeTone: "neutral",
		}
		if isFocused {
			focusRow.Value = tr(en, "已盯盘", "Pinned")
			focusRow.BadgeTone = "accent"
		} else if providerHasEnabledCredential(p) {
			focusRow.Action = &UIAction{
				ID:      "focus.set",
				Title:   tr(en, "设为盯盘", "Pin"),
				Style:   "quiet",
				Payload: map[string]any{"focusKind": "provider", "providerId": p.ID},
			}
		}

		infoRows := []UIRowItem{
			{
				ID:        "edit-provider-name",
				Symbol:    "tag",
				Title:     tr(en, "服务名称", "Name"),
				Value:     p.Name,
				BadgeTone: "neutral",
				Action:    editInfoAction,
			},
			{
				ID:        "edit-provider-url",
				Symbol:    "link",
				Title:     tr(en, "API 地址", "API URL"),
				Subtitle:  p.BaseURL,
				BadgeTone: "neutral",
				Action:    editInfoAction,
			},
			focusRow,
		}
		if len(p.Credentials) >= 2 {
			agg := AggregateProviderLocalized(p, en)
			modeLabel := tr(en, "自动（独立累加）", "Auto (Sum)")
			if agg.IsSharedQuota || (p.QuotaAggregation == store.QuotaAggAuto && resolveProviderQuotaShared(p, p.Credentials)) {
				modeLabel = tr(en, "自动（共享额度）", "Auto (Shared)")
			}
			switch p.QuotaAggregation {
			case store.QuotaAggShared:
				modeLabel = tr(en, "共享额度（不累加）", "Shared (no sum)")
			case store.QuotaAggSum:
				modeLabel = tr(en, "独立累加", "Sum independently")
			}
			infoRows = append(infoRows, UIRowItem{
				ID:        "edit-provider-aggregation",
				Symbol:    "square.stack.3d.up",
				Title:     tr(en, "多 Key 额度口径", "Multi-Key Quota Mode"),
				Value:     modeLabel,
				BadgeTone: "neutral",
				Action: &UIAction{
					ID:      "provider.setAggregation",
					Title:   tr(en, "切换", "Change"),
					Style:   "quiet",
					Payload: map[string]any{"providerId": p.ID},
					Form:    providerAggregationFormSpec(p, en),
				},
			})
		}

		blocks = append(blocks, UIBlock{
			Type:   "list",
			ID:     "edit-provider-info",
			Title:  tr(en, "基本信息", "Service Info"),
			Layout: "compact",
			Rows:   infoRows,
		})

		providerAgg := AggregateProviderLocalized(p, en)
		if trend := buildProviderTrendBlock(p, providerAgg, caps, en); trend != nil {
			blocks = append(blocks, *trend)
		}
		if comp := buildProviderCompositionBlock(p, providerAgg, caps, en); comp != nil {
			blocks = append(blocks, *comp)
		}

		if len(p.Credentials) == 0 {
			blocks = append(blocks, UIBlock{
				Type:        "empty",
				ID:          "edit-provider-keys-empty",
				SystemImage: "key.horizontal",
				Title:       tr(en, "暂无 API Key", "No API Keys"),
				Message:     tr(en, "点击追加 Key 录入一把或多把加密密钥。", "Add one or more encrypted API keys for this service."),
				Action:      &addKeysAction,
			})
		} else {
			keyRows := make([]UIRowItem, 0, len(p.Credentials))
			for _, c := range p.Credentials {
				subParts := []string{emptyFallback(c.MaskedHint, "•••")}
				hasErr := false
				if !c.Enabled {
					subParts = append(subParts, tr(en, "已停用", "Disabled"))
				} else if c.ConnectionError != "" {
					subParts = append(subParts, c.ConnectionError)
					hasErr = true
				} else if c.QuotaError != "" {
					subParts = append(subParts, c.QuotaError)
					hasErr = true
				}
				val := formatQuotaListLocalized(c.Quotas, en)
				if val == "" {
					val = "—"
					if at := parseRFC3339OrZero(c.LastBalanceAt); c.Enabled && c.QuotaError != "" && c.LastBalance != nil && !at.IsZero() {
						val = tr(en, "上次 ", "Last ") + formatQuotaCompactLocalized(*c.LastBalance, en)
						subParts = append(subParts, at.Local().Format("01-02 15:04"))
					}
				}
				tone := "neutral"
				if hasErr {
					tone = "warning"
				}
				keyRows = append(keyRows, UIRowItem{
					ID:        "edit-cred-" + c.ID,
					Symbol:    "key.fill",
					Title:     c.Label,
					Subtitle:  strings.Join(subParts, " · "),
					Value:     val,
					BadgeTone: tone,
					State:     activity.credentialState(c),
					Action: &UIAction{
						ID:          "credential.edit",
						Title:       tr(en, "编辑", "Edit"),
						SystemImage: "pencil",
						Style:       "secondary",
						Payload:     map[string]any{"providerId": p.ID, "credentialId": c.ID},
						Form:        editCredentialFormSpec(p, c, en),
					},
				})
			}
			blocks = append(blocks, UIBlock{
				Type:   "list",
				ID:     "edit-provider-keys",
				Title:  tr(en, fmt.Sprintf("API Key（%d 把）", len(p.Credentials)), fmt.Sprintf("API Keys (%d)", len(p.Credentials))),
				Layout: "compact",
				Rows:   keyRows,
			})
		}

		blocks = append(blocks, UIBlock{
			Type: "actions",
			ID:   "edit-provider-actions",
			Items: []UIAction{
				{
					ID:          "provider.refresh",
					Title:       tr(en, "刷新额度", "Refresh Quota"),
					SystemImage: "arrow.clockwise",
					Style:       "secondary",
					Payload:     map[string]any{"providerId": p.ID},
				},
				{
					ID:          "provider.delete",
					Title:       tr(en, "删除订阅", "Delete Service"),
					SystemImage: "trash",
					Style:       "destructive",
					Payload:     map[string]any{"providerId": p.ID},
					Form:        deleteProviderFormSpec(p, en),
				},
			},
		})

		return PageDocument{
			Title:         p.Name,
			Subtitle:      tr(en, fmt.Sprintf("API 订阅编辑 · %d 把 Key", len(p.Credentials)), fmt.Sprintf("API Subscription · %d keys", len(p.Credentials))),
			HeaderActions: []UIAction{backAction, addKeysAction},
			Blocks:        blocks,
			RefreshedAt:   refreshedISO,
		}, true

	case "codex":
		if !opts.EnableCodex || !isCodexVisible(st.Codex) {
			return PageDocument{}, false
		}
		isFocused := st.Focus.Kind == "codex"
		if trend := buildCodexTrendBlock(st.Codex, caps, en); trend != nil {
			trend.State = activity.codexState()
			blocks = append(blocks, *trend)
		} else if primaryFrac := codexPrimaryFraction(st.Codex); primaryFrac != nil {
			// Clean full-width hero summary avoids stretching a lone small Bento card across 980pt.
			heroVal := formatPercent(*primaryFrac * 100)
			heroSub := tr(en, "7 天剩余额度", "7-day remaining quota")
			if st.Codex.SevenDayPercent == nil && st.Codex.FiveHourPercent != nil {
				heroSub = tr(en, "5 小时剩余额度", "5-hour remaining quota")
			}
			blocks = append(blocks, UIBlock{
				Type:     "hero",
				ID:       "detail-summary-codex",
				Title:    codexDisplayName(st.Codex.PlanType),
				Value:    heroVal,
				Unit:     "%",
				Subtitle: heroSub,
				Tone:     uiToneForFraction(primaryFrac),
				Progress: primaryFrac,
				Visual:   quotaSegmentsVisual(caps),
				State:    activity.codexState(),
			})
		}
		if qItems := codexQuotaItems(st.Codex); len(qItems) > 0 {
			winRows := make([]UIRowItem, 0, len(qItems))
			for _, q := range qItems {
				frac := floatPtr(q.Amount / 100.0)
				r := UIRowItem{
					ID:             "codex-win-" + q.Window,
					Title:          factoryWindow(q.Window, en),
					Value:          formatPercent(q.Amount),
					SecondaryValue: formatResetClockLocalized(q.ResetAt, en),
					BadgeTone:      uiToneForFraction(frac),
					Progress:       frac,
				}
				if caps.chartStyles {
					r.Visual = &UIVisual{Form: "wash"}
				}
				winRows = append(winRows, r)
			}
			blocks = append(blocks, UIBlock{
				Type:   "list",
				ID:     "edit-codex-windows",
				Title:  tr(en, "周期剩余", "Rolling Quotas"),
				Layout: "compact",
				Rows:   winRows,
			})
		}
		infoRows := []UIRowItem{
			{
				ID:        "edit-codex-source",
				Symbol:    "lock.shield",
				Title:     tr(en, "来源", "Source"),
				Value:     tr(en, "本机只读探测", "Local read-only"),
				BadgeTone: "neutral",
			},
		}
		if plan := codex.FormatPlanLabel(st.Codex.PlanType); plan != "" {
			infoRows = append(infoRows, UIRowItem{
				ID:        "edit-codex-plan",
				Symbol:    "sparkles",
				Title:     tr(en, "套餐", "Plan"),
				Value:     plan,
				BadgeTone: "neutral",
			})
		}
		if st.Codex.MaskedEmail != "" {
			infoRows = append(infoRows, UIRowItem{
				ID:        "edit-codex-account",
				Symbol:    "person.crop.circle",
				Title:     tr(en, "账号", "Account"),
				Value:     st.Codex.MaskedEmail,
				BadgeTone: "neutral",
			})
		}
		focusRow := UIRowItem{
			ID:        "edit-codex-focus",
			Symbol:    "menubar.rectangle",
			Title:     tr(en, "菜单栏盯盘", "Menu Bar Pin"),
			Value:     tr(en, "未盯盘", "Not pinned"),
			BadgeTone: "neutral",
		}
		if isFocused {
			focusRow.Value = tr(en, "已盯盘", "Pinned")
			focusRow.BadgeTone = "accent"
		} else {
			focusRow.Action = &UIAction{
				ID:      "focus.set",
				Title:   tr(en, "设为盯盘", "Pin"),
				Style:   "quiet",
				Payload: map[string]any{"focusKind": "codex"},
			}
		}
		infoRows = append(infoRows, focusRow)
		blocks = append(blocks, UIBlock{
			Type:   "list",
			ID:     "edit-codex-info",
			Title:  tr(en, "订阅信息", "Subscription Info"),
			Layout: "compact",
			Rows:   infoRows,
		})
		// Host v2.8.1 Principle 4: never duplicate the host's built-in top-right refresh button in headerActions.
		codexHeader := []UIAction{backAction}
		if !isFocused {
			codexHeader = append(codexHeader, UIAction{
				ID:          "focus.set",
				Title:       tr(en, "菜单栏盯盘", "Pin to Menu Bar"),
				SystemImage: "menubar.rectangle",
				Style:       "secondary",
				Payload:     map[string]any{"focusKind": "codex"},
			})
		}
		return PageDocument{
			Title:         codexDisplayName(st.Codex.PlanType),
			Subtitle:      tr(en, "本机只读订阅 · 无需手动录入 Key", "Read-only local subscription"),
			HeaderActions: codexHeader,
			Blocks:        blocks,
			RefreshedAt:   refreshedISO,
		}, true

	case "local":
		if target.LocalID == store.FactoryLocalID {
			return renderFactoryPage(st, opts, caps, activity, hints, switchNote, en, backAction, blocks), true
		}
		if !opts.EnableLocalAutoDetect {
			return PageDocument{}, false
		}
		var matched *store.LocalSubSnapshot
		for i := range st.LocalSubs {
			if st.LocalSubs[i].ID == target.LocalID && isLocalSubVisible(st.LocalSubs[i]) {
				cp := st.LocalSubs[i]
				matched = &cp
				break
			}
		}
		if matched == nil {
			return PageDocument{}, false
		}
		isFocused := st.Focus.Kind == "local" && st.Focus.LocalID == matched.ID
		periodic := extractPeriodicQuotas(matched.Quotas)
		numeric := extractNumericQuotas(matched.Quotas)
		if len(periodic) > 0 {
			winRows := make([]UIRowItem, 0, len(periodic))
			for _, q := range periodic {
				frac := floatPtr(q.Amount / 100.0)
				r := UIRowItem{
					ID:             "local-win-" + emptyWindowID(q.Window),
					Title:          factoryWindow(q.Window, en),
					Value:          formatPercent(q.Amount),
					SecondaryValue: formatResetClockLocalized(q.ResetAt, en),
					BadgeTone:      uiToneForFraction(frac),
					Progress:       frac,
				}
				if caps.chartStyles {
					r.Visual = &UIVisual{Form: "wash"}
				}
				winRows = append(winRows, r)
			}
			blocks = append(blocks, UIBlock{
				Type:   "list",
				ID:     "edit-local-windows",
				Title:  tr(en, "周期剩余", "Rolling Quotas"),
				Layout: "compact",
				Rows:   winRows,
			})
		} else if len(numeric) > 0 {
			blocks = append(blocks, UIBlock{
				Type:     "hero",
				ID:       "detail-summary-local-" + matched.ID,
				Title:    matched.Name,
				Value:    formatQuotaListLocalized(numeric, en),
				Unit:     explicitQuotaUnit(numeric, caps.visual, en),
				Subtitle: emptyFallback(matched.Plan, tr(en, "当前可用余额", "Available balance")),
				Tone:     "neutral",
				State:    activity.localState(),
			})
		}
		infoRows := []UIRowItem{
			{
				ID:        "edit-local-source",
				Symbol:    "lock.shield",
				Title:     tr(en, "来源", "Source"),
				Value:     tr(en, "本机只读探测", "Local read-only"),
				BadgeTone: "neutral",
			},
		}
		if matched.Plan != "" {
			infoRows = append(infoRows, UIRowItem{
				ID:        "edit-local-plan",
				Symbol:    "sparkles",
				Title:     tr(en, "套餐", "Plan"),
				Value:     matched.Plan,
				BadgeTone: "neutral",
			})
		}
		focusRow := UIRowItem{
			ID:        "edit-local-focus",
			Symbol:    "menubar.rectangle",
			Title:     tr(en, "菜单栏盯盘", "Menu Bar Pin"),
			Value:     tr(en, "未盯盘", "Not pinned"),
			BadgeTone: "neutral",
		}
		if isFocused {
			focusRow.Value = tr(en, "已盯盘", "Pinned")
			focusRow.BadgeTone = "accent"
		} else {
			focusRow.Action = &UIAction{
				ID:      "focus.set",
				Title:   tr(en, "设为盯盘", "Pin"),
				Style:   "quiet",
				Payload: map[string]any{"focusKind": "local", "localId": matched.ID},
			}
		}
		infoRows = append(infoRows, focusRow)
		blocks = append(blocks, UIBlock{
			Type:   "list",
			ID:     "edit-local-info",
			Title:  tr(en, "订阅信息", "Subscription Info"),
			Layout: "compact",
			Rows:   infoRows,
		})
		localHeader := []UIAction{backAction}
		if !isFocused {
			localHeader = append(localHeader, UIAction{
				ID:          "focus.set",
				Title:       tr(en, "菜单栏盯盘", "Pin to Menu Bar"),
				SystemImage: "menubar.rectangle",
				Style:       "secondary",
				Payload:     map[string]any{"focusKind": "local", "localId": matched.ID},
			})
		}
		return PageDocument{
			Title:         matched.Name,
			Subtitle:      tr(en, "本机只读订阅 · 无需手动录入 Key", "Read-only local subscription"),
			HeaderActions: localHeader,
			Blocks:        blocks,
			RefreshedAt:   refreshedISO,
		}, true
	}

	return PageDocument{}, false
}

func providerAggregationFormSpec(p store.ProviderRecord, en bool) *UIFormSpec {
	current := "auto"
	if p.QuotaAggregation == store.QuotaAggShared || p.QuotaAggregation == store.QuotaAggSum {
		current = p.QuotaAggregation
	}
	return &UIFormSpec{
		Title:       tr(en, "多 Key 额度口径", "Multi-Key Quota Mode"),
		Subtitle:    tr(en, "官方账号型 API 多把 Key 共享同一余额；独立令牌中转站可累加。", "Account-level official APIs share one balance across keys; independent token pools can be summed."),
		SubmitTitle: tr(en, "保存", "Save"),
		Fields: []UIFormField{
			{
				Key:          "mode",
				Label:        tr(en, "统计方式", "Aggregation"),
				Kind:         "choice",
				DefaultValue: current,
				Required:     true,
				Choices: []OptionChoice{
					{Value: "auto", Label: tr(en, "自动识别（官方/账号接口共享，令牌接口累加）", "Auto (shared for account APIs, sum for token pools)")},
					{Value: "shared", Label: tr(en, "共享额度（同账号多把 Key，不相加）", "Shared balance (same account, do not sum)")},
					{Value: "sum", Label: tr(en, "独立累加（多把独立令牌或多个账号）", "Sum independently (token pool or multiple accounts)")},
				},
			},
		},
	}
}

func editProviderFormSpec(p store.ProviderRecord, en bool) *UIFormSpec {
	return &UIFormSpec{
		Title:       tr(en, "修改服务信息", "Edit Service"),
		SubmitTitle: tr(en, "保存", "Save"),
		Fields: []UIFormField{
			{
				Key:          "name",
				Label:        tr(en, "服务名称", "Name"),
				Kind:         "text",
				DefaultValue: p.Name,
				Required:     true,
			},
			{
				Key:          "baseURL",
				Label:        tr(en, "API 地址", "API URL"),
				Kind:         "text",
				DefaultValue: p.BaseURL,
				Placeholder:  "https://api.example.com/v1",
				Required:     true,
			},
		},
	}
}

func addKeysFormSpec(p store.ProviderRecord, en bool) *UIFormSpec {
	return &UIFormSpec{
		Title:       tr(en, fmt.Sprintf("为「%s」追加 Key", p.Name), fmt.Sprintf("Add Keys to %s", p.Name)),
		Subtitle:    tr(en, "新 Key 将加密存入本地凭据仓并自动去重。", "New keys are encrypted in the local vault and deduplicated."),
		SubmitTitle: tr(en, "追加", "Add"),
		Fields: []UIFormField{
			{
				Key:         "apiKey",
				Label:       tr(en, "API Key", "API Key"),
				Kind:        "secret",
				Placeholder: "sk-...",
				Required:    true,
			},
			{
				Key:      "extraKeys",
				Label:    tr(en, "批量追加（可选，每行一把）", "More Keys (optional, one per line)"),
				Kind:     "multiline",
				Required: false,
			},
		},
	}
}

func editCredentialFormSpec(p store.ProviderRecord, c store.CredentialRecord, en bool) *UIFormSpec {
	return &UIFormSpec{
		Title:       tr(en, fmt.Sprintf("编辑 %s · %s", p.Name, c.Label), fmt.Sprintf("Edit %s · %s", p.Name, c.Label)),
		Subtitle:    tr(en, fmt.Sprintf("当前脱敏尾号：%s", emptyFallback(c.MaskedHint, "•••")), fmt.Sprintf("Current key: %s", emptyFallback(c.MaskedHint, "•••"))),
		SubmitTitle: tr(en, "执行", "Apply"),
		Fields: []UIFormField{
			{
				Key:          "label",
				Label:        tr(en, "Key 名称", "Key Label"),
				Kind:         "text",
				DefaultValue: c.Label,
				Required:     true,
			},
			{
				Key:         "newApiKey",
				Label:       tr(en, "修改 Key（留空不变）", "Replace Key (leave blank to keep)"),
				Kind:        "secret",
				Placeholder: "sk-...",
				Required:    false,
			},
			{
				Key:          "enabled",
				Label:        tr(en, "启用此 Key", "Enable Key"),
				Kind:         "toggle",
				DefaultValue: c.Enabled,
			},
			{
				Key:          "operation",
				Label:        tr(en, "操作", "Action"),
				Kind:         "choice",
				DefaultValue: "save",
				Required:     true,
				Choices: []OptionChoice{
					{Value: "save", Label: tr(en, "保存修改", "Save Changes")},
					{Value: "verify", Label: tr(en, "保存并验证调用", "Save & Verify Call")},
					{Value: "delete", Label: tr(en, "删除此 Key", "Delete Key")},
				},
			},
		},
	}
}

func deleteProviderFormSpec(p store.ProviderRecord, en bool) *UIFormSpec {
	return &UIFormSpec{
		Title:       tr(en, fmt.Sprintf("删除「%s」", p.Name), fmt.Sprintf("Delete %s", p.Name)),
		Subtitle:    tr(en, fmt.Sprintf("将永久移除该订阅及其下 %d 把加密 Key。", len(p.Credentials)), fmt.Sprintf("Permanently removes this subscription and its %d encrypted keys.", len(p.Credentials))),
		SubmitTitle: tr(en, "确认删除", "Delete"),
		Fields: []UIFormField{
			{
				Key:          "confirm",
				Label:        tr(en, "确认删除此订阅", "Confirm deletion"),
				Kind:         "toggle",
				DefaultValue: false,
			},
		},
	}
}

// MARK: - Declarative Menu Bar Popover (`popover.render`)

func (e *Engine) RenderPopover() PopoverDocument {
	if e.refreshFactoryLocalActive(false) {
		e.pushMenuBarIfChanged()
		e.pushBadgeIfChanged()
		e.invalidateUI("page", false)
	}
	e.mu.RLock()
	st := e.displayStateSummaryLocked()
	opts := e.options
	caps := e.snapshotCapabilitiesLocked()
	activity := e.snapshotActivityLocked()
	popoverExpanded := e.snapshotPopoverExpandedLocked()
	en := isEnglishLocale(e.locale)
	if e.hostCapabilities["ui.metric.selection"] {
		e.mu.RUnlock()
		doc := simpleServices(st, opts, activity, "", nil, true, en, e.now())
		return PopoverDocument{Title: doc.Title, BadgeTone: "neutral", Blocks: doc.Blocks}
	}
	factoryPinUntil := e.factoryPopoverPinUntil
	var popBanner *statusBanner
	if e.banner != nil && e.banner.ShowInPopover {
		b := *e.banner
		if en {
			if b.TitleEn != "" {
				b.Title = b.TitleEn
			}
			if b.MessageEn != "" {
				b.Message = b.MessageEn
			}
		}
		popBanner = &b
	}
	e.mu.RUnlock()

	hints := e.computeKeychainImportHints(st, opts)
	fView := resolveFactoryView(st, opts, en)
	promoteFactory := fView.ManualOverride || (!factoryPinUntil.IsZero() && e.now().Before(factoryPinUntil))

	prependPopoverBanner := func(in []UIBlock) []UIBlock {
		if popBanner == nil {
			return in
		}
		bannerBlock := UIBlock{
			Type:    "callout",
			ID:      "status-banner",
			Title:   popBanner.Title,
			Message: popBanner.Message,
			Tone:    popBanner.Tone,
			Action: &UIAction{
				ID:    "banner.dismiss",
				Title: tr(en, "知道了", "Dismiss"),
				Style: "quiet",
			},
		}
		out := make([]UIBlock, 0, min(len(in)+1, 8))
		out = append(out, bannerBlock)
		for _, blk := range in {
			if len(out) >= 8 {
				break
			}
			out = append(out, blk)
		}
		return out
	}

	if caps.instrument {
		if doc, ok := subscriptionInstruments(st, opts, caps, activity, hints, popoverExpanded, false, false, time.Time{}, promoteFactory, true, en); ok {
			badgeText := ""
			badgeTone := "neutral"
			if badge := e.ComputeBadge(); badge != nil && badge.Count != nil && *badge.Count > 0 {
				badgeText = tr(en, fmt.Sprintf("%d 项需关注", *badge.Count), fmt.Sprintf("%d attention", *badge.Count))
				badgeTone = "warning"
			}
			return PopoverDocument{Title: doc.Title, Badge: badgeText, BadgeTone: badgeTone, Blocks: prependPopoverBanner(doc.Blocks)}
		}
	}

	blocks := make([]UIBlock, 0, 4)

	metricCards, barCards := buildSubscriptionCards(st, opts, caps, activity, true, en)

	if len(metricCards) == 0 && len(barCards) == 0 {
		if len(st.Providers) > 0 {
			rows := make([]UIRowItem, 0, len(st.Providers))
			for i, p := range st.Providers {
				if i >= 4 {
					break
				}
				agg := AggregateProviderLocalized(p, en)
				rows = append(rows, UIRowItem{
					ID:        "pop-prov-" + p.ID,
					Symbol:    "key.horizontal",
					Title:     truncateDisplayWidth(p.Name, 16),
					Value:     emptyFallback(agg.Summary, "—"),
					BadgeTone: "neutral",
				})
			}
			blocks = append(blocks, UIBlock{
				Type:   "list",
				ID:     "pop-configured-list",
				Title:  tr(en, "已配置服务", "Configured APIs"),
				Layout: "compact",
				Rows:   rows,
			})
		} else {
			blocks = append(blocks, UIBlock{
				Type:        "empty",
				ID:          "pop-empty",
				SystemImage: "key.horizontal",
				Title:       tr(en, "尚未接入额度", "No Quotas Yet"),
				Message:     tr(en, "本机已登录的 AI 工具将自动识别，或在主窗口一键扫描本机 API。", "Signed-in local AI tools appear automatically, or scan local APIs in the main window."),
			})
		}
	} else {
		// Fit cleanly into host v2.7.x 380pt one-screen budget (<= 460pt recommended, <= 516pt zero-scroll):
		// top 4 prioritized Bento cards (~198pt) + optional compact overflow list (<= 4 single-line rows, ~150pt)
		// + quick action bar (28pt) = <= 392pt zero-scroll.
		selectedCards, overflowCards := partitionPopoverMetricCardsWithPromote(metricCards, st, 4, promoteFactory)
		if caps.rings && len(selectedCards) > 1 {
			selectedCards = orderRingCardsFirst(selectedCards)
			selectedCards, overflowCards = balancePopoverRows(selectedCards, overflowCards, caps)
		}
		applyBentoSpans(selectedCards, 2, st.Focus, caps)
		if len(selectedCards) > 0 {
			blocks = append(blocks, UIBlock{
				Type:  "metrics",
				ID:    "pop-bento-cards",
				Style: "bento",
				Items: selectedCards,
			})
		}
		if len(overflowCards) > 0 && len(barCards) == 0 {
			blocks = append(blocks, buildPopoverOverflowList(overflowCards, en))
		}
		for i, bc := range barCards {
			if i >= 1 || len(blocks) >= 3 {
				break
			}
			bc.ID = "pop-" + bc.ID
			blocks = append(blocks, bc)
		}
	}

	// The host popover footer already provides a native refresh button (forceRefresh: true);
	// keep popover quick actions strictly scoped to global plugin-wide actions (menu bar pin).
	// Provider-specific account switching (e.g. Factory) lives exclusively inside its own detail page.
	quickActions := buildPopoverQuickActions(st, opts, hints, en)
	if len(quickActions) > 0 {
		blocks = append(blocks, UIBlock{
			Type:  "actions",
			ID:    "pop-quick-actions",
			Items: quickActions,
		})
	}
	blocks = prependPopoverBanner(blocks)

	badgeText := ""
	badgeTone := "neutral"
	if badge := e.ComputeBadge(); badge != nil && badge.Count != nil && *badge.Count > 0 {
		badgeText = tr(en, fmt.Sprintf("%d 项需关注", *badge.Count), fmt.Sprintf("%d attention", *badge.Count))
		badgeTone = "warning"
	}

	return PopoverDocument{
		Title:     pluginTitle(en),
		Badge:     badgeText,
		BadgeTone: badgeTone,
		Blocks:    blocks,
	}
}

func buildPopoverOverflowList(overflow []UIMetricItem, en bool) UIBlock {
	const maxRows = 4
	limit := len(overflow)
	hasTail := false
	if limit > maxRows {
		limit = maxRows - 1
		hasTail = true
	}
	rows := make([]UIRowItem, 0, limit+1)
	for _, item := range overflow[:limit] {
		sym := item.Symbol
		if sym == "" {
			sym = "key.horizontal"
		}
		tone := item.Tone
		if tone == "" {
			tone = "neutral"
		}
		row := UIRowItem{
			ID:        "pop-more-" + item.ID,
			Symbol:    sym,
			Title:     truncateDisplayWidth(item.Label, 16),
			Value:     emptyFallback(item.Value, "—"),
			BadgeTone: tone,
			State:     item.State,
			Action:    popoverOverflowPinAction(item, en),
		}
		if item.Badge != "" && item.Badge != row.Value && (item.BadgeTone == "warning" || item.BadgeTone == "critical" || item.BadgeTone == "accent" || item.ID == "card-local-"+store.FactoryLocalID) {
			row.Badge = item.Badge
			row.BadgeTone = item.BadgeTone
		}
		rows = append(rows, row)
	}
	if hasTail {
		rest := len(overflow) - limit
		rows = append(rows, UIRowItem{
			ID:        "pop-more-summary",
			Symbol:    "ellipsis.circle",
			Title:     tr(en, fmt.Sprintf("其余 %d 项在主窗口查看", rest), fmt.Sprintf("%d more in main window", rest)),
			BadgeTone: "neutral",
		})
	}
	return UIBlock{
		Type:   "list",
		ID:     "pop-more-subscriptions",
		Title:  tr(en, fmt.Sprintf("其余订阅（%d）", len(overflow)), fmt.Sprintf("More (%d)", len(overflow))),
		Layout: "compact",
		Rows:   rows,
	}
}

func selectPopoverMetricCards(cards []UIMetricItem, st store.State, limit int) []UIMetricItem {
	selected, _ := partitionPopoverMetricCards(cards, st, limit)
	return selected
}

func partitionPopoverMetricCards(cards []UIMetricItem, st store.State, limit int) ([]UIMetricItem, []UIMetricItem) {
	return partitionPopoverMetricCardsWithPromote(cards, st, limit, st.Factory.FollowMode == store.FactoryFollowManual)
}

func partitionPopoverMetricCardsWithPromote(cards []UIMetricItem, st store.State, limit int, promoteFactory bool) ([]UIMetricItem, []UIMetricItem) {
	if len(cards) <= limit {
		return cards, nil
	}
	type ranked struct {
		item UIMetricItem
		tier int
		idx  int
	}
	isFocusedCard := func(item UIMetricItem) bool {
		switch st.Focus.Kind {
		case "codex":
			return strings.HasPrefix(item.ID, "card-codex")
		case "local":
			return st.Focus.LocalID != "" && strings.HasPrefix(item.ID, "card-local-"+st.Focus.LocalID)
		case "provider", "credential":
			return st.Focus.ProviderID != "" && strings.HasPrefix(item.ID, "card-provider-"+st.Focus.ProviderID)
		}
		return false
	}
	items := make([]ranked, 0, len(cards))
	for i, c := range cards {
		tier := 3
		if isFocusedCard(c) || (promoteFactory && c.ID == "card-local-"+store.FactoryLocalID) {
			tier = 0
		} else if c.Tone == "critical" || c.BadgeTone == "critical" {
			tier = 1
		} else if c.Tone == "warning" || c.BadgeTone == "warning" {
			tier = 2
		}
		items = append(items, ranked{item: c, tier: tier, idx: i})
	}
	// Stable selection by priority tier while preserving original order within each tier.
	for i := 1; i < len(items); i++ {
		cur := items[i]
		j := i - 1
		for j >= 0 && items[j].tier > cur.tier {
			items[j+1] = items[j]
			j--
		}
		items[j+1] = cur
	}
	// In a 2x2 popover grid, avoid pairing a tall ring card next to a short numeric card on
	// the same horizontal row whenever both morphologies have >= 2 cards: place the top 2
	// ring cards on Row 1 and the top 2 numeric cards on Row 2 for balanced height & centering.
	if limit == 4 {
		var ringRanked, otherRanked []ranked
		for _, it := range items {
			if len(it.item.Rings) > 0 {
				ringRanked = append(ringRanked, it)
			} else {
				otherRanked = append(otherRanked, it)
			}
		}
		if len(ringRanked) >= 2 && len(otherRanked) >= 2 {
			selected := []UIMetricItem{
				ringRanked[0].item, ringRanked[1].item,
				otherRanked[0].item, otherRanked[1].item,
			}
			overflow := make([]UIMetricItem, 0, len(items)-4)
			for _, it := range ringRanked[2:] {
				overflow = append(overflow, it.item)
			}
			for _, it := range otherRanked[2:] {
				overflow = append(overflow, it.item)
			}
			return selected, overflow
		}
	}

	selected := make([]UIMetricItem, 0, limit)
	for i := 0; i < limit; i++ {
		selected = append(selected, items[i].item)
	}
	overflow := make([]UIMetricItem, 0, len(items)-limit)
	for i := limit; i < len(items); i++ {
		overflow = append(overflow, items[i].item)
	}
	return selected, overflow
}

func countSwitchableFocusTargets(st store.State, opts Options) int {
	n := 0
	if opts.EnableCodex && isCodexVisible(st.Codex) {
		n++
	}
	n += len(visibleLocalSubscriptions(st, opts, false))
	for _, p := range st.Providers {
		if providerHasEnabledCredential(p) {
			n++
		}
	}
	return n
}

// MARK: - Menu Bar Payload (`menubar.render` & `host.menubar.push`)

func (e *Engine) RenderMenuBar() MenuBarPayload {
	if e.refreshFactoryLocalActive(false) {
		e.pushBadgeIfChanged()
		e.invalidateUI("all", false)
	}
	e.mu.RLock()
	st := e.displayStateSummaryLocked()
	opts := e.options
	en := isEnglishLocale(e.locale)
	e.mu.RUnlock()

	if st.Focus.Kind == "provider" || st.Focus.Kind == "credential" {
		if p := resolveFocusedProvider(st); p != nil {
			return renderProviderMenuBar(*p, en)
		}
	}
	fView := resolveFactoryView(st, opts, en)
	locals := visibleLocalSubscriptions(st, opts, en)
	if st.Focus.Kind == "local" {
		for _, ls := range locals {
			if ls.ID == st.Focus.LocalID {
				return menuForSubscription(ls, fView.FollowingActive, en)
			}
		}
	}
	if st.Focus.Kind == "codex" && opts.EnableCodex && isCodexVisible(st.Codex) {
		return renderCodexMenuBar(st.Codex, en)
	}

	if opts.EnableCodex && isCodexVisible(st.Codex) {
		return renderCodexMenuBar(st.Codex, en)
	}
	if len(locals) > 0 {
		return menuForSubscription(locals[0], fView.FollowingActive, en)
	}
	for _, p := range st.Providers {
		if providerHasEnabledCredential(p) {
			return renderProviderMenuBar(p, en)
		}
	}

	return MenuBarPayload{
		PluginID:       PluginID,
		PluginName:     pluginTitle(en),
		Symbol:         "key.horizontal",
		CompactText:    "—",
		StandardText:   pluginTitle(en),
		DetailedText:   tr(en, "暂无可用额度", "No quotas"),
		Tone:           "neutral",
		Tooltip:        pluginTitle(en),
		NeedsAttention: false,
	}
}

func renderCodexMenuBar(cx store.CodexSnapshot, en bool) MenuBarPayload {
	var weeklyFrac, fiveHourFrac *float64
	if cx.SevenDayPercent != nil {
		weeklyFrac = floatPtr(*cx.SevenDayPercent / 100.0)
	}
	if cx.FiveHourPercent != nil {
		fiveHourFrac = floatPtr(*cx.FiveHourPercent / 100.0)
	}
	primaryFrac := weeklyFrac
	if primaryFrac == nil {
		primaryFrac = fiveHourFrac
	}

	codexName := codexDisplayName(cx.PlanType)
	compact := "—"
	standard := "Codex —"
	detailed := codexName + " —"
	tipBody := "—"
	if cx.SevenDayPercent != nil {
		compact = formatPercent(*cx.SevenDayPercent)
		standard = fmt.Sprintf("Codex %s %s", tr(en, "周", "7D"), compact)
		if cx.FiveHourPercent != nil {
			tipBody = fmt.Sprintf("%s %s · 5H %s", tr(en, "周", "7D"), compact, formatPercent(*cx.FiveHourPercent))
			detailed = codexName + " " + tipBody
		} else {
			tipBody = fmt.Sprintf("%s %s", tr(en, "周", "7D"), compact)
			detailed = codexName + " " + tipBody
		}
	} else if cx.FiveHourPercent != nil {
		compact = formatPercent(*cx.FiveHourPercent)
		tipBody = "5H " + compact
		standard = "Codex " + tipBody
		detailed = codexName + " " + tipBody
	}

	return MenuBarPayload{
		PluginID:               PluginID,
		PluginName:             pluginTitle(en),
		Symbol:                 "chevron.left.forwardslash.chevron.right",
		CompactText:            compact,
		StandardText:           standard,
		DetailedText:           detailed,
		GaugeFraction:          primaryFrac,
		SecondaryGaugeFraction: fiveHourFrac,
		Tone:                   menuBarToneForFraction(primaryFrac),
		Tooltip:                fmt.Sprintf("%s · %s\n%s", pluginTitle(en), codexName, tipBody),
		NeedsAttention:         primaryFrac != nil && *primaryFrac < 0.15,
	}
}

func menuForSubscription(ls store.LocalSubSnapshot, factoryActive bool, en bool) MenuBarPayload {
	if ls.ID == store.FactoryLocalID {
		return factoryMenuBar(ls, factoryActive, en)
	}
	return renderLocalSubMenuBar(ls, en)
}

func renderLocalSubMenuBar(ls store.LocalSubSnapshot, en bool) MenuBarPayload {
	shortName := truncateRunes(ls.Name, 12)
	frac := fractionFromQuota(ls.Quotas)
	primary := mostConstrainedMetric(ls.Quotas)
	var secondaryFrac *float64
	if primary != nil && primary.Kind == store.QuotaKindPercent && primary.Window != "fiveHour" {
		for _, q := range ls.Quotas {
			if q.Kind == store.QuotaKindPercent && q.Window == "fiveHour" {
				secondaryFrac = floatPtr(q.Amount / 100.0)
				break
			}
		}
	}

	compact := "—"
	standard := shortName + " —"
	detailed := ls.Name + " —"
	if primary != nil {
		if primary.Kind == store.QuotaKindPercent {
			compact = formatPercent(primary.Amount)
		} else {
			compact = formatQuotaCompactLocalized(*primary, en)
		}
		standard = shortName + " " + formatQuotaCompactLocalized(*primary, en)
		detailed = fmt.Sprintf("%s %s", ls.Name, formatQuotaListLocalized(ls.Quotas, en))
	}

	sym := ls.Symbol
	if sym == "" {
		sym = "key.horizontal"
	}
	return MenuBarPayload{
		PluginID:               PluginID,
		PluginName:             pluginTitle(en),
		Symbol:                 sym,
		CompactText:            compact,
		StandardText:           standard,
		DetailedText:           detailed,
		GaugeFraction:          frac,
		SecondaryGaugeFraction: secondaryFrac,
		Tone:                   menuBarToneForFraction(frac),
		Tooltip:                fmt.Sprintf("%s · %s\n%s", pluginTitle(en), ls.Name, emptyFallback(formatQuotaListLocalized(ls.Quotas, en), "—")),
		NeedsAttention:         frac != nil && *frac < 0.15,
	}
}

// ComputeBadge counts visible subscriptions/services needing attention for the sidebar badge.
func (e *Engine) ComputeBadge() *BadgePayload {
	e.mu.RLock()
	st := e.displayStateSummaryLocked()
	enableCodex := e.options.EnableCodex
	opts := e.options
	e.mu.RUnlock()

	issues := 0
	threshold := quotaThreshold(st)
	if enableCodex && isCodexVisible(st.Codex) {
		if frac := codexPrimaryFraction(st.Codex); frac != nil && *frac < threshold {
			issues++
		}
	}
	for _, ls := range visibleLocalSubscriptions(st, opts, false) {
		if frac := fractionFromQuota(ls.Quotas); frac != nil && *frac < threshold {
			issues++
		}
	}
	for _, p := range st.Providers {
		if agg := AggregateProvider(p); providerAlert(p, agg, threshold) {
			issues++
		}
	}
	if issues == 0 {
		return nil
	}
	return &BadgePayload{
		Count: intPtr(issues),
		Tone:  "warning",
	}
}

// MARK: - Presentation Helpers

func isProviderFocused(focus store.FocusTarget, providerID string) bool {
	if providerID == "" {
		return false
	}
	return (focus.Kind == "provider" || focus.Kind == "credential") && focus.ProviderID == providerID
}

func resolveFocusedProvider(st store.State) *store.ProviderRecord {
	if st.Focus.Kind != "provider" && st.Focus.Kind != "credential" {
		return nil
	}
	idx := st.FindProviderByID(st.Focus.ProviderID)
	if idx < 0 {
		return nil
	}
	p := st.Providers[idx]
	return &p
}

func renderProviderMenuBar(p store.ProviderRecord, en bool) MenuBarPayload {
	agg := AggregateProviderLocalized(p, en)
	shortName := truncateRunes(p.Name, 10)

	if len(p.Credentials) == 0 {
		return MenuBarPayload{
			PluginID:       PluginID,
			PluginName:     pluginTitle(en),
			Symbol:         "key.horizontal",
			CompactText:    "—",
			StandardText:   shortName + tr(en, " 无 Key", " No keys"),
			DetailedText:   p.Name + tr(en, " 未添加 Key", " No keys"),
			Tone:           "warning",
			Tooltip:        fmt.Sprintf("%s · %s\n%s", pluginTitle(en), p.Name, tr(en, "未添加 Key", "No API keys")),
			NeedsAttention: true,
		}
	}
	if agg.EnabledCount == 0 {
		return MenuBarPayload{
			PluginID:       PluginID,
			PluginName:     pluginTitle(en),
			Symbol:         "key.horizontal",
			CompactText:    tr(en, "停用", "Off"),
			StandardText:   shortName + tr(en, " 停用", " Off"),
			DetailedText:   p.Name + tr(en, " 已停用", " Disabled"),
			Tone:           "warning",
			Tooltip:        fmt.Sprintf("%s · %s\n%s", pluginTitle(en), p.Name, tr(en, fmt.Sprintf("%d 把 Key 已停用", len(p.Credentials)), fmt.Sprintf("%d keys disabled", len(p.Credentials)))),
			NeedsAttention: true,
		}
	}

	primary := mostConstrainedMetric(agg.CombinedQuotas)
	var secondaryFrac *float64
	if primary != nil && primary.Kind == store.QuotaKindPercent && primary.Window != "fiveHour" {
		for _, q := range agg.CombinedQuotas {
			if q.Kind == store.QuotaKindPercent && q.Window == "fiveHour" {
				secondaryFrac = floatPtr(q.Amount / 100.0)
				break
			}
		}
	}

	compact := "—"
	standard := shortName + " " + emptyFallback(agg.Summary, "—")
	detailed := p.Name + " · " + emptyFallback(agg.Summary, "—")
	if primary != nil {
		if primary.Kind == store.QuotaKindPercent {
			compact = formatPercent(primary.Amount)
		} else {
			compact = formatQuotaCompactLocalized(*primary, en)
		}
		standard = shortName + " " + formatQuotaCompactLocalized(*primary, en)
		fullQuota := formatQuotaListLocalized(agg.CombinedQuotas, en)
		if agg.EnabledCount >= 2 {
			if agg.IsSharedQuota {
				detailed = fmt.Sprintf("%s %s · %s", p.Name, fullQuota, tr(en, "共享", "Shared"))
			} else {
				detailed = fmt.Sprintf("%s %s · %d Key", p.Name, fullQuota, agg.EnabledCount)
			}
		} else {
			detailed = fmt.Sprintf("%s %s", p.Name, fullQuota)
		}
	} else if agg.HasAttention {
		compact = "!"
	}

	tone := menuBarToneForFraction(agg.Fraction)
	if agg.HasAttention && tone != "critical" {
		tone = "warning"
	}

	var tipLines []string
	if len(p.Credentials) >= 2 {
		keyMeta := tr(en, fmt.Sprintf("%d 把 Key", len(p.Credentials)), fmt.Sprintf("%d keys", len(p.Credentials)))
		if agg.IsSharedQuota {
			keyMeta = tr(en, fmt.Sprintf("%d 把 Key · 共享额度", len(p.Credentials)), fmt.Sprintf("%d keys · shared", len(p.Credentials)))
		}
		tipLines = append(tipLines, fmt.Sprintf("%s · %s (%s)", pluginTitle(en), p.Name, keyMeta))
		tipLines = append(tipLines, emptyFallback(agg.Summary, "—"))
		for i, c := range p.Credentials {
			if i >= 8 {
				tipLines = append(tipLines, tr(en, fmt.Sprintf("…共 %d 把 Key", len(p.Credentials)), fmt.Sprintf("…%d keys total", len(p.Credentials))))
				break
			}
			lineVal := formatQuotaListLocalized(c.Quotas, en)
			if !c.Enabled {
				lineVal = tr(en, "已停用", "Disabled")
			} else if lineVal == "" {
				lineVal = emptyFallback(c.ConnectionError, emptyFallback(c.QuotaError, "—"))
			}
			tipLines = append(tipLines, fmt.Sprintf("%s: %s", c.Label, lineVal))
		}
	} else {
		c := p.Credentials[0]
		tipLines = append(tipLines, fmt.Sprintf("%s · %s", pluginTitle(en), p.Name))
		tipLines = append(tipLines, emptyFallback(formatQuotaListLocalized(c.Quotas, en), emptyFallback(c.ConnectionError, emptyFallback(c.QuotaError, "—"))))
	}

	return MenuBarPayload{
		PluginID:               PluginID,
		PluginName:             pluginTitle(en),
		Symbol:                 "key.horizontal",
		CompactText:            compact,
		StandardText:           standard,
		DetailedText:           detailed,
		GaugeFraction:          agg.Fraction,
		SecondaryGaugeFraction: secondaryFrac,
		Tone:                   tone,
		Tooltip:                strings.Join(tipLines, "\n"),
		NeedsAttention:         agg.HasAttention,
	}
}

func codexPrimaryFraction(cx store.CodexSnapshot) *float64 {
	if cx.Status != "available" {
		return nil
	}
	if cx.SevenDayPercent != nil {
		return floatPtr(*cx.SevenDayPercent / 100.0)
	}
	if cx.FiveHourPercent != nil {
		return floatPtr(*cx.FiveHourPercent / 100.0)
	}
	return nil
}

func optionalSuffix(prefix, val, suffix string) string {
	if strings.TrimSpace(val) == "" {
		return ""
	}
	return prefix + val + suffix
}

func emptyFallback(val, fallback string) string {
	if strings.TrimSpace(val) == "" {
		return fallback
	}
	return val
}

func truncateRunes(s string, maxLen int) string {
	r := []rune(s)
	if len(r) <= maxLen {
		return s
	}
	return string(r[:maxLen]) + "…"
}

func runeDisplayWidth(r rune) int {
	if r <= 0x7f || r == '·' || r == '•' || r == '…' || r == '°' {
		return 1
	}
	return 2
}

// truncateDisplayWidth truncates by visual column width (ASCII/middle-dot = 1 unit, CJK/wide = 2 units)
// matching plugin-visual-spec §4.2 (<= 8 CJK / <= 16 ASCII) so narrow popover cards avoid
// unnecessary truncation of concise ASCII names while still protecting against overflow.
func truncateDisplayWidth(s string, maxUnits int) string {
	if maxUnits <= 0 {
		return ""
	}
	total := 0
	for _, r := range s {
		total += runeDisplayWidth(r)
	}
	if total <= maxUnits {
		return s
	}
	used := 0
	var b strings.Builder
	for _, r := range s {
		w := runeDisplayWidth(r)
		if used+w > maxUnits {
			break
		}
		b.WriteRune(r)
		used += w
	}
	return b.String() + "…"
}
