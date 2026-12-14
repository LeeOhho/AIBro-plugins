package service

import (
	"fmt"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

type factoryResolvedView struct {
	Accounts        []store.FactoryAccount
	Selected        store.FactoryAccount
	ActiveAccountID string                      // ID of the account currently active on this Mac, or ""
	LocalActive     *store.FactoryActiveSession // non-secret local active session, if detected
	FollowMode      string                      // persisted follow mode ("" auto | "manual")
	FollowingActive bool                        // true when Selected matches ActiveAccountID
	ManualOverride  bool                        // true when FollowMode == manual and ActiveAccountID != Selected.ID
}

// matchFactoryActiveSessionID resolves which monitored Factory account is currently active
// on this Mac. Opaque SHA-256 of ~/.factory/auth.v2.loginkeychain takes priority so a fresh
// switch is recognized immediately without touching Droid's cache/feature-flags.json.
func matchFactoryActiveSessionID(accounts []store.FactoryAccount, localActive *store.FactoryActiveSession) string {
	if localActive == nil {
		return ""
	}
	if localActive.AuthBlobSHA256 != "" {
		for _, a := range accounts {
			if a.AuthBlobSHA256 != "" && a.AuthBlobSHA256 == localActive.AuthBlobSHA256 {
				return a.ID
			}
		}
	}
	return matchFactoryAccountID(accounts, localActive.Identity)
}

// matchFactoryAccountID matches a local active identity against monitored Factory accounts.
// Exact (UserID, OrgID) always wins. If OrgID encodings differ between local cache and
// /api/cli/whoami, it safely falls back to UserID ONLY when exactly one account has that UserID.
func matchFactoryAccountID(accounts []store.FactoryAccount, id store.FactoryIdentity) string {
	if id.UserID == "" {
		return ""
	}
	if id.OrgID != "" {
		for _, a := range accounts {
			if a.Identity == id {
				return a.ID
			}
		}
	}
	matched := ""
	count := 0
	for _, a := range accounts {
		if a.Identity.UserID != "" && a.Identity.UserID == id.UserID {
			matched = a.ID
			count++
		}
	}
	if count == 1 {
		return matched
	}
	return ""
}

func formatFactoryTier(raw string) string {
	p := strings.ToLower(strings.TrimSpace(raw))
	if p == "" {
		return ""
	}
	switch {
	case strings.HasPrefix(p, "enterprise"):
		return "Enterprise"
	case strings.HasPrefix(p, "team"):
		return "Team"
	case strings.HasPrefix(p, "max"):
		return "Max"
	case strings.HasPrefix(p, "pro"):
		return "Pro"
	case strings.HasPrefix(p, "business"):
		return "Business"
	case strings.HasPrefix(p, "free"):
		return "Free"
	default:
		if idx := strings.IndexAny(p, "_- "); idx > 0 {
			p = p[:idx]
		}
		r := []rune(p)
		if len(r) == 0 || len(r) > 12 {
			return ""
		}
		if r[0] >= 'a' && r[0] <= 'z' {
			r[0] -= 'a' - 'A'
		}
		return string(r)
	}
}

// resolveFactoryView combines saved Factory API accounts with optional non-Keychain
// local CLI readings and non-secret ~/.factory active session metadata.
// Mode A default: automatically follows the locally active Factory account unless the
// user explicitly picked another account to inspect.
func resolveFactoryView(st store.State, opts Options, en bool) factoryResolvedView {
	list := st.Factory.Clone().Accounts
	selectedID := st.Factory.Selected
	var localActive *store.FactoryActiveSession
	localFallbackActiveID := ""

	if opts.EnableLocalAutoDetect {
		if st.Factory.LocalActive != nil {
			cp := *st.Factory.LocalActive
			localActive = &cp
		}
		for _, s := range st.LocalSubs {
			if s.ID != store.FactoryLocalID || !isLocalSubVisible(s) {
				continue
			}
			local := store.FactoryAccount{ID: store.FactoryLocalID, Label: tr(en, "本机 Droid", "Local Droid"), Status: s.Status, Quotas: s.Quotas, CheckedAt: s.LastCheckedAt}
			duplicate := ""
			if s.FactoryIdentity != nil && s.FactoryIdentity.UserID != "" && s.FactoryIdentity.OrgID != "" {
				local.Identity = *s.FactoryIdentity
				// Live CLI whoami takes precedence over cached ~/.factory metadata.
				tier := ""
				if localActive != nil && localActive.Identity == local.Identity {
					tier = localActive.Tier
				}
				localActive = &store.FactoryActiveSession{
					Identity:   local.Identity,
					Tier:       tier,
					Source:     "cli_auth",
					ObservedAt: s.LastCheckedAt,
				}
				for _, a := range list {
					if a.Identity == local.Identity {
						duplicate = a.ID
						break
					}
				}
			} else {
				localFallbackActiveID = store.FactoryLocalID
			}
			if duplicate == "" {
				list = append(list, local)
			} else if selectedID == store.FactoryLocalID {
				selectedID = duplicate
			}
			break
		}
	}

	activeID := matchFactoryActiveSessionID(list, localActive)
	if activeID != "" && localActive != nil && localActive.AuthBlobSHA256 != "" && localActive.Identity.UserID != "" {
		// If auth blob hash matched an account whose identity differs from stale cached metadata,
		// avoid displaying the previous account's cached tier.
		for _, a := range list {
			if a.ID == activeID && a.AuthBlobSHA256 == localActive.AuthBlobSHA256 && a.Identity != localActive.Identity {
				localActive.Tier = ""
				break
			}
		}
	}
	if activeID == "" && localFallbackActiveID != "" {
		activeID = localFallbackActiveID
	}

	view := factoryResolvedView{
		Accounts:        list,
		ActiveAccountID: activeID,
		LocalActive:     localActive,
		FollowMode:      st.Factory.FollowMode,
	}
	if len(list) == 0 {
		return view
	}

	// Mode A auto-follow: prefer the matched local active account unless manually overridden.
	if st.Factory.FollowMode != store.FactoryFollowManual && activeID != "" {
		for _, a := range list {
			if a.ID == activeID {
				view.Selected = a
				view.FollowingActive = true
				return view
			}
		}
	}

	for _, a := range list {
		if a.ID == selectedID {
			view.Selected = a
			break
		}
	}
	if view.Selected.ID == "" {
		// Prefer the first account that currently holds live readable quota so an expired
		// account never shadows a healthy account when no explicit selection exists.
		for _, a := range list {
			if a.Status == "available" && len(a.Quotas) > 0 {
				view.Selected = a
				break
			}
		}
		if view.Selected.ID == "" {
			view.Selected = list[0]
		}
	}
	if activeID != "" {
		if view.Selected.ID == activeID {
			view.FollowingActive = true
		} else if st.Factory.FollowMode == store.FactoryFollowManual {
			view.ManualOverride = true
		}
	}
	return view
}

// A detected CLI credential is a distinct source until Factory confirms the same
// user and organization as a saved key.
func factoryAccountViews(st store.State, opts Options, en bool) ([]store.FactoryAccount, store.FactoryAccount) {
	v := resolveFactoryView(st, opts, en)
	return v.Accounts, v.Selected
}

// hasReadableFactoryQuota reports whether a Factory snapshot holds live, readable quota.
// Accounts with expired sessions, no limits, or empty quotas are NOT shown on Home, Popover,
// Menu Bar, or Badge; they remain manageable inside Manage Subscriptions.
func hasReadableFactoryQuota(s store.LocalSubSnapshot) bool {
	if s.Status != "available" || len(s.Quotas) == 0 {
		return false
	}
	return len(factoryPools(s.Quotas, false)) > 0 || len(extractNumericQuotas(s.Quotas)) > 0
}

// Retain the Droid pin and its position while projecting just the selected Factory account
// when it actually holds live readable quota. No-quota/expired accounts stay in Manage Subscriptions.
func visibleLocalSubscriptions(st store.State, opts Options, en bool) []store.LocalSubSnapshot {
	_, a := factoryAccountViews(st, opts, en)
	factory := store.LocalSubSnapshot{ID: store.FactoryLocalID, Name: "Factory · " + a.Label, Symbol: "cpu", Status: a.Status, Quotas: a.Quotas, LastCheckedAt: a.CheckedAt}
	factoryVisible := a.ID != "" && hasReadableFactoryQuota(factory)
	var out []store.LocalSubSnapshot
	added := false
	if opts.EnableLocalAutoDetect {
		for _, s := range st.LocalSubs {
			if s.ID == store.FactoryLocalID {
				if !added && factoryVisible {
					out = append(out, factory)
					added = true
				}
			} else if isLocalSubVisible(s) {
				out = append(out, s)
			}
		}
	}
	if !added && factoryVisible {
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
	case "session_expired", "invalid_key", "identity_changed", "missing_snapshot", "missing_key":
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

func abbreviateEmailLocal(local string, maxWidth, headRunes, tailRunes int) string {
	local = strings.TrimSpace(local)
	if local == "" {
		return ""
	}
	if displayWidth(local) <= maxWidth {
		return local
	}
	r := []rune(local)
	if len(r) <= headRunes+tailRunes+1 {
		return local
	}
	return string(r[:headRunes]) + "…" + string(r[len(r)-tailRunes:])
}

func factoryAccountShortHandle(fullName string) string {
	acct := strings.TrimSpace(strings.TrimPrefix(fullName, "Factory · "))
	if acct == "" {
		return ""
	}
	if at := strings.IndexByte(acct, '@'); at >= 0 {
		local := strings.TrimSpace(acct[:at])
		if local == "" {
			return ""
		}
		return abbreviateEmailLocal(local, 10, 4, 3)
	}
	if displayWidth(acct) > 10 {
		return truncateDisplayWidth(acct, 10)
	}
	return acct
}

func factoryCardLabel(fullName string, compact bool) string {
	if compact {
		// In the 380pt popover (176pt per column), a header badge leaves ~86pt for the title;
		// keep the title cleanly "Factory" and display the full abbreviated account handle in
		// the full-width footer Detail so it never truncates into double-ellipsis ("ze……").
		return "Factory"
	}
	acct := strings.TrimSpace(strings.TrimPrefix(fullName, "Factory · "))
	if acct == "" {
		return "Factory"
	}
	if at := strings.IndexByte(acct, '@'); at >= 0 {
		local := strings.TrimSpace(acct[:at])
		if local == "" {
			return "Factory"
		}
		return "Factory · " + abbreviateEmailLocal(local, 10, 4, 3)
	}
	if displayWidth(acct) > 8 {
		return "Factory"
	}
	return "Factory · " + acct
}

func displayWidth(s string) int {
	total := 0
	for _, r := range s {
		total += runeDisplayWidth(r)
	}
	return total
}

func factoryOverallLowest(pools []factoryPool) (store.QuotaItem, bool) {
	var best store.QuotaItem
	found := false
	for _, p := range pools {
		if len(p.windows) == 0 {
			continue
		}
		q := factoryLowest(p.windows)
		if !found || (!q.Unlimited && best.Unlimited) || (!q.Unlimited && !best.Unlimited && q.Amount < best.Amount) {
			best = q
			found = true
		}
	}
	return best, found
}

func factoryCardStatus(status string, en bool) string {
	switch status {
	case "no_limits":
		return tr(en, "无周期额度", "No limits")
	case "session_expired", "invalid_key":
		return tr(en, "登录已过期", "Expired")
	case "missing_snapshot", "missing_key":
		return tr(en, "缺少登录", "No login")
	case "keychain_unavailable":
		return tr(en, "待导入密钥", "Key needed")
	case "forbidden":
		return tr(en, "无权读取", "No access")
	case "rate_limited":
		return tr(en, "请求频繁", "Rate limited")
	case "unverified":
		return tr(en, "身份未确认", "Unverified")
	case "identity_changed":
		return tr(en, "身份已变化", "ID changed")
	case "vault_unavailable":
		return tr(en, "凭据仓异常", "Vault error")
	default:
		return tr(en, "暂不可读", "Unavailable")
	}
}

func factorySummary(s store.LocalSubSnapshot, rings, compact, isActive, en bool) UIMetricItem {
	return factorySummaryWithMode(s, rings, compact, isActive, false, en)
}

func factorySummaryWithMode(s store.LocalSubSnapshot, rings, compact, isActive, manualOverride, en bool) UIMetricItem {
	label := factoryCardLabel(s.Name, compact)
	compactHandle := ""
	if compact {
		compactHandle = factoryAccountShortHandle(s.Name)
	}
	item := UIMetricItem{ID: "card-local-" + store.FactoryLocalID, Label: label, Symbol: s.Symbol, Tone: "neutral", Value: "—"}
	if s.Status != "available" {
		tone := factoryErrorTone(s.Status)
		item.Tone = tone
		var errDetails []string
		if compactHandle != "" {
			errDetails = append(errDetails, compactHandle)
		}
		if isActive && !compact {
			errDetails = append(errDetails, tr(en, "使用中", "Active"))
		} else if manualOverride && !compact {
			errDetails = append(errDetails, tr(en, "手动", "Manual"))
		}
		errDetails = append(errDetails, factoryCardStatus(s.Status, en))
		item.Detail = strings.Join(errDetails, " · ")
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
		// Drive card warning/critical state from the most constrained window across ALL pools
		// so the card tone always agrees with the bottom attention counter.
		attnQ := q
		if overall, ok := factoryOverallLowest(pools); ok {
			attnQ = overall
		}
		if !attnQ.Unlimited && attnQ.Amount < 40 {
			frac := floatPtr(attnQ.Amount / 100)
			item.Tone = uiToneForFraction(frac)
			if attnQ.Amount < 15 {
				item.Badge, item.BadgeTone = tr(en, "告急", "Critical"), "critical"
			} else {
				item.Badge, item.BadgeTone = tr(en, "偏低", "Low"), "warning"
			}
		}
		// Enforce host v2.8.1 Principle 3 (Coherent Polarity): if a secondary pool (Droid Core)
		// triggers a warning/critical card badge while the primary pool's rings are all green,
		// include Core as a 4th ring so the red/amber ring matches the badge color directly.
		coreShownAsRing := false
		if rings {
			for _, w := range first.windows {
				item.Rings = append(item.Rings, UIRingItem{
					ID:       "factory-" + first.id + w.Window,
					Label:    windowShortLabelLocalized(w.Window, en),
					Value:    factoryLeft(w),
					Fraction: w.Amount / 100,
					Tone:     factoryRingTone(w),
					Detail:   formatResetClockLocalized(w.ResetAt, en),
				})
			}
			if len(pools) > 1 && len(item.Rings) < 4 {
				secLow := factoryLowest(pools[1].windows)
				if !secLow.Unlimited && secLow.Amount < 40 && (q.Unlimited || q.Amount >= 40) {
					item.Rings = append(item.Rings, UIRingItem{
						ID:       "factory-" + pools[1].id + "-" + secLow.Window,
						Label:    "Core",
						Value:    factoryLeft(secLow),
						Fraction: secLow.Amount / 100,
						Tone:     factoryRingTone(secLow),
						Detail:   formatResetClockLocalized(secLow.ResetAt, en),
					})
					coreShownAsRing = true
				}
			}
		}
		if !rings {
			details = append(details, first.label+" "+item.Value)
		}
		for idx, p := range pools[1:] {
			if idx == 0 && coreShownAsRing {
				continue
			}
			secLabel := p.label
			if (isActive || manualOverride) && item.Badge != "" && secLabel == "Droid Core" {
				secLabel = "Core"
			}
			details = append(details, secLabel+" "+factoryLeft(factoryLowest(p.windows)))
		}
		// When rings already display the sole pool and there is no secondary pool, anchor the
		// single-line footer with reset clock (same rhythm as Codex Pro).
		if len(details) == 0 {
			if r := firstPeriodicResetClockLocalized(first.windows, en); r != "" {
				details = append(details, r)
			}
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
	if compactHandle != "" {
		details = append([]string{compactHandle}, details...)
	}
	if isActive {
		if item.Badge == "" {
			item.Badge = tr(en, "使用中", "Active")
			item.BadgeTone = "neutral"
		} else if !compact {
			details = append([]string{tr(en, "使用中", "Active")}, details...)
		}
	} else if manualOverride {
		if item.Badge == "" {
			item.Badge = tr(en, "手动", "Manual")
			item.BadgeTone = "neutral"
		} else if !compact {
			details = append([]string{tr(en, "手动", "Manual")}, details...)
		}
	}
	item.Detail = strings.Join(details, " · ")
	return item
}

func factoryMenuBar(s store.LocalSubSnapshot, isActive, en bool) MenuBarPayload {
	pools := factoryPools(s.Quotas, en)
	menuSnap := s
	if len(pools) > 0 {
		menuSnap.Quotas = pools[0].windows
	}
	mb := renderLocalSubMenuBar(menuSnap, en)
	item := factorySummary(s, false, false, false, en)
	acct := strings.TrimSpace(strings.TrimPrefix(s.Name, "Factory · "))
	shortNickname := ""
	if acct != "" && !strings.Contains(acct, "@") && displayWidth(acct) <= 8 {
		shortNickname = acct
	}

	// Keep macOS top menu bar StandardText crisp and never mid-email truncated (e.g. "Factory 52%").
	if len(pools) > 0 {
		q := factoryLowest(pools[0].windows)
		mb.CompactText = factoryLeft(q)
		mb.StandardText = "Factory " + mb.CompactText
		if len(pools) > 1 {
			sec := factoryLowest(pools[1].windows)
			if sec.Unlimited {
				mb.SecondaryGaugeFraction = floatPtr(1.0)
			} else {
				mb.SecondaryGaugeFraction = floatPtr(sec.Amount / 100.0)
			}
		}
	} else {
		mb.StandardText = "Factory " + item.Value
	}

	// Keep DetailedText short (<= 28 chars) so it never crowds the menu bar notch;
	// full account label + active marker live cleanly in the hover Tooltip.
	detailedTitle := "Factory"
	if shortNickname != "" {
		detailedTitle = "Factory · " + shortNickname
	}
	var detailedParts []string
	if len(pools) > 0 {
		detailedParts = append(detailedParts, detailedTitle+" "+mb.CompactText)
		if len(pools) > 1 {
			detailedParts = append(detailedParts, "Core "+factoryLeft(factoryLowest(pools[1].windows)))
		}
	} else if s.Status == "available" {
		detailedParts = append(detailedParts, detailedTitle+" "+item.Value)
	} else {
		detailedParts = append(detailedParts, detailedTitle+" —")
	}
	mb.DetailedText = strings.Join(detailedParts, " · ")

	// Rich hover tooltip carries full account name, active status, all pools, and positive extra balance.
	tipHeader := s.Name
	if isActive {
		tipHeader += " · " + tr(en, "本机使用中", "Active locally")
	}
	tipLines := []string{tipHeader}
	var tipMetrics []string
	if strings.TrimSpace(item.Detail) != "" {
		tipMetrics = append(tipMetrics, item.Detail)
	}
	if len(pools) == 0 && s.Status == "available" {
		tipMetrics = append(tipMetrics, item.Value)
	}
	if len(pools) > 0 {
		if money := positiveMoneyQuotas(s.Quotas); len(money) > 0 {
			tipMetrics = append(tipMetrics, tr(en, "额外余额", "Extra usage balance")+" "+formatQuotaListLocalized(money, en))
		}
	}
	if len(tipMetrics) > 0 {
		tipLines = append(tipLines, strings.Join(tipMetrics, " · "))
	}
	mb.Tooltip = strings.Join(tipLines, "\n")

	if s.Status != "available" {
		mb.NeedsAttention = true
		mb.Tone = factoryErrorTone(s.Status)
	} else if overall, ok := factoryOverallLowest(pools); ok && !overall.Unlimited && overall.Amount < 15 {
		mb.NeedsAttention = true
		mb.Tone = "critical"
	}
	return mb
}

func factoryAddAction(en bool, style string) UIAction {
	return UIAction{
		ID:          "factory.addLogin",
		Title:       tr(en, "添加 Factory 账号", "Add Factory account"),
		SystemImage: "person.badge.plus",
		Style:       style,
	}
}

func factoryPageAddAction(en bool, bindingID string) UIAction {
	if bindingID == factoryAddLoginPendingID {
		return UIAction{
			ID:          "factory.cancelBind",
			Title:       tr(en, "取消登录", "Cancel login"),
			SystemImage: "xmark",
			Style:       "quiet",
		}
	}
	return UIAction{
		ID:          "factory.addLogin",
		Title:       tr(en, "添加账号", "Add account"),
		SystemImage: "person.badge.plus",
		Style:       "primary",
	}
}

func factoryIdentityLabel(id store.FactoryIdentity, en bool) string {
	if id.UserID == "" || id.OrgID == "" {
		return tr(en, "本机来源，身份未确认", "Local source, identity unverified")
	}
	return tr(en, "用户 ", "User ") + id.UserID + " · " + tr(en, "组织 ", "Org ") + id.OrgID
}

func factoryRowWindowLabel(w string, en bool) string {
	switch w {
	case "fiveHour":
		return "5H"
	case "sevenDay":
		return tr(en, "7天", "7D")
	case "monthly":
		return tr(en, "30天", "30D")
	default:
		return factoryWindow(w, en)
	}
}

func formatCompactResetDateTime(iso string) string {
	if iso == "" {
		return ""
	}
	t, err := time.Parse(time.RFC3339, iso)
	if err != nil {
		return ""
	}
	return t.Local().Format("1/2 15:04")
}

func factoryAccountRowSubtitle(entry store.FactoryAccount, duplicateLabel bool, en bool) string {
	var parts []string
	if entry.Status != "available" {
		parts = append(parts, factoryCardStatus(entry.Status, en))
	} else {
		pools := factoryPools(entry.Quotas, en)
		if len(pools) > 0 {
			primary := pools[0]
			// Attach compact reset timestamps to at most 2 consumed windows so the full row
			// (5H / 7D / 30D + Core) stays crisp on one line even at 980pt minimum window width.
			resetBudget := 2
			for _, w := range primary.windows {
				seg := factoryRowWindowLabel(w.Window, en) + " " + factoryLeft(w)
				if resetBudget > 0 && !w.Unlimited && w.Amount < 99.5 {
					if reset := formatCompactResetDateTime(w.ResetAt); reset != "" {
						seg += " " + reset
						resetBudget--
					}
				}
				parts = append(parts, seg)
			}
			for _, p := range pools[1:] {
				if len(p.windows) == 0 {
					continue
				}
				lbl := p.label
				if lbl == "Droid Core" {
					lbl = "Core"
				}
				parts = append(parts, lbl+" "+factoryLeft(factoryLowest(p.windows)))
			}
		}
		if posMoney := positiveMoneyQuotas(entry.Quotas); len(posMoney) > 0 {
			parts = append(parts, formatQuotaListLocalized(posMoney, en))
		} else if len(pools) == 0 {
			if money := extractNumericQuotas(entry.Quotas); len(money) > 0 {
				parts = append(parts, tr(en, "额外余额 ", "Extra ")+formatQuotaListLocalized(money, en))
			}
		}
	}
	if duplicateLabel && entry.Identity.OrgID != "" {
		r := []rune(entry.Identity.OrgID)
		tail := entry.Identity.OrgID
		if len(r) > 4 {
			tail = "…" + string(r[len(r)-4:])
		}
		parts = append(parts, tr(en, "组织 ", "Org ")+tail)
	}
	if len(parts) == 0 {
		return factoryIdentityLabel(entry.Identity, en)
	}
	return strings.Join(parts, " · ")
}

func factoryDirectoryRow(s store.LocalSubSnapshot, isFocused bool, view factoryResolvedView, state string, en bool) UIRowItem {
	summary := factorySummary(s, false, false, false, en)
	badge := codexFocusBadge(isFocused, en)
	badgeTone := rowBadgeTone(isFocused, s.Status != "available")
	if !isFocused && s.Status != "available" {
		badgeTone = factoryErrorTone(s.Status)
	}
	sub := strings.TrimPrefix(s.Name, "Factory · ")
	if view.FollowingActive {
		sub += " · " + tr(en, "使用中", "Active")
	} else if view.ManualOverride {
		sub += " · " + tr(en, "手动展示", "Manual")
	}
	if n := len(view.Accounts); n >= 2 {
		sub += " · " + tr(en, fmt.Sprintf("共 %d 个账号", n), fmt.Sprintf("%d accounts", n))
	}
	return UIRowItem{
		ID:        "dir-local-" + store.FactoryLocalID,
		Title:     "Factory",
		Symbol:    "cpu",
		Subtitle:  sub,
		Value:     summary.Value,
		Badge:     badge,
		BadgeTone: badgeTone,
		State:     state,
		Action:    &UIAction{ID: "edit.open", Title: tr(en, "管理", "Manage"), Style: "quiet", SystemImage: "chevron.right", Payload: map[string]any{"focusKind": "local", "localId": store.FactoryLocalID}},
	}
}

func renderFactoryPage(st store.State, opts Options, caps renderCapabilities, activity renderActivity, hints keychainImportHints, switchNote string, en bool, back UIAction, blocks []UIBlock) PageDocument {
	view := resolveFactoryView(st, opts, en)
	accounts, a := view.Accounts, view.Selected

	var savedAccounts []store.FactoryAccount
	for _, entry := range accounts {
		if entry.ID != store.FactoryLocalID {
			savedAccounts = append(savedAccounts, entry)
		}
	}

	subtitle := ""
	switch {
	case strings.TrimSpace(switchNote) != "":
		subtitle = strings.TrimSpace(switchNote)
	case len(savedAccounts) >= 2:
		subtitle = tr(en, "点「切换」直接切换本机新开 Droid CLI 账号", "Click Switch to change the active account for new Droid CLI sessions")
		if view.LocalActive != nil {
			if tier := formatFactoryTier(view.LocalActive.Tier); tier != "" {
				subtitle += " · " + tier
			}
		}
	case view.FollowingActive:
		subtitle = tr(en, "自动跟随本机当前账号", "Following active local account")
		if view.LocalActive != nil {
			if tier := formatFactoryTier(view.LocalActive.Tier); tier != "" {
				subtitle += " · " + tier
			}
		}
	case view.ManualOverride:
		subtitle = tr(en, "手动查看中 · 点「切换」可切换本机登录", "Viewing manually · Click Switch to change local login")
	}

	doc := PageDocument{Title: "Factory", Subtitle: subtitle, HeaderActions: []UIAction{back, factoryPageAddAction(en, activity.bindingFactoryID)}, RefreshedAt: a.CheckedAt, Blocks: blocks}
	if hints.NeedsFactory && !hints.ManagedInSettings && (len(accounts) == 0 || a.Status != "keychain_unavailable") {
		act := keychainImportAction(hostKeychainFactoryProfile, "secondary", false, en)
		doc.Blocks = append(doc.Blocks, UIBlock{
			Type:    "callout",
			ID:      "factory-keychain-import",
			Tone:    "neutral",
			Title:   tr(en, "由基座一次导入 Factory 解密密钥", "One-time Factory key import via AI Bro"),
			Message: tr(en, "点击后由 AI Bro 基座只读一次钥匙串并存入 AES-GCM 加密凭据仓，后续刷新与升级均不再弹密码框。", "AI Bro reads the Keychain item once into its AES-GCM vault so future refreshes and updates never prompt again."),
			Action:  &act,
		})
	}
	if view.LocalActive != nil && view.ActiveAccountID == "" && (view.LocalActive.Identity.UserID != "" || view.LocalActive.AuthBlobSHA256 != "") && len(savedAccounts) > 0 {
		tierSuffix := ""
		if tier := formatFactoryTier(view.LocalActive.Tier); tier != "" {
			tierSuffix = "（" + tier + "）"
			if en {
				tierSuffix = " (" + tier + ")"
			}
		}
		doc.Blocks = append(doc.Blocks, UIBlock{
			Type:    "callout",
			ID:      "factory-local-unmatched",
			Tone:    "neutral",
			Title:   tr(en, "检测到本机当前登录其他 Factory 账号"+tierSuffix, "Another Factory account is active locally"+tierSuffix),
			Message: tr(en, "可一键收录本机当前加密登录快照，立即查看额度并支持切回。", "Import the current local encrypted login snapshot to track its quota and switch back anytime."),
			Action: &UIAction{
				ID:          "factory.importCurrent",
				Title:       tr(en, "收录当前账号", "Import Current"),
				Style:       "secondary",
				SystemImage: "arrow.down.doc",
			},
		})
	}
	if len(accounts) == 0 {
		if view.LocalActive != nil && (view.LocalActive.Identity.UserID != "" || view.LocalActive.AuthBlobSHA256 != "") {
			doc.Blocks = append(doc.Blocks, UIBlock{
				Type:        "empty",
				ID:          "factory-empty",
				Title:       tr(en, "发现本机已登录 Factory 账号", "Local Factory login detected"),
				Message:     tr(en, "可直接收录本机当前账号，或点击「添加账号」在终端登录更多账号。", "Import the current local account directly, or click Add account to sign into more accounts."),
				SystemImage: "person.crop.circle.badge.checkmark",
				Action: &UIAction{
					ID:          "factory.importCurrent",
					Title:       tr(en, "收录本机账号", "Import Local Account"),
					Style:       "secondary",
					SystemImage: "arrow.down.doc",
				},
			})
		} else {
			doc.Blocks = append(doc.Blocks, UIBlock{
				Type:        "empty",
				ID:          "factory-empty",
				Title:       tr(en, "尚无 Factory 账号", "No Factory accounts"),
				Message:     tr(en, "点击「添加账号」，在终端完成 Droid 登录并输入 /quit 即可自动收录账号与额度。", "Click Add account, complete Droid login in Terminal, and type /quit to add the account."),
				SystemImage: "person.crop.circle",
			})
		}
		return doc
	}
	labelCounts := map[string]int{}
	for _, entry := range accounts {
		labelCounts[entry.Label]++
	}
	var rows []UIRowItem
	for _, entry := range accounts {
		isActive := entry.ID == view.ActiveAccountID
		isBinding := activity.bindingFactoryID == entry.ID
		needsRelogin := entry.Status == "session_expired" || entry.Status == "missing_snapshot" || entry.Status == "invalid_key"
		symbol := "person.crop.circle"
		if isActive {
			symbol = "person.crop.circle.fill"
		}
		r := UIRowItem{
			BadgeTone: "neutral",
			ID:        "factory-account-" + entry.ID,
			Title:     entry.Label,
			Subtitle:  factoryAccountRowSubtitle(entry, labelCounts[entry.Label] > 1, en),
			Symbol:    symbol,
			State:     activity.factoryAccountState(entry.ID),
		}
		switch {
		case isBinding:
			r.Badge = tr(en, "等待登录", "Waiting")
			r.BadgeTone = "accent"
			r.Action = &UIAction{
				ID:          "factory.cancelBind",
				Title:       tr(en, "取消", "Cancel"),
				Style:       "quiet",
				SystemImage: "xmark",
				Payload:     map[string]any{"accountId": entry.ID},
			}
		case needsRelogin && entry.ID != store.FactoryLocalID:
			if isActive {
				r.Badge = tr(en, "当前 · 过期", "Active · Expired")
				r.BadgeTone = "critical"
			} else {
				r.Badge = tr(en, "已过期", "Expired")
				r.BadgeTone = "critical"
			}
			r.Action = &UIAction{
				ID:          "factory.addLogin",
				Title:       tr(en, "重新登录", "Sign in"),
				Style:       "secondary",
				SystemImage: "terminal",
				Payload:     map[string]any{"accountId": entry.ID},
			}
		case isActive:
			r.Badge = tr(en, "当前", "Active")
			r.BadgeTone = "success"
			if entry.ID != a.ID {
				r.Action = &UIAction{
					ID:      "factory.select",
					Title:   tr(en, "恢复跟随", "Follow"),
					Style:   "quiet",
					Payload: map[string]any{"accountId": entry.ID},
				}
			}
		case entry.ID != store.FactoryLocalID:
			r.Action = &UIAction{
				ID:          "factory.switchLocal",
				Title:       tr(en, "切换", "Switch"),
				Style:       "secondary",
				SystemImage: "arrow.left.arrow.right",
				Payload:     map[string]any{"accountId": entry.ID},
			}
		default:
			if entry.ID != a.ID {
				r.Action = &UIAction{
					ID:      "factory.select",
					Title:   tr(en, "查看", "View"),
					Style:   "quiet",
					Payload: map[string]any{"accountId": entry.ID},
				}
			}
		}
		rows = append(rows, r)
	}
	doc.Blocks = append(doc.Blocks, UIBlock{Type: "list", Layout: "compact", ID: "factory-accounts", Title: tr(en, "Factory 账号", "Factory accounts"), Rows: rows})
	if a.Status != "available" {
		calloutTitle := a.Label
		if len(accounts) == 1 {
			calloutTitle = factoryCardStatus(a.Status, en)
		}
		statusCallout := UIBlock{Type: "callout", ID: "factory-quota-status", Tone: factoryErrorTone(a.Status), Title: calloutTitle, Message: factoryStatus(a.Status, en)}
		if a.Status == "keychain_unavailable" && !hints.ManagedInSettings {
			act := keychainImportAction(hostKeychainFactoryProfile, "secondary", false, en)
			statusCallout.Action = &act
		}
		doc.Blocks = append(doc.Blocks, statusCallout)
	} else {
		if trend := buildFactoryTrendBlock(a, caps, en); trend != nil {
			doc.Blocks = append(doc.Blocks, *trend)
		}
		for _, p := range factoryPools(a.Quotas, en) {
			rows = nil
			for _, q := range p.windows {
				r := UIRowItem{
					BadgeTone:      factoryRingTone(q),
					ID:             "factory-" + p.id + "-" + q.Window,
					Title:          factoryWindow(q.Window, en),
					Value:          factoryLeft(q),
					SecondaryValue: formatResetClockLocalized(q.ResetAt, en),
				}
				if !q.Unlimited {
					r.Progress = floatPtr(q.Amount / 100)
					if caps.chartStyles {
						r.Visual = &UIVisual{Form: "wash"}
					}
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
	refreshTarget := a.ID
	if len(savedAccounts) >= 2 {
		refreshTarget = "all"
	}
	actions := []UIAction{{ID: "factory.refresh", Title: tr(en, "刷新额度", "Refresh quota"), Style: "secondary", SystemImage: "arrow.clockwise", Payload: map[string]any{"accountId": refreshTarget}}}
	if view.ManualOverride {
		actions = append(actions, UIAction{
			ID:          "factory.select",
			Title:       tr(en, "跟随使用中账号", "Follow active"),
			Style:       "secondary",
			SystemImage: "arrow.triangle.2.circlepath",
			Payload:     map[string]any{"accountId": store.FactorySelectAuto},
		})
	}
	if st.Focus.Kind != "local" || st.Focus.LocalID != store.FactoryLocalID {
		actions = append(actions, UIAction{ID: "focus.set", Title: tr(en, "菜单栏盯盘", "Pin to menu bar"), Style: "secondary", SystemImage: "menubar.rectangle", Payload: map[string]any{"focusKind": "local", "localId": store.FactoryLocalID}})
	}
	if len(savedAccounts) == 1 {
		target := savedAccounts[0]
		actions = append(actions, UIAction{
			ID:      "factory.remove",
			Title:   tr(en, "移除账号", "Remove account"),
			Style:   "destructive",
			Payload: map[string]any{"accountId": target.ID},
			Form: &UIFormSpec{
				Title:       tr(en, fmt.Sprintf("移除「%s」", target.Label), "Remove "+target.Label),
				Subtitle:    tr(en, "从 AI 订阅移除该账号及保存的加密登录快照（不影响本机当前 Droid 登录）。", "Remove this account and its saved login snapshot from AI Subscriptions (does not affect local Droid login)."),
				SubmitTitle: tr(en, "移除", "Remove"),
				Fields:      []UIFormField{{Key: "confirm", Label: tr(en, "确认移除", "Confirm removal"), Kind: "toggle", DefaultValue: false}},
			},
		})
	} else if len(savedAccounts) >= 2 {
		choices := make([]OptionChoice, 0, len(savedAccounts))
		for _, acc := range savedAccounts {
			choices = append(choices, OptionChoice{Value: acc.ID, Label: acc.Label})
		}
		defaultID := a.ID
		if defaultID == store.FactoryLocalID {
			defaultID = savedAccounts[0].ID
		}
		actions = append(actions, UIAction{
			ID:    "factory.remove",
			Title: tr(en, "移除账号", "Remove account"),
			Style: "destructive",
			Form: &UIFormSpec{
				Title:       tr(en, "移除 Factory 账号", "Remove Factory account"),
				Subtitle:    tr(en, "从 AI 订阅移除所选账号及保存的加密登录快照（不影响本机 Droid 登录）。", "Remove the selected account and its encrypted login snapshot (does not affect local Droid login)."),
				SubmitTitle: tr(en, "移除", "Remove"),
				Fields: []UIFormField{
					{Key: "accountId", Label: tr(en, "选择账号", "Account"), Kind: "choice", DefaultValue: defaultID, Required: true, Choices: choices},
					{Key: "confirm", Label: tr(en, "确认移除", "Confirm removal"), Kind: "toggle", DefaultValue: false},
				},
			},
		})
	}
	doc.Blocks = append(doc.Blocks, UIBlock{Type: "actions", ID: "factory-account-actions", Items: actions})
	return doc
}
