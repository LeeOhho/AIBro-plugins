package service

import (
	"fmt"
	"math"
	"sort"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

func simpleAddAction(en bool) UIAction {
	title := tr(en, "添加服务", "Add service")
	return UIAction{ID: "service.add", Title: title, Style: "primary", SystemImage: "plus",
		Form: &UIFormSpec{Title: title, SubmitTitle: tr(en, "添加", "Add"), Fields: []UIFormField{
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
		"actions": []UIAction{{ID: "service.remove", Title: tr(en, "移除", "Remove"), SystemImage: "trash", Style: "quiet", Payload: map[string]string{"providerId": p.ID}}},
	}
}

func factoryChoices(accounts []store.FactoryAccount, selected string, en bool) []UIAction {
	var choices []UIAction
	labels := map[string]int{}
	for _, a := range accounts {
		if a.Status != "available" || len(a.Quotas) == 0 {
			continue
		}
		label := factoryAccountShortHandle(a.Label)
		if label == "" {
			label = "Factory"
		}
		labels[label]++
		if labels[label] > 1 {
			label = fmt.Sprintf("%s · %d", label, labels[label])
		}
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
	sort.SliceStable(periods, func(i, j int) bool { return periods[i].Pool != "core" && periods[j].Pool == "core" })
	coreCount := 0
	for _, q := range periods {
		if q.Pool == "core" {
			coreCount++
		}
	}
	var cards []UIMetricItem
	for len(periods) > 0 {
		n := min(len(periods), 4)
		key := fmt.Sprintf("%s-%d", id, len(cards))
		card := UIMetricItem{ID: key, Label: name, Symbol: symbol, Tone: "neutral", Visual: &UIVisual{DialStyle: "arc270", ShowsValue: boolPtr(false), InteractiveProbe: boolPtr(false)}}
		var firstReset time.Time
		for i, q := range periods[:n] {
			label := periodLabel(q, true, en)
			if q.Pool == "core" {
				if coreCount == 1 {
					label = "Core"
				} else {
					label = "Core " + label
				}
			}
			fraction := math.Max(0, math.Min(1, q.Amount/100))
			tone := "success"
			value := formatPercent(q.Amount)
			if q.Unlimited {
				value = "∞"
				fraction = 1
			} else if fraction < threshold {
				tone = "critical"
				card.Badge, card.BadgeTone = tr(en, "告急", "Low"), "critical"
			}
			var detail string
			if at := parseRFC3339OrZero(q.ResetAt); at.After(now) && !q.Unlimited {
				detail = formatResetClockLocalized(q.ResetAt, en)
				if firstReset.IsZero() || at.Before(firstReset) {
					firstReset = at
					card.Detail = detail
				}
			}
			card.Rings = append(card.Rings, UIRingItem{ID: fmt.Sprintf("%s-%d", key, i), Label: label, Value: value, Fraction: fraction, Tone: tone, Detail: detail})
		}
		cards = append(cards, card)
		periods = periods[n:]
	}
	return cards
}

func simpleServices(st store.State, opts Options, activity renderActivity, expanded string, banner *statusBanner, mini, en bool, now time.Time) PageDocument {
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
	var balances, details []map[string]any
	threshold := float64(quotaPercent(st)) / 100
	hasStale := false
	if opts.EnableCodex {
		cx := st.Codex
		var quotas []store.QuotaItem
		if cx.Status == "available" || cx.Status == "freePlan" || cx.Status == "unavailable" {
			if cx.FiveHourPercent != nil {
				quotas = append(quotas, store.QuotaItem{Kind: store.QuotaKindPercent, Window: "fiveHour", Amount: *cx.FiveHourPercent, ResetAt: cx.FiveHourResetAt})
			}
			if cx.SevenDayPercent != nil {
				quotas = append(quotas, store.QuotaItem{Kind: store.QuotaKindPercent, Window: "sevenDay", Amount: *cx.SevenDayPercent, ResetAt: cx.SevenDayResetAt})
			}
			hasStale = cx.Status == "unavailable" && len(quotas) > 0
		}
		items := serviceCards("codex", codexDisplayName(cx.PlanType), "chevron.left.forwardslash.chevron.right", quotas, threshold, en, now)
		for i := range items {
			items[i].State = activity.codexState()
		}
		cards = append(cards, items...)
	}
	local := visibleLocalSubscriptions(st, opts, en)
	view := resolveFactoryView(st, opts, en)
	// An expired manual selection must not hide all the other usable accounts.
	if view.Selected.Status != "available" || len(view.Selected.Quotas) == 0 {
		for _, account := range view.Accounts {
			if account.Status != "available" || len(account.Quotas) == 0 {
				continue
			}
			view.Selected = account
			local = append(local, store.LocalSubSnapshot{ID: store.FactoryLocalID, Name: "Factory", Symbol: "cpu", Status: account.Status, Quotas: account.Quotas})
			break
		}
	}
	for _, s := range local {
		name := s.Name
		factory := s.ID == store.FactoryLocalID
		if factory {
			name = "Factory"
		}
		items := serviceCards("local-"+s.ID, name, s.Symbol, s.Quotas, threshold, en, now)
		if factory && len(items) > 0 {
			items[0].Choices = factoryChoices(view.Accounts, view.Selected.ID, en)
			items[0].State = activity.factoryAccountState(view.Selected.ID)
		}
		if mini && factory {
			cards = append(items, cards...)
		} else {
			cards = append(cards, items...)
		}
		if numeric := extractNumericQuotas(s.Quotas); len(numeric) > 0 {
			balances = append(balances, map[string]any{"id": "local-" + s.ID, "title": name, "systemImage": s.Symbol, "subtitle": tr(en, "本机订阅", "Local subscription"), "value": formatQuotaListLocalized(numeric, en)})
		}
	}
	for _, p := range st.Providers {
		agg := AggregateProviderLocalized(p, en)
		periodic := serviceCards("api-"+p.ID, p.Name, "gauge.with.dots.needle.67percent", agg.CombinedQuotas, threshold, en, now)
		numeric := extractNumericQuotas(agg.CombinedQuotas)
		if agg.HasAttention && len(agg.CombinedQuotas) > 0 {
			hasStale = true
		}
		isOpen := p.ID == expanded && !mini
		toggle := serviceToggle(p, isOpen, en)
		if len(periodic) > 0 {
			periodic[0].State = activity.providerState(p)
			if !mini && len(numeric) == 0 {
				periodic[0].Disclosure = &toggle
				if isOpen {
					details = append(details, serviceDetail(p, en))
				}
			}
			cards = append(cards, periodic...)
		}
		if len(numeric) > 0 || len(periodic) == 0 {
			info, _ := providerModelInfo(p, en)
			value := formatQuotaListLocalized(numeric, en)
			if len(numeric) == 0 {
				value = agg.Summary
				if value == "" || value == "—" {
					value = tr(en, "暂无额度", "No reading")
				}
			}
			row := map[string]any{"id": "api-" + p.ID, "title": p.Name, "systemImage": "creditcard", "subtitle": info, "value": value}
			if !mini {
				row["action"] = toggle
				row["selected"] = isOpen
			}
			balances = append(balances, row)
			if isOpen {
				balances = append(balances, serviceDetail(p, en))
			}
		}
	}
	if hasStale {
		doc.Blocks = append(doc.Blocks, simpleNote("cached", tr(en, "部分额度未更新，显示上次读数。", "Some readings are from the last update."), "warning"))
	}
	if len(cards) == 0 && len(balances) == 0 {
		doc.Blocks = append(doc.Blocks, UIBlock{Type: "empty", ID: "no-accounts", Title: tr(en, "未发现本机订阅", "No local subscriptions found"), SystemImage: "key.horizontal", Message: "", Action: ptrAction(simpleAddAction(en))})
		return doc
	}
	if !mini {
		doc.HeaderActions = []UIAction{simpleAddAction(en)}
	}
	if mini && len(cards) > 0 && (len(cards)%2 == 1 || len(cards[0].Choices) > 0) {
		span := 2
		cards[0].Span = &span
	}
	for i := 0; len(cards) > 0; i++ {
		n := min(12, len(cards))
		title := ""
		if !mini && i == 0 {
			title = tr(en, "周期额度", "Periodic quotas")
		}
		doc.Blocks = append(doc.Blocks, UIBlock{Type: "metrics", ID: fmt.Sprintf("periods-%d", i), Title: title, Style: "bento", Items: cards[:n]})
		cards = cards[n:]
	}
	if len(details) > 0 {
		doc.Blocks = append(doc.Blocks, UIBlock{Type: "instrument", ID: "service-detail", Panel: map[string]any{"layout": "rows", "items": details}})
	}
	for i := 0; len(balances) > 0; i++ {
		n := min(len(balances), 128)
		panel := map[string]any{"layout": "rows", "items": balances[:n]}
		if i == 0 {
			panel["title"] = tr(en, "余额与积分", "Balances & credits")
		}
		doc.Blocks = append(doc.Blocks, UIBlock{Type: "instrument", ID: fmt.Sprintf("balances-%d", i), Panel: panel})
		balances = balances[n:]
	}
	return doc
}
