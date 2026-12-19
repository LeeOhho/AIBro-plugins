package hostrpc

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"sync"
	"sync/atomic"
	"time"
)

// RPCError represents a JSON-RPC 2.0 error object.
type RPCError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

func (e *RPCError) Error() string {
	if e == nil {
		return ""
	}
	return fmt.Sprintf("rpc error (%d): %s", e.Code, e.Message)
}

// ResponseEnvelope represents an outbound JSON-RPC 2.0 response.
type ResponseEnvelope struct {
	JSONRPC string    `json:"jsonrpc"`
	ID      string    `json:"id"`
	Result  any       `json:"result,omitempty"`
	Error   *RPCError `json:"error,omitempty"`
}

// RequestEnvelope represents an outbound JSON-RPC 2.0 request (with ID) or notification (without ID).
type RequestEnvelope struct {
	JSONRPC string `json:"jsonrpc"`
	ID      string `json:"id,omitempty"`
	Method  string `json:"method"`
	Params  any    `json:"params,omitempty"`
}

// LegacyCredentialExport represents one legacy host API credential returned by host.legacyProviders.export.
type LegacyCredentialExport struct {
	ID            string   `json:"id,omitempty"`
	Label         string   `json:"label,omitempty"`
	APIKey        string   `json:"apiKey"`
	Enabled       *bool    `json:"enabled,omitempty"`
	SelectedModel string   `json:"selectedModel,omitempty"`
	Models        []string `json:"models,omitempty"`
}

// LegacyProviderExport represents one legacy host API provider returned by host.legacyProviders.export.
type LegacyProviderExport struct {
	ID          string                   `json:"id,omitempty"`
	Name        string                   `json:"name"`
	BaseURL     string                   `json:"baseURL"`
	Protocol    string                   `json:"protocol,omitempty"`
	Credentials []LegacyCredentialExport `json:"credentials"`
}

// LegacyProvidersExport is the response payload of host.legacyProviders.export.
type LegacyProvidersExport struct {
	Providers []LegacyProviderExport `json:"providers"`
}

// ScheduleSetRequest is the request payload for host.schedule.set (host v2.0.0+).
type ScheduleSetRequest struct {
	ID           string `json:"id"`
	Kind         string `json:"kind"` // interval | daily | once
	EverySeconds int    `json:"everySeconds,omitempty"`
}

// ScheduleListItem mirrors one item returned by host.schedule.list (host v2.0.0+;
// lastFiredAt and missedSlots added in host v2.7.1).
type ScheduleListItem struct {
	ID              string `json:"id"`
	Kind            string `json:"kind"`
	NextFireAt      string `json:"nextFireAt,omitempty"`
	LastFiredAt     string `json:"lastFiredAt,omitempty"`
	MissedSlots     int    `json:"missedSlots"`
	EverySeconds    int    `json:"everySeconds,omitempty"`
	PendingDelivery bool   `json:"pendingDelivery,omitempty"`
}

// KeychainImportResult mirrors the response of host.keychain.importOnce (host v3.2.0+).
type KeychainImportResult struct {
	Imported bool   `json:"imported"`
	VaultKey string `json:"vaultKey"`
	Reason   string `json:"reason"`
}

// HostClient abstracts all Plugin -> Host reverse RPC calls and push notifications.
type HostClient interface {
	SecretGet(ctx context.Context, key string) (string, bool, error)
	SecretSet(ctx context.Context, key, value string) error
	SecretDelete(ctx context.Context, key string) error
	SecretList(ctx context.Context) ([]string, error)
	KeychainImportOnce(ctx context.Context, profile, accountHint, vaultKey string, force bool) (*KeychainImportResult, error)

	StorageGet(ctx context.Context, key string, dst any) (bool, error)
	StorageSet(ctx context.Context, key string, value any) error
	StorageDelete(ctx context.Context, key string) error

	ExportLegacyProviders(ctx context.Context) (*LegacyProvidersExport, error)

	ScheduleSet(ctx context.Context, req ScheduleSetRequest) error
	ScheduleCancel(ctx context.Context, id string) error
	ScheduleList(ctx context.Context) ([]ScheduleListItem, error)

	PushMenuBar(payload any)
	InvalidateUI(target string)
	PushBadge(badge any)
	Log(level, message string)
}

type pendingReply struct {
	result json.RawMessage
	err    *RPCError
}

// StdioClient implements HostClient over newline-delimited JSON-RPC 2.0 stdio.
type StdioClient struct {
	writeMu sync.Mutex
	out     io.Writer

	seq atomic.Uint64

	pendingMu sync.Mutex
	pending   map[string]chan pendingReply
	closed    bool
}

// NewStdioClient creates a bidirectional JSON-RPC client writing to out.
func NewStdioClient(out io.Writer) *StdioClient {
	return &StdioClient{
		out:     out,
		pending: make(map[string]chan pendingReply),
	}
}

func (c *StdioClient) writeLine(v any) error {
	data, err := json.Marshal(v)
	if err != nil {
		return err
	}
	data = append(data, '\n')
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	n, err := c.out.Write(data)
	if err == nil && n != len(data) {
		return io.ErrShortWrite
	}
	return err
}

// SendResponse sends a JSON-RPC 2.0 response to a host->plugin request.
func (c *StdioClient) SendResponse(id string, result any, rpcErr *RPCError) {
	if id == "" {
		return
	}
	_ = c.writeLine(ResponseEnvelope{
		JSONRPC: "2.0",
		ID:      id,
		Result:  result,
		Error:   rpcErr,
	})
}

// HandleResponse routes an inbound host->plugin reply to the awaiting Call goroutine.
func (c *StdioClient) HandleResponse(id string, result json.RawMessage, rpcErr *RPCError) {
	if id == "" {
		return
	}
	c.pendingMu.Lock()
	ch, ok := c.pending[id]
	if ok {
		delete(c.pending, id)
	}
	c.pendingMu.Unlock()
	if ok {
		ch <- pendingReply{result: result, err: rpcErr}
		close(ch)
	}
}

// Close fails all pending reverse RPC calls cleanly.
func (c *StdioClient) Close() {
	c.pendingMu.Lock()
	if c.closed {
		c.pendingMu.Unlock()
		return
	}
	c.closed = true
	pending := c.pending
	c.pending = make(map[string]chan pendingReply)
	c.pendingMu.Unlock()

	for _, ch := range pending {
		ch <- pendingReply{err: &RPCError{Code: -32099, Message: "stdio transport closed"}}
		close(ch)
	}
}

// Call invokes a reverse host RPC method and waits for its response.
func (c *StdioClient) Call(ctx context.Context, method string, params any) (json.RawMessage, error) {
	if ctx == nil {
		ctx = context.Background()
	}
	if err := ctx.Err(); err != nil {
		return nil, err
	}
	if _, hasDeadline := ctx.Deadline(); !hasDeadline {
		var cancel context.CancelFunc
		ctx, cancel = context.WithTimeout(ctx, 10*time.Second)
		defer cancel()
	}

	reqID := fmt.Sprintf("h-%d", c.seq.Add(1))
	ch := make(chan pendingReply, 1)

	c.pendingMu.Lock()
	if c.closed {
		c.pendingMu.Unlock()
		return nil, errors.New("host rpc client closed")
	}
	c.pending[reqID] = ch
	c.pendingMu.Unlock()

	if err := c.writeLine(RequestEnvelope{
		JSONRPC: "2.0",
		ID:      reqID,
		Method:  method,
		Params:  params,
	}); err != nil {
		c.pendingMu.Lock()
		delete(c.pending, reqID)
		c.pendingMu.Unlock()
		return nil, err
	}

	select {
	case <-ctx.Done():
		c.pendingMu.Lock()
		delete(c.pending, reqID)
		c.pendingMu.Unlock()
		return nil, ctx.Err()
	case reply := <-ch:
		if reply.err != nil {
			return nil, reply.err
		}
		return reply.result, nil
	}
}

// Notify sends a fire-and-forget plugin->host notification.
func (c *StdioClient) Notify(method string, params any) {
	_ = c.writeLine(RequestEnvelope{
		JSONRPC: "2.0",
		Method:  method,
		Params:  params,
	})
}

func (c *StdioClient) SecretGet(ctx context.Context, key string) (string, bool, error) {
	raw, err := c.Call(ctx, "host.secrets.get", map[string]any{"key": key})
	if err != nil {
		return "", false, err
	}
	var resp struct {
		Exists *bool   `json:"exists"`
		Value  *string `json:"value"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return "", false, err
	}
	if resp.Exists == nil || *resp.Exists != (resp.Value != nil) {
		return "", false, errors.New("invalid credential response")
	}
	if !*resp.Exists {
		return "", false, nil
	}
	return *resp.Value, true, nil
}

func (c *StdioClient) SecretSet(ctx context.Context, key, value string) error {
	return c.write(ctx, "host.secrets.set", map[string]any{"key": key, "value": value})
}

func (c *StdioClient) SecretDelete(ctx context.Context, key string) error {
	return c.write(ctx, "host.secrets.delete", map[string]any{"key": key})
}

func (c *StdioClient) SecretList(ctx context.Context) ([]string, error) {
	raw, err := c.Call(ctx, "host.secrets.list", map[string]any{})
	if err != nil {
		return nil, err
	}
	var resp struct {
		Keys []string `json:"keys"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return nil, err
	}
	return resp.Keys, nil
}

func (c *StdioClient) StorageGet(ctx context.Context, key string, dst any) (bool, error) {
	raw, err := c.Call(ctx, "host.storage.get", map[string]any{"key": key})
	if err != nil {
		return false, err
	}
	var resp struct {
		Exists *bool           `json:"exists"`
		Value  json.RawMessage `json:"value"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return false, err
	}
	if resp.Exists == nil || *resp.Exists != (len(resp.Value) > 0 && string(resp.Value) != "null") {
		return false, errors.New("invalid storage response")
	}
	if !*resp.Exists {
		return false, nil
	}
	if dst != nil {
		if err := json.Unmarshal(resp.Value, dst); err != nil {
			return false, err
		}
	}
	return true, nil
}

func (c *StdioClient) StorageSet(ctx context.Context, key string, value any) error {
	return c.write(ctx, "host.storage.set", map[string]any{"key": key, "value": value})
}

func (c *StdioClient) StorageDelete(ctx context.Context, key string) error {
	return c.write(ctx, "host.storage.delete", map[string]any{"key": key})
}

// KeychainImportOnce asks the signed AI Bro Host to perform a strictly allowlisted one-time
// macOS Keychain read and migrate the key directly into this plugin's AES-GCM vault (host v3.2.0+).
func (c *StdioClient) KeychainImportOnce(ctx context.Context, profile, accountHint, vaultKey string, force bool) (*KeychainImportResult, error) {
	params := map[string]any{
		"profile": profile,
		"force":   force,
	}
	if accountHint != "" {
		params["accountHint"] = accountHint
	}
	if vaultKey != "" {
		params["vaultKey"] = vaultKey
	}
	raw, err := c.Call(ctx, "host.keychain.importOnce", params)
	if err != nil {
		return nil, err
	}
	var resp KeychainImportResult
	if err := json.Unmarshal(raw, &resp); err != nil {
		return nil, err
	}
	return &resp, nil
}

// ExportLegacyProviders invokes the permission-gated host migration RPC when advertised in hostCapabilities.
func (c *StdioClient) ExportLegacyProviders(ctx context.Context) (*LegacyProvidersExport, error) {
	raw, err := c.Call(ctx, "host.legacyProviders.export", map[string]any{})
	if err != nil {
		return nil, err
	}
	if len(raw) == 0 || string(raw) == "null" {
		return &LegacyProvidersExport{}, nil
	}
	var resp LegacyProvidersExport
	if err := json.Unmarshal(raw, &resp); err != nil {
		return nil, err
	}
	return &resp, nil
}

// ScheduleSet registers or resets a host-managed schedule (requires host capability "host.schedule").
func (c *StdioClient) ScheduleSet(ctx context.Context, req ScheduleSetRequest) error {
	_, err := c.Call(ctx, "host.schedule.set", req)
	return err
}

// ScheduleCancel removes a host-managed schedule by ID.
func (c *StdioClient) ScheduleCancel(ctx context.Context, id string) error {
	_, err := c.Call(ctx, "host.schedule.cancel", map[string]any{"id": id})
	return err
}

// ScheduleList returns all schedules registered by this plugin, including host v2.7.1
// lastFiredAt and missedSlots metadata for on-demand wake-up reconciliation.
func (c *StdioClient) ScheduleList(ctx context.Context) ([]ScheduleListItem, error) {
	raw, err := c.Call(ctx, "host.schedule.list", map[string]any{})
	if err != nil {
		return nil, err
	}
	if len(raw) == 0 || string(raw) == "null" {
		return nil, nil
	}
	var resp struct {
		Items []ScheduleListItem `json:"items"`
	}
	if err := json.Unmarshal(raw, &resp); err != nil {
		return nil, err
	}
	return resp.Items, nil
}

func (c *StdioClient) PushMenuBar(payload any) {
	c.Notify("host.menubar.push", payload)
}

func (c *StdioClient) InvalidateUI(target string) {
	if target == "" {
		target = "all"
	}
	c.Notify("host.ui.invalidate", map[string]any{"target": target})
}

func (c *StdioClient) PushBadge(badge any) {
	if badge == nil {
		c.Notify("host.badge", map[string]any{})
		return
	}
	c.Notify("host.badge", badge)
}

func (c *StdioClient) Log(level, message string) {
	if level == "" {
		level = "info"
	}
	c.Notify("host.log", map[string]any{
		"level":   level,
		"message": message,
	})
}

func (c *StdioClient) write(ctx context.Context, method string, params map[string]any) error {
	raw, err := c.Call(ctx, method, params)
	if err != nil {
		return err
	}
	var response struct {
		OK bool `json:"ok"`
	}
	if err := json.Unmarshal(raw, &response); err != nil || !response.OK {
		return errors.New("host did not acknowledge storage mutation")
	}
	return nil
}
