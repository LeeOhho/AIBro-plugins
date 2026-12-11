package service

import (
	"context"
	"encoding/json"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

// Factory accounts and the last selected view share their own non-secret KV
// document. Other subscriptions' background saves cannot overwrite it.
func (e *Engine) commitFactory(ctx context.Context, next store.FactoryState) bool {
	raw, _ := json.Marshal(next)
	sig := string(raw)

	e.saveMu.Lock()
	unchanged := sig != "" && sig == e.lastSavedFactoryJSON
	e.saveMu.Unlock()

	if !unchanged {
		if e.host.StorageSet(ctx, store.FactoryStorageKey, next) != nil {
			return false
		}
		e.saveMu.Lock()
		e.lastSavedFactoryJSON = sig
		e.saveMu.Unlock()
	}
	e.mu.Lock()
	next.LocalActive = e.state.Factory.LocalActive
	e.state.Factory = next
	e.mu.Unlock()
	return true
}

func (e *Engine) factoryCopy() store.FactoryState {
	e.mu.RLock()
	defer e.mu.RUnlock()
	return e.state.Factory.Clone()
}

func (e *Engine) factoryNotice(zh, en string) {
	e.setBanner(&statusBanner{Title: "Factory", Message: zh, MessageEn: en, Tone: "warning"})
}

func (e *Engine) handleFactoryAction(ctx context.Context, action string, p actionPayload) {
	if e.host == nil || !e.loadedFlag.Load() {
		e.factoryNotice("账号存储暂不可用，请稍后重试。", "Account storage is unavailable. Try again shortly.")
		return
	}
	id := p.AccountID
	if id == "" {
		id = stringField(p.Values, "accountId")
	}
	switch action {
	case "factory.add":
		e.addFactory(ctx, p.Values)
	case "factory.select":
		e.refreshFactoryLocalActive(true)
		e.factoryMu.Lock()
		e.mu.RLock()
		view := resolveFactoryView(e.state, e.options, isEnglishLocale(e.locale))
		e.mu.RUnlock()
		if id == store.FactorySelectAuto {
			next := e.factoryCopy()
			next.FollowMode = store.FactoryFollowAuto
			if view.ActiveAccountID != "" {
				next.Selected = view.ActiveAccountID
			}
			if e.commitFactory(ctx, next) {
				e.mu.Lock()
				e.factoryPopoverPinUntil = e.now().Add(factoryPopoverPinWindow)
				e.mu.Unlock()
				e.setBanner(nil)
			} else {
				e.factoryNotice("未能保存账号选择。", "Could not save the account selection.")
			}
		} else {
			for _, a := range view.Accounts {
				if a.ID == id {
					next := e.factoryCopy()
					next.Selected = id
					if view.ActiveAccountID != "" && id == view.ActiveAccountID {
						next.FollowMode = store.FactoryFollowAuto
					} else {
						next.FollowMode = store.FactoryFollowManual
					}
					if e.commitFactory(ctx, next) {
						e.mu.Lock()
						e.factoryPopoverPinUntil = e.now().Add(factoryPopoverPinWindow)
						e.mu.Unlock()
						e.setBanner(nil)
					} else {
						e.factoryNotice("未能保存账号选择。", "Could not save the account selection.")
					}
					break
				}
			}
		}
		e.factoryMu.Unlock()
	case "factory.remove":
		if confirmed, _ := p.Values["confirm"].(bool); confirmed {
			e.removeFactory(ctx, id)
		}
	case "factory.refresh":
		e.refreshFactoryLocalActive(true)
		if id == store.FactoryLocalID {
			e.launchBackground(func(bg context.Context) { e.RefreshSingleLocalSub(bg, store.FactoryLocalID) })
		} else if id != "" {
			e.launchBackground(func(bg context.Context) { e.refreshFactoryAccount(bg, id); e.pushLiveUpdates() })
		}
	}
	e.pushLiveUpdates()
}

func (e *Engine) addFactory(ctx context.Context, values map[string]any) {
	key := strings.TrimSpace(stringField(values, "apiKey"))
	label, err := store.ValidateProviderName(stringField(values, "label"))
	region := stringField(values, "region")
	if region == "" {
		region = "global"
	}
	if err != nil || strings.Contains(label, "fk-") || (region != "global" && region != "eu") {
		e.factoryNotice("请填写账号名称，并选择 Factory 区域。", "Enter an account name and choose a Factory region.")
		return
	}
	if !strings.HasPrefix(key, "fk-") || store.ValidateAPIKey(key) != nil {
		e.factoryNotice("请输入有效的 Factory API Key。", "Enter a valid Factory API key.")
		return
	}
	readCtx, cancel := context.WithTimeout(ctx, 7*time.Second)
	defer cancel()
	identity, status := e.factoryClient.Identify(readCtx, key, region)
	if status != "available" {
		e.factoryNotice("账号未添加。"+factoryStatus(status, false), "Account not added. "+factoryStatus(status, true))
		return
	}
	quotas, status := e.factoryClient.Limits(readCtx, key, region)
	e.factoryMu.Lock()
	defer e.factoryMu.Unlock()
	next := e.factoryCopy()
	for _, a := range next.Accounts {
		if a.Identity == identity {
			e.factoryNotice("此账号和组织已在监控列表中。", "This account and organization are already monitored.")
			return
		}
	}
	if len(next.Accounts) >= store.MaxKeysPerProvider {
		e.factoryNotice("Factory 账号数已达到上限。", "The Factory account limit has been reached.")
		return
	}
	a := store.FactoryAccount{ID: store.NewID(), Label: label, Region: region, Identity: identity, Status: status, Quotas: quotas, CheckedAt: e.now().UTC().Format(time.RFC3339)}
	vaultKey := store.FactoryVaultKey(a.ID)
	if e.host.SecretSet(ctx, vaultKey, key) != nil {
		e.factoryNotice("未能保存到加密凭据仓，账号未添加。", "Could not save the key to the vault. The account was not added.")
		return
	}
	next.Accounts = append(next.Accounts, a)
	if next.Selected == "" {
		next.Selected = a.ID
	} else if next.FollowMode != store.FactoryFollowManual && next.LocalActive != nil && matchFactoryAccountID(next.Accounts, next.LocalActive.Identity) == a.ID {
		next.Selected = a.ID
	}
	if !e.commitFactory(ctx, next) {
		cleanup, done := context.WithTimeout(context.WithoutCancel(ctx), 4*time.Second)
		defer done()
		if e.host.SecretDelete(cleanup, vaultKey) != nil {
			e.factoryNotice("账号未保存，加密凭据清理失败。", "Account not saved. Vault cleanup failed.")
		} else {
			e.factoryNotice("账号未保存，请重试。", "Could not save the account. Try again.")
		}
		return
	}
	e.mu.Lock()
	e.editingTarget = &editTarget{Kind: "local", LocalID: store.FactoryLocalID}
	e.banner = nil
	e.mu.Unlock()
}

func (e *Engine) removeFactory(ctx context.Context, id string) {
	e.factoryMu.Lock()
	defer e.factoryMu.Unlock()
	next := e.factoryCopy()
	i := next.Index(id)
	if i < 0 {
		return
	}
	vaultKey := store.FactoryVaultKey(id)
	key, exists, err := e.host.SecretGet(ctx, vaultKey)
	if err != nil || (exists && e.host.SecretDelete(ctx, vaultKey) != nil) {
		e.factoryNotice("无法更新加密凭据仓，账号已保留。", "Could not update the vault. The account was kept.")
		return
	}
	next.Accounts = append(next.Accounts[:i], next.Accounts[i+1:]...)
	if next.Selected == id {
		next.Selected = ""
		next.FollowMode = store.FactoryFollowAuto
		if len(next.Accounts) > 0 {
			next.Selected = next.Accounts[0].ID
		}
	}
	if !e.commitFactory(ctx, next) {
		cleanup, done := context.WithTimeout(context.WithoutCancel(ctx), 4*time.Second)
		defer done()
		if exists && e.host.SecretSet(cleanup, vaultKey, key) != nil {
			e.factoryNotice("移除失败，原凭据未能恢复。", "Removal failed and the original key could not be restored.")
		} else {
			e.factoryNotice("移除失败，账号已保留。", "Removal failed. The account was kept.")
		}
		return
	}
	e.setBanner(nil)
}

func (e *Engine) refreshFactoryAccount(ctx context.Context, id string) {
	e.refreshFactoryAccountInternal(ctx, id, false)
}

func (e *Engine) refreshFactoryAccountInternal(ctx context.Context, id string, deferCommit bool) {
	e.mu.Lock()
	i := e.state.Factory.Index(id)
	if i < 0 || e.host == nil || !e.loadedFlag.Load() || e.busyFactory[id] {
		e.mu.Unlock()
		return
	}
	a := e.state.Factory.Accounts[i]
	e.busyFactory[id] = true
	notifyRunning := e.hostCapabilities["ui.activityState"] && !e.refreshing
	e.mu.Unlock()
	if notifyRunning {
		e.invalidateUI("page", true)
	}
	defer func() { e.mu.Lock(); delete(e.busyFactory, id); e.mu.Unlock() }()
	select {
	case e.sem <- struct{}{}:
		defer func() { <-e.sem }()
	case <-ctx.Done():
		return
	}
	readCtx, cancel := context.WithTimeout(ctx, 10*time.Second)
	defer cancel()
	var quotas []store.QuotaItem
	key, exists, err := e.host.SecretGet(readCtx, store.FactoryVaultKey(id))
	status := "vault_unavailable"
	if err == nil {
		if !exists || key == "" {
			status = "missing_key"
		} else {
			var identity store.FactoryIdentity
			identity, status = e.factoryClient.Identify(readCtx, key, a.Region)
			if status == "available" {
				if identity != a.Identity {
					status = "identity_changed"
				} else {
					quotas, status = e.factoryClient.Limits(readCtx, key, a.Region)
				}
			}
		}
	}
	if ctx.Err() != nil {
		return
	}
	nowISO := e.now().UTC().Format(time.RFC3339)
	e.factoryMu.Lock()
	defer e.factoryMu.Unlock()
	next := e.factoryCopy()
	i = next.Index(id)
	if i < 0 {
		return
	} // a late result must not resurrect an account removed during the request
	next.Accounts[i].Status = status
	next.Accounts[i].Quotas = quotas
	next.Accounts[i].CheckedAt = nowISO
	if status == "available" {
		recordFactoryAccountHistory(&next.Accounts[i], quotas, nowISO)
	}
	if deferCommit {
		e.mu.Lock()
		next.LocalActive = e.state.Factory.LocalActive
		e.state.Factory = next
		e.mu.Unlock()
		return
	}
	if !e.commitFactory(ctx, next) {
		e.factoryNotice("未能保存此次额度刷新。", "Could not save the refreshed quota.")
	}
}

func recordFactoryAccountHistory(acct *store.FactoryAccount, quotas []store.QuotaItem, ts string) {
	pools := factoryPools(quotas, false)
	if len(pools) == 0 {
		return
	}
	var stdVal, coreVal float64
	hasStd, hasCore := false, false
	for _, p := range pools {
		if len(p.windows) == 0 {
			continue
		}
		low := factoryLowest(p.windows)
		amt := low.Amount
		if low.Unlimited {
			amt = 100
		}
		switch p.id {
		case "standard":
			stdVal = amt
			hasStd = true
		case "core":
			coreVal = amt
			hasCore = true
		default:
			if !hasStd {
				stdVal = amt
				hasStd = true
			}
		}
	}
	if !hasStd {
		return
	}
	acct.HistoryStandard, acct.HistoryAt = store.AppendTimedHistory(acct.HistoryStandard, acct.HistoryAt, stdVal, ts)
	if hasCore {
		// Align HistoryCore to HistoryStandard length so dual-trace sparklines stay synchronized.
		coreAligned := append([]float64(nil), acct.HistoryCore...)
		if len(coreAligned) < len(acct.HistoryStandard)-1 {
			pad := make([]float64, len(acct.HistoryStandard)-1-len(coreAligned))
			for idx := range pad {
				pad[idx] = coreVal
			}
			coreAligned = append(pad, coreAligned...)
		}
		coreAligned = append(coreAligned, coreVal)
		if len(coreAligned) > store.MaxHistoryPoints {
			coreAligned = coreAligned[len(coreAligned)-store.MaxHistoryPoints:]
		}
		acct.HistoryCore = coreAligned
	}
}

func factoryStatus(status string, en bool) string {
	switch status {
	case "no_limits":
		return tr(en, "当前订阅未提供周期额度", "No rolling limits for this subscription")
	case "invalid_key":
		return tr(en, "API Key 已失效", "Invalid API key")
	case "forbidden":
		return tr(en, "无权读取", "Permission denied")
	case "rate_limited":
		return tr(en, "请求过于频繁，请稍后刷新", "Rate limited. Refresh later.")
	case "unverified":
		return tr(en, "未能确认账号和组织", "Could not verify account and organization")
	case "identity_changed":
		return tr(en, "凭据身份已变化，请重新添加账号", "Key identity changed. Add the account again.")
	case "missing_key":
		return tr(en, "加密凭据缺失", "Key missing from vault")
	case "vault_unavailable":
		return tr(en, "加密凭据仓暂不可用", "Vault unavailable")
	default:
		return tr(en, "暂时无法读取，请刷新重试", "Unavailable. Refresh to retry.")
	}
}
