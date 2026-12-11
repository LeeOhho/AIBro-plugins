package service

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"strings"
	"sync"
	"time"

	"aibro.plugins/ai-subscriptions/internal/localsubs"
	"aibro.plugins/ai-subscriptions/internal/store"
)

var errFactoryBackupFailed = errors.New("factory outgoing snapshot backup failed")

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

func (e *Engine) factoryNoticeWithTone(tone, zh, en string) {
	e.setBanner(&statusBanner{Title: "Factory", Message: zh, MessageEn: en, Tone: tone})
}

func (e *Engine) factoryNotice(zh, en string) {
	e.factoryNoticeWithTone("warning", zh, en)
}

func (e *Engine) factorySuccessNotice(zh, en string) {
	e.factoryNoticeWithTone("success", zh, en)
}

func (e *Engine) handleFactoryAction(ctx context.Context, action string, p actionPayload) {
	if e.host == nil || !e.loadedFlag.Load() {
		e.factoryNotice("账号存储暂不可用，请稍后重试。", "Account storage is unavailable. Try again shortly.")
		return
	}
	id := p.AccountID
	if v := strings.TrimSpace(stringField(p.Values, "accountId")); v != "" {
		id = v
	}
	switch action {
	case "factory.add":
		e.addFactory(ctx, p.Values)
	case "factory.switchLocal":
		e.switchFactoryLocal(ctx, id)
	case "factory.captureCurrent":
		e.captureCurrentFactoryLocal(ctx, id)
	case "factory.bindLogin":
		e.startBindFactoryLogin(ctx, id)
	case "factory.cancelBind":
		e.cancelBindFactoryLogin()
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
		if id == "all" {
			accounts := e.factoryCopy().Accounts
			e.launchBackground(func(bg context.Context) {
				var wg sync.WaitGroup
				for _, acc := range accounts {
					accID := acc.ID
					wg.Add(1)
					go func() {
						defer wg.Done()
						e.refreshFactoryAccount(bg, accID)
					}()
				}
				wg.Wait()
				e.refreshFactoryLocalActive(true)
				e.pushLiveUpdates()
			})
		} else if id == store.FactoryLocalID {
			e.launchBackground(func(bg context.Context) { e.RefreshSingleLocalSub(bg, store.FactoryLocalID) })
		} else if id != "" {
			e.launchBackground(func(bg context.Context) { e.refreshFactoryAccount(bg, id); e.pushLiveUpdates() })
		}
	}
	e.pushLiveUpdates()
}

func (e *Engine) getFactoryEnv() localsubs.Env {
	e.mu.RLock()
	env := e.factoryEnv
	e.mu.RUnlock()
	return env
}

func (e *Engine) switchFactoryLocal(ctx context.Context, targetID string) {
	if targetID == "" || targetID == store.FactoryLocalID {
		return
	}
	e.refreshFactoryLocalActive(true)

	e.factoryMu.Lock()
	next := e.factoryCopy()
	targetIdx := next.Index(targetID)
	if targetIdx < 0 {
		e.factoryMu.Unlock()
		return
	}
	targetLabel := next.Accounts[targetIdx].Label
	snapKey := store.FactoryAuthSnapVaultKey(targetID)
	rawB64, exists, err := e.host.SecretGet(ctx, snapKey)
	if err != nil {
		e.factoryMu.Unlock()
		e.factoryNotice("加密凭据仓暂不可用，未切换账号。", "Vault unavailable. Account was not switched.")
		return
	}
	if !exists || strings.TrimSpace(rawB64) == "" {
		if next.Accounts[targetIdx].HasLocalAuth || next.Accounts[targetIdx].AuthBlobSHA256 != "" {
			next.Accounts[targetIdx].HasLocalAuth = false
			next.Accounts[targetIdx].AuthBlobSHA256 = ""
			_ = e.commitFactory(ctx, next)
		}
		e.factoryMu.Unlock()
		e.factoryNotice(
			fmt.Sprintf("「%s」尚未绑定登录快照，请先点击「绑定登录」。", targetLabel),
			fmt.Sprintf("'%s' does not have a saved login snapshot yet. Click Bind Login first.", targetLabel),
		)
		return
	}
	targetBlob, err := base64.StdEncoding.DecodeString(strings.TrimSpace(rawB64))
	if err != nil || len(targetBlob) < 16 {
		e.factoryMu.Unlock()
		e.factoryNotice(
			fmt.Sprintf("「%s」的登录快照无效，请重新绑定登录。", targetLabel),
			fmt.Sprintf("Saved login snapshot for '%s' is invalid. Bind login again.", targetLabel),
		)
		return
	}

	env := e.getFactoryEnv()
	diskActive := localsubs.ReadFactoryActiveSession(env)

	outgoingIdx := -1
	outgoingHash := ""
	outgoingSaved := false

	newHash, swapErr := localsubs.SwapDroidAuthSnapshot(env, targetBlob, func(prevBlob []byte) error {
		if len(prevBlob) == 0 {
			return nil
		}
		prevHash := localsubs.HashAuthBlob(prevBlob)
		outIdx := -1
		for i, acc := range next.Accounts {
			if acc.AuthBlobSHA256 != "" && acc.AuthBlobSHA256 == prevHash {
				outIdx = i
				break
			}
		}
		if outIdx < 0 && diskActive != nil && diskActive.Identity.UserID != "" {
			if matched := matchFactoryAccountID(next.Accounts, diskActive.Identity); matched != "" {
				outIdx = next.Index(matched)
			}
		}
		if outIdx < 0 && next.LocalActive != nil && next.LocalActive.Identity.UserID != "" {
			if matched := matchFactoryAccountID(next.Accounts, next.LocalActive.Identity); matched != "" {
				outIdx = next.Index(matched)
			}
		}

		prevB64 := base64.StdEncoding.EncodeToString(prevBlob)
		saveCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
		defer cancel()

		if outIdx >= 0 && next.Accounts[outIdx].ID != targetID {
			if err := e.host.SecretSet(saveCtx, store.FactoryAuthSnapVaultKey(next.Accounts[outIdx].ID), prevB64); err != nil {
				return fmt.Errorf("%w: %v", errFactoryBackupFailed, err)
			}
			outgoingIdx = outIdx
			outgoingHash = prevHash
			outgoingSaved = true
		} else if outIdx < 0 {
			// Live login belongs to an unmonitored/unidentified account: keep a safety backup before swapping.
			if err := e.host.SecretSet(saveCtx, store.FactoryUnmatchedBackupVaultKey, prevB64); err != nil {
				return fmt.Errorf("%w: %v", errFactoryBackupFailed, err)
			}
		}
		return nil
	})
	if swapErr != nil {
		e.factoryMu.Unlock()
		switch {
		case errors.Is(swapErr, localsubs.ErrFactoryAuthBusy):
			e.factoryNotice("Droid 正在更新凭证，请稍后重试。", "Droid is currently updating credentials. Try again shortly.")
		case errors.Is(swapErr, errFactoryBackupFailed):
			e.factoryNotice("未能备份当前账号的加密登录，已取消切换以防登录丢失。", "Could not back up the current encrypted login. Switch was cancelled.")
		case errors.Is(swapErr, localsubs.ErrFactoryAuthInvalid):
			e.factoryNotice("目标登录快照无效，请重新绑定该账号登录。", "Target login snapshot is invalid. Bind the login again.")
		default:
			e.factoryNotice("切换本机 Droid 登录失败，当前账号未改动。", "Failed to switch local Droid login. Current account was kept.")
		}
		return
	}

	if outgoingSaved && outgoingIdx >= 0 && outgoingIdx < len(next.Accounts) {
		next.Accounts[outgoingIdx].HasLocalAuth = true
		next.Accounts[outgoingIdx].AuthBlobSHA256 = outgoingHash
	}
	next.Accounts[targetIdx].HasLocalAuth = true
	next.Accounts[targetIdx].AuthBlobSHA256 = newHash
	next.Selected = targetID
	next.FollowMode = store.FactoryFollowAuto
	committed := e.commitFactory(ctx, next)
	e.factoryMu.Unlock()

	e.refreshFactoryLocalActive(true)
	e.mu.Lock()
	e.factoryPopoverPinUntil = e.now().Add(factoryPopoverPinWindow)
	e.mu.Unlock()

	if !committed {
		e.factoryNotice(
			fmt.Sprintf("本机登录已切换为「%s」，但状态保存失败，请刷新重试。", targetLabel),
			fmt.Sprintf("Switched local login to '%s', but saving plugin state failed.", targetLabel),
		)
		return
	}
	e.factorySuccessNotice(
		fmt.Sprintf("已切换本机 Factory 账号为「%s」。新开 Droid CLI 即生效，已打开的会话退出重开即可。", targetLabel),
		fmt.Sprintf("Switched local Factory account to '%s'. New Droid CLI sessions will use it (restart open sessions).", targetLabel),
	)
}

func (e *Engine) captureCurrentFactoryLocal(ctx context.Context, accountID string) {
	if accountID == "" || accountID == store.FactoryLocalID {
		return
	}
	e.refreshFactoryLocalActive(true)

	e.factoryMu.Lock()
	e.mu.RLock()
	view := resolveFactoryView(e.state, e.options, isEnglishLocale(e.locale))
	e.mu.RUnlock()

	next := e.factoryCopy()
	idx := next.Index(accountID)
	if idx < 0 {
		e.factoryMu.Unlock()
		return
	}
	if view.ActiveAccountID != accountID {
		e.factoryMu.Unlock()
		e.factoryNotice(
			"仅可收录当前本机正在使用的 Factory 账号；其他账号请点击「绑定登录」。",
			"Only the currently active local account can be captured directly. Use Bind Login for other accounts.",
		)
		return
	}
	label := next.Accounts[idx].Label
	blob, hash, err := localsubs.CaptureDroidAuthSnapshot(e.getFactoryEnv())
	if err != nil {
		e.factoryMu.Unlock()
		switch {
		case errors.Is(err, localsubs.ErrFactoryAuthBusy):
			e.factoryNotice("Droid 正在更新凭证，请稍后重试。", "Droid is currently updating credentials. Try again shortly.")
		case errors.Is(err, localsubs.ErrFactoryAuthMissing):
			e.factoryNotice("未找到本机 ~/.factory/auth.v2.loginkeychain，请先在 Droid CLI 登录。", "Local ~/.factory/auth.v2.loginkeychain was not found. Sign in with Droid CLI first.")
		default:
			e.factoryNotice("读取本机加密登录失败，请稍后重试。", "Failed to capture local encrypted login. Try again shortly.")
		}
		return
	}
	b64 := base64.StdEncoding.EncodeToString(blob)
	if err := e.host.SecretSet(ctx, store.FactoryAuthSnapVaultKey(accountID), b64); err != nil {
		e.factoryMu.Unlock()
		e.factoryNotice("未能保存到加密凭据仓，请重试。", "Could not save snapshot to vault. Try again.")
		return
	}
	next.Accounts[idx].HasLocalAuth = true
	next.Accounts[idx].AuthBlobSHA256 = hash
	committed := e.commitFactory(ctx, next)
	e.factoryMu.Unlock()

	e.refreshFactoryLocalActive(true)
	if !committed {
		e.factoryNotice("快照已写入凭据仓，但保存账号状态失败。", "Snapshot saved to vault, but saving account metadata failed.")
		return
	}
	e.factorySuccessNotice(
		fmt.Sprintf("已收录「%s」的加密登录快照，之后可一键切回该账号。", label),
		fmt.Sprintf("Captured encrypted login snapshot for '%s'. You can switch back to it anytime.", label),
	)
}

func (e *Engine) startBindFactoryLogin(ctx context.Context, accountID string) {
	if accountID == "" || accountID == store.FactoryLocalID {
		return
	}
	next := e.factoryCopy()
	idx := next.Index(accountID)
	if idx < 0 {
		return
	}
	label := next.Accounts[idx].Label

	e.mu.Lock()
	if e.bindingFactoryID != "" {
		e.mu.Unlock()
		e.factoryNotice("已有账号正在等待终端登录，请先完成或取消当前绑定。", "Another account login binding is already in progress. Finish or cancel it first.")
		return
	}
	launcher := e.factoryLoginLauncher
	pollEvery := e.factoryBindPollEvery
	timeout := e.factoryBindTimeout
	runCtx := e.rootCtx
	en := isEnglishLocale(e.locale)
	e.mu.Unlock()

	if launcher == nil {
		e.factoryNotice("当前环境不支持启动终端登录。", "Terminal login launcher is unavailable.")
		return
	}
	if pollEvery <= 0 {
		pollEvery = 400 * time.Millisecond
	}
	if timeout <= 0 {
		timeout = 5 * time.Minute
	}
	if runCtx == nil {
		runCtx = context.Background()
	}

	session, err := launcher(label, en)
	if err != nil {
		e.factoryNotice("无法打开终端启动 Droid 登录，请检查终端可用性后重试。", "Could not open Terminal for Droid login. Try again.")
		return
	}

	bindCtx, bindCancel := context.WithTimeout(runCtx, timeout)
	e.mu.Lock()
	if e.bindingFactoryID != "" {
		e.mu.Unlock()
		bindCancel()
		session.Cleanup()
		e.factoryNotice("已有账号正在等待终端登录，请先完成或取消当前绑定。", "Another account login binding is already in progress.")
		return
	}
	e.bindingFactoryID = accountID
	e.bindCancel = bindCancel
	e.bindSession = session
	e.mu.Unlock()

	e.factoryNoticeWithTone(
		"accent",
		fmt.Sprintf("已打开终端绑定「%s」：请按提示完成浏览器登录，然后在 Droid 内输入 /quit 自动收录加密快照。", label),
		fmt.Sprintf("Opened Terminal for '%s': finish browser login, then type /quit in Droid to capture the encrypted snapshot.", label),
	)

	e.wg.Add(1)
	go func() {
		defer e.wg.Done()
		ticker := time.NewTicker(pollEvery)
		defer ticker.Stop()
		for {
			if _, err := os.Stat(session.DoneMarker); err == nil {
				e.finishBindFactoryLogin(runCtx, accountID, label, session)
				return
			}
			select {
			case <-bindCtx.Done():
				e.clearBindSessionIfMatch(session)
				session.Cleanup()
				if errors.Is(bindCtx.Err(), context.DeadlineExceeded) {
					e.factoryNotice(
						fmt.Sprintf("绑定「%s」超时，已清理临时目录，可重新点击「绑定登录」。", label),
						fmt.Sprintf("Binding '%s' timed out. Temporary directory cleaned up; click Bind Login to retry.", label),
					)
					e.pushLiveUpdates()
				}
				return
			case <-ticker.C:
			}
		}
	}()
}

func (e *Engine) clearBindSessionIfMatch(session *localsubs.DroidLoginSession) {
	var cancel context.CancelFunc
	e.mu.Lock()
	if e.bindSession == session {
		cancel = e.bindCancel
		e.bindingFactoryID = ""
		e.bindCancel = nil
		e.bindSession = nil
	}
	e.mu.Unlock()
	if cancel != nil {
		cancel()
	}
}

func (e *Engine) cancelBindFactoryLogin() {
	e.mu.Lock()
	cancel := e.bindCancel
	sess := e.bindSession
	hadBind := e.bindingFactoryID != ""
	e.bindingFactoryID = ""
	e.bindCancel = nil
	e.bindSession = nil
	e.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	if sess != nil {
		sess.Cleanup()
	}
	if hadBind {
		e.factoryNoticeWithTone("neutral", "已取消登录绑定。", "Login binding cancelled.")
	}
}

func (e *Engine) finishBindFactoryLogin(runCtx context.Context, targetID, targetLabel string, session *localsubs.DroidLoginSession) {
	defer session.Cleanup()
	e.clearBindSessionIfMatch(session)

	if session.MissingMarker != "" {
		if _, err := os.Stat(session.MissingMarker); err == nil {
			e.factoryNotice(
				"未找到 droid CLI，请先安装 Factory Droid CLI 后再绑定登录。",
				"droid CLI was not found. Install Factory Droid CLI and try again.",
			)
			e.pushLiveUpdates()
			return
		}
	}

	stagingEnv := localsubs.Env{
		HomeDir: session.RootDir,
		Getenv: func(k string) string {
			if k == "FACTORY_HOME_OVERRIDE" {
				return session.RootDir
			}
			return ""
		},
	}

	blob, hash, err := localsubs.CaptureDroidAuthSnapshot(stagingEnv)
	if err != nil {
		if errors.Is(err, localsubs.ErrFactoryAuthMissing) {
			e.factoryNoticeWithTone(
				"neutral",
				fmt.Sprintf("未检测到「%s」完成登录，已取消本次绑定。", targetLabel),
				fmt.Sprintf("No completed login was detected for '%s'. Binding cancelled.", targetLabel),
			)
		} else {
			e.factoryNotice(
				fmt.Sprintf("读取「%s」的登录快照失败，请重试。", targetLabel),
				fmt.Sprintf("Failed to read login snapshot for '%s'. Try again.", targetLabel),
			)
		}
		e.pushLiveUpdates()
		return
	}

	stagedSession := localsubs.ReadFactoryActiveSession(stagingEnv)

	saveCtx, cancel := context.WithTimeout(runCtx, 8*time.Second)
	defer cancel()

	e.factoryMu.Lock()
	next := e.factoryCopy()
	targetIdx := next.Index(targetID)
	if targetIdx < 0 {
		e.factoryMu.Unlock()
		e.pushLiveUpdates()
		return
	}

	boundIdx := targetIdx
	redirected := false
	if stagedSession != nil && stagedSession.Identity.UserID != "" {
		matchedID := matchFactoryAccountID(next.Accounts, stagedSession.Identity)
		if matchedID == "" {
			e.factoryMu.Unlock()
			e.factoryNotice(
				fmt.Sprintf("浏览器登录的 Factory 账号与「%s」不匹配，未保存快照。请确认浏览器登录对应账号后重试。", targetLabel),
				fmt.Sprintf("Browser login belongs to an unmonitored Factory account instead of '%s'. Snapshot was not saved.", targetLabel),
			)
			e.pushLiveUpdates()
			return
		}
		if matchedID != targetID {
			if mIdx := next.Index(matchedID); mIdx >= 0 {
				boundIdx = mIdx
				redirected = true
			}
		}
	}

	boundID := next.Accounts[boundIdx].ID
	boundLabel := next.Accounts[boundIdx].Label
	b64 := base64.StdEncoding.EncodeToString(blob)
	if err := e.host.SecretSet(saveCtx, store.FactoryAuthSnapVaultKey(boundID), b64); err != nil {
		e.factoryMu.Unlock()
		e.factoryNotice("未能保存加密登录快照到凭据仓，请重试。", "Could not save encrypted login snapshot to vault. Try again.")
		e.pushLiveUpdates()
		return
	}
	next.Accounts[boundIdx].HasLocalAuth = true
	next.Accounts[boundIdx].AuthBlobSHA256 = hash
	committed := e.commitFactory(saveCtx, next)
	e.factoryMu.Unlock()

	e.refreshFactoryLocalActive(true)
	if !committed {
		e.factoryNotice("登录快照已写入凭据仓，但账号状态保存失败。", "Login snapshot saved to vault, but saving account metadata failed.")
	} else if redirected {
		e.factoryNotice(
			fmt.Sprintf("检测到浏览器登录的是「%s」而非「%s」，已更新「%s」的登录快照；绑定「%s」时请在浏览器切换账号或使用无痕窗口登录。", boundLabel, targetLabel, boundLabel, targetLabel),
			fmt.Sprintf("Browser signed into '%s' instead of '%s'; updated '%s' snapshot. Switch accounts or use a private window to bind '%s'.", boundLabel, targetLabel, boundLabel, targetLabel),
		)
	} else {
		e.factorySuccessNotice(
			fmt.Sprintf("已绑定「%s」的加密登录快照，现在可一键点击「切换」。", boundLabel),
			fmt.Sprintf("Bound encrypted login snapshot for '%s'. You can now click Switch.", boundLabel),
		)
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
	e.mu.RLock()
	isBinding := e.bindingFactoryID == id
	e.mu.RUnlock()
	if isBinding {
		e.cancelBindFactoryLogin()
	}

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
	snapKey := store.FactoryAuthSnapVaultKey(id)
	snapVal, snapExists, snapErr := e.host.SecretGet(ctx, snapKey)
	if snapErr == nil && snapExists {
		_ = e.host.SecretDelete(ctx, snapKey)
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
		if snapExists {
			_ = e.host.SecretSet(cleanup, snapKey, snapVal)
		}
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
