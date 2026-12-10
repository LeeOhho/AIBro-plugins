import AIBroDomain
import Foundation

public struct LocalUsageOptions: Equatable, Sendable {
    public var defaultWindow: UsageDashboardWindow = .hours24
    public var menuBarMetric: String = "total" // total | cache_hit | top_model

    public init(defaultWindow: UsageDashboardWindow = .hours24, menuBarMetric: String = "total") {
        self.defaultWindow = defaultWindow
        self.menuBarMetric = menuBarMetric
    }

    public mutating func apply(raw: [String: Any]) {
        if let rawWin = raw["defaultWindow"] as? String,
           let parsed = UsageDashboardWindow(rawValue: rawWin) {
            defaultWindow = parsed
        }
        if let rawMetric = raw["menuBarMetric"] as? String,
           ["total", "cache_hit", "top_model"].contains(rawMetric) {
            menuBarMetric = rawMetric
        }
    }
}

/// Three-state visual telemetry for in-place scan / historical backfill morphing
/// without adding or removing blocks (keeps block IDs constant for damped host transitions).
public enum UsageScanVisualState: Equatable, Sendable {
    case idle
    case scanning(progress: Double, currentSource: String?, completedSources: Int, totalSources: Int)
    case completed(addedTokens: Int64, totalSources: Int)

    public var isScanning: Bool {
        if case .scanning = self { return true }
        return false
    }
}

/// Distribution dimension shown in the bottom section of the Main Page (zero extra blocks).
public enum UsageDistributionMode: String, Equatable, Sendable {
    case tools
    case projects
}

/// Builds Host-First native declarative documents (`PluginPageDocument`, `PluginPopoverDocument`, `PluginMenuBarPayload`)
/// for `com.aibro.plugin.local-usage` (AI 用量 v1.2.2):
/// - Strict Direction A (Host v2.7.1 `ui.activityState` + v1.4.0 `ui.visual` + `unit` optical splitting).
/// - 380pt Popover fits within v2.7.1 quantitative one-screen budget (~251pt core < 272pt preview, ~456pt total <= 460pt):
///   pure 3-way window rail -> 3-state morphing `pop-hero` (`state: running/done`, `log1p` dual-track I/O sparkline)
///   -> 2 compact 3-row Bento cards (zero `detail`, `readout` speed card so `pop-hero` stays the sole popover sparkline)
///   -> single-line `indentLevel: 1` tool->model tree (<= 6 rows).
/// - 758pt+ Main Page: zero `headerActions` -> 3-way window rail -> optional focused-tool banner ->
///   3 distinct Bento KPI cards (`readout`/scan `segments:16` + `state`, `track`, independent speed `sparkline`) ->
///   VU trend `bars` (equal 60m rolling 24h buckets, single Signal Orange peak + average anchor) ->
///   collapsible Top-6 compact models (closed tail accounting >20) -> click-to-focus Tools / Projects switch.
public enum UsageDeclarativePresenter {
    public static let pluginID = "com.aibro.plugin.local-usage"
    public static let pluginVersion = "1.2.3"

    /// Host v1.3.0+ renders native 24pt indented tree rows with a 6pt dot when `indentLevel >= 1`.
    public static func supportsHierarchicalListRows(hostVersion: String?) -> Bool {
        guard let raw = hostVersion?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        let core = raw.split(separator: "-", maxSplits: 1).first.map(String.init) ?? raw
        let parts = core.split(separator: ".").compactMap { Int($0) }
        guard parts.count >= 2 else { return true }
        return parts[0] > 1 || (parts[0] == 1 && parts[1] >= 3)
    }

    // MARK: - Formatting & Normalization

    /// Compact token formatting: `219M`, `25M`, `6.6M`, `812K`, `4.2K`, `950`.
    public static func formatCompactTokens(_ count: Int64, hero: Bool = false) -> String {
        let value = Double(max(0, count))
        if value >= 1_000_000_000 {
            let b = value / 1_000_000_000.0
            if b >= 100 { return String(format: "%.0fB", b) }
            if b >= 10 { return String(format: "%.1fB", b) }
            return trimTrailingZero(String(format: hero ? "%.2f" : "%.1f", b)) + "B"
        }
        if value >= 1_000_000 {
            let m = value / 1_000_000.0
            if hero {
                if m >= 100 { return trimTrailingZero(String(format: "%.1f", m)) + "M" }
                return trimTrailingZero(String(format: "%.1f", m)) + "M"
            }
            if m >= 10 { return String(format: "%.0fM", m) }
            return trimTrailingZero(String(format: "%.1f", m)) + "M"
        }
        if value >= 1_000 {
            let k = value / 1_000.0
            if k >= 10 { return String(format: "%.0fK", k) }
            return trimTrailingZero(String(format: "%.1f", k)) + "K"
        }
        return "\(max(0, count))"
    }

    /// Formats compact token counts along with an explicit suffix `unit` (`B` / `M` / `K`) so Host v1.4.0+
    /// splits digits and unit cleanly on the optical baseline. Always guarantees `value.hasSuffix(unit)`.
    public static func formatCompactTokensWithUnit(_ count: Int64, hero: Bool = false) -> (value: String, unit: String?) {
        let formatted = formatCompactTokens(count, hero: hero)
        if let last = formatted.last, last == "B" || last == "M" || last == "K" {
            return (formatted, String(last))
        }
        return (formatted, nil)
    }

    private static func trimTrailingZero(_ text: String) -> String {
        guard text.contains(".") else { return text }
        var out = text
        while out.hasSuffix("0") { out.removeLast() }
        if out.hasSuffix(".") { out.removeLast() }
        return out
    }

    public static func formatInteger(_ value: Int64) -> String {
        let number = NSNumber(value: max(0, value))
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.groupingSeparator = ","
        return formatter.string(from: number) ?? "\(value)"
    }

    public static func formatShare(_ part: Int64, of total: Int64) -> String {
        guard total > 0, part > 0 else { return "0%" }
        let ratio = Double(part) / Double(total)
        let pct = ratio * 100.0
        if pct < 0.5 { return "<1%" }
        return "\(Int(pct.rounded()))%"
    }

    public static func formatPercent(_ fraction: Double?) -> String {
        guard let fraction, fraction.isFinite else { return "—" }
        let clamped = min(1, max(0, fraction))
        return String(format: "%.1f%%", clamped * 100.0)
    }

    public static func formatCompactPercent(_ fraction: Double?) -> String {
        guard let fraction, fraction.isFinite else { return "—" }
        let clamped = min(1, max(0, fraction))
        return "\(Int((clamped * 100.0).rounded()))%"
    }

    /// Factual period-over-period delta (`+18%`, `-6%`). Returns `nil` when no prior baseline exists.
    public static func formatPeriodDelta(current: Int64, previous: Int64?) -> String? {
        guard let previous, previous > 0, current > 0 else { return nil }
        let pct = ((Double(current) - Double(previous)) / Double(previous)) * 100.0
        if pct >= 999.5 { return "+999%+" }
        let rounded = Int(pct.rounded())
        if rounded > 0 { return "+\(rounded)%" }
        if rounded < 0 { return "\(rounded)%" }
        return "0%"
    }

    /// Truncates a label by visual column width (ASCII = 1 unit, CJK/wide = 2 units) so narrow badges
    /// in 380pt popovers never crush the card title on the left.
    public static func truncateDisplayWidth(_ text: String, maxUnits: Int) -> String {
        guard maxUnits > 0 else { return "" }
        var totalUnits = 0
        for ch in text {
            totalUnits += ch.unicodeScalars.allSatisfy(\.isASCII) ? 1 : 2
        }
        guard totalUnits > maxUnits else { return text }
        var used = 0
        var out = ""
        for ch in text {
            let w = ch.unicodeScalars.allSatisfy(\.isASCII) ? 1 : 2
            if used + w > maxUnits { break }
            out.append(ch)
            used += w
        }
        return "\(out)…"
    }

    /// Deterministic deduplication signature for `host.menubar.push` so unchanged payloads never wake the status bar.
    public static func menuBarSignature(for payload: [String: Any]) -> String {
        let quantizedGauge = (payload["gaugeFraction"] as? Double).map { Int(($0 * 100.0).rounded()) } ?? -1
        return [
            payload["pluginName"] as? String ?? "",
            payload["symbol"] as? String ?? "",
            payload["compactText"] as? String ?? "",
            payload["standardText"] as? String ?? "",
            payload["detailedText"] as? String ?? "",
            payload["tone"] as? String ?? "",
            String(quantizedGauge),
            String(payload["needsAttention"] as? Bool ?? false),
            payload["tooltip"] as? String ?? "",
        ].joined(separator: "|")
    }

    /// Shortens long model slugs for notch-safe menu bar rendering (e.g. `claude-opus-4-5-20251101` -> `opus-4-5`).
    public static func shortModelName(_ model: String, maxLength: Int = 12) -> String {
        var name = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if let slash = name.lastIndex(of: "/") {
            name = String(name[name.index(after: slash)...])
        }
        // Strip trailing YYYYMMDD or YYYY-MM-DD date snapshot suffix when present.
        if let range = name.range(of: #"-\d{4}-?\d{2}-?\d{2}$"#, options: .regularExpression) {
            let trimmed = String(name[..<range.lowerBound])
            if !trimmed.isEmpty { name = trimmed }
        }
        if name.count > maxLength {
            for prefix in ["claude-", "gemini-", "deepseek-"] where name.lowercased().hasPrefix(prefix) {
                let candidate = String(name.dropFirst(prefix.count))
                if !candidate.isEmpty {
                    name = candidate
                    break
                }
            }
        }
        if name.count > maxLength, maxLength >= 4 {
            return String(name.prefix(maxLength - 1)) + "…"
        }
        return name
    }

    /// Logarithmic `log1p` sparkline normalization (`0...1`, peaking at `1.0`).
    /// Token volume spans 2–3 orders of magnitude; linear scaling crushes quiet hours into a flat floor.
    public static func logScaledSeries(_ values: [Double]) -> [Double]? {
        guard values.count >= 2 else { return nil }
        let compressed = values.map { log1p(max(0, $0)) }
        guard let peak = compressed.max(), peak > 0 else { return nil }
        return compressed.map { min(1.0, max(0.0, $0 / peak)) }
    }

    /// Linear peak-normalized speed waveform (`0...1`, peaking at `1.0`) for measured `tok/s` buckets.
    public static func speedSparklineSeries(_ speeds: [Double]) -> [Double]? {
        let valid = speeds.filter { $0.isFinite && $0 > 0 }
        guard valid.count >= 2, let peak = valid.max(), peak > 0 else { return nil }
        return valid.suffix(24).map { min(1.0, max(0.0, $0 / peak)) }
    }

    private static func relativeProgress(_ part: Int64, maxTotal: Int64) -> Double {
        guard maxTotal > 0, part > 0 else { return 0 }
        return min(1.0, max(0.02, Double(part) / Double(maxTotal)))
    }

    /// Single Signal Orange focal anchor on rank #1; calm monochrome neutral for remaining rows.
    private static func rankTone(_ index: Int) -> String {
        index == 0 ? "accent" : "neutral"
    }

    /// Cache hit rate uses calm Swiss Instrument Green only when clearly strong (>= 70%); otherwise neutral.
    private static func cacheRateTone(_ rate: Double?) -> String {
        guard let rate, rate.isFinite, rate >= 0.70 else { return "neutral" }
        return "success"
    }

    public static func toolSymbol(for source: UsageSource) -> String {
        switch source {
        case .antigravity: return "sparkles"
        case .droid: return "gearshape.2"
        case .codex: return "terminal.fill"
        case .claudeCode: return "chevron.left.forwardslash.chevron.right"
        case .zcode, .opencode, .mcode, .mimocode, .dimagent: return "curlybraces"
        case .gemini, .qwen, .kimi, .grok, .alma, .amp: return "sparkle"
        case .copilot, .trae, .qoder, .qoderCn: return "command"
        case .cline, .roo, .workbuddy, .hermes, .pi, .omp, .craftAgent, .openclaw, .dsh, .kiro, .cindy:
            return "cpu"
        }
    }

    private static func isEnglish(_ locale: String) -> Bool {
        locale.lowercased().hasPrefix("en")
    }

    private static func t(_ zh: String, _ en: String, locale: String) -> String {
        isEnglish(locale) ? en : zh
    }

    private static func plural(_ count: Int, singular: String, plural: String) -> String {
        count == 1 ? "1 \(singular)" : "\(count) \(plural)"
    }

    private static func pluralInt64(_ count: Int64, singular: String, plural: String) -> String {
        count == 1 ? "1 \(singular)" : "\(formatInteger(count)) \(plural)"
    }

    private static func localizedSourceTitle(_ source: UsageSource, locale: String) -> String {
        switch source {
        case .cindy: return "Cindy"
        case .kiro: return "Kiro"
        default: return source.title
        }
    }

    private static func menuBarWindowToken(_ window: UsageDashboardWindow) -> String {
        switch window {
        case .hours24: return "24h"
        case .days7: return "7d"
        case .days30: return "30d"
        }
    }

    private static func windowShortLabel(_ window: UsageDashboardWindow, locale: String) -> String {
        switch window {
        case .hours24: return t("24 小时", "24h", locale: locale)
        case .days7: return t("7 天", "7d", locale: locale)
        case .days30: return t("30 天", "30d", locale: locale)
        }
    }

    private static func windowLongLabel(_ window: UsageDashboardWindow, locale: String) -> String {
        switch window {
        case .hours24: return t("近 24 小时", "Last 24h", locale: locale)
        case .days7: return t("近 7 天", "Last 7d", locale: locale)
        case .days30: return t("近 30 天", "Last 30d", locale: locale)
        }
    }

    private static func formatClockTime(_ date: Date) -> String {
        let comps = Calendar.current.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
    }

    /// Resolves effective scan state across explicit scan state, legacy `isRefreshing`, and background pending backfill.
    private static func effectiveScanState(
        summary: UsageDashboardSummary,
        explicit: UsageScanVisualState,
        isRefreshing: Bool,
        locale: String
    ) -> UsageScanVisualState {
        if explicit != .idle {
            return explicit
        }
        let enabledCount = max(1, summary.sources.filter(\.enabled).count)
        if isRefreshing {
            let current = summary.pendingSources.first.map { localizedSourceTitle($0.source, locale: locale) }
            return .scanning(progress: 0.48, currentSource: current, completedSources: 0, totalSources: enabledCount)
        }
        let pending = summary.pendingSources
        if !pending.isEmpty {
            let completed = max(0, enabledCount - pending.count)
            let fraction = min(0.92, max(0.12, Double(completed) / Double(enabledCount)))
            let current = localizedSourceTitle(pending[0].source, locale: locale)
            return .scanning(progress: fraction, currentSource: current, completedSources: completed, totalSources: enabledCount)
        }
        return .idle
    }

    /// Factual model telemetry subtitle (requests · speed · timed · TTFT · cache, ZERO cost estimation).
    /// When `includeShare` is false, share lives cleanly in `secondaryValue`.
    public static func magpieModelSubtitle(
        requests: Int64,
        tokens: UsageTokens,
        speed: UsageSpeedMetric?,
        grandTotal: Int64,
        locale: String,
        compact: Bool = false,
        includeShare: Bool = false
    ) -> String {
        var parts: [String] = []
        if requests > 0 {
            let reqStr = formatInteger(requests)
            parts.append(t("\(reqStr) 请求", pluralInt64(requests, singular: "req", plural: "reqs"), locale: locale))
        }
        if let speed, let tps = speed.tokensPerSecond {
            let rounded = max(1, Int(tps.rounded()))
            parts.append("\(rounded) tok/s")
            if !compact, speed.samples > 0 {
                parts.append(t("\(formatInteger(speed.samples)) 次计时", "\(formatInteger(speed.samples)) timed", locale: locale))
            }
            if let ttft = speed.averageTTFTSeconds, ttft > 0 {
                let sec = String(format: "%.1f", ttft)
                parts.append(t("首字 \(sec)s", "TTFT \(sec)s", locale: locale))
            }
        }
        if let rate = tokens.cacheHitRate {
            let pct = String(format: "%.1f%%", min(1, max(0, rate)) * 100.0)
            parts.append(t("缓存 \(pct)", "Cache \(pct)", locale: locale))
        }
        if includeShare {
            parts.append(formatShare(tokens.total, of: grandTotal))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Compact One-Screen Tool -> Model Hierarchy (Popover, Strictly <= 6 Single-Line Rows)

    private static func buildPopoverToolModelRows(
        tools: [UsageToolGroupRow],
        grandTotal: Int64,
        locale: String,
        supportsRowIndent: Bool
    ) -> [[String: Any]] {
        guard !tools.isEmpty else { return [] }

        let visibleTools: [UsageToolGroupRow]
        let perToolModelCaps: [Int]
        let overflowTools: [UsageToolGroupRow]

        if tools.count == 1 {
            visibleTools = [tools[0]]
            perToolModelCaps = [4]
            overflowTools = []
        } else if tools.count == 2 {
            visibleTools = Array(tools.prefix(2))
            perToolModelCaps = [2, 2]
            overflowTools = []
        } else {
            // Top 2 tools + 1 aggregated overflow row => strictly <= 6 rows total.
            visibleTools = Array(tools.prefix(2))
            perToolModelCaps = [2, 1]
            overflowTools = Array(tools.dropFirst(2))
        }

        let maxModelTotal = visibleTools.flatMap(\.models).map(\.tokens.total).max() ?? 1
        var rows: [[String: Any]] = []

        for (toolIndex, tool) in visibleTools.enumerated() {
            let isLeaderTool = toolIndex == 0
            let toolTitle = localizedSourceTitle(tool.source, locale: locale)
            rows.append([
                "id": "tool-\(tool.source.rawValue)",
                "title": toolTitle,
                "symbol": toolSymbol(for: tool.source),
                "secondaryValue": formatShare(tool.tokens.total, of: grandTotal),
                "value": formatCompactTokens(tool.tokens.total),
                "badgeTone": isLeaderTool ? "accent" : "neutral",
            ])

            let cap = perToolModelCaps[toolIndex]
            let visibleModels = Array(tool.models.prefix(cap))
            for (mIdx, modelRow) in visibleModels.enumerated() {
                let isLeaderModel = isLeaderTool && mIdx == 0
                let secondaryText: String
                if let speed = modelRow.speed, let tps = speed.tokensPerSecond {
                    secondaryText = "\(max(1, Int(tps.rounded()))) tok/s"
                } else if modelRow.requests > 0 {
                    secondaryText = t("\(formatInteger(modelRow.requests)) 次", "\(formatInteger(modelRow.requests))r", locale: locale)
                } else {
                    secondaryText = formatShare(modelRow.tokens.total, of: grandTotal)
                }
                // Single-line compact child row (NO subtitle) so popover stays within one screen.
                rows.append([
                    "id": "tool-\(tool.source.rawValue)-model-\(mIdx)",
                    "title": supportsRowIndent ? modelRow.model : "↳ \(modelRow.model)",
                    "secondaryValue": secondaryText,
                    "value": formatCompactTokens(modelRow.tokens.total),
                    "badgeTone": isLeaderModel ? "accent" : "neutral",
                    "progress": relativeProgress(modelRow.tokens.total, maxTotal: maxModelTotal),
                    "indentLevel": 1,
                ])
            }

            if tools.count == 1 {
                let hiddenModels = tool.models.count - visibleModels.count
                if hiddenModels > 0 {
                    let hiddenTokens = tool.models.dropFirst(visibleModels.count).reduce(Int64(0)) { $0 &+ $1.tokens.total }
                    let label = t("其余 \(hiddenModels) 个模型", "\(hiddenModels) more models", locale: locale)
                    rows.append([
                        "id": "tool-\(tool.source.rawValue)-more",
                        "title": supportsRowIndent ? label : "↳ \(label)",
                        "value": formatCompactTokens(hiddenTokens),
                        "badgeTone": "neutral",
                        "indentLevel": 1,
                    ])
                }
            }
        }

        if !overflowTools.isEmpty {
            let overflowTokens = overflowTools.reduce(Int64(0)) { $0 &+ $1.tokens.total }
            let firstExtra = localizedSourceTitle(overflowTools[0].source, locale: locale)
            let label = overflowTools.count == 1
                ? t("其余 1 个工具（\(firstExtra)）", "1 more tool (\(firstExtra))", locale: locale)
                : t("其余 \(overflowTools.count) 个工具（\(firstExtra) 等）", "\(overflowTools.count) more tools (\(firstExtra)…)", locale: locale)
            rows.append([
                "id": "tools-overflow",
                "title": label,
                "secondaryValue": formatShare(overflowTokens, of: grandTotal),
                "value": formatCompactTokens(overflowTokens),
                "badgeTone": "neutral",
            ])
        }

        return Array(rows.prefix(6))
    }

    // MARK: - Main Page Tool Distribution Rows (Click-to-Focus)

    private static func buildToolSummaryRows(
        tools: [UsageToolGroupRow],
        grandTotal: Int64,
        focusedSource: UsageSource?,
        locale: String
    ) -> [[String: Any]] {
        let maxToolTotal = tools.first?.tokens.total ?? 1
        return tools.prefix(20).enumerated().map { idx, tool in
            let isFocused = focusedSource == tool.source
            let isHighlighted = isFocused || (focusedSource == nil && idx == 0)
            var subParts: [String] = []
            let topModels = tool.models.prefix(2).map(\.model)
            if !topModels.isEmpty {
                subParts.append(topModels.joined(separator: " · "))
            }
            if tool.requests > 0 {
                subParts.append(t(
                    "\(formatInteger(tool.requests)) 请求",
                    pluralInt64(tool.requests, singular: "req", plural: "reqs"),
                    locale: locale
                ))
            }
            if let rate = tool.tokens.cacheHitRate {
                subParts.append(t("缓存 \(formatPercent(rate))", "Cache \(formatPercent(rate))", locale: locale))
            }

            var row: [String: Any] = [
                "id": "tool-summary-\(tool.source.rawValue)",
                "title": localizedSourceTitle(tool.source, locale: locale),
                "symbol": toolSymbol(for: tool.source),
                "secondaryValue": formatShare(tool.tokens.total, of: grandTotal),
                "value": formatCompactTokens(tool.tokens.total),
                "badgeTone": isHighlighted ? "accent" : "neutral",
                "progress": relativeProgress(tool.tokens.total, maxTotal: maxToolTotal),
                "action": [
                    "id": isFocused ? "filter.clear" : "filter.tool::\(tool.source.rawValue)",
                    "title": isFocused ? t("已聚焦", "Focused", locale: locale) : t("聚焦", "Focus", locale: locale),
                    "style": "quiet",
                ],
            ]
            if !subParts.isEmpty {
                row["subtitle"] = subParts.joined(separator: " · ")
            }
            return row
        }
    }

    private static func buildProjectSummaryRows(
        projects: [UsageProjectSummaryRow],
        grandTotal: Int64,
        locale: String
    ) -> [[String: Any]] {
        let maxProjectTotal = projects.first?.tokens.total ?? 1
        let visible = Array(projects.prefix(12))
        var rows: [[String: Any]] = visible.enumerated().map { idx, item in
            var subParts: [String] = []
            if item.requests > 0 {
                subParts.append(t(
                    "\(formatInteger(item.requests)) 请求",
                    pluralInt64(item.requests, singular: "req", plural: "reqs"),
                    locale: locale
                ))
            }
            if let rate = item.tokens.cacheHitRate {
                subParts.append(t("缓存 \(formatPercent(rate))", "Cache \(formatPercent(rate))", locale: locale))
            }
            var row: [String: Any] = [
                "id": "project-summary-\(idx)-\(item.project)",
                "title": item.project,
                "symbol": "folder",
                "secondaryValue": formatShare(item.tokens.total, of: grandTotal),
                "value": formatCompactTokens(item.tokens.total),
                "badgeTone": rankTone(idx),
                "progress": relativeProgress(item.tokens.total, maxTotal: maxProjectTotal),
            ]
            if !subParts.isEmpty {
                row["subtitle"] = subParts.joined(separator: " · ")
            }
            return row
        }
        let hiddenCount = projects.count - visible.count
        if hiddenCount > 0 {
            let hiddenTokens = projects.dropFirst(visible.count).reduce(Int64(0)) { $0 &+ $1.tokens.total }
            rows.append([
                "id": "projects-tail-overflow",
                "title": t("其余 \(hiddenCount) 个项目", "\(hiddenCount) more projects", locale: locale),
                "secondaryValue": formatShare(hiddenTokens, of: grandTotal),
                "value": formatCompactTokens(hiddenTokens),
                "badgeTone": "neutral",
            ])
        }
        return rows
    }

    // MARK: - Pure 3-Way Period Switcher Block

    private static func periodActionsBlock(
        id: String,
        activeWindow: UsageDashboardWindow,
        locale: String
    ) -> [String: Any] {
        let items: [[String: Any]] = UsageDashboardWindow.allCases.map { win in
            [
                "id": "window.\(win.rawValue)",
                "title": windowShortLabel(win, locale: locale),
                "style": win == activeWindow ? "primary" : "quiet",
            ]
        }
        return [
            "type": "actions",
            "id": id,
            "items": items,
        ]
    }

    // MARK: - Adaptive Right Metric Card (Popover 3-Row & Main Page Full)

    private static func buildAdaptiveSpeedCard(
        id: String,
        summary: UsageDashboardSummary,
        locale: String,
        compact: Bool
    ) -> [String: Any] {
        // Tier 1: Measured decode speed available
        if let speed = summary.overallSpeed, let tps = speed.tokensPerSecond {
            let rounded = max(1, Int(tps.rounded()))
            let rawBadge: String
            if let ttft = speed.averageTTFTSeconds, ttft > 0 {
                let sec = String(format: "%.1f", ttft)
                rawBadge = t("首字 \(sec)s", "TTFT \(sec)s", locale: locale)
            } else {
                let countStr = compact ? formatCompactTokens(speed.samples) : formatInteger(speed.samples)
                rawBadge = t("\(countStr) 次", compact ? "\(countStr)r" : "\(countStr) timed", locale: locale)
            }
            let badge = compact ? truncateDisplayWidth(rawBadge, maxUnits: 10) : rawBadge
            var card: [String: Any] = [
                "id": id,
                "symbol": "gauge.with.needle",
                "label": compact ? t("解码速度", "Decode", locale: locale) : t("解码速度", "Decode Speed", locale: locale),
                "value": "\(rounded) tok/s",
                "unit": "tok/s",
                "badge": badge,
                "badgeTone": "neutral",
                "tone": "neutral",
            ]
            // In 380pt popovers, `pop-hero` is the sole sparkline so `pop-kpis` stays ~80pt
            // (keeping core 3 blocks < 272pt preview and total content <= 460pt per v2.7.1 §5.1).
            if !compact, let spark = speedSparklineSeries(summary.speedTrend) {
                card["sparkline"] = spark
            } else {
                card["visual"] = ["form": "readout"]
            }
            if !compact {
                var dParts = [t("\(formatInteger(speed.samples)) 次计时", "\(formatInteger(speed.samples)) timed", locale: locale)]
                if let reasoning = summary.totalTokens.reasoning, reasoning > 0 {
                    dParts.append(t("推理 \(formatCompactTokens(reasoning))", "Reasoning \(formatCompactTokens(reasoning))", locale: locale))
                }
                card["detail"] = dParts.joined(separator: " · ")
            }
            return card
        }

        // Tier 2: No timing samples, but reasoning tokens recorded
        if let reasoning = summary.totalTokens.reasoning, reasoning > 0 {
            let pair = formatCompactTokensWithUnit(reasoning)
            let share = formatShare(reasoning, of: summary.totalTokens.output)
            let ratio = summary.totalTokens.output > 0
                ? min(1.0, max(0.0, Double(reasoning) / Double(summary.totalTokens.output)))
                : 0.0
            let rawBadge = compact ? t("占输出 \(share)", "\(share) out", locale: locale) : t("占输出 \(share)", "\(share) of output", locale: locale)
            var card: [String: Any] = [
                "id": id,
                "symbol": "brain",
                "label": t("推理输出", "Reasoning", locale: locale),
                "value": pair.value,
                "badge": compact ? truncateDisplayWidth(rawBadge, maxUnits: 10) : rawBadge,
                "badgeTone": "neutral",
                "progress": ratio,
                "visual": ["form": "track"],
                "tone": "neutral",
            ]
            if let unit = pair.unit {
                card["unit"] = unit
            }
            if !compact {
                let nonReasoning = max(0, summary.totalTokens.output - reasoning)
                card["detail"] = t(
                    "常规输出 \(formatCompactTokens(nonReasoning)) · 总输出 \(formatCompactTokens(summary.totalTokens.output))",
                    "Standard \(formatCompactTokens(nonReasoning)) · Output \(formatCompactTokens(summary.totalTokens.output))",
                    locale: locale
                )
            }
            return card
        }

        // Tier 3: Neither timing nor reasoning — render factual active scope instead of a dead "—" card
        if compact {
            let toolCount = summary.tools.count
            let toolUnit = isEnglish(locale) ? (toolCount == 1 ? "tool" : "tools") : "工具"
            let rawBadge = t("\(summary.models.count) 模型", plural(summary.models.count, singular: "model", plural: "models"), locale: locale)
            return [
                "id": id,
                "symbol": "square.stack.3d.up",
                "label": t("活跃范围", "Active", locale: locale),
                "value": "\(toolCount) \(toolUnit)",
                "unit": toolUnit,
                "badge": truncateDisplayWidth(rawBadge, maxUnits: 10),
                "badgeTone": "neutral",
                "visual": ["form": "readout"],
                "tone": "neutral",
            ]
        } else {
            let reqs = summary.totalRequests
            let reqUnit = isEnglish(locale) ? (reqs == 1 ? "req" : "reqs") : "次"
            let avgPerReq = reqs > 0 ? summary.totalTokens.total / reqs : 0
            return [
                "id": id,
                "symbol": "square.stack.3d.up",
                "label": t("活跃请求", "Requests", locale: locale),
                "value": "\(formatInteger(reqs)) \(reqUnit)",
                "unit": reqUnit,
                "badge": t(
                    "\(summary.tools.count) 工具 · \(summary.models.count) 模型",
                    "\(summary.tools.count)T · \(summary.models.count)M",
                    locale: locale
                ),
                "badgeTone": "neutral",
                "visual": ["form": "readout"],
                "detail": reqs > 0
                    ? t("平均 \(formatCompactTokens(avgPerReq)) / 请求", "Avg \(formatCompactTokens(avgPerReq)) / req", locale: locale)
                    : t("只读本地元数据", "Local metadata only", locale: locale),
                "tone": "neutral",
            ]
        }
    }

    // MARK: - Menu Bar Payload (`menubar.render` & `host.menubar.push`)

    public static func menuBarPayload(
        summary: UsageDashboardSummary,
        options: LocalUsageOptions,
        locale: String = "zh-Hans",
        scanState: UsageScanVisualState = .idle
    ) -> [String: Any] {
        let name = t("AI 用量", "AI Usage", locale: locale)
        let effectiveScan = effectiveScanState(summary: summary, explicit: scanState, isRefreshing: false, locale: locale)

        // Live scanning / brief completion confirmation feedback in menu bar
        switch effectiveScan {
        case let .scanning(progress, currentSource, _, _):
            let clamped = min(0.96, max(0.08, progress))
            let pct = Int((clamped * 100.0).rounded())
            let srcHint = currentSource ?? t("本地日志", "local logs", locale: locale)
            return [
                "pluginID": pluginID,
                "pluginName": name,
                "symbol": "arrow.triangle.2.circlepath",
                "compactText": "\(pct)%",
                "standardText": t("扫描 \(pct)%", "Sync \(pct)%", locale: locale),
                "detailedText": t("正在增量同步 \(srcHint)", "Syncing \(srcHint)", locale: locale),
                "gaugeFraction": clamped,
                "tone": "neutral",
                "tooltip": t("\(name)：正在扫描 \(srcHint)（\(pct)%）", "\(name): Scanning \(srcHint) (\(pct)%)", locale: locale),
                "needsAttention": false,
            ]

        case let .completed(addedTokens, totalSources):
            let addedText = formatCompactTokens(addedTokens)
            return [
                "pluginID": pluginID,
                "pluginName": name,
                "symbol": "checkmark.circle",
                "compactText": addedTokens > 0 ? "+\(addedText)" : t("已最新", "Sync", locale: locale),
                "standardText": addedTokens > 0
                    ? t("新增 \(addedText)", "+\(addedText)", locale: locale)
                    : t("已最新", "Synced", locale: locale),
                "detailedText": addedTokens > 0
                    ? t("同步完成 · 新增 \(addedText)", "Synced · +\(addedText)", locale: locale)
                    : t("同步完成 · 已核验 \(totalSources) 个来源", "Synced · \(totalSources) sources verified", locale: locale),
                "gaugeFraction": 1.0,
                // Protocol §3.0: always emit canonical "healthy" for full compatibility across v2.2.0–v2.7.1+.
                "tone": "healthy",
                "tooltip": addedTokens > 0
                    ? t("\(name)：同步完成，新增 \(addedText) Token", "\(name): Synced (+\(addedText) tokens)", locale: locale)
                    : t("\(name)：同步完成，\(totalSources) 个来源已最新", "\(name): Synced (\(totalSources) sources up to date)", locale: locale),
                "needsAttention": false,
            ]

        case .idle:
            break
        }

        let total = summary.totalTokens.total
        let compactTotal = total > 0 ? formatCompactTokens(total) : "0"
        let winPrefix = menuBarWindowToken(summary.window)

        let compactText: String
        let standardText: String
        let detailedText: String
        switch options.menuBarMetric {
        case "cache_hit":
            let pctCompact = formatCompactPercent(summary.totalTokens.cacheHitRate)
            let pctFull = formatPercent(summary.totalTokens.cacheHitRate)
            compactText = pctCompact
            standardText = "\(t("缓存", "Cache", locale: locale)) \(pctFull)"
            detailedText = "\(winPrefix) \(compactTotal) · \(t("缓存", "Cache", locale: locale)) \(pctFull)"
        case "top_model":
            if let top = summary.models.first {
                let topTokens = formatCompactTokens(top.tokens.total)
                let shortName = shortModelName(top.model)
                compactText = topTokens
                standardText = "\(shortName) \(topTokens)"
                detailedText = "\(shortName) \(topTokens) / \(compactTotal)"
            } else {
                compactText = compactTotal
                standardText = "\(winPrefix) \(compactTotal)"
                detailedText = "\(winPrefix) \(compactTotal)"
            }
        default:
            compactText = compactTotal
            standardText = "\(winPrefix) \(compactTotal)"
            if let rate = summary.totalTokens.cacheHitRate {
                detailedText = "\(winPrefix) \(compactTotal) · \(t("缓存", "Cache", locale: locale)) \(formatPercent(rate))"
            } else {
                detailedText = "\(winPrefix) \(compactTotal)"
            }
        }

        let deltaSuffix: String
        if let delta = formatPeriodDelta(current: total, previous: summary.previousPeriodTotalTokens) {
            deltaSuffix = isEnglish(locale) ? " (\(delta))" : "（较上期 \(delta)）"
        } else {
            deltaSuffix = ""
        }
        let headerLine = isEnglish(locale)
            ? "\(name) (\(windowLongLabel(summary.window, locale: locale))): \(formatCompactTokens(total, hero: true)) tokens\(deltaSuffix)"
            : "\(name)（\(windowLongLabel(summary.window, locale: locale))）：\(formatCompactTokens(total, hero: true)) Token\(deltaSuffix)"
        var tipLines = [headerLine]
        for tool in summary.tools.prefix(4) {
            let toolTitle = localizedSourceTitle(tool.source, locale: locale)
            let modelsText = tool.models.prefix(2).map { "\(shortModelName($0.model, maxLength: 18)) \(formatCompactTokens($0.tokens.total))" }.joined(separator: " / ")
            tipLines.append("\(toolTitle): \(formatCompactTokens(tool.tokens.total))" + (modelsText.isEmpty ? "" : " (\(modelsText))"))
        }

        var payload: [String: Any] = [
            "pluginID": pluginID,
            "pluginName": name,
            "symbol": "chart.bar",
            "compactText": compactText,
            "standardText": standardText,
            "detailedText": detailedText,
            "tone": "neutral",
            "tooltip": tipLines.joined(separator: "\n"),
            "needsAttention": false,
        ]
        if let rate = summary.totalTokens.cacheHitRate {
            payload["gaugeFraction"] = min(1, max(0, rate))
        }
        return payload
    }

    // MARK: - Popover Document (`popover.render`, 380pt, One-Screen Strict Budget)

    public static func popoverDocument(
        summary: UsageDashboardSummary,
        locale: String = "zh-Hans",
        isRefreshing: Bool = false,
        supportsRowIndent: Bool = true,
        scanState: UsageScanVisualState = .idle
    ) -> [String: Any] {
        let name = t("AI 用量", "AI Usage", locale: locale)
        let total = summary.totalTokens.total
        let resolvedScan = effectiveScanState(summary: summary, explicit: scanState, isRefreshing: isRefreshing, locale: locale)
        var blocks: [[String: Any]] = []

        // Block 1: Pure 3-way sliding period rail (exactly 1 `primary`, zero redundant refresh button)
        blocks.append(periodActionsBlock(id: "pop-window-actions", activeWindow: summary.window, locale: locale))

        if (total == 0 || summary.tools.isEmpty) && !resolvedScan.isScanning {
            blocks.append([
                "type": "empty",
                "id": "pop-empty",
                "systemImage": "chart.bar",
                "title": t("\(windowLongLabel(summary.window, locale: locale))无本地记录", "No Local Logs in \(windowLongLabel(summary.window, locale: locale))", locale: locale),
                "message": t("可切换 7 天 / 30 天查看历史，或重新扫描本机日志。", "Switch to 7d / 30d or scan local logs again.", locale: locale),
                "action": [
                    "id": "refresh",
                    "title": t("重新扫描", "Rescan", locale: locale),
                    "systemImage": "arrow.clockwise",
                    "style": "secondary",
                ],
            ])
            return [
                "title": name,
                "blocks": blocks,
            ]
        }

        // Block 2: Constant-ID `pop-hero` (Idle dual-track log1p sparkline <-> Scanning 16-seg LED <-> Done green lock)
        blocks.append(buildPopoverHero(summary: summary, scanState: resolvedScan, locale: locale))

        if total > 0 && !summary.tools.isEmpty {
            // Block 3: 2-Column Compact 3-Row Bento Cards (ZERO `detail` lines for one-screen budget!)
            let cacheRate = summary.totalTokens.cacheHitRate
            var cacheCard: [String: Any] = [
                "id": "pop-cache",
                "symbol": "tray.2",
                "label": t("缓存命中", "Cache Hit", locale: locale),
                "value": formatPercent(cacheRate),
                "tone": cacheRateTone(cacheRate),
            ]
            if let rate = cacheRate {
                cacheCard["unit"] = "%"
                cacheCard["progress"] = min(1, max(0, rate))
                cacheCard["visual"] = ["form": "track"]
            } else {
                cacheCard["visual"] = ["form": "readout"]
            }
            if summary.totalTokens.cacheRead > 0 {
                let rawRead = t("读 \(formatCompactTokens(summary.totalTokens.cacheRead))", "Read \(formatCompactTokens(summary.totalTokens.cacheRead))", locale: locale)
                cacheCard["badge"] = truncateDisplayWidth(rawRead, maxUnits: 10)
                cacheCard["badgeTone"] = "neutral"
            }

            let speedCard = buildAdaptiveSpeedCard(id: "pop-speed", summary: summary, locale: locale, compact: true)

            blocks.append([
                "type": "metrics",
                "id": "pop-kpis",
                "style": "bento",
                "items": [cacheCard, speedCard],
            ])

            // Block 4: Single-line Tool -> Model Hierarchy (strictly <= 6 rows, zero child subtitle)
            let groupedRows = buildPopoverToolModelRows(
                tools: summary.tools,
                grandTotal: total,
                locale: locale,
                supportsRowIndent: supportsRowIndent
            )
            blocks.append([
                "type": "list",
                "id": "pop-tool-model-hierarchy",
                "layout": "compact",
                "rows": groupedRows,
            ])
        }

        return [
            "title": name,
            "blocks": blocks,
        ]
    }

    private static func buildPopoverHero(
        summary: UsageDashboardSummary,
        scanState: UsageScanVisualState,
        locale: String
    ) -> [String: Any] {
        switch scanState {
        case let .scanning(progress, currentSource, completedSources, totalSources):
            let clamped = min(0.96, max(0.08, progress))
            let pct = Int((clamped * 100.0).rounded())
            let srcText = currentSource ?? t("本机 AI 工具", "local AI tools", locale: locale)
            let countPart = completedSources > 0
                ? " · \(completedSources)/\(totalSources)"
                : ""
            return [
                "type": "hero",
                "id": "pop-hero",
                "state": "running",
                "title": t("正在扫描本地日志 · 增量同步中", "Scanning Local Logs · Syncing", locale: locale),
                "value": "\(pct)%",
                "unit": "%",
                "subtitle": t(
                    "增量解析 \(srcText)\(countPart)（不读正文）",
                    "Parsing \(srcText)\(countPart) (metadata only)",
                    locale: locale
                ),
                "progress": clamped,
                "visual": ["form": "segments", "segments": 16],
                "tone": "accent",
            ]

        case let .completed(addedTokens, totalSources):
            let totalPair = formatCompactTokensWithUnit(summary.totalTokens.total, hero: true)
            let titleText = addedTokens > 0
                ? t("同步完成 · +\(formatCompactTokens(addedTokens)) 新增", "Sync Complete · +\(formatCompactTokens(addedTokens)) New", locale: locale)
                : t("同步完成 · 数据已最新", "Sync Complete · Up to Date", locale: locale)
            var hero: [String: Any] = [
                "type": "hero",
                "id": "pop-hero",
                "state": "done",
                "title": titleText,
                "value": totalPair.value,
                "subtitle": t(
                    "\(totalSources) 个来源已核验 · 只读元数据",
                    "\(totalSources) sources verified · metadata only",
                    locale: locale
                ),
                "progress": 1.0,
                "visual": ["form": "segments", "segments": 16],
                "tone": "success",
            ]
            if let unit = totalPair.unit {
                hero["unit"] = unit
            }
            return hero

        case .idle:
            let totalPair = formatCompactTokensWithUnit(summary.totalTokens.total, hero: true)
            let winLong = windowLongLabel(summary.window, locale: locale)
            let titleText: String
            if let delta = formatPeriodDelta(current: summary.totalTokens.total, previous: summary.previousPeriodTotalTokens) {
                titleText = t("\(winLong)用量 · 较上期 \(delta)", "\(winLong) Usage · \(delta)", locale: locale)
            } else {
                titleText = t("\(winLong)用量", "\(winLong) Usage", locale: locale)
            }
            let reqPart = t(
                "\(formatInteger(summary.totalRequests)) 请求",
                pluralInt64(summary.totalRequests, singular: "req", plural: "reqs"),
                locale: locale
            )
            let subtitleText = t(
                "\(reqPart) · 输入 \(formatCompactTokens(summary.totalTokens.input)) · 输出 \(formatCompactTokens(summary.totalTokens.output))",
                "\(reqPart) · In \(formatCompactTokens(summary.totalTokens.input)) · Out \(formatCompactTokens(summary.totalTokens.output))",
                locale: locale
            )
            var hero: [String: Any] = [
                "type": "hero",
                "id": "pop-hero",
                "title": titleText,
                "value": totalPair.value,
                "subtitle": subtitleText,
                "tone": "accent",
            ]
            if let unit = totalPair.unit {
                hero["unit"] = unit
            }
            // Dual-track log1p sparkline: solid Signal Orange = total throughput, dashed gray = output volume.
            if let primaryTrace = logScaledSeries(summary.trendBuckets.map { Double($0.totalTokens) }) {
                hero["sparkline"] = primaryTrace
                if let outputTrace = logScaledSeries(summary.trendBuckets.map { Double($0.outputTokens) }) {
                    hero["sparklineSecondary"] = outputTrace
                }
            }
            return hero
        }
    }

    // MARK: - Main Page Document (`page.render`, 758pt+)

    public static func pageDocument(
        summary: UsageDashboardSummary,
        locale: String = "zh-Hans",
        supportsBarsBlock: Bool = true,
        isRefreshing: Bool = false,
        modelsExpanded: Bool = false,
        distributionMode: UsageDistributionMode = .tools,
        scanState: UsageScanVisualState = .idle
    ) -> [String: Any] {
        let name = t("AI 用量", "AI Usage", locale: locale)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let resolvedScan = effectiveScanState(summary: summary, explicit: scanState, isRefreshing: isRefreshing, locale: locale)

        let subtitle: String
        if resolvedScan.isScanning {
            subtitle = t("正在扫描本机 AI 工具日志…", "Scanning local AI tool logs…", locale: locale)
        } else {
            var parts: [String] = [windowLongLabel(summary.window, locale: locale)]
            if let focused = summary.sourceFilter {
                parts.append(localizedSourceTitle(focused, locale: locale))
            } else {
                parts.append(t("\(summary.tools.count) 工具", plural(summary.tools.count, singular: "tool", plural: "tools"), locale: locale))
            }
            parts.append(t("\(summary.models.count) 模型", plural(summary.models.count, singular: "model", plural: "models"), locale: locale))
            if let checked = summary.lastCheckedAt {
                parts.append(t("\(formatClockTime(checked)) 更新", "Updated \(formatClockTime(checked))", locale: locale))
            }
            subtitle = parts.joined(separator: " · ")
        }

        let blocks = buildOverviewBlocks(
            summary: summary,
            locale: locale,
            supportsBarsBlock: supportsBarsBlock,
            modelsExpanded: modelsExpanded,
            distributionMode: distributionMode,
            scanState: resolvedScan
        )

        return [
            "title": name,
            "subtitle": subtitle,
            "headerActions": [] as [[String: Any]],
            "blocks": blocks,
            "refreshedAt": iso.string(from: summary.generatedAt),
        ]
    }

    private static func buildOverviewBlocks(
        summary: UsageDashboardSummary,
        locale: String,
        supportsBarsBlock: Bool,
        modelsExpanded: Bool,
        distributionMode: UsageDistributionMode,
        scanState: UsageScanVisualState
    ) -> [[String: Any]] {
        var blocks: [[String: Any]] = []
        let total = summary.totalTokens.total

        // Block 1: Pure 3-way sliding period rail (Rolling 24h default | 7d | 30d)
        blocks.append(periodActionsBlock(id: "usage-window-actions", activeWindow: summary.window, locale: locale))

        // Optional focused-tool callout (only visible when user clicked a tool row)
        if let focused = summary.sourceFilter {
            let toolTitle = localizedSourceTitle(focused, locale: locale)
            let winLong = windowLongLabel(summary.window, locale: locale)
            blocks.append([
                "type": "callout",
                "id": "page-tool-filter",
                "title": t("已聚焦 · \(toolTitle)", "Focused · \(toolTitle)", locale: locale),
                "message": t(
                    "仅展示 \(toolTitle) 在\(winLong)的趋势、缓存率与模型明细",
                    "Showing \(toolTitle) telemetry for \(winLong)",
                    locale: locale
                ),
                "tone": "accent",
                "action": [
                    "id": "filter.clear",
                    "title": t("查看全部", "Show All", locale: locale),
                    "style": "quiet",
                ],
            ])
        }

        if total == 0 && !scanState.isScanning {
            let scopeTitle: String
            if let focused = summary.sourceFilter {
                let toolTitle = localizedSourceTitle(focused, locale: locale)
                scopeTitle = t("\(toolTitle) \(windowLongLabel(summary.window, locale: locale))无本地记录", "No \(toolTitle) Logs in \(windowLongLabel(summary.window, locale: locale))", locale: locale)
            } else {
                scopeTitle = t("\(windowLongLabel(summary.window, locale: locale))无本地记录", "No Local Logs in \(windowLongLabel(summary.window, locale: locale))", locale: locale)
            }
            blocks.append([
                "type": "empty",
                "id": "page-empty",
                "systemImage": "chart.bar",
                "title": scopeTitle,
                "message": t("可切换 7 天 / 30 天查看历史，或手动重新扫描本机 AI 工具日志。", "Switch to 7d / 30d or scan local AI tool logs again.", locale: locale),
                "action": [
                    "id": "refresh",
                    "title": t("重新扫描", "Rescan", locale: locale),
                    "systemImage": "arrow.clockwise",
                    "style": "secondary",
                ],
            ])
            return blocks
        }

        // Block 2: 3-Column Differentiated Bento KPI Grid (Zero Duplicate Trend Visualization)
        let totalCard = buildMainTotalCard(summary: summary, scanState: scanState, locale: locale)

        let cacheRate = summary.totalTokens.cacheHitRate
        var cacheCard: [String: Any] = [
            "id": "card-cache",
            "symbol": "tray.2",
            "label": t("缓存命中率", "Cache Hit Rate", locale: locale),
            "value": formatPercent(cacheRate),
            "detail": t(
                "写 \(formatCompactTokens(summary.totalTokens.cacheWrite)) · 新增 \(formatCompactTokens(summary.totalTokens.uncachedInput))",
                "Write \(formatCompactTokens(summary.totalTokens.cacheWrite)) · Uncached \(formatCompactTokens(summary.totalTokens.uncachedInput))",
                locale: locale
            ),
            "tone": cacheRateTone(cacheRate),
        ]
        if let rate = cacheRate {
            cacheCard["unit"] = "%"
            cacheCard["progress"] = min(1, max(0, rate))
            cacheCard["visual"] = ["form": "track"]
        } else {
            cacheCard["visual"] = ["form": "readout"]
        }
        if summary.totalTokens.cacheRead > 0 {
            cacheCard["badge"] = t("读 \(formatCompactTokens(summary.totalTokens.cacheRead))", "Read \(formatCompactTokens(summary.totalTokens.cacheRead))", locale: locale)
            cacheCard["badgeTone"] = "neutral"
        }

        let speedCard = buildAdaptiveSpeedCard(id: "card-speed", summary: summary, locale: locale, compact: false)

        blocks.append([
            "type": "metrics",
            "id": "page-bento-kpis",
            "style": "bento",
            "items": [totalCard, cacheCard, speedCard],
        ])

        // Block 3: Vertical VU Trend Bars (24 hourly | 7 daily | 30 daily; single Signal Orange peak + average anchor)
        if supportsBarsBlock, let peak = summary.trendBuckets.max(by: { $0.totalTokens < $1.totalTokens }), peak.totalTokens > 0 {
            let maxBucket = peak.totalTokens
            let barItems: [[String: Any]] = summary.trendBuckets.enumerated().map { idx, bucket in
                let fraction = bucket.totalTokens > 0 ? max(0.04, Double(bucket.totalTokens) / Double(maxBucket)) : 0
                let isPeak = bucket.totalTokens == maxBucket
                let reqPart = t("\(formatInteger(bucket.requests)) 请求", pluralInt64(bucket.requests, singular: "req", plural: "reqs"), locale: locale)
                let tip = bucket.totalTokens > 0
                    ? "\(bucket.tooltipPrefix) · \(formatCompactTokens(bucket.totalTokens, hero: true)) (\(reqPart))"
                    : "\(bucket.tooltipPrefix) · 0"
                return [
                    "id": "trend-\(idx)",
                    "label": bucket.label,
                    "fraction": fraction,
                    "valueText": tip,
                    "tone": isPeak ? "accent" : "neutral",
                ]
            }
            let baseTrendTitle: String
            let avgUnit: String
            switch summary.window {
            case .hours24:
                baseTrendTitle = t("24 小时趋势", "Last 24 Hours", locale: locale)
                avgUnit = t("时", "h", locale: locale)
            case .days7:
                baseTrendTitle = t("近 7 天趋势", "Last 7 Days", locale: locale)
                avgUnit = t("日", "d", locale: locale)
            case .days30:
                baseTrendTitle = t("近 30 天趋势", "Last 30 Days", locale: locale)
                avgUnit = t("日", "d", locale: locale)
            }
            let trendTitle = summary.sourceFilter.map { "\(baseTrendTitle) · \(localizedSourceTitle($0, locale: locale))" } ?? baseTrendTitle
            let bucketCount = max(1, Int64(summary.trendBuckets.count))
            let avgTokens = total / bucketCount
            let trendSubtitle = t(
                "峰值 \(peak.tooltipPrefix) · \(formatCompactTokens(peak.totalTokens, hero: true)) · 均 \(formatCompactTokens(avgTokens))/\(avgUnit)",
                "Peak \(peak.tooltipPrefix) · \(formatCompactTokens(peak.totalTokens, hero: true)) · Avg \(formatCompactTokens(avgTokens))/\(avgUnit)",
                locale: locale
            )
            blocks.append([
                "type": "bars",
                "id": "page-trend-bars",
                "title": trendTitle,
                "subtitle": trendSubtitle,
                "items": barItems,
            ])
        }

        // Block 4: Compact Model Breakdown (Top 6 by default with in-place expand/collapse, zero cost estimation)
        if !summary.models.isEmpty {
            let maxModelTotal = summary.models.first?.tokens.total ?? 1
            let cap = modelsExpanded ? 20 : 6
            var modelRows: [[String: Any]] = summary.models.prefix(cap).enumerated().map { idx, row in
                let subtitle = magpieModelSubtitle(
                    requests: row.requests,
                    tokens: row.tokens,
                    speed: row.speed,
                    grandTotal: total,
                    locale: locale,
                    compact: false,
                    includeShare: false
                )
                return [
                    "id": "model-\(idx)-\(row.model)",
                    "title": row.model,
                    "subtitle": subtitle,
                    "secondaryValue": formatShare(row.tokens.total, of: total),
                    "value": formatCompactTokens(row.tokens.total),
                    "badgeTone": rankTone(idx),
                    "progress": relativeProgress(row.tokens.total, maxTotal: maxModelTotal),
                ]
            }
            if summary.models.count > 6 {
                let totalVisibleLimit = min(20, summary.models.count)
                if modelsExpanded, summary.models.count > 20 {
                    let hiddenCount = summary.models.count - 20
                    let hiddenTokens = summary.models.dropFirst(20).reduce(Int64(0)) { $0 &+ $1.tokens.total }
                    modelRows.append([
                        "id": "models-tail-overflow",
                        "title": t("其余 \(hiddenCount) 个模型", "\(hiddenCount) more models", locale: locale),
                        "secondaryValue": formatShare(hiddenTokens, of: total),
                        "value": formatCompactTokens(hiddenTokens),
                        "badgeTone": "neutral",
                    ])
                }
                let expandLabel: String
                if modelsExpanded {
                    expandLabel = t("收起模型列表", "Collapse Models", locale: locale)
                } else if summary.models.count > 20 {
                    expandLabel = t("展开前 20 个（共 \(summary.models.count) 个）", "Show Top 20 of \(summary.models.count)", locale: locale)
                } else {
                    expandLabel = t("展开全部 \(totalVisibleLimit) 个模型", "Show All \(totalVisibleLimit) Models", locale: locale)
                }
                modelRows.append([
                    "id": "models-toggle-expand",
                    "symbol": modelsExpanded ? "chevron.up" : "chevron.down",
                    "title": expandLabel,
                    "badgeTone": "neutral",
                    "action": [
                        "id": "models.toggleExpand",
                        "title": modelsExpanded ? t("收起", "Collapse", locale: locale) : t("展开", "Expand", locale: locale),
                        "style": "quiet",
                    ],
                ])
            }
            blocks.append([
                "type": "list",
                "id": "page-magpie-models",
                "title": t("模型消耗 · \(summary.models.count) 个模型", "Models · \(summary.models.count)", locale: locale),
                "layout": "compact",
                "rows": modelRows,
            ])
        }

        // Block 5: Tool / Project Distribution (same stable block ID, zero extra blocks or primary buttons)
        if distributionMode == .projects && !summary.projects.isEmpty {
            var projectRows = buildProjectSummaryRows(
                projects: summary.projects,
                grandTotal: total,
                locale: locale
            )
            projectRows.append([
                "id": "distribution-switch",
                "symbol": "square.stack.3d.up",
                "title": t("返回工具分布", "Back to Tools", locale: locale),
                "badgeTone": "neutral",
                "action": [
                    "id": "distribution.tools",
                    "title": t("按工具", "Tools", locale: locale),
                    "style": "quiet",
                ],
            ])
            let baseProjTitle = t("项目分布 · \(summary.projects.count) 个项目", "Projects · \(summary.projects.count)", locale: locale)
            let projTitle = summary.sourceFilter.map { "\(baseProjTitle) · \(localizedSourceTitle($0, locale: locale))" } ?? baseProjTitle
            blocks.append([
                "type": "list",
                "id": "page-tools-hierarchy",
                "title": projTitle,
                "layout": "compact",
                "rows": projectRows,
            ])
        } else if !summary.tools.isEmpty {
            var toolRows = buildToolSummaryRows(
                tools: summary.tools,
                grandTotal: max(summary.allToolsGrandTotal, total),
                focusedSource: summary.sourceFilter,
                locale: locale
            )
            if summary.hasProjects {
                toolRows.append([
                    "id": "distribution-switch",
                    "symbol": "folder",
                    "title": t("切换按项目分布", "View by Project", locale: locale),
                    "badgeTone": "neutral",
                    "action": [
                        "id": "distribution.projects",
                        "title": t("按项目", "Projects", locale: locale),
                        "style": "quiet",
                    ],
                ])
            }
            blocks.append([
                "type": "list",
                "id": "page-tools-hierarchy",
                "title": t("工具分布 · \(summary.tools.count) 个活跃工具", "Tools · \(summary.tools.count) active", locale: locale),
                "layout": "compact",
                "rows": toolRows,
            ])
        }

        return blocks
    }

    private static func buildMainTotalCard(
        summary: UsageDashboardSummary,
        scanState: UsageScanVisualState,
        locale: String
    ) -> [String: Any] {
        switch scanState {
        case let .scanning(progress, currentSource, completedSources, totalSources):
            let clamped = min(0.96, max(0.08, progress))
            let pct = Int((clamped * 100.0).rounded())
            let srcText = currentSource ?? t("本地日志", "local logs", locale: locale)
            let countPart = completedSources > 0 ? " · \(completedSources)/\(totalSources)" : ""
            return [
                "id": "card-total",
                "symbol": "chart.bar",
                "state": "running",
                "label": t("Token 总量", "Total Tokens", locale: locale),
                "value": "\(pct)%",
                "unit": "%",
                "badge": t("扫描中", "Scanning", locale: locale),
                "badgeTone": "accent",
                "progress": clamped,
                "visual": ["form": "segments", "segments": 16],
                "detail": t("增量解析 \(srcText)\(countPart)", "Parsing \(srcText)\(countPart)", locale: locale),
                "tone": "accent",
            ]

        case let .completed(addedTokens, totalSources):
            let totalPair = formatCompactTokensWithUnit(summary.totalTokens.total, hero: true)
            let badge = addedTokens > 0 ? "+\(formatCompactTokens(addedTokens))" : t("已最新", "Synced", locale: locale)
            var card: [String: Any] = [
                "id": "card-total",
                "symbol": "chart.bar",
                "state": "done",
                "label": t("Token 总量", "Total Tokens", locale: locale),
                "value": totalPair.value,
                "badge": badge,
                "badgeTone": "success",
                "progress": 1.0,
                "visual": ["form": "segments", "segments": 16],
                "detail": t("已核验 \(totalSources) 个来源 · 只读元数据", "\(totalSources) sources verified · metadata only", locale: locale),
                "tone": "success",
            ]
            if let unit = totalPair.unit {
                card["unit"] = unit
            }
            return card

        case .idle:
            let totalPair = formatCompactTokensWithUnit(summary.totalTokens.total, hero: true)
            let reqPart = t(
                "\(formatInteger(summary.totalRequests)) 请求",
                pluralInt64(summary.totalRequests, singular: "req", plural: "reqs"),
                locale: locale
            )
            let badge: String
            if summary.sourceFilter != nil, summary.allToolsGrandTotal > 0 {
                badge = formatShare(summary.totalTokens.total, of: summary.allToolsGrandTotal)
            } else if let delta = formatPeriodDelta(current: summary.totalTokens.total, previous: summary.previousPeriodTotalTokens) {
                badge = delta
            } else {
                badge = reqPart
            }
            let detail: String
            if summary.sourceFilter != nil, summary.allToolsGrandTotal > 0 {
                let share = formatShare(summary.totalTokens.total, of: summary.allToolsGrandTotal)
                detail = t(
                    "\(reqPart) · 占总用量 \(share) · 输出 \(formatCompactTokens(summary.totalTokens.output))",
                    "\(reqPart) · \(share) of total · Out \(formatCompactTokens(summary.totalTokens.output))",
                    locale: locale
                )
            } else {
                detail = t(
                    "\(reqPart) · 输入 \(formatCompactTokens(summary.totalTokens.input)) · 输出 \(formatCompactTokens(summary.totalTokens.output))",
                    "\(reqPart) · In \(formatCompactTokens(summary.totalTokens.input)) · Out \(formatCompactTokens(summary.totalTokens.output))",
                    locale: locale
                )
            }
            var card: [String: Any] = [
                "id": "card-total",
                "symbol": "chart.bar",
                "label": t("Token 总量", "Total Tokens", locale: locale),
                "value": totalPair.value,
                "badge": badge,
                "badgeTone": "neutral",
                "visual": ["form": "readout"],
                "detail": detail,
                "tone": "accent",
            ]
            if let unit = totalPair.unit {
                card["unit"] = unit
            }
            return card
        }
    }
}
