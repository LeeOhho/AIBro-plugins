package service

import (
	"fmt"
	"math"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

// MARK: - Declarative Main Page (`page.render`) — 100% Pure Card Components (Zero Hero, Zero Lists)

func (e *Engine) RenderPage() PageDocument {
	e.mu.RLock()
	st := cloneState(e.state)
	opts := e.options
	supportsRings := e.hostCapabilities["ui.rings"]
	supportsBentoTitles := e.hostCapabilities["ui.bentoMetrics"]
	var bannerCopy *statusBanner
	if e.banner != nil {
		b := *e.banner
		bannerCopy = &b
	}
	isRefreshing := e.refreshing || e.codexBusy || len(e.busyCredIDs) > 0
	lastUpdated := e.lastUpdated
	e.mu.RUnlock()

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
				Title: "知道了",
				Style: "quiet",
			},
		})
	}

	// 1. Primary Bento Small-Card Grid (auto-detected local subscriptions that have readable quota + merged API cards)
	topCards, periodGroups := buildSubscriptionCards(st, opts, supportsRings, false)

	if len(topCards) > 0 {
		blocks = append(blocks, buildPageSubscriptionBlocks(topCards, supportsRings)...)
	}

	// 2. Multi-Period Small-Card Grids (e.g. openkodo: 5H 100% | 周 52% | 月 81% — zero vertical bars!)
	//    When host supports ui.rings, multi-period providers already sit inside topCards as 1 multi-ring card.
	blocks = append(blocks, periodGroups...)

	// 3. Optional Per-Key Breakdown Grids (default COLLAPSED so 1 URL = 1 merged card!
	//    Shown ONLY when the user explicitly toggles breakdown in 「管理」.)
	breakdownCount := 0
	for _, p := range st.Providers {
		if len(p.Credentials) < 2 || !p.ShowKeyBreakdown {
			continue
		}
		if breakdownCount >= 4 {
			break
		}
		keyCards := make([]UIMetricItem, 0, min(len(p.Credentials), 8))
		for i, c := range p.Credentials {
			if i >= 8 {
				break
			}
			keyCards = append(keyCards, buildCredentialSmallCard(p, c, st.Focus, supportsRings, !supportsBentoTitles))
		}
		blocks = append(blocks, UIBlock{
			Type:  "metrics",
			ID:    "provider-key-cards-" + p.ID,
			Title: fmt.Sprintf("%s · %d 把 Key 明细", p.Name, len(p.Credentials)),
			Style: "bento",
			Items: keyCards,
		})
		breakdownCount++
	}

	// 4. Empty onboarding card when user has neither detected local subscriptions nor custom API services
	if len(topCards) == 0 && len(periodGroups) == 0 && len(st.Providers) == 0 {
		blocks = append(blocks, UIBlock{
			Type:        "empty",
			ID:          "api-empty",
			SystemImage: "key.horizontal",
			Title:       "暂无可用订阅额度",
			Message:     "登录本机 AI 工具后将自动只读探测额度；也可点击右上角「新增」录入自定义 API 服务。",
			Action:      addProviderAction("添加 API 服务", "primary"),
		})
	}

	// Header Actions (max 4, compact space-free titles so buttons NEVER wrap onto 2 lines!)
	headerActions := []UIAction{
		*addProviderAction("新增", "primary"),
	}
	if len(st.Providers) > 0 {
		headerActions = append(headerActions,
			*headerAddKeysAction(st.Providers),
			*headerManageSubscriptionAction(st, opts),
		)
	} else if countSwitchableFocusTargets(st, opts) >= 2 {
		headerActions = append(headerActions, *headerManageSubscriptionAction(st, opts))
	}
	headerActions = append(headerActions, UIAction{
		ID:          "refresh.all",
		Title:       "刷新",
		SystemImage: "arrow.clockwise",
		Style:       "secondary",
	})

	refreshedISO := ""
	if !lastUpdated.IsZero() {
		refreshedISO = lastUpdated.UTC().Format(time.RFC3339)
	}

	return PageDocument{
		Title:         PluginName,
		Subtitle:      buildPageSubtitle(st, opts, isRefreshing),
		HeaderActions: headerActions,
		Blocks:        blocks,
		RefreshedAt:   refreshedISO,
	}
}

// buildSubscriptionCards splits subscriptions cleanly into:
// - metricCards: 3-column (page) / 2-column (popover) Bento small metric cards (money/points/single-window/rings)
// - barCards: compact vertical bar-matrix cards for multi-period subscriptions (5H/日/周/月) on hosts without ui.rings
func buildSubscriptionCards(
	st store.State,
	opts Options,
	supportsRings bool,
	compact bool,
) ([]UIMetricItem, []UIBlock) {
	metricCards := make([]UIMetricItem, 0, 8)
	barCards := make([]UIBlock, 0, 4)

	if opts.EnableCodex {
		metricCards = append(metricCards, buildCodexSmallCards(st, supportsRings, compact)...)
	}
	if opts.EnableLocalAutoDetect {
		for _, ls := range st.LocalSubs {
			mItems, barBlock := buildLocalSubCardRepresentation(ls, st.Focus, supportsRings, compact)
			metricCards = append(metricCards, mItems...)
			if barBlock != nil {
				barCards = append(barCards, *barBlock)
			}
		}
	}

	for _, p := range st.Providers {
		mItems, barBlock := buildProviderCardRepresentation(p, st.Focus, supportsRings, compact)
		metricCards = append(metricCards, mItems...)
		if barBlock != nil {
			barCards = append(barCards, *barBlock)
		}
	}

	return metricCards, barCards
}

func isCodexVisible(cx store.CodexSnapshot) bool {
	return cx.Status == "available" && (cx.FiveHourPercent != nil || cx.SevenDayPercent != nil)
}

func isLocalSubVisible(ls store.LocalSubSnapshot) bool {
	return ls.Status == "available" && len(ls.Quotas) > 0
}

func buildCodexSmallCards(st store.State, supportsRings bool, compact bool) []UIMetricItem {
	cx := st.Codex
	if !isCodexVisible(cx) {
		// Auto-hide when not logged in or quota cannot be probed (zero placeholder clutter).
		return nil
	}
	isFocused := st.Focus.Kind == "codex"

	codexQuotas := codexQuotaItems(cx)
	if supportsRings && len(codexQuotas) > 0 {
		primaryFrac := codexPrimaryFraction(cx)
		primaryVal := "—"
		if cx.SevenDayPercent != nil {
			primaryVal = formatPercent(*cx.SevenDayPercent)
		} else if cx.FiveHourPercent != nil {
			primaryVal = formatPercent(*cx.FiveHourPercent)
		}
		var detailParts []string
		if !compact && cx.MaskedEmail != "" {
			detailParts = append(detailParts, cx.MaskedEmail)
		}
		if r := formatResetClock(cx.SevenDayResetAt); r != "" {
			detailParts = append(detailParts, r)
		} else if r := formatResetClock(cx.FiveHourResetAt); r != "" {
			detailParts = append(detailParts, r)
		}
		if len(detailParts) == 0 && cx.MaskedEmail != "" {
			detailParts = append(detailParts, cx.MaskedEmail)
		}
		return []UIMetricItem{{
			ID:        "card-codex-rings",
			Label:     "Codex",
			Value:     primaryVal,
			Detail:    strings.Join(detailParts, " · "),
			Tone:      uiToneForFraction(primaryFrac),
			Symbol:    "chevron.left.forwardslash.chevron.right",
			Badge:     codexFocusBadge(isFocused),
			BadgeTone: "accent",
			Rings:     buildRingsForQuotas("codex", codexQuotas),
		}}
	}

	var out []UIMetricItem
	if cx.FiveHourPercent != nil {
		f := floatPtr(*cx.FiveHourPercent / 100.0)
		detail := emptyFallback(formatResetClock(cx.FiveHourResetAt), emptyFallback(cx.MaskedEmail, "5 小时滚动窗口"))
		item := UIMetricItem{
			ID:       "card-codex-5h",
			Label:    "Codex · 5H",
			Value:    formatPercent(*cx.FiveHourPercent),
			Detail:   detail,
			Progress: f,
			Tone:     uiToneForFraction(f),
			Symbol:   "chevron.left.forwardslash.chevron.right",
		}
		if hasSparklineVariation(cx.HistoryFiveHour) {
			item.Sparkline = cx.HistoryFiveHour
		}
		out = append(out, item)
	}
	if cx.SevenDayPercent != nil {
		f := floatPtr(*cx.SevenDayPercent / 100.0)
		var detailParts []string
		if !compact && cx.MaskedEmail != "" {
			detailParts = append(detailParts, cx.MaskedEmail)
		}
		if r := formatResetClock(cx.SevenDayResetAt); r != "" {
			detailParts = append(detailParts, r)
		}
		if len(detailParts) == 0 {
			detailParts = append(detailParts, "每周滚动窗口")
		}
		item := UIMetricItem{
			ID:        "card-codex-7d",
			Label:     "Codex · 周剩",
			Value:     formatPercent(*cx.SevenDayPercent),
			Detail:    strings.Join(detailParts, " · "),
			Progress:  f,
			Tone:      uiToneForFraction(f),
			Symbol:    "chevron.left.forwardslash.chevron.right",
			Badge:     codexFocusBadge(isFocused),
			BadgeTone: "accent",
		}
		if hasSparklineVariation(cx.HistorySevenDay) {
			item.Sparkline = cx.HistorySevenDay
		}
		out = append(out, item)
	}
	if len(out) == 0 {
		out = append(out, UIMetricItem{
			ID:        "card-codex-empty",
			Label:     "Codex",
			Value:     "已连接",
			Detail:    emptyFallback(cx.MaskedEmail, "暂无周期读数"),
			Tone:      "success",
			Symbol:    "chevron.left.forwardslash.chevron.right",
			Badge:     codexFocusBadge(isFocused),
			BadgeTone: "accent",
		})
	}
	return out
}

func codexFocusBadge(isFocused bool) string {
	if isFocused {
		return "盯盘"
	}
	return ""
}

func codexBadgeText(isFocused bool, status string) string {
	if isFocused {
		return "盯盘"
	}
	switch status {
	case "signedOut":
		return "未登录"
	case "applicationMissing":
		return "未安装"
	default:
		return ""
	}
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
	supportsRings bool,
	compact bool,
) ([]UIMetricItem, *UIBlock) {
	if !isLocalSubVisible(ls) {
		return nil, nil
	}
	isFocused := focus.Kind == "local" && focus.LocalID == ls.ID
	periodic := extractPeriodicQuotas(ls.Quotas)
	numeric := extractNumericQuotas(ls.Quotas)
	frac := fractionFromQuota(ls.Quotas)

	badge := "正常"
	badgeTone := "success"
	if isFocused {
		badge = "盯盘"
		badgeTone = "accent"
	} else if frac != nil && *frac < 0.15 {
		badge = "告急"
		badgeTone = "critical"
	} else if frac != nil && *frac < 0.40 {
		badge = "偏低"
		badgeTone = "warning"
	} else if p := strings.TrimSpace(ls.Plan); p != "" && len([]rune(p)) <= 8 {
		badge = p
		badgeTone = "neutral"
	}

	var detailParts []string
	if r := firstPeriodicResetClock(ls.Quotas); r != "" {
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

	// Periodic windows -> ring gauge card (or multi-card on older hosts; ZERO vertical bars!)
	if len(periodic) >= 2 {
		if supportsRings {
			val := formatPercent(mostConstrainedPercent(periodic))
			if len(numeric) > 0 {
				val = formatQuotaList(numeric)
			}
			return []UIMetricItem{{
				ID:        "card-local-" + ls.ID,
				Label:     ls.Name,
				Value:     val,
				Detail:    detail,
				Tone:      uiToneForFraction(frac),
				Symbol:    sym,
				Badge:     badge,
				BadgeTone: badgeTone,
				Rings:     buildRingsForQuotas("local-"+ls.ID, periodic),
			}}, nil
		}
		if compact {
			val := formatPercent(mostConstrainedPercent(periodic))
			if len(numeric) > 0 {
				val = formatQuotaList(numeric)
			}
			var wParts []string
			for _, q := range periodic {
				wParts = append(wParts, fmt.Sprintf("%s %s", windowShortLabel(q.Window), formatPercent(q.Amount)))
			}
			return []UIMetricItem{{
				ID:        "card-local-" + ls.ID,
				Label:     ls.Name,
				Value:     val,
				Detail:    strings.Join(wParts, " · "),
				Progress:  frac,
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
			wDetail := formatResetClock(q.ResetAt)
			cBadge, cBadgeTone := "", ""
			if idx == 0 {
				cBadge, cBadgeTone = badge, badgeTone
			}
			periodCards = append(periodCards, UIMetricItem{
				ID:        fmt.Sprintf("lcard-%s-%s", ls.ID, emptyWindowID(q.Window)),
				Label:     fmt.Sprintf("%s · %s", ls.Name, windowShortLabel(q.Window)),
				Value:     formatPercent(q.Amount),
				Detail:    wDetail,
				Progress:  &fCopy,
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
				Value:     formatQuotaList(numeric),
				Detail:    detail,
				Tone:      "success",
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
			val = formatQuotaList(numeric)
		}
		item := UIMetricItem{
			ID:        "card-local-" + ls.ID,
			Label:     ls.Name,
			Value:     val,
			Detail:    detail,
			Tone:      uiToneForFraction(&fCopy),
			Symbol:    sym,
			Badge:     badge,
			BadgeTone: badgeTone,
		}
		if supportsRings {
			item.Rings = buildRingsForQuotas("local-"+ls.ID, periodic)
		} else {
			item.Progress = &fCopy
		}
		return []UIMetricItem{item}, nil
	}

	// Pure numeric / credits balance -> clean centered numeric Bento card (ZERO progress bar!)
	return []UIMetricItem{{
		ID:        "card-local-" + ls.ID,
		Label:     ls.Name,
		Value:     formatQuotaList(numeric),
		Detail:    detail,
		Tone:      "success",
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
	supportsRings bool,
	compact bool,
) ([]UIMetricItem, *UIBlock) {
	agg := AggregateProvider(p)
	isFocused := isProviderFocused(focus, p.ID)
	label := p.Name
	if isFocused {
		label += " · 盯盘"
	}

	badge, badgeTone := providerCardBadge(p, agg, isFocused)
	detail := buildProviderCardDetail(p, agg, compact, badge)
	periodic := extractPeriodicQuotas(agg.CombinedQuotas)
	numeric := extractNumericQuotas(agg.CombinedQuotas)

	// Case 1: Multi-period windows (>= 2 windows like openkodo 5H / 周 / 月)
	if len(periodic) >= 2 {
		if supportsRings {
			val := formatPercent(mostConstrainedPercent(periodic))
			if len(numeric) > 0 {
				val = formatQuotaList(numeric)
			}
			tone := uiToneForFraction(agg.Fraction)
			if agg.HasAttention && tone != "critical" {
				tone = "warning"
			}
			return []UIMetricItem{{
				ID:        "card-provider-" + p.ID,
				Label:     p.Name,
				Value:     val,
				Detail:    detail,
				Tone:      tone,
				Symbol:    "gauge.with.dots.needle.67percent",
				Badge:     badge,
				BadgeTone: badgeTone,
				Rings:     buildRingsForQuotas("p-"+p.ID, periodic),
			}}, nil
		}

		// Host without ui.rings (NEVER use vertical bars!):
		// - Main page: crisp 3-column numeric small cards (e.g. openkodo · 5H 100% | 周 52% | 月 81%)
		// - Compact popover: single compact card showing primary constrained % + all windows in detail
		if compact {
			val := formatPercent(mostConstrainedPercent(periodic))
			if len(numeric) > 0 {
				val = formatQuotaList(numeric)
			}
			var wParts []string
			for _, q := range periodic {
				wParts = append(wParts, fmt.Sprintf("%s %s", windowShortLabel(q.Window), formatPercent(q.Amount)))
			}
			tone := uiToneForFraction(agg.Fraction)
			if agg.HasAttention && tone != "critical" {
				tone = "warning"
			}
			return []UIMetricItem{{
				ID:        "card-provider-" + p.ID,
				Label:     p.Name,
				Value:     val,
				Detail:    strings.Join(wParts, " · "),
				Progress:  agg.Fraction,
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
			wDetail := periodWindowDescription(q.Window)
			if r := formatResetClock(q.ResetAt); r != "" {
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
				Label:     fmt.Sprintf("%s · %s", p.Name, windowShortLabel(q.Window)),
				Value:     formatPercent(q.Amount),
				Detail:    wDetail,
				Progress:  &fCopy,
				Tone:      uiToneForFraction(&fCopy),
				Symbol:    "gauge.with.dots.needle.67percent",
				Badge:     cardBadge,
				BadgeTone: cardBadgeTone,
			})
		}
		periodBlock := &UIBlock{
			Type:  "metrics",
			ID:    "card-periods-" + p.ID,
			Title: label,
			Style: "bento",
			Items: periodCards,
		}
		// If the service ALSO has a monetary/points balance alongside periodic windows, keep its pure numeric card too!
		if len(numeric) > 0 {
			return []UIMetricItem{{
				ID:        "card-provider-money-" + p.ID,
				Label:     p.Name,
				Value:     formatQuotaList(numeric),
				Detail:    detail,
				Tone:      "success",
				Symbol:    providerNumericSymbol(numeric),
				Badge:     badge,
				BadgeTone: badgeTone,
			}}, periodBlock
		}
		return nil, periodBlock
	}

	// Case 2: Single periodic window (e.g. only 5H or only 周)
	if len(periodic) == 1 && len(numeric) == 0 {
		q := periodic[0]
		f := floatPtr(q.Amount / 100.0)
		tone := uiToneForFraction(f)
		if agg.HasAttention && tone != "critical" {
			tone = "warning"
		}
		item := UIMetricItem{
			ID:        "card-provider-" + p.ID,
			Label:     fmt.Sprintf("%s · %s", p.Name, windowShortLabel(q.Window)),
			Value:     formatPercent(q.Amount),
			Detail:    detail,
			Tone:      tone,
			Symbol:    "gauge.with.dots.needle.67percent",
			Badge:     badge,
			BadgeTone: badgeTone,
		}
		if supportsRings {
			item.Rings = buildRingsForQuotas("p-"+p.ID, periodic)
		} else {
			item.Progress = f
		}
		return []UIMetricItem{item}, nil
	}

	// Case 3: Monetary / points / quantity / status -> pure numeric small metric card (ZERO horizontal bar!)
	tone := "neutral"
	if agg.HasAttention {
		tone = "warning"
	} else if len(numeric) > 0 {
		tone = "success"
	}
	return []UIMetricItem{{
		ID:        "card-provider-" + p.ID,
		Label:     p.Name,
		Value:     agg.Summary,
		Detail:    detail,
		Tone:      tone,
		Symbol:    providerNumericSymbol(numeric),
		Badge:     badge,
		BadgeTone: badgeTone,
	}}, nil
}

func periodWindowDescription(w string) string {
	switch w {
	case "fiveHour":
		return "5 小时滚动额度"
	case "daily":
		return "每日滚动额度"
	case "sevenDay":
		return "7 天滚动额度"
	case "monthly":
		return "月度总额度"
	default:
		return "周期剩余额度"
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

func providerCardBadge(p store.ProviderRecord, agg ProviderAggregation, isFocused bool) (string, string) {
	if isFocused {
		return "盯盘", "accent"
	}
	if len(p.Credentials) >= 2 {
		if agg.EnabledCount == 0 {
			return "已停用", "neutral"
		}
		if agg.HasAttention {
			return "需关注", "warning"
		}
		return fmt.Sprintf("%d 把 Key", len(p.Credentials)), "neutral"
	}
	if len(p.Credentials) == 1 {
		c := p.Credentials[0]
		if !c.Enabled {
			return "已停用", "neutral"
		}
		if c.ConnectionState == "failed" || c.QuotaError != "" {
			return "异常", "warning"
		}
		if c.ConnectionState == "connected" {
			return "正常", "success"
		}
	}
	return "", ""
}

func buildProviderCardDetail(p store.ProviderRecord, agg ProviderAggregation, compact bool, badge string) string {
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
		} else if r := firstPeriodicResetClock(c.Quotas); r != "" {
			parts = append(parts, r)
		}
		if !compact {
			if t := formatShortClock(c.LastCheckedAt); t != "" {
				parts = append(parts, t)
			}
		}
		return strings.Join(parts, " · ")
	}

	var parts []string
	if agg.EnabledCount == 0 {
		if badge != "已停用" {
			parts = append(parts, "已停用")
		}
	} else if agg.EnabledCount < len(p.Credentials) {
		parts = append(parts, fmt.Sprintf("%d/%d 启用", agg.EnabledCount, len(p.Credentials)))
	} else if keyCountBadge := fmt.Sprintf("%d 把 Key", len(p.Credentials)); badge != keyCountBadge {
		parts = append(parts, keyCountBadge)
	}
	if !compact {
		if t := latestCheckedClock(p.Credentials); t != "" {
			parts = append(parts, t)
		}
	}
	return strings.Join(parts, " · ")
}

func firstPeriodicResetClock(quotas []store.QuotaItem) string {
	for _, q := range quotas {
		if q.Kind == store.QuotaKindPercent {
			if r := formatResetClock(q.ResetAt); r != "" {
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
// - When both ring cards and numeric/balance cards have >= 2 items, split into two balanced grids
//   ("周期额度" and "余额与积分") so ring gauges get generous room and no orphan card dangles alone.
// - Otherwise keep a single unified Bento grid ordered ring-cards-first to avoid lone full-width stretches.
func buildPageSubscriptionBlocks(cards []UIMetricItem, supportsRings bool) []UIBlock {
	if !supportsRings {
		return chunkMetricsBlocks("sub-cards", "订阅额度", cards, 6)
	}
	ringCards, otherCards := partitionRingCards(cards)
	if len(ringCards) >= 2 && len(otherCards) >= 2 {
		blocks := chunkMetricsBlocks("sub-cards-rings", "周期额度", ringCards, 6)
		blocks = append(blocks, chunkMetricsBlocks("sub-cards-balance", "余额与积分", otherCards, 6)...)
		return blocks
	}
	ordered := make([]UIMetricItem, 0, len(cards))
	ordered = append(ordered, ringCards...)
	ordered = append(ordered, otherCards...)
	return chunkMetricsBlocks("sub-cards", "订阅额度", ordered, 6)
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

func orderRingCardsFirst(cards []UIMetricItem) []UIMetricItem {
	ringCards, otherCards := partitionRingCards(cards)
	ordered := make([]UIMetricItem, 0, len(cards))
	ordered = append(ordered, ringCards...)
	ordered = append(ordered, otherCards...)
	return ordered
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

func buildMenuBarFocusSmallCard(st store.State, opts Options) UIMetricItem {
	if p := resolveFocusedProvider(st); p != nil {
		agg := AggregateProvider(*p)
		detail := "菜单栏监控中"
		if len(p.Credentials) >= 2 {
			detail = fmt.Sprintf("%d 把 Key 合并", agg.EnabledCount)
		}
		return UIMetricItem{
			ID:     "card-focus-info",
			Label:  "菜单栏盯盘",
			Value:  truncateRunes(p.Name, 12),
			Detail: detail,
			Tone:   "accent",
		}
	}
	if opts.EnableCodex {
		return UIMetricItem{
			ID:     "card-focus-info",
			Label:  "菜单栏盯盘",
			Value:  "Codex",
			Detail: "可在右上角「管理」切换",
			Tone:   "accent",
		}
	}
	return UIMetricItem{
		ID:     "card-focus-info",
		Label:  "菜单栏盯盘",
		Value:  "未选择",
		Detail: "添加 API 后可设为盯盘",
		Tone:   "neutral",
	}
}

func buildCredentialSmallCard(p store.ProviderRecord, c store.CredentialRecord, _ store.FocusTarget, supportsRings bool, includeProviderPrefix bool) UIMetricItem {
	cardLabel := c.Label
	if includeProviderPrefix {
		cardLabel = fmt.Sprintf("%s · %s", p.Name, c.Label)
	}

	periodic := extractPeriodicQuotas(c.Quotas)
	numeric := extractNumericQuotas(c.Quotas)
	frac := fractionFromQuota(c.Quotas)
	badgeText, badgeTone := credentialStatusBadge(c, frac)

	var detailParts []string
	if c.MaskedHint != "" {
		detailParts = append(detailParts, c.MaskedHint)
	}
	if c.ConnectionError != "" {
		detailParts = append(detailParts, c.ConnectionError)
	} else if c.QuotaError != "" {
		detailParts = append(detailParts, c.QuotaError)
	} else if c.InvocationState == "verified" {
		detailParts = append(detailParts, "已验证")
	}
	if t := formatShortClock(c.LastCheckedAt); t != "" {
		detailParts = append(detailParts, t)
	}
	detail := strings.Join(detailParts, " · ")
	// Periodic percentage quotas -> multi-ring small card (or short constrained % on v1.2.2–v1.2.4)
	if len(periodic) > 0 {
		val := formatPercent(mostConstrainedPercent(periodic))
		if len(numeric) > 0 {
			val = formatQuotaList(numeric)
		} else if len(periodic) == 1 {
			val = formatPercent(periodic[0].Amount)
		}
		if len(periodic) >= 2 && !supportsRings {
			var wParts []string
			for _, q := range periodic {
				wParts = append(wParts, fmt.Sprintf("%s %s", windowShortLabel(q.Window), formatPercent(q.Amount)))
			}
			detail = strings.Join(wParts, " · ")
		}
		item := UIMetricItem{
			ID:        "kcard-" + c.ID,
			Label:     cardLabel,
			Value:     val,
			Detail:    detail,
			Tone:      badgeTone,
			Symbol:    "key.horizontal",
			Badge:     badgeText,
			BadgeTone: badgeTone,
		}
		if supportsRings {
			item.Rings = buildRingsForQuotas("c-"+c.ID, periodic)
		} else {
			item.Progress = frac
			if hasSparklineVariation(c.History) {
				item.Sparkline = c.History
			}
		}
		return item
	}

	// Money / points / quantity / status -> pure numeric small metric card (ZERO bar!)
	val := formatQuotaList(c.Quotas)
	if val == "" {
		switch {
		case !c.Enabled:
			val = "已停用"
		case c.ConnectionState == "untested":
			val = "待刷新"
		case c.QuotaNotEntitled:
			val = "未开通"
		case c.QuotaUnsupported:
			val = "不支持查额"
		default:
			val = "—"
		}
	}
	return UIMetricItem{
		ID:        "kcard-" + c.ID,
		Label:     cardLabel,
		Value:     val,
		Detail:    detail,
		Tone:      badgeTone,
		Symbol:    "key.horizontal",
		Badge:     badgeText,
		BadgeTone: badgeTone,
	}
}

func chunkMetricsBlocks(idPrefix, title string, items []UIMetricItem, chunkSize int) []UIBlock {
	if len(items) == 0 {
		return nil
	}
	if chunkSize <= 0 || chunkSize > 8 {
		chunkSize = 6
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
		blocks = append(blocks, UIBlock{
			Type:  "metrics",
			ID:    blockID,
			Title: blockTitle,
			Style: "bento",
			Items: items[i:end],
		})
	}
	return blocks
}

func buildPageSubtitle(st store.State, opts Options, isRefreshing bool) string {
	var parts []string
	localCount := 0
	if opts.EnableCodex && isCodexVisible(st.Codex) {
		localCount++
		if st.Codex.SevenDayPercent != nil {
			parts = append(parts, "Codex 周剩 "+formatPercent(*st.Codex.SevenDayPercent))
		} else if st.Codex.FiveHourPercent != nil {
			parts = append(parts, "Codex 5H剩 "+formatPercent(*st.Codex.FiveHourPercent))
		}
	}
	if opts.EnableLocalAutoDetect {
		for _, ls := range st.LocalSubs {
			if isLocalSubVisible(ls) {
				localCount++
			}
		}
	}
	if localCount > 1 || (localCount == 1 && len(parts) == 0) {
		parts = append(parts, fmt.Sprintf("本机 %d 项订阅", localCount))
	}
	if len(st.Providers) > 0 {
		totalKeys := st.TotalCredentialCount()
		parts = append(parts, fmt.Sprintf("%d 个 API 服务 · %d 把 Key", len(st.Providers), totalKeys))
	}
	if len(parts) == 0 {
		return "只读自动检测本机额度与自定义 API"
	}
	_ = isRefreshing
	return strings.Join(parts, " · ")
}

func credentialStatusBadge(c store.CredentialRecord, frac *float64) (string, string) {
	if !c.Enabled {
		return "已停用", "neutral"
	}
	if c.ConnectionState == "failed" {
		return "连接失败", "warning"
	}
	if c.InvocationState == "failed" {
		return "调用异常", "warning"
	}
	if frac != nil {
		if *frac < 0.15 {
			return "告急", "critical"
		}
		if *frac < 0.40 {
			return "偏低", "warning"
		}
	}
	if c.QuotaError != "" {
		return "额度异常", "warning"
	}
	if c.ConnectionState == "connected" {
		return "正常", "success"
	}
	return "待检测", "neutral"
}

// MARK: - Native Modal Forms (`PluginUIAction.form`)

func addProviderAction(title, style string) *UIAction {
	return &UIAction{
		ID:          "provider.add",
		Title:       title,
		SystemImage: "plus",
		Style:       style,
		Form: &UIFormSpec{
			Title:       "添加 API 服务",
			Subtitle:    "每个 API 地址必须由你命名；同一地址支持一次录入多把 Key（全部经基座 AES-GCM 加密保存）。",
			SubmitTitle: "保存并读取额度",
			Fields: []UIFormField{
				{
					Key:         "name",
					Label:       "服务名称（必填）",
					Kind:        "text",
					Placeholder: "例如 OpenAI 官方、团队中转、openkodo",
					Required:    true,
				},
				{
					Key:         "baseURL",
					Label:       "API 地址（必填）",
					Kind:        "text",
					Placeholder: "https://api.example.com/v1",
					Required:    true,
				},
				{
					Key:         "apiKey",
					Label:       "主 API Key（加密输入）",
					Kind:        "secret",
					Placeholder: "sk-...（单把 Key 在此输入，或留空使用下方多行批量录入）",
					Required:    false,
				},
				{
					Key:         "extraKeys",
					Label:       "更多 API Keys（可选，每行一把）",
					Kind:        "multiline",
					Placeholder: "同一 URL 可一次录入多把 Key，每行一把，自动去重",
					Required:    false,
				},
				{
					Key:         "selectedModel",
					Label:       "默认检测模型（可选）",
					Kind:        "text",
					Placeholder: "留空将在读取模型目录后自动选取首个模型",
					Required:    false,
				},
			},
		},
	}
}

func headerAddKeysAction(providers []store.ProviderRecord) *UIAction {
	choices := make([]OptionChoice, 0, len(providers))
	for _, p := range providers {
		choices = append(choices, OptionChoice{
			Value: p.ID,
			Label: fmt.Sprintf("%s（%d 把 Key）", p.Name, len(p.Credentials)),
		})
	}
	defaultPID := ""
	if len(choices) > 0 {
		defaultPID = choices[0].Value
	}
	return &UIAction{
		ID:          "provider.addKeys",
		Title:       "加Key",
		SystemImage: "key.fill",
		Style:       "secondary",
		Form: &UIFormSpec{
			Title:       "向已有 URL 追加 Key",
			Subtitle:    "选择要追加的 API 服务，支持单行加密输入或多行批量粘贴，自动去重并经基座 AES-GCM 加密保管。",
			SubmitTitle: "追加并刷新",
			Fields: []UIFormField{
				{
					Key:          "providerId",
					Label:        "目标 API 服务",
					Kind:         "choice",
					DefaultValue: defaultPID,
					Required:     true,
					Choices:      choices,
				},
				{
					Key:         "apiKey",
					Label:       "新增 Key（加密输入）",
					Kind:        "secret",
					Placeholder: "sk-...（或留空直接填下方多行批量录入）",
					Required:    false,
				},
				{
					Key:         "extraKeys",
					Label:       "批量追加更多 Key（可选，每行一把）",
					Kind:        "multiline",
					Placeholder: "每行粘贴一把 Key，自动去重",
					Required:    false,
				},
				{
					Key:         "selectedModel",
					Label:       "默认检测模型（可选）",
					Kind:        "text",
					Placeholder: "留空自动读取目录后选取",
					Required:    false,
				},
			},
		},
	}
}

func headerManageSubscriptionAction(st store.State, opts Options) *UIAction {
	targets := make([]OptionChoice, 0, st.TotalCredentialCount()+len(st.LocalSubs)+1)
	if opts.EnableCodex && isCodexVisible(st.Codex) {
		targets = append(targets, OptionChoice{
			Value: "codex",
			Label: "Codex 官方订阅" + optionalSuffix("（", st.Codex.MaskedEmail, "）"),
		})
	}
	if opts.EnableLocalAutoDetect {
		for _, ls := range st.LocalSubs {
			if !isLocalSubVisible(ls) {
				continue
			}
			targets = append(targets, OptionChoice{
				Value: "local:" + ls.ID,
				Label: fmt.Sprintf("%s（%s）", ls.Name, formatQuotaList(ls.Quotas)),
			})
		}
	}
	for _, p := range st.Providers {
		if len(p.Credentials) == 0 {
			targets = append(targets, OptionChoice{
				Value: "provider:" + p.ID,
				Label: fmt.Sprintf("%s（无 Key）", p.Name),
			})
			continue
		}
		if len(p.Credentials) >= 2 {
			agg := AggregateProvider(p)
			targets = append(targets, OptionChoice{
				Value: "provider:" + p.ID,
				Label: fmt.Sprintf("%s · 全部 %d 把 Key 合并（%s）", p.Name, len(p.Credentials), agg.Summary),
			})
		}
		for _, c := range p.Credentials {
			stateMark := ""
			if !c.Enabled {
				stateMark = " · 已停用"
			}
			quotaSuffix := ""
			if q := formatQuotaList(c.Quotas); q != "" {
				quotaSuffix = " · " + q
			}
			targets = append(targets, OptionChoice{
				Value: fmt.Sprintf("cred:%s:%s", p.ID, c.ID),
				Label: fmt.Sprintf("%s · %s%s（%s%s）", p.Name, c.Label, quotaSuffix, c.MaskedHint, stateMark),
			})
		}
	}
	defaultTarget := ""
	if len(targets) > 0 {
		defaultTarget = targets[0].Value
	}

	return &UIAction{
		ID:          "subscription.manage",
		Title:       "管理",
		SystemImage: "slider.horizontal.3",
		Style:       "secondary",
		Form: &UIFormSpec{
			Title:       "管理订阅与 API Key",
			Subtitle:    "选择目标订阅或单把 Key，可切换菜单栏盯盘、显式验证调用、启停、修改名称/地址或移除。",
			SubmitTitle: "确认执行",
			Fields: []UIFormField{
				{
					Key:          "target",
					Label:        "选择订阅 / Key",
					Kind:         "choice",
					DefaultValue: defaultTarget,
					Required:     true,
					Choices:      targets,
				},
				{
					Key:          "operation",
					Label:        "执行动作",
					Kind:         "choice",
					DefaultValue: "focus",
					Required:     true,
					Choices: []OptionChoice{
						{Value: "focus", Label: "设为菜单栏盯盘"},
						{Value: "refresh", Label: "立即刷新"},
						{Value: "verify", Label: "显式验证模型调用"},
						{Value: "toggleBreakdown", Label: "展开 / 收起该服务 Key 明细卡片"},
						{Value: "save", Label: "保存启停 / 模型 / 重命名修改"},
						{Value: "deleteKey", Label: "删除所选这把 Key"},
						{Value: "deleteProvider", Label: "移除整个 API 服务（销毁全部 Key）"},
					},
				},
				{
					Key:          "enabled",
					Label:        "启用此 Key（选「保存修改」时生效）",
					Kind:         "toggle",
					DefaultValue: true,
				},
				{
					Key:         "manualModel",
					Label:       "指定检测模型（可选，留空不变）",
					Kind:        "text",
					Placeholder: "例如 gpt-5.4、claude-opus-5-5",
				},
				{
					Key:         "renameProvider",
					Label:       "重命名所属 API 服务（可选，留空不变）",
					Kind:        "text",
					Placeholder: "输入新的自定义名称",
				},
				{
					Key:         "editBaseURL",
					Label:       "修改所属 API 地址（可选，留空不变）",
					Kind:        "text",
					Placeholder: "https://api.example.com/v1",
				},
			},
		},
	}
}

// MARK: - Declarative Menu Bar Popover (`popover.render` — 100% Pure Cards, Max 8 Blocks, Zero Forms/Lists)

func (e *Engine) RenderPopover() PopoverDocument {
	e.mu.RLock()
	st := cloneState(e.state)
	opts := e.options
	supportsRings := e.hostCapabilities["ui.rings"]
	e.mu.RUnlock()

	blocks := make([]UIBlock, 0, 5)

	metricCards, barCards := buildSubscriptionCards(st, opts, supportsRings, true)

	if len(metricCards) == 0 && len(barCards) == 0 {
		blocks = append(blocks, UIBlock{
			Type:        "empty",
			ID:          "pop-empty",
			SystemImage: "key.horizontal",
			Title:       "暂无可用额度",
			Message:     "登录本机 AI 工具或在主窗口添加 API 服务。",
		})
	} else {
		if supportsRings && len(metricCards) > 1 {
			metricCards = orderRingCardsFirst(metricCards)
		}
		if len(metricCards) > 6 {
			metricCards = metricCards[:6]
		}
		if len(metricCards) > 0 {
			blocks = append(blocks, UIBlock{
				Type:  "metrics",
				ID:    "pop-bento-cards",
				Style: "bento",
				Items: metricCards,
			})
		}
		for i, bc := range barCards {
			if i >= 2 || len(blocks) >= 6 {
				break
			}
			bc.ID = "pop-" + bc.ID
			blocks = append(blocks, bc)
		}
	}

	// Compact quick-action bar (zero list rows, zero modal forms, zero refresh copy clutter!)
	quickActions := []UIAction{{
		ID:          "refresh.all",
		Title:       "刷新",
		SystemImage: "arrow.clockwise",
		Style:       "quiet",
	}}
	if countSwitchableFocusTargets(st, opts) >= 2 {
		quickActions = append(quickActions, UIAction{
			ID:          "focus.next",
			Title:       "切换盯盘",
			SystemImage: "menubar.rectangle",
			Style:       "secondary",
		})
	}
	blocks = append(blocks, UIBlock{
		Type:  "actions",
		ID:    "pop-quick-actions",
		Items: quickActions,
	})

	badgeText := ""
	badgeTone := "neutral"
	if badge := e.ComputeBadge(); badge != nil && badge.Count != nil && *badge.Count > 0 {
		badgeText = fmt.Sprintf("%d 项需关注", *badge.Count)
		badgeTone = "warning"
	}

	return PopoverDocument{
		Title:     PluginName,
		Badge:     badgeText,
		BadgeTone: badgeTone,
		Blocks:    blocks,
	}
}

func countSwitchableFocusTargets(st store.State, opts Options) int {
	n := 0
	if opts.EnableCodex && isCodexVisible(st.Codex) {
		n++
	}
	if opts.EnableLocalAutoDetect {
		for _, ls := range st.LocalSubs {
			if isLocalSubVisible(ls) {
				n++
			}
		}
	}
	for _, p := range st.Providers {
		if providerHasEnabledCredential(p) {
			n++
		}
	}
	return n
}

// MARK: - Menu Bar Payload (`menubar.render` & `host.menubar.push`)

func (e *Engine) RenderMenuBar() MenuBarPayload {
	e.mu.RLock()
	st := cloneState(e.state)
	opts := e.options
	e.mu.RUnlock()

	if st.Focus.Kind == "provider" || st.Focus.Kind == "credential" {
		if p := resolveFocusedProvider(st); p != nil {
			return renderProviderMenuBar(*p)
		}
	}
	if st.Focus.Kind == "local" && opts.EnableLocalAutoDetect {
		if ls := resolveFocusedLocalSub(st); ls != nil && isLocalSubVisible(*ls) {
			return renderLocalSubMenuBar(*ls)
		}
	}
	if st.Focus.Kind == "codex" && opts.EnableCodex && isCodexVisible(st.Codex) {
		return renderCodexMenuBar(st.Codex)
	}

	// Auto-fallback to the first visible subscription so unavailable/logged-out local tools never clutter the menu bar.
	if opts.EnableCodex && isCodexVisible(st.Codex) {
		return renderCodexMenuBar(st.Codex)
	}
	if opts.EnableLocalAutoDetect {
		for _, ls := range st.LocalSubs {
			if isLocalSubVisible(ls) {
				return renderLocalSubMenuBar(ls)
			}
		}
	}
	for _, p := range st.Providers {
		if providerHasEnabledCredential(p) {
			return renderProviderMenuBar(p)
		}
	}

	return MenuBarPayload{
		PluginID:       PluginID,
		PluginName:     PluginName,
		Symbol:         "key.horizontal",
		CompactText:    "—",
		StandardText:   "AI 订阅",
		DetailedText:   "暂无可用额度",
		Tone:           "neutral",
		Tooltip:        "AI 订阅",
		NeedsAttention: false,
	}
}

func renderCodexMenuBar(cx store.CodexSnapshot) MenuBarPayload {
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

	compact := "—"
	standard := "Codex —"
	detailed := "Codex —"
	if cx.SevenDayPercent != nil {
		compact = formatPercent(*cx.SevenDayPercent)
		standard = "Codex 周" + compact
		if cx.FiveHourPercent != nil {
			detailed = fmt.Sprintf("Codex 周 %s · 5H %s", compact, formatPercent(*cx.FiveHourPercent))
		} else {
			detailed = standard
		}
	} else if cx.FiveHourPercent != nil {
		compact = formatPercent(*cx.FiveHourPercent)
		standard = "Codex 5H " + compact
		detailed = standard
	}

	tooltip := "AI 订阅 · Codex\n" + detailed
	return MenuBarPayload{
		PluginID:               PluginID,
		PluginName:             PluginName,
		Symbol:                 "chevron.left.forwardslash.chevron.right",
		CompactText:            compact,
		StandardText:           standard,
		DetailedText:           detailed,
		GaugeFraction:          primaryFrac,
		SecondaryGaugeFraction: fiveHourFrac,
		Tone:                   menuBarToneForFraction(primaryFrac),
		Tooltip:                tooltip,
		NeedsAttention:         primaryFrac != nil && *primaryFrac < 0.15,
	}
}

func resolveFocusedLocalSub(st store.State) *store.LocalSubSnapshot {
	if st.Focus.Kind != "local" || st.Focus.LocalID == "" {
		return nil
	}
	for i := range st.LocalSubs {
		if st.LocalSubs[i].ID == st.Focus.LocalID {
			cp := st.LocalSubs[i]
			return &cp
		}
	}
	return nil
}

func renderLocalSubMenuBar(ls store.LocalSubSnapshot) MenuBarPayload {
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
			compact = formatQuotaCompact(*primary)
		}
		standard = shortName + " " + formatQuotaCompact(*primary)
		detailed = fmt.Sprintf("%s %s", ls.Name, formatQuotaList(ls.Quotas))
	}

	sym := ls.Symbol
	if sym == "" {
		sym = "key.horizontal"
	}
	return MenuBarPayload{
		PluginID:               PluginID,
		PluginName:             PluginName,
		Symbol:                 sym,
		CompactText:            compact,
		StandardText:           standard,
		DetailedText:           detailed,
		GaugeFraction:          frac,
		SecondaryGaugeFraction: secondaryFrac,
		Tone:                   menuBarToneForFraction(frac),
		Tooltip:                fmt.Sprintf("AI 订阅 · %s\n%s", ls.Name, emptyFallback(formatQuotaList(ls.Quotas), "—")),
		NeedsAttention:         frac != nil && *frac < 0.15,
	}
}

// ComputeBadge counts visible subscriptions/services needing attention for the sidebar badge.
func (e *Engine) ComputeBadge() *BadgePayload {
	e.mu.RLock()
	st := cloneState(e.state)
	enableCodex := e.options.EnableCodex
	enableLocal := e.options.EnableLocalAutoDetect
	e.mu.RUnlock()

	issues := 0
	if enableCodex && isCodexVisible(st.Codex) {
		if frac := codexPrimaryFraction(st.Codex); frac != nil && *frac < 0.20 {
			issues++
		}
	}
	if enableLocal {
		for _, ls := range st.LocalSubs {
			if isLocalSubVisible(ls) {
				if frac := fractionFromQuota(ls.Quotas); frac != nil && *frac < 0.20 {
					issues++
				}
			}
		}
	}
	for _, p := range st.Providers {
		if AggregateProvider(p).HasAttention {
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

func renderProviderMenuBar(p store.ProviderRecord) MenuBarPayload {
	agg := AggregateProvider(p)
	shortName := truncateRunes(p.Name, 10)

	if len(p.Credentials) == 0 {
		return MenuBarPayload{
			PluginID:       PluginID,
			PluginName:     PluginName,
			Symbol:         "key.horizontal",
			CompactText:    "—",
			StandardText:   shortName + " 无 Key",
			DetailedText:   p.Name + " 未添加 Key",
			Tone:           "warning",
			Tooltip:        fmt.Sprintf("AI 订阅 · %s\n未添加 API Key", p.Name),
			NeedsAttention: true,
		}
	}
	if agg.EnabledCount == 0 {
		return MenuBarPayload{
			PluginID:       PluginID,
			PluginName:     PluginName,
			Symbol:         "key.horizontal",
			CompactText:    "停用",
			StandardText:   shortName + " 停用",
			DetailedText:   p.Name + " 已停用",
			Tone:           "warning",
			Tooltip:        fmt.Sprintf("AI 订阅 · %s\n全部 %d 把 Key 已停用", p.Name, len(p.Credentials)),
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
			compact = formatQuotaCompact(*primary)
		}
		standard = shortName + " " + formatQuotaCompact(*primary)
		fullQuota := formatQuotaList(agg.CombinedQuotas)
		if agg.EnabledCount >= 2 {
			detailed = fmt.Sprintf("%s %s · %d Key", p.Name, fullQuota, agg.EnabledCount)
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
		tipLines = append(tipLines, fmt.Sprintf("AI 订阅 · %s（%d 把 Key 合并）", p.Name, len(p.Credentials)))
		tipLines = append(tipLines, emptyFallback(agg.Summary, "额度未读取"))
		for i, c := range p.Credentials {
			if i >= 8 {
				tipLines = append(tipLines, fmt.Sprintf("…共 %d 把 Key", len(p.Credentials)))
				break
			}
			lineVal := formatQuotaList(c.Quotas)
			if !c.Enabled {
				lineVal = "已停用"
			} else if lineVal == "" {
				lineVal = emptyFallback(c.ConnectionError, emptyFallback(c.QuotaError, "额度未读取"))
			}
			tipLines = append(tipLines, fmt.Sprintf("%s: %s", c.Label, lineVal))
		}
	} else {
		c := p.Credentials[0]
		tipLines = append(tipLines, fmt.Sprintf("AI 订阅 · %s", p.Name))
		tipLines = append(tipLines, emptyFallback(formatQuotaList(c.Quotas), emptyFallback(c.ConnectionError, emptyFallback(c.QuotaError, "额度未读取"))))
	}

	return MenuBarPayload{
		PluginID:               PluginID,
		PluginName:             PluginName,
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

func codexHeroValue(cx store.CodexSnapshot) string {
	switch cx.Status {
	case "available":
		var parts []string
		if cx.FiveHourPercent != nil {
			parts = append(parts, "5H "+formatPercent(*cx.FiveHourPercent))
		}
		if cx.SevenDayPercent != nil {
			parts = append(parts, "周 "+formatPercent(*cx.SevenDayPercent))
		}
		if len(parts) > 0 {
			return strings.Join(parts, " · ")
		}
		return "暂无额度数据"
	case "signedOut":
		return "尚未登录"
	case "applicationMissing":
		return "未安装客户端"
	case "idle":
		return "读取中…"
	default:
		return "暂不可用"
	}
}

func codexPopoverSubtitle(cx store.CodexSnapshot) string {
	if cx.Status != "available" {
		switch cx.Status {
		case "signedOut":
			return "请在官方 ChatGPT 客户端登录"
		case "applicationMissing":
			return "未检测到官方 ChatGPT.app"
		default:
			return "暂不可用"
		}
	}
	var parts []string
	if r := formatResetClock(cx.SevenDayResetAt); r != "" {
		parts = append(parts, "周额 "+r)
	}
	if t := formatShortClock(cx.LastCheckedAt); t != "" {
		parts = append(parts, "更新于 "+t)
	}
	return strings.Join(parts, " · ")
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
