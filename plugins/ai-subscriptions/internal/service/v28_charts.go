package service

import (
	"fmt"
	"math"
	"sort"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

// renderCapabilities captures host declarative UI capabilities advertised during plugin.handshake.
// All v2.8.0 visual enhancements are strictly gated behind these flags for seamless degradation
// on v2.2.0–v2.7.3 hosts.
type renderCapabilities struct {
	periodDetails bool
	transient     bool
	localImport   bool
	metricTabs    bool
	instrument    bool
	rings         bool
	visual        bool
	chartStyles   bool
	chartRawScale bool
	composition   bool
}

func (e *Engine) snapshotCapabilitiesLocked() renderCapabilities {
	return renderCapabilities{
		periodDetails: e.hostCapabilities["ui.metric.periodDetails"],
		transient:     e.hostCapabilities["ui.page.transient"],
		localImport:   e.hostCapabilities["ui.form.alternative"] && e.localAPIScanner != nil,
		metricTabs:    e.hostCapabilities["ui.metric.tabs"],
		instrument:    e.hostCapabilities["ui.instrument"],
		rings:         e.hostCapabilities["ui.rings"],
		visual:        e.hostCapabilities["ui.visual"],
		chartStyles:   e.hostCapabilities["ui.chartStyles"],
		chartRawScale: e.hostCapabilities["ui.chartRawScale"],
		composition:   e.hostCapabilities["ui.composition"],
	}
}

var chartSeriesSlots = []string{"series1", "series2", "series3", "series4", "series5", "series6"}

func decorateRingCardVisual(item *UIMetricItem, caps renderCapabilities) {
	if item == nil || !caps.chartStyles || len(item.Rings) == 0 || item.Visual != nil {
		return
	}
	if len(item.Rings) == 1 {
		// Single-ring card: left numeric readout + right 270° mechanical dial eliminates horizontal dead space.
		// Leave ShowsValue nil so host v2.8.1+ deduplicates redundant percentage readouts cleanly.
		item.Visual = &UIVisual{
			DialStyle:        "arc270",
			CardLayout:       "split",
			InteractiveProbe: boolPtr(true),
		}
		return
	}
	item.Visual = &UIVisual{
		DialStyle:        "arc270",
		InteractiveProbe: boolPtr(true),
	}
}

// normalizeBentoRowVisuals enforces Row Weight Parity (host v2.8.1 Principle 2):
// when a Bento block mixes single-ring cards with multi-ring cards, align all ring cards
// to the same stacked vertical rhythm so single-ring split cards do not leave bottom dead space.
func normalizeBentoRowVisuals(items []UIMetricItem, caps renderCapabilities) {
	if !caps.chartStyles || len(items) < 2 {
		return
	}
	hasMultiRing := false
	for _, it := range items {
		if len(it.Rings) >= 2 {
			hasMultiRing = true
			break
		}
	}
	if !hasMultiRing {
		return
	}
	for i := range items {
		if len(items[i].Rings) == 1 && items[i].Visual != nil && items[i].Visual.CardLayout == "split" {
			cp := *items[i].Visual
			cp.CardLayout = ""
			items[i].Visual = &cp
		}
	}
}

// canExpandBentoSpan implements host v2.8.1 Principle 2: only information-dense multi-ring
// or chart cards may expand to span=2; single-value and single-ring cards never stretch wide.
func canExpandBentoSpan(item UIMetricItem) bool {
	return len(item.Rings) >= 2 || len(item.Sparkline) >= 2 || len(item.MiniBars) >= 2
}

func pickBentoWideIndex(items []UIMetricItem, candidates []int, focus store.FocusTarget) int {
	best := -1
	bestScore := -1
	for _, idx := range candidates {
		if idx < 0 || idx >= len(items) || !canExpandBentoSpan(items[idx]) {
			continue
		}
		score := len(items[idx].Rings)*10 + len(items[idx].Sparkline)
		if isFocusedMetricCard(items[idx], focus) {
			score += 5
		}
		if score > bestScore {
			bestScore = score
			best = idx
		}
	}
	return best
}

func isFocusedMetricCard(item UIMetricItem, focus store.FocusTarget) bool {
	switch focus.Kind {
	case "codex":
		return strings.HasPrefix(item.ID, "card-codex")
	case "local":
		return focus.LocalID != "" && strings.HasPrefix(item.ID, "card-local-"+focus.LocalID)
	case "provider", "credential":
		return focus.ProviderID != "" && strings.HasPrefix(item.ID, "card-provider-"+focus.ProviderID)
	}
	return false
}

// bentoVisualDensity scores a card's genuine visual weight so denser multi-ring / chart cards
// naturally absorb spare grid columns without hardcoding positions or stretching compact cards.
func bentoVisualDensity(item UIMetricItem) int {
	return len(item.Rings)*10 + len(item.Sparkline) + len(item.MiniBars)
}

// applyBentoSpans flows Bento cards naturally across any count N without hardcoded index rules
// or orphan slots, while strictly obeying Principle 2 (never stretching single-value or
// single-ring cards to span > 1).
func applyBentoSpans(items []UIMetricItem, columns int, focus store.FocusTarget, caps renderCapabilities) {
	if !caps.chartStyles || len(items) == 0 {
		return
	}
	for i := range items {
		items[i].Span = nil
	}
	if len(items) == 1 {
		if columns == 2 && canExpandBentoSpan(items[0]) {
			items[0].Span = intPtr(2)
		}
		return
	}
	normalizeBentoRowVisuals(items, caps)

	switch columns {
	case 2:
		// Any odd count on a 2-column grid leaves 1 orphan slot unless the highest-density card
		// spans a full row (2 cols), letting all remaining cards pair cleanly into [1 | 1] rows.
		if len(items)%2 == 1 {
			allIdx := make([]int, len(items))
			for i := range items {
				allIdx[i] = i
			}
			if idx := pickBentoWideIndex(items, allIdx, focus); idx >= 0 {
				if idx != 0 {
					wide := items[idx]
					copy(items[1:idx+1], items[0:idx])
					items[0] = wide
				}
				items[0].Span = intPtr(2)
			}
		}
	case 3:
		if len(items) == 2 {
			// Two cards on a 3-column grid: expand to [2 + 1] ONLY when one card is genuinely denser
			// than its companion (e.g. 3 rings beside 1 ring); two equal-density cards stay symmetric.
			d0, d1 := bentoVisualDensity(items[0]), bentoVisualDensity(items[1])
			if d0 != d1 {
				if d0 > d1 && canExpandBentoSpan(items[0]) {
					items[0].Span = intPtr(2)
				} else if d1 > d0 && canExpandBentoSpan(items[1]) {
					items[1].Span = intPtr(2)
				}
			}
			return
		}
		// General 3-column fluid packing for ANY N >= 3:
		//   N % 3 == 0 -> natural [1 | 1 | 1] rows (0 wide needed)
		//   N % 3 == 1 -> up to 2 dense cards expand to [2 | 1] + [2 | 1] + [1 | 1 | 1]...
		//   N % 3 == 2 -> up to 1 dense card expands to [2 | 1] + [1 | 1 | 1]...
		neededWide := (3 - (len(items) % 3)) % 3
		if neededWide == 0 {
			return
		}
		picked := make(map[int]bool, neededWide)
		for k := 0; k < neededWide; k++ {
			var candidates []int
			for i := range items {
				if !picked[i] && canExpandBentoSpan(items[i]) {
					candidates = append(candidates, i)
				}
			}
			idx := pickBentoWideIndex(items, candidates, focus)
			if idx < 0 {
				break
			}
			picked[idx] = true
		}
		if len(picked) == 0 {
			return
		}
		wideCards := make([]UIMetricItem, 0, len(picked))
		normalCards := make([]UIMetricItem, 0, len(items)-len(picked))
		for i, it := range items {
			if picked[i] {
				it.Span = intPtr(2)
				wideCards = append(wideCards, it)
			} else {
				normalCards = append(normalCards, it)
			}
		}
		// Pair each wide card (span=2) with 1 companion (span=1) into exact width-3 rows,
		// then flow all remaining normal cards into natural width-3 rows.
		packed := make([]UIMetricItem, 0, len(items))
		nIdx := 0
		for _, w := range wideCards {
			packed = append(packed, w)
			if nIdx < len(normalCards) {
				packed = append(packed, normalCards[nIdx])
				nIdx++
			}
		}
		packed = append(packed, normalCards[nIdx:]...)
		copy(items, packed)
	}
}

func formatHistoryScaleLabels(times []string, count int) []string {
	if count <= 0 || len(times) != count {
		return nil
	}
	hasAny := false
	labels := make([]string, count)
	for i, raw := range times {
		if raw == "" {
			continue
		}
		t, err := time.Parse(time.RFC3339, raw)
		if err != nil {
			continue
		}
		hasAny = true
		labels[i] = t.Local().Format("15:04")
	}
	if !hasAny {
		return nil
	}
	return labels
}

func fractionsToPercents(fracs []float64) []float64 {
	out := make([]float64, len(fracs))
	for i, f := range fracs {
		out[i] = math.Round(clampUnitFraction(f)*1000) / 10.0
	}
	return out
}

func buildCodexTrendBlock(cx store.CodexSnapshot, caps renderCapabilities, en bool) *UIBlock {
	if !caps.chartRawScale {
		return nil
	}
	var primaryVals []float64
	var primaryTimes []string
	var secondaryVals []float64
	currentVal := "—"
	subtitle := ""

	if cx.SevenDayPercent != nil && len(cx.HistorySevenDay) >= 2 {
		primaryVals = fractionsToPercents(cx.HistorySevenDay)
		primaryTimes = cx.HistorySevenDayAt
		if cx.SevenDayPercent != nil {
			currentVal = formatPercent(*cx.SevenDayPercent)
		}
		subtitle = tr(en, "7 天剩余走势", "7-day remaining trend")
		if cx.FiveHourPercent != nil && len(cx.HistoryFiveHour) == len(cx.HistorySevenDay) {
			secondaryVals = fractionsToPercents(cx.HistoryFiveHour)
			subtitle = tr(en, "实线 7 天 · 虚线 5 小时", "Solid 7D · Dashed 5H")
		}
	} else if cx.MonthlyPercent != nil && len(cx.HistoryMonthly) >= 2 {
		primaryVals = fractionsToPercents(cx.HistoryMonthly)
		primaryTimes = cx.HistoryMonthlyAt
		currentVal = formatPercent(*cx.MonthlyPercent)
		subtitle = tr(en, "月剩余走势", "Monthly remaining trend")
	} else if cx.FiveHourPercent != nil && len(cx.HistoryFiveHour) >= 2 {
		primaryVals = fractionsToPercents(cx.HistoryFiveHour)
		primaryTimes = cx.HistoryFiveHourAt
		if cx.FiveHourPercent != nil {
			currentVal = formatPercent(*cx.FiveHourPercent)
		}
		subtitle = tr(en, "5 小时剩余走势", "5-hour remaining trend")
	} else {
		return nil
	}

	vis := &UIVisual{
		CurveStyle:       "smooth",
		Series:           "series1",
		ShowGrid:         boolPtr(true),
		ShowBenchmark:    boolPtr(true),
		InteractiveProbe: boolPtr(true),
		Scale: &UIChartScale{
			Mode:           "raw",
			Unit:           "%",
			Min:            rawFloatPtr(0),
			Max:            rawFloatPtr(100),
			Benchmark:      rawFloatPtr(15),
			BenchmarkLabel: tr(en, "告急线", "Critical"),
			Labels:         formatHistoryScaleLabels(primaryTimes, len(primaryVals)),
		},
	}
	if len(secondaryVals) == len(primaryVals) {
		vis.SecondarySeries = "series2"
	}
	return &UIBlock{
		Type:               "hero",
		ID:                 "detail-trend-codex",
		Title:              tr(en, "剩余额度趋势", "Remaining Quota Trend"),
		Value:              currentVal,
		Unit:               "%",
		Subtitle:           subtitle,
		Tone:               uiToneForFraction(codexPrimaryFraction(cx)),
		Sparkline:          primaryVals,
		SparklineSecondary: secondaryVals,
		Visual:             vis,
	}
}

func buildFactoryTrendBlock(a store.FactoryAccount, caps renderCapabilities, en bool) *UIBlock {
	if !caps.chartRawScale || len(a.HistoryStandard) < 2 {
		return nil
	}
	pools := factoryPools(a.Quotas, en)
	currentVal := formatPercent(a.HistoryStandard[len(a.HistoryStandard)-1])
	tone := "neutral"
	if overall, ok := factoryOverallLowest(pools); ok && !overall.Unlimited {
		f := overall.Amount / 100.0
		tone = uiToneForFraction(&f)
	}
	var secondary []float64
	subtitle := tr(en, "Standard 剩余走势", "Standard remaining trend")
	if len(a.HistoryCore) == len(a.HistoryStandard) {
		secondary = append([]float64(nil), a.HistoryCore...)
		subtitle = tr(en, "实线 Standard · 虚线 Droid Core", "Solid Standard · Dashed Droid Core")
	}
	vis := &UIVisual{
		CurveStyle:       "smooth",
		Series:           "series1",
		ShowGrid:         boolPtr(true),
		ShowBenchmark:    boolPtr(true),
		InteractiveProbe: boolPtr(true),
		Scale: &UIChartScale{
			Mode:           "raw",
			Unit:           "%",
			Min:            rawFloatPtr(0),
			Max:            rawFloatPtr(100),
			Benchmark:      rawFloatPtr(15),
			BenchmarkLabel: tr(en, "告急线", "Critical"),
			Labels:         formatHistoryScaleLabels(a.HistoryAt, len(a.HistoryStandard)),
		},
	}
	if len(secondary) > 0 {
		vis.SecondarySeries = "series2"
	}
	return &UIBlock{
		Type:               "hero",
		ID:                 "detail-trend-factory",
		Title:              tr(en, "双池剩余趋势", "Pool Remaining Trend"),
		Value:              currentVal,
		Unit:               "%",
		Subtitle:           subtitle,
		Tone:               tone,
		Sparkline:          append([]float64(nil), a.HistoryStandard...),
		SparklineSecondary: secondary,
		Visual:             vis,
	}
}

func buildProviderCompositionBlock(p store.ProviderRecord, agg ProviderAggregation, caps renderCapabilities, en bool) *UIBlock {
	if !caps.composition || agg.IsSharedQuota || len(p.Credentials) < 2 {
		return nil
	}
	type keySlice struct {
		id     string
		label  string
		hint   string
		amount float64
		text   string
	}
	var unitKey string
	var slices []keySlice
	for _, c := range p.Credentials {
		if !c.Enabled {
			continue
		}
		numeric := extractNumericQuotas(c.Quotas)
		if len(numeric) != 1 || numeric[0].Amount <= 0 {
			continue
		}
		q := numeric[0]
		curKey := q.Kind + "\x00" + strings.ToUpper(strings.TrimSpace(q.Currency)) + "\x00" + strings.TrimSpace(q.Unit)
		if unitKey == "" {
			unitKey = curKey
		} else if curKey != unitKey {
			return nil
		}
		slices = append(slices, keySlice{
			id:     c.ID,
			label:  c.Label,
			hint:   c.MaskedHint,
			amount: q.Amount,
			text:   formatQuotaCompactLocalized(q, en),
		})
	}
	if len(slices) < 2 {
		return nil
	}
	sort.SliceStable(slices, func(i, j int) bool {
		return slices[i].amount > slices[j].amount
	})

	// Host supports up to 12 segments; fold tail into "其他" if needed.
	const maxSegs = 12
	if len(slices) > maxSegs {
		rest := 0.0
		for _, s := range slices[maxSegs-1:] {
			rest += s.amount
		}
		slices = append(slices[:maxSegs-1], keySlice{
			id:     "other",
			label:  tr(en, "其他 Key", "Other keys"),
			amount: rest,
			text:   formatCompactNumber(rest),
		})
	}

	segs := make([]UICompositionSegment, 0, len(slices))
	for i, s := range slices {
		segs = append(segs, UICompositionSegment{
			ID:        "comp-" + s.id,
			Label:     s.label,
			Value:     s.amount,
			ValueText: s.text,
			Detail:    s.hint,
			Series:    chartSeriesSlots[i%len(chartSeriesSlots)],
		})
	}
	return &UIBlock{
		Type:      "composition",
		ID:        "edit-provider-composition",
		Title:     tr(en, "多 Key 额度分布", "Quota Breakdown by Key"),
		Subtitle:  tr(en, "悬停分段或图例可联动定位单把 Key 占比", "Hover a segment or legend item to inspect each key"),
		TotalText: agg.Summary,
		Segments:  segs,
		Visual: &UIVisual{
			InteractiveProbe: boolPtr(true),
		},
	}
}

func quotaScaleUnit(q store.QuotaItem, en bool) string {
	switch q.Kind {
	case store.QuotaKindMoney:
		cur := strings.ToUpper(strings.TrimSpace(q.Currency))
		switch cur {
		case "USD":
			return "$"
		case "CNY", "RMB":
			return "¥"
		default:
			return cur
		}
	case store.QuotaKindPoints:
		return tr(en, "积分", "pts")
	case store.QuotaKindQuantity:
		return strings.TrimSpace(q.Unit)
	default:
		return "%"
	}
}

func buildProviderTrendBlock(p store.ProviderRecord, agg ProviderAggregation, caps renderCapabilities, en bool) *UIBlock {
	if !caps.chartRawScale {
		return nil
	}
	var enabled []store.CredentialRecord
	for _, c := range p.Credentials {
		if c.Enabled {
			enabled = append(enabled, c)
		}
	}
	if len(enabled) == 0 {
		return nil
	}

	// Pick credential with the richest history (preferring representative key).
	var bestPercentCred *store.CredentialRecord
	var bestBalanceCred *store.CredentialRecord
	for i := range enabled {
		c := &enabled[i]
		if len(c.History) >= 2 && (bestPercentCred == nil || len(c.History) > len(bestPercentCred.History)) {
			bestPercentCred = c
		}
		if len(c.BalanceHistory) >= 2 && (bestBalanceCred == nil || len(c.BalanceHistory) > len(bestBalanceCred.BalanceHistory)) {
			bestBalanceCred = c
		}
	}

	if bestPercentCred != nil && len(extractPeriodicQuotas(agg.CombinedQuotas)) > 0 {
		vals := fractionsToPercents(bestPercentCred.History)
		return &UIBlock{
			Type:      "hero",
			ID:        "detail-trend-provider-" + p.ID,
			Title:     tr(en, "剩余额度趋势", "Remaining Quota Trend"),
			Value:     formatPercent(vals[len(vals)-1]),
			Unit:      "%",
			Subtitle:  tr(en, fmt.Sprintf("近 %d 次采样 · %s", len(vals), bestPercentCred.Label), fmt.Sprintf("Last %d samples · %s", len(vals), bestPercentCred.Label)),
			Tone:      uiToneForFraction(agg.Fraction),
			Sparkline: vals,
			Visual: &UIVisual{
				CurveStyle:       "smooth",
				Series:           "series1",
				ShowGrid:         boolPtr(true),
				ShowBenchmark:    boolPtr(true),
				InteractiveProbe: boolPtr(true),
				Scale: &UIChartScale{
					Mode:           "raw",
					Unit:           "%",
					Min:            rawFloatPtr(0),
					Max:            rawFloatPtr(100),
					Benchmark:      rawFloatPtr(15),
					BenchmarkLabel: tr(en, "告急线", "Critical"),
					Labels:         formatHistoryScaleLabels(bestPercentCred.HistoryAt, len(vals)),
				},
			},
		}
	}

	if bestBalanceCred != nil {
		numeric := extractNumericQuotas(bestBalanceCred.Quotas)
		if len(numeric) == 0 {
			return nil
		}
		unit := quotaScaleUnit(numeric[0], en)
		vals := append([]float64(nil), bestBalanceCred.BalanceHistory...)
		sub := tr(en, fmt.Sprintf("近 %d 次采样", len(vals)), fmt.Sprintf("Last %d samples", len(vals)))
		if len(enabled) >= 2 && !agg.IsSharedQuota {
			sub = fmt.Sprintf("%s · %s", bestBalanceCred.Label, sub)
		}
		return &UIBlock{
			Type:      "hero",
			ID:        "detail-trend-provider-" + p.ID,
			Title:     tr(en, "余额变化趋势", "Balance Trend"),
			Value:     formatQuotaCompactLocalized(numeric[0], en),
			Unit:      explicitQuotaUnit(numeric, caps.visual, en),
			Subtitle:  sub,
			Tone:      "neutral",
			Sparkline: vals,
			Visual: &UIVisual{
				CurveStyle:       "smooth",
				Series:           "series1",
				ShowGrid:         boolPtr(true),
				InteractiveProbe: boolPtr(true),
				Scale: &UIChartScale{
					Mode:   "raw",
					Unit:   unit,
					Labels: formatHistoryScaleLabels(bestBalanceCred.BalanceHistoryAt, len(vals)),
				},
			},
		}
	}
	return nil
}

// MARK: - Main Page View Filter Rail (only shown when >= 6 subscriptions)

const mainPageFilterMinSubscriptions = 6

func normalizePageFilter(raw string) string {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "attention", "periodic", "balance":
		return strings.ToLower(strings.TrimSpace(raw))
	default:
		return ""
	}
}

func cardNeedsAttention(item UIMetricItem) bool {
	return item.Tone == "critical" || item.Tone == "warning" || item.BadgeTone == "critical" || item.BadgeTone == "warning"
}

func cardIsPeriodic(item UIMetricItem) bool {
	return len(item.Rings) > 0 || item.Progress != nil || len(item.Sparkline) > 0
}

func filterMetricCards(cards []UIMetricItem, filter string) []UIMetricItem {
	switch normalizePageFilter(filter) {
	case "attention":
		out := make([]UIMetricItem, 0, len(cards))
		for _, c := range cards {
			if cardNeedsAttention(c) {
				out = append(out, c)
			}
		}
		return out
	case "periodic":
		out := make([]UIMetricItem, 0, len(cards))
		for _, c := range cards {
			if cardIsPeriodic(c) {
				out = append(out, c)
			}
		}
		return out
	case "balance":
		out := make([]UIMetricItem, 0, len(cards))
		for _, c := range cards {
			if !cardIsPeriodic(c) {
				out = append(out, c)
			}
		}
		return out
	default:
		return cards
	}
}

func buildMainPageFilterRail(activeFilter string, attentionCount int, en bool) UIBlock {
	cur := normalizePageFilter(activeFilter)
	styleFor := func(f string) string {
		if cur == f {
			return "primary"
		}
		return "quiet"
	}
	attnTitle := tr(en, "需关注", "Attention")
	if attentionCount > 0 {
		attnTitle = fmt.Sprintf("%s %d", attnTitle, attentionCount)
	}
	// 1 primary + 3 quiet iconless items automatically renders as v2.7.3+ equal-width AIBroChoiceBar.
	return UIBlock{
		Type: "actions",
		ID:   "subscriptions-filter-rail",
		Items: []UIAction{
			{ID: "view.setFilter", Title: tr(en, "全部", "All"), Style: styleFor(""), Payload: map[string]any{"filter": ""}},
			{ID: "view.setFilter", Title: attnTitle, Style: styleFor("attention"), Payload: map[string]any{"filter": "attention"}},
			{ID: "view.setFilter", Title: tr(en, "周期额度", "Periodic"), Style: styleFor("periodic"), Payload: map[string]any{"filter": "periodic"}},
			{ID: "view.setFilter", Title: tr(en, "余额与积分", "Balances"), Style: styleFor("balance"), Payload: map[string]any{"filter": "balance"}},
		},
	}
}

// popoverOverflowPinAction lets users pin an overflow subscription straight to the menu bar
// from the 380pt popover without opening the main window.
func popoverOverflowPinAction(item UIMetricItem, en bool) *UIAction {
	switch {
	case strings.HasPrefix(item.ID, "card-codex"):
		return &UIAction{
			ID:      "focus.set",
			Title:   tr(en, "盯盘", "Pin"),
			Style:   "quiet",
			Payload: map[string]any{"focusKind": "codex"},
		}
	case strings.HasPrefix(item.ID, "card-local-"):
		lid := strings.TrimPrefix(item.ID, "card-local-")
		if lid != "" {
			return &UIAction{
				ID:      "focus.set",
				Title:   tr(en, "盯盘", "Pin"),
				Style:   "quiet",
				Payload: map[string]any{"focusKind": "local", "localId": lid},
			}
		}
	case strings.HasPrefix(item.ID, "card-provider-"):
		pid := strings.TrimPrefix(item.ID, "card-provider-")
		if pid != "" {
			return &UIAction{
				ID:      "focus.set",
				Title:   tr(en, "盯盘", "Pin"),
				Style:   "quiet",
				Payload: map[string]any{"focusKind": "provider", "providerId": pid},
			}
		}
	}
	return nil
}
