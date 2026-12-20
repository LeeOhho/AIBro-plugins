package service

import (
	"fmt"
	"math"
	"net/url"
	"slices"
	"sort"
	"strings"
	"time"

	"aibro.plugins/ai-subscriptions/internal/store"
)

const (
	PluginID      = "com.aibro.plugin.ai-subscriptions"
	PluginName    = "AI 订阅"
	PluginNameEn  = "AI Subscriptions"
	PluginVersion = "1.17.1"
)

func tr(en bool, zh, enStr string) string {
	if en {
		return enStr
	}
	return zh
}

func pluginTitle(en bool) string {
	return tr(en, PluginName, PluginNameEn)
}

// MARK: - AI Bro v1.2.2 Declarative UI & Menu Bar Wire Models

type MenuBarPayload struct {
	SidebarText            string   `json:"sidebarText"`
	SidebarAttention       bool     `json:"sidebarAttention"`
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
	Slider       bool           `json:"slider,omitempty"`
	Key          string         `json:"key"`
	Label        string         `json:"label"`
	Kind         string         `json:"kind"` // text | secret | multiline | toggle | choice
	Placeholder  string         `json:"placeholder,omitempty"`
	DefaultValue any            `json:"defaultValue,omitempty"`
	Required     bool           `json:"required,omitempty"`
	Choices      []OptionChoice `json:"choices,omitempty"`
}

type UIFormAlternative struct {
	ID    string `json:"id"`
	Title string `json:"title"`
}

type UIFormSpec struct {
	Alternative *UIFormAlternative `json:"alternative,omitempty"`
	Title       string             `json:"title"`
	Subtitle    string             `json:"subtitle,omitempty"`
	SubmitTitle string             `json:"submitTitle"`
	Fields      []UIFormField      `json:"fields"`
}

type UIAction struct {
	OpenInWindow bool        `json:"openInWindow,omitempty"`
	ID           string      `json:"id"`
	Title        string      `json:"title"`
	SystemImage  string      `json:"systemImage,omitempty"`
	Style        string      `json:"style"` // primary | secondary | quiet | destructive
	Payload      any         `json:"payload,omitempty"`
	Form         *UIFormSpec `json:"form,omitempty"`
}

type UIRingItem struct {
	ID       string  `json:"id"`
	Label    string  `json:"label"`
	Value    string  `json:"value"`
	Fraction float64 `json:"fraction"`
	Tone     string  `json:"tone"` // neutral | accent | success | warning | critical
	Detail   string  `json:"detail,omitempty"`
	Series   string  `json:"series,omitempty"` // v2.8.0: series1..series6
}

type UIChartScale struct {
	Mode           string   `json:"mode,omitempty"` // raw | normalized
	Unit           string   `json:"unit,omitempty"`
	Min            *float64 `json:"min,omitempty"`
	Max            *float64 `json:"max,omitempty"`
	Benchmark      *float64 `json:"benchmark,omitempty"`
	BenchmarkLabel string   `json:"benchmarkLabel,omitempty"`
	Labels         []string `json:"labels,omitempty"`
}

type UIVisual struct {
	Form             string        `json:"form,omitempty"`             // track | segments | ring | readout | wash
	Segments         any           `json:"segments,omitempty"`         // int (4...48) or "auto" (v2.8.0+)
	DialStyle        string        `json:"dialStyle,omitempty"`        // arc270 | ring360
	BarStyle         string        `json:"barStyle,omitempty"`         // skyline | capsules | ranked
	CurveStyle       string        `json:"curveStyle,omitempty"`       // smooth | step | linear
	TraceLayout      string        `json:"traceLayout,omitempty"`      // overlay | mirror
	CardLayout       string        `json:"cardLayout,omitempty"`       // stacked | split
	Series           string        `json:"series,omitempty"`           // series1..series6
	SecondarySeries  string        `json:"secondarySeries,omitempty"`  // series1..series6
	Scale            *UIChartScale `json:"scale,omitempty"`            // v2.8.0 ui.chartRawScale
	ShowGrid         *bool         `json:"showGrid,omitempty"`         // v2.8.0
	ShowTicks        *bool         `json:"showTicks,omitempty"`        // v2.8.0
	ShowBenchmark    *bool         `json:"showBenchmark,omitempty"`    // v2.8.0
	ThermalGradient  *bool         `json:"thermalGradient,omitempty"`  // v2.8.0
	InteractiveProbe *bool         `json:"interactiveProbe,omitempty"` // v2.8.0
	ShowsValue       *bool         `json:"showsValue,omitempty"`       // optional override for rings
}

type UICompositionSegment struct {
	ID        string  `json:"id"`
	Label     string  `json:"label"`
	Value     float64 `json:"value"`
	ValueText string  `json:"valueText,omitempty"`
	Detail    string  `json:"detail,omitempty"`
	Tone      string  `json:"tone,omitempty"`
	Series    string  `json:"series,omitempty"`
}

const (
	ActivityIdle    = "idle"
	ActivityRunning = "running"
	ActivityDone    = "done"
)

type UIMetricItem struct {
	Expanded           map[string]any `json:"expanded,omitempty"`
	specialized        bool
	Tabs               []UIAction   `json:"tabs,omitempty"`
	Choices            []UIAction   `json:"choices,omitempty"`
	Disclosure         *UIAction    `json:"disclosure,omitempty"`
	ID                 string       `json:"id"`
	Label              string       `json:"label"`
	Value              string       `json:"value"`
	Unit               string       `json:"unit,omitempty"`
	Detail             string       `json:"detail,omitempty"`
	Progress           *float64     `json:"progress,omitempty"`
	Visual             *UIVisual    `json:"visual,omitempty"`
	Tone               string       `json:"tone"` // neutral | accent | success | warning | critical
	Sparkline          []float64    `json:"sparkline,omitempty"`
	SparklineSecondary []float64    `json:"sparklineSecondary,omitempty"`
	Symbol             string       `json:"symbol,omitempty"`
	Badge              string       `json:"badge,omitempty"`
	BadgeTone          string       `json:"badgeTone,omitempty"`
	MiniBars           []float64    `json:"miniBars,omitempty"`
	Rings              []UIRingItem `json:"rings,omitempty"`
	Span               *int         `json:"span,omitempty"`  // v2.8.0: 1...3 Bento column span
	State              string       `json:"state,omitempty"` // idle | running | done (host v2.7.1 ui.activityState)
}

type UIRowItem struct {
	ID             string    `json:"id"`
	Title          string    `json:"title"`
	Symbol         string    `json:"symbol,omitempty"`
	Subtitle       string    `json:"subtitle,omitempty"`
	SecondaryValue string    `json:"secondaryValue,omitempty"`
	Value          string    `json:"value,omitempty"`
	Badge          string    `json:"badge,omitempty"`
	BadgeTone      string    `json:"badgeTone"` // neutral | accent | success | warning | critical
	Progress       *float64  `json:"progress,omitempty"`
	Visual         *UIVisual `json:"visual,omitempty"`
	Action         *UIAction `json:"action,omitempty"`
	IndentLevel    *int      `json:"indentLevel,omitempty"`
	State          string    `json:"state,omitempty"` // idle | running | done (host v2.7.1 ui.activityState)
}

type UIBarItem struct {
	ID        string  `json:"id"`
	Label     string  `json:"label"`
	Fraction  float64 `json:"fraction"`
	ValueText string  `json:"valueText,omitempty"`
	Tone      string  `json:"tone"` // neutral | accent | success | warning | critical
}

type UIBlock struct {
	Panel              map[string]any         `json:"panel,omitempty"`
	Type               string                 `json:"type"` // hero | metrics | bars | composition | list | callout | actions | empty
	ID                 string                 `json:"id"`
	Title              string                 `json:"title,omitempty"`
	Style              string                 `json:"style,omitempty"`  // metrics: "bento"
	Layout             string                 `json:"layout,omitempty"` // list: "standard" | "compact"
	Value              string                 `json:"value,omitempty"`
	Unit               string                 `json:"unit,omitempty"`
	Subtitle           string                 `json:"subtitle,omitempty"`
	TotalText          string                 `json:"totalText,omitempty"` // composition (v2.8.0+)
	Message            string                 `json:"message,omitempty"`
	SystemImage        string                 `json:"systemImage,omitempty"`
	Progress           *float64               `json:"progress,omitempty"`
	Visual             *UIVisual              `json:"visual,omitempty"`
	Tone               string                 `json:"tone,omitempty"`
	State              string                 `json:"state,omitempty"` // hero: idle | running | done (host v2.7.1 ui.activityState)
	Sparkline          []float64              `json:"sparkline,omitempty"`
	SparklineSecondary []float64              `json:"sparklineSecondary,omitempty"`
	Actions            []UIAction             `json:"actions,omitempty"`
	Action             *UIAction              `json:"action,omitempty"`
	Items              any                    `json:"items,omitempty"`    // []UIMetricItem, []UIBarItem, or []UIAction
	Rows               []UIRowItem            `json:"rows,omitempty"`     // list
	Segments           []UICompositionSegment `json:"segments,omitempty"` // composition (v2.8.0+)
}

type PageDocument struct {
	TransientSession string     `json:"transientSession,omitempty"`
	FormError        string     `json:"formError,omitempty"`
	Title            string     `json:"title"`
	Subtitle         string     `json:"subtitle,omitempty"`
	HeaderActions    []UIAction `json:"headerActions"`
	Blocks           []UIBlock  `json:"blocks"`
	RefreshedAt      string     `json:"refreshedAt,omitempty"`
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

func rawFloatPtr(v float64) *float64 {
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return nil
	}
	cp := v
	return &cp
}

func intPtr(v int) *int {
	return &v
}

func boolPtr(v bool) *bool {
	return &v
}

func formatPercent(v float64) string {
	if v > 0 && v < 1 {
		return "<1%"
	}
	return fmt.Sprintf("%.0f%%", math.Round(v))
}

func windowShortLabel(w string) string {
	return windowShortLabelLocalized(w, false)
}

func windowShortLabelLocalized(w string, en bool) string {
	switch w {
	case "fiveHour":
		return "5H"
	case "daily":
		return tr(en, "日", "1D")
	case "sevenDay":
		return tr(en, "周", "7D")
	case "monthly":
		return tr(en, "月", "Mo")
	default:
		return tr(en, "总", "All")
	}
}

func windowRemainingLabel(w string) string {
	return windowRemainingLabelLocalized(w, false)
}

func windowRemainingLabelLocalized(w string, en bool) string {
	switch w {
	case "fiveHour":
		return tr(en, "5H", "5H")
	case "daily":
		return tr(en, "日", "1D")
	case "sevenDay":
		return tr(en, "周", "7D")
	case "monthly":
		return tr(en, "月", "Mo")
	default:
		return tr(en, "余", "Left")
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
	sort.SliceStable(out, func(i, j int) bool {
		if (out[i].Scope == "") != (out[j].Scope == "") {
			return out[i].Scope == ""
		}
		return windowOrder(out[i].Window) < windowOrder(out[j].Window)
	})
	return out
}

func consumptionOnly(q store.QuotaItem) bool {
	return q.Kind == store.QuotaKindQuantity && q.Unit == "已用 tok"
}

func extractNumericQuotas(items []store.QuotaItem) []store.QuotaItem {
	var out []store.QuotaItem
	for _, q := range items {
		if q.Kind != store.QuotaKindPercent && !consumptionOnly(q) {
			out = append(out, q)
		}
	}
	return out
}

func buildRingsForQuotas(prefix string, items []store.QuotaItem) []UIRingItem {
	return buildRingsForQuotasLocalized(prefix, items, false)
}

func buildRingsForQuotasLocalized(prefix string, items []store.QuotaItem, en bool) []UIRingItem {
	periodic := extractPeriodicQuotas(items)
	if len(periodic) == 0 {
		return nil
	}
	rings := make([]UIRingItem, 0, len(periodic))
	for _, q := range periodic {
		frac := math.Max(0, math.Min(1, q.Amount/100.0))
		fCopy := frac
		rings = append(rings, UIRingItem{
			ID:       prefix + "-" + quotaWindowID(q),
			Label:    periodLabel(q, true, en),
			Value:    formatPercent(q.Amount),
			Fraction: frac,
			Tone:     uiToneForFraction(&fCopy),
			Detail:   formatResetClockLocalized(q.ResetAt, en),
		})
	}
	return rings
}

func quotaWindowID(q store.QuotaItem) string {
	id := emptyWindowID(q.Window)
	if q.Scope != "" {
		id += "-" + q.Scope
	}
	return id
}
func emptyWindowID(w string) string {
	if strings.TrimSpace(w) == "" {
		return "overall"
	}
	return w
}

func formatCompactNumber(v float64) string {
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return "—"
	}
	magnitude := math.Abs(v)
	divisor, unit := 1.0, ""
	switch {
	case magnitude >= 1_000_000_000:
		divisor, unit = 1_000_000_000, "B"
	case magnitude >= 1_000_000:
		divisor, unit = 1_000_000, "M"
	case magnitude >= 1_000:
		divisor, unit = 1_000, "k"
	}
	rounded := math.Round(magnitude*100/divisor) / 100
	if unit != "B" && rounded >= 1_000 {
		rounded = 999.99
	}
	if rounded == 0 && v != 0 {
		if v < 0 {
			return ">-0.01"
		}
		return "<0.01"
	}
	return trimTrailingZeros(fmt.Sprintf("%.2f", math.Copysign(rounded, v))) + unit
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

func formatQuotaCompact(q store.QuotaItem) string {
	return formatQuotaCompactLocalized(q, false)
}

func formatQuotaCompactLocalized(q store.QuotaItem, en bool) string {
	switch q.Kind {
	case store.QuotaKindPercent:
		label := windowRemainingLabelLocalized(q.Window, en)
		if q.Scope != "" {
			label = periodLabel(q, true, en)
		}
		if q.Unlimited {
			return label + " ∞"
		}
		return fmt.Sprintf("%s %s", label, formatPercent(q.Amount))
	case store.QuotaKindMoney:
		cur := strings.ToUpper(strings.TrimSpace(q.Currency))
		if cur == "USD" {
			return "$" + formatCompactNumber(q.Amount)
		}
		if cur == "CNY" || cur == "RMB" {
			return "¥" + formatCompactNumber(q.Amount)
		}
		if cur == "" {
			return formatCompactNumber(q.Amount)
		}
		return cur + " " + formatCompactNumber(q.Amount)
	case store.QuotaKindPoints:
		return formatCompactNumber(q.Amount) + tr(en, " 积分", " pts")
	case store.QuotaKindQuantity:
		if q.Unit != "" {
			unit := q.Unit
			if unit == "额度" {
				unit = tr(en, "额度", "units")
			} else if unit == "requests" {
				unit = tr(en, "次", "requests")
			}
			return formatCompactNumber(q.Amount) + " " + unit
		}
		return formatCompactNumber(q.Amount)
	default:
		return formatCompactNumber(q.Amount)
	}
}

func formatQuotaList(items []store.QuotaItem) string {
	return formatQuotaListLocalized(items, false)
}

func formatQuotaListLocalized(items []store.QuotaItem, en bool) string {
	if len(items) == 0 {
		return ""
	}
	parts := make([]string, 0, len(items))
	for _, item := range items {
		parts = append(parts, formatQuotaCompactLocalized(item, en))
	}
	return strings.Join(parts, " · ")
}

// A model-specific ceiling is not the account allowance. Use it as the
// headline only when there is no unscoped reading.
func quotaBindsBefore(a, b store.QuotaItem) bool {
	if a.Unlimited != b.Unlimited {
		return !a.Unlimited
	}
	if (a.Scope == "") != (b.Scope == "") {
		return a.Scope == ""
	}
	return a.Amount < b.Amount
}
func mostConstrainedMetric(items []store.QuotaItem) *store.QuotaItem {
	var bestPercent *store.QuotaItem
	for i := range items {
		if items[i].Kind == store.QuotaKindPercent {
			if bestPercent == nil || quotaBindsBefore(items[i], *bestPercent) {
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
	if m == nil || m.Kind != store.QuotaKindPercent || m.Unlimited {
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
	return formatResetClockLocalized(iso, false)
}

func formatResetClockLocalized(iso string, en bool) string {
	if iso == "" {
		return ""
	}
	t, err := time.Parse(time.RFC3339, iso)
	if err != nil {
		return ""
	}
	return tr(en, t.Local().Format("01-02 15:04")+" 重置", "Resets "+t.Local().Format("01-02 15:04"))
}

// ProviderAggregation strictly aggregates quotas across enabled credentials only when units are compatible
// and never treats missing readings as zero. Account-scoped providers (e.g. DeepSeek / OpenAI) share one
// balance across keys instead of summing them.
type ProviderAggregation struct {
	Summary         string
	Fraction        *float64
	CombinedQuotas  []store.QuotaItem
	IsSharedQuota   bool
	UsesCachedQuota bool
	HasAttention    bool
	ReadableCount   int
	EnabledCount    int
}

func resolveProviderQuotaShared(p store.ProviderRecord, withQuota []store.CredentialRecord) bool {
	// A wallet embedded in a token response is never a per-key allowance,
	// even if a provider used to expose independent, finite key balances.
	for _, c := range withQuota {
		if len(c.Quotas) == 1 && c.Quotas[0].Scope == store.QuotaScopeAccount {
			return true
		}
	}
	switch p.QuotaAggregation {
	case store.QuotaAggShared:
		return true
	case store.QuotaAggSum:
		return false
	}
	if store.InferQuotaScopeFromURL(p.BaseURL) == store.QuotaScopeAccount {
		return true
	}
	hasAccount := false
	hasKey := false
	for _, c := range withQuota {
		switch c.QuotaScope {
		case store.QuotaScopeAccount:
			hasAccount = true
		case store.QuotaScopeKey:
			hasKey = true
		}
	}
	return hasAccount && !hasKey
}

// Only current measurements belong in the popover, menu icon and badge.
// Keep the configured credential so incomplete pools cannot appear complete.
func liveProviderQuota(p store.ProviderRecord, en bool) ProviderAggregation {
	cloned := false
	for i, c := range p.Credentials {
		if len(c.Quotas) == 0 {
			continue
		}
		failed := c.QuotaError != "" || c.ConnectionState == "failed" || c.QuotaNotEntitled || c.QuotaUnsupported
		if !failed && !slices.ContainsFunc(c.Quotas, legacyCounter) {
			continue
		}
		if !cloned {
			p.Credentials = slices.Clone(p.Credentials)
			cloned = true
		}
		if failed {
			p.Credentials[i].Quotas = nil
		} else {
			p.Credentials[i].Quotas = slices.DeleteFunc(slices.Clone(c.Quotas), legacyCounter)
		}
	}
	return AggregateProviderLocalized(p, en)
}

func AggregateProvider(p store.ProviderRecord) ProviderAggregation {
	return AggregateProviderLocalized(p, false)
}

func AggregateProviderLocalized(p store.ProviderRecord, en bool) ProviderAggregation {
	var enabled []store.CredentialRecord
	for _, c := range p.Credentials {
		if c.Enabled {
			// Never show cached consumption from previous releases as a balance.
			if slices.ContainsFunc(c.Quotas, consumptionOnly) {
				c.Quotas = slices.DeleteFunc(slices.Clone(c.Quotas), consumptionOnly)
			}
			enabled = append(enabled, c)
		}
	}
	agg := ProviderAggregation{EnabledCount: len(enabled)}
	if len(p.Credentials) == 0 {
		agg.Summary = tr(en, "未添加 Key", "No keys")
		return agg
	}
	if len(enabled) == 0 {
		agg.Summary = tr(en, "已停用", "Disabled")
		return agg
	}

	// A low limit or failed model invocation says nothing about quota freshness.
	cached := func(c store.CredentialRecord) bool {
		return c.QuotaError != "" || c.ConnectionState == "failed"
	}
	var withQuota []store.CredentialRecord
	quotaFailed := false
	allUnsupported := true
	allNotEntitled := true
	for _, c := range enabled {
		if c.ConnectionState == "failed" || c.QuotaError != "" || c.InvocationState == "failed" {
			agg.HasAttention = true
		}
		if len(c.Quotas) > 0 {
			withQuota = append(withQuota, c)
			agg.UsesCachedQuota = agg.UsesCachedQuota || cached(c)
		}
		if c.QuotaError != "" && c.ConnectionState == "connected" && hasQuotaRoute(&c) {
			quotaFailed = true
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
		case quotaFailed:
			agg.Summary = tr(en, "查额暂不可用", "Quota unavailable")
		case agg.HasAttention:
			agg.Summary = "—"
		case allNotEntitled:
			agg.Summary = tr(en, "未开通", "Not entitled")
		case allUnsupported:
			agg.Summary = tr(en, "不支持查额", "Unsupported")
		default:
			agg.Summary = "—"
		}
		return agg
	}

	// Single enabled credential -> direct readout.
	if len(enabled) == 1 {
		agg.Summary = formatQuotaListLocalized(withQuota[0].Quotas, en)
		agg.Fraction = fractionFromQuota(withQuota[0].Quotas)
		agg.CombinedQuotas = append([]store.QuotaItem(nil), withQuota[0].Quotas...)
		if agg.Fraction != nil && *agg.Fraction < 0.20 {
			agg.HasAttention = true
		}
		return agg
	}

	// Never add a key allowance to its account wallet.
	var accountScoped, keyScoped bool
	for _, c := range withQuota {
		accountScoped = accountScoped || c.QuotaScope == store.QuotaScopeAccount
		keyScoped = keyScoped || c.QuotaScope == store.QuotaScopeKey
	}
	if accountScoped && keyScoped {
		agg.Summary = tr(en, "口径不一致", "Mixed scopes")
		return agg
	}

	// Account-scoped / explicitly shared providers: all keys share one account wallet,
	// so NEVER sum balances across keys. Pick the freshest (tie-break: lowest) reading.
	if resolveProviderQuotaShared(p, withQuota) {
		rep := pickRepresentativeSharedCredential(withQuota)
		agg.IsSharedQuota = true
		agg.UsesCachedQuota = cached(rep)
		agg.Summary = formatQuotaListLocalized(rep.Quotas, en)
		agg.Fraction = fractionFromQuota(rep.Quotas)
		agg.CombinedQuotas = append([]store.QuotaItem(nil), rep.Quotas...)
		if agg.Fraction != nil && *agg.Fraction < 0.20 {
			agg.HasAttention = true
		}
		return agg
	}

	// Partial coverage for independent-key pools: do not treat missing credentials as zero.
	if len(withQuota) < len(enabled) {
		agg.Summary = tr(en, fmt.Sprintf("%d/%d 已读", len(withQuota), len(enabled)), fmt.Sprintf("%d/%d read", len(withQuota), len(enabled)))
		return agg
	}

	// Build identity maps to ensure compatible units across all enabled keys.
	type metricIdentity struct {
		scope, pool string
		kind        string
		window      string
		currency    string
		unit        string
	}
	var firstKeys []metricIdentity
	maps := make([]map[metricIdentity]store.QuotaItem, 0, len(withQuota))
	for idx, c := range withQuota {
		m := make(map[metricIdentity]store.QuotaItem, len(c.Quotas))
		for _, q := range c.Quotas {
			id := metricIdentity{kind: q.Kind, window: q.Window, currency: q.Currency, unit: q.Unit, scope: q.Scope, pool: q.Pool}
			if _, dup := m[id]; dup {
				agg.Summary = tr(en, "口径不一致", "Mixed units")
				return agg
			}
			m[id] = q
		}
		if idx == 0 {
			for id := range m {
				firstKeys = append(firstKeys, id)
			}
		} else {
			if len(m) != len(firstKeys) {
				agg.Summary = tr(en, "口径不一致", "Mixed units")
				return agg
			}
			for _, id := range firstKeys {
				if _, ok := m[id]; !ok {
					agg.Summary = tr(en, "口径不一致", "Mixed units")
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
		if a.scope != b.scope {
			return a.scope < b.scope
		}
		if a.pool != b.pool {
			return a.pool < b.pool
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
	for _, id := range firstKeys {
		selected := maps[0][id]
		for _, m := range maps[1:] {
			other := m[id]
			if id.kind == store.QuotaKindPercent {
				if quotaBindsBefore(other, selected) {
					selected = other
				} else if selected.Amount == other.Amount && other.Unlimited == selected.Unlimited && selected.ResetAt != other.ResetAt {
					selected.ResetAt = ""
				}
			} else {
				selected.Amount += other.Amount
				if selected.ResetAt != other.ResetAt {
					selected.ResetAt = ""
				}
			}
		}
		combined = append(combined, selected)
	}
	agg.Summary = formatQuotaListLocalized(combined, en)
	agg.Fraction = fractionFromQuota(combined)
	agg.CombinedQuotas = combined
	if agg.Fraction != nil && *agg.Fraction < 0.20 {
		agg.HasAttention = true
	}
	return agg
}

func pickRepresentativeSharedCredential(withQuota []store.CredentialRecord) store.CredentialRecord {
	best := withQuota[0]
	bestTime := parseRFC3339OrZero(best.LastCheckedAt)
	bestAmt := primaryQuotaAmount(best.Quotas)

	for _, c := range withQuota[1:] {
		ct := parseRFC3339OrZero(c.LastCheckedAt)
		ca := primaryQuotaAmount(c.Quotas)
		if ct.After(bestTime) || (ct.Equal(bestTime) && ca < bestAmt) {
			best = c
			bestTime = ct
			bestAmt = ca
		}
	}
	return best
}

func parseRFC3339OrZero(raw string) time.Time {
	if raw == "" {
		return time.Time{}
	}
	t, err := time.Parse(time.RFC3339, raw)
	if err != nil {
		return time.Time{}
	}
	return t
}

func primaryQuotaAmount(items []store.QuotaItem) float64 {
	if m := mostConstrainedMetric(items); m != nil {
		return m.Amount
	}
	return 0
}

// quotasLookSameAccount reports whether two quota snapshots look like readings from the same
// shared account wallet (matching units/windows and amounts within minor recent-spend drift).
func quotasLookSameAccount(a, b []store.QuotaItem) bool {
	if len(a) == 0 || len(a) != len(b) {
		return false
	}
	type qKey struct {
		scope, pool string
		kind        string
		window      string
		currency    string
		unit        string
	}
	am := make(map[qKey]float64, len(a))
	for _, q := range a {
		am[qKey{kind: q.Kind, window: q.Window, currency: q.Currency, unit: q.Unit, scope: q.Scope, pool: q.Pool}] = q.Amount
	}
	if len(am) != len(a) {
		return false
	}
	for _, q := range b {
		k := qKey{kind: q.Kind, window: q.Window, currency: q.Currency, unit: q.Unit, scope: q.Scope, pool: q.Pool}
		av, ok := am[k]
		if !ok {
			return false
		}
		diff := math.Abs(av - q.Amount)
		if q.Kind == store.QuotaKindPercent {
			if diff > 2.0 {
				return false
			}
		} else {
			tol := math.Max(0.05, 0.005*math.Max(math.Abs(av), math.Abs(q.Amount)))
			if diff > tol {
				return false
			}
		}
	}
	return true
}
