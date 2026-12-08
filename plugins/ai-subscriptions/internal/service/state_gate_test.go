package service

import (
	"context"
	"encoding/json"
	"errors"
	"testing"

	"aibro.plugins/ai-subscriptions/internal/store"
)

// failingStorageHost simulates a host whose scoped KV read fails (e.g. the
// host.storage.get RPC times out) while writes would still reach storage.
type failingStorageHost struct {
	*fakeHostClient
	fail bool
}

func (h *failingStorageHost) StorageGet(ctx context.Context, key string, dst any) (bool, error) {
	if h.fail {
		return false, errors.New("storage read timeout")
	}
	return h.fakeHostClient.StorageGet(ctx, key, dst)
}

func mustJSON(t *testing.T, v any) []byte {
	t.Helper()
	raw, err := json.Marshal(v)
	if err != nil {
		t.Fatalf("marshal: %v", err)
	}
	return raw
}

// A failed initial load must never let an automatic refresh or focus change
// persist the default (empty) state over the user's provider list — the vault
// secrets behind those records would be orphaned with nothing pointing at them.
func TestSaveStateBlockedAfterFailedLoad(t *testing.T) {
	base := newFakeHost()
	seeded := store.NewDefaultState()
	seeded.Providers = []store.ProviderRecord{{
		ID:       "p1",
		Name:     "团队中转站",
		BaseURL:  "https://api.example.com/v1",
		Protocol: "openai",
		Credentials: []store.CredentialRecord{{
			ID:              "c1",
			Label:           "Key 1",
			MaskedHint:      "sk-…0001",
			Enabled:         true,
			ConnectionState: "connected",
		}},
	}}
	if err := base.StorageSet(context.Background(), store.StateStorageKey, seeded); err != nil {
		t.Fatalf("seed storage: %v", err)
	}

	host := &failingStorageHost{fakeHostClient: base, fail: true}
	eng := NewEngine(host, nil, nil)
	_ = eng.HandleAction(context.Background(), "focus.set", mustJSON(t, map[string]any{"focusKind": "codex"}))

	// While the read keeps failing, nothing may be persisted.
	var onDisk store.State
	if _, err := base.StorageGet(context.Background(), store.StateStorageKey, &onDisk); err != nil {
		t.Fatalf("reread storage: %v", err)
	}
	if len(onDisk.Providers) != 1 || onDisk.Providers[0].Name != "团队中转站" {
		t.Fatalf("failed load overwrote stored providers: %+v", onDisk.Providers)
	}

	// Once the host read recovers, the state loads and writes resume.
	host.fail = false
	_ = eng.HandleAction(context.Background(), "focus.set", mustJSON(t, map[string]any{"focusKind": "codex"}))
	eng.mu.RLock()
	loaded := eng.loadedFlag.Load()
	providerCount := len(eng.state.Providers)
	eng.mu.RUnlock()
	if !loaded {
		t.Fatal("expected state to load once the host read recovered")
	}
	if providerCount != 1 {
		t.Fatalf("expected the seeded provider to load, got %d", providerCount)
	}
	if err := eng.saveState(context.Background(), eng.snapshotForTest()); err != nil {
		t.Fatalf("expected writes to resume after a successful load, got %v", err)
	}
}

// snapshotForTest returns the current in-memory state for save assertions.
func (e *Engine) snapshotForTest() store.State {
	e.mu.RLock()
	defer e.mu.RUnlock()
	return e.state
}
