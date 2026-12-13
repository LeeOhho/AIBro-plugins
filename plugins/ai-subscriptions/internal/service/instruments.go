package service

import (
	"context"
	"fmt"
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

func alertsAction(st store.State, en bool) UIAction {
	var options []OptionChoice
	for i := 5; i <= 60; i++ {
		options = append(options, OptionChoice{Value: strconv.Itoa(i), Label: fmt.Sprintf("%d%%", i)})
	}
	title := tr(en, "额度提醒", "Quota alerts")
	return UIAction{ID: "view.alerts", Title: title, SystemImage: "bell", Style: "quiet",
		Form: &UIFormSpec{Title: title, Subtitle: tr(en, "在侧栏标记低额度。登录和连接问题可在管理订阅中查看。", "Flag low quota in the sidebar. Check account issues under Manage subscriptions."),
			SubmitTitle: tr(en, "保存", "Save"), Fields: []UIFormField{
				{Key: "enabled", Kind: "toggle", Label: tr(en, "低额度提醒", "Low quota alerts"), DefaultValue: !st.MuteQuotaAlerts},
				{Key: "threshold", Kind: "choice", Label: tr(en, "剩余额度低于", "Remaining below"), DefaultValue: strconv.Itoa(quotaPercent(st)), Required: true, Choices: options, Slider: true},
			}}}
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
	snapshot := cloneState(e.state)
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
		if !found || (!q.Unlimited && (best.Unlimited || q.Amount < best.Amount)) {
			best, found = q, true
		}
	}
	return best, found
}

func quickAddAction(style string, en bool) UIAction {
	title := tr(en, "添加服务", "Add service")
	return UIAction{
		ID: "provider.quickAdd", Title: title, SystemImage: "plus", Style: style,
		Form: &UIFormSpec{
			Title: title, SubmitTitle: tr(en, "添加", "Add"),
			Subtitle: tr(en, "Key 在本机加密保存。同一地址会合并到已有服务。", "Keys are encrypted locally. Matching URLs use the existing service."),
			Fields: []UIFormField{
				{Key: "baseURL", Label: "URL", Kind: "text", Placeholder: "https://api.example.com/v1", Required: true},
				{Key: "apiKey", Label: "Key", Kind: "secret", Required: true},
				{Key: "selectedModel", Label: tr(en, "模型", "Model"), Kind: "text", Placeholder: tr(en, "留空自动选取", "Auto-select if empty")},
			},
		},
	}
}

// The ordinary form names a newly created service from the validated endpoint host.
// The existing import form and aliases remain available in the full directory.
func (e *Engine) quickAdd(ctx context.Context, fields map[string]any) {
	base, _, err := store.NormalizeBaseURL(stringField(fields, "baseURL"))
	if err != nil {
		en := e.isEnglish()
		e.setBanner(&statusBanner{Title: tr(en, "API 地址无效", "Invalid API URL"), Message: apiAddressMessage(err, en), Tone: "warning"})
		return
	}
	e.handleAddProvider(ctx, map[string]any{
		"name": hostDisplayName(base), "baseURL": base, "apiKey": stringField(fields, "apiKey"),
		"selectedModel": stringField(fields, "selectedModel"),
	})
}

func subscriptionInstruments(st store.State, opts Options, activity renderActivity, window string, mini, en bool) (PageDocument, bool) {
	rows := buildSubscriptionDirectoryRows(st, opts, activity, en)
	if len(rows) == 0 {
		doc := PageDocument{Title: pluginTitle(en)}
		if !mini {
			doc.HeaderActions = []UIAction{
				quickAddAction("primary", en),
				*scanLocalAPIsAction(tr(en, "扫描本机 API", "Scan local APIs"), "quiet", en),
				factoryAddAction(en, "quiet"),
			}
		}
		message := tr(en, "添加服务或扫描本机 API，查看余额与额度。", "Add a service or scan local APIs to see balances and quotas.")
		if mini {
			message = tr(en, "在主窗口添加服务。", "Add a service in the main window.")
		}
		doc.Blocks = []UIBlock{{Type: "empty", ID: "quota-empty", Title: tr(en, "暂无订阅", "No subscriptions yet"), SystemImage: "key.horizontal", Message: message}}
		return doc, true
	}
	// Keep IDs and edit actions aligned with the existing directory; never send a
	// provider record or credential to the host renderer.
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
	}
	for _, s := range visibleLocalSubscriptions(st, opts, en) {
		id := "dir-local-" + s.ID
		if s.Status == "available" {
			qs[id] = s.Quotas
		}
		locals[id] = s
	}
	aggregates := map[string]ProviderAggregation{}
	providers := map[string]store.ProviderRecord{}
	for _, p := range st.Providers {
		id := "dir-provider-" + p.ID
		agg := AggregateProviderLocalized(p, en)
		qs[id], aggregates[id], providers[id] = agg.CombinedQuotas, agg, p
	}
	if !mini && window == "directory" {
		return accountDirectory(rows, qs, locals, aggregates, st, en), true
	}
	available := map[string]bool{}
	localWindows := map[string]bool{}
	for id, all := range qs {
		for _, q := range all {
			if q.Kind == store.QuotaKindPercent {
				available[windowID(q)] = true
				if !strings.HasPrefix(id, "dir-provider-") {
					localWindows[windowID(q)] = true
				}
			}
		}
	}
	if !available[window] {
		window = ""
		for _, w := range periods {
			if localWindows[w] || len(localWindows) == 0 && available[w] {
				window = w
				break
			}
		}
	}
	var choices []UIAction
	for _, w := range periods {
		if !available[w] {
			continue
		}
		label := windowShortLabelLocalized(w, en)
		switch w {
		case "fiveHour":
			label = tr(en, "5 小时", "5 hours")
		case "sevenDay":
			label = tr(en, "每周", "Weekly")
		case "daily":
			label = tr(en, "每日", "Daily")
		case "monthly":
			label = tr(en, "每月", "Monthly")
		}
		style := "quiet"
		if w == window {
			style = "primary"
		}
		choices = append(choices, UIAction{ID: "view.window", Title: label, Style: style, Payload: map[string]any{"filter": w}})
	}

	alert := alertsAction(st, en)
	type row = map[string]any
	var plans, services, balances []row
	for _, r := range rows {
		if r.ID == "dir-add-factory" {
			continue
		}
		entry := row{"id": r.ID, "title": r.Title, "systemImage": r.Symbol, "selected": r.BadgeTone == "accent"}
		if !mini {
			entry["action"] = r.Action
		}
		q, found := inWindow(qs[r.ID], window)
		if agg, isAPI := aggregates[r.ID]; isAPI {
			// Only usable readings compete for space in the tray. Keep the edit
			// route and the reason for missing quota in the full window.
			if agg.EnabledCount == 0 || (mini && agg.ReadableCount == 0) {
				continue
			}
			provider := providers[r.ID]
			entry["subtitle"], entry["systemImage"], entry["action"] = r.Subtitle, "terminal", r.Action
			if !mini {
				models := make(map[string]struct{})
				for _, c := range provider.Credentials {
					if !c.Enabled {
						continue
					}
					for _, name := range c.Models {
						if model := strings.TrimSpace(name); model != "" {
							models[model] = struct{}{}
						}
					}
					// A currency balance has no denominator. Only plot history when
					// it belongs to the exact credential shown in this row.
					if agg.EnabledCount == 1 && len(c.Quotas) == 1 && c.Quotas[0].Kind == store.QuotaKindMoney && len(c.BalanceHistory) > 1 {
						entry["samples"] = c.BalanceHistory[max(0, len(c.BalanceHistory)-24):]
						entry["detail"] = tr(en, "余额历史", "Balance history")
					}
				}
				if len(models) > 0 {
					entry["subtitle"] = strings.TrimPrefix(r.Subtitle, "API · ") + tr(en, fmt.Sprintf(" · %d 个模型", len(models)), fmt.Sprintf(" · %d models", len(models)))
				}
			}
			status, tone := tr(en, "正常", "Active"), "success"
			switch {
			case providerAlert(provider, agg, 0):
				status, tone = tr(en, "需处理", "Check"), "warning"
			case agg.ReadableCount == 0:
				status, tone = tr(en, "无额度信息", "No quota"), "neutral"
			case agg.ReadableCount < agg.EnabledCount && !agg.IsSharedQuota:
				status, tone = tr(en, "部分可用", "Partial"), "warning"
			}
			entry["value"] = r.Value
			if found && !q.Unlimited {
				f := floatPtr(q.Amount / 100)
				entry["progress"], entry["value"] = f, windowShortLabelLocalized(window, en)+" "+formatPercent(q.Amount)
				if agg.ReadableCount > 0 && tone == "success" && *f < quotaThreshold(st) {
					status, tone = tr(en, "额度不足", "Low"), "warning"
				}
			} else if agg.Fraction != nil && len(extractPeriodicQuotas(qs[r.ID])) == 0 {
				entry["progress"] = agg.Fraction
			}
			if r.State == ActivityRunning {
				status, tone = tr(en, "更新中", "Updating"), "accent"
			}
			if tone != "neutral" || r.Value == "" || r.Value == "—" {
				entry["status"], entry["tone"] = status, tone
			}
			services = append(services, entry)
			continue
		}
		var history []float64
		if r.ID == "dir-codex" {
			entry["title"], entry["systemImage"] = "Codex", "chevron.left.chevron.right"
			if plan := strings.TrimSpace(strings.TrimPrefix(codexDisplayName(cx.PlanType), "Codex")); plan != "" {
				entry["badge"] = plan
			}
			switch window {
			case "fiveHour":
				history = cx.HistoryFiveHour
			case "sevenDay":
				history = cx.HistorySevenDay
			}
		} else if s, ok := locals[r.ID]; ok {
			if plan := strings.TrimSpace(s.Plan); plan != "" {
				entry["badge"] = plan
				if title, ok := strings.CutSuffix(r.Title, " "+plan); ok && strings.TrimSpace(title) != "" {
					entry["title"] = title
				}
			}
			if s.ID == store.FactoryLocalID {
				entry["systemImage"] = "rectangle.split.2x1"
			}
			if s.Status != "available" {
				continue
			}
		}
		if found {
			if q.Unlimited {
				entry["value"], entry["status"] = "∞", tr(en, "不限量", "Unlimited")
			} else {
				f := floatPtr(q.Amount / 100)
				entry["value"], entry["unit"] = strings.TrimSuffix(formatPercent(q.Amount), "%"), "%"
				entry["progress"], entry["tone"] = f, uiToneForFraction(f)
				entry["status"] = tr(en, "剩余", "left")
				entry["detail"] = tr(en, "本周期已用 ", "Used this cycle ") + formatPercent(100-*f*100)
				if q.Pool != "" {
					entry["badge"] = q.Pool
				}
				if len(history) >= 2 && !mini {
					var used []float64
					for _, level := range history[max(0, len(history)-48):] {
						used = append(used, 1-clampUnitFraction(level))
					}
					entry["samples"] = used
				}
			}
			if t, err := time.Parse(time.RFC3339, q.ResetAt); err == nil {
				stamp := "01-02 15:04"
				if window == "fiveHour" {
					stamp = "15:04"
				}
				entry["subtitle"] = t.Local().Format(stamp)
			}
		} else {
			// A missing window is neither zero nor a quota. Keep monetary
			// balances in their own rows; other periods remain selectable.
			if len(extractPeriodicQuotas(qs[r.ID])) == 0 && len(qs[r.ID]) > 0 && r.Value != "" && r.Value != "—" {
				entry["value"] = r.Value
				balances = append(balances, entry)
			}
			continue
		}
		plans = append(plans, entry)
	}
	manage := UIAction{ID: "view.directory", Title: tr(en, "管理订阅", "Manage subscriptions"), Style: "quiet"}
	doc := PageDocument{Title: pluginTitle(en)}
	if !mini {
		doc.HeaderActions = []UIAction{alert, manage}
	}
	add := func(id string, p row) {
		if len(doc.Blocks) == 0 && len(choices) > 1 {
			p["choices"] = choices
			if mini {
				p["title"] = tr(en, "可用额度", "Remaining")
			}
		}
		doc.Blocks = append(doc.Blocks, UIBlock{ID: id, Type: "instrument", Panel: p})
	}
	if mini {
		if len(plans) > 3 {
			for i := 3; i < len(plans); i++ {
				if plans[i]["selected"] == true {
					plans[2] = plans[i]
					break
				}
			}
			plans = plans[:3]
		}
		if len(services) > 4 {
			services = services[:4]
		}
	}
	if len(plans) > 12 || len(services) > 128 || len(balances) > 128 {
		return PageDocument{}, false
	}
	if len(plans) > 0 {
		deck := row{"layout": "dials", "items": plans}
		if mini {
			deck["title"] = tr(en, "可用额度", "Remaining")
		}
		if len(choices) == 1 {
			if mini {
				deck["title"] = choices[0].Title + " · " + tr(en, "剩余额度", "Remaining")
			}
			if !mini {
				for _, plan := range plans {
					if status, ok := plan["status"].(string); ok {
						plan["status"] = choices[0].Title + " · " + status
					}
				}
			}
		}
		add("quota-deck", deck)
	}
	if len(balances) > 0 {
		add("quota-balances", row{"layout": "rows", "title": tr(en, "余额", "Balances"), "items": balances})
	}
	actions := []UIAction{quickAddAction("secondary", en), *scanLocalAPIsAction(tr(en, "扫描本机 API", "Scan local APIs"), "quiet", en), factoryAddAction(en, "quiet"), *addProviderAction(tr(en, "命名与批量添加", "Name & add multiple keys"), "quiet", en)}
	if len(services) > 0 {
		p := row{"layout": "services", "items": services}
		if !mini {
			p["title"], p["actions"] = tr(en, "自定义 API", "API accounts"), actions
		}
		add("quota-services", p)
	} else if !mini && len(doc.Blocks) > 0 {
		add("quota-add", row{"layout": "note", "title": tr(en, "自定义 API", "API accounts"), "actions": actions})
	}
	if len(doc.Blocks) == 0 {
		message := tr(en, "在主窗口管理订阅或添加服务。", "Manage subscriptions in the main window.")
		if !mini {
			message = tr(en, "打开管理订阅查看登录状态，或添加其他服务。", "Manage subscriptions to check sign-in or add a service.")
			doc.HeaderActions = []UIAction{manage, quickAddAction("primary", en)}
		}
		doc.Blocks = []UIBlock{{Type: "empty", ID: "quota-unavailable", Title: tr(en, "暂无可读额度", "No quota readings"), SystemImage: "key.horizontal", Message: message}}
	}
	return doc, true
}

// Management owns the complete account list, including unavailable accounts.
// Apply the chosen filter to the rows themselves, not a second grid above them.
func accountDirectory(rows []UIRowItem, quotas map[string][]store.QuotaItem, locals map[string]store.LocalSubSnapshot, apis map[string]ProviderAggregation, st store.State, en bool) PageDocument {
	doc := PageDocument{Title: tr(en, "管理订阅", "Manage subscriptions"), HeaderActions: []UIAction{
		{ID: "view.quotas", Title: tr(en, "返回额度", "Back to quotas"), Style: "secondary", SystemImage: "chevron.left"},
		*scanLocalAPIsAction(tr(en, "扫描本机 API", "Scan local APIs"), "quiet", en), quickAddAction("primary", en),
	}}
	var shown []UIRowItem
	count, issues := 0, 0
	for _, r := range rows {
		if r.ID != "dir-add-factory" {
			count++
		}
	}
	filter := ""
	if count >= mainPageFilterMinSubscriptions {
		filter = normalizePageFilter(st.PageFilter)
	}
	for _, r := range rows {
		if r.ID == "dir-add-factory" {
			if filter == "" {
				shown = append(shown, r)
			}
			continue
		}
		qs := quotas[r.ID]
		fraction := fractionFromQuota(qs)
		attention := fraction != nil && *fraction < quotaThreshold(st)
		if a, ok := apis[r.ID]; ok {
			attention = attention || a.HasAttention
		}
		if a, ok := locals[r.ID]; ok && a.ID == store.FactoryLocalID && a.Status != "available" {
			r.Subtitle = factoryCardStatus(a.Status, en)
			r.Value = ""
			if r.Action != nil {
				r.Action.Title = tr(en, "管理账号", "Manage accounts")
			}
			attention = true
		}
		if attention {
			issues++
		}
		periodic := len(extractPeriodicQuotas(qs)) > 0
		if filter == "attention" && !attention || filter == "periodic" && !periodic || filter == "balance" && (periodic || len(qs) == 0) {
			continue
		}
		shown = append(shown, r)
	}
	if count >= mainPageFilterMinSubscriptions {
		doc.Blocks = append(doc.Blocks, buildMainPageFilterRail(filter, issues, en))
	}
	if len(shown) > 0 {
		doc.Blocks = append(doc.Blocks, UIBlock{ID: "subscriptions-directory", Type: "list", Layout: "compact", Rows: shown})
	} else {
		doc.Blocks = append(doc.Blocks, UIBlock{ID: "filter-empty", Type: "empty", Title: tr(en, "没有匹配的订阅", "No matching subscriptions"), Action: &UIAction{ID: "view.setFilter", Title: tr(en, "查看全部", "Show all"), Style: "quiet", Payload: map[string]any{"filter": ""}}})
	}
	doc.Blocks = append(doc.Blocks, UIBlock{ID: "account-import", Type: "actions", Items: []UIAction{*addProviderAction(tr(en, "命名与批量添加", "Name and import keys"), "quiet", en)}})
	return doc
}
