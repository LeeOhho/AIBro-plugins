package main

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"os"
	"strings"
	"sync"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/codex"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/hostrpc"
	"aibro.plugins/ai-subscriptions/internal/localsubs"
	"aibro.plugins/ai-subscriptions/internal/probe"
	"aibro.plugins/ai-subscriptions/internal/service"
	"google.golang.org/protobuf/proto"
)

const (
	protocolVersion = 1
	maxFrameBytes   = 4 << 20
)

type inboundEnvelope struct {
	JSONRPC string            `json:"jsonrpc"`
	ID      json.RawMessage   `json:"id,omitempty"`
	Method  string            `json:"method,omitempty"`
	Params  json.RawMessage   `json:"params,omitempty"`
	Result  json.RawMessage   `json:"result,omitempty"`
	Error   *hostrpc.RPCError `json:"error,omitempty"`
}

type handshakeParams struct {
	ProtocolVersion  int            `json:"protocolVersion"`
	HostVersion      string         `json:"hostVersion"`
	PluginID         string         `json:"pluginID"`
	DataDirectory    string         `json:"dataDirectory"`
	Locale           string         `json:"locale"`
	Options          map[string]any `json:"options"`
	HostCapabilities []string       `json:"hostCapabilities"`
}

type localeChangedParams struct {
	Locale string `json:"locale"`
}

type pageRenderParams struct {
	ForceRefresh bool `json:"forceRefresh"`
}

type handshakeResult struct {
	ProtocolVersion int      `json:"protocolVersion"`
	PluginID        string   `json:"pluginID"`
	PluginVersion   string   `json:"pluginVersion"`
	Capabilities    []string `json:"capabilities"`
}

type cancelParams struct {
	RequestID string `json:"requestId"`
}

type pageActionParams struct {
	ActionID string          `json:"actionId"`
	Payload  json.RawMessage `json:"payload,omitempty"`
}

type scheduleFiredParams struct {
	ID            string  `json:"id"`
	ScheduledFor  string  `json:"scheduledFor,omitempty"`
	LateBySeconds float64 `json:"lateBySeconds,omitempty"`
	MissedSlots   int     `json:"missedSlots,omitempty"`
	Coalesced     bool    `json:"coalesced,omitempty"`
}

type vaultUpdatedParams struct {
	Keys     []string `json:"keys,omitempty"`
	Profiles []string `json:"profiles,omitempty"`
}

type probeParams struct {
	PayloadBase64 string `json:"payloadBase64"`
}

type probeResult struct {
	PayloadBase64 string `json:"payloadBase64"`
}

func decodeID(raw json.RawMessage) string {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return ""
	}
	var str string
	if err := json.Unmarshal(raw, &str); err == nil {
		return str
	}
	return trimmed
}

func main() {
	rpcClient := hostrpc.NewStdioClient(os.Stdout)
	probeSvc := probe.NewService()
	codexReader := codex.NewReader("aibro-plugin-ai-subscriptions", service.PluginVersion)
	engine := service.NewEngine(rpcClient, codexReader, probeSvc)
	zcodeKeyCache := localsubs.NewCachedZCodeKeyProvider(engine.HostVaultZCodeKeyProvider)
	engine.EnableHostVaultKeyImport(zcodeKeyCache.ClearNegativeCache)
	engine.SetLocalScanner(localsubs.NewScanner(localsubs.Env{ZCodeKeyProvider: zcodeKeyCache.Get}, localsubs.DefaultProbers()...))
	engine.SetLocalAPIScanner(localsubs.NewDefaultAPIScanner())
	engine.SetFactoryActiveReader(localsubs.DefaultFactoryActiveReader)

	rootCtx, rootCancel := context.WithCancel(context.Background())
	defer func() {
		rootCancel()
		engine.Stop()
		rpcClient.Close()
	}()

	var inflightMu sync.Mutex
	inflight := make(map[string]context.CancelFunc)
	var wg sync.WaitGroup

	runAsync := func(reqID string, timeout time.Duration, fn func(ctx context.Context)) {
		ctx, cancel := context.WithTimeout(rootCtx, timeout)
		inflightMu.Lock()
		inflight[reqID] = cancel
		inflightMu.Unlock()
		wg.Add(1)
		go func() {
			defer wg.Done()
			defer cancel()
			defer func() {
				inflightMu.Lock()
				delete(inflight, reqID)
				inflightMu.Unlock()
			}()
			fn(ctx)
		}()
	}

	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 64*1024), maxFrameBytes)

	for scanner.Scan() {
		line := scanner.Bytes()
		if len(line) == 0 {
			continue
		}
		var msg inboundEnvelope
		if err := json.Unmarshal(line, &msg); err != nil {
			continue
		}
		reqID := decodeID(msg.ID)

		// Inbound reply to a plugin -> host reverse RPC request (e.g. host.secrets.*, host.storage.*).
		if msg.Method == "" {
			if reqID != "" {
				rpcClient.HandleResponse(reqID, msg.Result, msg.Error)
			}
			continue
		}

		switch msg.Method {
		case "plugin.shutdown":
			rootCancel()
			rpcClient.Close()
			engine.Stop()
			wg.Wait()
			os.Exit(0)

		case "plugin.cancel":
			var p cancelParams
			if json.Unmarshal(msg.Params, &p) == nil && p.RequestID != "" {
				inflightMu.Lock()
				if cancel, ok := inflight[p.RequestID]; ok {
					cancel()
				}
				inflightMu.Unlock()
			}

		case "plugin.optionsChanged":
			var opts map[string]any
			if json.Unmarshal(msg.Params, &opts) == nil {
				engine.ApplyOptions(opts)
			}

		case "plugin.localeChanged":
			var lp localeChangedParams
			if json.Unmarshal(msg.Params, &lp) == nil && lp.Locale != "" {
				engine.SetLocale(lp.Locale)
			}

		case "plugin.scheduleFired":
			var sp scheduleFiredParams
			if json.Unmarshal(msg.Params, &sp) == nil && sp.ID != "" {
				engine.HandleScheduleFiredEvent(rootCtx, service.ScheduleFiredEvent{
					ID:            sp.ID,
					ScheduledFor:  sp.ScheduledFor,
					LateBySeconds: sp.LateBySeconds,
					MissedSlots:   sp.MissedSlots,
					Coalesced:     sp.Coalesced,
				})
			}

		case "plugin.vaultUpdated":
			var vp vaultUpdatedParams
			_ = json.Unmarshal(msg.Params, &vp)
			engine.HandleVaultUpdated(rootCtx, vp.Keys, vp.Profiles)

		case "plugin.handshake":
			var hp handshakeParams
			_ = json.Unmarshal(msg.Params, &hp)
			if hp.Locale != "" {
				engine.SetLocale(hp.Locale)
			}
			if len(hp.HostCapabilities) > 0 {
				engine.ApplyHostCapabilities(hp.HostCapabilities)
			}
			if len(hp.Options) > 0 {
				engine.ApplyOptions(hp.Options)
			}
			if reqID != "" {
				rpcClient.SendResponse(reqID, handshakeResult{
					ProtocolVersion: protocolVersion,
					PluginID:        service.PluginID,
					PluginVersion:   service.PluginVersion,
					Capabilities: []string{
						"quota.codex",
						"quota.api",
						"quota.provider",
						"provider.catalog",
						"provider.invocation",
						"ui.page",
						"ui.popover",
						"host.events",
					},
				}, nil)
			}
			engine.Start(rootCtx)

		case "plugin.health":
			if reqID != "" {
				rpcClient.SendResponse(reqID, map[string]bool{"ok": true}, nil)
			}

		case "page.dismiss":
			var notice struct {
				Session string `json:"session"`
			}
			if reqID == "" && json.Unmarshal(msg.Params, &notice) == nil && len(notice.Session) == 32 {
				// A reverse vault RPC can still be awaiting its reply on this input loop.
				wg.Add(1)
				go func() { defer wg.Done(); engine.DismissPage(notice.Session) }()
			}

		case "page.render":
			if reqID == "" {
				continue
			}
			rawParams := append([]byte(nil), msg.Params...)
			runAsync(reqID, 16*time.Second, func(ctx context.Context) {
				engine.EnsureLoaded(ctx)
				var rp pageRenderParams
				if len(rawParams) > 0 && json.Unmarshal(rawParams, &rp) == nil && rp.ForceRefresh {
					engine.RefreshAllQuickWait(ctx, 1000*time.Millisecond)
				} else {
					engine.RecheckExpiredReadings()
				}
				rpcClient.SendResponse(reqID, engine.RenderPage(), nil)
			})

		case "popover.render":
			if reqID == "" {
				continue
			}
			rawParams := append([]byte(nil), msg.Params...)
			runAsync(reqID, 16*time.Second, func(ctx context.Context) {
				engine.EnsureLoaded(ctx)
				var rp pageRenderParams
				if len(rawParams) > 0 && json.Unmarshal(rawParams, &rp) == nil && rp.ForceRefresh {
					engine.RefreshAllQuickWait(ctx, 1000*time.Millisecond)
				} else {
					engine.RecheckExpiredReadings()
				}
				rpcClient.SendResponse(reqID, engine.RenderPopover(), nil)
			})

		case "menubar.render":
			if reqID == "" {
				continue
			}
			runAsync(reqID, 6*time.Second, func(ctx context.Context) {
				engine.EnsureLoaded(ctx)
				engine.RecheckExpiredReadings()
				rpcClient.SendResponse(reqID, engine.RenderMenuBar(), nil)
			})

		case "page.action":
			if reqID == "" {
				continue
			}
			rawParams := append([]byte(nil), msg.Params...)
			runAsync(reqID, 14*time.Second, func(ctx context.Context) {
				var p pageActionParams
				if err := json.Unmarshal(rawParams, &p); err != nil || p.ActionID == "" {
					rpcClient.SendResponse(reqID, nil, &hostrpc.RPCError{Code: -32602, Message: "invalid page.action params"})
					return
				}
				doc, err := engine.DispatchAction(ctx, p.ActionID, p.Payload)
				if err != nil {
					code := -32000
					if err == service.ErrInvalidAction {
						code = -32602
					}
					rpcClient.SendResponse(reqID, nil, &hostrpc.RPCError{Code: code, Message: err.Error()})
					return
				}
				rpcClient.SendResponse(reqID, doc, nil)
			})

		case "codex.readQuota":
			if reqID == "" {
				continue
			}
			runAsync(reqID, 16*time.Second, func(ctx context.Context) {
				result := codexReader.Read(ctx)
				rpcClient.SendResponse(reqID, result, nil)
			})

		case "api.probe":
			if reqID == "" {
				continue
			}
			rawParams := append([]byte(nil), msg.Params...)
			runAsync(reqID, 25*time.Second, func(ctx context.Context) {
				res, rpcErr := handleProbe(ctx, probeSvc, rawParams)
				rpcClient.SendResponse(reqID, res, rpcErr)
			})

		default:
			if reqID != "" {
				rpcClient.SendResponse(reqID, nil, &hostrpc.RPCError{
					Code:    -32601,
					Message: "unsupported method: " + msg.Method,
				})
			}
		}
	}

	rootCancel()
	rpcClient.Close()
	engine.Stop()
	wg.Wait()
}

func handleProbe(ctx context.Context, svc *probe.Service, rawParams []byte) (any, *hostrpc.RPCError) {
	var params probeParams
	if err := json.Unmarshal(rawParams, &params); err != nil || params.PayloadBase64 == "" {
		return nil, &hostrpc.RPCError{Code: -32602, Message: "invalid probe params"}
	}
	wireBytes, err := base64.StdEncoding.DecodeString(params.PayloadBase64)
	if err != nil {
		return nil, &hostrpc.RPCError{Code: -32602, Message: "invalid base64 payload"}
	}
	protoReq := &gatewayv1.ProbeSourceRequest{}
	if err := proto.Unmarshal(wireBytes, protoReq); err != nil {
		return nil, &hostrpc.RPCError{Code: -32602, Message: "invalid protobuf request"}
	}
	source, err := config.ProbeSourceFromProto(protoReq.GetSource())
	if err != nil {
		return nil, &hostrpc.RPCError{Code: -32001, Message: "invalid_probe_source: " + err.Error()}
	}
	var result *gatewayv1.ProbeSourceResponse
	if protoReq.GetTestInference() {
		result = svc.VerifyInvocation(ctx, source)
	} else {
		result = svc.ProbeWithQuotaHint(ctx, source, protoReq.GetIncludeQuota(), protoReq.GetQuotaHint())
	}
	encoded, err := proto.Marshal(result)
	if err != nil {
		return nil, &hostrpc.RPCError{Code: -32603, Message: "failed to marshal response"}
	}
	return probeResult{PayloadBase64: base64.StdEncoding.EncodeToString(encoded)}, nil
}
