package service

import (
	"fmt"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

// MARK: - Declarative Main Page (`page.render`) — Bento Small Cards Only (Zero Wide Hero Bars)

func (e *Engine) RenderPage() PageDocument {
	e.mu.RLock()
	st := cloneState(e.state)
	opts := e.options
	supportsRings := e.hostCapabilities["ui.rings"]
	var bannerCopy *statusBanner
	if e.banner != nil {
		b := *e.banner
		bannerCopy = &b
	}
	isRefreshing := e.refreshing || e.codexBusy || len(e.busyCredIDs) > 0
	lastUpdated := e.lastUpdated
	e.mu.RUnlock()

	blocks := make([]UIBlock, 0, 16)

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

	// Block 1: 3-Column Bento Small-Card Grid (Codex + All API Services, zero full-width hero bars!)
	overviewCards := buildPageOverviewSmallCards(st, opts, supportsRings)
	blocks = append(blocks, chunkMetricsBlocks("overview-cards", overviewCards, 6)...)

	// Compact Codex action bar (keeps Codex refresh & focus switch 1-click without any wide banner)
	if opts.EnableCodex {
		codexActions := []UIAction{
			{
				ID:          "codex.refresh",
				Title:       "刷新 Codex",
				SystemImage: "arrow.clockwise",
				Style:       "quiet",
			},
		}
		if st.Codex.Status == "available" && st.Focus.Kind != "codex" {
			codexActions = append(codexActions, UIAction{
				ID:          "focus.set",
				Title:       "Codex 设为菜单栏",
				SystemImage: "menubar.rectangle",
				Style:       "secondary",
				Payload:     map[string]any{"focusKind": "codex"},
			})
		}
		blocks = append(blocks, UIBlock{
			Type:  "actions",
			ID:    "codex-quick-actions",
			Items: codexActions,
		})
	}

	// Section 2: Custom API Services (user-named URLs + per-key small cards & management rows)
	if len(st.Providers) == 0 {
		blocks = append(blocks, UIBlock{
			Type:        "empty",
			ID:          "api-empty",
			SystemImage: "key.horizontal",
			Title:       "暂无自定义 API 服务",
			Message:     "为每个 API 地址命名，支持同一地址一次录入或追加多把 Key，全部经基座 AES-GCM 加密保管。",
			Action:      addProviderAction("添加 API 服务", "primary"),
		})
	} else if len(st.Providers) <= 6 {
		for _, p := range st.Providers {
			blocks = append(blocks, buildProviderPageBlocks(p, st.Focus, supportsRings)...)
		}
	} else {
		// Compact mode when >6 providers so all URLs stay cleanly inside host's 24-block limit.
		blocks = append(blocks, buildCompactProvidersListBlock(st.Providers))
		for _, p := range st.Providers {
			if p.Expanded {
				blocks = append(blocks, buildProviderPageBlocks(p, st.Focus, supportsRings)...)
				break
			}
		}
	}

	refreshedISO := ""
	if !lastUpdated.IsZero() {
		refreshedISO = lastUpdated.UTC().Format(time.RFC3339)
	}

	return PageDocument{
		Title:    PluginName,
		Subtitle: buildPageSubtitle(st, opts, isRefreshing),
		HeaderActions: []UIAction{
			*addProviderAction("添加 API", "primary"),
			{
				ID:          "refresh.all",
				Title:       "全部刷新",
				SystemImage: "arrow.clockwise",
				Style:       "secondary",
			},
		},
		Blocks:      blocks,
		RefreshedAt: refreshedISO,
	}
}

// buildPageOverviewSmallCards builds the top Bento small-card grid.
// Ensures >= 3 compact cards whenever possible so PluginDeclarativeViews renders 3 columns
// instead of stretching 1 card into a wide horizontal bar.
func buildPageOverviewSmallCards(st store.State, opts Options, supportsRings bool) []UIMetricItem {
	cards := make([]UIMetricItem, 0, 9)

	// 1. Codex periodic quota small card(s)
	if opts.EnableCodex {
		cards = append(cards, buildCodexSmallCards(st, supportsRings, false)...)
	}

	// 2. Custom API service small cards (monetary = pure metric card; periodic = multi-ring/compact card)
	for _, p := range st.Providers {
		cards = append(cards, buildProviderSummarySmallCard(p, st.Focus, supportsRings, false)...)
	}

	// 3. Guarantee at least 3 compact cards in main window so single/double items never stretch wide.
	if len(st.Providers) == 0 {
		cards = append(cards, UIMetricItem{
			ID:     "card-api-summary",
			Label:  "自定义 API",
			Value:  "0 个服务",
			Detail: "点击右上角「添加 API」录入",
			Tone:   "neutral",
		})
	}
	if len(cards) < 3 {
		cards = append(cards, buildMenuBarFocusSmallCard(st, opts))
	}
	return cards
}

func buildCodexSmallCards(st store.State, supportsRings bool, compact bool) []UIMetricItem {
	cx := st.Codex
	isFocused := st.Focus.Kind == "codex"
	focusTag := ""
	if isFocused {
		focusTag = " · 盯盘"
	}

	if cx.Status != "available" {
		val := codexHeroValue(cx)
		detail := codexPopoverSubtitle(cx)
		tone := "neutral"
		if cx.Status == "signedOut" || cx.Status == "unavailable" {
			tone = "warning"
		}
		return []UIMetricItem{{
			ID:     "card-codex-status",
			Label:  "Codex 官方订阅" + focusTag,
			Value:  val,
			Detail: detail,
			Tone:   tone,
		}}
	}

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
		if cx.MaskedEmail != "" {
			detailParts = append(detailParts, cx.MaskedEmail)
		}
		if t := formatShortClock(cx.LastCheckedAt); t != "" {
			detailParts = append(detailParts, "更新于 "+t)
		}
		return []UIMetricItem{{
			ID:     "card-codex-rings",
			Label:  "Codex 官方订阅" + focusTag,
			Value:  primaryVal,
			Detail: strings.Join(detailParts, " · "),
			Tone:   uiToneForFraction(primaryFrac),
			Rings:  buildRingsForQuotas("codex", codexQuotas),
		}}
	}

	// Host without ui.rings: render each available window as its own compact small card
	// (never a wide hero banner!), plus a compact account metric card if only 1 window exists.
	var out []UIMetricItem
	if cx.FiveHourPercent != nil {
		f := floatPtr(*cx.FiveHourPercent / 100.0)
		detail := emptyFallback(formatResetClock(cx.FiveHourResetAt), "5 小时滚动窗口")
		out = append(out, UIMetricItem{
			ID:        "card-codex-5h",
			Label:     "Codex · 5H 剩余",
			Value:     formatPercent(*cx.FiveHourPercent),
			Detail:    detail,
			Progress:  f,
			Tone:      uiToneForFraction(f),
			Sparkline: cx.HistoryFiveHour,
		})
	}
	if cx.SevenDayPercent != nil {
		f := floatPtr(*cx.SevenDayPercent / 100.0)
		detail := emptyFallback(formatResetClock(cx.SevenDayResetAt), "每周滚动窗口")
		out = append(out, UIMetricItem{
			ID:        "card-codex-7d",
			Label:     "Codex · 周剩余" + focusTag,
			Value:     formatPercent(*cx.SevenDayPercent),
			Detail:    detail,
			Progress:  f,
			Tone:      uiToneForFraction(f),
			Sparkline: cx.HistorySevenDay,
		})
	}
	if len(out) == 0 {
		out = append(out, UIMetricItem{
			ID:     "card-codex-empty",
			Label:  "Codex 官方订阅",
			Value:  "已连接",
			Detail: emptyFallback(cx.MaskedEmail, "暂无周期读数"),
			Tone:   "success",
		})
	} else if len(out) == 1 && !compact {
		// Add compact account status card beside single window so it stays 1/3 width instead of stretching.
		acctVal := emptyFallback(cx.MaskedEmail, "官方账号")
		acctDetail := "官方只读"
		if t := formatShortClock(cx.LastCheckedAt); t != "" {
			acctDetail += " · " + t
		}
		out = append(out, UIMetricItem{
			ID:     "card-codex-account",
			Label:  "Codex 账号",
			Value:  truncateRunes(acctVal, 16),
			Detail: acctDetail,
			Tone:   "neutral",
		})
	}
	return out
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

// buildProviderSummarySmallCard renders one API URL as a compact small card:
// - Money / points / quantity -> pure numeric small metric card (Progress: nil, zero bar!)
// - Periodic (5H / 日 / 周 / 月) -> multi-ring small card when supportsRings, else compact metric card
func buildProviderSummarySmallCard(
	p store.ProviderRecord,
	focus store.FocusTarget,
	supportsRings bool,
	compact bool,
) []UIMetricItem {
	agg := AggregateProvider(p)
	isFocused := focus.Kind == "credential" && focus.ProviderID == p.ID
	label := p.Name
	if isFocused {
		label += " · 盯盘"
	}

	detail := fmt.Sprintf("%d/%d Key 启用", agg.EnabledCount, len(p.Credentials))
	if !compact {
		detail += " · " + hostDisplayName(p.BaseURL)
	}

	periodic := extractPeriodicQuotas(agg.CombinedQuotas)
	numeric := extractNumericQuotas(agg.CombinedQuotas)

	// Pure periodic quotas (5H / daily / weekly / monthly): multi-ring small card!
	if len(periodic) > 0 && len(numeric) == 0 {
		frac := agg.Fraction
		tone := uiToneForFraction(frac)
		if agg.HasAttention && tone != "critical" {
			tone = "warning"
		}
		item := UIMetricItem{
			ID:     "card-provider-" + p.ID,
			Label:  label,
			Value:  agg.Summary,
			Detail: detail,
			Tone:   tone,
		}
		if supportsRings {
			item.Rings = buildRingsForQuotas("p-"+p.ID, periodic)
		} else {
			item.Progress = frac
		}
		return []UIMetricItem{item}
	}

	// Mixed (money + periodic windows, e.g. Sub2API):
	if len(periodic) > 0 && len(numeric) > 0 {
		moneyText := formatQuotaList(numeric)
		tone := uiToneForFraction(agg.Fraction)
		if agg.HasAttention && tone != "critical" {
			tone = "warning"
		}
		if supportsRings {
			return []UIMetricItem{{
				ID:     "card-provider-" + p.ID,
				Label:  label,
				Value:  moneyText,
				Detail: detail,
				Tone:   tone,
				Rings:  buildRingsForQuotas("p-"+p.ID, periodic),
			}}
		}
		// Without ui.rings: pure numeric money card + compact periodic card
		if compact {
			return []UIMetricItem{{
				ID:       "card-provider-" + p.ID,
				Label:    label,
				Value:    moneyText,
				Detail:   formatQuotaList(periodic),
				Progress: agg.Fraction,
				Tone:     tone,
			}}
		}
		return []UIMetricItem{
			{
				ID:     "card-provider-money-" + p.ID,
				Label:  label + " · 余额",
				Value:  moneyText,
				Detail: detail,
				Tone:   "accent",
			},
			{
				ID:       "card-provider-period-" + p.ID,
				Label:    label + " · 周期",
				Value:    formatQuotaList(periodic),
				Detail:   detail,
				Progress: agg.Fraction,
				Tone:     tone,
			},
		}
	}

	// Monetary / points / quantity / status-only: pure small metric card (ZERO horizontal bar!)
	tone := "neutral"
	if agg.HasAttention {
		tone = "warning"
	} else if len(numeric) > 0 {
		tone = "success"
	}
	return []UIMetricItem{{
		ID:     "card-provider-" + p.ID,
		Label:  label,
		Value:  agg.Summary,
		Detail: detail,
		Tone:   tone,
	}}
}

func buildMenuBarFocusSmallCard(st store.State, opts Options) UIMetricItem {
	if st.Focus.Kind == "credential" {
		if p, c := resolveFocusedCredential(st); p != nil && c != nil {
			return UIMetricItem{
				ID:     "card-focus-info",
				Label:  "菜单栏盯盘",
				Value:  truncateRunes(p.Name, 12),
				Detail: c.Label + " · " + c.MaskedHint,
				Tone:   "accent",
			}
		}
	}
	if opts.EnableCodex {
		return UIMetricItem{
			ID:     "card-focus-info",
			Label:  "菜单栏盯盘",
			Value:  "Codex",
			Detail: "可在各 Key「管理」切换来源",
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

func buildCredentialSmallCard(p store.ProviderRecord, c store.CredentialRecord, focus store.FocusTarget, supportsRings bool) UIMetricItem {
	isFocused := focus.Kind == "credential" && focus.ProviderID == p.ID && focus.CredentialID == c.ID
	label := fmt.Sprintf("%s · %s", c.Label, c.MaskedHint)
	if isFocused {
		label += " · 盯盘"
	}

	periodic := extractPeriodicQuotas(c.Quotas)
	numeric := extractNumericQuotas(c.Quotas)
	frac := fractionFromQuota(c.Quotas)
	_, badgeTone := credentialStatusBadge(c, frac)

	detail := emptyFallback(c.SelectedModel, "未选模型")
	if c.ConnectionError != "" {
		detail = c.ConnectionError
	} else if c.QuotaError != "" {
		detail = c.QuotaError
	} else if t := formatShortClock(c.LastCheckedAt); t != "" {
		detail += " · " + t
	}

	// Periodic percentage quotas -> multi-ring small card (or compact progress card on v1.2.2/v1.2.3)
	if len(periodic) > 0 {
		val := formatQuotaList(periodic)
		if len(numeric) > 0 {
			val = formatQuotaList(numeric)
		}
		item := UIMetricItem{
			ID:     "kcard-" + c.ID,
			Label:  label,
			Value:  val,
			Detail: detail,
			Tone:   badgeTone,
		}
		if supportsRings {
			item.Rings = buildRingsForQuotas("c-"+c.ID, periodic)
		} else {
			item.Progress = frac
			if len(c.History) >= 2 {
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
		ID:     "kcard-" + c.ID,
		Label:  label,
		Value:  val,
		Detail: detail,
		Tone:   badgeTone,
	}
}

func chunkMetricsBlocks(idPrefix string, items []UIMetricItem, chunkSize int) []UIBlock {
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
		if i > 0 {
			blockID = fmt.Sprintf("%s-%d", idPrefix, i/chunkSize+1)
		}
		blocks = append(blocks, UIBlock{
			Type:  "metrics",
			ID:    blockID,
			Items: items[i:end],
		})
	}
	return blocks
}

func buildPageSubtitle(st store.State, opts Options, isRefreshing bool) string {
	var parts []string
	if opts.EnableCodex {
		if st.Codex.Status == "available" && st.Codex.SevenDayPercent != nil {
			parts = append(parts, "Codex 周剩 "+formatPercent(*st.Codex.SevenDayPercent))
		} else if st.Codex.Status == "available" && st.Codex.FiveHourPercent != nil {
			parts = append(parts, "Codex 5H剩 "+formatPercent(*st.Codex.FiveHourPercent))
		} else {
			parts = append(parts, "Codex 官方订阅")
		}
	}
	totalKeys := st.TotalCredentialCount()
	parts = append(parts, fmt.Sprintf("%d 个 API 服务 · %d 把 Key", len(st.Providers), totalKeys))
	if isRefreshing {
		parts = append(parts, "刷新中")
	}
	return strings.Join(parts, " · ")
}

func buildProviderPageBlocks(p store.ProviderRecord, focus store.FocusTarget, supportsRings bool) []UIBlock {
	agg := AggregateProvider(p)
	listTitle := fmt.Sprintf("API 服务 · %s（%s · %d 把 Key）", p.Name, hostDisplayName(p.BaseURL), len(p.Credentials))

	var blocks []UIBlock

	// When a URL has multiple keys and is expanded, show each Key's quota as compact small cards first!
	if p.Expanded && len(p.Credentials) >= 2 {
		keyCards := make([]UIMetricItem, 0, min(len(p.Credentials), 6))
		for i, c := range p.Credentials {
			if i >= 6 {
				break
			}
			keyCards = append(keyCards, buildCredentialSmallCard(p, c, focus, supportsRings))
		}
		blocks = append(blocks, UIBlock{
			Type:  "metrics",
			ID:    "provider-key-cards-" + p.ID,
			Items: keyCards,
		})
	}

	rows := make([]UIRowItem, 0, len(p.Credentials)+1)
	if len(p.Credentials) != 1 {
		badge := fmt.Sprintf("%d/%d 启用", agg.EnabledCount, len(p.Credentials))
		badgeTone := "success"
		if agg.EnabledCount == 0 {
			badge = "已停用"
			badgeTone = "neutral"
		} else if agg.HasAttention {
			badge = "需关注"
			badgeTone = "warning"
		}
		toggleTitle := "展开 Key"
		if p.Expanded {
			toggleTitle = "收起 Key"
		}
		rows = append(rows, UIRowItem{
			ID:        "provider-summary-" + p.ID,
			Title:     p.Name,
			Subtitle:  p.BaseURL,
			Value:     agg.Summary,
			Badge:     badge,
			BadgeTone: badgeTone,
			// Progress intentionally nil: no wide horizontal progress bars inside list rows.
			Action: &UIAction{
				ID:      "provider.toggleExpand",
				Title:   toggleTitle,
				Style:   "quiet",
				Payload: map[string]any{"providerId": p.ID},
			},
		})
	}

	if len(p.Credentials) == 1 || p.Expanded {
		for _, c := range p.Credentials {
			rows = append(rows, buildCredentialRow(p, c, focus))
		}
	}

	actionItems := []UIAction{
		*addKeysAction(p),
		{
			ID:          "provider.refresh",
			Title:       "刷新",
			SystemImage: "arrow.clockwise",
			Style:       "quiet",
			Payload:     map[string]any{"providerId": p.ID},
		},
		*editProviderAction(p),
		*deleteProviderAction(p),
	}

	blocks = append(blocks,
		UIBlock{
			Type:  "list",
			ID:    "provider-list-" + p.ID,
			Title: listTitle,
			Rows:  rows,
		},
		UIBlock{
			Type:  "actions",
			ID:    "provider-actions-" + p.ID,
			Items: actionItems,
		},
	)
	return blocks
}

func buildCompactProvidersListBlock(providers []store.ProviderRecord) UIBlock {
	rows := make([]UIRowItem, 0, len(providers))
	for _, p := range providers {
		agg := AggregateProvider(p)
		badge := fmt.Sprintf("%d 把 Key", len(p.Credentials))
		badgeTone := "success"
		if agg.EnabledCount == 0 {
			badgeTone = "neutral"
		} else if agg.HasAttention {
			badgeTone = "warning"
		}
		toggleTitle := "管理"
		if p.Expanded {
			toggleTitle = "收起"
		}
		rows = append(rows, UIRowItem{
			ID:        "compact-provider-" + p.ID,
			Title:     p.Name,
			Subtitle:  p.BaseURL,
			Value:     agg.Summary,
			Badge:     badge,
			BadgeTone: badgeTone,
			Action: &UIAction{
				ID:      "provider.toggleExpand",
				Title:   toggleTitle,
				Style:   "secondary",
				Payload: map[string]any{"providerId": p.ID},
			},
		})
	}
	return UIBlock{
		Type:  "list",
		ID:    "providers-compact-list",
		Title: fmt.Sprintf("全部自定义 API 服务（%d 个）", len(providers)),
		Rows:  rows,
	}
}

func buildCredentialRow(p store.ProviderRecord, c store.CredentialRecord, focus store.FocusTarget) UIRowItem {
	isFocused := focus.Kind == "credential" && focus.ProviderID == p.ID && focus.CredentialID == c.ID

	title := fmt.Sprintf("%s · %s", c.Label, c.MaskedHint)
	if isFocused {
		title += " · 菜单栏"
	}

	var subParts []string
	if c.SelectedModel != "" {
		subParts = append(subParts, c.SelectedModel)
	}
	if len(c.Models) > 0 {
		subParts = append(subParts, fmt.Sprintf("%d 个模型", len(c.Models)))
	}
	switch c.InvocationState {
	case "verified":
		subParts = append(subParts, "调用已验证")
	case "failed":
		subParts = append(subParts, "调用失败")
	}
	if c.ConnectionError != "" {
		subParts = append(subParts, c.ConnectionError)
	} else if c.QuotaError != "" {
		subParts = append(subParts, c.QuotaError)
	} else if c.QuotaNotEntitled {
		subParts = append(subParts, "账号未开通订阅")
	} else if c.QuotaUnsupported {
		subParts = append(subParts, "暂不支持查额")
	}
	if t := formatShortClock(c.LastCheckedAt); t != "" {
		subParts = append(subParts, "更新于 "+t)
	}
	if len(subParts) == 0 {
		subParts = append(subParts, p.BaseURL)
	}

	value := formatQuotaList(c.Quotas)
	if value == "" {
		switch {
		case !c.Enabled:
			value = "已停用"
		case c.ConnectionState == "untested":
			value = "待刷新"
		case c.QuotaNotEntitled:
			value = "未开通"
		case c.QuotaUnsupported:
			value = "不支持查额"
		default:
			value = "—"
		}
	}

	frac := fractionFromQuota(c.Quotas)
	badge, badgeTone := credentialStatusBadge(c, frac)

	return UIRowItem{
		ID:        "cred-" + c.ID,
		Title:     title,
		Subtitle:  strings.Join(subParts, " · "),
		Value:     value,
		Badge:     badge,
		BadgeTone: badgeTone,
		// Progress intentionally nil: no wide horizontal progress bars inside list rows.
		Action: manageCredentialAction(p, c),
	}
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
					Placeholder: "例如 OpenAI 官方、团队中转、DeepSeek",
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

func addKeysAction(p store.ProviderRecord) *UIAction {
	return &UIAction{
		ID:          "provider.addKeys",
		Title:       "追加 Key",
		SystemImage: "plus",
		Style:       "secondary",
		Payload:     map[string]any{"providerId": p.ID},
		Form: &UIFormSpec{
			Title:       fmt.Sprintf("向「%s」追加 Key", p.Name),
			Subtitle:    p.BaseURL + " · 支持一次追加一把或多把 Key，全部 AES-GCM 加密保管并自动去重。",
			SubmitTitle: "追加并刷新",
			Fields: []UIFormField{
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

func editProviderAction(p store.ProviderRecord) *UIAction {
	return &UIAction{
		ID:          "provider.edit",
		Title:       "重命名 / 地址",
		SystemImage: "pencil",
		Style:       "quiet",
		Payload:     map[string]any{"providerId": p.ID},
		Form: &UIFormSpec{
			Title:       "编辑 API 服务",
			Subtitle:    "修改该 URL 的自定义名称或接口地址；修改地址后会重新读取模型目录与额度。",
			SubmitTitle: "保存修改",
			Fields: []UIFormField{
				{
					Key:          "name",
					Label:        "服务名称（必填）",
					Kind:         "text",
					Placeholder:  "请输入自定义服务名称",
					DefaultValue: p.Name,
					Required:     true,
				},
				{
					Key:          "baseURL",
					Label:        "API 地址（必填）",
					Kind:         "text",
					Placeholder:  "https://api.example.com/v1",
					DefaultValue: p.BaseURL,
					Required:     true,
				},
			},
		},
	}
}

func deleteProviderAction(p store.ProviderRecord) *UIAction {
	return &UIAction{
		ID:          "provider.delete",
		Title:       "移除服务",
		SystemImage: "trash",
		Style:       "destructive",
		Payload:     map[string]any{"providerId": p.ID},
		Form: &UIFormSpec{
			Title:       fmt.Sprintf("确认移除「%s」？", p.Name),
			Subtitle:    fmt.Sprintf("%s · 将同时从基座 AES-GCM 加密凭据仓销毁全部 %d 把 Key，此操作不可撤销。", p.BaseURL, len(p.Credentials)),
			SubmitTitle: "确认移除",
			Fields: []UIFormField{
				{
					Key:          "confirm",
					Label:        "确认移除服务并销毁全部加密 Key",
					Kind:         "toggle",
					DefaultValue: true,
				},
			},
		},
	}
}

func manageCredentialAction(p store.ProviderRecord, c store.CredentialRecord) *UIAction {
	fields := []UIFormField{
		{
			Key:          "enabled",
			Label:        "启用此 Key 参与监控",
			Kind:         "toggle",
			DefaultValue: c.Enabled,
		},
	}

	if len(c.Models) > 0 {
		choices := make([]OptionChoice, 0, len(c.Models)+1)
		hasCurrent := false
		for _, m := range c.Models {
			if m == c.SelectedModel {
				hasCurrent = true
			}
			choices = append(choices, OptionChoice{Value: m, Label: m})
			if len(choices) >= 50 {
				break
			}
		}
		if c.SelectedModel != "" && !hasCurrent {
			choices = append([]OptionChoice{{Value: c.SelectedModel, Label: c.SelectedModel + "（当前）"}}, choices...)
		}
		defaultModel := c.SelectedModel
		if defaultModel == "" && len(choices) > 0 {
			defaultModel = choices[0].Value
		}
		fields = append(fields, UIFormField{
			Key:          "selectedModel",
			Label:        "从目录选择检测模型",
			Kind:         "choice",
			DefaultValue: defaultModel,
			Choices:      choices,
		})
	}

	fields = append(fields,
		UIFormField{
			Key:          "manualModel",
			Label:        "手动填写模型（优先于目录）",
			Kind:         "text",
			Placeholder:  "例如 gpt-5.4、deepseek-chat（留空保留当前选择）",
			DefaultValue: "",
		},
		UIFormField{
			Key:          "operation",
			Label:        "执行动作",
			Kind:         "choice",
			DefaultValue: "save",
			Choices: []OptionChoice{
				{Value: "save", Label: "仅保存设置"},
				{Value: "refresh", Label: "保存并刷新额度与目录"},
				{Value: "verify", Label: "显式验证模型调用"},
				{Value: "focus", Label: "设为菜单栏盯盘"},
				{Value: "delete", Label: "删除这把 Key"},
			},
		},
	)

	return &UIAction{
		ID:      "credential.manage",
		Title:   "管理",
		Style:   "quiet",
		Payload: map[string]any{"providerId": p.ID, "credentialId": c.ID},
		Form: &UIFormSpec{
			Title:       fmt.Sprintf("%s · %s", p.Name, c.Label),
			Subtitle:    fmt.Sprintf("凭据尾号 %s · 当前模型：%s", c.MaskedHint, emptyFallback(c.SelectedModel, "未选择")),
			SubmitTitle: "确认执行",
			Fields:      fields,
		},
	}
}

// MARK: - Declarative Menu Bar Popover (`popover.render` — Compact 2-Column Bento Small Cards, Zero Hero/Forms)

func (e *Engine) RenderPopover() PopoverDocument {
	e.mu.RLock()
	st := cloneState(e.state)
	opts := e.options
	supportsRings := e.hostCapabilities["ui.rings"]
	e.mu.RUnlock()

	blocks := make([]UIBlock, 0, 4)

	// Block 1: 2-Column Bento Small-Card Grid (zero wide hero bars!)
	popCards := make([]UIMetricItem, 0, 6)
	if opts.EnableCodex {
		popCards = append(popCards, buildCodexSmallCards(st, supportsRings, true)...)
	}
	for _, p := range st.Providers {
		if len(popCards) >= 6 {
			break
		}
		popCards = append(popCards, buildProviderSummarySmallCard(p, st.Focus, supportsRings, true)...)
	}
	if len(popCards) > 6 {
		popCards = popCards[:6]
	}

	if len(popCards) == 0 {
		blocks = append(blocks, UIBlock{
			Type:        "empty",
			ID:          "pop-empty",
			SystemImage: "key.horizontal",
			Title:       "暂无监控订阅",
			Message:     "打开主窗口「AI 订阅」添加 API 服务或开启 Codex 监控。",
		})
	} else {
		// Ensure >= 2 items so popover always displays crisp 2-column Bento small cards!
		if len(popCards) == 1 {
			popCards = append(popCards, UIMetricItem{
				ID:     "pop-api-count",
				Label:  "自定义 API",
				Value:  fmt.Sprintf("%d 个服务", len(st.Providers)),
				Detail: fmt.Sprintf("共 %d 把加密 Key", st.TotalCredentialCount()),
				Tone:   "neutral",
			})
		}
		blocks = append(blocks, UIBlock{
			Type:  "metrics",
			ID:    "pop-bento-cards",
			Items: popCards,
		})
	}

	// Block 2: Compact Quick Actions (refresh all / switch back to Codex)
	quickActions := []UIAction{{
		ID:          "refresh.all",
		Title:       "刷新全部",
		SystemImage: "arrow.clockwise",
		Style:       "quiet",
	}}
	if opts.EnableCodex && st.Focus.Kind != "codex" {
		quickActions = append(quickActions, UIAction{
			ID:      "focus.set",
			Title:   "切回 Codex 盯盘",
			Style:   "secondary",
			Payload: map[string]any{"focusKind": "codex"},
		})
	}
	blocks = append(blocks, UIBlock{
		Type:  "actions",
		ID:    "pop-quick-actions",
		Items: quickActions,
	})

	// Block 3: Quick-switch menu bar focus list (no horizontal bars, no modal forms!)
	var switchRows []UIRowItem
	for _, p := range st.Providers {
		for _, c := range p.Credentials {
			if st.Focus.Kind == "credential" && st.Focus.ProviderID == p.ID && st.Focus.CredentialID == c.ID {
				continue
			}
			frac := fractionFromQuota(c.Quotas)
			val := formatQuotaList(c.Quotas)
			if val == "" {
				val = emptyFallback(c.ConnectionError, "—")
			}
			badge, badgeTone := credentialStatusBadge(c, frac)
			switchRows = append(switchRows, UIRowItem{
				ID:        "pop-switch-" + c.ID,
				Title:     fmt.Sprintf("%s · %s", p.Name, c.Label),
				Subtitle:  emptyFallback(c.SelectedModel, hostDisplayName(p.BaseURL)),
				Value:     val,
				Badge:     badge,
				BadgeTone: badgeTone,
				Action: &UIAction{
					ID:      "focus.set",
					Title:   "盯盘",
					Style:   "quiet",
					Payload: map[string]any{"focusKind": "credential", "providerId": p.ID, "credentialId": c.ID},
				},
			})
			if len(switchRows) >= 8 {
				break
			}
		}
		if len(switchRows) >= 8 {
			break
		}
	}

	if len(switchRows) > 0 {
		blocks = append(blocks, UIBlock{
			Type:  "list",
			ID:    "pop-other-subs",
			Title: "切换菜单栏盯盘",
			Rows:  switchRows,
		})
	}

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

// MARK: - Menu Bar Payload (`menubar.render` & `host.menubar.push`)

func (e *Engine) RenderMenuBar() MenuBarPayload {
	e.mu.RLock()
	st := cloneState(e.state)
	opts := e.options
	e.mu.RUnlock()

	if st.Focus.Kind == "credential" {
		p, c := resolveFocusedCredential(st)
		if p == nil || c == nil {
			return MenuBarPayload{
				PluginID:       PluginID,
				PluginName:     PluginName,
				Symbol:         "key.horizontal",
				CompactText:    "!",
				StandardText:   "来源已移除",
				DetailedText:   "所选 API Key 已移除",
				Tone:           "warning",
				Tooltip:        "AI 订阅 · 所选 API Key 已移除，请在面板重新选择盯盘来源",
				NeedsAttention: true,
			}
		}
		shortName := truncateRunes(p.Name, 10)
		if !c.Enabled {
			return MenuBarPayload{
				PluginID:       PluginID,
				PluginName:     PluginName,
				Symbol:         "key.horizontal",
				CompactText:    "停用",
				StandardText:   shortName + " 停用",
				DetailedText:   fmt.Sprintf("%s · %s 已停用", p.Name, c.Label),
				Tone:           "warning",
				Tooltip:        fmt.Sprintf("%s · %s 已停用", p.Name, c.Label),
				NeedsAttention: true,
			}
		}
		frac := fractionFromQuota(c.Quotas)
		primary := mostConstrainedMetric(c.Quotas)
		compact := "—"
		standard := shortName + " —"
		detailed := fmt.Sprintf("%s · %s —", p.Name, c.Label)
		needsAttention := c.ConnectionState == "failed" || c.QuotaError != "" || c.InvocationState == "failed"
		if primary != nil {
			if primary.Kind == store.QuotaKindPercent {
				compact = formatPercent(primary.Amount)
			} else {
				compact = formatQuotaCompact(*primary)
			}
			standard = shortName + " " + formatQuotaCompact(*primary)
			detailed = fmt.Sprintf("%s · %s %s", p.Name, c.Label, formatQuotaList(c.Quotas))
		} else if needsAttention {
			compact = "!"
		}
		tone := menuBarToneForFraction(frac)
		if needsAttention && tone != "critical" {
			tone = "warning"
		}
		tooltip := fmt.Sprintf("AI 订阅 · %s (%s)\n%s", p.Name, c.Label, emptyFallback(formatQuotaList(c.Quotas), emptyFallback(c.ConnectionError, "额度未读取")))
		return MenuBarPayload{
			PluginID:       PluginID,
			PluginName:     PluginName,
			Symbol:         "key.horizontal",
			CompactText:    compact,
			StandardText:   standard,
			DetailedText:   detailed,
			GaugeFraction:  frac,
			Tone:           tone,
			Tooltip:        tooltip,
			NeedsAttention: needsAttention,
		}
	}

	// Default focus: Codex
	if !opts.EnableCodex {
		return MenuBarPayload{
			PluginID:       PluginID,
			PluginName:     PluginName,
			Symbol:         "key.horizontal",
			CompactText:    "—",
			StandardText:   "AI 订阅",
			DetailedText:   "已关闭 Codex 监控",
			Tone:           "neutral",
			Tooltip:        "AI 订阅 · 点击切换其他 API 服务盯盘",
			NeedsAttention: false,
		}
	}

	cx := st.Codex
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

	needsAttention := cx.Status == "signedOut" || cx.Status == "unavailable"
	compact := "—"
	standard := "Codex —"
	detailed := "Codex —"

	switch cx.Status {
	case "available":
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
	case "signedOut":
		compact = "登录"
		standard = "Codex 未登录"
		detailed = "Codex 尚未登录"
	case "applicationMissing":
		compact = "—"
		standard = "Codex 未安装"
		detailed = "未找到官方 ChatGPT.app"
	case "idle":
		compact = "…"
		standard = "Codex 读取中"
		detailed = "正在读取 Codex 额度"
	default:
		compact = "!"
		standard = "Codex 异常"
		detailed = "暂时无法读取 Codex 额度"
	}

	tone := menuBarToneForFraction(primaryFrac)
	if needsAttention {
		tone = "warning"
	}
	tooltip := "AI 订阅 · Codex"
	if cx.MaskedEmail != "" {
		tooltip += " (" + cx.MaskedEmail + ")"
	}
	tooltip += "\n" + detailed

	return MenuBarPayload{
		PluginID:               PluginID,
		PluginName:             PluginName,
		Symbol:                 "chevron.left.forwardslash.chevron.right",
		CompactText:            compact,
		StandardText:           standard,
		DetailedText:           detailed,
		GaugeFraction:          primaryFrac,
		SecondaryGaugeFraction: fiveHourFrac,
		Tone:                   tone,
		Tooltip:                tooltip,
		NeedsAttention:         needsAttention,
	}
}

// ComputeBadge counts subscriptions/services needing attention for the sidebar badge.
func (e *Engine) ComputeBadge() *BadgePayload {
	e.mu.RLock()
	st := cloneState(e.state)
	enableCodex := e.options.EnableCodex
	e.mu.RUnlock()

	issues := 0
	if enableCodex {
		if st.Codex.Status == "signedOut" || st.Codex.Status == "unavailable" {
			issues++
		} else if frac := codexPrimaryFraction(st.Codex); frac != nil && *frac < 0.20 {
			issues++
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

func resolveFocusedCredential(st store.State) (*store.ProviderRecord, *store.CredentialRecord) {
	if st.Focus.Kind != "credential" {
		return nil, nil
	}
	idx := st.FindProviderByID(st.Focus.ProviderID)
	if idx < 0 {
		return nil, nil
	}
	cIdx := findCredIndex(st.Providers[idx].Credentials, st.Focus.CredentialID)
	if cIdx < 0 {
		return nil, nil
	}
	p := st.Providers[idx]
	c := p.Credentials[cIdx]
	return &p, &c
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
			return "点击刷新重试"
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
