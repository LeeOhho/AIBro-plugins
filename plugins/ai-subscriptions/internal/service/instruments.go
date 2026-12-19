package service

import (
	"context"
	"fmt"
	"math"
	"strconv"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

var periods = []string{"fiveHour", "daily", "sevenDay", "monthly", "overall"}

func validWindow(v string) bool {
	if v == "" {
		return true
	}
	for _, w := range periods {
		if v == w {
			return true
		}
	}
	return false
}

func quotaPercent(st store.State) int {
	if st.QuotaThreshold >= 5 && st.QuotaThreshold <= 60 {
		return st.QuotaThreshold
	}
	return 20
}

func quotaThreshold(st store.State) float64 {
	if st.MuteQuotaAlerts {
		return 0
	}
	return float64(quotaPercent(st)) / 100
}

func providerAlert(p store.ProviderRecord, a ProviderAggregation, limit float64) bool {
	if a.Fraction != nil && *a.Fraction < limit {
		return true
	}
	for _, c := range p.Credentials {
		if c.Enabled && (c.ConnectionState == "failed" || c.InvocationState == "failed" || c.QuotaError != "") {
			return true
		}
	}
	return false
}

func alertsAction(st store.State, style string, en bool) UIAction {
	var options []OptionChoice
	for i := 5; i <= 60; i++ {
		options = append(options, OptionChoice{Value: strconv.Itoa(i), Label: fmt.Sprintf("%d%%", i)})
	}
	title := tr(en, fmt.Sprintf("额度提醒 · %d%%", quotaPercent(st)), fmt.Sprintf("Alerts · %d%%", quotaPercent(st)))
	if st.MuteQuotaAlerts {
		title = tr(en, "额度提醒 · 已关", "Alerts · Off")
	}
	formTitle := tr(en, "额度提醒", "Quota alerts")
	return UIAction{
		ID:          "view.alerts",
		Title:       title,
		SystemImage: "bell",
		Style:       style,
		Form: &UIFormSpec{
			Title:       formTitle,
			Subtitle:    tr(en, "在首页、弹层与侧栏统一标记低额度订阅。", "Flag low-quota subscriptions across the main page, popover, and sidebar."),
			SubmitTitle: tr(en, "保存", "Save"),
			Fields: []UIFormField{
				{Key: "enabled", Kind: "toggle", Label: tr(en, "低额度提醒", "Low quota alerts"), DefaultValue: !st.MuteQuotaAlerts},
				{Key: "threshold", Kind: "choice", Label: tr(en, "剩余额度低于", "Remaining below"), DefaultValue: strconv.Itoa(quotaPercent(st)), Required: true, Choices: options, Slider: true},
			},
		},
	}
}

func (e *Engine) setQuotaAlerts(ctx context.Context, values map[string]any) {
	v, ok := parseOptionInt(values["threshold"])
	enabled, valid := values["enabled"].(bool)
	if !valid || !ok || v < 5 || v > 60 {
		e.setBanner(&statusBanner{Title: "提醒未保存", TitleEn: "Alert not saved", Message: "请选择 5% 到 60% 的阈值。", MessageEn: "Choose a value from 5% to 60%.", Tone: "warning"})
		return
	}
	e.mu.Lock()
	prev, muted := e.state.QuotaThreshold, e.state.MuteQuotaAlerts
	e.state.QuotaThreshold, e.state.MuteQuotaAlerts = v, !enabled
	snapshot := e.snapshotForSaveLocked()
	e.mu.Unlock()
	if err := e.saveState(ctx, snapshot); err != nil {
		e.mu.Lock()
		if e.state.QuotaThreshold == v && e.state.MuteQuotaAlerts == !enabled {
			e.state.QuotaThreshold, e.state.MuteQuotaAlerts = prev, muted
		}
		e.mu.Unlock()
		e.setBanner(&statusBanner{Title: "提醒未保存", TitleEn: "Alert not saved", Message: "存储暂不可用，请稍后重试。", MessageEn: "Storage unavailable. Please retry.", Tone: "warning"})
		return
	}
	e.setBanner(nil)
	e.pushAfterSyncPageAction()
}

func windowID(q store.QuotaItem) string {
	if q.Window == "" || !validWindow(q.Window) {
		return "overall"
	}
	return q.Window
}

func inWindow(qs []store.QuotaItem, window string) (store.QuotaItem, bool) {
	var best store.QuotaItem
	found := false
	for _, q := range qs {
		if q.Kind != store.QuotaKindPercent || windowID(q) != window {
			continue
		}
		if !found || quotaBindsBefore(q, best) {
			best, found = q, true
		}
	}
	return best, found
}

// Unified add-service form: quick 2-field entry (URL + Key, auto-named from host)
// while also supporting optional custom name, extra batch keys, and model override.
func quickAddAction(style string, en bool) UIAction {
	title := tr(en, "添加服务", "Add service")
	return UIAction{
		ID:          "provider.quickAdd",
		Title:       title,
		SystemImage: "plus",
		Style:       style,
		Form: &UIFormSpec{
			Title:       title,
			SubmitTitle: tr(en, "添加", "Add"),
			Subtitle:    tr(en, "Key 在本机加密保存；名称留空自动按域名命名，同一地址自动合并。", "Keys are stored encrypted locally. Leave name empty to auto-name from the URL host."),
			Fields: []UIFormField{
				{Key: "baseURL", Label: "API URL", Kind: "text", Placeholder: "https://api.example.com/v1", Required: true},
				{Key: "apiKey", Label: "API Key", Kind: "secret", Placeholder: "sk-...", Required: true},
				{Key: "name", Label: tr(en, "名称（可选）", "Name (optional)"), Kind: "text", Placeholder: tr(en, "留空自动按域名命名", "Auto-named from host if empty")},
				{Key: "extraKeys", Label: tr(en, "批量 Key（可选，每行一把）", "Extra Keys (optional, one per line)"), Kind: "multiline"},
				{Key: "selectedModel", Label: tr(en, "默认模型（可选）", "Model (optional)"), Kind: "text", Placeholder: tr(en, "留空自动选取", "Auto-select if empty")},
			},
		},
	}
}

// quickAdd handles the unified add-service form: uses explicit name if provided,
// otherwise derives a clean display name from the validated endpoint host.
func (e *Engine) quickAdd(ctx context.Context, fields map[string]any) {
	base, _, err := store.NormalizeBaseURL(stringField(fields, "baseURL"))
	if err != nil {
		en := e.isEnglish()
		e.setBanner(&statusBanner{Title: tr(en, "API 地址无效", "Invalid API URL"), Message: apiAddressMessage(err, en), Tone: "warning"})
		return
	}
	name := strings.TrimSpace(stringField(fields, "name"))
	if name == "" {
		name = hostDisplayName(base)
	}
	e.handleAddProvider(ctx, map[string]any{
		"name":          name,
		"baseURL":       base,
		"apiKey":        stringField(fields, "apiKey"),
		"extraKeys":     stringField(fields, "extraKeys"),
		"selectedModel": stringField(fields, "selectedModel"),
	})
}

// Only report periods this account actually returned. A missing period is not zero.
func accountPeriods(quotas []store.QuotaItem) []store.QuotaItem {
	var readings []store.QuotaItem
	for _, period := range periods {
		if q, ok := inWindow(quotas, period); ok {
			readings = append(readings, q)
		}
	}
	return readings
}

func periodLabel(q store.QuotaItem, mini, en bool) string {
	w := windowID(q)
	switch q.Scope {
	case "modelRequests":
		if w == "overall" {
			return tr(en, "模型次数", "Model req")
		}
		return windowShortLabelLocalized(w, en) + tr(en, " 模型", " model")
	case "requests":
		return windowShortLabelLocalized(w, en) + tr(en, " 次数", " req")
	case "fable":
		return tr(en, "Fable 周", "Fable 7D")
	case "opus":
		return tr(en, "Opus 周", "Opus 7D")
	case "sonnet":
		return tr(en, "Sonnet 周", "Sonnet 7D")
	case "shared":
		return tr(en, "月 · 共享", "Mo · Shared")
	case "chat":
		return tr(en, "月 · 聊天", "Mo · Chat")
	case "credits":
		return tr(en, "月 · 积分", "Mo · Credits")
	case "premium":
		return tr(en, "月 · 请求", "Mo · Req")
	}

	if !mini {
		switch w {
		case "fiveHour":
			return tr(en, "5 小时", "5 hours")
		case "sevenDay":
			return tr(en, "每周", "Weekly")
		case "daily":
			return tr(en, "每日", "Daily")
		case "monthly":
			return tr(en, "每月", "Monthly")
		}
	}
	if w == "monthly" {
		return tr(en, "月", "Mo")
	}
	return windowShortLabelLocalized(w, en)
}

// Keep one service row. Show the binding limit first and the other real periods beside it.
func apiPeriodReadout(readings []store.QuotaItem, en bool) (string, string, *float64) {
	lead := 0
	for i, q := range readings {
		if quotaBindsBefore(q, readings[lead]) {
			lead = i
		}
	}
	var main string
	var others []string
	var fraction *float64
	for i, q := range readings {
		value := formatPercent(q.Amount)
		if q.Unlimited {
			value = "∞"
		}
		label := periodLabel(q, true, en) + " " + value
		if lead == i {
			main = label
			if !q.Unlimited {
				fraction = floatPtr(clampUnitFraction(q.Amount / 100))
			}
		} else {
			others = append(others, label)
		}
	}
	return main, strings.Join(others, " · "), fraction
}

// applyThresholdToPeriodicCard aligns a periodic Bento card's low/critical alarm badge
// and ring tones with the user's configured QuotaThreshold / MuteQuotaAlerts preference,
// keeping main page, popover, and sidebar badge 100% consistent.
func applyThresholdToPeriodicCard(item *UIMetricItem, frac *float64, isFocused bool, st store.State, en bool) {
	if item == nil {
		return
	}
	warnAt := quotaThreshold(st)
	critAt := math.Min(0.15, warnAt)

	isQuotaAlarmBadge := item.Badge == "偏低" || item.Badge == "告急" || item.Badge == "Low" || item.Badge == "Critical"
	if st.MuteQuotaAlerts {
		if isQuotaAlarmBadge {
			item.Badge, item.BadgeTone = "", ""
		}
		if frac != nil && *frac > 0.005 {
			item.Tone = "success"
		}
		for i := range item.Rings {
			if item.Rings[i].Fraction > 0.005 {
				item.Rings[i].Tone = "success"
			}
		}
		return
	}

	// Keep ring fill colors coherent with the active user threshold.
	for i := range item.Rings {
		f := item.Rings[i].Fraction
		switch {
		case f < critAt:
			item.Rings[i].Tone = "critical"
		case f < warnAt:
			item.Rings[i].Tone = "warning"
		default:
			item.Rings[i].Tone = "success"
		}
	}

	if frac == nil {
		return
	}
	switch {
	case *frac < critAt:
		item.Tone = "critical"
		if !isFocused {
			item.Badge, item.BadgeTone = tr(en, "告急", "Critical"), "critical"
		}
	case *frac < warnAt:
		item.Tone = "warning"
		if !isFocused {
			item.Badge, item.BadgeTone = tr(en, "偏低", "Low"), "warning"
		}
	default:
		item.Tone = "success"
		if isQuotaAlarmBadge {
			item.Badge, item.BadgeTone = "", ""
		}
	}
}

func factoryCardLowestFraction(s store.LocalSubSnapshot, en bool) *float64 {
	pools := factoryPools(s.Quotas, en)
	if overall, ok := factoryOverallLowest(pools); ok && !overall.Unlimited {
		f := clampUnitFraction(overall.Amount / 100)
		return &f
	}
	return nil
}

// syncFactoryCoreRingForThreshold ensures that whenever Droid Core breaches the user's active
// low-quota threshold while the primary Standard pool is still healthy, Core is promoted to
// the 4th ring so the card's warning/critical badge and ring colors stay strictly coherent.
func syncFactoryCoreRingForThreshold(card *UIMetricItem, ls store.LocalSubSnapshot, st store.State, en bool) {
	if card == nil || st.MuteQuotaAlerts {
		return
	}
	pools := factoryPools(ls.Quotas, en)
	if len(pools) <= 1 || len(card.Rings) >= 4 {
		return
	}
	for _, r := range card.Rings {
		if r.Label == "Core" {
			return
		}
	}
	warnPct := quotaThreshold(st) * 100
	primaryLow := factoryLowest(pools[0].windows)
	secLow := factoryLowest(pools[1].windows)
	if !secLow.Unlimited && secLow.Amount < warnPct && (primaryLow.Unlimited || primaryLow.Amount >= warnPct) {
		card.Rings = append(card.Rings, UIRingItem{
			ID:       "factory-" + pools[1].id + "-" + secLow.Window,
			Label:    "Core",
			Value:    factoryLeft(secLow),
			Fraction: clampUnitFraction(secLow.Amount / 100),
			Tone:     factoryRingTone(secLow),
			Detail:   formatResetClockLocalized(secLow.ResetAt, en),
		})
	}
}

func localBalanceServiceItem(
	ls store.LocalSubSnapshot,
	numeric []store.QuotaItem,
	isFocused bool,
	activity renderActivity,
	en bool,
) map[string]any {
	sym := ls.Symbol
	if sym == "" {
		sym = "sparkles"
	}
	sub := tr(en, "本机只读", "Local read-only")
	if plan := strings.TrimSpace(ls.Plan); plan != "" {
		sub = plan + " · " + sub
	}
	item := map[string]any{
		"id":          "dir-local-" + ls.ID,
		"title":       ls.Name,
		"systemImage": sym,
		"subtitle":    sub,
		"value":       formatQuotaListLocalized(numeric, en),
		"selected":    isFocused,
	}
	if activity.localState() == ActivityRunning {
		item["status"], item["tone"] = tr(en, "更新中", "Updating"), "accent"
	} else if isFocused {
		item["status"], item["tone"] = tr(en, "盯盘", "Pinned"), "accent"
	}
	item["action"] = &UIAction{
		ID:          "edit.open",
		Title:       tr(en, "详情", "Details"),
		SystemImage: "chevron.right",
		Style:       "quiet",
		Payload:     map[string]any{"focusKind": "local", "localId": ls.ID},
	}
	return item
}

func providerBalanceServiceItem(
	p store.ProviderRecord,
	agg ProviderAggregation,
	st store.State,
	activity renderActivity,
	en bool,
) (map[string]any, bool, bool) {
	if agg.EnabledCount == 0 {
		return nil, false, false
	}
	isActivelyProbing := activity.providerState(p) == ActivityRunning
	// Never display placeholder rows for providers with zero readable quota (e.g. "不支持查额"
	// or idle untested entries) — they stay cleanly in Manage Subscriptions.
	if agg.ReadableCount == 0 && !agg.HasAttention && !isActivelyProbing {
		return nil, false, false
	}

	isFocused := isProviderFocused(st.Focus, p.ID)
	numeric := extractNumericQuotas(agg.CombinedQuotas)
	sym := providerNumericSymbol(numeric)
	if len(numeric) == 0 {
		sym = "terminal"
	}

	keyLabel := tr(en, fmt.Sprintf("%d 把 Key", agg.EnabledCount), fmt.Sprintf("%d keys", agg.EnabledCount))
	if agg.EnabledCount == 1 {
		keyLabel = tr(en, "1 把 Key", "1 key")
	}
	var subParts []string
	subParts = append(subParts, keyLabel)
	models := make(map[string]struct{})
	var firstErr string
	var samples []float64
	for _, c := range p.Credentials {
		if !c.Enabled {
			continue
		}
		if firstErr == "" {
			if c.ConnectionError != "" {
				firstErr = c.ConnectionError
			} else if c.QuotaError != "" {
				firstErr = c.QuotaError
			}
		}
		for _, name := range c.Models {
			if m := strings.TrimSpace(name); m != "" {
				models[m] = struct{}{}
			}
		}
		if agg.EnabledCount == 1 && len(c.Quotas) == 1 &&
			(c.Quotas[0].Kind == store.QuotaKindMoney || c.Quotas[0].Kind == store.QuotaKindPoints) &&
			len(c.BalanceHistory) > 1 {
			samples = c.BalanceHistory[max(0, len(c.BalanceHistory)-24):]
		}
	}
	if firstErr != "" {
		subParts = append(subParts, firstErr)
	} else if len(models) > 0 {
		subParts = append(subParts, tr(en, fmt.Sprintf("%d 个模型", len(models)), fmt.Sprintf("%d models", len(models))))
	} else if agg.IsSharedQuota && agg.EnabledCount >= 2 {
		subParts = append(subParts, tr(en, "共享额度", "Shared"))
	}

	val := emptyFallback(agg.Summary, "—")
	if agg.ReadableCount == 0 && agg.HasAttention {
		val = "—"
	}

	item := map[string]any{
		"id":          "dir-provider-" + p.ID,
		"title":       p.Name,
		"systemImage": sym,
		"subtitle":    strings.Join(subParts, " · "),
		"value":       val,
		"selected":    isFocused,
	}
	if len(samples) > 1 {
		item["samples"] = samples
		item["detail"] = tr(en, "余额走势", "Balance trend")
	}

	// Quiet baseline (host Visual Spec Principle 3): healthy rows stay clean and neutral
	// without noisy green "正常" badges; highlight only active attention, running, or pinned state.
	hasAlert := false
	state := activity.providerState(p)
	switch {
	case state == ActivityRunning:
		item["status"], item["tone"] = tr(en, "更新中", "Updating"), "accent"
	case providerAlert(p, agg, 0):
		item["status"], item["tone"] = tr(en, "需处理", "Check"), "warning"
		hasAlert = true
	case agg.ReadableCount > 0 && agg.ReadableCount < agg.EnabledCount && !agg.IsSharedQuota:
		item["status"], item["tone"] = tr(en, "部分可用", "Partial"), "warning"
		hasAlert = true
	case isFocused:
		item["status"], item["tone"] = tr(en, "盯盘", "Pinned"), "accent"
	}

	item["action"] = &UIAction{
		ID:          "edit.open",
		Title:       tr(en, "编辑", "Edit"),
		SystemImage: "chevron.right",
		Style:       "quiet",
		Payload:     map[string]any{"focusKind": "provider", "providerId": p.ID},
	}
	return item, hasAlert, true
}

const maxPopoverListRows = 100

func providerExpandableInPopover(agg ProviderAggregation) bool {
	return agg.EnabledCount >= 2 && !agg.IsSharedQuota
}

func localBalancePopoverRow(
	ls store.LocalSubSnapshot,
	numeric []store.QuotaItem,
	isFocused bool,
	activity renderActivity,
	en bool,
) UIRowItem {
	sym := ls.Symbol
	if sym == "" {
		sym = "sparkles"
	}
	sub := tr(en, "本机只读", "Local read-only")
	if plan := strings.TrimSpace(ls.Plan); plan != "" {
		sub = plan + " · " + sub
	}
	state := activity.localState()
	row := UIRowItem{
		ID:          "pop-local-" + ls.ID,
		IndentLevel: intPtr(0),
		Symbol:      sym,
		Title:       ls.Name,
		Subtitle:    sub,
		Value:       formatQuotaListLocalized(numeric, en),
		BadgeTone:   "neutral",
		State:       state,
	}
	if isFocused && state != ActivityRunning {
		row.Badge, row.BadgeTone = tr(en, "盯盘", "Pinned"), "accent"
	}
	return row
}

func providerBalancePopoverRows(
	p store.ProviderRecord,
	agg ProviderAggregation,
	st store.State,
	activity renderActivity,
	expanded bool,
	en bool,
) ([]UIRowItem, bool, bool) {
	if agg.EnabledCount == 0 {
		return nil, false, false
	}
	state := activity.providerState(p)
	isActivelyProbing := state == ActivityRunning
	// Never display placeholder rows for providers with zero readable quota (e.g. "不支持查额"
	// or idle untested entries) — they stay cleanly in Manage Subscriptions.
	if agg.ReadableCount == 0 && !agg.HasAttention && !isActivelyProbing {
		return nil, false, false
	}

	isFocused := isProviderFocused(st.Focus, p.ID)
	numeric := extractNumericQuotas(agg.CombinedQuotas)
	var sym string
	if len(numeric) > 0 {
		sym = providerNumericSymbol(numeric)
	} else {
		for _, c := range p.Credentials {
			if !c.Enabled {
				continue
			}
			if cNum := extractNumericQuotas(c.Quotas); len(cNum) > 0 {
				sym = providerNumericSymbol(cNum)
				break
			}
		}
		if sym == "" {
			sym = "terminal"
		}
	}

	expandable := providerExpandableInPopover(agg)
	isExpanded := expandable && expanded

	keyLabel := tr(en, fmt.Sprintf("%d 把 Key", agg.EnabledCount), fmt.Sprintf("%d keys", agg.EnabledCount))
	if agg.EnabledCount == 1 {
		keyLabel = tr(en, "1 把 Key", "1 key")
	}
	subParts := []string{keyLabel}
	var firstErr string
	for _, c := range p.Credentials {
		if !c.Enabled {
			continue
		}
		if c.ConnectionError != "" {
			firstErr = c.ConnectionError
			break
		}
		if c.QuotaError != "" {
			firstErr = c.QuotaError
			break
		}
	}
	if firstErr != "" && !isExpanded {
		subParts = append(subParts, firstErr)
	} else if agg.IsSharedQuota && agg.EnabledCount >= 2 {
		subParts = append(subParts, tr(en, "共享额度", "Shared"))
	}

	val := emptyFallback(agg.Summary, "—")
	if agg.ReadableCount == 0 && agg.HasAttention {
		val = "—"
	}

	parent := UIRowItem{
		ID:          "pop-provider-" + p.ID,
		IndentLevel: intPtr(0),
		Symbol:      sym,
		Title:       p.Name,
		Subtitle:    strings.Join(subParts, " · "),
		Value:       val,
		BadgeTone:   "neutral",
		State:       state,
	}

	hasAlert := false
	limit := quotaThreshold(st)
	switch {
	case state == ActivityRunning:
		// Native activity spinner in icon slot; keep row quiet without redundant badge.
	case providerAlert(p, agg, limit):
		parent.Badge, parent.BadgeTone = tr(en, "需处理", "Check"), "warning"
		hasAlert = true
	case agg.ReadableCount > 0 && agg.ReadableCount < agg.EnabledCount && !agg.IsSharedQuota:
		parent.Badge, parent.BadgeTone = tr(en, "部分可用", "Partial"), "warning"
		hasAlert = true
	case isFocused:
		parent.Badge, parent.BadgeTone = tr(en, "盯盘", "Pinned"), "accent"
	}

	if expandable {
		actionTitle := tr(en, "展开", "Expand")
		actionIcon := "chevron.down"
		if isExpanded {
			actionTitle = tr(en, "收起", "Collapse")
			actionIcon = "chevron.up"
		}
		parent.Action = &UIAction{
			ID:          "popover.provider.toggleExpand",
			Title:       actionTitle,
			SystemImage: actionIcon,
			Style:       "quiet",
			Payload:     map[string]any{"providerId": p.ID},
		}
	}

	rows := []UIRowItem{parent}
	if !isExpanded {
		return rows, hasAlert, true
	}

	enabledIdx := 0
	for _, c := range p.Credentials {
		if !c.Enabled {
			continue
		}
		enabledIdx++
		rows = append(rows, credentialPopoverChildRow(p.ID, c, enabledIdx, limit, activity, en))
	}
	return rows, hasAlert, true
}

func credentialPopoverChildRow(
	providerID string,
	c store.CredentialRecord,
	enabledIdx int,
	limit float64,
	activity renderActivity,
	en bool,
) UIRowItem {
	title := strings.TrimSpace(c.Label)
	hint := strings.TrimSpace(c.MaskedHint)
	if title == "" {
		title = hint
	}
	if title == "" {
		title = fmt.Sprintf("Key %d", enabledIdx)
	}

	var subParts []string
	if hint != "" && hint != title {
		subParts = append(subParts, hint)
	}
	if c.ConnectionError != "" {
		subParts = append(subParts, c.ConnectionError)
	} else if c.QuotaError != "" {
		subParts = append(subParts, c.QuotaError)
	}

	val := formatQuotaListLocalized(c.Quotas, en)
	if val == "" {
		switch {
		case c.QuotaError != "" && c.LastBalance != nil && !parseRFC3339OrZero(c.LastBalanceAt).IsZero():
			val = tr(en, "上次 ", "Last ") + formatQuotaCompactLocalized(*c.LastBalance, en)
		case c.QuotaUnsupported:
			val = tr(en, "不支持查额", "No quota")
		case c.QuotaNotEntitled:
			val = tr(en, "未开通", "Not entitled")
		default:
			val = "—"
		}
	}

	badge := ""
	badgeTone := "neutral"
	switch {
	case c.ConnectionState == "failed":
		badge, badgeTone = tr(en, "连接失败", "Failed"), "critical"
	case c.QuotaError != "":
		badge, badgeTone = tr(en, "查额异常", "Quota err"), "warning"
	case c.InvocationState == "failed":
		badge, badgeTone = tr(en, "调用异常", "Call err"), "warning"
	default:
		if frac := fractionFromQuota(c.Quotas); frac != nil && limit > 0 && *frac < limit {
			if *frac < 0.05 {
				badge, badgeTone = tr(en, "告急", "Critical"), "critical"
			} else {
				badge, badgeTone = tr(en, "偏低", "Low"), "warning"
			}
		}
	}

	// Keep the native subtle 6pt tree dot on settled child rows; only animate while actively probing.
	childState := ""
	if activity.enabled && activity.busyCredIDs[c.ID] {
		childState = ActivityRunning
	}

	return UIRowItem{
		ID:          "pop-cred-" + providerID + "-" + c.ID,
		IndentLevel: intPtr(1),
		Title:       title,
		Subtitle:    strings.Join(subParts, " · "),
		Value:       val,
		Badge:       badge,
		BadgeTone:   badgeTone,
		State:       childState,
	}
}

func overflowPeriodicPopoverRow(item UIMetricItem, en bool) UIRowItem {
	sym := item.Symbol
	if sym == "" {
		sym = "gauge.with.dots.needle.67percent"
	}
	row := UIRowItem{
		ID:          "pop-more-" + item.ID,
		IndentLevel: intPtr(0),
		Symbol:      sym,
		Title:       truncateDisplayWidth(item.Label, 16),
		Subtitle:    item.Detail,
		Value:       emptyFallback(item.Value, "—"),
		BadgeTone:   "neutral",
		State:       item.State,
	}
	if item.Badge != "" && (item.BadgeTone == "critical" || item.BadgeTone == "warning" || item.BadgeTone == "accent") {
		row.Badge, row.BadgeTone = item.Badge, item.BadgeTone
	}
	return row
}

// flattenPopoverRowGroups packs alert + balance + overflow groups into <= maxPopoverListRows rows.
// Parent rows are always preserved first; expanded child rows are included only when the full
// child set fits in the remaining protocol budget, otherwise the parent cleanly reverts to collapsed.
func flattenPopoverRowGroups(groups [][]UIRowItem, en bool) []UIRowItem {
	parentCount := len(groups)
	if parentCount > maxPopoverListRows {
		parentCount = maxPopoverListRows
	}
	extraBudget := maxPopoverListRows - parentCount
	out := make([]UIRowItem, 0, parentCount)
	for i := 0; i < parentCount; i++ {
		g := groups[i]
		if len(g) == 0 {
			continue
		}
		parent := g[0]
		children := g[1:]
		if len(children) > 0 && len(children) <= extraBudget {
			out = append(out, parent)
			out = append(out, children...)
			extraBudget -= len(children)
			continue
		}
		if len(children) > 0 && parent.Action != nil && parent.Action.ID == "popover.provider.toggleExpand" {
			act := *parent.Action
			act.Title = tr(en, "展开", "Expand")
			act.SystemImage = "chevron.down"
			parent.Action = &act
		}
		out = append(out, parent)
	}
	return out
}

func servicesSectionTitle(hasAlerts, hasBalances, en bool) string {
	switch {
	case hasAlerts && hasBalances:
		return tr(en, "余额与状态", "Balances & Status")
	case hasAlerts && !hasBalances:
		return tr(en, "待处理", "Needs Attention")
	default:
		return tr(en, "余额与积分", "Balances")
	}
}

// subscriptionInstruments builds the AI Bro v3.0.1–v3.2.1 declarative layout (Option A):
//   - Top: unified 1-subscription-1-card multi-ring Bento (`metrics` + `rings`) for ALL periodic
//     subscriptions (Codex, Factory, multi-period APIs) — never exploding 1 subscription into 3 dials.
//   - Bottom (Main Window): unified `instrument(layout: "services")` panel combining alerts,
//     local balance subscriptions, and custom API balances with 24-pt sparklines & anchored tools.
//   - Bottom (380pt Popover): clean `list(layout: "compact")` tree supporting 1-click in-place
//     expand/collapse (`indentLevel: 0/1`) on multi-key independent URLs with pure quota child rows.
func subscriptionInstruments(
	st store.State,
	opts Options,
	caps renderCapabilities,
	activity renderActivity,
	hints keychainImportHints,
	popoverExpanded map[string]bool,
	directory bool,
	isRefreshing bool,
	lastUpdated time.Time,
	promoteFactory bool,
	mini bool,
	en bool,
) (PageDocument, bool) {
	rows := buildSubscriptionDirectoryRows(st, opts, activity, en)
	if len(rows) == 0 {
		doc := PageDocument{Title: pluginTitle(en)}
		if !mini {
			doc.HeaderActions = []UIAction{
				quickAddAction("primary", en),
				*scanLocalAPIsAction(tr(en, "扫描本机 API", "Scan local APIs"), "secondary", en),
			}
			doc.Blocks = []UIBlock{
				{
					Type:        "empty",
					ID:          "quota-empty",
					Title:       tr(en, "暂无订阅", "No subscriptions yet"),
					SystemImage: "key.horizontal",
					Message:     tr(en, "可一键扫描本机 AI 工具已配置的 API，或手动添加服务与 Factory 账号。", "Scan APIs from local AI tools, or add a custom service or Factory account."),
					Action:      ptrAction(factoryAddAction(en, "secondary")),
				},
			}
		} else {
			doc.Blocks = []UIBlock{{
				Type:        "empty",
				ID:          "quota-empty",
				Title:       tr(en, "暂无订阅", "No subscriptions yet"),
				SystemImage: "key.horizontal",
				Message:     tr(en, "在主窗口添加服务或扫描本机 API。", "Add a service or scan local APIs in the main window."),
			}}
		}
		return doc, true
	}

	if !mini && directory {
		return accountDirectory(rows, st, opts, hints, en), true
	}

	// Ensure multi-ring Bento cards work cleanly even when a v3.0.1+ test only sets ui.instrument.
	ringCaps := caps
	ringCaps.rings = true
	if caps.instrument {
		ringCaps.visual = true
		ringCaps.chartStyles = true
	}

	var periodicCards []UIMetricItem
	var alertItems []map[string]any
	var balanceItems []map[string]any
	var popAlertGroups [][]UIRowItem
	var popBalanceGroups [][]UIRowItem

	// 1. Codex (periodic multi-ring card)
	if opts.EnableCodex {
		codexCards := buildCodexSmallCards(st, ringCaps, mini, en)
		frac := codexPrimaryFraction(st.Codex)
		isFocused := st.Focus.Kind == "codex"
		for i := range codexCards {
			if state := activity.codexState(); state != "" {
				codexCards[i].State = state
			}
			applyThresholdToPeriodicCard(&codexCards[i], frac, isFocused, st, en)
			periodicCards = append(periodicCards, codexCards[i])
		}
	}

	// 2. Local subscriptions (Factory when live quota exists + MiniMax Code / WorkBuddy / zCode / etc.)
	factoryView := resolveFactoryView(st, opts, en)
	hasVisibleFactory := false
	for _, ls := range visibleLocalSubscriptions(st, opts, en) {
		if ls.ID == store.FactoryLocalID {
			if !hasReadableFactoryQuota(ls) {
				continue
			}
			hasVisibleFactory = true
			card := factorySummaryWithMode(ls, true, mini, factoryView.FollowingActive, factoryView.ManualOverride, en)
			isFocused := st.Focus.Kind == "local" && st.Focus.LocalID == ls.ID
			if isFocused {
				card.Badge, card.BadgeTone = tr(en, "盯盘", "Pinned"), "accent"
				marker := ""
				if factoryView.FollowingActive {
					marker = tr(en, "使用中", "Active")
				} else if factoryView.ManualOverride {
					marker = tr(en, "手动", "Manual")
				}
				if marker != "" && !mini && !strings.Contains(card.Detail, marker) {
					detail := strings.Replace(card.Detail, "Droid Core ", "Core ", 1)
					if detail != "" {
						card.Detail = marker + " · " + detail
					} else {
						card.Detail = marker
					}
				}
			}
			decorateRingCardVisual(&card, ringCaps)
			card.State = activity.factoryAccountState(factoryView.Selected.ID)
			syncFactoryCoreRingForThreshold(&card, ls, st, en)
			applyThresholdToPeriodicCard(&card, factoryCardLowestFraction(ls, en), isFocused, st, en)
			periodicCards = append(periodicCards, card)
			continue
		}

		periodic := extractPeriodicQuotas(ls.Quotas)
		numeric := extractNumericQuotas(ls.Quotas)
		if len(periodic) > 0 {
			mItems, _ := buildLocalSubCardRepresentation(ls, st.Focus, ringCaps, mini, en)
			frac := fractionFromQuota(ls.Quotas)
			isFocused := st.Focus.Kind == "local" && st.Focus.LocalID == ls.ID
			for i := range mItems {
				if state := activity.localState(); state != "" {
					mItems[i].State = state
				}
				applyThresholdToPeriodicCard(&mItems[i], frac, isFocused, st, en)
				periodicCards = append(periodicCards, mItems[i])
			}
		} else if len(numeric) > 0 {
			isFocused := st.Focus.Kind == "local" && st.Focus.LocalID == ls.ID
			if mini {
				popBalanceGroups = append(popBalanceGroups, []UIRowItem{localBalancePopoverRow(ls, numeric, isFocused, activity, en)})
			} else {
				balanceItems = append(balanceItems, localBalanceServiceItem(ls, numeric, isFocused, activity, en))
			}
		}
	}

	// 3. Custom API providers: periodic APIs (e.g. openkodo) join top multi-ring Bento;
	// balance/points/failed APIs join unified `services` panel (Main Window) or expandable compact
	// tree list (Popover) alongside local balances.
	for _, p := range st.Providers {
		agg := AggregateProviderLocalized(p, en)
		periodic := extractPeriodicQuotas(agg.CombinedQuotas)
		if len(periodic) > 0 {
			mItems, _ := buildProviderCardRepresentation(p, st.Focus, ringCaps, mini, en)
			isFocused := isProviderFocused(st.Focus, p.ID)
			for i := range mItems {
				if state := activity.providerState(p); state != "" {
					mItems[i].State = state
				}
				applyThresholdToPeriodicCard(&mItems[i], agg.Fraction, isFocused, st, en)
				periodicCards = append(periodicCards, mItems[i])
			}
			continue
		}
		if mini {
			if group, hasAlert, ok := providerBalancePopoverRows(p, agg, st, activity, popoverExpanded[p.ID], en); ok {
				if hasAlert {
					popAlertGroups = append(popAlertGroups, group)
				} else {
					popBalanceGroups = append(popBalanceGroups, group)
				}
			}
			continue
		}
		if item, hasAlert, ok := providerBalanceServiceItem(p, agg, st, activity, en); ok {
			if hasAlert {
				alertItems = append(alertItems, item)
			} else {
				balanceItems = append(balanceItems, item)
			}
		}
	}

	// Combine alerts first, then quiet balances.
	serviceItems := make([]map[string]any, 0, len(alertItems)+len(balanceItems))
	serviceItems = append(serviceItems, alertItems...)
	serviceItems = append(serviceItems, balanceItems...)
	hasAlerts := len(alertItems) > 0 || len(popAlertGroups) > 0
	hasBalances := len(balanceItems) > 0 || len(popBalanceGroups) > 0

	if !mini && len(serviceItems) > 128 {
		return PageDocument{}, false
	}

	refreshedISO := ""
	if !lastUpdated.IsZero() {
		refreshedISO = lastUpdated.UTC().Format(time.RFC3339)
	}

	doc := PageDocument{
		Title:       pluginTitle(en),
		RefreshedAt: refreshedISO,
	}

	if mini {
		// 380pt Popover:
		//   1. Top multi-ring Bento (up to 4 periodic cards, balanced rows, zero truncation)
		//   2. Compact tree list (`list(layout: "compact")`): aggregated totals by default,
		//      1-click Expand/Collapse for multi-key independent URLs with pure-quota child rows
		//   3. Bottom "切换盯盘" quick action bar when >= 2 switchable targets exist
		popGroups := make([][]UIRowItem, 0, len(popAlertGroups)+len(popBalanceGroups))
		popGroups = append(popGroups, popAlertGroups...)
		popGroups = append(popGroups, popBalanceGroups...)
		if len(periodicCards) > 0 {
			selected, overflow := partitionPopoverMetricCardsWithPromote(periodicCards, st, 4, promoteFactory)
			if len(selected) > 1 {
				selected = orderRingCardsFirst(selected)
				selected, overflow = balancePopoverRows(selected, overflow, ringCaps)
			}
			applyBentoSpans(selected, 2, st.Focus, ringCaps)
			if len(selected) > 0 {
				doc.Blocks = append(doc.Blocks, UIBlock{
					Type:  "metrics",
					ID:    "pop-bento-cards",
					Style: "bento",
					Items: selected,
				})
			}
			for _, ov := range overflow {
				popGroups = append(popGroups, []UIRowItem{overflowPeriodicPopoverRow(ov, en)})
				hasBalances = true
			}
		}
		if len(popGroups) > 0 {
			title := servicesSectionTitle(hasAlerts, hasBalances, en)
			if len(periodicCards) == 0 && !hasAlerts {
				title = tr(en, "可用额度", "Balances")
			}
			doc.Blocks = append(doc.Blocks, UIBlock{
				Type:   "list",
				ID:     "pop-services",
				Title:  title,
				Layout: "compact",
				Rows:   flattenPopoverRowGroups(popGroups, en),
			})
		}
		if len(doc.Blocks) == 0 {
			doc.Blocks = []UIBlock{{
				Type:        "empty",
				ID:          "quota-unavailable",
				Title:       tr(en, "暂无可读额度", "No quota readings"),
				SystemImage: "key.horizontal",
				Message:     tr(en, "在主窗口管理订阅或添加服务。", "Manage subscriptions or add a service in the main window."),
			}}
		}
		if popActs := buildPopoverQuickActions(st, opts, hints, en); len(popActs) > 0 {
			doc.Blocks = append(doc.Blocks, UIBlock{
				Type:  "actions",
				ID:    "pop-quick-actions",
				Items: popActs,
			})
		}
		return doc, true
	}

	// Main Window (980+pt):
	//   Header: quiet summary subtitle + strictly 2 actions (`添加服务` primary + `管理订阅` secondary)
	//   Section 1: `周期额度` multi-ring Bento (1 subscription = 1 card, symmetric spans)
	//   Section 2: unified `余额与状态` / `余额与积分` / `待处理` `services` panel with anchored tools
	doc.Subtitle = buildPageSubtitle(st, opts, isRefreshing, en)
	doc.HeaderActions = []UIAction{
		quickAddAction("primary", en),
		{ID: "view.directory", Title: tr(en, "管理订阅", "Manage"), SystemImage: "slider.horizontal.3", Style: "secondary"},
	}

	if len(periodicCards) > 0 {
		ringTitle := ""
		if len(serviceItems) > 0 {
			ringTitle = tr(en, "周期额度", "Periodic Quotas")
		}
		// Keep up to 12 periodic cards in one continuous flowing Bento grid (protocol max 12).
		doc.Blocks = append(doc.Blocks, chunkMetricsBlocks("sub-cards-rings", ringTitle, periodicCards, 12, st.Focus, ringCaps)...)
	}

	// Anchored tools inside the bottom services/tools panel (zero floating bars, zero placeholders).
	// Show the Factory shortcut only when Factory currently has live readable quota; otherwise keep
	// Factory management cleanly inside "管理订阅".
	panelActions := []UIAction{
		*scanLocalAPIsAction(tr(en, "扫描本机 API", "Scan local APIs"), "quiet", en),
		alertsAction(st, "quiet", en),
	}
	if hasVisibleFactory && len(factoryView.Accounts) > 0 {
		facTitle := tr(en, "Factory 账号", "Factory accounts")
		if len(factoryView.Accounts) >= 2 {
			facTitle = tr(en, "切换 Factory 账号", "Switch Factory")
		}
		panelActions = append(panelActions, UIAction{
			ID:          "edit.open",
			Title:       facTitle,
			SystemImage: "person.2",
			Style:       "quiet",
			Payload:     map[string]any{"focusKind": "local", "localId": store.FactoryLocalID},
		})
	}

	if len(serviceItems) > 0 {
		doc.Blocks = append(doc.Blocks, UIBlock{
			Type: "instrument",
			ID:   "quota-services",
			Panel: map[string]any{
				"layout":  "services",
				"title":   servicesSectionTitle(hasAlerts, hasBalances, en),
				"items":   serviceItems,
				"actions": panelActions,
			},
		})
	} else if len(periodicCards) > 0 {
		doc.Blocks = append(doc.Blocks, UIBlock{
			Type: "instrument",
			ID:   "quota-tools",
			Panel: map[string]any{
				"layout":  "note",
				"title":   tr(en, "快捷管理", "Tools"),
				"actions": panelActions,
			},
		})
	}

	if len(doc.Blocks) == 0 {
		doc.Blocks = []UIBlock{{
			Type:        "empty",
			ID:          "quota-unavailable",
			Title:       tr(en, "暂无可读额度", "No quota readings"),
			SystemImage: "key.horizontal",
			Message:     tr(en, "打开「管理订阅」查看已配置服务与异常原因，或扫描本机 API。", "Open Manage to inspect configured services or scan local APIs."),
			Action:      &UIAction{ID: "view.directory", Title: tr(en, "管理订阅", "Manage"), Style: "secondary"},
		}}
	}

	return doc, true
}

// buildPopoverQuickActions keeps the 380pt Popover footer strictly scoped to daily high-frequency
// glance actions (never placing one-time Keychain import buttons or `...` overflow menus here).
func buildPopoverQuickActions(st store.State, opts Options, _ keychainImportHints, en bool) []UIAction {
	if countSwitchableFocusTargets(st, opts) < 2 {
		return nil
	}
	return []UIAction{{
		ID:          "focus.next",
		Title:       tr(en, "切换盯盘", "Next Pin"),
		SystemImage: "menubar.rectangle",
		Style:       "secondary",
	}}
}

func ptrAction(a UIAction) *UIAction { return &a }

// accountDirectory renders the dedicated "管理订阅" directory view:
// strictly <= 2 header actions, full filterable list of all subscriptions (including disabled,
// unsupported, and expired accounts), and anchored management tools at the bottom.
func accountDirectory(rows []UIRowItem, st store.State, opts Options, hints keychainImportHints, en bool) PageDocument {
	qs := map[string][]store.QuotaItem{}
	locals := map[string]store.LocalSubSnapshot{}
	cx := st.Codex
	if opts.EnableCodex && isCodexVisible(cx) {
		add := func(w string, v *float64, reset string) {
			if v != nil {
				qs["dir-codex"] = append(qs["dir-codex"], store.QuotaItem{Kind: store.QuotaKindPercent, Amount: *v, Window: w, ResetAt: reset})
			}
		}
		add("fiveHour", cx.FiveHourPercent, cx.FiveHourResetAt)
		add("sevenDay", cx.SevenDayPercent, cx.SevenDayResetAt)
		add("monthly", cx.MonthlyPercent, cx.MonthlyResetAt)
	}
	for _, s := range visibleLocalSubscriptions(st, opts, en) {
		id := "dir-local-" + s.ID
		if s.Status == "available" {
			qs[id] = s.Quotas
		}
		locals[id] = s
	}
	if _, hasFactory := locals["dir-local-"+store.FactoryLocalID]; !hasFactory {
		if fView := resolveFactoryView(st, opts, en); fView.Selected.ID != "" {
			a := fView.Selected
			s := store.LocalSubSnapshot{
				ID:            store.FactoryLocalID,
				Name:          "Factory · " + a.Label,
				Symbol:        "cpu",
				Status:        a.Status,
				Quotas:        a.Quotas,
				LastCheckedAt: a.CheckedAt,
			}
			if s.Status == "available" {
				qs["dir-local-"+store.FactoryLocalID] = s.Quotas
			}
			locals["dir-local-"+store.FactoryLocalID] = s
		}
	}
	apis := map[string]ProviderAggregation{}
	providers := map[string]store.ProviderRecord{}
	for _, p := range st.Providers {
		id := "dir-provider-" + p.ID
		agg := AggregateProviderLocalized(p, en)
		qs[id], apis[id], providers[id] = agg.CombinedQuotas, agg, p
	}

	doc := PageDocument{
		Title:    tr(en, "管理订阅", "Manage Subscriptions"),
		Subtitle: tr(en, "全部已接入订阅、异常排查与多账号管理", "All subscriptions, diagnostics, and account management"),
		HeaderActions: []UIAction{
			{ID: "view.quotas", Title: tr(en, "返回额度", "Back"), Style: "secondary", SystemImage: "chevron.left"},
			quickAddAction("primary", en),
		},
	}

	var shown []UIRowItem
	count, issues := len(rows), 0
	filter := ""
	if count >= mainPageFilterMinSubscriptions {
		filter = normalizePageFilter(st.PageFilter)
	}
	limit := quotaThreshold(st)
	for _, r := range rows {
		items := qs[r.ID]
		fraction := fractionFromQuota(items)
		attention := fraction != nil && *fraction < limit
		if a, ok := apis[r.ID]; ok {
			attention = providerAlert(providers[r.ID], a, limit)
		}
		if a, ok := locals[r.ID]; ok && a.ID == store.FactoryLocalID && a.Status != "available" {
			r.Subtitle = factoryCardStatus(a.Status, en)
			r.Value = "—"
			if r.Action != nil {
				r.Action.Title = tr(en, "管理账号", "Manage")
			}
			attention = true
		}
		if attention {
			issues++
		}
		periodic := len(extractPeriodicQuotas(items)) > 0
		if filter == "attention" && !attention || filter == "periodic" && !periodic || filter == "balance" && (periodic || len(items) == 0) {
			continue
		}
		shown = append(shown, r)
	}

	if count >= mainPageFilterMinSubscriptions {
		doc.Blocks = append(doc.Blocks, buildMainPageFilterRail(filter, issues, en))
	}
	if len(shown) > 0 {
		doc.Blocks = append(doc.Blocks, UIBlock{
			ID:     "subscriptions-directory",
			Type:   "list",
			Layout: "compact",
			Rows:   shown,
		})
	} else {
		doc.Blocks = append(doc.Blocks, UIBlock{
			ID:     "filter-empty",
			Type:   "empty",
			Title:  tr(en, "没有匹配的订阅", "No matching subscriptions"),
			Action: &UIAction{ID: "view.setFilter", Title: tr(en, "查看全部", "Show all"), Style: "secondary", Payload: map[string]any{"filter": ""}},
		})
	}

	manageTools := []UIAction{
		*scanLocalAPIsAction(tr(en, "扫描本机 API", "Scan local APIs"), "secondary", en),
		alertsAction(st, "secondary", en),
	}
	if _, hasFactory := locals["dir-local-"+store.FactoryLocalID]; !hasFactory {
		manageTools = append(manageTools, factoryAddAction(en, "secondary"))
	}
	// On v3.2.1+ (`host.keychain.managedInSettings`), AI Bro Host manages one-time Keychain
	// migration directly — render ZERO import buttons. On v3.2.0-only hosts, show at most ONE
	// unified sync button inside Manage Subscriptions (never split per tool).
	if !hints.ManagedInSettings && hints.HostSupports && (hints.NeedsFactory || hints.NeedsZCode) {
		manageTools = append(manageTools, keychainImportAction(hostKeychainAllProfile, "secondary", false, en))
	}
	doc.Blocks = append(doc.Blocks, UIBlock{
		ID:    "account-manage-actions",
		Type:  "actions",
		Items: manageTools,
	})
	return doc
}
