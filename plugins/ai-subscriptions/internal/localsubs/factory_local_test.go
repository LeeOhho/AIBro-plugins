package localsubs

import (
	"fmt"
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestReadFactoryActiveSessionNonKeychainMetadata(t *testing.T) {
	home := t.TempDir()
	fdir := filepath.Join(home, ".factory")
	cacheDir := filepath.Join(fdir, "cache")
	if err := os.MkdirAll(cacheDir, 0o700); err != nil {
		t.Fatal(err)
	}

	env := Env{
		HomeDir: home,
		Getenv:  func(string) string { return "" },
	}

	now := time.Date(2026, 12, 10, 8, 0, 0, 0, time.UTC)
	ffPath := filepath.Join(cacheDir, "feature-flags.json")
	orgPath := filepath.Join(fdir, "org-managed-settings.cache.json")
	kcPath := filepath.Join(fdir, "auth.v2.loginkeychain")

	// 1. Without any local auth file (logged out): stale caches must return nil.
	if err := os.WriteFile(ffPath, []byte(fmt.Sprintf(`{"userId":"user_alpha","orgId":"org_one","providedFlagsAt":%d}`, now.UnixMilli())), 0o600); err != nil {
		t.Fatal(err)
	}
	if got := ReadFactoryActiveSession(env); got != nil {
		t.Fatalf("expected nil when no local auth file exists, got %+v", got)
	}

	// 2. With opaque binary auth.v2.loginkeychain (never decrypted!) + fresh feature-flags & org settings:
	//    must pick the freshest cache and enrich factoryTier when identities match.
	if err := os.WriteFile(kcPath, []byte{0x01, 0x02, 0x03, 0x04}, 0o600); err != nil {
		t.Fatal(err)
	}
	authTime := now.Add(-10 * time.Minute)
	_ = os.Chtimes(kcPath, authTime, authTime)
	if err := os.WriteFile(orgPath, []byte(fmt.Sprintf(`{"userId":"user_alpha","orgId":"org_one","factoryTier":"team_annual","cachedAt":%d}`, now.Add(-5*time.Minute).UnixMilli())), 0o600); err != nil {
		t.Fatal(err)
	}
	got := ReadFactoryActiveSession(env)
	if got == nil || got.Identity.UserID != "user_alpha" || got.Identity.OrgID != "org_one" || got.Tier != "team_annual" || got.Source != "feature_flags" {
		t.Fatalf("expected active session from feature-flags + tier enrichment, got %+v", got)
	}

	// 3. When auth.v2.loginkeychain is replaced >30s AFTER the caches were last written (just switched accounts):
	//    must NOT misattribute the stale previous session.
	//    (a) Small dummy file (<16 bytes): returns nil.
	freshLogin := now.Add(2 * time.Minute)
	_ = os.Chtimes(kcPath, freshLogin, freshLogin)
	if stale := ReadFactoryActiveSession(env); stale != nil {
		t.Fatalf("expected nil when caches predate a newer re-login with tiny auth file, got %+v", stale)
	}
	//    (b) Realistic encrypted blob (>=16 bytes): returns opaque AuthBlobSHA256 with empty Identity
	//        so saved snapshots match immediately after a switch without touching feature-flags.json.
	opaqueBlob := []byte("encrypted-droid-v2-blob-account-beta-0123456789")
	if err := os.WriteFile(kcPath, opaqueBlob, 0o600); err != nil {
		t.Fatal(err)
	}
	_ = os.Chtimes(kcPath, freshLogin, freshLogin)
	staleHash := ReadFactoryActiveSession(env)
	if staleHash == nil || staleHash.Identity.UserID != "" || staleHash.Source != "auth_blob_hash" || staleHash.AuthBlobSHA256 != HashAuthBlob(opaqueBlob) {
		t.Fatalf("expected opaque auth_blob_hash session with empty identity, got %+v", staleHash)
	}

	// 4. Once Factory refreshes org-managed-settings after the re-login, the new active account is detected.
	afterLogin := freshLogin.Add(5 * time.Second)
	if err := os.WriteFile(orgPath, []byte(fmt.Sprintf(`{"userId":"user_beta","orgId":"org_two","factoryTier":"pro_monthly","cachedAt":%d}`, afterLogin.UnixMilli())), 0o600); err != nil {
		t.Fatal(err)
	}
	got2 := ReadFactoryActiveSession(env)
	if got2 == nil || got2.Identity.UserID != "user_beta" || got2.Identity.OrgID != "org_two" || got2.Tier != "pro_monthly" || got2.Source != "org_settings" {
		t.Fatalf("expected refreshed org-settings active session, got %+v", got2)
	}

	// 5. Host registration fallback when both caches are absent.
	_ = os.Remove(ffPath)
	_ = os.Remove(orgPath)
	hostPath := filepath.Join(fdir, "host.json")
	if err := os.WriteFile(hostPath, []byte(fmt.Sprintf(`{"computerRegistration":{"userId":"user_gamma","firestoreOrgId":"org_three","registeredAt":%d}}`, afterLogin.UnixMilli())), 0o600); err != nil {
		t.Fatal(err)
	}
	got3 := ReadFactoryActiveSession(env)
	if got3 == nil || got3.Identity.UserID != "user_gamma" || got3.Identity.OrgID != "org_three" || got3.Source != "host_registration" {
		t.Fatalf("expected host.json fallback active session, got %+v", got3)
	}
}
