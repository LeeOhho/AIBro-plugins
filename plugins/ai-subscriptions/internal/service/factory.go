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

const factoryAddLoginPendingID = "__add__"

var errFactoryBackupFailed = errors.New("factory outgoing snapshot backup failed")

// Factory accounts and the last selected view share their own non-secret KV
// document. Other subscriptions' background saves cannot overwrite it.
func (e *Engine) commitFactory(ctx context.Context, next store.FactoryState) bool {
	if next.SchemaVersion < store.FactorySchemaVersionV2 {
		next.SchemaVersion = store.FactorySchemaVersionV2
	}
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

func (e *Engine) getFactoryEnv() localsubs.Env {
	e.mu.RLock()
	env := e.factoryEnv
	e.mu.RUnlock()
	return env
}

func (e *Engine) getDroidKeyProvider() *localsubs.CachedDroidKeyProvider {
	e.mu.RLock()
	kp := e.factoryKeyProvider
	e.mu.RUnlock()
	return kp
}

func (e *Engine) decryptDroidBlobWithRetry(blob []byte) (*localsubs.DroidAuthPayload, []byte, error) {
	kp := e.getDroidKeyProvider()
	if kp == nil {
		return nil, nil, localsubs.ErrFactoryKeychainUnavailable
	}
	key, err := kp.Get()
	if err != nil {
		return nil, nil, err
	}
	payload, err := localsubs.DecryptDroidAuthBlob(blob, key)
	if err == nil {
		return payload, key, nil
	}
	// If decryption failed, invalidate the cached key once in case Droid rotated its keychain entry.
	kp.Invalidate()
	key2, err2 := kp.Get()
	if err2 != nil {
		return nil, nil, err2
	}
	payload2, err2 := localsubs.DecryptDroidAuthBlob(blob, key2)
	if err2 != nil {
		return nil, nil, err2
	}
	return payload2, key2, nil
}

// migrateFactoryToLoginSnapshots runs once on upgrade to v1.9.0:
//   - wipes all legacy fk-... API key records from host.secrets and old key-based Factory accounts
//   - stamps SchemaVersion = 2
//   - auto-imports the currently logged-in local ~/.factory/auth.v2.loginkeychain if present
func (e *Engine) migrateFactoryToLoginSnapshots(ctx context.Context) {
	if e.host == nil || !e.loadedFlag.Load() {
		return
	}
	cur := e.factoryCopy()
	if cur.SchemaVersion < store.FactorySchemaVersionV2 {
		e.factoryMu.Lock()
		latest := e.factoryCopy()
		if latest.SchemaVersion < store.FactorySchemaVersionV2 {
			wipeCtx, cancel := context.WithTimeout(ctx, 6*time.Second)
			deletedKeys := map[string]bool{}
			for _, a := range latest.Accounts {
				k := store.FactoryVaultKey(a.ID)
				if !deletedKeys[k] {
					_ = e.host.SecretDelete(wipeCtx, k)
					deletedKeys[k] = true
				}
			}
			if allKeys, err := e.host.SecretList(wipeCtx); err == nil {
				for _, k := range allKeys {
					if strings.HasPrefix(k, "factory_key:") && !deletedKeys[k] {
						_ = e.host.SecretDelete(wipeCtx, k)
						deletedKeys[k] = true
					}
				}
			}
			next := store.FactoryState{
				SchemaVersion: store.FactorySchemaVersionV2,
			}
			_ = e.commitFactory(wipeCtx, next)
			cancel()
			if len(deletedKeys) > 0 || len(latest.Accounts) > 0 {
				e.host.Log("info", "已升级至 Factory 登录快照模式并清理旧版 API Key 记录")
			}
		}
		e.factoryMu.Unlock()
	}

	e.mu.RLock()
	autoDetect := e.options.EnableLocalAutoDetect
	stFactory := e.state.Factory
	e.mu.RUnlock()
	if autoDetect && !stFactory.AutoImportedLocal && len(stFactory.Accounts) == 0 {
		e.importCurrentLocalFactory(ctx, true)
	}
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
	case "factory.add", "factory.addLogin", "factory.bindLogin":
		e.startAddFactoryLogin(ctx, id)
	case "factory.importCurrent", "factory.captureCurrent":
		e.importCurrentLocalFactory(ctx, false)
	case "factory.switchLocal":
		e.switchFactoryLocal(ctx, id)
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
						e.refreshFactoryAccountInternal(bg, accID, true)
					}()
				}
				wg.Wait()
				if len(accounts) > 0 && bg.Err() == nil {
					e.factoryMu.Lock()
					_ = e.commitFactory(bg, e.factoryCopy())
					e.factoryMu.Unlock()
				}
				e.refreshFactoryLocalActive(true)
				e.pushLiveUpdates()
			})
		} else if id == store.FactoryLocalID {
			e.launchBackground(func(bg context.Context) { e.RefreshSingleLocalSub(bg, store.FactoryLocalID) })
		} else if id != "" {
			e.launchBackground(func(bg context.Context) { e.refreshFactoryAccount(bg, id); e.pushLiveUpdates() })
		}
	}
	e.pushAfterSyncPageAction()
}

func (e *Engine) upsertFactoryLoginSnapshot(
	ctx context.Context,
	blob []byte,
	blobHash string,
	payload *localsubs.DroidAuthPayload,
	markAutoImported bool,
) (accountID string, label string, updatedExisting bool, ok bool) {
	if payload == nil || payload.UserID == "" {
		return "", "", false, false
	}
	e.factoryMu.Lock()
	defer e.factoryMu.Unlock()

	next := e.factoryCopy()
	next.SchemaVersion = store.FactorySchemaVersionV2
	if markAutoImported {
		next.AutoImportedLocal = true
	}

	ident := payload.Identity()
	existingID := matchFactoryAccountID(next.Accounts, ident)
	b64 := base64.StdEncoding.EncodeToString(blob)

	if existingID != "" {
		idx := next.Index(existingID)
		if idx >= 0 {
			if err := e.host.SecretSet(ctx, store.FactoryAuthSnapVaultKey(existingID), b64); err != nil {
				return "", "", true, false
			}
			if lbl := payload.DisplayLabel(); lbl != "" && lbl != "Factory" {
				next.Accounts[idx].Label = lbl
			}
			next.Accounts[idx].Region = payload.Region
			if ident.OrgID != "" {
				next.Accounts[idx].Identity = ident
			}
			next.Accounts[idx].HasLocalAuth = true
			next.Accounts[idx].AuthBlobSHA256 = blobHash
			if next.Accounts[idx].Status == "session_expired" || next.Accounts[idx].Status == "missing_snapshot" || next.Accounts[idx].Status == "invalid_key" {
				next.Accounts[idx].Status = "available"
			}
			if !e.commitFactory(ctx, next) {
				return "", "", true, false
			}
			return existingID, next.Accounts[idx].Label, true, true
		}
	}

	if len(next.Accounts) >= store.MaxKeysPerProvider {
		return "", "", false, false
	}
	newAcc := store.FactoryAccount{
		ID:             store.NewID(),
		Label:          payload.DisplayLabel(),
		Region:         payload.Region,
		Identity:       ident,
		Status:         "available",
		HasLocalAuth:   true,
		AuthBlobSHA256: blobHash,
	}
	snapKey := store.FactoryAuthSnapVaultKey(newAcc.ID)
	if err := e.host.SecretSet(ctx, snapKey, b64); err != nil {
		return "", "", false, false
	}
	next.Accounts = append(next.Accounts, newAcc)
	if next.Selected == "" {
		next.Selected = newAcc.ID
	}
	if !e.commitFactory(ctx, next) {
		cleanup, done := context.WithTimeout(context.WithoutCancel(ctx), 4*time.Second)
		defer done()
		_ = e.host.SecretDelete(cleanup, snapKey)
		return "", "", false, false
	}
	return newAcc.ID, newAcc.Label, false, true
}

func (e *Engine) importCurrentLocalFactory(ctx context.Context, silent bool) {
	blob, hash, err := localsubs.CaptureDroidAuthSnapshot(e.getFactoryEnv())
	if err != nil {
		if !silent {
			switch {
			case errors.Is(err, localsubs.ErrFactoryAuthBusy):
				e.factoryNotice("Droid 正在更新凭证，请稍后重试。", "Droid is currently updating credentials. Try again shortly.")
			case errors.Is(err, localsubs.ErrFactoryAuthMissing):
				e.factoryNotice("未检测到本机 Droid 登录，请点击「添加账号」完成登录。", "No local Droid login found. Click Add Account to sign in.")
			default:
				e.factoryNotice("未能读取本机 Droid 登录快照，请重试。", "Could not read local Droid login snapshot. Try again.")
			}
		}
		return
	}

	if !silent {
		if !e.ensureFactoryVaultKeyOnUserClick(ctx) {
			return
		}
	}

	payload, _, err := e.decryptDroidBlobWithRetry(blob)
	if err != nil {
		if !silent {
			if errors.Is(err, localsubs.ErrFactoryKeychainUnavailable) {
				e.factoryNotice("凭据仓尚未导入 Factory 解密密钥，请先点击「导入 Factory 密钥」。", "Factory decryption key is not in the vault yet. Click Import Factory key first.")
			} else {
				e.factoryNotice("无法解析本机 Droid 登录快照，请通过「添加账号」重新登录。", "Could not decrypt local Droid login snapshot. Use Add Account to sign in again.")
			}
		}
		return
	}

	acctID, label, updated, ok := e.upsertFactoryLoginSnapshot(ctx, blob, hash, payload, true)
	if !ok {
		if !silent {
			e.factoryNotice("未能保存本机 Factory 账号快照，请重试。", "Could not save local Factory account snapshot. Try again.")
		}
		return
	}

	e.refreshFactoryLocalActive(true)
	if !silent {
		e.mu.Lock()
		e.editingTarget = &editTarget{Kind: "local", LocalID: store.FactoryLocalID}
		e.mu.Unlock()
		if updated {
			e.factorySuccessNotice(
				fmt.Sprintf("已更新本机 Factory 账号「%s」的登录快照。", label),
				fmt.Sprintf("Updated login snapshot for local Factory account '%s'.", label),
			)
		} else {
			e.factorySuccessNotice(
				fmt.Sprintf("已收录本机 Factory 账号「%s」，正在读取额度。", label),
				fmt.Sprintf("Imported local Factory account '%s'. Loading quota...", label),
			)
		}
		e.launchBackground(func(bg context.Context) {
			e.refreshFactoryAccount(bg, acctID)
			e.pushLiveUpdates()
		})
	}
}

func (e *Engine) startAddFactoryLogin(ctx context.Context, reloginAccountID string) {
	hintLabel := ""
	pendingKey := factoryAddLoginPendingID
	if reloginAccountID != "" && reloginAccountID != store.FactoryLocalID {
		cur := e.factoryCopy()
		if idx := cur.Index(reloginAccountID); idx >= 0 {
			hintLabel = cur.Accounts[idx].Label
			pendingKey = reloginAccountID
		}
	}

	e.mu.Lock()
	if e.bindingFactoryID != "" {
		e.mu.Unlock()
		e.factoryNotice("已有终端登录正在进行，请先完成或取消当前登录。", "A Terminal login is already in progress. Finish or cancel it first.")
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

	session, err := launcher(hintLabel, en)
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
		e.factoryNotice("已有终端登录正在进行，请先完成或取消当前登录。", "A Terminal login is already in progress.")
		return
	}
	e.bindingFactoryID = pendingKey
	e.bindCancel = bindCancel
	e.bindSession = session
	e.editingTarget = &editTarget{Kind: "local", LocalID: store.FactoryLocalID}
	e.mu.Unlock()

	e.factoryNoticeWithTone(
		"accent",
		"已打开终端登录 Factory：请在终端完成 Droid 登录（支持在本机或手机浏览器确认设备码），登录后输入 /quit 自动收录账号与额度。",
		"Opened Terminal for Factory login: finish Droid login (confirm device code on this or another device), then type /quit to save the account.",
	)

	e.wg.Add(1)
	go func() {
		defer e.wg.Done()
		ticker := time.NewTicker(pollEvery)
		defer ticker.Stop()
		for {
			if _, err := os.Stat(session.DoneMarker); err == nil {
				e.finishAddFactoryLogin(runCtx, session)
				return
			}
			select {
			case <-bindCtx.Done():
				e.clearBindSessionIfMatch(session)
				session.Cleanup()
				if errors.Is(bindCtx.Err(), context.DeadlineExceeded) {
					e.factoryNotice(
						"终端登录超时，已清理临时目录，可重新点击「添加账号」。",
						"Terminal login timed out. Temporary directory cleaned up; click Add Account to retry.",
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
		e.factoryNoticeWithTone("neutral", "已取消本次终端登录。", "Terminal login cancelled.")
	}
}

func (e *Engine) finishAddFactoryLogin(runCtx context.Context, session *localsubs.DroidLoginSession) {
	defer session.Cleanup()
	e.clearBindSessionIfMatch(session)

	if session.MissingMarker != "" {
		if _, err := os.Stat(session.MissingMarker); err == nil {
			e.factoryNotice(
				"未找到 droid CLI，请先安装 Factory Droid CLI 后再添加账号。",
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
			e.factoryNoticeWithTone("neutral", "未检测到登录完成，已取消添加。", "No completed login detected. Cancelled.")
		} else {
			e.factoryNotice("读取登录快照失败，请重试。", "Failed to read login snapshot. Try again.")
		}
		e.pushLiveUpdates()
		return
	}

	payload, _, err := e.decryptDroidBlobWithRetry(blob)
	if err != nil {
		if errors.Is(err, localsubs.ErrFactoryKeychainUnavailable) {
			e.factoryNotice("终端登录已完成，但凭据仓尚未导入 Factory 解密密钥。请点击「导入 Factory 密钥」由基座一次性导入后再点「收录本机账号」。", "Terminal login finished, but the Factory decryption key is not in the vault yet. Click Import Factory key once, then import the account.")
		} else {
			e.factoryNotice("登录快照无法解析，请重新尝试添加账号。", "Could not decrypt login snapshot. Try adding the account again.")
		}
		e.pushLiveUpdates()
		return
	}

	saveCtx, cancel := context.WithTimeout(runCtx, 8*time.Second)
	defer cancel()

	acctID, label, updated, ok := e.upsertFactoryLoginSnapshot(saveCtx, blob, hash, payload, false)
	if !ok {
		e.factoryNotice("未能保存 Factory 账号快照（可能已达数量上限或凭据仓不可用）。", "Could not save Factory account snapshot (account limit reached or vault unavailable).")
		e.pushLiveUpdates()
		return
	}

	e.refreshFactoryLocalActive(true)
	if updated {
		e.factorySuccessNotice(
			fmt.Sprintf("已更新 Factory 账号「%s」的加密登录快照，正在刷新额度。", label),
			fmt.Sprintf("Updated login snapshot for '%s'. Refreshing quota...", label),
		)
	} else {
		e.factorySuccessNotice(
			fmt.Sprintf("已添加 Factory 账号「%s」，正在读取额度。", label),
			fmt.Sprintf("Added Factory account '%s'. Loading quota...", label),
		)
	}
	e.pushLiveUpdates()

	// Immediately load quotas for the newly added/updated account.
	e.refreshFactoryAccount(runCtx, acctID)
	e.pushLiveUpdates()
}

func (e *Engine) switchFactoryLocal(ctx context.Context, targetID string) {
	if targetID == "" || targetID == store.FactoryLocalID {
		return
	}

	e.factoryMu.Lock()
	next := e.factoryCopy()
	targetIdx := next.Index(targetID)
	if targetIdx < 0 {
		e.factoryMu.Unlock()
		return
	}
	targetLabel := next.Accounts[targetIdx].Label
	targetIdentity := next.Accounts[targetIdx].Identity
	snapKey := store.FactoryAuthSnapVaultKey(targetID)
	rawB64, exists, err := e.host.SecretGet(ctx, snapKey)
	if err != nil {
		e.factoryMu.Unlock()
		e.factoryNotice("加密凭据仓暂不可用，未切换账号。", "Vault unavailable. Account was not switched.")
		return
	}
	if !exists || strings.TrimSpace(rawB64) == "" {
		e.factoryMu.Unlock()
		e.factoryNotice(
			fmt.Sprintf("「%s」缺少登录快照，请点击「重新登录」。", targetLabel),
			fmt.Sprintf("'%s' is missing its login snapshot. Click Sign in again.", targetLabel),
		)
		return
	}
	targetBlob, err := base64.StdEncoding.DecodeString(strings.TrimSpace(rawB64))
	if err != nil || len(targetBlob) < 16 {
		e.factoryMu.Unlock()
		e.factoryNotice(
			fmt.Sprintf("「%s」的登录快照无效，请点击「重新登录」。", targetLabel),
			fmt.Sprintf("Login snapshot for '%s' is invalid. Click Sign in again.", targetLabel),
		)
		return
	}
	// Ensure Factory decryption key is in AI Bro's vault on this explicit user click before
	// validating target snapshot or touching ~/.factory/.
	if !e.ensureFactoryVaultKeyOnUserClick(ctx) {
		e.factoryMu.Unlock()
		return
	}
	// Validate target snapshot is decryptable with current vault key before touching ~/.factory/.
	_, key, decErr := e.decryptDroidBlobWithRetry(targetBlob)
	if decErr != nil {
		e.factoryMu.Unlock()
		if errors.Is(decErr, localsubs.ErrFactoryKeychainUnavailable) {
			e.factoryNotice("凭据仓尚未导入 Factory 解密密钥，未切换账号。请先点击「导入 Factory 密钥」。", "Factory decryption key is not in the vault yet. Account was not switched; click Import Factory key first.")
		} else {
			e.factoryNotice(
				fmt.Sprintf("「%s」的登录快照校验失败，请重新登录后再切换。", targetLabel),
				fmt.Sprintf("Target login snapshot for '%s' failed validation. Sign in again before switching.", targetLabel),
			)
		}
		return
	}

	env := e.getFactoryEnv()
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
		if outIdx < 0 && len(key) == 32 {
			if prevPayload, err := localsubs.DecryptDroidAuthBlob(prevBlob, key); err == nil {
				if matched := matchFactoryAccountID(next.Accounts, prevPayload.Identity()); matched != "" {
					outIdx = next.Index(matched)
				}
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
			e.factoryNotice("未能备份当前账号的最新加密登录，已取消切换。", "Could not back up the current encrypted login. Switch was cancelled.")
		case errors.Is(swapErr, localsubs.ErrFactoryAuthInvalid):
			e.factoryNotice("目标登录快照无效，请重新登录该账号。", "Target login snapshot is invalid. Sign in again.")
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

	now := e.now()
	e.mu.Lock()
	e.state.Factory.LocalActive = &store.FactoryActiveSession{
		Identity:       targetIdentity,
		Source:         "auth_blob_hash",
		ObservedAt:     now.UTC().Format(time.RFC3339),
		AuthBlobSHA256: newHash,
	}
	e.factoryActiveAt = now
	e.factoryPopoverPinUntil = now.Add(factoryPopoverPinWindow)
	if committed {
		e.banner = nil
		e.factorySwitchNote = fmt.Sprintf("已切换至 %s · 新开 Droid CLI 生效", targetLabel)
		e.factorySwitchNoteEn = fmt.Sprintf("Switched to %s · Active for new Droid CLI sessions", targetLabel)
	}
	e.mu.Unlock()

	if !committed {
		e.factoryNotice(
			fmt.Sprintf("本机登录已切换为「%s」，但状态保存失败，请刷新重试。", targetLabel),
			fmt.Sprintf("Switched local login to '%s', but saving plugin state failed.", targetLabel),
		)
	}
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
	snapKey := store.FactoryAuthSnapVaultKey(id)
	snapVal, snapExists, err := e.host.SecretGet(ctx, snapKey)
	if err != nil || (snapExists && e.host.SecretDelete(ctx, snapKey) != nil) {
		e.factoryNotice("无法更新加密凭据仓，账号已保留。", "Could not update the vault. The account was kept.")
		return
	}
	// Best-effort cleanup of any legacy factory_key:<id>.
	_ = e.host.SecretDelete(ctx, store.FactoryVaultKey(id))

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
		if snapExists && e.host.SecretSet(cleanup, snapKey, snapVal) != nil {
			e.factoryNotice("移除失败，原登录快照未能恢复。", "Removal failed and the login snapshot could not be restored.")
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
	localActive := e.state.Factory.LocalActive
	allAccounts := e.state.Factory.Clone().Accounts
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

	readCtx, cancel := context.WithTimeout(ctx, 14*time.Second)
	defer cancel()

	env := e.getFactoryEnv()
	now := e.now()
	var quotas []store.QuotaItem
	status := "unavailable"
	updatedHash := a.AuthBlobSHA256
	updatedLabel := a.Label
	updatedRegion := a.Region

	isLocalActive := matchFactoryActiveSessionID(allAccounts, localActive) == id
	if !isLocalActive && a.AuthBlobSHA256 != "" {
		if liveHash := localsubs.HashLocalDroidAuthFile(env); liveHash != "" && liveHash == a.AuthBlobSHA256 {
			isLocalActive = true
		}
	}

	var blob []byte
	var blobHash string
	var payload *localsubs.DroidAuthPayload
	var key []byte
	usedLiveFile := false

	// Step 1: Load encrypted snapshot (lockless atomic read of ~/.factory/auth.v2.loginkeychain
	// for the active account, or AI Bro vault snapshot for inactive accounts). Droid locks are
	// only acquired if an expired token actually requires writing back to disk.
	if isLocalActive {
		if liveBlob, liveHash, err := localsubs.ReadDroidAuthSnapshotNoLock(env); err == nil {
			if p, k, derr := e.decryptDroidBlobWithRetry(liveBlob); derr == nil && (a.Identity.UserID == "" || p.UserID == a.Identity.UserID) {
				blob = liveBlob
				blobHash = liveHash
				payload = p
				key = k
				usedLiveFile = true
				if liveHash != a.AuthBlobSHA256 {
					// Keep vault snapshot synchronized with Droid's freshest rotated token.
					_ = e.host.SecretSet(readCtx, store.FactoryAuthSnapVaultKey(id), base64.StdEncoding.EncodeToString(liveBlob))
					updatedHash = liveHash
				}
			}
		}
	}

	if payload == nil {
		rawB64, exists, err := e.host.SecretGet(readCtx, store.FactoryAuthSnapVaultKey(id))
		if err != nil {
			status = "vault_unavailable"
		} else if !exists || strings.TrimSpace(rawB64) == "" {
			status = "missing_snapshot"
		} else if decoded, decErr := base64.StdEncoding.DecodeString(strings.TrimSpace(rawB64)); decErr != nil {
			status = "session_expired"
		} else {
			p, k, derr := e.decryptDroidBlobWithRetry(decoded)
			if derr != nil {
				if errors.Is(derr, localsubs.ErrFactoryKeychainUnavailable) {
					status = "keychain_unavailable"
				} else {
					status = "session_expired"
				}
			} else {
				blob = decoded
				blobHash = localsubs.HashAuthBlob(decoded)
				payload = p
				key = k
			}
		}
	}

	// Step 2: Refresh OAuth token if expired (under Droid locks for active account, or vault-only for inactive),
	// then call GET /api/billing/limits (with one 401 refresh retry).
	if payload != nil {
		if lbl := payload.DisplayLabel(); lbl != "" && lbl != "Factory" {
			updatedLabel = lbl
		}
		if payload.Region != "" {
			updatedRegion = payload.Region
		}
		if updatedRegion == "" {
			updatedRegion = "global"
		}

		doTokenRefresh := func(force bool) (string, bool) {
			if usedLiveFile {
				newBlob, newPayload, _, rStatus, rErr := localsubs.RefreshLocalDroidAuthUnderLock(
					env,
					payload.UserID,
					key,
					now,
					force,
					func(lp *localsubs.DroidAuthPayload) (string, string, string) {
						return e.factoryClient.RefreshOAuthToken(readCtx, lp.ClientID, lp.RefreshToken, lp.Issuer)
					},
				)
				if rErr != nil {
					if errors.Is(rErr, localsubs.ErrFactoryAuthBusy) {
						return "busy", false
					}
					return rStatus, false
				}
				payload = newPayload
				blob = newBlob
				blobHash = localsubs.HashAuthBlob(newBlob)
				updatedHash = blobHash
				_ = e.host.SecretSet(readCtx, store.FactoryAuthSnapVaultKey(id), base64.StdEncoding.EncodeToString(newBlob))
				return "available", true
			}

			newAccess, newRefresh, rStatus := e.factoryClient.RefreshOAuthToken(readCtx, payload.ClientID, payload.RefreshToken, payload.Issuer)
			if rStatus != "available" {
				return rStatus, false
			}
			newBlob, newPayload, rErr := localsubs.UpdateAndReencryptDroidAuth(payload, newAccess, newRefresh, key)
			if rErr != nil {
				return "unavailable", false
			}
			// Persist rotated refresh_token immediately so it is never lost.
			b64 := base64.StdEncoding.EncodeToString(newBlob)
			if err := e.host.SecretSet(readCtx, store.FactoryAuthSnapVaultKey(id), b64); err != nil {
				retryCtx, retryCancel := context.WithTimeout(context.WithoutCancel(ctx), 3*time.Second)
				_ = e.host.SecretSet(retryCtx, store.FactoryAuthSnapVaultKey(id), b64)
				retryCancel()
			}
			payload = newPayload
			blob = newBlob
			blobHash = localsubs.HashAuthBlob(newBlob)
			updatedHash = blobHash
			return "available", true
		}

		didRefresh := false
		if payload.IsExpiredAt(now) {
			rStatus, ok := doTokenRefresh(false)
			if rStatus == "busy" {
				return
			}
			if !ok {
				status = rStatus
			} else {
				didRefresh = true
			}
		}

		if status == "unavailable" {
			quotas, status = e.factoryClient.Limits(readCtx, payload.AccessToken, updatedRegion)
			if status == "session_expired" && !didRefresh {
				rStatus, ok := doTokenRefresh(true)
				if rStatus == "busy" {
					return
				}
				if ok {
					quotas, status = e.factoryClient.Limits(readCtx, payload.AccessToken, updatedRegion)
				} else {
					status = rStatus
				}
			}
		}
		_ = blob
		_ = blobHash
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
	if updatedLabel != "" {
		next.Accounts[i].Label = updatedLabel
	}
	if updatedRegion != "" {
		next.Accounts[i].Region = updatedRegion
	}
	if updatedHash != "" {
		next.Accounts[i].HasLocalAuth = true
		next.Accounts[i].AuthBlobSHA256 = updatedHash
	}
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
	case "session_expired", "invalid_key":
		return tr(en, "登录已过期，请重新登录", "Session expired. Sign in again.")
	case "missing_snapshot", "missing_key":
		return tr(en, "缺少登录快照，请重新登录", "Login snapshot missing. Sign in again.")
	case "keychain_unavailable":
		return tr(en, "需由 AI Bro 基座一次性导入 Factory 解密密钥至凭据仓，导入后后续刷新与升级均不再弹密码框。", "Import the Factory decryption key once via AI Bro Host into the encrypted vault so future refreshes and updates need no Keychain prompt.")
	case "forbidden":
		return tr(en, "无权读取", "Permission denied")
	case "rate_limited":
		return tr(en, "请求过于频繁，请稍后刷新", "Rate limited. Refresh later.")
	case "unverified":
		return tr(en, "未能确认账号和组织", "Could not verify account and organization")
	case "identity_changed":
		return tr(en, "登录身份已变化，请重新登录", "Account identity changed. Sign in again.")
	case "vault_unavailable":
		return tr(en, "加密凭据仓暂不可用", "Vault unavailable")
	default:
		return tr(en, "暂时无法读取，请刷新重试", "Unavailable. Refresh to retry.")
	}
}
