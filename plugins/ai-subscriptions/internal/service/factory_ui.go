package service

import (
	"fmt"
	"strings"

	"aibro.plugins/ai-subscriptions/internal/store"
)

// A detected CLI credential is a distinct source until Factory confirms the same
// user and organization as a saved key. It never identifies the desktop session.
func factoryAccountViews(st store.State, opts Options, en bool) ([]store.FactoryAccount, store.FactoryAccount) {
	list := st.Factory.Clone().Accounts
	selected := st.Factory.Selected
	if opts.EnableLocalAutoDetect {
		for _, s := range st.LocalSubs {
			if s.ID != store.FactoryLocalID || !isLocalSubVisible(s) {
				continue
			}
			local := store.FactoryAccount{ID: store.FactoryLocalID, Label: tr(en, "本机 Droid", "Local Droid"), Status: s.Status, Quotas: s.Quotas, CheckedAt: s.LastCheckedAt}
			duplicate := ""
			if s.FactoryIdentity != nil && s.FactoryIdentity.UserID != "" && s.FactoryIdentity.OrgID != "" {
				local.Identity = *s.FactoryIdentity
				for _, a := range list {
					if a.Identity == local.Identity {
						duplicate = a.ID
						break
					}
				}
			}
			if duplicate == "" {
				list = append(list, local)
			} else if selected == store.FactoryLocalID {
				selected = duplicate
			}
			break
		}
	}
	for _, a := range list {
		if a.ID == selected {
			return list, a
		}
	}
	if len(list) > 0 {
		return list, list[0]
	}
	return nil, store.FactoryAccount{}
}

// Retain the Droid pin and its position while projecting just the selected
// Factory account onto every surface. Configured keys are independent of auto-detection.
func visibleLocalSubscriptions(st store.State, opts Options, en bool) []store.LocalSubSnapshot {
	_, a := factoryAccountViews(st, opts, en)
	factory := store.LocalSubSnapshot{ID: store.FactoryLocalID, Name: "Factory · " + a.Label, Symbol: "cpu", Status: a.Status, Quotas: a.Quotas, LastCheckedAt: a.CheckedAt}
	var out []store.LocalSubSnapshot
	added := false
	if opts.EnableLocalAutoDetect {
		for _, s := range st.LocalSubs {
			if s.ID == store.FactoryLocalID {
				if !added && a.ID != "" {
					out = append(out, factory)
					added = true
				}
			} else if isLocalSubVisible(s) {
				out = append(out, s)
			}
		}
	}
	if !added && a.ID != "" {
		out = append(out, factory)
	}
	return out
}

type factoryPool struct {
	id, label string
	windows   []store.QuotaItem
}

func factoryPools(quotas []store.QuotaItem, en bool) []factoryPool {
	var out []factoryPool
	for _, p := range []factoryPool{{id: "standard", label: "Standard"}, {id: "core", label: "Droid Core"}, {id: "", label: tr(en, "周期额度", "Rolling limits")}} {
		for _, q := range quotas {
			if q.Kind == store.QuotaKindPercent && q.Pool == p.id {
				p.windows = append(p.windows, q)
			}
		}
		if len(p.windows) > 0 {
			out = append(out, p)
		}
	}
	return out
}

func factoryLeft(q store.QuotaItem) string {
	if q.Unlimited {
		return "∞"
	}
	return formatPercent(q.Amount)
}

func factoryLowest(qs []store.QuotaItem) store.QuotaItem {
	best := qs[0]
	for _, q := range qs[1:] {
		if (!q.Unlimited && best.Unlimited) || q.Amount < best.Amount {
			best = q
		}
	}
	return best
}

func factoryWindow(w string, en bool) string {
	switch w {
	case "fiveHour":
		return tr(en, "5 小时", "5h")
	case "sevenDay":
		return tr(en, "7 天", "7d")
	case "monthly":
		return tr(en, "30 天", "30d")
	}
	return w
}

func factoryErrorTone(status string) string {
	switch status {
	case "invalid_key", "identity_changed", "missing_key":
		return "critical"
	default:
		return "warning"
	}
}

func factoryRingTone(w store.QuotaItem) string {
	if w.Unlimited {
		return "neutral"
	}
	return uiToneForFraction(floatPtr(w.Amount / 100))
}

func positiveMoneyQuotas(items []store.QuotaItem) []store.QuotaItem {
	var out []store.QuotaItem
	for _, q := range items {
		if q.Kind == store.QuotaKindMoney && q.Amount > 0 {
			out = append(out, q)
		}
	}
	return out
}

func factorySummary(s store.LocalSubSnapshot, rings, compact, en bool) UIMetricItem {
	label := s.Name
	if compact {
		label = truncateRunes(s.Name, 14)
	}
	item := UIMetricItem{ID: "card-local-" + store.FactoryLocalID, Label: label, Symbol: s.Symbol, Tone: "neutral", Value: "—"}
	if s.Status != "available" {
		tone := factoryErrorTone(s.Status)
		item.Tone = tone
		item.Detail = factoryStatus(s.Status, en)
		if tone == "critical" {
			item.Badge = tr(en, "失效", "Invalid")
		} else {
			item.Badge = tr(en, "异常", "Issue")
		}
		item.BadgeTone = tone
		return item
	}
	pools := factoryPools(s.Quotas, en)
	var details []string
	if len(pools) > 0 {
		first := pools[0]
		q := factoryLowest(first.windows)
		item.Value = factoryLeft(q)
		if !q.Unlimited && q.Amount < 40 {
			frac := floatPtr(q.Amount / 100)
			item.Tone = uiToneForFraction(frac)
			if q.Amount < 15 {
				item.Badge, item.BadgeTone = tr(en, "告急", "Critical"), "critical"
			} else {
				item.Badge, item.BadgeTone = tr(en, "偏低", "Low"), "warning"
			}
		}
		// Only one pool per instrument. Full readings for both are in the account view.
		if rings {
			for _, w := range first.windows {
				item.Rings = append(item.Rings, UIRingItem{
					ID:       "factory-" + first.id + w.Window,
					Label:    factoryWindow(w.Window, en),
					Value:    factoryLeft(w),
					Fraction: w.Amount / 100,
					Tone:     factoryRingTone(w),
					Detail:   formatResetClockLocalized(w.ResetAt, en),
				})
			}
		}
		details = append(details, first.label+" "+item.Value)
		for _, p := range pools[1:] {
			details = append(details, p.label+" "+factoryLeft(factoryLowest(p.windows)))
		}
	}
	// Only display extra usage balance on the summary card when positive (or when there
	// are no rolling limits). A $0 extra balance stays visible on the account detail page
	// without cluttering the Bento rings or overriding the rolling percentage in the directory.
	if posMoney := positiveMoneyQuotas(s.Quotas); len(posMoney) > 0 {
		item.Value = formatQuotaListLocalized(posMoney, en)
		if len(pools) == 0 {
			details = append(details, tr(en, "额外余额", "Extra usage balance"))
		}
	} else if len(pools) == 0 {
		if money := extractNumericQuotas(s.Quotas); len(money) > 0 {
			item.Value = formatQuotaListLocalized(money, en)
			details = append(details, tr(en, "额外余额", "Extra usage balance"))
		}
	}
	item.Detail = strings.Join(details, " · ")
	return item
}

func factoryMenuBar(s store.LocalSubSnapshot, en bool) MenuBarPayload {
	pools := factoryPools(s.Quotas, en)
	menuSnap := s
	if len(pools) > 0 {
		menuSnap.Quotas = pools[0].windows
	}
	mb := renderLocalSubMenuBar(menuSnap, en)
	item := factorySummary(s, false, false, en)
	shortName := truncateRunes(s.Name, 12)
	if len(pools) > 0 {
		q := factoryLowest(pools[0].windows)
		mb.CompactText = factoryLeft(q)
		mb.StandardText = shortName + " " + mb.CompactText
	} else {
		mb.StandardText = shortName + " " + item.Value
	}
	details := []string{s.Name}
	if strings.TrimSpace(item.Detail) != "" {
		details = append(details, item.Detail)
	}
	if len(pools) == 0 && s.Status == "available" {
		details = append(details, item.Value)
	}
	if len(pools) > 0 {
		if money := positiveMoneyQuotas(s.Quotas); len(money) > 0 {
			details = append(details, tr(en, "额外余额", "Extra usage balance")+" "+formatQuotaListLocalized(money, en))
		}
	}
	mb.DetailedText = strings.Join(details, " · ")
	if s.Status != "available" {
		mb.NeedsAttention = true
		mb.Tone = factoryErrorTone(s.Status)
	}
	mb.Tooltip = mb.DetailedText
	return mb
}

func factoryAddAction(en bool, style string) UIAction {
	title := tr(en, "添加 Factory 账号", "Add Factory account")
	return UIAction{ID: "factory.add", Title: title, SystemImage: "person.badge.plus", Style: style, Form: &UIFormSpec{Title: title,
		Subtitle: tr(en, "只读查询额度，Key 存入 AI Bro 加密凭据仓。", "Read-only quota monitoring. The key is stored in the AI Bro vault."), SubmitTitle: tr(en, "添加", "Add"), Fields: []UIFormField{
			{Key: "label", Label: tr(en, "账号名称", "Account name"), Kind: "text", Required: true},
			{Key: "apiKey", Label: "Factory API Key", Kind: "secret", Required: true},
			{Key: "region", Label: tr(en, "区域", "Region"), Kind: "choice", DefaultValue: "global", Choices: []OptionChoice{{Value: "global", Label: tr(en, "全球", "Global")}, {Value: "eu", Label: tr(en, "欧盟", "EU")}}},
		}}}
}

func factorySwitchAction(accounts []store.FactoryAccount, selected string, en bool) UIAction {
	choices := make([]OptionChoice, 0, len(accounts))
	counts := map[string]int{}
	for _, a := range accounts {
		counts[a.Label]++
	}
	for _, a := range accounts {
		label := a.Label
		if counts[label] > 1 {
			label += " · " + factoryIdentityLabel(a.Identity, en)
		}
		choices = append(choices, OptionChoice{Value: a.ID, Label: label})
	}
	return UIAction{ID: "factory.select", Title: tr(en, "切换账号", "Account"), Style: "secondary", SystemImage: "person.2",
		Form: &UIFormSpec{Title: tr(en, "查看 Factory 账号", "View Factory account"), SubmitTitle: tr(en, "查看", "View"), Fields: []UIFormField{{Key: "accountId", Label: tr(en, "账号", "Account"), Kind: "choice", DefaultValue: selected, Choices: choices, Required: true}}}}
}

func factoryIdentityLabel(id store.FactoryIdentity, en bool) string {
	if id.UserID == "" || id.OrgID == "" {
		return tr(en, "本机来源，身份未确认", "Local source, identity unverified")
	}
	return tr(en, "用户 ", "User ") + id.UserID + " · " + tr(en, "组织 ", "Org ") + id.OrgID
}

func factoryDirectoryRow(s store.LocalSubSnapshot, isFocused bool, state string, en bool) UIRowItem {
	summary := factorySummary(s, false, false, en)
	badge := codexFocusBadge(isFocused, en)
	badgeTone := rowBadgeTone(isFocused, s.Status != "available")
	if !isFocused && s.Status != "available" {
		badgeTone = factoryErrorTone(s.Status)
	}
	return UIRowItem{
		ID:        "dir-local-" + store.FactoryLocalID,
		Title:     "Factory",
		Symbol:    "cpu",
		Subtitle:  strings.TrimPrefix(s.Name, "Factory · "),
		Value:     summary.Value,
		Badge:     badge,
		BadgeTone: badgeTone,
		State:     state,
		Action:    &UIAction{ID: "edit.open", Title: tr(en, "账号", "Accounts"), Style: "quiet", SystemImage: "chevron.right", Payload: map[string]any{"focusKind": "local", "localId": store.FactoryLocalID}},
	}
}

func renderFactoryPage(st store.State, opts Options, activity renderActivity, en bool, back UIAction, blocks []UIBlock) PageDocument {
	accounts, a := factoryAccountViews(st, opts, en)
	doc := PageDocument{Title: "Factory", HeaderActions: []UIAction{back, factoryAddAction(en, "primary")}, RefreshedAt: a.CheckedAt, Blocks: blocks}
	if len(accounts) == 0 {
		doc.Blocks = append(doc.Blocks, UIBlock{Type: "empty", ID: "factory-empty", Title: tr(en, "尚无 Factory 账号", "No Factory accounts"), Message: tr(en, "添加账号后即可查看额度。", "Add an account to view its quota."), SystemImage: "person.crop.circle"})
		return doc
	}
	var rows []UIRowItem
	for _, entry := range accounts {
		r := UIRowItem{
			BadgeTone: "neutral",
			ID:        "factory-account-" + entry.ID,
			Title:     entry.Label,
			Subtitle:  factoryIdentityLabel(entry.Identity, en),
			Symbol:    "person.crop.circle",
			State:     activity.factoryAccountState(entry.ID),
		}
		if entry.ID == a.ID {
			r.Value = tr(en, "正在查看", "Viewing")
		} else {
			r.Action = &UIAction{ID: "factory.select", Title: tr(en, "查看", "View"), Style: "quiet", Payload: map[string]any{"accountId": entry.ID}}
		}
		rows = append(rows, r)
	}
	doc.Blocks = append(doc.Blocks, UIBlock{Type: "list", Layout: "compact", ID: "factory-accounts", Title: tr(en, "监控账号", "Monitored accounts"), Rows: rows})
	if a.Status != "available" {
		doc.Blocks = append(doc.Blocks, UIBlock{Type: "callout", ID: "factory-quota-status", Tone: factoryErrorTone(a.Status), Title: a.Label, Message: factoryStatus(a.Status, en)})
	} else {
		for _, p := range factoryPools(a.Quotas, en) {
			rows = nil
			for _, q := range p.windows {
				r := UIRowItem{
					BadgeTone: factoryRingTone(q),
					ID:        "factory-" + p.id + "-" + q.Window,
					Title:     factoryWindow(q.Window, en),
					Value:     factoryLeft(q),
					SecondaryValue: formatResetClockLocalized(q.ResetAt, en),
				}
				if !q.Unlimited {
					r.Progress = floatPtr(q.Amount / 100)
				} else {
					r.Value = tr(en, "不限额", "Unlimited")
				}
				rows = append(rows, r)
			}
			doc.Blocks = append(doc.Blocks, UIBlock{Type: "list", Layout: "compact", ID: "factory-pool-" + p.id, Title: p.label + tr(en, " 剩余", " remaining"), Rows: rows})
		}
		if qs := extractNumericQuotas(a.Quotas); len(qs) > 0 {
			doc.Blocks = append(doc.Blocks, UIBlock{Type: "list", Layout: "compact", ID: "factory-extra", Rows: []UIRowItem{{BadgeTone: "neutral", ID: "extra", Title: tr(en, "组织额外余额", "Organization extra usage balance"), Value: formatQuotaListLocalized(qs, en)}}})
		}
	}
	actions := []UIAction{{ID: "factory.refresh", Title: tr(en, "刷新额度", "Refresh quota"), Style: "secondary", SystemImage: "arrow.clockwise", Payload: map[string]any{"accountId": a.ID}}}
	if st.Focus.Kind != "local" || st.Focus.LocalID != store.FactoryLocalID {
		actions = append(actions, UIAction{ID: "focus.set", Title: tr(en, "菜单栏盯盘", "Pin to menu bar"), Style: "quiet", SystemImage: "menubar.rectangle", Payload: map[string]any{"focusKind": "local", "localId": store.FactoryLocalID}})
	}
	if a.ID != store.FactoryLocalID {
		actions = append(actions, UIAction{ID: "factory.remove", Title: tr(en, "移除账号", "Remove account"), Style: "destructive", Payload: map[string]any{"accountId": a.ID},
			Form: &UIFormSpec{Title: tr(en, fmt.Sprintf("移除「%s」", a.Label), "Remove "+a.Label), Subtitle: tr(en, "从 AI 订阅移除该账号及保存的 Key。", "Remove this account and its saved key from AI Subscriptions."), SubmitTitle: tr(en, "移除", "Remove"), Fields: []UIFormField{{Key: "confirm", Label: tr(en, "确认移除", "Confirm removal"), Kind: "toggle", DefaultValue: false}}}})
	}
	doc.Blocks = append(doc.Blocks, UIBlock{Type: "actions", ID: "factory-account-actions", Items: actions})
	return doc
}
