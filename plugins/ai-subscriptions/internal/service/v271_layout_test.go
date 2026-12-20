package service

import (
	"context"
	"encoding/json"
	"fmt"
	"strings"
	"testing"
	"time"

	gatewayv1 "aibro.plugins/ai-subscriptions/gen/aibro/gateway/v1"
	"aibro.plugins/ai-subscriptions/internal/endpoint"
	"aibro.plugins/ai-subscriptions/internal/hostrpc"
	"aibro.plugins/ai-subscriptions/internal/store"
)

func TestOnDemandStartupUsesScheduleListAndSkipsRedundantRefreshWhenFresh(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	now := time.Date(2026, 12, 10, 6, 30, 0, 0, time.UTC)

	// Case 1: Schedule already registered with missedSlots=0 AND cached state refreshed 60s ago ->
	// must NOT call host.schedule.set (preserves lastFiredAt/missedSlots) and must NOT run cold-wake RefreshAll!
	host := newFakeHost()
	host.scheduleList = []hostrpc.ScheduleListItem{{
		ID:          hostScheduleRefreshID,
		Kind:        "interval",
		LastFiredAt: now.Add(-60 * time.Second).Format(time.RFC3339),
		MissedSlots: 0,
	}}
	seed := store.NewDefaultState()
	seed.LastFullRefreshAt = now.Add(-60 * time.Second).Format(time.RFC3339)
	seed.Providers = []store.ProviderRecord{{
		ID: "p1", Name: "DeepSeek", BaseURL: "https://api.deepseek.com/v1", Protocol: store.ProtocolOpenAI,
		Credentials: []store.CredentialRecord{{
			ID: "c1", Label: "Key 1", MaskedHint: "sk-•••00fb", Enabled: true,
			ConnectionState: "connected",
			LastCheckedAt:   now.Add(-60 * time.Second).Format(time.RFC3339),
			Quotas:          []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "CNY", Amount: 15.69}},
		}},
	}}
	if err := store.SaveState(ctx, host, seed); err != nil {
		t.Fatal(err)
	}
	_ = store.SaveProviderSecrets(ctx, host, "p1", map[string]string{"c1": "sk-fresh-key"})

	prober := &fakeAPIProber{}
	eng := NewEngine(host, nil, prober)
	eng.now = func() time.Time { return now }
	eng.ApplyHostCapabilities([]string{"host.schedule", "ui.rings", "ui.activityState"})
	eng.Start(ctx)

	deadline := time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		host.mu.Lock()
		n := host.scheduleListCalls
		host.mu.Unlock()
		if n > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	time.Sleep(40 * time.Millisecond)
	eng.Stop()

	host.mu.Lock()
	setsCount := len(host.scheduleSets)
	listCalls := host.scheduleListCalls
	host.mu.Unlock()
	prober.mu.Lock()
	probedCount := len(prober.probedKeys)
	prober.mu.Unlock()

	if listCalls == 0 {
		t.Fatal("expected Start to inspect host.schedule.list before registering")
	}
	if setsCount != 0 {
		t.Fatalf("expected existing schedule to be preserved without calling host.schedule.set, got %d set calls", setsCount)
	}
	if probedCount != 0 {
		t.Fatalf("expected fresh on-demand wake-up with missedSlots=0 to skip RefreshAll, got %d probes", probedCount)
	}
	if page := eng.RenderPage(); page.RefreshedAt == "" {
		t.Fatal("expected hydrated RefreshedAt from persisted LastFullRefreshAt on cold wake")
	}

	// Case 2: Existing schedule has missedSlots=2 -> preserves schedule (no set) AND triggers catch-up RefreshAll!
	host2 := newFakeHost()
	host2.scheduleList = []hostrpc.ScheduleListItem{{
		ID:          hostScheduleRefreshID,
		Kind:        "interval",
		LastFiredAt: now.Add(-15 * time.Minute).Format(time.RFC3339),
		MissedSlots: 2,
	}}
	if err := store.SaveState(ctx, host2, seed); err != nil {
		t.Fatal(err)
	}
	_ = store.SaveProviderSecrets(ctx, host2, "p1", map[string]string{"c1": "sk-catchup-key"})

	prober2 := &fakeAPIProber{}
	eng2 := NewEngine(host2, nil, prober2)
	eng2.now = func() time.Time { return now }
	eng2.ApplyHostCapabilities([]string{"host.schedule"})
	eng2.Start(ctx)

	deadline = time.Now().Add(2 * time.Second)
	for time.Now().Before(deadline) {
		prober2.mu.Lock()
		n := len(prober2.probedKeys)
		prober2.mu.Unlock()
		if n > 0 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	eng2.Stop()

	host2.mu.Lock()
	setsCount2 := len(host2.scheduleSets)
	host2.mu.Unlock()
	prober2.mu.Lock()
	probedCount2 := len(prober2.probedKeys)
	prober2.mu.Unlock()

	if setsCount2 != 0 {
		t.Fatalf("expected missedSlots catch-up to preserve host schedule without calling set, got %d", setsCount2)
	}
	if probedCount2 == 0 {
		t.Fatal("expected missedSlots > 0 to trigger catch-up RefreshAll")
	}
}

func TestScheduleStartupOnlyReplacesConfirmedIntervalDrift(t *testing.T) {
	for _, previous := range []int{0, 300, 600} {
		host := newFakeHost()
		host.scheduleList = []hostrpc.ScheduleListItem{{
			ID: hostScheduleRefreshID, Kind: "interval", EverySeconds: previous,
		}}
		eng := NewEngine(host, nil, nil)
		eng.ApplyHostCapabilities([]string{"host.schedule"})
		eng.ApplyOptions(map[string]any{"refreshIntervalSeconds": 600})
		active, _ := eng.syncHostScheduleOnStartup(context.Background())
		if !active {
			t.Fatalf("interval %d unavailable", previous)
		}
		if previous == 300 {
			if len(host.scheduleSets) != 1 || host.scheduleSets[0].EverySeconds != 600 {
				t.Fatalf("expected a single registration for 600s: %+v", host.scheduleSets)
			}
		} else if len(host.scheduleSets) != 0 {
			t.Fatalf("unexpected reset for interval %d", previous)
		}
	}
}

func TestScheduledCatchUpDoesNotAlsoStartAnIndependentRefresh(t *testing.T) {
	host := newFakeHost()
	host.scheduleList = []hostrpc.ScheduleListItem{{
		ID: hostScheduleRefreshID, Kind: "interval", MissedSlots: 3, PendingDelivery: true,
	}}
	eng := NewEngine(host, nil, &fakeAPIProber{})
	eng.ApplyHostCapabilities([]string{"host.schedule"})
	if active, refresh := eng.syncHostScheduleOnStartup(context.Background()); !active || refresh != refreshNothing {
		t.Fatalf("queued periodic catch-up should be the sole refresh, active=%t refresh=%v", active, refresh)
	}
	if len(host.scheduleSets) != 0 {
		t.Fatal("pending delivery must keep the original registration and slot")
	}
}

func TestPushDeduplicationAndScanPageOnlyCoalescing(t *testing.T) {
	ctx := context.Background()
	host := newFakeHost()
	eng := NewEngine(host, nil, nil)
	// EnsureLoaded returns as soon as state is ready. Finish the independent
	// startup push before measuring which surfaces a scan invalidates.
	eng.loadInitialState(ctx)
	defer eng.Stop()
	if !eng.loadedFlag.Load() {
		t.Fatal("initial state was not loaded")
	}

	// Identical consecutive pushLiveUpdates calls must push MenuBar and Badge only ONCE.
	eng.pushLiveUpdates()
	eng.pushLiveUpdates()
	eng.pushLiveUpdates()

	host.mu.Lock()
	mbCount := len(host.menuBarPushes)
	badgeCount := len(host.badges)
	host.mu.Unlock()
	if mbCount != 1 || badgeCount != 1 {
		t.Fatalf("expected deduplicated MenuBar/Badge pushes (1, 1), got (%d, %d)", mbCount, badgeCount)
	}

	// Streaming scan probe updates must target "page" only and coalesce rapid bursts.
	host.mu.Lock()
	host.invalidateTargets = nil
	host.invalidates = 0
	host.mu.Unlock()

	eng.mu.Lock()
	eng.scanSession = &scanSession{
		ID:      "s1",
		Probing: true,
		Candidates: []scanURLCandidate{{
			CandidateID: "c1",
			BaseURL:     "https://relay.example/v1",
			Keys: []scanKeyCandidate{
				{KeyID: "k1", MaskedHint: "sk-•••1111", ProbeState: "probing"},
				{KeyID: "k2", MaskedHint: "sk-•••2222", ProbeState: "probing"},
				{KeyID: "k3", MaskedHint: "sk-•••3333", ProbeState: "probing"},
			},
		}},
	}
	eng.mu.Unlock()

	resp := &gatewayv1.ProbeSourceResponse{Reachable: true}
	eng.applyScanProbeResult("s1", "c1", "k1", resp, "")
	eng.applyScanProbeResult("s1", "c1", "k2", resp, "")
	eng.applyScanProbeResult("s1", "c1", "k3", resp, "")
	time.Sleep(240 * time.Millisecond)

	host.mu.Lock()
	targets := append([]string(nil), host.invalidateTargets...)
	mbAfterScan := len(host.menuBarPushes)
	host.mu.Unlock()

	if mbAfterScan != mbCount {
		t.Fatalf("scan probe progress must not re-push menu bar, pushes grew from %d to %d", mbCount, mbAfterScan)
	}
	if len(targets) == 0 || len(targets) >= 3 {
		t.Fatalf("expected rapid scan progress invalidates to coalesce (<3), got %v", targets)
	}
	for _, tgt := range targets {
		if tgt != "page" {
			t.Fatalf("expected scan probe progress to invalidate page only, got %q", tgt)
		}
	}
}

func TestActivityStateEmittedWhenSupportedAndOmittedOnOlderHosts(t *testing.T) {
	ctx := context.Background()
	host := newFakeHost()
	eng := NewEngine(host, nil, nil)
	eng.EnsureLoaded(ctx)

	sevenD := 75.0
	eng.mu.Lock()
	eng.state.Codex = store.CodexSnapshot{Status: "available", PlanType: "pro", SevenDayPercent: &sevenD}
	eng.state.Providers = []store.ProviderRecord{{
		ID: "p1", Name: "OpenKodo", BaseURL: "https://api.openkodo.dev/v1",
		Credentials: []store.CredentialRecord{
			{ID: "c1", Label: "Key 1", MaskedHint: "sk-•••1111", Enabled: true, ConnectionState: "connected", InvocationState: "verified", Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 20}}},
			{ID: "c2", Label: "Key 2", MaskedHint: "sk-•••2222", Enabled: true, ConnectionState: "connected", Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 10}}},
		},
	}}
	eng.codexBusy = true
	eng.busyCredIDs["c2"] = true
	eng.mu.Unlock()

	// Without ui.activityState capability: ZERO "state" fields in JSON.
	eng.ApplyHostCapabilities([]string{"ui.rings", "ui.visual"})
	legacyRaw, _ := json.Marshal(eng.RenderPage())
	if strings.Contains(string(legacyRaw), `"state":`) {
		t.Fatalf("older host without ui.activityState must not receive state fields: %s", string(legacyRaw))
	}

	// With ui.activityState capability: busy Codex & provider cards/rows emit "running".
	eng.ApplyHostCapabilities([]string{"ui.rings", "ui.visual", "ui.activityState"})
	page := eng.RenderPage()
	var codexCardState, provCardState, codexDirState, provDirState string
	for _, b := range page.Blocks {
		if b.Type == "metrics" {
			for _, it := range b.Items.([]UIMetricItem) {
				if it.ID == "card-codex-rings" {
					codexCardState = it.State
				}
				if it.ID == "card-provider-p1" {
					provCardState = it.State
				}
			}
		}
		if b.ID == "subscriptions-directory" {
			for _, r := range b.Rows {
				if r.ID == "dir-codex" {
					codexDirState = r.State
				}
				if r.ID == "dir-provider-p1" {
					provDirState = r.State
				}
			}
		}
	}
	if codexCardState != ActivityRunning || provCardState != ActivityRunning || codexDirState != ActivityRunning || provDirState != ActivityRunning {
		t.Fatalf("expected running activityState on busy cards & rows, got card=(%q,%q) dir=(%q,%q)", codexCardState, provCardState, codexDirState, provDirState)
	}

	// Provider edit page emits "done" on verified key and "running" on busy key.
	openEdit, _ := json.Marshal(map[string]any{"focusKind": "provider", "providerId": "p1"})
	editDoc := eng.HandleAction(ctx, "edit.open", openEdit)
	var k1State, k2State string
	for _, b := range editDoc.Blocks {
		if b.ID == "edit-provider-keys" {
			for _, r := range b.Rows {
				if r.ID == "edit-cred-c1" {
					k1State = r.State
				}
				if r.ID == "edit-cred-c2" {
					k2State = r.State
				}
			}
		}
	}
	if k1State != ActivityDone || k2State != ActivityRunning {
		t.Fatalf("expected edit key states (done, running), got (%q, %q)", k1State, k2State)
	}
	eng.HandleAction(ctx, "edit.close", nil)

	// Scan page emits "running" on probing rows and "done" on finished/imported rows.
	eng.mu.Lock()
	eng.scanSession = &scanSession{
		ID:      "s-act",
		Probing: true,
		Candidates: []scanURLCandidate{
			{
				CandidateID: "u1",
				BaseURL:     "https://relay.example/v1",
				Keys: []scanKeyCandidate{
					{KeyID: "k-run", MaskedHint: "sk-•••1111", ProbeState: "probing"},
					{KeyID: "k-done", MaskedHint: "sk-•••2222", ProbeState: "done", Reachable: true, Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 5}}},
				},
			},
		},
	}
	eng.mu.Unlock()
	scanDoc := eng.RenderPage()
	var parentState, runKeyState, doneKeyState string
	for _, b := range scanDoc.Blocks {
		if b.ID == "scan-candidates-pending" {
			for _, r := range b.Rows {
				switch r.ID {
				case "scan-url-u1":
					parentState = r.State
				case "scan-key-k-run":
					runKeyState = r.State
				case "scan-key-k-done":
					doneKeyState = r.State
				}
			}
		}
	}
	if parentState != ActivityRunning || runKeyState != ActivityRunning || doneKeyState != ActivityDone {
		t.Fatalf("expected scan states (running, running, done), got (%q, %q, %q)", parentState, runKeyState, doneKeyState)
	}
}

func TestPopoverLayoutSymmetryOverflowListAndFactoryUXFixes(t *testing.T) {
	ctx := context.Background()
	host := newFakeHost()
	eng := NewEngine(host, nil, nil)
	eng.EnsureLoaded(ctx)
	eng.ApplyHostCapabilities([]string{"ui.rings", "ui.visual", "ui.activityState"})

	// 1. Reproduce the exact 4-card screenshot scenario:
	//    openkodo (<1%周) + Codex Pro (26%周) + Himodel (2 keys pinned, 5.52M 积分) + DeepSeek (1 key, ¥15.69).
	sevenD := 26.0
	eng.mu.Lock()
	eng.state.Focus = store.FocusTarget{Kind: "provider", ProviderID: "p-hi"}
	eng.state.Codex = store.CodexSnapshot{
		Status:          "available",
		PlanType:        "pro",
		SevenDayPercent: &sevenD,
		SevenDayResetAt: "2026-12-10T07:26:00Z",
	}
	eng.state.Providers = []store.ProviderRecord{
		{
			ID: "p-kodo", Name: "openkodo", BaseURL: "https://api.openkodo.dev/v1", Protocol: store.ProtocolOpenAI,
			Credentials: []store.CredentialRecord{{
				ID: "c-k1", Label: "Key 1", MaskedHint: "sk-•••9a1b", Enabled: true, ConnectionState: "connected",
				Quotas: []store.QuotaItem{
					{Kind: store.QuotaKindPercent, Window: "fiveHour", Amount: 91},
					{Kind: store.QuotaKindPercent, Window: "sevenDay", Amount: 0.4},
					{Kind: store.QuotaKindPercent, Window: "monthly", Amount: 60},
				},
			}},
		},
		{
			ID: "p-hi", Name: "Himodel", BaseURL: "https://hi.example/v1", Protocol: store.ProtocolOpenAI,
			Credentials: []store.CredentialRecord{
				{ID: "c-h1", Label: "Key 1", MaskedHint: "sk-•••1111", Enabled: true, ConnectionState: "connected", Quotas: []store.QuotaItem{{Kind: store.QuotaKindPoints, Amount: 2_520_000}}},
				{ID: "c-h2", Label: "Key 2", MaskedHint: "sk-•••2222", Enabled: true, ConnectionState: "connected", Quotas: []store.QuotaItem{{Kind: store.QuotaKindPoints, Amount: 3_000_000}}},
			},
		},
		{
			ID: "p-ds", Name: "DeepSeek", BaseURL: "https://api.deepseek.com/v1", Protocol: store.ProtocolOpenAI,
			Credentials: []store.CredentialRecord{{
				ID: "c-d1", Label: "Key 1", MaskedHint: "sk-•••00fb", Enabled: true, ConnectionState: "connected",
				Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "CNY", Amount: 15.69}},
			}},
		},
	}
	eng.mu.Unlock()

	pop := eng.RenderPopover()
	items := pop.Blocks[0].Items.([]UIMetricItem)
	byID := make(map[string]UIMetricItem, len(items))
	for _, it := range items {
		byID[it.ID] = it
	}
	// openkodo (<1%) must show critical "告急" badge AND non-empty 1-line footer for row symmetry.
	kodo := byID["card-provider-p-kodo"]
	if kodo.Badge != "告急" || kodo.BadgeTone != "critical" || kodo.Detail != "sk-•••9a1b" {
		t.Fatalf("expected openkodo critical badge + balanced footer, got %+v", kodo)
	}
	// Himodel must show clean numeric readout without "合计 " prefix, explicit Unit, and "2 把 Key 合计" footer.
	hi := byID["card-provider-p-hi"]
	if strings.HasPrefix(hi.Value, "合计") || hi.Value != "5.52M 积分" || hi.Unit != "积分" || hi.Detail != "2 把 Key 合计" {
		t.Fatalf("expected clean Himodel readout + footer, got %+v", hi)
	}
	// DeepSeek must show balanced 1-line footer matching Himodel's 3-zone card rhythm.
	ds := byID["card-provider-p-ds"]
	if ds.Value != "¥15.69" || ds.Detail != "sk-•••00fb" {
		t.Fatalf("expected DeepSeek balanced footer, got %+v", ds)
	}
	// Popover actions must omit duplicate refresh button and only contain secondary keycaps.
	for _, b := range pop.Blocks {
		if b.ID == "pop-quick-actions" {
			for _, act := range b.Items.([]UIAction) {
				if act.ID == "refresh.all" {
					t.Fatalf("popover quick actions must not duplicate host footer refresh button: %+v", b.Items)
				}
				if act.Style != "secondary" {
					t.Fatalf("popover quick actions must use uniform secondary style, got %+v", act)
				}
			}
		}
	}

	// 2. Popover with 9 subscriptions stays within v2.7.x zero-scroll budget:
	//    top 4 Bento cards + compact overflow list capped at 4 single-line rows (3 items + summary row).
	eng.mu.Lock()
	for i := 4; i <= 9; i++ {
		eng.state.Providers = append(eng.state.Providers, store.ProviderRecord{
			ID: fmt.Sprintf("p-extra-%d", i), Name: fmt.Sprintf("Relay %d", i), BaseURL: fmt.Sprintf("https://r%d.example/v1", i),
			Credentials: []store.CredentialRecord{{ID: fmt.Sprintf("c-e-%d", i), Enabled: true, Quotas: []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: float64(i * 10)}}}},
		})
	}
	eng.mu.Unlock()
	bigPop := eng.RenderPopover()
	var overflowBlock *UIBlock
	for i := range bigPop.Blocks {
		if bigPop.Blocks[i].ID == "pop-more-subscriptions" {
			overflowBlock = &bigPop.Blocks[i]
		}
	}
	if overflowBlock == nil || len(overflowBlock.Rows) != 4 || overflowBlock.Rows[3].ID != "pop-more-summary" {
		t.Fatalf("expected compact 4-row capped overflow list for >8 subscriptions, got %+v", overflowBlock)
	}
	for _, r := range overflowBlock.Rows {
		if r.Subtitle != "" {
			t.Fatalf("popover overflow rows must stay single-line (27pt/row) for zero-scroll budget, got %+v", r)
		}
	}

	// 3. Factory UX fixes: $0 extra balance must NOT override rolling quota on summary card or directory row;
	//    rings must use semantic warning/critical tones; menu bar standardText must stay compact & clean.
	snapZeroExtra := store.LocalSubSnapshot{
		ID: store.FactoryLocalID, Name: "Factory · Very Long Production Account Name", Symbol: "cpu", Status: "available",
		Quotas: []store.QuotaItem{
			{Kind: store.QuotaKindPercent, Pool: "standard", Window: "fiveHour", Amount: 12},
			{Kind: store.QuotaKindPercent, Pool: "standard", Window: "sevenDay", Amount: 65},
			{Kind: store.QuotaKindPercent, Pool: "standard", Window: "monthly", Amount: 100, Unlimited: true},
			{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 0},
		},
	}
	card := factorySummary(snapZeroExtra, true, true, false, false)
	if card.Value != "12%" || card.Badge != "告急" || card.BadgeTone != "critical" {
		t.Fatalf("expected $0 extra balance not to override 12%% rolling quota + critical badge, got %+v", card)
	}
	if len(card.Rings) != 3 || card.Rings[0].Tone != "critical" || card.Rings[1].Tone != "success" || card.Rings[2].Tone != "neutral" {
		t.Fatalf("expected semantic Factory ring tones [critical, success, neutral], got %+v", card.Rings)
	}
	if card.Label != "Factory" {
		t.Fatalf("expected long/email Factory label to simplify to 'Factory' on Bento card, got %q", card.Label)
	}
	if card.Rings[0].Label != "5H" || card.Rings[1].Label != "周" || card.Rings[2].Label != "月" {
		t.Fatalf("expected compact unified Factory ring labels [5H, 周, 月], got %+v", card.Rings)
	}
	mb := factoryMenuBar(snapZeroExtra, true, false)
	if mb.StandardText != "Factory 12%" || len([]rune(mb.DetailedText)) > 28 || !strings.Contains(mb.Tooltip, "本机使用中") {
		t.Fatalf("expected crisp Factory menu bar without long account name dump, got %+v", mb)
	}
	invalidSnap := store.LocalSubSnapshot{ID: store.FactoryLocalID, Name: "Factory · Work", Symbol: "cpu", Status: "invalid_key"}
	if invMB := factoryMenuBar(invalidSnap, false, false); invMB.Tone != "critical" {
		t.Fatalf("expected invalid_key Factory menu bar tone critical, got %+v", invMB)
	}

	// 4. Structured ConnectionErrorCode triggers localized legacy loopback restriction across locale switches.
	eng.mu.Lock()
	eng.state.Providers = []store.ProviderRecord{{
		ID: "p-local-code", Name: "Alias", BaseURL: "https://rebind.example/v1",
		Credentials: []store.CredentialRecord{{
			ID: "c-lc", Enabled: true, ConnectionState: "failed",
			ConnectionErrorCode: string(endpoint.Local),
			ConnectionError:     "old-english-message",
			Quotas:              []store.QuotaItem{{Kind: store.QuotaKindMoney, Currency: "USD", Amount: 999}},
		}},
	}}
	eng.mu.Unlock()
	eng.SetLocale("en")
	enRaw, _ := json.Marshal(eng.RenderPage())
	if !strings.Contains(string(enRaw), endpoint.Local.Message(true)) || strings.Contains(string(enRaw), "999") {
		t.Fatalf("expected ConnectionErrorCode=local_endpoint to localize and hide cached quota in en: %s", string(enRaw))
	}
}
