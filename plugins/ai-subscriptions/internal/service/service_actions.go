package service

import (
	"context"
	"fmt"
	"slices"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/config"
	"aibro.plugins/ai-subscriptions/internal/endpoint"
	"aibro.plugins/ai-subscriptions/internal/store"
)

const serviceUndoDuration = 30 * time.Second

// On a host with inline account choice, do not accept the retired account mutation,
// diagnostics, legacy live-probing scan, launch or login actions from a stale document.
func (e *Engine) handleServiceAction(ctx context.Context, id string, p actionPayload) (PageDocument, error) {
	en := e.isEnglish()
	rejection := tr(en, "暂时无法保存，请重试。", "Could not save. Try again.")
	if !e.loadedFlag.Load() || e.host == nil {
		return PageDocument{Title: pluginTitle(en), FormError: rejection, Blocks: []UIBlock{}}, nil
	}
	if !e.serviceMu.TryLock() {
		return PageDocument{Title: pluginTitle(en), FormError: tr(en, "正在处理，请稍后重试。", "Busy. Please try again."), Blocks: []UIBlock{}}, nil
	}
	defer e.serviceMu.Unlock()
	var failed bool
	switch id {
	case "service.discover", "service.import", "service.back":
		e.mu.RLock()
		available := e.snapshotCapabilitiesLocked().localImport
		e.mu.RUnlock()
		if !available {
			return e.RenderPage(), nil
		}
		e.setBanner(nil)
		switch id {
		case "service.discover":
			e.collectLocalAPIs(ctx, true)
		case "service.back":
			e.handleScanClose()
		case "service.import":
			if msg := e.importSelectedService(ctx, p.CandidateID, en); msg != "" {
				e.mu.Lock()
				if e.hostCapabilities["ui.page.transient"] {
					if session := e.scanSession; session != nil && session.perKey {
						for _, c := range session.Candidates {
							for i := range c.Keys {
								if c.Keys[i].KeyID == p.CandidateID {
									c.Keys[i].Issue = msg
								}
							}
						}
					}
				} else {
					e.banner = &statusBanner{Title: msg, Tone: "warning"}
				}
				e.mu.Unlock()
			}
		}
	case "service.add":
		e.setBanner(nil)
		if msg := e.addService(ctx, p.Values, en, false); msg != "" {
			return PageDocument{Title: pluginTitle(en), FormError: msg, Blocks: []UIBlock{}}, nil
		}
	case "service.detail":
		e.setBanner(nil)
		e.mu.Lock()
		if e.expandedService == p.ProviderID {
			e.expandedService = ""
		} else if e.state.FindProviderByID(p.ProviderID) >= 0 {
			e.expandedService = p.ProviderID
		}
		e.mu.Unlock()
	case "service.remove":
		e.setBanner(nil)
		failed = !e.removeService(ctx, p.ProviderID, p.KeyCount)
	case "service.undo":
		e.setBanner(nil)
		failed = !e.undoService(ctx, p.Receipt)
	case "factory.pool":
		e.setBanner(nil)
		failed = !e.viewFactoryPool(ctx, p.AccountID, p.Pool, en)
	case "factory.select":
		e.setBanner(nil)
		// This branch calls only the account-view selection handler. No bind, login, logout or CLI writes.
		e.mu.RLock()
		choices := resolveFactoryView(e.displayStateSummaryLocked(), e.options, en).Accounts
		e.mu.RUnlock()
		for _, account := range choices {
			if account.ID == p.AccountID && account.Status == "available" && len(account.Quotas) > 0 {
				e.handleFactoryAction(ctx, id, actionPayload{AccountID: account.ID})
				break
			}
		}
	default:
		return PageDocument{}, ErrInvalidAction
	}
	if failed {
		e.setBanner(&statusBanner{Title: rejection, Tone: "warning"})
	}
	e.pushAfterSyncPageAction()
	return e.RenderPage(), nil
}

// Select a cached view only. A delayed action must not change another account
// or reintroduce a pool that disappeared during a refresh.
func (e *Engine) viewFactoryPool(ctx context.Context, id, pool string, en bool) bool {
	if pool != "standard" && pool != "core" {
		return true
	}
	e.factoryMu.Lock()
	defer e.factoryMu.Unlock()
	e.mu.RLock()
	a := readableFactoryView(e.displayStateSummaryLocked(), e.options, en).Selected
	next := e.state.Factory.Clone()
	e.mu.RUnlock()
	if id == "" || a.ID != id || a.Status != "available" || next.ViewedPool == pool {
		return true
	}
	pools := factoryPools(a.Quotas, en)
	if len(pools) < 2 || pools[0].id != "standard" || pools[1].id != "core" {
		return true
	}
	next.ViewedPool = pool
	return e.commitFactory(ctx, next)
}

// Save the metadata transaction before exposing it. e.mu protects concurrent refresh merges.
// Stale refresh snapshots cannot overwrite this change in saveState.
func (e *Engine) commitServicesLocked(ctx context.Context, next store.State) bool {
	next.ServiceRevision++
	if err := e.saveState(ctx, next); err != nil {
		return false
	}
	e.state = next
	return true
}

func (e *Engine) addService(ctx context.Context, data map[string]any, en, fromConfig bool) string {
	base, protocol, err := store.NormalizeBaseURL(stringField(data, "baseURL"))
	if err != nil {
		return tr(en, "请检查 URL。", "Check the URL.")
	}
	target, err := endpoint.Parse(base)
	if err != nil || target == nil || len(base) > 2048 {
		return tr(en, "请检查 URL。", "Check the URL.")
	}
	keyField := stringField(data, "apiKey")
	keys, _, err := store.ParseAPIKeys(keyField, "")
	if err != nil || len(keys) != 1 || strings.ContainsAny(keyField, "\r\n") {
		return tr(en, "请检查 Key。", "Check the key.")
	}
	model, err := store.ValidateOptionalModel(stringField(data, "selectedModel"))
	if fromConfig && (err != nil || len(model) > 512) {
		model = ""
	} else if err != nil || (!fromConfig && model == "") || len(model) > 512 {
		return tr(en, "请检查模型名称。", "Check the model name.")
	}
	key := keys[0]
	if strings.Contains(base, key) || strings.Contains(model, key) {
		return tr(en, "Key 只能填在 Key 一栏。", "Enter the key only in the Key field.")
	}
	unavailable := tr(en, "未能保存，请重试。", "Could not save. Try again.")
	limit := tr(en, "已达服务或 Key 数量上限。", "Service or key limit reached.")
	e.mu.RLock()
	current := cloneState(e.state)
	e.mu.RUnlock()
	idx := current.FindProviderByURL(base, protocol)
	for _, removed := range current.RemovedServices {
		if removed.Provider.BaseURL == base && removed.ExpiresAt.After(e.now()) {
			return tr(en, "此服务刚移除，可直接撤销。", "This service was just removed. Use Undo to restore it.")
		}
	}
	if current.TotalCredentialCount() >= store.MaxTotalKeys || (idx < 0 && len(current.Providers) >= store.MaxProviders) {
		return limit
	}
	now := e.now()
	provider := store.ProviderRecord{ID: store.NewID(), Name: hostDisplayName(base), BaseURL: base, Protocol: protocol, CreatedAt: now.UTC().Format(time.RFC3339)}
	original := map[string]string{}
	if idx >= 0 {
		provider = current.Providers[idx]
		original, err = store.LoadProviderSecrets(ctx, e.host, provider.ID)
		if err != nil {
			return unavailable
		}
		for _, stored := range original {
			if stored == key {
				return tr(en, "此服务已添加。", "Service already added.")
			}
		}
		for _, c := range provider.Credentials {
			if original[c.ID] == "" {
				return unavailable
			}
		}
		if len(provider.Credentials) >= store.MaxKeysPerProvider {
			return limit
		}
	}

	// Discovery and quota lookup only. Never spend tokens or perform an invocation to add a service.
	if e.prober == nil {
		return tr(en, "连接失败，请重试。", "Connection failed. Try again.")
	}
	id := store.NewID()
	probeCtx, cancel := context.WithTimeout(ctx, 9*time.Second)
	defer cancel()
	response := e.prober.ProbeWithQuotaHint(probeCtx, config.Source{
		ID: id, DisplayName: provider.Name, BaseURL: target, APIKey: key, UpstreamModel: model, Protocol: toConfigProtocol(protocol),
	}, true, nil)
	if response == nil || !response.GetReachable() || probeCtx.Err() != nil {
		return tr(en, "未能连接，请重试。", "Could not connect. Try again.")
	}
	if names := response.GetModels(); len(names) > 0 && !slices.Contains(names, model) {
		if !fromConfig {
			return tr(en, "服务未提供此模型。", "Model not listed by this service.")
		}
		// Local configuration can refer to an old alias. No model is needed to read a balance.
		model = ""
	}
	nowISO := e.now().UTC().Format(time.RFC3339)
	c := store.CredentialRecord{ID: id, Label: fmt.Sprintf("Key %d", store.NextKeyNumber(provider.Credentials)), MaskedHint: store.MaskAPIKey(key),
		Enabled: true, SelectedModel: model, Models: response.GetModels(), ModelsCheckedAt: nowISO, ConnectionState: "connected",
		LastCheckedAt: nowISO, Quotas: convertProtoQuotas(response.GetQuota())}
	if len(c.Quotas) > 0 {
		c.QuotaScope = quotaScopeFromProbe(base, response)
		if response.GetQuotaBackend() != 0 && response.GetQuotaEndpointPath() != "" {
			c.QuotaHintBackend = int32(response.GetQuotaBackend())
			c.QuotaHintPath = response.GetQuotaEndpointPath()
		}
	} else {
		c.QuotaUnsupported = response.GetQuotaErrorCode() == "quota_unsupported" || response.GetQuotaErrorCode() == "unsupported"
		c.QuotaNotEntitled = response.GetQuotaErrorCode() == "quota_not_entitled"
	}
	secrets := make(map[string]string, len(original)+1)
	for k, v := range original {
		secrets[k] = v
	}
	secrets[id] = key
	if err := store.SaveProviderSecrets(ctx, e.host, provider.ID, secrets); err != nil {
		return unavailable
	}
	e.mu.Lock()
	next := cloneState(e.state)
	found := next.FindProviderByURL(base, protocol)
	valid := (idx < 0 && found < 0) || (idx >= 0 && found >= 0 && next.Providers[found].ID == provider.ID)
	if valid {
		if found < 0 {
			provider.Credentials = []store.CredentialRecord{c}
			next.Providers = append(next.Providers, provider)
		} else {
			next.Providers[found].Credentials = append(next.Providers[found].Credentials, c)
		}
		valid = e.commitServicesLocked(ctx, next)
	}
	if valid {
		e.expandedService = ""
	}
	e.mu.Unlock()
	if !valid {
		// Preserve pre-existing keys even when storage fails after a successful vault update.
		rollback, stop := context.WithTimeout(context.WithoutCancel(ctx), 2*time.Second)
		defer stop()
		if err := store.SaveProviderSecrets(rollback, e.host, provider.ID, original); err != nil {
			return tr(en, "保存中断，请重新打开后核对服务。", "Save interrupted. Reopen to check the service.")
		}
		return unavailable
	}
	return ""
}

func (e *Engine) removeService(ctx context.Context, id, keyCount string) bool {
	e.mu.Lock()
	next := cloneState(e.state)
	i := next.FindProviderByID(id)
	if i < 0 || e.expandedService != id || (e.hostCapabilities["ui.metric.periodDetails"] && keyCount != fmt.Sprint(len(next.Providers[i].Credentials))) {
		e.mu.Unlock()
		return false
	}
	removed := store.RemovedService{Provider: next.Providers[i], Position: i, ExpiresAt: e.now().Add(serviceUndoDuration), Receipt: store.NewID()}
	if isProviderFocused(next.Focus, id) {
		focus := next.Focus
		removed.Focus = &focus
		next.Focus = store.FocusTarget{Kind: "codex"}
	}
	next.Providers = slices.Delete(next.Providers, i, i+1)
	next.RemovedServices = append(next.RemovedServices, removed)
	saved := e.commitServicesLocked(ctx, next)
	if saved {
		for _, c := range removed.Provider.Credentials {
			e.retireProbeLocked(c.ID)
		}
		e.expandedService = ""
	}
	e.mu.Unlock()
	if saved {
		e.startRemovalCleanup([]store.RemovedService{removed})
	}
	return saved
}

func (e *Engine) undoService(ctx context.Context, receipt string) bool {
	e.mu.Lock()
	defer e.mu.Unlock()
	next := cloneState(e.state)
	for i, removed := range next.RemovedServices {
		if receipt == "" || receipt != removed.Receipt || !e.now().Before(removed.ExpiresAt) {
			continue
		}
		p := removed.Provider
		if next.FindProviderByID(p.ID) >= 0 || next.FindProviderByURL(p.BaseURL, p.Protocol) >= 0 {
			return false
		}
		secrets, err := store.LoadProviderSecrets(ctx, e.host, p.ID)
		if err != nil {
			return false
		}
		for _, c := range p.Credentials {
			if secrets[c.ID] == "" {
				return false
			}
		}
		next.Providers = slices.Insert(next.Providers, max(0, min(removed.Position, len(next.Providers))), p)
		next.RemovedServices = slices.Delete(next.RemovedServices, i, i+1)
		if removed.Focus != nil {
			next.Focus = *removed.Focus
		}
		return e.commitServicesLocked(ctx, next)
	}
	return false
}

// Also restart expiry after an app restart. If the vault is unavailable keep the pending
// record for a retry, never an untracked plaintext copy. Stop cancels these workers.
func (e *Engine) startRemovalCleanup(records []store.RemovedService) {
	e.mu.RLock()
	run := e.rootCtx
	e.mu.RUnlock()
	if run == nil {
		return
	}
	for _, pending := range records {
		receipt, deadline := pending.Receipt, pending.ExpiresAt
		e.launchBackground(func(ctx context.Context) {
			wait := deadline.Sub(e.now())
			for {
				select {
				case <-ctx.Done():
					return
				case <-time.After(wait):
				}
				if e.finishRemoval(ctx, receipt) {
					e.invalidateUI("page", false)
					return
				}
				wait = time.Minute
			}
		})
	}
}
func (e *Engine) finishRemoval(ctx context.Context, receipt string) bool {
	e.serviceMu.Lock()
	defer e.serviceMu.Unlock()
	e.mu.Lock()
	defer e.mu.Unlock()
	next := cloneState(e.state)
	for i, pending := range next.RemovedServices {
		if pending.Receipt != receipt {
			continue
		}
		if pending.ExpiresAt.After(e.now()) || next.FindProviderByID(pending.Provider.ID) >= 0 {
			return false
		}
		if err := store.DeleteProviderSecrets(ctx, e.host, pending.Provider.ID); err != nil {
			return false
		}
		next.RemovedServices = slices.Delete(next.RemovedServices, i, i+1)
		return e.commitServicesLocked(ctx, next)
	}
	return true
}
