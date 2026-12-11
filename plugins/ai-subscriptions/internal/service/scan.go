package service

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"fmt"
	"slices"
	"strings"
	"sync"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/endpoint"
	"aibro.plugins/ai-subscriptions/internal/localsubs"
	"aibro.plugins/ai-subscriptions/internal/store"
)

const (
	scanSessionTTL       = 15 * time.Minute
	scanInitialProbeWait = 1200 * time.Millisecond
)

// LocalAPIScanner abstracts read-only discovery of custom API URLs and keys across local AI tools.
type LocalAPIScanner interface {
	ScanLocalAPIs(ctx context.Context) []localsubs.DiscoveredAPIURL
}

type scanKeyCandidate struct {
	KeyID          string
	RawKey         string // strictly in-memory only; never written to UI, logs, or host.storage
	MaskedHint     string
	Sources        []string
	ProtocolHint   string
	SuggestedModel string

	AlreadyImported         bool
	ExistingCredID          string
	SharedCoveredByExisting bool // account-scoped key whose balance matches an already-imported key under the same URL
	SharedDuplicateInScan   bool // duplicate key for the same shared account on a brand-new URL
	DifferentAccountBalance bool // account-scoped key whose balance differs from existing imported key(s)

	ProbeState       string // probing | done
	Reachable        bool
	ConnectionError  string
	Models           []string
	SelectedModel    string
	Quotas           []store.QuotaItem
	QuotaScope       string // "" | account | key
	QuotaError       string
	QuotaUnsupported bool
	QuotaNotEntitled bool
	LastCheckedAt    string
}

type scanURLCandidate struct {
	CandidateID                 string
	BaseURL                     string
	Protocol                    string
	Sources                     []string
	SuggestedNames              []string
	Keys                        []scanKeyCandidate
	ExistingProviderID          string
	ExistingProviderName        string
	ExistingProviderAggregation string
	ExistingQuotas              [][]store.QuotaItem
}

type scanSession struct {
	ID          string
	ScannedAt   time.Time
	ExpiresAt   time.Time
	Probing     bool
	Candidates  []scanURLCandidate
	cancelProbe context.CancelFunc
}

func cloneScanSessionForRender(s *scanSession) *scanSession {
	if s == nil {
		return nil
	}
	cp := &scanSession{
		ID:         s.ID,
		ScannedAt:  s.ScannedAt,
		ExpiresAt:  s.ExpiresAt,
		Probing:    s.Probing,
		Candidates: make([]scanURLCandidate, len(s.Candidates)),
	}
	for i, c := range s.Candidates {
		cCopy := c
		cCopy.Sources = append([]string(nil), c.Sources...)
		cCopy.SuggestedNames = append([]string(nil), c.SuggestedNames...)
		cCopy.ExistingQuotas = make([][]store.QuotaItem, len(c.ExistingQuotas))
		for ei, eq := range c.ExistingQuotas {
			cCopy.ExistingQuotas[ei] = append([]store.QuotaItem(nil), eq...)
		}
		cCopy.Keys = make([]scanKeyCandidate, len(c.Keys))
		for j, k := range c.Keys {
			kCopy := k
			// Strip RawKey from render snapshots so plaintext secrets can never leak to presenter code.
			kCopy.RawKey = ""
			kCopy.Sources = append([]string(nil), k.Sources...)
			kCopy.Models = append([]string(nil), k.Models...)
			kCopy.Quotas = append([]store.QuotaItem(nil), k.Quotas...)
			cCopy.Keys[j] = kCopy
		}
		cp.Candidates[i] = cCopy
	}
	return cp
}

func scanCandidateIDForURL(baseURL string) string {
	sum := sha256.Sum256([]byte(baseURL))
	return "scan-" + hex.EncodeToString(sum[:6])
}

func (c scanURLCandidate) newKeyCount() int {
	n := 0
	for _, k := range c.Keys {
		if !k.AlreadyImported && !k.SharedCoveredByExisting {
			n++
		}
	}
	return n
}

func (c scanURLCandidate) importableKeyCount() int {
	n := 0
	for _, k := range c.Keys {
		if !k.AlreadyImported && !k.SharedCoveredByExisting && !k.SharedDuplicateInScan {
			n++
		}
	}
	return n
}

func (c scanURLCandidate) hasPendingImport() bool {
	return c.newKeyCount() > 0
}

func (c scanURLCandidate) isAccountSharedScope() bool {
	switch c.ExistingProviderAggregation {
	case store.QuotaAggShared:
		return true
	case store.QuotaAggSum:
		return false
	}
	if store.InferQuotaScopeFromURL(c.BaseURL) == store.QuotaScopeAccount {
		return true
	}
	hasAccount := false
	hasKey := false
	for _, k := range c.Keys {
		switch k.QuotaScope {
		case store.QuotaScopeAccount:
			hasAccount = true
		case store.QuotaScopeKey:
			hasKey = true
		}
	}
	return hasAccount && !hasKey
}

func refreshCandidateSharedStatus(c *scanURLCandidate) {
	if c == nil {
		return
	}
	shared := c.isAccountSharedScope()
	for i := range c.Keys {
		c.Keys[i].SharedCoveredByExisting = false
		c.Keys[i].SharedDuplicateInScan = false
		c.Keys[i].DifferentAccountBalance = false
	}
	if !shared {
		return
	}

	if c.ExistingProviderID != "" {
		// Compare against all cached quotas of already-imported keys under this URL.
		existingSets := make([][]store.QuotaItem, 0, len(c.ExistingQuotas)+len(c.Keys))
		existingSets = append(existingSets, c.ExistingQuotas...)
		for _, k := range c.Keys {
			if k.AlreadyImported && len(k.Quotas) > 0 {
				existingSets = append(existingSets, k.Quotas)
			}
		}
		if len(existingSets) == 0 {
			return
		}
		for i := range c.Keys {
			k := &c.Keys[i]
			if k.AlreadyImported || k.ProbeState != "done" || len(k.Quotas) == 0 {
				continue
			}
			matched := false
			for _, eq := range existingSets {
				if quotasLookSameAccount(k.Quotas, eq) {
					matched = true
					break
				}
			}
			if matched {
				k.SharedCoveredByExisting = true
				k.RawKey = ""
			} else {
				k.DifferentAccountBalance = true
			}
		}
		return
	}

	// Brand-new account-scoped URL: if multiple discovered keys report the exact same shared
	// account balance, keep the first key as representative and flag subsequent ones as shared duplicates.
	var seenShared [][]store.QuotaItem
	for i := range c.Keys {
		k := &c.Keys[i]
		if k.AlreadyImported || k.ProbeState != "done" || len(k.Quotas) == 0 {
			continue
		}
		dup := false
		for _, prev := range seenShared {
			if quotasLookSameAccount(k.Quotas, prev) {
				dup = true
				break
			}
		}
		if dup {
			k.SharedDuplicateInScan = true
		} else {
			seenShared = append(seenShared, k.Quotas)
		}
	}
}

// clearScanSessionLocked cancels any in-flight scan probes and wipes all ephemeral raw keys from memory.
func (e *Engine) clearScanSessionLocked() {
	if e.scanSession == nil {
		return
	}
	if e.scanSession.cancelProbe != nil {
		e.scanSession.cancelProbe()
	}
	for i := range e.scanSession.Candidates {
		for j := range e.scanSession.Candidates[i].Keys {
			e.scanSession.Candidates[i].Keys[j].RawKey = ""
		}
	}
	e.scanSession = nil
}

// handleScanLocalAPIs executes a user-initiated read-only scan of local AI tools, deduplicates
// against both cross-tool hits and already-configured user URLs/keys, and starts live read-only
// quota probes so the scan page presents URL, masked Key, and read quota together.
func (e *Engine) handleScanLocalAPIs(ctx context.Context) {
	e.mu.RLock()
	scanner := e.localAPIScanner
	providers := append([]store.ProviderRecord(nil), e.state.Providers...)
	prober := e.prober
	e.mu.RUnlock()

	var discovered []localsubs.DiscoveredAPIURL
	if scanner != nil {
		for _, candidate := range scanner.ScanLocalAPIs(ctx) {
			if _, err := endpoint.Parse(candidate.BaseURL); err == nil {
				discovered = append(discovered, candidate)
			}
		}
	}

	// Build canonical URL index over user's existing configured providers.
	existingByURL := make(map[string]store.ProviderRecord, len(providers))
	for _, p := range providers {
		canon := store.CanonicalURL(p.BaseURL)
		if canon != "" {
			if _, exists := existingByURL[canon]; !exists {
				existingByURL[canon] = p
			}
		}
	}

	// Load vault keys ONLY for existing providers that share a canonical URL with discovered candidates,
	// so identical keys under the same URL are strictly deduplicated.
	type existingCredMatch struct {
		cred store.CredentialRecord
	}
	existingKeyLookup := make(map[string]map[string]existingCredMatch) // providerID -> rawKey -> cred
	for _, d := range discovered {
		ep, matched := existingByURL[d.BaseURL]
		if !matched {
			continue
		}
		if _, loaded := existingKeyLookup[ep.ID]; loaded {
			continue
		}
		secrets, err := store.LoadProviderSecrets(ctx, e.host, ep.ID)
		if err != nil {
			continue
		}
		credByID := make(map[string]store.CredentialRecord, len(ep.Credentials))
		for _, c := range ep.Credentials {
			credByID[c.ID] = c
		}
		keyMap := make(map[string]existingCredMatch, len(secrets))
		for cid, rawKey := range secrets {
			if c, ok := credByID[cid]; ok {
				keyMap[rawKey] = existingCredMatch{cred: c}
			} else if strings.TrimSpace(rawKey) != "" {
				keyMap[rawKey] = existingCredMatch{cred: store.CredentialRecord{ID: cid, MaskedHint: store.MaskAPIKey(rawKey)}}
			}
		}
		existingKeyLookup[ep.ID] = keyMap
	}

	now := e.now()
	candidates := make([]scanURLCandidate, 0, len(discovered))
	type probeTarget struct {
		candidateID string
		keyID       string
		baseURL     string
		protocol    string
		rawKey      string
		model       string
	}
	var toProbe []probeTarget

	for _, d := range discovered {
		cid := scanCandidateIDForURL(d.BaseURL)
		cand := scanURLCandidate{
			CandidateID:    cid,
			BaseURL:        d.BaseURL,
			Protocol:       d.Protocol,
			Sources:        append([]string(nil), d.Sources...),
			SuggestedNames: append([]string(nil), d.SuggestedNames...),
			Keys:           make([]scanKeyCandidate, 0, len(d.Keys)),
		}
		ep, hasExisting := existingByURL[d.BaseURL]
		var existingKeys map[string]existingCredMatch
		if hasExisting {
			cand.ExistingProviderID = ep.ID
			cand.ExistingProviderName = ep.Name
			cand.ExistingProviderAggregation = ep.QuotaAggregation
			for _, ec := range ep.Credentials {
				if ec.Enabled && len(ec.Quotas) > 0 {
					cand.ExistingQuotas = append(cand.ExistingQuotas, append([]store.QuotaItem(nil), ec.Quotas...))
				}
			}
			existingKeys = existingKeyLookup[ep.ID]
		}

		for idx, k := range d.Keys {
			keyID := fmt.Sprintf("%s-k%d", cid, idx+1)
			kc := scanKeyCandidate{
				KeyID:          keyID,
				RawKey:         k.RawKey,
				MaskedHint:     k.MaskedHint,
				Sources:        append([]string(nil), k.Sources...),
				ProtocolHint:   k.ProtocolHint,
				SuggestedModel: k.SuggestedModel,
			}
			if match, exists := existingKeys[k.RawKey]; exists {
				kc.AlreadyImported = true
				kc.RawKey = "" // never retain raw key when already imported
				kc.ExistingCredID = match.cred.ID
				kc.ProbeState = "done"
				kc.Reachable = match.cred.ConnectionState == "connected"
				kc.ConnectionError = match.cred.ConnectionError
				kc.Models = append([]string(nil), match.cred.Models...)
				kc.SelectedModel = match.cred.SelectedModel
				kc.Quotas = append([]store.QuotaItem(nil), match.cred.Quotas...)
				kc.QuotaScope = emptyFallback(match.cred.QuotaScope, store.InferQuotaScopeFromURL(d.BaseURL))
				kc.QuotaError = match.cred.QuotaError
				kc.QuotaUnsupported = match.cred.QuotaUnsupported
				kc.QuotaNotEntitled = match.cred.QuotaNotEntitled
				kc.LastCheckedAt = match.cred.LastCheckedAt
			} else if prober != nil {
				kc.ProbeState = "probing"
				kc.QuotaScope = store.InferQuotaScopeFromURL(d.BaseURL)
				proto := d.Protocol
				if k.ProtocolHint != "" {
					proto = k.ProtocolHint
				}
				toProbe = append(toProbe, probeTarget{
					candidateID: cid,
					keyID:       keyID,
					baseURL:     d.BaseURL,
					protocol:    proto,
					rawKey:      k.RawKey,
					model:       k.SuggestedModel,
				})
			} else {
				kc.ProbeState = "done"
				kc.QuotaScope = store.InferQuotaScopeFromURL(d.BaseURL)
			}
			cand.Keys = append(cand.Keys, kc)
		}
		refreshCandidateSharedStatus(&cand)
		candidates = append(candidates, cand)
	}

	e.mu.RLock()
	parentCtx := e.rootCtx
	e.mu.RUnlock()
	if parentCtx == nil {
		parentCtx = context.Background()
	}
	probeCtx, cancelProbe := context.WithCancel(parentCtx)

	sessionID := store.NewID()
	sess := &scanSession{
		ID:          sessionID,
		ScannedAt:   now,
		ExpiresAt:   now.Add(scanSessionTTL),
		Probing:     len(toProbe) > 0,
		Candidates:  candidates,
		cancelProbe: cancelProbe,
	}

	e.mu.Lock()
	e.clearScanSessionLocked()
	e.editingTarget = nil
	e.banner = nil
	e.scanSession = sess
	e.mu.Unlock()

	if len(toProbe) == 0 {
		return
	}

	allDone := make(chan struct{})
	e.wg.Add(1)
	go func() {
		defer e.wg.Done()
		defer close(allDone)

		sem := make(chan struct{}, 4)
		var pwg sync.WaitGroup
		for _, target := range toProbe {
			pwg.Add(1)
			go func(t probeTarget) {
				defer pwg.Done()
				select {
				case sem <- struct{}{}:
					defer func() { <-sem }()
				case <-probeCtx.Done():
					return
				}

				parsedURL, err := endpoint.Parse(t.baseURL)
				if err != nil {
					e.applyScanProbeResult(sessionID, t.candidateID, t.keyID, nil, apiAddressMessage(err, e.isEnglish()))
					return
				}
				src := config.Source{
					ID:            t.keyID,
					DisplayName:   hostDisplayName(t.baseURL),
					BaseURL:       parsedURL,
					APIKey:        t.rawKey,
					UpstreamModel: t.model,
					Protocol:      toConfigProtocol(t.protocol),
				}
				callCtx, cancel := context.WithTimeout(probeCtx, 10*time.Second)
				resp := prober.ProbeWithQuotaHint(callCtx, src, true, nil)
				cancel()

				if probeCtx.Err() != nil {
					return
				}
				e.applyScanProbeResult(sessionID, t.candidateID, t.keyID, resp, "")
			}(target)
		}
		pwg.Wait()

		e.mu.Lock()
		if e.scanSession != nil && e.scanSession.ID == sessionID {
			e.scanSession.Probing = false
		}
		e.mu.Unlock()
		e.pushPageOnly()
	}()

	// Wait briefly so fast endpoints already show live quotas on the initial scan render,
	// while slow endpoints stream in asynchronously via host.ui.invalidate.
	select {
	case <-allDone:
	case <-ctx.Done():
	case <-time.After(scanInitialProbeWait):
	}
}

func (e *Engine) applyScanProbeResult(
	sessionID string,
	candidateID string,
	keyID string,
	resp *gatewayv1.ProbeSourceResponse,
	fallbackErr string,
) {
	nowISO := e.now().UTC().Format(time.RFC3339)

	e.mu.Lock()
	if e.scanSession == nil || e.scanSession.ID != sessionID {
		e.mu.Unlock()
		return
	}
	updated := false
	for i := range e.scanSession.Candidates {
		if e.scanSession.Candidates[i].CandidateID != candidateID {
			continue
		}
		if resp.GetErrorCode() == string(endpoint.Local) || resp.GetQuotaErrorCode() == string(endpoint.Local) {
			// Resolution found a local peer after this candidate passed URL validation.
			e.scanSession.Candidates = slices.Delete(e.scanSession.Candidates, i, i+1)
			updated = true
			break
		}
		for j := range e.scanSession.Candidates[i].Keys {
			k := &e.scanSession.Candidates[i].Keys[j]
			if k.KeyID != keyID {
				continue
			}
			k.ProbeState = "done"
			k.LastCheckedAt = nowISO
			if resp == nil {
				k.Reachable = false
				k.ConnectionError = emptyFallback(fallbackErr, "无法读取服务状态")
			} else {
				if resp.GetReachable() {
					k.Reachable = true
					k.ConnectionError = ""
					k.Models = append([]string(nil), resp.GetModels()...)
					if k.SelectedModel == "" {
						if k.SuggestedModel != "" {
							k.SelectedModel = k.SuggestedModel
						} else if len(k.Models) > 0 {
							k.SelectedModel = k.Models[0]
						}
					}
				} else {
					k.Reachable = false
					k.ConnectionError = formatProbeError(resp.GetErrorCode(), resp.GetErrorMessage())
				}
				if len(resp.GetQuota()) > 0 {
					k.Quotas = convertProtoQuotas(resp.GetQuota())
					k.QuotaScope = quotaScopeFromProbe(e.scanSession.Candidates[i].BaseURL, resp.GetQuotaBackend(), resp.GetQuotaEndpointPath())
					k.QuotaError = ""
					k.QuotaUnsupported = false
					k.QuotaNotEntitled = false
				} else if code := resp.GetQuotaErrorCode(); code != "" {
					k.Quotas = nil
					k.QuotaUnsupported = code == "quota_unsupported" || code == "unsupported"
					k.QuotaNotEntitled = code == "quota_not_entitled"
					if k.QuotaUnsupported || k.QuotaNotEntitled {
						k.QuotaError = ""
					} else {
						k.QuotaError = formatProbeError(code, resp.GetQuotaErrorMessage())
					}
				}
			}
			refreshCandidateSharedStatus(&e.scanSession.Candidates[i])
			updated = true
			break
		}
		break
	}
	e.mu.Unlock()

	if updated {
		e.pushPageProgress()
	}
}

func (e *Engine) handleScanClose() {
	e.mu.Lock()
	e.clearScanSessionLocked()
	e.banner = nil
	e.mu.Unlock()
}

// handleScanImportURL imports a single URL candidate from the active scan session under a
// user-specified name. Strictly requires explicit naming for every new URL and deduplicates
// against existing vault keys before writing to host AES-GCM secrets.
func (e *Engine) handleScanImportURL(ctx context.Context, candidateID string, values map[string]any) {
	en := e.isEnglish()
	nameRaw := stringField(values, "name")
	name, err := store.ValidateProviderName(nameRaw)
	if err != nil {
		e.setBanner(&statusBanner{
			Title:   tr(en, "请先指定名称", "Name Required"),
			Message: tr(en, "请为该 API 地址输入自定义名称后再导入。", "Please enter a custom name for this API URL before importing."),
			Tone:    "warning",
		})
		return
	}

	e.mu.RLock()
	sess := e.scanSession
	if sess == nil || e.now().After(sess.ExpiresAt) {
		e.mu.RUnlock()
		e.mu.Lock()
		e.clearScanSessionLocked()
		e.mu.Unlock()
		e.setBanner(&statusBanner{
			Title:   tr(en, "扫描结果已过期", "Scan Session Expired"),
			Message: tr(en, "请点击「重新扫描」再次读取本机工具配置。", "Please click Rescan to read local tool configurations again."),
			Tone:    "warning",
		})
		return
	}
	var candCopy *scanURLCandidate
	for _, c := range sess.Candidates {
		if c.CandidateID == candidateID {
			cp := c
			cp.Keys = append([]scanKeyCandidate(nil), c.Keys...)
			candCopy = &cp
			break
		}
	}
	existingIdx := -1
	var existingProvider store.ProviderRecord
	if candCopy != nil {
		existingIdx = e.state.FindProviderByCanonicalURL(candCopy.BaseURL)
		if existingIdx >= 0 {
			existingProvider = e.state.Providers[existingIdx]
		}
	}
	totalKeys := e.state.TotalCredentialCount()
	providerCount := len(e.state.Providers)
	e.mu.RUnlock()

	if candCopy == nil {
		e.setBanner(&statusBanner{
			Title:   tr(en, "未找到待导入项", "Candidate Not Found"),
			Message: tr(en, "请重新扫描后重试。", "Please rescan and try again."),
			Tone:    "warning",
		})
		return
	}

	// Collect unimported keys from the scan candidate (deduplicated; skip redundant shared-account keys).
	var pendingKeys []scanKeyCandidate
	seenRaw := make(map[string]struct{})
	hasDistinctAccountMerge := false
	for _, k := range candCopy.Keys {
		if k.AlreadyImported || k.SharedCoveredByExisting || k.SharedDuplicateInScan || strings.TrimSpace(k.RawKey) == "" {
			continue
		}
		if _, dup := seenRaw[k.RawKey]; dup {
			continue
		}
		seenRaw[k.RawKey] = struct{}{}
		if k.DifferentAccountBalance {
			hasDistinctAccountMerge = true
		}
		pendingKeys = append(pendingKeys, k)
	}
	if len(pendingKeys) == 0 {
		e.setBanner(&statusBanner{
			Title:   tr(en, "无需重复导入", "Already Imported"),
			Message: tr(en, "该地址下的 Key 均已接入。", "All keys under this URL are already imported."),
			Tone:    "neutral",
		})
		return
	}

	nowISO := e.now().UTC().Format(time.RFC3339)

	// Merge into existing provider when canonical URL already exists in user state.
	if existingIdx >= 0 {
		existingSecrets, err := store.LoadProviderSecrets(ctx, e.host, existingProvider.ID)
		if err != nil {
			e.setBanner(&statusBanner{
				Title:   tr(en, "读取凭据失败", "Failed to Load Credentials"),
				Message: err.Error(),
				Tone:    "critical",
			})
			return
		}
		existingVals := make(map[string]struct{}, len(existingSecrets))
		for _, v := range existingSecrets {
			existingVals[v] = struct{}{}
		}
		var uniqueNew []scanKeyCandidate
		for _, k := range pendingKeys {
			if _, exists := existingVals[k.RawKey]; exists {
				continue
			}
			uniqueNew = append(uniqueNew, k)
		}
		if len(uniqueNew) == 0 {
			e.markScanCandidateImported(candidateID, existingProvider.ID, name)
			e.setBanner(&statusBanner{
				Title:   tr(en, "已去重跳过", "Already Present"),
				Message: tr(en, fmt.Sprintf("「%s」已包含相同 Key。", existingProvider.Name), fmt.Sprintf("%s already contains these keys.", existingProvider.Name)),
				Tone:    "neutral",
			})
			return
		}
		if len(existingProvider.Credentials)+len(uniqueNew) > store.MaxKeysPerProvider {
			e.setBanner(&statusBanner{
				Title:   tr(en, "超出单服务上限", "Key Limit Reached"),
				Message: tr(en, fmt.Sprintf("「%s」最多保存 %d 把 Key。", existingProvider.Name, store.MaxKeysPerProvider), fmt.Sprintf("%s allows up to %d keys.", existingProvider.Name, store.MaxKeysPerProvider)),
				Tone:    "warning",
			})
			return
		}
		if totalKeys+len(uniqueNew) > store.MaxTotalKeys {
			e.setBanner(&statusBanner{
				Title:   tr(en, "Key 总数超出上限", "Total Key Limit Reached"),
				Message: tr(en, fmt.Sprintf("全部服务最多保存 %d 把 Key。", store.MaxTotalKeys), fmt.Sprintf("Up to %d keys total are supported.", store.MaxTotalKeys)),
				Tone:    "warning",
			})
			return
		}

		nextNum := store.NextKeyNumber(existingProvider.Credentials)
		updatedSecrets := make(map[string]string, len(existingSecrets)+len(uniqueNew))
		for k, v := range existingSecrets {
			updatedSecrets[k] = v
		}
		newCreds := make([]store.CredentialRecord, 0, len(uniqueNew))
		var needProbe []store.CredentialRecord
		for i, k := range uniqueNew {
			cid := store.NewID()
			rec := buildCredentialFromScanCandidate(cid, fmt.Sprintf("Key %d", nextNum+i), k)
			newCreds = append(newCreds, rec)
			updatedSecrets[cid] = k.RawKey
			if k.ProbeState != "done" {
				needProbe = append(needProbe, rec)
			}
		}

		if err := store.SaveProviderSecrets(ctx, e.host, existingProvider.ID, updatedSecrets); err != nil {
			e.setBanner(&statusBanner{
				Title:   tr(en, "保存凭据失败", "Failed to Save Credentials"),
				Message: err.Error(),
				Tone:    "critical",
			})
			return
		}

		e.mu.Lock()
		pIdx := e.state.FindProviderByID(existingProvider.ID)
		if pIdx < 0 {
			e.mu.Unlock()
			return
		}
		e.state.Providers[pIdx].Name = name
		e.state.Providers[pIdx].Credentials = append(e.state.Providers[pIdx].Credentials, newCreds...)
		e.state.Providers[pIdx].Expanded = true
		if hasDistinctAccountMerge && e.state.Providers[pIdx].QuotaAggregation == store.QuotaAggAuto {
			// User explicitly merged a key with a distinct account balance under an account-scoped URL:
			// switch to sum so both accounts' balances are reflected (still adjustable in Edit Page).
			e.state.Providers[pIdx].QuotaAggregation = store.QuotaAggSum
		}
		snapshot := cloneState(e.state)
		e.mu.Unlock()

		if err := e.saveState(ctx, snapshot); err != nil {
			_ = store.SaveProviderSecrets(ctx, e.host, existingProvider.ID, existingSecrets)
			e.setBanner(&statusBanner{Title: tr(en, "保存配置失败", "Failed to Save"), Message: err.Error(), Tone: "critical"})
			return
		}

		e.markScanCandidateImported(candidateID, existingProvider.ID, name)
		e.setBanner(&statusBanner{
			Title: tr(en, "已合并新 Key", "Keys Merged"),
			Message: tr(
				en,
				fmt.Sprintf("已将 %d 把新 Key 合并至「%s」。", len(newCreds), name),
				fmt.Sprintf("Merged %d new key(s) into %s.", len(newCreds), name),
			),
			Tone: "success",
		})
		e.pushLiveUpdates()

		if len(needProbe) > 0 {
			pid := existingProvider.ID
			e.launchBackground(func(bgCtx context.Context) {
				for _, c := range needProbe {
					e.probeSingleCredential(bgCtx, pid, c.ID, updatedSecrets[c.ID])
				}
			})
		}
		return
	}

	// Brand-new URL provider: create under user's explicit name.
	if providerCount >= store.MaxProviders {
		e.setBanner(&statusBanner{
			Title:   tr(en, "已达服务数量上限", "Service Limit Reached"),
			Message: tr(en, fmt.Sprintf("最多支持 %d 个独立服务。", store.MaxProviders), fmt.Sprintf("Up to %d services are supported.", store.MaxProviders)),
			Tone:    "warning",
		})
		return
	}
	if totalKeys+len(pendingKeys) > store.MaxTotalKeys {
		e.setBanner(&statusBanner{
			Title:   tr(en, "Key 总数超出上限", "Key Limit Reached"),
			Message: tr(en, fmt.Sprintf("全部服务最多保存 %d 把 Key。", store.MaxTotalKeys), fmt.Sprintf("Up to %d keys total are supported.", store.MaxTotalKeys)),
			Tone:    "warning",
		})
		return
	}

	providerID := store.NewID()
	secretMap := make(map[string]string, len(pendingKeys))
	creds := make([]store.CredentialRecord, 0, len(pendingKeys))
	var needProbe []store.CredentialRecord
	for i, k := range pendingKeys {
		cid := store.NewID()
		rec := buildCredentialFromScanCandidate(cid, fmt.Sprintf("Key %d", i+1), k)
		creds = append(creds, rec)
		secretMap[cid] = k.RawKey
		if k.ProbeState != "done" {
			needProbe = append(needProbe, rec)
		}
	}

	if err := store.SaveProviderSecrets(ctx, e.host, providerID, secretMap); err != nil {
		e.setBanner(&statusBanner{
			Title:   tr(en, "保存凭据失败", "Failed to Save Credentials"),
			Message: err.Error(),
			Tone:    "critical",
		})
		return
	}

	proto := candCopy.Protocol
	if proto == "" {
		proto = store.ProtocolOpenAI
	}
	newProvider := store.ProviderRecord{
		ID:          providerID,
		Name:        name,
		BaseURL:     candCopy.BaseURL,
		Protocol:    proto,
		Expanded:    len(creds) > 1,
		CreatedAt:   nowISO,
		Credentials: creds,
	}

	e.mu.Lock()
	e.state.Providers = append(e.state.Providers, newProvider)
	snapshot := cloneState(e.state)
	e.mu.Unlock()

	if err := e.saveState(ctx, snapshot); err != nil {
		_ = store.DeleteProviderSecrets(ctx, e.host, providerID)
		e.mu.Lock()
		if idx := e.state.FindProviderByID(providerID); idx >= 0 {
			e.state.Providers = append(e.state.Providers[:idx], e.state.Providers[idx+1:]...)
		}
		e.mu.Unlock()
		e.setBanner(&statusBanner{Title: tr(en, "保存配置失败", "Failed to Save"), Message: err.Error(), Tone: "critical"})
		return
	}

	e.markScanCandidateImported(candidateID, providerID, name)
	if e.host != nil {
		e.host.Log("info", fmt.Sprintf("从本机扫描导入服务「%s」（%d 把 Key）", name, len(creds)))
	}
	e.setBanner(&statusBanner{
		Title: tr(en, "已导入订阅", "Subscription Imported"),
		Message: tr(
			en,
			fmt.Sprintf("已将「%s」（%d 把 Key）加密存入凭据仓。", name, len(creds)),
			fmt.Sprintf("Imported %s (%d key(s)) into the encrypted vault.", name, len(creds)),
		),
		Tone: "success",
	})
	e.pushLiveUpdates()

	if len(needProbe) > 0 {
		e.launchBackground(func(bgCtx context.Context) {
			for _, c := range needProbe {
				e.probeSingleCredential(bgCtx, providerID, c.ID, secretMap[c.ID])
			}
		})
	}
}

func buildCredentialFromScanCandidate(credID, label string, k scanKeyCandidate) store.CredentialRecord {
	rec := store.CredentialRecord{
		ID:              credID,
		Label:           label,
		MaskedHint:      k.MaskedHint,
		Enabled:         true,
		SelectedModel:   emptyFallback(k.SelectedModel, k.SuggestedModel),
		ConnectionState: "untested",
	}
	if k.ProbeState == "done" {
		rec.LastCheckedAt = k.LastCheckedAt
		if k.Reachable {
			rec.ConnectionState = "connected"
			rec.Models = append([]string(nil), k.Models...)
		} else if k.ConnectionError != "" {
			rec.ConnectionState = "failed"
			rec.ConnectionError = k.ConnectionError
		}
		if len(k.Quotas) > 0 {
			rec.Quotas = append([]store.QuotaItem(nil), k.Quotas...)
			rec.QuotaScope = k.QuotaScope
			if frac := fractionFromQuota(rec.Quotas); frac != nil {
				rec.History = store.AppendHistory(nil, *frac)
			}
		} else {
			rec.QuotaError = k.QuotaError
			rec.QuotaUnsupported = k.QuotaUnsupported
			rec.QuotaNotEntitled = k.QuotaNotEntitled
		}
	}
	return rec
}

func (e *Engine) markScanCandidateImported(candidateID, providerID, providerName string) {
	e.mu.Lock()
	defer e.mu.Unlock()
	if e.scanSession == nil {
		return
	}
	for i := range e.scanSession.Candidates {
		if e.scanSession.Candidates[i].CandidateID != candidateID {
			continue
		}
		e.scanSession.Candidates[i].ExistingProviderID = providerID
		e.scanSession.Candidates[i].ExistingProviderName = providerName
		for j := range e.scanSession.Candidates[i].Keys {
			if e.scanSession.Candidates[i].Keys[j].SharedDuplicateInScan {
				e.scanSession.Candidates[i].Keys[j].SharedCoveredByExisting = true
				e.scanSession.Candidates[i].Keys[j].SharedDuplicateInScan = false
			} else if !e.scanSession.Candidates[i].Keys[j].SharedCoveredByExisting {
				e.scanSession.Candidates[i].Keys[j].AlreadyImported = true
			}
			e.scanSession.Candidates[i].Keys[j].RawKey = ""
		}
		break
	}
}

// MARK: - Declarative Scan Results Page (`page.render` when scanSession != nil)

func renderScanResultsPage(
	sess *scanSession,
	bannerCopy *statusBanner,
	supportsActivity bool,
	en bool,
) PageDocument {
	backAction := UIAction{
		ID:          "scan.close",
		Title:       tr(en, "返回", "Back"),
		SystemImage: "chevron.left",
		Style:       "secondary",
	}
	rescanAction := UIAction{
		ID:          "scan.localAPIs",
		Title:       tr(en, "重新扫描", "Rescan"),
		SystemImage: "arrow.clockwise",
		Style:       "secondary",
	}

	var blocks []UIBlock
	if bannerCopy != nil {
		blocks = append(blocks, UIBlock{
			Type:    "callout",
			ID:      "status-banner",
			Title:   bannerCopy.Title,
			Message: bannerCopy.Message,
			Tone:    bannerCopy.Tone,
			Action: &UIAction{
				ID:    "banner.dismiss",
				Title: tr(en, "知道了", "Dismiss"),
				Style: "quiet",
			},
		})
	}

	var pending []scanURLCandidate
	var imported []scanURLCandidate
	for _, c := range sess.Candidates {
		if c.hasPendingImport() {
			pending = append(pending, c)
		} else {
			imported = append(imported, c)
		}
	}

	if len(sess.Candidates) == 0 {
		blocks = append(blocks, UIBlock{
			Type:        "empty",
			ID:          "scan-empty",
			SystemImage: "magnifyingglass",
			Title:       tr(en, "未发现可导入的本机 API", "No Local APIs Found"),
			Message: tr(
				en,
				"已只读扫描 ZCode、WorkBuddy、DSH、MiniMax Code、Hermes、Claude Code、Codex、OpenCode、Droid 与 Pi，未发现远程自定义 API。",
				"Scanned ZCode, WorkBuddy, DSH, MiniMax Code, Hermes, Claude Code, Codex, OpenCode, Droid, and Pi; no remote custom APIs found.",
			),
			Action: addProviderAction(tr(en, "手动添加 API", "Add API Manually"), "primary", en),
		})
	} else {
		if len(pending) > 0 {
			rows := make([]UIRowItem, 0, len(pending)*3)
			for _, c := range pending {
				rows = append(rows, buildScanCandidateTreeRows(c, true, supportsActivity, en)...)
			}
			blocks = append(blocks, UIBlock{
				Type:   "list",
				ID:     "scan-candidates-pending",
				Title:  tr(en, fmt.Sprintf("待命名导入（%d 个 URL）", len(pending)), fmt.Sprintf("Ready to Name & Import (%d URLs)", len(pending))),
				Layout: "compact",
				Rows:   rows,
			})
		}
		if len(imported) > 0 {
			rows := make([]UIRowItem, 0, len(imported)*3)
			for _, c := range imported {
				rows = append(rows, buildScanCandidateTreeRows(c, false, supportsActivity, en)...)
			}
			blocks = append(blocks, UIBlock{
				Type:   "list",
				ID:     "scan-candidates-imported",
				Title:  tr(en, fmt.Sprintf("已接入（%d 个 URL）", len(imported)), fmt.Sprintf("Already Imported (%d URLs)", len(imported))),
				Layout: "compact",
				Rows:   rows,
			})
		}
	}

	refreshedISO := ""
	if !sess.ScannedAt.IsZero() {
		refreshedISO = sess.ScannedAt.UTC().Format(time.RFC3339)
	}

	subtitle := buildScanSubtitle(sess, len(pending), len(imported), en)

	return PageDocument{
		Title:         tr(en, "扫描本机 API", "Scan Local APIs"),
		Subtitle:      subtitle,
		HeaderActions: []UIAction{backAction, rescanAction},
		Blocks:        blocks,
		RefreshedAt:   refreshedISO,
	}
}

func buildScanSubtitle(sess *scanSession, pendingCount, importedCount int, en bool) string {
	if len(sess.Candidates) == 0 {
		return tr(en, "严格只读扫描 · 零钥匙串", "Read-only scan · zero Keychain")
	}
	var parts []string
	if pendingCount > 0 {
		parts = append(parts, tr(en, fmt.Sprintf("%d 个 URL 待逐个命名", pendingCount), fmt.Sprintf("%d URL(s) to name", pendingCount)))
	}
	if importedCount > 0 {
		parts = append(parts, tr(en, fmt.Sprintf("%d 个已接入", importedCount), fmt.Sprintf("%d imported", importedCount)))
	}
	if sess.Probing {
		parts = append(parts, tr(en, "额度读取中", "Reading quotas"))
	}
	return strings.Join(parts, " · ")
}

func buildScanCandidateTreeRows(c scanURLCandidate, allowImport bool, supportsActivity bool, en bool) []UIRowItem {
	rows := make([]UIRowItem, 0, 1+len(c.Keys))

	quotaText, quotaTone := summarizeScanCandidateQuota(c, en)
	newCount := c.newKeyCount()
	importCount := c.importableKeyCount()
	sharedScope := c.isAccountSharedScope()
	hasSharedCovered := false
	hasSharedDupInScan := false
	hasDiffAccount := false
	anyProbing := false
	for _, k := range c.Keys {
		if k.ProbeState == "probing" {
			anyProbing = true
		}
		if k.SharedCoveredByExisting {
			hasSharedCovered = true
		}
		if k.SharedDuplicateInScan {
			hasSharedDupInScan = true
		}
		if k.DifferentAccountBalance {
			hasDiffAccount = true
		}
	}

	parentTitle := c.BaseURL
	parentSym := "globe"
	var subParts []string
	if c.ExistingProviderID != "" {
		parentSym = "link.badge.plus"
		if allowImport {
			if hasDiffAccount {
				subParts = append(subParts, tr(en, fmt.Sprintf("已接入为「%s」· 新增 %d 把不同余额 Key（疑似另一账号）", c.ExistingProviderName, newCount), fmt.Sprintf("Imported as %s · +%d key(s) with different balance", c.ExistingProviderName, newCount)))
			} else {
				subParts = append(subParts, tr(en, fmt.Sprintf("已接入为「%s」· 新增 %d 把 Key", c.ExistingProviderName, newCount), fmt.Sprintf("Imported as %s · +%d new key(s)", c.ExistingProviderName, newCount)))
			}
		} else {
			parentSym = "checkmark.circle"
			parentTitle = fmt.Sprintf("%s · %s", c.ExistingProviderName, c.BaseURL)
			if hasSharedCovered {
				subParts = append(subParts, tr(en, fmt.Sprintf("%d 把 Key · 账号共享额度，无需重复合并", len(c.Keys)), fmt.Sprintf("%d keys · Shared account balance", len(c.Keys))))
			} else {
				subParts = append(subParts, tr(en, fmt.Sprintf("%d 把 Key", len(c.Keys)), fmt.Sprintf("%d key(s)", len(c.Keys))))
			}
		}
	} else {
		if sharedScope && hasSharedDupInScan {
			subParts = append(subParts, tr(en, fmt.Sprintf("%d 把 Key · 账号共享额度（将导入 %d 把）", len(c.Keys), importCount), fmt.Sprintf("%d keys · Shared account (imports %d)", len(c.Keys), importCount)))
		} else {
			subParts = append(subParts, tr(en, fmt.Sprintf("%d 把 Key", len(c.Keys)), fmt.Sprintf("%d key(s)", len(c.Keys))))
		}
		if len(c.SuggestedNames) > 0 {
			subParts = append(subParts, tr(en, "工具参考名："+c.SuggestedNames[0], "Tool label: "+c.SuggestedNames[0]))
		}
	}

	parentBadge := ""
	parentBadgeTone := quotaTone
	if !allowImport {
		if hasSharedCovered {
			parentBadge = tr(en, "已覆盖", "Covered")
		} else {
			parentBadge = tr(en, "已接入", "Imported")
		}
		parentBadgeTone = "neutral"
	} else if c.ExistingProviderID != "" {
		if hasDiffAccount {
			parentBadge = tr(en, "疑似另一账号", "Other account")
			parentBadgeTone = "accent"
		} else {
			parentBadge = tr(en, fmt.Sprintf("+%d 新 Key", newCount), fmt.Sprintf("+%d new", newCount))
			parentBadgeTone = "accent"
		}
	} else if sharedScope && len(c.Keys) > 1 {
		parentBadge = tr(en, "共享额度", "Shared")
		parentBadgeTone = "neutral"
	}

	var action *UIAction
	if allowImport {
		action = buildScanImportAction(c, quotaText, en)
	}

	parentState := ""
	if supportsActivity {
		if anyProbing {
			parentState = ActivityRunning
		} else if !allowImport {
			parentState = ActivityDone
		}
	}

	rows = append(rows, UIRowItem{
		ID:          "scan-url-" + c.CandidateID,
		Symbol:      parentSym,
		Title:       parentTitle,
		Subtitle:    strings.Join(subParts, " · "),
		Value:       quotaText,
		Badge:       parentBadge,
		BadgeTone:   emptyFallback(parentBadgeTone, "neutral"),
		Action:      action,
		IndentLevel: intPtr(0),
		State:       parentState,
	})

	for _, k := range c.Keys {
		kQuota, kTone := formatScanKeyQuota(k, en)
		kSrc := strings.Join(k.Sources, "、")
		if en {
			kSrc = strings.Join(k.Sources, ", ")
		}
		var kSub []string
		if kSrc != "" {
			kSub = append(kSub, tr(en, "来自 "+kSrc, "From "+kSrc))
		}
		if k.SharedCoveredByExisting {
			kSub = append(kSub, tr(en, "同账号共享额度，无需重复合并", "Same shared account balance; no merge needed"))
		} else if k.SharedDuplicateInScan {
			kSub = append(kSub, tr(en, "与上方 Key 共享同一账号余额", "Shares balance with key above"))
		} else if k.DifferentAccountBalance {
			kSub = append(kSub, tr(en, "余额与已接入 Key 不同，疑似另一账号", "Different balance from existing key"))
		} else if k.QuotaUnsupported && len(k.Quotas) == 0 {
			if k.Reachable {
				kSub = append(kSub, tr(en, "可用 · 不支持查额", "Reachable · Quota unsupported"))
			} else {
				kSub = append(kSub, tr(en, "不支持查额", "Quota unsupported"))
			}
		} else if k.QuotaNotEntitled && len(k.Quotas) == 0 {
			kSub = append(kSub, tr(en, "未开通查额", "Not entitled"))
		} else if k.ConnectionError != "" && len(k.Quotas) == 0 {
			kSub = append(kSub, k.ConnectionError)
		} else if k.QuotaError != "" && len(k.Quotas) == 0 {
			kSub = append(kSub, k.QuotaError)
		}
		kBadge := ""
		kBadgeTone := kTone
		switch {
		case k.AlreadyImported:
			kBadge = tr(en, "已存在", "Imported")
			kBadgeTone = "neutral"
		case k.SharedCoveredByExisting || k.SharedDuplicateInScan:
			kBadge = tr(en, "同账号共享", "Shared")
			kBadgeTone = "neutral"
		case k.DifferentAccountBalance:
			kBadge = tr(en, "不同余额", "Different")
			kBadgeTone = "accent"
		}
		kState := ""
		if supportsActivity {
			switch {
			case k.ProbeState == "probing":
				kState = ActivityRunning
			case k.AlreadyImported || k.SharedCoveredByExisting || (k.ProbeState == "done" && (len(k.Quotas) > 0 || k.Reachable)):
				kState = ActivityDone
			}
		}
		rows = append(rows, UIRowItem{
			ID:          "scan-key-" + k.KeyID,
			Title:       k.MaskedHint,
			Subtitle:    strings.Join(kSub, " · "),
			Value:       kQuota,
			Badge:       kBadge,
			BadgeTone:   emptyFallback(kBadgeTone, "neutral"),
			IndentLevel: intPtr(1),
			State:       kState,
		})
	}

	return rows
}

func buildScanImportAction(c scanURLCandidate, quotaText string, en bool) *UIAction {
	isMerge := c.ExistingProviderID != ""

	var keyHints []string
	for _, k := range c.Keys {
		if !k.AlreadyImported && !k.SharedCoveredByExisting && !k.SharedDuplicateInScan {
			keyHints = append(keyHints, k.MaskedHint)
		}
	}
	keySummary := strings.Join(keyHints, ", ")
	if len(keyHints) > 3 {
		keySummary = fmt.Sprintf("%s … (%d)", strings.Join(keyHints[:2], ", "), len(keyHints))
	}

	formSubParts := []string{c.BaseURL}
	if keySummary != "" {
		formSubParts = append(formSubParts, "Key: "+keySummary)
	}
	if quotaText != "" && quotaText != "—" {
		formSubParts = append(formSubParts, tr(en, "额度: "+quotaText, "Quota: "+quotaText))
	}

	placeholder := tr(en, "请输入自定义名称，如 云桥、OpenKodo", "Enter a custom name, e.g. MyRelay")
	if len(c.SuggestedNames) > 0 {
		placeholder = tr(
			en,
			fmt.Sprintf("请输入名称（工具参考名：%s）", c.SuggestedNames[0]),
			fmt.Sprintf("Enter name (tool label: %s)", c.SuggestedNames[0]),
		)
	}

	// Strictly require explicit user naming for every new URL (DefaultValue stays empty!).
	// For an already-named existing URL receiving newly discovered keys, prefill its current user name.
	defaultName := ""
	actionTitle := tr(en, "命名导入", "Name & Import")
	formTitle := tr(en, "为该 API 地址命名", "Name This API URL")
	submitTitle := tr(en, "确认导入", "Import")
	if isMerge {
		defaultName = c.ExistingProviderName
		actionTitle = tr(en, "合并新 Key", "Merge Keys")
		formTitle = tr(en, fmt.Sprintf("合并新 Key 至「%s」", c.ExistingProviderName), fmt.Sprintf("Merge New Keys into %s", c.ExistingProviderName))
		submitTitle = tr(en, "确认合并", "Merge")
	}

	return &UIAction{
		ID:          "scan.importURL",
		Title:       actionTitle,
		SystemImage: "square.and.arrow.down",
		Style:       "secondary",
		Payload:     map[string]any{"candidateId": c.CandidateID},
		Form: &UIFormSpec{
			Title:       formTitle,
			Subtitle:    strings.Join(formSubParts, " · "),
			SubmitTitle: submitTitle,
			Fields: []UIFormField{
				{
					Key:          "name",
					Label:        tr(en, "服务名称", "Service Name"),
					Kind:         "text",
					Placeholder:  placeholder,
					DefaultValue: defaultName,
					Required:     true,
				},
			},
		},
	}
}

func formatScanKeyQuota(k scanKeyCandidate, en bool) (string, string) {
	if k.ProbeState == "probing" {
		return tr(en, "读取中…", "Probing…"), "neutral"
	}
	if len(k.Quotas) > 0 {
		frac := fractionFromQuota(k.Quotas)
		return formatQuotaListLocalized(k.Quotas, en), uiToneForFraction(frac)
	}
	switch {
	case k.QuotaNotEntitled:
		return "—", "neutral"
	case k.QuotaUnsupported:
		return "—", "neutral"
	case k.ConnectionError != "":
		return tr(en, "连接异常", "Error"), "warning"
	case k.QuotaError != "":
		return tr(en, "读取失败", "Quota err"), "warning"
	default:
		return "—", "neutral"
	}
}

func summarizeScanCandidateQuota(c scanURLCandidate, en bool) (string, string) {
	if len(c.Keys) == 0 {
		return "—", "neutral"
	}
	if len(c.Keys) == 1 {
		return formatScanKeyQuota(c.Keys[0], en)
	}
	probingCount := 0
	creds := make([]store.CredentialRecord, 0, len(c.Keys))
	for _, k := range c.Keys {
		if k.ProbeState == "probing" {
			probingCount++
			continue
		}
		creds = append(creds, buildCredentialFromScanCandidate(k.KeyID, k.MaskedHint, k))
	}
	if probingCount == len(c.Keys) {
		return tr(en, "读取中…", "Probing…"), "neutral"
	}
	hasDiffAccount := false
	for _, k := range c.Keys {
		if k.DifferentAccountBalance {
			hasDiffAccount = true
			break
		}
	}
	aggMode := c.ExistingProviderAggregation
	if hasDiffAccount && aggMode == store.QuotaAggAuto {
		aggMode = store.QuotaAggSum
	}
	tmp := store.ProviderRecord{
		Name:             c.BaseURL,
		BaseURL:          c.BaseURL,
		QuotaAggregation: aggMode,
		Credentials:      creds,
	}
	agg := AggregateProviderLocalized(tmp, en)
	if probingCount > 0 {
		if agg.Summary != "" && agg.Summary != "—" {
			return agg.Summary + tr(en, " · 读取中", " · probing"), "neutral"
		}
		return tr(en, "读取中…", "Probing…"), "neutral"
	}
	tone := uiToneForFraction(agg.Fraction)
	if agg.HasAttention && tone != "critical" {
		tone = "warning"
	}
	return emptyFallback(agg.Summary, "—"), tone
}
