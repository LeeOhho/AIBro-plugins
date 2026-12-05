package main

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"os"
	"sync"
	"time"

	gatewayv1 "aibro.plugins/api-quota/gen/aibro/gateway/v1"
	"aibro.plugins/api-quota/internal/config"
	"aibro.plugins/api-quota/internal/probe"
	"google.golang.org/protobuf/proto"
)

const (
	pluginID        = "com.aibro.plugin.api-quota"
	pluginVersion   = "1.0.0"
	protocolVersion = 1
	maxFrameBytes   = 4 << 20
)

type rpcRequest struct {
	JSONRPC string          `json:"jsonrpc"`
	ID      string          `json:"id,omitempty"`
	Method  string          `json:"method"`
	Params  json.RawMessage `json:"params,omitempty"`
}

type rpcError struct {
	Code    int    `json:"code"`
	Message string `json:"message"`
}

type rpcResponse struct {
	JSONRPC string    `json:"jsonrpc"`
	ID      string    `json:"id"`
	Result  any       `json:"result,omitempty"`
	Error   *rpcError `json:"error,omitempty"`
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

type probeParams struct {
	PayloadBase64 string `json:"payloadBase64"`
}

type probeResult struct {
	PayloadBase64 string `json:"payloadBase64"`
}

type writer struct {
	mu  sync.Mutex
	out io.Writer
}

func (w *writer) send(resp rpcResponse) {
	data, err := json.Marshal(resp)
	if err != nil {
		return
	}
	data = append(data, '\n')
	w.mu.Lock()
	defer w.mu.Unlock()
	_, _ = w.out.Write(data)
}

func main() {
	svc := probe.NewService()
	out := &writer{out: os.Stdout}

	rootCtx, rootCancel := context.WithCancel(context.Background())
	defer rootCancel()

	var inflightMu sync.Mutex
	inflight := make(map[string]context.CancelFunc)
	var wg sync.WaitGroup

	scanner := bufio.NewScanner(os.Stdin)
	scanner.Buffer(make([]byte, 64*1024), maxFrameBytes)

	for scanner.Scan() {
		line := scanner.Bytes()
		if len(line) == 0 {
			continue
		}
		var req rpcRequest
		if err := json.Unmarshal(line, &req); err != nil {
			continue
		}
		switch req.Method {
		case "plugin.shutdown":
			rootCancel()
			wg.Wait()
			os.Exit(0)
		case "plugin.cancel":
			var p cancelParams
			if json.Unmarshal(req.Params, &p) == nil && p.RequestID != "" {
				inflightMu.Lock()
				if cancel, ok := inflight[p.RequestID]; ok {
					cancel()
				}
				inflightMu.Unlock()
			}
		case "plugin.handshake":
			if req.ID == "" {
				continue
			}
			out.send(rpcResponse{
				JSONRPC: "2.0",
				ID:      req.ID,
				Result: handshakeResult{
					ProtocolVersion: protocolVersion,
					PluginID:        pluginID,
					PluginVersion:   pluginVersion,
					Capabilities:    []string{"quota.provider", "provider.catalog", "provider.invocation"},
				},
			})
		case "plugin.health":
			if req.ID == "" {
				continue
			}
			out.send(rpcResponse{JSONRPC: "2.0", ID: req.ID, Result: map[string]bool{"ok": true}})
		case "api.probe":
			if req.ID == "" {
				continue
			}
			reqID := req.ID
			rawParams := append([]byte(nil), req.Params...)
			ctx, cancel := context.WithTimeout(rootCtx, 25*time.Second)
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
				resp := handleProbe(ctx, svc, rawParams)
				resp.ID = reqID
				out.send(resp)
			}()
		default:
			if req.ID == "" {
				continue
			}
			out.send(rpcResponse{
				JSONRPC: "2.0",
				ID:      req.ID,
				Error:   &rpcError{Code: -32601, Message: "unsupported method: " + req.Method},
			})
		}
	}

	rootCancel()
	wg.Wait()
}

func handleProbe(ctx context.Context, svc *probe.Service, rawParams []byte) rpcResponse {
	var params probeParams
	if err := json.Unmarshal(rawParams, &params); err != nil || params.PayloadBase64 == "" {
		return rpcResponse{JSONRPC: "2.0", Error: &rpcError{Code: -32602, Message: "invalid probe params"}}
	}
	wireBytes, err := base64.StdEncoding.DecodeString(params.PayloadBase64)
	if err != nil {
		return rpcResponse{JSONRPC: "2.0", Error: &rpcError{Code: -32602, Message: "invalid base64 payload"}}
	}
	protoReq := &gatewayv1.ProbeSourceRequest{}
	if err := proto.Unmarshal(wireBytes, protoReq); err != nil {
		return rpcResponse{JSONRPC: "2.0", Error: &rpcError{Code: -32602, Message: "invalid protobuf request"}}
	}
	source, err := config.ProbeSourceFromProto(protoReq.GetSource())
	if err != nil {
		return rpcResponse{JSONRPC: "2.0", Error: &rpcError{Code: -32001, Message: "invalid_probe_source: " + err.Error()}}
	}
	var result *gatewayv1.ProbeSourceResponse
	if protoReq.GetTestInference() {
		result = svc.VerifyInvocation(ctx, source)
	} else {
		result = svc.ProbeWithQuotaHint(ctx, source, protoReq.GetIncludeQuota(), protoReq.GetQuotaHint())
	}
	encoded, err := proto.Marshal(result)
	if err != nil {
		return rpcResponse{JSONRPC: "2.0", Error: &rpcError{Code: -32603, Message: "failed to marshal response"}}
	}
	return rpcResponse{
		JSONRPC: "2.0",
		Result:  probeResult{PayloadBase64: base64.StdEncoding.EncodeToString(encoded)},
	}
}
