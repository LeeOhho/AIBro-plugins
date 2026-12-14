package service

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"

	"aibro.plugins/ai-subscriptions/internal/hostrpc"
	"aibro.plugins/ai-subscriptions/internal/localsubs"
	"aibro.plugins/ai-subscriptions/internal/store"
)

type keychainTestCall struct {
	Profile     string
	AccountHint string
	VaultKey    string
	Force       bool
}

type keychainTestHost struct {
	*fakeHostClient
	kcMu       sync.Mutex
	kcCalls    []keychainTestCall
	kcHandler  func(profile, accountHint, vaultKey string, force bool) (*hostrpc.KeychainImportResult, error)
	secretGets atomic.Int32
}

func newKeychainTestHost() *keychainTestHost {
	return &keychainTestHost{fakeHostClient: newFakeHost()}
}

func (h *keychainTestHost) SecretGet(ctx context.Context, key string) (string, bool, error) {
	h.secretGets.Add(1)
	return h.fakeHostClient.SecretGet(ctx, key)
}

func (h *keychainTestHost) KeychainImportOnce(_ context.Context, profile, accountHint, vaultKey string, force bool) (*hostrpc.KeychainImportResult, error) {
	h.kcMu.Lock()
	h.kcCalls = append(h.kcCalls, keychainTestCall{
		Profile:     profile,
		AccountHint: accountHint,
		VaultKey:    vaultKey,
		Force:       force,
	})
	handler := h.kcHandler
	h.kcMu.Unlock()
	if handler != nil {
		return handler(profile, accountHint, vaultKey, force)
	}
	return &hostrpc.KeychainImportResult{Imported: false, VaultKey: vaultKey, Reason: "notFound"}, nil
}

func (h *keychainTestHost) importCallCount() int {
	h.kcMu.Lock()
	defer h.kcMu.Unlock()
	return len(h.kcCalls)
}

func (h *keychainTestHost) lastImportCall() keychainTestCall {
	h.kcMu.Lock()
	defer h.kcMu.Unlock()
	return h.kcCalls[len(h.kcCalls)-1]
}

func TestKeychainImportNeverTriggeredInBackgroundOrColdStart(t *testing.T) {
	host := newKeychainTestHost()
	eng := NewEngine(host, nil, nil)
	eng.ApplyHostCapabilities([]string{"ui.instrument", "ui.rings", "host.keychain.importOnce"})

	tmp := t.TempDir()
	// Seed encrypted local Factory & zCode files, but leave AES-GCM vault EMPTY.
	fdir := filepath.Join(tmp, ".factory")
	_ = os.MkdirAll(fdir, 0o700)
	_ = os.WriteFile(filepath.Join(fdir, "auth.v2.loginkeychain"), []byte("opaque-encrypted-blob-1234567890"), 0o600)
	zdir := filepath.Join(tmp, ".zcode", "v2")
	_ = os.MkdirAll(zdir, 0o700)
	_ = os.WriteFile(filepath.Join(zdir, "credentials.json"), []byte(`{"zcodejwttoken":"enc:v2:os:0123456789abcdef01234567:iv.tag.ct"}`), 0o600)

	env := localsubs.Env{HomeDir: tmp, Getenv: func(string) string { return "" }}
	eng.SetFactoryEnv(env)
	zcodeCache := localsubs.NewCachedZCodeKeyProvider(eng.HostVaultZCodeKeyProvider)
	eng.EnableHostVaultKeyImport(zcodeCache.ClearNegativeCache)
	eng.SetLocalScanner(localsubs.NewScanner(localsubs.Env{
		HomeDir:          tmp,
		Getenv:           func(string) string { return "" },
		ZCodeKeyProvider: zcodeCache.Get,
	}, &localsubs.ZCodeProber{}))

	// Cold-start load + silent migration + background refresh + direct vault key reads
	// MUST NEVER call host.keychain.importOnce (which would fail with -32004 on host v3.2.0!).
	ctx := context.Background()
	eng.EnsureLoaded(ctx)
	eng.RefreshLocalSubs(ctx)
	if _, err := eng.HostVaultDroidKeyProvider(); err == nil {
		t.Fatal("expected HostVaultDroidKeyProvider to fail cleanly when vault is empty")
	}
	if _, err := eng.HostVaultZCodeKeyProvider(filepath.Join(zdir, "credentials.json")); err == nil {
		t.Fatal("expected HostVaultZCodeKeyProvider to fail cleanly when vault is empty")
	}
	if got := host.importCallCount(); got != 0 {
		t.Fatalf("background/cold-start refresh MUST NEVER invoke host.keychain.importOnce, got %d calls", got)
	}
	if host.secretGets.Load() == 0 {
		t.Fatal("expected vault providers to consult host.secrets.get")
	}

	// Main Page and 380pt Popover MUST NEVER display Keychain import buttons ("no quota = not shown",
	// zero clutter in Popover bottom bar, zero `...` overflow menu).
	pageRaw, _ := json.Marshal(eng.RenderPage())
	if strings.Contains(string(pageRaw), "keychain.importOnce") || strings.Contains(string(pageRaw), "Factory 密钥") || strings.Contains(string(pageRaw), "zCode 密钥") {
		t.Fatalf("main page must not render Keychain import buttons: %s", pageRaw)
	}
	popRaw, _ := json.Marshal(eng.RenderPopover())
	if strings.Contains(string(popRaw), "keychain.importOnce") || strings.Contains(string(popRaw), "Factory 密钥") || strings.Contains(string(popRaw), "zCode 密钥") {
		t.Fatalf("380pt popover must not render Keychain import buttons: %s", popRaw)
	}
	eng.Stop()
}

func TestHostV321ManagedInSettingsZeroButtonsAndVaultUpdatedNotification(t *testing.T) {
	ctx := context.Background()
	host := newKeychainTestHost()
	eng := NewEngine(host, nil, nil)
	eng.ApplyHostCapabilities([]string{
		"ui.instrument", "ui.rings",
		"host.keychain.importOnce",
		"host.keychain.managedInSettings",
	})

	tmp := t.TempDir()
	fdir := filepath.Join(tmp, ".factory")
	_ = os.MkdirAll(fdir, 0o700)
	_ = os.WriteFile(filepath.Join(fdir, "auth.v2.loginkeychain"), []byte("opaque-encrypted-blob-1234567890"), 0o600)
	zdir := filepath.Join(tmp, ".zcode", "v2")
	_ = os.MkdirAll(zdir, 0o700)
	zCredPath := filepath.Join(zdir, "credentials.json")
	_ = os.WriteFile(zCredPath, []byte(`{"zcodejwttoken":"enc:v2:os:0123456789abcdef01234567:iv.tag.ct"}`), 0o600)

	var zcodeCleared atomic.Int32
	eng.SetFactoryEnv(localsubs.Env{HomeDir: tmp, Getenv: func(string) string { return "" }})
	eng.EnableHostVaultKeyImport(func() { zcodeCleared.Add(1) })
	eng.SetLocalKeychainProbe(func() (bool, bool) { return true, true })
	eng.loadedFlag.Store(true)
	eng.options = Options{EnableCodex: true, EnableLocalAutoDetect: true}
	eng.state.Codex = store.CodexSnapshot{Status: "available", PlanType: "pro", SevenDayPercent: rawFloatPtr(83)}
	eng.state.Factory = store.FactoryState{
		SchemaVersion: 2,
		Selected:      "fa-kc",
		Accounts: []store.FactoryAccount{{
			ID: "fa-kc", Label: "user@example.com", Status: "keychain_unavailable",
		}},
	}

	// 1. On Host v3.2.1+ (`host.keychain.managedInSettings`), ZERO Keychain import buttons appear
	// across Main Page, 380pt Popover, Manage Subscriptions, and Factory Detail!
	for _, surface := range []struct {
		name string
		doc  any
	}{
		{"main", eng.RenderPage()},
		{"popover", eng.RenderPopover()},
		{"manage", eng.HandleAction(ctx, "view.directory", nil)},
		{"factory-detail", eng.HandleAction(ctx, "edit.open", mustJSON(t, map[string]any{"focusKind": "local", "localId": store.FactoryLocalID}))},
	} {
		raw, _ := json.Marshal(surface.doc)
		if strings.Contains(string(raw), "keychain.importOnce") || strings.Contains(string(raw), "Factory 密钥") || strings.Contains(string(raw), "zCode 密钥") {
			t.Fatalf("v3.2.1 managedInSettings surface %q must render ZERO keychain import buttons: %s", surface.name, raw)
		}
	}
	// Factory detail callout still explains where to re-authorize in Host Settings -> Permissions.
	if raw, _ := json.Marshal(eng.RenderPage()); !strings.Contains(string(raw), "设置 → 权限管理") {
		t.Fatalf("expected Factory keychain_unavailable callout to reference Host Settings -> Permissions: %s", raw)
	}

	// 2. Host populates vault and pushes `plugin.vaultUpdated` -> plugin clears negative caches,
	// updates vault flags, reads keys purely from host.secrets.get, and NEVER calls KeychainImportOnce.
	testKey32 := sha256.Sum256([]byte("host-v321-synced-vault-key"))
	testKeyB64 := base64.StdEncoding.EncodeToString(testKey32[:])
	host.mu.Lock()
	host.secrets[hostKeychainFactoryVaultKey] = testKeyB64
	host.secrets[hostKeychainZCodeVaultKey] = testKeyB64
	host.mu.Unlock()

	eng.HandleVaultUpdated(ctx,
		[]string{hostKeychainFactoryVaultKey, hostKeychainZCodeVaultKey},
		[]string{hostKeychainFactoryProfile, hostKeychainZCodeProfile},
	)
	eng.Stop()

	if host.importCallCount() != 0 {
		t.Fatalf("plugin.vaultUpdated handling must NEVER call host.keychain.importOnce, got %d calls", host.importCallCount())
	}
	if zcodeCleared.Load() == 0 {
		t.Fatal("expected plugin.vaultUpdated to clear zCode negative cache")
	}
	if fk, err := eng.HostVaultDroidKeyProvider(); err != nil || len(fk) != 32 {
		t.Fatalf("expected Factory vault key readable after plugin.vaultUpdated, got len=%d err=%v", len(fk), err)
	}
	if zk, err := eng.HostVaultZCodeKeyProvider(zCredPath); err != nil || len(zk) != 32 {
		t.Fatalf("expected zCode vault key readable after plugin.vaultUpdated, got len=%d err=%v", len(zk), err)
	}
}

func TestKeychainImportOnceAllBranchesBilingualAndNoDuplicateRead(t *testing.T) {
	ctx := context.Background()
	tmp := t.TempDir()
	zdir := filepath.Join(tmp, ".zcode", "v2")
	_ = os.MkdirAll(zdir, 0o700)
	zCredPath := filepath.Join(zdir, "credentials.json")
	_ = os.WriteFile(zCredPath, []byte(`{"zcodejwttoken":"enc:v2:os:0123456789abcdef01234567:iv.tag.ct"}`), 0o600)
	expectedZHintSum := sha256.Sum256([]byte(zCredPath))
	expectedZHint := hex.EncodeToString(expectedZHintSum[:])

	testKey32 := sha256.Sum256([]byte("imported-vault-key-32bytes"))
	testKeyB64 := base64.StdEncoding.EncodeToString(testKey32[:])

	setupEngine := func(caps []string) (*Engine, *keychainTestHost) {
		host := newKeychainTestHost()
		eng := NewEngine(host, nil, nil)
		eng.loadedFlag.Store(true)
		eng.ApplyHostCapabilities(caps)
		eng.options = Options{EnableCodex: true, EnableLocalAutoDetect: true}
		eng.SetFactoryEnv(localsubs.Env{HomeDir: tmp, Getenv: func(string) string { return "" }})
		eng.EnableHostVaultKeyImport(nil)
		eng.SetLocalKeychainProbe(func() (bool, bool) { return true, true })
		eng.state.Codex = store.CodexSnapshot{Status: "available", PlanType: "pro", SevenDayPercent: rawFloatPtr(78)}
		return eng, host
	}

	// 1. Older host (< 3.2.0 without host.keychain.importOnce capability) degrades smoothly without RPC call.
	t.Run("old host below 3.2.0 degrades smoothly ZH and EN", func(t *testing.T) {
		eng, host := setupEngine([]string{"ui.instrument", "ui.rings"})
		defer eng.Stop()

		docZh := eng.HandleAction(ctx, "keychain.importOnce", mustJSON(t, map[string]any{"profile": hostKeychainFactoryProfile}))
		if host.importCallCount() != 0 {
			t.Fatalf("must not invoke host.keychain.importOnce when host capability is absent, got %d calls", host.importCallCount())
		}
		rawZh, _ := json.Marshal(docZh)
		if !strings.Contains(string(rawZh), "需要升级 AI Bro 基座") || !strings.Contains(string(rawZh), "3.2.0") {
			t.Fatalf("expected Chinese old-host degradation notice, got %s", rawZh)
		}

		eng.SetLocale("en")
		rawEn, _ := json.Marshal(eng.RenderPage())
		if !strings.Contains(string(rawEn), "AI Bro update required") || !strings.Contains(string(rawEn), "v3.2.0") {
			t.Fatalf("expected English old-host degradation notice, got %s", rawEn)
		}
		popEn, _ := json.Marshal(eng.RenderPopover())
		if !strings.Contains(string(popEn), "AI Bro update required") {
			t.Fatalf("expected popover to display degradation banner too, got %s", popEn)
		}
	})

	// 2. RPC error branches: -32006 (user disabled reuse in Settings -> Permissions) and -32004 (outside user window).
	t.Run("RPC errors -32006 and -32004 bilingual", func(t *testing.T) {
		eng, host := setupEngine([]string{"ui.instrument", "ui.rings", "host.keychain.importOnce"})
		defer eng.Stop()

		host.kcHandler = func(_, _, _ string, _ bool) (*hostrpc.KeychainImportResult, error) {
			return nil, &hostrpc.RPCError{Code: -32006, Message: "permission reuse disabled by user"}
		}
		doc := eng.HandleAction(ctx, "keychain.importOnce", mustJSON(t, map[string]any{"profile": hostKeychainFactoryProfile}))
		rawZh, _ := json.Marshal(doc)
		if !strings.Contains(string(rawZh), "权限复用已关闭") || !strings.Contains(string(rawZh), "设置 → 权限管理") {
			t.Fatalf("expected -32006 Chinese Settings->Permissions guidance, got %s", rawZh)
		}
		eng.SetLocale("en")
		rawEn, _ := json.Marshal(eng.RenderPage())
		if !strings.Contains(string(rawEn), "Permission reuse disabled") || !strings.Contains(string(rawEn), "Settings → Permissions") {
			t.Fatalf("expected -32006 English Settings->Permissions guidance, got %s", rawEn)
		}

		eng.SetLocale("zh-Hans")
		host.kcHandler = func(_, _, _ string, _ bool) (*hostrpc.KeychainImportResult, error) {
			return nil, &hostrpc.RPCError{Code: -32004, Message: "requires explicit user interaction window"}
		}
		doc32004 := eng.HandleAction(ctx, "keychain.importOnce", mustJSON(t, map[string]any{"profile": hostKeychainZCodeProfile}))
		raw32004, _ := json.Marshal(doc32004)
		if !strings.Contains(string(raw32004), "需要手动点击导入") {
			t.Fatalf("expected -32004 Chinese guidance, got %s", raw32004)
		}
		eng.SetLocale("en")
		raw32004En, _ := json.Marshal(eng.RenderPage())
		if !strings.Contains(string(raw32004En), "Direct click required") {
			t.Fatalf("expected -32004 English guidance, got %s", raw32004En)
		}
	})

	// 3. Non-imported result branches: userCancelled and notFound (Factory + zCode).
	t.Run("userCancelled and notFound bilingual", func(t *testing.T) {
		eng, host := setupEngine([]string{"ui.instrument", "ui.rings", "host.keychain.importOnce"})
		defer eng.Stop()

		host.kcHandler = func(_, _, vaultKey string, _ bool) (*hostrpc.KeychainImportResult, error) {
			return &hostrpc.KeychainImportResult{Imported: false, VaultKey: vaultKey, Reason: "userCancelled"}, nil
		}
		docCancel := eng.HandleAction(ctx, "keychain.importOnce", mustJSON(t, map[string]any{"profile": hostKeychainFactoryProfile}))
		if raw, _ := json.Marshal(docCancel); !strings.Contains(string(raw), "已取消导入") {
			t.Fatalf("expected userCancelled Chinese banner, got %s", raw)
		}
		eng.SetLocale("en")
		if raw, _ := json.Marshal(eng.RenderPage()); !strings.Contains(string(raw), "Import cancelled") {
			t.Fatalf("expected userCancelled English banner, got %s", raw)
		}

		eng.SetLocale("zh-Hans")
		host.kcHandler = func(_, _, vaultKey string, _ bool) (*hostrpc.KeychainImportResult, error) {
			return &hostrpc.KeychainImportResult{Imported: false, VaultKey: vaultKey, Reason: "notFound"}, nil
		}
		docNF := eng.HandleAction(ctx, "keychain.importOnce", mustJSON(t, map[string]any{"profile": hostKeychainZCodeProfile}))
		if raw, _ := json.Marshal(docNF); !strings.Contains(string(raw), "未找到 zCode 钥匙串密钥") {
			t.Fatalf("expected zCode notFound Chinese banner, got %s", raw)
		}
		eng.SetLocale("en")
		if raw, _ := json.Marshal(eng.RenderPage()); !strings.Contains(string(raw), "zCode key not found") {
			t.Fatalf("expected zCode notFound English banner, got %s", raw)
		}
	})

	// 4. Successful import -> stores into vault, clears prompt, and duplicate import does NOT touch Keychain twice!
	t.Run("imported once then permanently reads vault without second Keychain call", func(t *testing.T) {
		eng, host := setupEngine([]string{"ui.instrument", "ui.rings", "host.keychain.importOnce"})
		defer eng.Stop()

		var clearedZCode atomic.Int32
		eng.SetZCodeKeyImportedHook(func() { clearedZCode.Add(1) })

		host.kcHandler = func(profile, accountHint, vaultKey string, force bool) (*hostrpc.KeychainImportResult, error) {
			host.mu.Lock()
			host.secrets[vaultKey] = testKeyB64
			host.mu.Unlock()
			return &hostrpc.KeychainImportResult{Imported: true, VaultKey: vaultKey, Reason: "imported"}, nil
		}

		// First explicit click imports zCode with exact 64-char sha256(absCredPath) accountHint.
		doc1 := eng.HandleAction(ctx, "keychain.importOnce", mustJSON(t, map[string]any{"profile": hostKeychainZCodeProfile}))
		if host.importCallCount() != 1 {
			t.Fatalf("expected exactly 1 host.keychain.importOnce call, got %d", host.importCallCount())
		}
		call := host.lastImportCall()
		if call.Profile != hostKeychainZCodeProfile || call.AccountHint != expectedZHint || call.VaultKey != hostKeychainZCodeVaultKey {
			t.Fatalf("unexpected zCode importOnce args: %+v (want hint=%s)", call, expectedZHint)
		}
		if clearedZCode.Load() != 1 {
			t.Fatalf("expected zCode negative cache hook cleared once, got %d", clearedZCode.Load())
		}
		if raw, _ := json.Marshal(doc1); !strings.Contains(string(raw), "已完成一次导入") {
			t.Fatalf("expected Chinese imported banner, got %s", raw)
		}
		// zCode import button must now be GONE from Page and Popover!
		if raw, _ := json.Marshal(eng.RenderPage()); strings.Contains(string(raw), "导入 zCode 密钥") {
			t.Fatalf("expected zCode import guidance removed after import: %s", raw)
		}

		// Subsequent vault read succeeds via host.secrets.get with ZERO further Keychain calls!
		key, err := eng.HostVaultZCodeKeyProvider(zCredPath)
		if err != nil || len(key) != 32 {
			t.Fatalf("expected HostVaultZCodeKeyProvider to read 32-byte key from vault, got len=%d err=%v", len(key), err)
		}

		// Second click on keychain.importOnce hits vault fast-path -> ZERO second KeychainImportOnce RPC call!
		doc2 := eng.HandleAction(ctx, "keychain.importOnce", mustJSON(t, map[string]any{"profile": hostKeychainZCodeProfile}))
		if host.importCallCount() != 1 {
			t.Fatalf("duplicate import MUST NOT invoke host.keychain.importOnce a second time, got %d calls", host.importCallCount())
		}
		if raw, _ := json.Marshal(doc2); !strings.Contains(string(raw), "密钥已在凭据仓") {
			t.Fatalf("expected alreadyInVault Chinese banner on duplicate click, got %s", raw)
		}
		eng.SetLocale("en")
		if raw, _ := json.Marshal(eng.RenderPage()); !strings.Contains(string(raw), "Key already in vault") {
			t.Fatalf("expected alreadyInVault English banner, got %s", raw)
		}
	})

	// 5. Host-returned alreadyInVault branch (e.g. key already exists on host side when force=false).
	t.Run("host returned alreadyInVault branch bilingual", func(t *testing.T) {
		eng, host := setupEngine([]string{"ui.instrument", "ui.rings", "host.keychain.importOnce"})
		defer eng.Stop()

		host.kcHandler = func(_, _, vaultKey string, _ bool) (*hostrpc.KeychainImportResult, error) {
			return &hostrpc.KeychainImportResult{Imported: true, VaultKey: vaultKey, Reason: "alreadyInVault"}, nil
		}
		doc := eng.HandleAction(ctx, "keychain.importOnce", mustJSON(t, map[string]any{"profile": hostKeychainFactoryProfile}))
		if raw, _ := json.Marshal(doc); !strings.Contains(string(raw), "密钥已在凭据仓") {
			t.Fatalf("expected Chinese alreadyInVault banner, got %s", raw)
		}
		eng.SetLocale("en")
		if raw, _ := json.Marshal(eng.RenderPage()); !strings.Contains(string(raw), "Key already in vault") {
			t.Fatalf("expected English alreadyInVault banner, got %s", raw)
		}
	})

	// 6. On v3.2.0-only hosts (without managedInSettings), Manage Subscriptions exposes ONE unified
	// "同步本机钥匙串" action (never split per tool), and Factory detail exposes 1-click fallback.
	t.Run("v3.2.0-only fallback uses single unified button in Manage and Factory detail", func(t *testing.T) {
		eng, host := setupEngine([]string{"ui.instrument", "ui.rings", "host.keychain.importOnce"})
		defer eng.Stop()
		eng.state.Factory = store.FactoryState{
			SchemaVersion: 2,
			Selected:      "fa-kc",
			Accounts: []store.FactoryAccount{{
				ID: "fa-kc", Label: "user@example.com", Status: "keychain_unavailable",
			}},
		}
		dirDoc := eng.HandleAction(ctx, "view.directory", nil)
		rawDir, _ := json.Marshal(dirDoc)
		if !strings.Contains(string(rawDir), "同步本机钥匙串") || strings.Contains(string(rawDir), "Factory 密钥") || strings.Contains(string(rawDir), "zCode 密钥") {
			t.Fatalf("expected single unified sync button (never split per tool) on v3.2.0 Manage directory: %s", rawDir)
		}

		// Clicking profile="all" imports both missing local profiles in one click.
		host.kcHandler = func(_, _, vaultKey string, _ bool) (*hostrpc.KeychainImportResult, error) {
			host.mu.Lock()
			host.secrets[vaultKey] = testKeyB64
			host.mu.Unlock()
			return &hostrpc.KeychainImportResult{Imported: true, VaultKey: vaultKey, Reason: "imported"}, nil
		}
		allDoc := eng.HandleAction(ctx, "keychain.importOnce", mustJSON(t, map[string]any{"profile": "all"}))
		if host.importCallCount() != 2 {
			t.Fatalf("expected profile='all' to import both missing profiles once, got %d calls", host.importCallCount())
		}
		if raw, _ := json.Marshal(allDoc); !strings.Contains(string(raw), "已完成一次导入") {
			t.Fatalf("expected combined success banner after profile='all', got %s", raw)
		}

		// Re-clicking profile="all" hits vault fast-path with ZERO extra Keychain calls!
		_ = eng.HandleAction(ctx, "keychain.importOnce", mustJSON(t, map[string]any{"profile": "all"}))
		if host.importCallCount() != 2 {
			t.Fatalf("second profile='all' click must NOT call KeychainImportOnce again, got %d calls", host.importCallCount())
		}

		// Factory detail fallback on v3.2.0 still works cleanly when vault is empty.
		eng2, _ := setupEngine([]string{"ui.instrument", "ui.rings", "host.keychain.importOnce"})
		defer eng2.Stop()
		eng2.state.Factory = store.FactoryState{
			SchemaVersion: 2,
			Selected:      "fa-kc",
			Accounts: []store.FactoryAccount{{
				ID: "fa-kc", Label: "user@example.com", Status: "keychain_unavailable",
			}},
		}
		doc := eng2.HandleAction(ctx, "edit.open", mustJSON(t, map[string]any{"focusKind": "local", "localId": store.FactoryLocalID}))
		raw, _ := json.Marshal(doc)
		if !strings.Contains(string(raw), `"id":"keychain.importOnce"`) || !strings.Contains(string(raw), "导入 Factory 密钥") {
			t.Fatalf("expected v3.2.0 Factory detail fallback to expose keychain.importOnce action, got %s", raw)
		}
	})
}
