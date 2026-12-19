package hostrpc

import (
	"bytes"
	"context"
	"encoding/json"
	"strings"
	"sync"
	"testing"
	"time"
)

type syncBuffer struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (b *syncBuffer) Write(p []byte) (int, error) {
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.buf.Write(p)
}

func (b *syncBuffer) Lines() []string {
	b.mu.Lock()
	defer b.mu.Unlock()
	raw := strings.TrimSpace(b.buf.String())
	if raw == "" {
		return nil
	}
	return strings.Split(raw, "\n")
}

func waitForRequest(t *testing.T, buf *syncBuffer, wantMethod string) RequestEnvelope {
	t.Helper()
	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		lines := buf.Lines()
		for i := len(lines) - 1; i >= 0; i-- {
			var env RequestEnvelope
			if err := json.Unmarshal([]byte(lines[i]), &env); err == nil && env.Method == wantMethod {
				return env
			}
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("timed out waiting for outbound method %q; got lines=%v", wantMethod, buf.Lines())
	return RequestEnvelope{}
}

func TestStdioClientRoundTripSecretsAndStorage(t *testing.T) {
	out := &syncBuffer{}
	client := NewStdioClient(out)
	defer client.Close()

	// 1. SecretSet -> HandleResponse
	errCh := make(chan error, 1)
	go func() {
		errCh <- client.SecretSet(context.Background(), "provider_keys:p1", `{"c1":"sk-secret"}`)
	}()

	req := waitForRequest(t, out, "host.secrets.set")
	if req.ID == "" {
		t.Fatal("expected non-empty request ID")
	}
	client.HandleResponse(req.ID, json.RawMessage(`{"ok":true}`), nil)
	if err := <-errCh; err != nil {
		t.Fatalf("SecretSet returned error: %v", err)
	}

	// 2. SecretGet -> HandleResponse
	type getRes struct {
		val    string
		exists bool
		err    error
	}
	getCh := make(chan getRes, 1)
	go func() {
		v, ok, err := client.SecretGet(context.Background(), "provider_keys:p1")
		getCh <- getRes{val: v, exists: ok, err: err}
	}()
	getReq := waitForRequest(t, out, "host.secrets.get")
	client.HandleResponse(getReq.ID, json.RawMessage(`{"exists":true,"value":"{\"c1\":\"sk-secret\"}"}`), nil)
	got := <-getCh
	if got.err != nil || !got.exists || got.val != `{"c1":"sk-secret"}` {
		t.Fatalf("unexpected SecretGet result: %+v", got)
	}

	// 3. StorageGet -> remote RPC error propagation
	errCh2 := make(chan error, 1)
	go func() {
		var dst map[string]any
		_, err := client.StorageGet(context.Background(), "state", &dst)
		errCh2 <- err
	}()
	stReq := waitForRequest(t, out, "host.storage.get")
	client.HandleResponse(stReq.ID, nil, &RPCError{Code: -32004, Message: "storage failed"})
	if err := <-errCh2; err == nil || !strings.Contains(err.Error(), "storage failed") {
		t.Fatalf("expected propagated RPC error, got %v", err)
	}

	// 4. Push notifications (no ID)
	client.InvalidateUI("all")
	inv := waitForRequest(t, out, "host.ui.invalidate")
	if inv.ID != "" {
		t.Fatalf("notification must not carry an id, got %q", inv.ID)
	}
	client.PushBadge(nil)
	badgeReq := waitForRequest(t, out, "host.badge")
	if badgeReq.ID != "" {
		t.Fatalf("badge notification must not carry an id, got %q", badgeReq.ID)
	}

	// 5. host.schedule.set & host.schedule.cancel round-trip
	schedErrCh := make(chan error, 1)
	go func() {
		schedErrCh <- client.ScheduleSet(context.Background(), ScheduleSetRequest{
			ID:           "quota-refresh",
			Kind:         "interval",
			EverySeconds: 300,
		})
	}()
	schedReq := waitForRequest(t, out, "host.schedule.set")
	client.HandleResponse(schedReq.ID, json.RawMessage(`{"id":"quota-refresh","nextFireAt":"2026-12-09T06:00:00Z"}`), nil)
	if err := <-schedErrCh; err != nil {
		t.Fatalf("ScheduleSet failed: %v", err)
	}

	cancelErrCh := make(chan error, 1)
	go func() {
		cancelErrCh <- client.ScheduleCancel(context.Background(), "quota-refresh")
	}()
	cancelReq := waitForRequest(t, out, "host.schedule.cancel")
	client.HandleResponse(cancelReq.ID, json.RawMessage(`{"ok":true}`), nil)
	if err := <-cancelErrCh; err != nil {
		t.Fatalf("ScheduleCancel failed: %v", err)
	}
}

func TestIncompleteVaultOrStorageResponseIsNotSuccess(t *testing.T) {
	for _, tc := range []struct{ method, raw string }{
		{"host.storage.get", `{}`}, {"host.storage.get", `{"exists":true,"value":null}`},
		{"host.secrets.get", `{"exists":true}`}, {"host.secrets.get", `{}`},
		{"host.storage.set", `{"ok":false}`}, {"host.secrets.set", `{}`},
		{"host.storage.delete", `null`}, {"host.secrets.delete", `{"ok":false}`},
	} {
		t.Run(tc.method, func(t *testing.T) {
			out := &syncBuffer{}
			c := NewStdioClient(out)
			defer c.Close()
			errs := make(chan error, 1)
			go func() {
				ctx := context.Background()
				var err error
				switch tc.method {
				case "host.storage.get":
					var v map[string]any
					_, err = c.StorageGet(ctx, "state", &v)
				case "host.secrets.get":
					_, _, err = c.SecretGet(ctx, "account")
				case "host.storage.set":
					err = c.StorageSet(ctx, "state", 42)
				case "host.secrets.set":
					err = c.SecretSet(ctx, "account", "fixture")
				case "host.storage.delete":
					err = c.StorageDelete(ctx, "state")
				case "host.secrets.delete":
					err = c.SecretDelete(ctx, "account")
				}
				errs <- err
			}()
			req := waitForRequest(t, out, tc.method)
			c.HandleResponse(req.ID, json.RawMessage(tc.raw), nil)
			if <-errs == nil {
				t.Fatal("malformed acknowledgement not detected")
			}
		})
	}
}
