package localsubs

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
)

const (
	droidAuthFileName      = "auth.v2.loginkeychain"
	droidRefreshLockName   = "auth.v2.refresh.lock"
	droidWriteLockName     = "auth.v2.write.lock"
	droidAuthPendingMarker = "auth.v2.pending"
	minAuthBlobBytes       = 16
	maxAuthBlobBytes       = 512 << 10 // 512 KiB sanity ceiling for encrypted auth blob
)

var (
	// ErrFactoryAuthBusy indicates Droid is currently holding a refresh/write lock or pending state.
	ErrFactoryAuthBusy = errors.New("factory auth credentials are busy")
	// ErrFactoryAuthMissing indicates no local auth.v2.loginkeychain file exists.
	ErrFactoryAuthMissing = errors.New("factory local auth file not found")
	// ErrFactoryAuthInvalid indicates a corrupted or empty auth snapshot blob.
	ErrFactoryAuthInvalid = errors.New("factory auth snapshot is invalid")
)

type droidLockMetadata struct {
	Token     string `json:"token"`
	PID       int    `json:"pid"`
	Claimable bool   `json:"claimable"`
}

type droidDirLock struct {
	lockDir     string
	fingerprint string
	released    bool
}

type droidLockPair struct {
	refresh *droidDirLock
	write   *droidDirLock
}

// Release releases locks strictly in reverse order (write -> refresh), removing
// claim.<fingerprint> first before owner.json and the empty lock directory.
func (p *droidLockPair) Release() {
	if p == nil {
		return
	}
	if p.write != nil {
		p.write.Release()
	}
	if p.refresh != nil {
		p.refresh.Release()
	}
}

func (l *droidDirLock) Release() {
	if l == nil || l.released {
		return
	}
	l.released = true
	claimPath := filepath.Join(l.lockDir, "claim."+l.fingerprint)
	if err := os.Remove(claimPath); err != nil {
		// Per Droid 1.23.0 lock protocol: only remove owner.json and directory if claim deletion succeeded.
		return
	}
	_ = os.Remove(filepath.Join(l.lockDir, "owner.json"))
	_ = os.Remove(l.lockDir)
}

func newRandomUUIDv4() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	b[6] = (b[6] & 0x0f) | 0x40
	b[8] = (b[8] & 0x3f) | 0x80
	return fmt.Sprintf("%08x-%04x-%04x-%04x-%012x", b[0:4], b[4:6], b[6:8], b[8:10], b[10:16]), nil
}

func lockTokenFingerprint(token string) string {
	sum := sha256.Sum256([]byte(token))
	return hex.EncodeToString(sum[:])[:32]
}

// hasDroidConflictMarkers checks for Droid's reclaim / pending markers inside factoryRoot.
func hasDroidConflictMarkers(factoryRoot string) bool {
	if _, err := os.Lstat(filepath.Join(factoryRoot, droidAuthPendingMarker)); err == nil {
		return true
	}
	entries, err := os.ReadDir(factoryRoot)
	if err != nil {
		return false
	}
	for _, entry := range entries {
		name := entry.Name()
		if strings.Contains(name, ".lock.reclaim") || name == droidAuthPendingMarker {
			return true
		}
	}
	return false
}

func acquireDroidDirLock(factoryRoot, lockName string) (*droidDirLock, error) {
	finalDir := filepath.Join(factoryRoot, lockName)
	if _, err := os.Lstat(finalDir); err == nil {
		return nil, ErrFactoryAuthBusy
	}
	if hasDroidConflictMarkers(factoryRoot) {
		return nil, ErrFactoryAuthBusy
	}

	token, err := newRandomUUIDv4()
	if err != nil {
		return nil, err
	}
	fp := lockTokenFingerprint(token)
	pendingDir := filepath.Join(factoryRoot, lockName+"."+fp+".pending")
	if err := os.Mkdir(pendingDir, 0o700); err != nil {
		if errors.Is(err, os.ErrExist) {
			return nil, ErrFactoryAuthBusy
		}
		return nil, err
	}
	cleanupPending := true
	defer func() {
		if cleanupPending {
			_ = os.RemoveAll(pendingDir)
		}
	}()

	metaBytes, err := json.Marshal(droidLockMetadata{
		Token:     token,
		PID:       os.Getpid(),
		Claimable: true,
	})
	if err != nil {
		return nil, err
	}
	if err := os.WriteFile(filepath.Join(pendingDir, "owner.json"), metaBytes, 0o600); err != nil {
		return nil, err
	}
	if err := os.WriteFile(filepath.Join(pendingDir, "claim."+fp), metaBytes, 0o600); err != nil {
		return nil, err
	}

	if err := renameExcl(pendingDir, finalDir); err != nil {
		if errors.Is(err, syscall.EEXIST) || errors.Is(err, os.ErrExist) || errors.Is(err, syscall.ENOTEMPTY) {
			return nil, ErrFactoryAuthBusy
		}
		return nil, err
	}
	cleanupPending = false
	return &droidDirLock{lockDir: finalDir, fingerprint: fp}, nil
}

// AcquireDroidLocks acquires Droid 1.23.0's credential locks in strict order:
// auth.v2.refresh.lock -> auth.v2.write.lock.
func AcquireDroidLocks(factoryRoot string) (*droidLockPair, error) {
	if strings.TrimSpace(factoryRoot) == "" {
		return nil, errors.New("empty factory root")
	}
	if hasDroidConflictMarkers(factoryRoot) {
		return nil, ErrFactoryAuthBusy
	}
	refreshLock, err := acquireDroidDirLock(factoryRoot, droidRefreshLockName)
	if err != nil {
		return nil, err
	}
	writeLock, err := acquireDroidDirLock(factoryRoot, droidWriteLockName)
	if err != nil {
		refreshLock.Release()
		return nil, err
	}
	if hasDroidConflictMarkers(factoryRoot) {
		writeLock.Release()
		refreshLock.Release()
		return nil, ErrFactoryAuthBusy
	}
	return &droidLockPair{refresh: refreshLock, write: writeLock}, nil
}

// HashAuthBlob returns the lowercase hex SHA-256 fingerprint of an opaque encrypted auth blob.
func HashAuthBlob(blob []byte) string {
	if len(blob) == 0 {
		return ""
	}
	sum := sha256.Sum256(blob)
	return hex.EncodeToString(sum[:])
}

func validateEncryptedAuthBlob(blob []byte) error {
	if len(blob) < minAuthBlobBytes || len(blob) > maxAuthBlobBytes {
		return ErrFactoryAuthInvalid
	}
	return nil
}

func readAuthFileBytes(path string) ([]byte, error) {
	f, err := os.Open(path)
	if err != nil {
		if errors.Is(err, os.ErrNotExist) {
			return nil, ErrFactoryAuthMissing
		}
		return nil, err
	}
	defer f.Close()
	info, err := f.Stat()
	if err != nil {
		return nil, err
	}
	if info.IsDir() || info.Size() < minAuthBlobBytes || info.Size() > maxAuthBlobBytes {
		return nil, ErrFactoryAuthInvalid
	}
	data, err := io.ReadAll(io.LimitReader(f, maxAuthBlobBytes+1))
	if err != nil {
		return nil, err
	}
	if err := validateEncryptedAuthBlob(data); err != nil {
		return nil, err
	}
	return data, nil
}

// HashLocalDroidAuthFile returns the opaque SHA-256 fingerprint of ~/.factory/auth.v2.loginkeychain
// without ever decrypting it or touching macOS Keychain.
func HashLocalDroidAuthFile(env Env) string {
	factoryRoot := resolveFactoryRoot(env)
	if factoryRoot == "" {
		return ""
	}
	data, err := readAuthFileBytes(filepath.Join(factoryRoot, droidAuthFileName))
	if err != nil {
		return ""
	}
	return HashAuthBlob(data)
}

// ReadDroidAuthSnapshotNoLock performs a strictly read-only atomic read of
// ~/.factory/auth.v2.loginkeychain without acquiring Droid's write/refresh locks.
// Safe for routine quota polling on APFS/POSIX because Droid replaces the file via atomic rename.
func ReadDroidAuthSnapshotNoLock(env Env) ([]byte, string, error) {
	factoryRoot := resolveFactoryRoot(env)
	if factoryRoot == "" {
		return nil, "", ErrFactoryAuthMissing
	}
	blob, err := readAuthFileBytes(filepath.Join(factoryRoot, droidAuthFileName))
	if err != nil {
		return nil, "", err
	}
	return blob, HashAuthBlob(blob), nil
}

// CaptureDroidAuthSnapshot reads the opaque encrypted ~/.factory/auth.v2.loginkeychain file
// under Droid's refresh -> write locks without decrypting or touching Keychain.
func CaptureDroidAuthSnapshot(env Env) ([]byte, string, error) {
	factoryRoot := resolveFactoryRoot(env)
	if factoryRoot == "" {
		return nil, "", ErrFactoryAuthMissing
	}
	if _, err := os.Stat(factoryRoot); err != nil {
		return nil, "", ErrFactoryAuthMissing
	}
	locks, err := AcquireDroidLocks(factoryRoot)
	if err != nil {
		return nil, "", err
	}
	defer locks.Release()

	blob, err := readAuthFileBytes(filepath.Join(factoryRoot, droidAuthFileName))
	if err != nil {
		return nil, "", err
	}
	return blob, HashAuthBlob(blob), nil
}

// SwapDroidAuthSnapshot atomically replaces ~/.factory/auth.v2.loginkeychain with targetBlob
// under Droid 1.23.0's refresh -> write locks. If beforeSwap is provided, it receives the
// current live encrypted blob (or nil if absent) while both locks are held; if beforeSwap
// returns an error, the swap is aborted without touching ~/.factory/auth.v2.loginkeychain.
//
// Per Droid 1.23.0 design, ~/.factory/cache/feature-flags.json is intentionally left untouched;
// newly launched Droid processes verify (userId, orgId, origin) and refresh caches automatically.
func SwapDroidAuthSnapshot(env Env, targetBlob []byte, beforeSwap func(prevBlob []byte) error) (string, error) {
	if err := validateEncryptedAuthBlob(targetBlob); err != nil {
		return "", err
	}
	factoryRoot := resolveFactoryRoot(env)
	if factoryRoot == "" {
		return "", errors.New("cannot resolve factory directory")
	}
	if err := os.MkdirAll(factoryRoot, 0o700); err != nil {
		return "", err
	}
	locks, err := AcquireDroidLocks(factoryRoot)
	if err != nil {
		return "", err
	}
	defer locks.Release()

	authPath := filepath.Join(factoryRoot, droidAuthFileName)
	var prevBlob []byte
	if existing, err := readAuthFileBytes(authPath); err == nil {
		prevBlob = existing
	}

	if beforeSwap != nil {
		if err := beforeSwap(prevBlob); err != nil {
			return "", err
		}
	}

	// Atomic write: unique temp file (0600) in same directory -> fsync -> rename over auth.v2.loginkeychain.
	if err := atomicWriteAuthFile(factoryRoot, authPath, targetBlob); err != nil {
		return "", err
	}
	return HashAuthBlob(targetBlob), nil
}

// DroidLoginSession manages a temporary isolated FACTORY_HOME_OVERRIDE directory for
// capturing an account's encrypted auth.v2.loginkeychain via official Droid browser login.
type DroidLoginSession struct {
	RootDir       string
	DoneMarker    string
	MissingMarker string
	ScriptPath    string
	StartedAt     time.Time
}

func shellSingleQuote(s string) string {
	return "'" + strings.ReplaceAll(s, "'", `'\''`) + "'"
}

// LaunchIsolatedDroidLogin creates an isolated staging directory, writes a Terminal launcher
// script setting FACTORY_HOME_OVERRIDE, and opens macOS Terminal.app without requiring
// Automation/AppleScript TCC permissions.
func LaunchIsolatedDroidLogin(accountLabel string, en bool) (*DroidLoginSession, error) {
	rootDir, err := os.MkdirTemp("", "aibro-droid-login-*")
	if err != nil {
		return nil, err
	}
	if err := os.Chmod(rootDir, 0o700); err != nil {
		_ = os.RemoveAll(rootDir)
		return nil, err
	}
	doneMarker := filepath.Join(rootDir, ".login-done")
	missingMarker := filepath.Join(rootDir, ".droid-missing")
	scriptPath := filepath.Join(rootDir, "droid-login.command")

	banner := "AI 订阅 · 添加 Factory 账号：请在终端完成 Droid 登录（支持在本机或手机/其他设备浏览器确认设备码），登录完成后在 Droid 内输入 /quit 退出，将自动收录该账号与额度。"
	missingMsg := "未找到 droid CLI，请先安装 Factory Droid CLI 后重试。"
	doneMsg := "已完成，可关闭此终端窗口。"
	if accountLabel != "" {
		banner = fmt.Sprintf("AI 订阅 · 登录 Factory 账号「%s」：请在终端完成 Droid 登录（支持在本机或手机/其他设备浏览器确认设备码），完成后输入 /quit 退出，将自动收录加密登录快照。", accountLabel)
	}
	if en {
		banner = "AI Subscriptions · Add Factory account: complete Droid login (confirm device code on this or another device's browser), then type /quit in Droid to save the account."
		if accountLabel != "" {
			banner = fmt.Sprintf("AI Subscriptions · Sign into Factory account '%s': complete Droid login, then type /quit in Droid to update its encrypted login snapshot.", accountLabel)
		}
		missingMsg = "droid CLI was not found. Install Factory Droid CLI and try again."
		doneMsg = "Done. You may close this Terminal window."
	}
	script := strings.Join([]string{
		"#!/bin/zsh",
		"trap 'touch " + shellSingleQuote(doneMarker) + "' EXIT",
		"clear",
		"echo " + shellSingleQuote(banner),
		"echo ''",
		"unset FACTORY_API_KEY",
		"export FACTORY_HOME_OVERRIDE=" + shellSingleQuote(rootDir),
		`DROID_BIN="$(command -v droid 2>/dev/null || true)"`,
		`if [[ -z "$DROID_BIN" && -x "$HOME/.local/bin/droid" ]]; then DROID_BIN="$HOME/.local/bin/droid"; fi`,
		`if [[ -z "$DROID_BIN" && -x "/opt/homebrew/bin/droid" ]]; then DROID_BIN="/opt/homebrew/bin/droid"; fi`,
		`if [[ -z "$DROID_BIN" && -x "/usr/local/bin/droid" ]]; then DROID_BIN="/usr/local/bin/droid"; fi`,
		`if [[ -z "$DROID_BIN" ]]; then`,
		"  touch " + shellSingleQuote(missingMarker),
		"  echo " + shellSingleQuote(missingMsg),
		`else`,
		`  "$DROID_BIN"`,
		`fi`,
		"echo ''",
		"echo " + shellSingleQuote(doneMsg),
	}, "\n") + "\n"

	if err := os.WriteFile(scriptPath, []byte(script), 0o700); err != nil {
		_ = os.RemoveAll(rootDir)
		return nil, err
	}
	if err := exec.Command("open", "-a", "Terminal", scriptPath).Run(); err != nil {
		_ = os.RemoveAll(rootDir)
		return nil, err
	}
	return &DroidLoginSession{
		RootDir:       rootDir,
		DoneMarker:    doneMarker,
		MissingMarker: missingMarker,
		ScriptPath:    scriptPath,
		StartedAt:     time.Now(),
	}, nil
}

// Cleanup removes the temporary staging directory and all transient login files.
func (s *DroidLoginSession) Cleanup() {
	if s == nil || s.RootDir == "" {
		return
	}
	_ = os.RemoveAll(s.RootDir)
}
