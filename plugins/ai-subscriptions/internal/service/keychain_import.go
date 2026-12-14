package service

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"strings"
	"sync"
	"time"

	"aibro.plugins/ai-subscriptions/internal/hostrpc"
	"aibro.plugins/ai-subscriptions/internal/localsubs"
	"aibro.plugins/ai-subscriptions/internal/store"
)

const (
	hostKeychainAllProfile      = "all"
	hostKeychainFactoryProfile  = "factory_cli"
	hostKeychainFactoryVaultKey = "host.keychain-import.factory-cli"
	hostKeychainZCodeProfile    = "zcode_credential_encryption"
	hostKeychainZCodeVaultKey   = "host.keychain-import.zcode"

	vaultKeyStateUnknown int32 = 0
	vaultKeyStatePresent int32 = 1
	vaultKeyStateMissing int32 = 2
)

// keychainImportHints summarizes Host Keychain import availability for the current render pass.
// On AI Bro v3.2.1+ (`host.keychain.managedInSettings`), the Host itself manages automatic
// one-time Keychain migration and Settings → Permissions re-authorization, so plugins render
// ZERO import buttons anywhere on Popover, Home, Manage, or Detail views.
type keychainImportHints struct {
	NeedsFactory      bool
	NeedsZCode        bool
	HostSupports      bool // hostCapabilities["host.keychain.importOnce"]
	ManagedInSettings bool // hostCapabilities["host.keychain.managedInSettings"] (host v3.2.1+)
}

// LocalKeychainProbe inspects local read-only files (zero Keychain access, zero network)
// to report whether encrypted Factory or zCode credential files exist on this Mac.
type LocalKeychainProbe func() (hasFactoryFile, hasZCodeOSEncrypted bool)

// EnableHostVaultKeyImport wires AI Bro v3.2.0 host-mediated vault key providers and local
// read-only file detection for Factory and zCode. Refreshes ONLY read `host.secrets.get`;
// `host.keychain.importOnce` is invoked strictly on explicit user `page.action` clicks.
func (e *Engine) EnableHostVaultKeyImport(clearZCodeNegativeCache func()) {
	e.mu.Lock()
	e.usingHostFactoryVault = true
	e.onZCodeKeyImported = clearZCodeNegativeCache
	e.factoryKeyProvider = localsubs.NewCachedDroidKeyProvider(e.HostVaultDroidKeyProvider)
	e.localKeychainProbe = e.defaultLocalKeychainProbe
	e.mu.Unlock()
}

// SetLocalKeychainProbe overrides local encrypted file detection (used in unit tests).
func (e *Engine) SetLocalKeychainProbe(probe LocalKeychainProbe) {
	e.mu.Lock()
	e.localKeychainProbe = probe
	e.localKeychainProbeAt = time.Time{}
	e.mu.Unlock()
}

// SetZCodeKeyImportedHook registers a callback cleared after explicit zCode vault import.
func (e *Engine) SetZCodeKeyImportedHook(hook func()) {
	e.mu.Lock()
	e.onZCodeKeyImported = hook
	e.mu.Unlock()
}

func (e *Engine) defaultLocalKeychainProbe() (hasFactoryFile, hasZCodeOSEncrypted bool) {
	env := e.getFactoryEnv()
	hasFactoryFile = localsubs.HashLocalDroidAuthFile(env) != ""
	_, hasZCodeOSEncrypted = localsubs.ResolveZCodeOSCredentialsPath(env)
	return hasFactoryFile, hasZCodeOSEncrypted
}

// probeImportedKeyVaultState performs a single read-only vault metadata check during startup
// (`host.secrets.list`, zero macOS Keychain access) so UI surfaces know immediately whether
// Factory / zCode keys are already stored in AI Bro's AES-GCM vault.
func (e *Engine) probeImportedKeyVaultState(ctx context.Context) {
	if e.host == nil {
		return
	}
	checkCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()

	if keys, err := e.host.SecretList(checkCtx); err == nil {
		hasFactory := false
		hasZCode := false
		for _, k := range keys {
			switch k {
			case hostKeychainFactoryVaultKey:
				hasFactory = true
			case hostKeychainZCodeVaultKey:
				hasZCode = true
			}
		}
		if hasFactory {
			e.factoryVaultKeyState.Store(vaultKeyStatePresent)
		} else {
			e.factoryVaultKeyState.Store(vaultKeyStateMissing)
		}
		if hasZCode {
			e.zcodeVaultKeyState.Store(vaultKeyStatePresent)
		} else {
			e.zcodeVaultKeyState.Store(vaultKeyStateMissing)
		}
		return
	}

	// Fallback if host does not support secret listing: check individual vault keys read-only.
	if raw, ok, err := e.host.SecretGet(checkCtx, hostKeychainFactoryVaultKey); err == nil {
		if ok && strings.TrimSpace(raw) != "" {
			e.factoryVaultKeyState.Store(vaultKeyStatePresent)
		} else {
			e.factoryVaultKeyState.Store(vaultKeyStateMissing)
		}
	}
	if raw, ok, err := e.host.SecretGet(checkCtx, hostKeychainZCodeVaultKey); err == nil {
		if ok && strings.TrimSpace(raw) != "" {
			e.zcodeVaultKeyState.Store(vaultKeyStatePresent)
		} else {
			e.zcodeVaultKeyState.Store(vaultKeyStateMissing)
		}
	}
}

// HostVaultDroidKeyProvider reads Droid's AES-256 key STRICTLY from AI Bro's AES-GCM vault
// (`host.secrets.get`). It NEVER calls `host.keychain.importOnce` or macOS Keychain directly,
// guaranteeing background, cold-start, and scheduled refreshes never trigger `-32004` or password prompts.
func (e *Engine) HostVaultDroidKeyProvider() ([]byte, error) {
	if e.host == nil {
		return nil, localsubs.ErrFactoryKeychainUnavailable
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	raw, ok, err := e.host.SecretGet(ctx, hostKeychainFactoryVaultKey)
	if err != nil {
		return nil, localsubs.ErrFactoryKeychainUnavailable
	}
	if ok {
		if key, valid := localsubs.DecodeDroidAES256Key(strings.TrimSpace(raw)); valid {
			e.factoryVaultKeyState.Store(vaultKeyStatePresent)
			return key, nil
		}
	}
	e.factoryVaultKeyState.Store(vaultKeyStateMissing)
	return nil, localsubs.ErrFactoryKeychainUnavailable
}

// HostVaultZCodeKeyProvider reads ZCode's AES-256 key STRICTLY from AI Bro's AES-GCM vault
// (`host.secrets.get`). It NEVER calls `host.keychain.importOnce` or macOS Keychain directly.
func (e *Engine) HostVaultZCodeKeyProvider(_ string) ([]byte, error) {
	if e.host == nil {
		return nil, localsubs.ErrZCodeKeychainUnavailable
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	raw, ok, err := e.host.SecretGet(ctx, hostKeychainZCodeVaultKey)
	if err != nil {
		return nil, localsubs.ErrZCodeKeychainUnavailable
	}
	if ok {
		if key, valid := localsubs.DecodeZCodeAES256Key(strings.TrimSpace(raw)); valid {
			e.zcodeVaultKeyState.Store(vaultKeyStatePresent)
			return key, nil
		}
	}
	e.zcodeVaultKeyState.Store(vaultKeyStateMissing)
	return nil, localsubs.ErrZCodeKeychainUnavailable
}

const localKeychainProbeTTL = 5 * time.Second

func (e *Engine) cachedLocalKeychainFiles() (hasFactoryFile, hasZCodeFile bool) {
	e.mu.RLock()
	probe := e.localKeychainProbe
	cachedAt := e.localKeychainProbeAt
	cachedFactory := e.cachedHasFactoryFile
	cachedZCode := e.cachedHasZCodeOSFile
	e.mu.RUnlock()

	if probe == nil {
		return false, false
	}
	now := e.now()
	if !cachedAt.IsZero() && now.Sub(cachedAt) < localKeychainProbeTTL {
		return cachedFactory, cachedZCode
	}
	f, z := probe()
	e.mu.Lock()
	e.localKeychainProbeAt = now
	e.cachedHasFactoryFile = f
	e.cachedHasZCodeOSFile = z
	e.mu.Unlock()
	return f, z
}

func (e *Engine) computeKeychainImportHints(st store.State, opts Options) keychainImportHints {
	hostSupports := e.hasHostCapability("host.keychain.importOnce")
	managedInSettings := e.hasHostCapability("host.keychain.managedInSettings")
	if e.host == nil {
		return keychainImportHints{HostSupports: hostSupports, ManagedInSettings: managedInSettings}
	}

	e.mu.RLock()
	usingHostFactoryVault := e.usingHostFactoryVault
	e.mu.RUnlock()

	hasFactoryFile, hasZCodeFile := e.cachedLocalKeychainFiles()

	// Factory needs one-time import if the vault does not hold the key AND either:
	//   - a saved Factory account reported `keychain_unavailable`, or
	//   - we are using the Host vault provider, auto-detect is enabled, a local encrypted
	//     auth.v2.loginkeychain exists, and no Factory account is already readable.
	factoryPresent := e.factoryVaultKeyState.Load() == vaultKeyStatePresent
	anyFactoryKeychainErr := false
	anyFactoryAvailable := false
	for _, a := range st.Factory.Accounts {
		if a.Status == "keychain_unavailable" {
			anyFactoryKeychainErr = true
		}
		if a.Status == "available" && len(a.Quotas) > 0 {
			anyFactoryAvailable = true
		}
	}
	needsFactory := false
	if !factoryPresent {
		if anyFactoryKeychainErr {
			needsFactory = true
		} else if usingHostFactoryVault && opts.EnableLocalAutoDetect && hasFactoryFile && !anyFactoryAvailable {
			needsFactory = true
		}
	}

	// zCode needs one-time import only when auto-detect is enabled, local credentials.json
	// contains `enc:v2:os:` entries, and the vault does not hold the zCode key yet.
	zcodePresent := e.zcodeVaultKeyState.Load() == vaultKeyStatePresent
	needsZCode := opts.EnableLocalAutoDetect && !zcodePresent && hasZCodeFile

	return keychainImportHints{
		NeedsFactory:      needsFactory,
		NeedsZCode:        needsZCode,
		HostSupports:      hostSupports,
		ManagedInSettings: managedInSettings,
	}
}

// HandleVaultUpdated processes Host v3.2.1+ `plugin.vaultUpdated` notifications after AI Bro
// writes newly imported Keychain keys into this plugin's AES-GCM vault (either on first-run
// automatic Host prompt or when the user clicks "未授权" in Settings → Permissions).
// It clears negative caches, reloads vault state, and refreshes Factory / zCode quotas immediately.
func (e *Engine) HandleVaultUpdated(ctx context.Context, keys, profiles []string) {
	if e.host == nil {
		return
	}
	if ctx == nil {
		ctx = context.Background()
	}

	touchFactory := false
	touchZCode := false
	for _, k := range keys {
		switch strings.TrimSpace(k) {
		case hostKeychainFactoryVaultKey:
			touchFactory = true
		case hostKeychainZCodeVaultKey:
			touchZCode = true
		}
	}
	for _, p := range profiles {
		switch strings.TrimSpace(p) {
		case hostKeychainFactoryProfile:
			touchFactory = true
		case hostKeychainZCodeProfile:
			touchZCode = true
		case hostKeychainAllProfile:
			touchFactory = true
			touchZCode = true
		}
	}
	if !touchFactory && !touchZCode {
		touchFactory = true
		touchZCode = true
	}

	e.launchBackground(func(bg context.Context) {
		e.ensureLoaded(bg)
		e.probeImportedKeyVaultState(bg)
		e.mu.Lock()
		if e.banner != nil && e.banner.ShowInPopover {
			e.banner = nil
		}
		e.mu.Unlock()
		if touchFactory && e.factoryVaultKeyState.Load() == vaultKeyStatePresent {
			e.onVaultKeyReady(bg, hostKeychainFactoryProfile, true)
		}
		if touchZCode && e.zcodeVaultKeyState.Load() == vaultKeyStatePresent {
			e.onVaultKeyReady(bg, hostKeychainZCodeProfile, true)
		}
		e.pushLiveUpdates()
	})
}

func keychainImportAction(profile, style string, compact, en bool) UIAction {
	var title string
	switch profile {
	case hostKeychainAllProfile:
		title = tr(en, "同步本机钥匙串", "Sync local Keychain")
	case hostKeychainFactoryProfile:
		if compact {
			title = tr(en, "Factory 密钥", "Factory key")
		} else {
			title = tr(en, "导入 Factory 密钥", "Import Factory key")
		}
	case hostKeychainZCodeProfile:
		if compact {
			title = tr(en, "zCode 密钥", "zCode key")
		} else {
			title = tr(en, "导入 zCode 密钥", "Import zCode key")
		}
	default:
		title = tr(en, "同步本机钥匙串", "Sync local Keychain")
	}
	return UIAction{
		ID:          "keychain.importOnce",
		Title:       title,
		SystemImage: "key.viewfinder",
		Style:       style,
		Payload:     map[string]any{"profile": profile},
	}
}

func (e *Engine) vaultHasValidKey(ctx context.Context, profile, vaultKey string) bool {
	if e.host == nil {
		return false
	}
	raw, ok, err := e.host.SecretGet(ctx, vaultKey)
	if err != nil || !ok {
		return false
	}
	trimmed := strings.TrimSpace(raw)
	switch profile {
	case hostKeychainFactoryProfile:
		_, valid := localsubs.DecodeDroidAES256Key(trimmed)
		if valid {
			e.factoryVaultKeyState.Store(vaultKeyStatePresent)
		}
		return valid
	case hostKeychainZCodeProfile:
		_, valid := localsubs.DecodeZCodeAES256Key(trimmed)
		if valid {
			e.zcodeVaultKeyState.Store(vaultKeyStatePresent)
		}
		return valid
	default:
		return trimmed != ""
	}
}

// ensureFactoryVaultKeyOnUserClick is called ONLY inside explicit user-triggered Factory
// `page.action` handlers (e.g. "收录本机账号" / "切换") when using the Host vault provider.
// If the key is already in the vault (or a custom test provider is configured), it returns
// immediately with zero Keychain access; otherwise it runs the one-time Host import flow.
func (e *Engine) ensureFactoryVaultKeyOnUserClick(ctx context.Context) bool {
	e.mu.RLock()
	usingHost := e.usingHostFactoryVault
	e.mu.RUnlock()
	if !usingHost {
		return true
	}
	if e.vaultHasValidKey(ctx, hostKeychainFactoryProfile, hostKeychainFactoryVaultKey) {
		return true
	}
	return e.runHostKeychainImportOnce(ctx, hostKeychainFactoryProfile, false, false)
}

// handleKeychainImportOnce executes an explicit user click (`page.action: "keychain.importOnce"`).
// It enforces capability checks, vault fast-path deduplication, strict allowlisted profiles,
// full bilingual feedback for every host error / result reason, and immediate post-import refresh.
func (e *Engine) handleKeychainImportOnce(ctx context.Context, p actionPayload) {
	profile := strings.TrimSpace(p.Profile)
	if profile == "" {
		profile = strings.TrimSpace(stringField(p.Values, "profile"))
	}
	force := p.Force
	if !force {
		if v, ok := p.Values["force"].(bool); ok {
			force = v
		}
	}
	if profile == "" {
		profile = hostKeychainAllProfile
	}
	if profile == hostKeychainAllProfile {
		e.runHostKeychainImportAll(ctx, force)
		e.pushAfterSyncPageAction()
		return
	}
	if profile != hostKeychainFactoryProfile && profile != hostKeychainZCodeProfile {
		e.setBanner(&statusBanner{
			Title:     "不支持的导入项",
			TitleEn:   "Unsupported import profile",
			Message:   "仅支持导入受基座白名单保护的 Factory 或 zCode 解密密钥。",
			MessageEn: "Only allowlisted Factory or zCode decryption keys can be imported.",
			Tone:      "warning",
		})
		return
	}
	_ = e.runHostKeychainImportOnce(ctx, profile, force, true)
	e.pushAfterSyncPageAction()
}

func (e *Engine) runHostKeychainImportAll(ctx context.Context, force bool) {
	e.mu.RLock()
	st := e.displayStateSummaryLocked()
	opts := e.options
	e.mu.RUnlock()
	hints := e.computeKeychainImportHints(st, opts)

	var targets []string
	if hints.NeedsFactory {
		targets = append(targets, hostKeychainFactoryProfile)
	}
	if hints.NeedsZCode {
		targets = append(targets, hostKeychainZCodeProfile)
	}
	if len(targets) == 0 {
		// Vault already holds all locally detected keys -> zero Keychain calls!
		e.setKeychainImportBanner("success",
			"密钥已在凭据仓", "Keys already in vault",
			"本机已检测到的加密工具密钥均已保存在 AI Bro 加密凭据仓中，无需再次读取钥匙串。",
			"All detected local tool decryption keys are already stored in the AI Bro encrypted vault. No Keychain access needed.",
		)
		return
	}
	if len(targets) == 1 {
		_ = e.runHostKeychainImportOnce(ctx, targets[0], force, true)
		return
	}
	if !e.hasHostCapability("host.keychain.importOnce") {
		e.setKeychainImportBanner("warning",
			"需要升级 AI Bro 基座", "AI Bro update required",
			"当前 AI Bro 基座版本低于 3.2.0，暂不支持受控钥匙串一次导入。请更新 AI Bro 后重试，其他订阅与自定义 API 不受影响。",
			"Your AI Bro host is below v3.2.0 and does not support one-time Keychain import. Update AI Bro to import keys; other subscriptions and APIs continue to work normally.",
		)
		return
	}
	succeeded := 0
	for _, prof := range targets {
		if e.runHostKeychainImportOnce(ctx, prof, force, true) {
			succeeded++
		}
	}
	if succeeded == len(targets) {
		e.setKeychainImportBanner("success",
			"已完成一次导入", "One-time import complete",
			"已由 AI Bro 基座将本机解密密钥转存至加密凭据仓，后续刷新与插件升级均不再弹密码框，正在刷新额度。",
			"AI Bro imported local decryption keys into the encrypted vault. Future refreshes and updates will not prompt for Keychain again; refreshing quotas...",
		)
	}
}

func (e *Engine) runHostKeychainImportOnce(ctx context.Context, profile string, force bool, triggerRefresh bool) bool {
	if e.host == nil {
		e.setKeychainImportBanner("warning",
			"基座连接不可用", "Host unavailable",
			"当前无法连接 AI Bro 基座，请稍后重试。", "Cannot reach the AI Bro host right now. Please try again shortly.",
		)
		return false
	}

	var vaultKey, labelZh, labelEn, accountHint string
	switch profile {
	case hostKeychainFactoryProfile:
		vaultKey = hostKeychainFactoryVaultKey
		labelZh, labelEn = "Factory", "Factory"
	case hostKeychainZCodeProfile:
		vaultKey = hostKeychainZCodeVaultKey
		labelZh, labelEn = "zCode", "zCode"
		if credPath, _ := localsubs.ResolveZCodeOSCredentialsPath(e.getFactoryEnv()); credPath != "" {
			sum := sha256.Sum256([]byte(credPath))
			accountHint = hex.EncodeToString(sum[:])
		}
	default:
		return false
	}

	// 1. Vault fast-path: if the key is already in AI Bro's AES-GCM vault and !force,
	// NEVER invoke host.keychain.importOnce (zero duplicate Keychain touch!).
	if !force && e.vaultHasValidKey(ctx, profile, vaultKey) {
		e.onVaultKeyReady(ctx, profile, triggerRefresh)
		e.setKeychainImportBanner("success",
			"密钥已在凭据仓", "Key already in vault",
			labelZh+" 解密密钥已保存在 AI Bro 加密凭据仓中，无需再次读取钥匙串，正在刷新额度。",
			"The "+labelEn+" decryption key is already stored in the AI Bro encrypted vault. No Keychain access needed; refreshing quota...",
		)
		return true
	}

	// 2. Smooth degradation on older hosts (< v3.2.0) that do not advertise host.keychain.importOnce.
	if !e.hasHostCapability("host.keychain.importOnce") {
		e.setKeychainImportBanner("warning",
			"需要升级 AI Bro 基座", "AI Bro update required",
			"当前 AI Bro 基座版本低于 3.2.0，暂不支持受控钥匙串一次导入。请更新 AI Bro 后重试，其他订阅与自定义 API 不受影响。",
			"Your AI Bro host is below v3.2.0 and does not support one-time Keychain import. Update AI Bro to import this key; other subscriptions and APIs continue to work normally.",
		)
		return false
	}

	// 3. Invoke host-mediated one-time Keychain import strictly inside explicit page.action.
	callCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	res, err := e.host.KeychainImportOnce(callCtx, profile, accountHint, vaultKey, force)
	if err != nil {
		e.handleKeychainImportRPCError(err)
		return false
	}
	if res == nil {
		e.setKeychainImportBanner("warning",
			"导入暂不可用", "Import unavailable",
			"基座未返回有效的导入结果，请稍后重试。",
			"The host returned an empty import result. Please try again shortly.",
		)
		return false
	}

	if res.Imported {
		// Mark ready & clear in-memory caches so immediate reads hit host.secrets.get.
		switch profile {
		case hostKeychainFactoryProfile:
			e.factoryVaultKeyState.Store(vaultKeyStatePresent)
		case hostKeychainZCodeProfile:
			e.zcodeVaultKeyState.Store(vaultKeyStatePresent)
		}
		e.onVaultKeyReady(ctx, profile, triggerRefresh)

		if res.Reason == "alreadyInVault" {
			e.setKeychainImportBanner("success",
				"密钥已在凭据仓", "Key already in vault",
				labelZh+" 解密密钥已保存在 AI Bro 加密凭据仓中，无需再次读取钥匙串，正在刷新额度。",
				"The "+labelEn+" decryption key is already stored in the AI Bro encrypted vault. No Keychain access needed; refreshing quota...",
			)
		} else {
			e.setKeychainImportBanner("success",
				"已完成一次导入", "One-time import complete",
				"已由 AI Bro 基座将 "+labelZh+" 解密密钥转存至加密凭据仓，后续刷新与插件升级均不再弹密码框，正在刷新额度。",
				"AI Bro imported the "+labelEn+" decryption key into the encrypted vault. Future refreshes and plugin updates will not prompt for Keychain again; refreshing quota...",
			)
		}
		return true
	}

	// Non-imported result branches with clear bilingual guidance.
	switch res.Reason {
	case "userCancelled":
		e.setKeychainImportBanner("neutral",
			"已取消导入", "Import cancelled",
			"你取消了本次钥匙串授权，未保存密钥。随时可再次点击按钮导入。",
			"You cancelled the Keychain authorization. No key was saved; you can click import again anytime.",
		)
	case "notFound":
		if profile == hostKeychainFactoryProfile {
			e.setKeychainImportBanner("warning",
				"未找到 Factory 钥匙串密钥", "Factory key not found",
				"macOS 登录钥匙串中未找到 Factory CLI 密钥，请先在终端运行 droid 完成一次登录后再试。",
				"No Factory CLI key was found in your macOS login Keychain. Sign in once with Droid CLI in Terminal, then try again.",
			)
		} else {
			e.setKeychainImportBanner("warning",
				"未找到 zCode 钥匙串密钥", "zCode key not found",
				"macOS 登录钥匙串中未找到 ZCode Credential Encryption 密钥，请先登录 zCode 后再试。",
				"No ZCode Credential Encryption key was found in your macOS login Keychain. Sign in to zCode first, then try again.",
			)
		}
	case "invalidFormat":
		e.setKeychainImportBanner("warning",
			"密钥格式无法识别", "Unrecognized key format",
			"读取到的 "+labelZh+" 密钥格式无法解析，请重新登录对应工具后再试。",
			"The "+labelEn+" Keychain entry format could not be parsed. Sign in to the tool again and retry.",
		)
	default:
		e.setKeychainImportBanner("warning",
			"钥匙串暂不可读", "Keychain unavailable",
			"基座暂时无法读取 "+labelZh+" 钥匙串条目（请确认登录钥匙串已解锁），稍后可重试。",
			"The host could not read the "+labelEn+" Keychain item (make sure your login Keychain is unlocked) and try again.",
		)
	}
	return false
}

func (e *Engine) handleKeychainImportRPCError(err error) {
	var rpcErr *hostrpc.RPCError
	if errors.As(err, &rpcErr) && rpcErr != nil {
		switch rpcErr.Code {
		case -32006:
			e.setKeychainImportBanner("warning",
				"权限复用已关闭", "Permission reuse disabled",
				"你已在 AI Bro「设置 → 权限管理」关闭本插件的钥匙串一次导入权限。如需导入，请重新开启后再试。",
				"Keychain one-time import is turned off for this plugin in AI Bro Settings → Permissions. Re-enable it there and try again.",
			)
			return
		case -32004:
			e.setKeychainImportBanner("warning",
				"需要手动点击导入", "Direct click required",
				"基座仅允许在用户显式点击按钮时执行一次钥匙串导入，请直接点击按钮重试。",
				"AI Bro only allows one-time Keychain import from an explicit button click. Click the import button again to retry.",
			)
			return
		case -32003:
			e.setKeychainImportBanner("warning",
				"缺少导入权限", "Import permission required",
				"当前未获得钥匙串一次导入权限，请在 AI Bro「设置 → 权限管理」检查权限后重试。",
				"Keychain one-time import permission is not granted. Check AI Bro Settings → Permissions and try again.",
			)
			return
		case -32601:
			e.setKeychainImportBanner("warning",
				"需要升级 AI Bro 基座", "AI Bro update required",
				"当前 AI Bro 基座暂不支持受控钥匙串一次导入，请更新至 v3.2.0 或更高版本后重试。",
				"Your AI Bro host does not support one-time Keychain import yet. Update to v3.2.0 or later and try again.",
			)
			return
		}
	}
	e.setKeychainImportBanner("warning",
		"导入暂不可用", "Import unavailable",
		"向基座请求一次导入失败，请稍后重试。",
		"Could not complete one-time Keychain import with the host. Please try again shortly.",
	)
}

func (e *Engine) onVaultKeyReady(ctx context.Context, profile string, triggerRefresh bool) {
	switch profile {
	case hostKeychainFactoryProfile:
		if kp := e.getDroidKeyProvider(); kp != nil {
			kp.Invalidate()
		}
		if !triggerRefresh {
			return
		}
		accounts := e.factoryCopy().Accounts
		if len(accounts) == 0 {
			e.importCurrentLocalFactory(ctx, true)
			accounts = e.factoryCopy().Accounts
		}
		if len(accounts) > 0 {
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
				if bg.Err() == nil {
					e.factoryMu.Lock()
					_ = e.commitFactory(bg, e.factoryCopy())
					e.factoryMu.Unlock()
				}
				e.refreshFactoryLocalActive(true)
				e.pushLiveUpdates()
			})
		}
	case hostKeychainZCodeProfile:
		e.mu.RLock()
		clearHook := e.onZCodeKeyImported
		e.mu.RUnlock()
		if clearHook != nil {
			clearHook()
		}
		if triggerRefresh {
			e.launchBackground(func(bg context.Context) {
				e.RefreshSingleLocalSub(bg, "zcode")
			})
		}
	}
}

func (e *Engine) setKeychainImportBanner(tone, titleZh, titleEn, msgZh, msgEn string) {
	e.setBanner(&statusBanner{
		Title:         titleZh,
		TitleEn:       titleEn,
		Message:       msgZh,
		MessageEn:     msgEn,
		Tone:          tone,
		ShowInPopover: true,
	})
}
