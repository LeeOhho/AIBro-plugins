package service

import (
	"fmt"
	"math"
	"net/url"
	"sort"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

const (
	PluginID      = "com.aibro.plugin.ai-subscriptions"
	PluginName    = "AI 订阅"
	PluginVersion = "1.4.0"
)

// MARK: - AI Bro v1.2.2 Declarative UI & Menu Bar Wire Models

type MenuBarPayload struct {
	PluginID               string   `json:"pluginID"`
	PluginName             string   `json:"pluginName"`
	Symbol                 string   `json:"symbol,omitempty"`
	CompactText            string   `json:"compactText"`
	StandardText           string   `json:"standardText"`
	DetailedText           string   `json:"detailedText"`
	GaugeFraction          *float64 `json:"gaugeFraction,omitempty"`
	SecondaryGaugeFraction *float64 `json:"secondaryGaugeFraction,omitempty"`
	Tone                   string   `json:"tone"` // neutral | healthy | warning | critical
	Tooltip                string   `json:"tooltip"`
	NeedsAttention         bool     `json:"needsAttention"`
}

type BadgePayload struct {
	Count      *int   `json:"count,omitempty"`
	Text       string `json:"text,omitempty"`
	Tone       string `json:"tone"` // neutral | accent | success | warning | critical
	TTLSeconds *int   `json:"ttlSeconds,omitempty"`
}

type OptionChoice struct {
	Value string `json:"value"`
	Label string `json:"label"`
}

type UIFormField struct {
	Key          string         `json:"key"`
	Label        string         `json:"label"`
	Kind         string         `json:"kind"` // text | secret | multiline | toggle | choice
	Placeholder  string         `json:"placeholder,omitempty"`
	DefaultValue any            `json:"defaultValue,omitempty"`
	Required     bool           `json:"required,omitempty"`
	Choices      []OptionChoice `json:"choices,omitempty"`
}

type UIFormSpec struct {
	Title       string        `json:"title"`
	Subtitle    string        `json:"subtitle,omitempty"`
	SubmitTitle string        `json:"submitTitle"`
	Fields      []UIFormField `json:"fields"`
}

type UIAction struct {
	ID          string      `json:"id"`
	Title       string      `json:"title"`
	SystemImage string      `json:"systemImage,omitempty"`
	Style       string      `json:"style"` // primary | secondary | quiet | destructive
	Payload     any         `json:"payload,omitempty"`
	Form        *UIFormSpec `json:"form,omitempty"`
}

type UIRingItem struct {
	ID       string  `json:"id"`
	Label    string  `json:"label"`
	Value    string  `json:"value"`
	Fraction float64 `json:"fraction"`
	Tone     string  `json:"tone"` // neutral | accent | success | warning | critical
	Detail   string  `json:"detail,omitempty"`
}

type UIMetricItem struct {
	ID                 string       `json:"id"`
	Label              string       `json:"label"`
	Value              string       `json:"value"`
	Detail             string       `json:"detail,omitempty"`
	Progress           *float64     `json:"progress,omitempty"`
	Tone               string       `json:"tone"` // neutral | accent | success | warning | critical
	Sparkline          []float64    `json:"sparkline,omitempty"`
	SparklineSecondary []float64    `json:"sparklineSecondary,omitempty"`
	Symbol             string       `json:"symbol,omitempty"`
	Badge              string       `json:"badge,omitempty"`
	BadgeTone          string       `json:"badgeTone,omitempty"`
	MiniBars           []float64    `json:"miniBars,omitempty"`
	Rings              []UIRingItem `json:"rings,omitempty"`
}

type UIRowItem struct {
	ID        string    `json:"id"`
	Title     string    `json:"title"`
	Subtitle  string    `json:"subtitle,omitempty"`
	Value     string    `json:"value,omitempty"`
	Badge     string    `json:"badge,omitempty"`
	BadgeTone string    `json:"badgeTone"` // neutral | accent | success | warning | critical
	Progress  *float64  `json:"progress,omitempty"`
	Action    *UIAction `json:"action,omitempty"`
}

type UIBarItem struct {
	ID        string  `json:"id"`
	Label     string  `json:"label"`
	Fraction  float64 `json:"fraction"`
	ValueText string  `json:"valueText,omitempty"`
	Tone      string  `json:"tone"` // neutral | accent | success | warning | critical
}

type UIBlock struct {
	Type               string      `json:"type"` // hero | metrics | bars | list | callout | actions | empty
	ID                 string      `json:"id"`
	Title              string      `json:"title,omitempty"`
	Style              string      `json:"style,omitempty"` // metrics: "bento"
	Value              string      `json:"value,omitempty"`
	Subtitle           string      `json:"subtitle,omitempty"`
	Message            string      `json:"message,omitempty"`
	SystemImage        string      `json:"systemImage,omitempty"`
	Progress           *float64    `json:"progress,omitempty"`
	Tone               string      `json:"tone,omitempty"`
	Sparkline          []float64   `json:"sparkline,omitempty"`
	SparklineSecondary []float64   `json:"sparklineSecondary,omitempty"`
	Actions            []UIAction  `json:"actions,omitempty"`
	Action             *UIAction   `json:"action,omitempty"`
	Items              any         `json:"items,omitempty"` // []UIMetricItem, []UIBarItem, or []UIAction
	Rows               []UIRowItem `json:"rows,omitempty"`
}

type PageDocument struct {
	Title         string     `json:"title"`
	Subtitle      string     `json:"subtitle,omitempty"`
	HeaderActions []UIAction `json:"headerActions"`
	Blocks        []UIBlock  `json:"blocks"`
	RefreshedAt   string     `json:"refreshedAt,omitempty"`
}

type PopoverDocument struct {
	Title     string    `json:"title"`
	Badge     string    `json:"badge,omitempty"`
	BadgeTone string    `json:"badgeTone"`
	Blocks    []UIBlock `json:"blocks"`
}

// MARK: - Formatting & Quota Aggregation Helpers

func floatPtr(v float64) *float64 {
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return nil
	}
	clamped := math.Max(0, math.Min(1, v))
	return &clamped
}

func intPtr(v int) *int {
	return &v
}

func formatPercent(v float64) string {
	if v > 0 && v < 1 {
		return "<1%"
	}
	return fmt.Sprintf("%.0f%%", math.Round(v))
}

func windowShortLabel(w string) string {
	switch w {
	case "fiveHour":
		return "5H"
	case "daily":
		return "日"
	case "sevenDay":
		return "周"
	case "monthly":
		return "月"
	default:
		return "总"
	}
}

func windowRemainingLabel(w string) string {
	switch w {
	case "fiveHour":
		return "5H剩"
	case "daily":
		return "日剩"
	case "sevenDay":
		return "周剩"
	case "monthly":
		return "月剩"
	default:
		return "剩余"
	}
}

func windowOrder(w string) int {
	switch w {
	case "fiveHour":
		return 1
	case "daily":
		return 2
	case "sevenDay":
		return 3
	case "monthly":
		return 4
	default:
		return 5
	}
}

func extractPeriodicQuotas(items []store.QuotaItem) []store.QuotaItem {
	var out []store.QuotaItem
	for _, q := range items {
		if q.Kind == store.QuotaKindPercent {
			out = append(out, q)
		}
	}
	sort.Slice(out, func(i, j int) bool {
		return windowOrder(out[i].Window) < windowOrder(out[j].Window)
	})
	return out
}

func extractNumericQuotas(items []store.QuotaItem) []store.QuotaItem {
	var out []store.QuotaItem
	for _, q := range items {
		if q.Kind != store.QuotaKindPercent {
			out = append(out, q)
		}
	}
	return out
}

func buildRingsForQuotas(prefix string, items []store.QuotaItem) []UIRingItem {
	periodic := extractPeriodicQuotas(items)
	if len(periodic) == 0 {
		return nil
	}
	rings := make([]UIRingItem, 0, len(periodic))
	for _, q := range periodic {
		frac := math.Max(0, math.Min(1, q.Amount/100.0))
		fCopy := frac
		rings = append(rings, UIRingItem{
			ID:       prefix + "-" + emptyWindowID(q.Window),
			Label:    windowShortLabel(q.Window),
			Value:    formatPercent(q.Amount),
			Fraction: frac,
			Tone:     uiToneForFraction(&fCopy),
			Detail:   formatResetClock(q.ResetAt),
		})
	}
	return rings
}

func emptyWindowID(w string) string {
	if strings.TrimSpace(w) == "" {
		return "overall"
	}
	return w
}

func formatCompactNumber(v float64) string {
	abs := math.Abs(v)
	switch {
	case abs >= 1_000_000_000:
		return trimTrailingZeros(fmt.Sprintf("%.2f", v/1_000_000_000)) + "B"
	case abs >= 1_000_000:
		return trimTrailingZeros(fmt.Sprintf("%.2f", v/1_000_000)) + "M"
	case abs >= 1_000:
		return trimTrailingZeros(fmt.Sprintf("%.2f", v/1_000)) + "K"
	default:
		return trimTrailingZeros(fmt.Sprintf("%.2f", v))
	}
}

func trimTrailingZeros(s string) string {
	if !strings.Contains(s, ".") {
		return s
	}
	s = strings.TrimRight(s, "0")
	s = strings.TrimRight(s, ".")
	if s == "" || s == "-0" {
		return "0"
	}
	return s
}

func formatMoneyAmount(v float64) string {
	abs := math.Abs(v)
	if abs >= 1_000 {
		return formatCompactNumber(v)
	}
	rounded := math.Round(v*100) / 100
	if math.Abs(rounded-math.Round(rounded)) < 0.005 {
		return fmt.Sprintf("%.0f", math.Round(rounded))
	}
	return fmt.Sprintf("%.2f", rounded)
}

func formatQuotaCompact(q store.QuotaItem) string {
	switch q.Kind {
	case store.QuotaKindPercent:
		return fmt.Sprintf("%s %s", windowRemainingLabel(q.Window), formatPercent(q.Amount))
	case store.QuotaKindMoney:
		cur := strings.ToUpper(strings.TrimSpace(q.Currency))
		if cur == "USD" {
			return "$" + formatMoneyAmount(q.Amount)
		}
		if cur == "CNY" || cur == "RMB" {
			return "¥" + formatMoneyAmount(q.Amount)
		}
		if cur == "" {
			return formatMoneyAmount(q.Amount)
		}
		return cur + " " + formatMoneyAmount(q.Amount)
	case store.QuotaKindPoints:
		return formatCompactNumber(q.Amount) + " 积分"
	case store.QuotaKindQuantity:
		if q.Unit != "" {
			return formatCompactNumber(q.Amount) + " " + q.Unit
		}
		return formatCompactNumber(q.Amount)
	default:
		return formatCompactNumber(q.Amount)
	}
}

func formatQuotaList(items []store.QuotaItem) string {
	if len(items) == 0 {
		return ""
	}
	parts := make([]string, 0, len(items))
	for _, item := range items {
		parts = append(parts, formatQuotaCompact(item))
	}
	return strings.Join(parts, " · ")
}

func mostConstrainedMetric(items []store.QuotaItem) *store.QuotaItem {
	var bestPercent *store.QuotaItem
	for i := range items {
		if items[i].Kind == store.QuotaKindPercent {
			if bestPercent == nil || items[i].Amount < bestPercent.Amount {
				cp := items[i]
				bestPercent = &cp
			}
		}
	}
	if bestPercent != nil {
		return bestPercent
	}
	if len(items) > 0 {
		cp := items[0]
		return &cp
	}
	return nil
}

func fractionFromQuota(items []store.QuotaItem) *float64 {
	m := mostConstrainedMetric(items)
	if m == nil || m.Kind != store.QuotaKindPercent {
		return nil
	}
	return floatPtr(m.Amount / 100.0)
}

func uiToneForFraction(frac *float64) string {
	if frac == nil {
		return "neutral"
	}
	if *frac < 0.15 {
		return "critical"
	}
	if *frac < 0.40 {
		return "warning"
	}
	return "success"
}

func menuBarToneForFraction(frac *float64) string {
	if frac == nil {
		return "neutral"
	}
	if *frac < 0.15 {
		return "critical"
	}
	if *frac < 0.40 {
		return "warning"
	}
	return "healthy"
}

func hostDisplayName(rawURL string) string {
	u, err := url.Parse(rawURL)
	if err != nil || u.Host == "" {
		return rawURL
	}
	return u.Host
}

func formatShortClock(iso string) string {
	if iso == "" {
		return ""
	}
	t, err := time.Parse(time.RFC3339, iso)
	if err != nil {
		return ""
	}
	return t.Local().Format("15:04")
}

func formatResetClock(iso string) string {
	if iso == "" {
		return ""
	}
	t, err := time.Parse(time.RFC3339, iso)
	if err != nil {
		return ""
	}
	return t.Local().Format("01-02 15:04") + " 重置"
}

// ProviderAggregation strictly aggregates quotas across enabled credentials only when units are compatible
// and never treats missing readings as zero.
type ProviderAggregation struct {
	Summary        string
	Fraction       *float64
	CombinedQuotas []store.QuotaItem
	HasAttention   bool
	ReadableCount  int
	EnabledCount   int
}

func AggregateProvider(p store.ProviderRecord) ProviderAggregation {
	var enabled []store.CredentialRecord
	for _, c := range p.Credentials {
		if c.Enabled {
			enabled = append(enabled, c)
		}
	}
	agg := ProviderAggregation{EnabledCount: len(enabled)}
	if len(p.Credentials) == 0 {
		agg.Summary = "未添加 Key"
		return agg
	}
	if len(enabled) == 0 {
		agg.Summary = "全部停用"
		return agg
	}

	var withQuota []store.CredentialRecord
	allUnsupported := true
	allNotEntitled := true
	for _, c := range enabled {
		if c.ConnectionState == "failed" || c.QuotaError != "" || c.InvocationState == "failed" {
			agg.HasAttention = true
		}
		if len(c.Quotas) > 0 {
			withQuota = append(withQuota, c)
		}
		if !c.QuotaUnsupported {
			allUnsupported = false
		}
		if !c.QuotaNotEntitled {
			allNotEntitled = false
		}
	}
	agg.ReadableCount = len(withQuota)
	if len(withQuota) == 0 {
		switch {
		case allNotEntitled:
			agg.Summary = "未开通订阅"
		case allUnsupported:
			agg.Summary = "不支持查额"
		default:
			agg.Summary = "额度未读取"
		}
		return agg
	}

	// Single enabled credential -> direct readout.
	if len(enabled) == 1 {
		agg.Summary = formatQuotaList(withQuota[0].Quotas)
		agg.Fraction = fractionFromQuota(withQuota[0].Quotas)
		agg.CombinedQuotas = append([]store.QuotaItem(nil), withQuota[0].Quotas...)
		if agg.Fraction != nil && *agg.Fraction < 0.30 {
			agg.HasAttention = true
		}
		return agg
	}

	// Partial coverage: do not treat missing credentials as zero.
	if len(withQuota) < len(enabled) {
		agg.Summary = fmt.Sprintf("%d/%d 把额度已读", len(withQuota), len(enabled))
		return agg
	}

	// Build identity maps to ensure compatible units across all enabled keys.
	type metricIdentity struct {
		kind     string
		window   string
		currency string
		unit     string
	}
	var firstKeys []metricIdentity
	maps := make([]map[metricIdentity]float64, 0, len(withQuota))
	for idx, c := range withQuota {
		m := make(map[metricIdentity]float64, len(c.Quotas))
		for _, q := range c.Quotas {
			id := metricIdentity{kind: q.Kind, window: q.Window, currency: q.Currency, unit: q.Unit}
			if _, dup := m[id]; dup {
				agg.Summary = "口径不一致"
				return agg
			}
			m[id] = q.Amount
		}
		if idx == 0 {
			for id := range m {
				firstKeys = append(firstKeys, id)
			}
		} else {
			if len(m) != len(firstKeys) {
				agg.Summary = "口径不一致"
				return agg
			}
			for _, id := range firstKeys {
				if _, ok := m[id]; !ok {
					agg.Summary = "口径不一致"
					return agg
				}
			}
		}
		maps = append(maps, m)
	}

	sort.Slice(firstKeys, func(i, j int) bool {
		a, b := firstKeys[i], firstKeys[j]
		if a.kind != b.kind {
			return a.kind < b.kind
		}
		if a.window != b.window {
			return a.window < b.window
		}
		if a.currency != b.currency {
			return a.currency < b.currency
		}
		return a.unit < b.unit
	})

	combined := make([]store.QuotaItem, 0, len(firstKeys))
	onlyPercent := true
	for _, id := range firstKeys {
		if id.kind != store.QuotaKindPercent {
			onlyPercent = false
		}
		var val float64
		if id.kind == store.QuotaKindPercent {
			val = math.Inf(1)
			for _, m := range maps {
				if m[id] < val {
					val = m[id]
				}
			}
		} else {
			for _, m := range maps {
				val += m[id]
			}
		}
		combined = append(combined, store.QuotaItem{
			Kind:     id.kind,
			Window:   id.window,
			Currency: id.currency,
			Unit:     id.unit,
			Amount:   val,
		})
	}
	prefix := "合计 "
	if onlyPercent {
		prefix = "池内最低 "
	}
	agg.Summary = prefix + formatQuotaList(combined)
	agg.Fraction = fractionFromQuota(combined)
	agg.CombinedQuotas = combined
	if agg.Fraction != nil && *agg.Fraction < 0.30 {
		agg.HasAttention = true
	}
	return agg
}
