package localsubs

import (
	"bytes"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestDroidCredentialLocksProtocol(t *testing.T) {
	home := t.TempDir()
	fdir := filepath.Join(home, ".factory")
	if err := os.MkdirAll(fdir, 0o700); err != nil {
		t.Fatal(err)
	}

	// 1. Acquire both locks in strict order: refresh.lock -> write.lock.
	locks, err := AcquireDroidLocks(fdir)
	if err != nil {
		t.Fatalf("AcquireDroidLocks failed: %v", err)
	}

	// Verify both lock directories exist and contain valid owner.json + claim.<32-hex-sha256>.
	for _, tc := range []struct {
		name string
		lock *droidDirLock
	}{
		{droidRefreshLockName, locks.refresh},
		{droidWriteLockName, locks.write},
	} {
		dir := filepath.Join(fdir, tc.name)
		info, err := os.Stat(dir)
		if err != nil || !info.IsDir() {
			t.Fatalf("expected lock dir %s, err=%v", tc.name, err)
		}
		ownerRaw, err := os.ReadFile(filepath.Join(dir, "owner.json"))
		if err != nil {
			t.Fatalf("missing owner.json in %s: %v", tc.name, err)
		}
		var meta droidLockMetadata
		if err := json.Unmarshal(ownerRaw, &meta); err != nil {
			t.Fatalf("invalid owner.json in %s: %v", tc.name, err)
		}
		if meta.Token == "" || meta.PID != os.Getpid() || !meta.Claimable {
			t.Fatalf("unexpected lock metadata in %s: %+v", tc.name, meta)
		}
		sum := sha256.Sum256([]byte(meta.Token))
		wantFP := hex.EncodeToString(sum[:])[:32]
		if tc.lock.fingerprint != wantFP {
			t.Fatalf("fingerprint mismatch in %s: got %q want %q", tc.name, tc.lock.fingerprint, wantFP)
		}
		claimRaw, err := os.ReadFile(filepath.Join(dir, "claim."+wantFP))
		if err != nil {
			t.Fatalf("missing claim.%s in %s: %v", wantFP, tc.name, err)
		}
		if !bytes.Equal(ownerRaw, claimRaw) {
			t.Fatalf("claim.%s content mismatch in %s", wantFP, tc.name)
		}
	}

	// 2. Concurrent acquisition must fail with ErrFactoryAuthBusy and leave no .pending dirs.
	if _, err := AcquireDroidLocks(fdir); !errors.Is(err, ErrFactoryAuthBusy) {
		t.Fatalf("expected ErrFactoryAuthBusy while locks held, got %v", err)
	}
	assertNoPendingDirs(t, fdir)

	// 3. Release removes both lock directories cleanly.
	locks.Release()
	for _, name := range []string{droidRefreshLockName, droidWriteLockName} {
		if _, err := os.Lstat(filepath.Join(fdir, name)); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("expected lock dir %s removed after Release, err=%v", name, err)
		}
	}

	// 4. Claim-first release invariant: if claim.<fp> was already removed/reclaimed externally,
	//    Release must NOT delete owner.json or the lock directory.
	locks2, err := AcquireDroidLocks(fdir)
	if err != nil {
		t.Fatalf("second AcquireDroidLocks failed: %v", err)
	}
	writeClaim := filepath.Join(fdir, droidWriteLockName, "claim."+locks2.write.fingerprint)
	if err := os.Remove(writeClaim); err != nil {
		t.Fatalf("failed to simulate reclaimed claim file: %v", err)
	}
	locks2.Release()
	if _, err := os.Stat(filepath.Join(fdir, droidWriteLockName, "owner.json")); err != nil {
		t.Fatalf("owner.json must NOT be removed when claim deletion failed, err=%v", err)
	}
	if _, err := os.Lstat(filepath.Join(fdir, droidRefreshLockName)); !errors.Is(err, os.ErrNotExist) {
		t.Fatalf("refresh lock should still be released cleanly, err=%v", err)
	}
	_ = os.RemoveAll(filepath.Join(fdir, droidWriteLockName))
}

func TestDroidLockConflictMarkersReturnBusy(t *testing.T) {
	markers := []string{
		droidRefreshLockName,
		droidWriteLockName,
		"auth.v2.refresh.lock.reclaim",
		"auth.v2.write.lock.reclaim.abc123",
		droidAuthPendingMarker,
	}
	for _, marker := range markers {
		t.Run(marker, func(t *testing.T) {
			home := t.TempDir()
			fdir := filepath.Join(home, ".factory")
			if err := os.MkdirAll(fdir, 0o700); err != nil {
				t.Fatal(err)
			}
			markerPath := filepath.Join(fdir, marker)
			if strings.HasSuffix(marker, droidAuthPendingMarker) {
				if err := os.WriteFile(markerPath, []byte("pending"), 0o600); err != nil {
					t.Fatal(err)
				}
			} else {
				if err := os.Mkdir(markerPath, 0o700); err != nil {
					t.Fatal(err)
				}
			}
			origBlob := []byte("original-encrypted-auth-blob-account-A-123456")
			authPath := filepath.Join(fdir, droidAuthFileName)
			if err := os.WriteFile(authPath, origBlob, 0o600); err != nil {
				t.Fatal(err)
			}

			env := Env{HomeDir: home, Getenv: func(string) string { return "" }}
			_, err := SwapDroidAuthSnapshot(env, []byte("target-encrypted-auth-blob-account-B-654321"), nil)
			if !errors.Is(err, ErrFactoryAuthBusy) {
				t.Fatalf("marker %s: expected ErrFactoryAuthBusy, got %v", marker, err)
			}
			got, _ := os.ReadFile(authPath)
			if !bytes.Equal(got, origBlob) {
				t.Fatalf("marker %s: auth file was modified despite busy lock", marker)
			}
			assertNoPendingDirs(t, fdir)
		})
	}
}

func TestSwapDroidAuthSnapshotAtomicAndPreservesFeatureFlags(t *testing.T) {
	home := t.TempDir()
	fdir := filepath.Join(home, ".factory")
	cacheDir := filepath.Join(fdir, "cache")
	if err := os.MkdirAll(cacheDir, 0o700); err != nil {
		t.Fatal(err)
	}

	blobA := []byte("encrypted-droid-blob-account-A-000011112222")
	blobB := []byte("encrypted-droid-blob-account-B-333344445555")
	authPath := filepath.Join(fdir, droidAuthFileName)
	ffPath := filepath.Join(cacheDir, "feature-flags.json")
	ffOrig := []byte(`{"userId":"user_A","orgId":"org_1","providedFlagsAt":1700000000000}`)
	if err := os.WriteFile(authPath, blobA, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(ffPath, ffOrig, 0o600); err != nil {
		t.Fatal(err)
	}

	env := Env{
		HomeDir: "/should-not-be-used",
		Getenv: func(k string) string {
			if k == "FACTORY_HOME_OVERRIDE" {
				return home
			}
			return ""
		},
	}

	// 1. CaptureDroidAuthSnapshot reads opaque encrypted bytes without modifying anything.
	capBytes, capHash, err := CaptureDroidAuthSnapshot(env)
	if err != nil {
		t.Fatalf("CaptureDroidAuthSnapshot failed: %v", err)
	}
	if !bytes.Equal(capBytes, blobA) || capHash != HashAuthBlob(blobA) {
		t.Fatalf("unexpected captured snapshot")
	}

	// 2. If beforeSwap returns an error, swap MUST abort without touching auth.v2.loginkeychain.
	sentinel := errors.New("backup failed")
	_, err = SwapDroidAuthSnapshot(env, blobB, func(prev []byte) error {
		// Verify both Droid locks are actively held during beforeSwap!
		if _, err := os.Stat(filepath.Join(fdir, droidRefreshLockName)); err != nil {
			t.Errorf("refresh lock not held during beforeSwap")
		}
		if _, err := os.Stat(filepath.Join(fdir, droidWriteLockName)); err != nil {
			t.Errorf("write lock not held during beforeSwap")
		}
		if !bytes.Equal(prev, blobA) {
			t.Errorf("beforeSwap received wrong prev blob")
		}
		return sentinel
	})
	if !errors.Is(err, sentinel) {
		t.Fatalf("expected sentinel error from beforeSwap, got %v", err)
	}
	stillA, _ := os.ReadFile(authPath)
	if !bytes.Equal(stillA, blobA) {
		t.Fatalf("auth file changed even though beforeSwap failed")
	}

	// 3. Successful swap saves prevBlob, atomically replaces auth.v2.loginkeychain,
	//    preserves 0600 permissions, releases locks, and leaves feature-flags.json untouched.
	var savedPrev []byte
	newHash, err := SwapDroidAuthSnapshot(env, blobB, func(prev []byte) error {
		savedPrev = append([]byte(nil), prev...)
		return nil
	})
	if err != nil {
		t.Fatalf("SwapDroidAuthSnapshot failed: %v", err)
	}
	if !bytes.Equal(savedPrev, blobA) || newHash != HashAuthBlob(blobB) {
		t.Fatalf("unexpected swap callback/hash result")
	}
	nowOnDisk, err := os.ReadFile(authPath)
	if err != nil || !bytes.Equal(nowOnDisk, blobB) {
		t.Fatalf("expected blobB on disk after swap, err=%v", err)
	}
	info, err := os.Stat(authPath)
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 mode on swapped auth file, got %v (err=%v)", info.Mode().Perm(), err)
	}
	ffAfter, _ := os.ReadFile(ffPath)
	if !bytes.Equal(ffAfter, ffOrig) {
		t.Fatalf("cache/feature-flags.json must NOT be modified or removed on switch")
	}
	for _, lockName := range []string{droidRefreshLockName, droidWriteLockName} {
		if _, err := os.Lstat(filepath.Join(fdir, lockName)); !errors.Is(err, os.ErrNotExist) {
			t.Fatalf("lock %s leaked after swap", lockName)
		}
	}
	assertNoPendingDirs(t, fdir)
}

func assertNoPendingDirs(t *testing.T, fdir string) {
	t.Helper()
	entries, err := os.ReadDir(fdir)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range entries {
		if strings.HasSuffix(e.Name(), ".pending") && e.Name() != droidAuthPendingMarker {
			t.Fatalf("leaked pending lock directory: %s", e.Name())
		}
	}
}
