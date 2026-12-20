package service

import (
	"fmt"
	"math"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

func (caps renderCapabilities) simpleAddAction(en, mini bool) UIAction {
	var alternative *UIFormAlternative
	if caps.localImport && !mini {
		alternative = &UIFormAlternative{ID: "service.discover", Title: tr(en, "从本机导入", "Import from Mac")}
	}
	title := tr(en, "添加服务", "Add service")
	return UIAction{ID: "service.add", Title: title, Style: "primary", SystemImage: "plus",
		Form: &UIFormSpec{Alternative: alternative, Title: title, SubmitTitle: tr(en, "添加", "Add"), Fields: []UIFormField{
			{Key: "baseURL", Label: "URL", Kind: "text", Required: true, Placeholder: "https://api.example.com/v1"},
			{Key: "apiKey", Label: "Key", Kind: "secret", Required: true},
			{Key: "selectedModel", Label: tr(en, "模型", "Model"), Kind: "text", Required: true},
		}}}
}

func simpleNote(id, title, tone string, actions ...UIAction) UIBlock {
	panel := map[string]any{"layout": "note", "title": title, "tone": tone}
	if len(actions) > 0 {
		panel["actions"] = actions
	}
	return UIBlock{Type: "instrument", ID: id, Panel: panel}
}

func serviceToggle(provider store.ProviderRecord, open, en bool) UIAction {
	title, icon := tr(en, "查看服务", "Show service"), "chevron.right"
	if open {
		title, icon = tr(en, "收起", "Collapse"), "chevron.down"
	}
	return UIAction{ID: "service.detail", Style: "quiet", Title: title, SystemImage: icon, Payload: map[string]string{"providerId": provider.ID}}
}

func providerModelInfo(p store.ProviderRecord, en bool) (string, string) {
	models := map[string]bool{}
	var selected []string
	seen := map[string]bool{}
	for _, c := range p.Credentials {
		for _, model := range c.Models {
			models[model] = true
		}
		if c.SelectedModel != "" && !seen[c.SelectedModel] {
			selected = append(selected, c.SelectedModel)
			seen[c.SelectedModel] = true
		}
	}
	info := fmt.Sprintf(tr(en, "%d 把 Key", "%d keys"), len(p.Credentials))
	if en && len(p.Credentials) == 1 {
		info = "1 key"
	}
	if len(models) > 0 {
		info += fmt.Sprintf(tr(en, " · %d 个模型", " · %d models"), len(models))
	}
	detail := strings.Join(selected, " · ")
	if detail == "" {
		detail = tr(en, "未指定模型", "No model selected")
	}
	if len([]rune(detail)) > 120 {
		detail = string([]rune(detail)[:119]) + "…"
	}
	return info, detail
}

func serviceDetail(p store.ProviderRecord, en bool) map[string]any {
	_, models := providerModelInfo(p, en)
	address := p.BaseURL
	if normalized, _, err := store.NormalizeBaseURL(address); err != nil {
		address = tr(en, "地址不可用", "Address unavailable")
	} else {
		address = normalized
	}
	if len(address) > 480 {
		address = hostDisplayName(address)
	}
	// Use the full normalized address as the secondary label. No key, partial key, or local auth data reaches the view.
	return map[string]any{
		"id": "detail-" + p.ID, "title": models, "subtitle": address,
		"actions": []UIAction{{ID: "service.remove", Title: removeLabel(len(p.Credentials), en), SystemImage: "trash", Style: "quiet", Payload: map[string]string{"providerId": p.ID, "keyCount": fmt.Sprint(len(p.Credentials))}}},
	}
}

// Use the same redacted name in the picker and in saved account rows, even
// when only one of several accounts with the same name has a reading.
func factoryViewLabels(accounts []store.FactoryAccount) map[string]string {
	names := make(map[string]string, len(accounts))
	seen := map[string]int{}
	for _, a := range accounts {
		label := factoryAccountShortHandle(a.Label)
		if label == "" {
			label = "Factory"
		}
		seen[label]++
		if seen[label] > 1 {
			label = fmt.Sprintf("%s · %d", label, seen[label])
		}
		names[a.ID] = label
	}
	return names
}

func factoryChoices(accounts []store.FactoryAccount, selected string, en bool) []UIAction {
	var choices []UIAction
	labels := factoryViewLabels(accounts)
	for _, a := range accounts {
		if a.Status != "available" || len(a.Quotas) == 0 {
			continue
		}
		label := labels[a.ID]
		style := "quiet"
		if a.ID == selected {
			style = "primary"
		}
		choices = append(choices, UIAction{ID: "factory.select", Title: label, Style: style, Payload: map[string]string{"accountId": a.ID}})
	}
	if len(choices) < 2 {
		return nil
	}
	return choices
}

// Each dial belongs to a single observed pool and window. A balance and a period are never summed.
func serviceCards(id, name, symbol string, qs []store.QuotaItem, threshold float64, en bool, now time.Time) []UIMetricItem {
	periods := extractPeriodicQuotas(qs)
	var cards []UIMetricItem
	for len(periods) > 0 {
		n := min(len(periods), 4)
		modelWeek := modelAllowance(periods[0].Scope)
		for i := 1; i < n; i++ {
			if modelAllowance(periods[i].Scope) != modelWeek {
				n = i
				break
			}
		}
		key := fmt.Sprintf("%s-%d", id, len(cards))
		card := UIMetricItem{ID: key, Label: name, Symbol: symbol, Tone: "neutral", Visual: &UIVisual{DialStyle: "arc270", ShowsValue: boolPtr(false), InteractiveProbe: boolPtr(false)}}
		if modelWeek {
			card.specialized = true
			card.Label = tr(en, "Claude · 每周", "Claude · Weekly")
		}
		var firstReset time.Time
		for i, q := range periods[:n] {
			label := periodLabel(q, true, en)
			if modelWeek {
				label = strings.TrimSuffix(label, tr(en, " 周", " 7D"))
			}
			// Preserve scoped labels on earlier hosts.
			if q.Scope != "" {
				card.Visual.DialStyle = "ring360"
			}
			fraction := math.Max(0, math.Min(1, q.Amount/100))
			tone := "success"
			value := formatPercent(q.Amount)
			if q.Unlimited {
				value = "∞"
				fraction = 1
			} else if fraction < threshold {
				tone = "critical"
				if math.Round(q.Amount) >= math.Round(threshold*100) {
					value = fmt.Sprintf("<%.0f%%", threshold*100)
				}
				card.Badge, card.BadgeTone = tr(en, "告急", "Low"), "critical"
			}
			var detail string
			if at := parseRFC3339OrZero(q.ResetAt); at.After(now) && !q.Unlimited {
				detail = formatResetClockLocalized(q.ResetAt, en)
				if firstReset.IsZero() || at.Before(firstReset) {
					firstReset = at
					card.Detail = detail
					if n > 1 {
						card.Detail = label + " · " + detail
					}
				}
			}
			card.Rings = append(card.Rings, UIRingItem{ID: fmt.Sprintf("%s-%d", key, i), Label: label, Value: value, Fraction: fraction, Tone: tone, Detail: detail})
		}
		cards = append(cards, card)
		periods = periods[n:]
	}
	return cards
}

// A manual selection can expire while other accounts are still readable.
// Resolve the same account for rendering and for accepting a switch.
func readableFactoryView(st store.State, opts Options, en bool) factoryResolvedView {
	view := resolveFactoryView(st, opts, en)
	if view.Selected.Status != "available" || len(view.Selected.Quotas) == 0 {
		for _, a := range view.Accounts {
			if a.Status == "available" && len(a.Quotas) > 0 {
				view.Selected = a
				break
			}
		}
	}
	return view
}

func factoryMetric(view factoryResolvedView, preferred string, threshold float64, en bool, now time.Time) (UIMetricItem, bool) {
	account := view.Selected
	pools := factoryPools(account.Quotas, en)
	if len(pools) == 0 {
		return UIMetricItem{}, false
	}
	current := pools[0]
	var tabs []UIAction
	// The legacy ungrouped snapshot is never a third selectable tier.
	if len(pools) >= 2 && pools[0].id == "standard" && pools[1].id == "core" {
		if preferred == "core" {
			current = pools[1]
		}
		for _, p := range pools[:2] {
			style := "quiet"
			if p.id == current.id {
				style = "primary"
			}
			title := p.label
			if p.id == "core" {
				title = "Core"
			}
			tabs = append(tabs, UIAction{ID: "factory.pool", Title: title, Style: style, Payload: map[string]string{"accountId": account.ID, "pool": p.id}})
		}
	}
	title := "Factory"
	if len(tabs) == 0 {
		switch current.id {
		case "standard":
			title += " Standard"
		case "core":
			title += " Core"
		}
	}
	// Factory publishes up to three windows within each pool. Keep the
	// pool in the ring identities so no dial animates across unrelated data.
	card := serviceCards("local-"+store.FactoryLocalID+"-"+current.id, title, "cpu", current.windows, threshold, en, now)[0]
	card.ID = "local-" + store.FactoryLocalID
	card.Choices = factoryChoices(view.Accounts, account.ID, en)
	card.Tabs = tabs
	return card, true
}

// A half-width popover tile has room for three labelled dials. Keep the
// service order stable and give any four-window or account picker tile a row.
func layoutPopoverCards(cards []UIMetricItem) {
	wide := false
	for i := range cards {
		if len(cards[i].Rings) == 4 || len(cards[i].Choices) > 0 || len(cards[i].Tabs) > 0 {
			cards[i].Span = intPtr(2)
			wide = true
		}
	}
	if !wide && len(cards)%2 != 0 && canExpandBentoSpan(cards[len(cards)-1]) {
		cards[len(cards)-1].Span = intPtr(2)
	}
}

func (caps renderCapabilities) simpleServices(st store.State, opts Options, activity renderActivity, expanded string, banner *statusBanner, mini, en bool, now time.Time) PageDocument {
	doc := PageDocument{Title: pluginTitle(en), Blocks: []UIBlock{}}
	if banner != nil && (banner.Tone == "critical" || banner.Tone == "warning") {
		doc.Blocks = append(doc.Blocks, simpleNote("notice", banner.Title, "warning"))
	}
	for i := len(st.RemovedServices) - 1; i >= 0 && !mini; i-- {
		removed := st.RemovedServices[i]
		if !removed.ExpiresAt.After(now) {
			continue
		}
		undo := UIAction{ID: "service.undo", Title: tr(en, "撤销", "Undo"), Style: "quiet", Payload: map[string]string{"receipt": removed.Receipt}}
		doc.Blocks = append(doc.Blocks, simpleNote("removed-service", tr(en, "已移除 ", "Removed ")+removed.Provider.Name, "neutral", undo))
		break
	}
	var cards []UIMetricItem
	var balances, details, services []map[string]any
	threshold := quotaThreshold(st)
	if opts.EnableCodex && isCodexVisible(st.Codex) {
		cx := st.Codex
		quotas := codexQuotaItems(cx)
		items := serviceCards("codex", codexDisplayName(cx.PlanType), "chevron.left.forwardslash.chevron.right", quotas, threshold, en, now)
		for i := range items {
			items[i].State = activity.codexState()
		}
		cards = append(cards, items...)
	}
	view := readableFactoryView(st, opts, en)
	if a := view.Selected; a.Status == "available" && len(a.Quotas) > 0 {
		if card, ok := factoryMetric(view, st.Factory.ViewedPool, threshold, en, now); ok {
			card.State = activity.factoryAccountState(a.ID)
			if !caps.metricTabs && len(card.Tabs) > 0 {
				// On 3.4.0 reuse the existing picker. If it already chooses
				// accounts, keep the two actions next to the card instead.
				if len(card.Choices) == 0 {
					card.Choices = card.Tabs
				} else {
					doc.Blocks = append(doc.Blocks, UIBlock{Type: "actions", ID: "factory-pools", Items: card.Tabs})
				}
				card.Tabs = nil
			}
			cards = append([]UIMetricItem{card}, cards...)
		}
	}
	for _, s := range st.LocalSubs {
		if !opts.EnableLocalAutoDetect || s.ID == store.FactoryLocalID || !isLocalSubVisible(s) {
			continue
		}
		id := "local-" + s.ID
		cards = append(cards, serviceCards(id, s.Name, s.Symbol, s.Quotas, threshold, en, now)...)
		if numeric := extractNumericQuotas(s.Quotas); len(numeric) > 0 {
			origin := tr(en, "本机订阅", "Local subscription")
			if numeric[0].Scope == "seat" {
				origin = tr(en, "企业个人额度", "Seat allowance")
			}
			if caps.periodDetails && numeric[0].Scope != "seat" {
				origin = ""
			}
			balances = append(balances, map[string]any{"id": id, "title": s.Name, "systemImage": s.Symbol, "subtitle": origin, "value": formatQuotaListLocalized(numeric, en)})
		}
	}
	for _, p := range st.Providers {
		agg := liveProviderQuota(p, en)
		scope := keyPoolLabel(agg, en)
		detail := func() map[string]any {
			if !caps.periodDetails {
				return serviceDetail(p, en)
			}
			content := expandedService(p, scope, en)
			return map[string]any{"id": "detail-" + p.ID, "title": content["title"], "subtitle": content["subtitle"], "actions": []UIAction{content["action"].(UIAction)}}
		}
		periodic := serviceCards("api-"+p.ID, p.Name, "gauge.with.dots.needle.67percent", agg.CombinedQuotas, threshold, en, now)
		numeric := extractNumericQuotas(agg.CombinedQuotas)
		isOpen := p.ID == expanded && !mini
		toggle := serviceToggle(p, isOpen, en)
		if len(periodic) > 0 {
			periodic[0].State = activity.providerState(p)
			if !mini && len(numeric) == 0 {
				periodic[0].Disclosure = &toggle
				if isOpen {
					if caps.periodDetails {
						periodic[0].Expanded = expandedService(p, scope, en)
					} else {
						details = append(details, serviceDetail(p, en))
					}
				}
			}
			cards = append(cards, periodic...)
		}
		// A configured endpoint with no measured allowance is still removable
		// from the app. It has no reading to contribute to the wallet.
		if len(periodic) == 0 && len(numeric) == 0 {
			if !mini {
				info, _ := providerModelInfo(p, en)
				row := map[string]any{"id": "api-" + p.ID, "title": p.Name, "systemImage": "key.horizontal", "subtitle": info, "action": toggle, "selected": isOpen}
				services = append(services, row)
				if isOpen {
					services = append(services, detail())
				}
			}
			continue
		}
		if len(numeric) > 0 {
			info, _ := providerModelInfo(p, en)
			if caps.periodDetails {
				if mini {
					info = scope
				} else if scope != "" {
					info += " · " + scope
				}
			}
			value := formatQuotaListLocalized(numeric, en)
			row := map[string]any{"id": "api-" + p.ID, "title": p.Name, "systemImage": "creditcard", "subtitle": info, "value": value}
			if !mini {
				row["action"] = toggle
				row["selected"] = isOpen
			}
			balances = append(balances, row)
			if isOpen {
				balances = append(balances, detail())
			}
		}
	}
	// A missing measurement is not an absent account. The menu stays on live
	// readings when any exist. Never synthesize a dial, a zero or a balance.
	var saved []map[string]any
	noReadings := len(cards) == 0 && len(balances) == 0
	if !mini || noReadings || caps.periodDetails {
		labels := factoryViewLabels(view.Accounts)
		for _, a := range view.Accounts {
			if a.ID == store.FactoryLocalID || (a.Status == "available" && len(a.Quotas) > 0) {
				continue
			}
			title := "Factory"
			if label := labels[a.ID]; label != title && label != "" {
				title += " · " + label
			}
			row := map[string]any{"id": "saved-" + a.ID, "title": title, "systemImage": "cpu"}
			// The refresh path already checks both stores for a replacement
			// login. A transport failure, a quota 401 or an old status alone
			// must never trigger a request to sign in.
			if (!mini || caps.periodDetails) && a.Status == "session_expired" && activity.factoryAccountState(a.ID) == "" &&
				(a.Renewal == "invalid_grant" || a.Renewal == "missing_refresh" || syncedFactoryRejection(a.Renewal)) {
				row["subtitle"] = tr(en, "请在 Droid 登录此账号", "Sign in to this account in Droid")
			}
			if !mini || row["subtitle"] != nil || (!caps.periodDetails && noReadings) {
				saved = append(saved, row)
			}
		}
		if mini && noReadings && !caps.periodDetails {
			for _, p := range st.Providers {
				services = append(services, map[string]any{"id": "api-" + p.ID, "title": p.Name, "systemImage": "key.horizontal"})
			}
		}
	}
	if noReadings && len(services) == 0 && len(saved) == 0 {
		if mini && caps.periodDetails {
			if len(view.Accounts) > 0 || len(st.Providers) > 0 {
				doc.Blocks = append(doc.Blocks, UIBlock{Type: "empty", ID: "no-quota", Title: tr(en, "暂无额度", "No current quota"), SystemImage: "key.horizontal"})
			} else {
				add := caps.simpleAddAction(en, false)
				add.OpenInWindow = true
				doc.Blocks = append(doc.Blocks, UIBlock{Type: "empty", ID: "no-accounts", Title: tr(en, "未发现本机订阅", "No local subscriptions found"), SystemImage: "key.horizontal", Action: &add})
			}
			return doc
		}
		doc.Blocks = append(doc.Blocks, UIBlock{Type: "empty", ID: "no-accounts", Title: tr(en, "未发现本机订阅", "No local subscriptions found"), SystemImage: "key.horizontal", Message: "", Action: ptrAction(caps.simpleAddAction(en, mini))})
		return doc
	}
	if !mini {
		doc.HeaderActions = []UIAction{caps.simpleAddAction(en, mini)}
	}
	var base, special []UIMetricItem
	for _, c := range cards {
		if caps.periodDetails {
			periodCaptions(&c, mini)
			// The tone belongs to that window. Avoid duplicating a whole-service warning.
			c.Badge, c.BadgeTone = "", ""
			if c.specialized {
				special = append(special, c)
				continue
			}
		}
		base = append(base, c)
	}
	for _, group := range []struct {
		id, title string
		rows      []UIMetricItem
	}{
		{"periods", tr(en, "剩余额度", "Remaining quota"), base},
		{"special", tr(en, "专项额度", "Special allowances"), special},
	} {
		for i := 0; len(group.rows) > 0; i++ {
			n := min(12, len(group.rows))
			if mini {
				layoutPopoverCards(group.rows[:n])
			}
			title := ""
			if i == 0 {
				title = group.title
			}
			doc.Blocks = append(doc.Blocks, UIBlock{Type: "metrics", ID: fmt.Sprintf("%s-%d", group.id, i), Title: title, Style: "bento", Items: group.rows[:n]})
			group.rows = group.rows[n:]
		}
	}
	if len(details) > 0 {
		doc.Blocks = append(doc.Blocks, UIBlock{Type: "instrument", ID: "service-detail", Panel: map[string]any{"layout": "rows", "items": details}})
	}
	for _, group := range []struct {
		id, title string
		rows      []map[string]any
	}{
		{"balances", tr(en, "余额与积分", "Balances & credits"), balances},
		{"saved-accounts", tr(en, "已保存账号", "Saved accounts"), saved},
		{"services", tr(en, "已添加服务", "Added services"), services},
	} {
		for i := 0; len(group.rows) > 0; i++ {
			n := min(len(group.rows), 128)
			panel := map[string]any{"layout": "rows", "items": group.rows[:n]}
			if i == 0 {
				panel["title"] = group.title
			}
			doc.Blocks = append(doc.Blocks, UIBlock{Type: "instrument", ID: fmt.Sprintf("%s-%d", group.id, i), Panel: panel})
			group.rows = group.rows[n:]
		}
	}
	return doc
}
