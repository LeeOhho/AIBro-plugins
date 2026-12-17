import AIBroDomain
import Darwin
import Foundation

public struct LocalUsageOptions: Equatable, Sendable {
    public var defaultWindow: UsageDashboardWindow = .hours24
    public var menuBarMetric: String = "total" // total | cache_hit | top_model | decode_speed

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
           ["total", "cache_hit", "top_model", "decode_speed"].contains(rawMetric) {
            menuBarMetric = rawMetric
        }
    }
}

/// Capability flags negotiated during `plugin.handshake` so v2.8.0 chart primitives degrade cleanly
/// on older hosts (`v2.2.0`–`v2.7.3`) while keeping `protocolVersion: 1` and `minHostVersion: "2.2.0"`.
public struct UsageHostCapabilities: Equatable, Sendable {
    public var supportsBarsBlock: Bool
    public var supportsRowIndent: Bool
    public var supportsChartStyles: Bool
    public var supportsChartRawScale: Bool
    public var supportsComposition: Bool
    public var supportsFiveColumnComposition: Bool
    public var supportsHeatmap: Bool
    public var supportsInspector: Bool
    public var supportsMirrorTrace: Bool

    public init(
        supportsBarsBlock: Bool = true,
        supportsRowIndent: Bool = true,
        supportsChartStyles: Bool = true,
        supportsChartRawScale: Bool = true,
        supportsComposition: Bool = true,
        supportsFiveColumnComposition: Bool = true,
        supportsHeatmap: Bool = true,
        supportsInspector: Bool = false,
        supportsMirrorTrace: Bool = true
    ) {
        self.supportsBarsBlock = supportsBarsBlock
        self.supportsRowIndent = supportsRowIndent
        self.supportsChartStyles = supportsChartStyles
        self.supportsChartRawScale = supportsChartRawScale
        self.supportsComposition = supportsComposition
        self.supportsFiveColumnComposition = supportsFiveColumnComposition
        self.supportsHeatmap = supportsHeatmap
        self.supportsInspector = supportsInspector
        self.supportsMirrorTrace = supportsMirrorTrace
    }

    public static let v28Full = UsageHostCapabilities()

    public static let legacyV27 = UsageHostCapabilities(
        supportsBarsBlock: true,
        supportsRowIndent: true,
        supportsChartStyles: false,
        supportsChartRawScale: false,
        supportsComposition: false,
        supportsFiveColumnComposition: false,
        supportsHeatmap: false,
        supportsMirrorTrace: false
    )

    public static func resolve(hostCapabilities: Set<String>, hostVersion: String?) -> UsageHostCapabilities {
        UsageHostCapabilities(
            supportsBarsBlock: hostCapabilities.isEmpty || hostCapabilities.contains("ui.bars"),
            supportsRowIndent: UsageDeclarativePresenter.supportsHierarchicalListRows(hostVersion: hostVersion),
            supportsChartStyles: hostCapabilities.contains("ui.chartStyles"),
            supportsChartRawScale: hostCapabilities.contains("ui.chartRawScale"),
            supportsComposition: hostCapabilities.contains("ui.composition"),
            supportsFiveColumnComposition: hostCapabilities.contains("ui.composition")
                && UsageDeclarativePresenter.isHostVersionAtLeast(hostVersion, major: 2, minor: 8, patch: 1),
            supportsHeatmap: hostCapabilities.contains("ui.heatmap"),
            supportsInspector: hostCapabilities.contains("ui.instrument"),
            supportsMirrorTrace: hostCapabilities.contains("ui.mirrorTrace")
        )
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
/// for AI Usage. Hosts advertising ui.linkedProbe can switch between timeline and classic analysis.
/// - Strict Direction A & Host v2.8.1 Five Visual Mother Principles (Row Weight Parity, Zero Visual Smudges, 5-Column Composition).
/// - 380pt Popover fits comfortably within one-screen budget (zero resize bounce across 24h/7d/30d/90d):
///   4-way window rail -> 3-state morphing `pop-hero` (raw smooth curve + hover probe)
///   -> 2 symmetric `readout` Bento KPI cards (cache hit + decode speed, zero detail)
///   -> strictly <= 5 clean readout rows of tool->model tree with symbol-aligned overflow.
/// - Main Page: zero `headerActions` -> 4-way window rail -> optional focused-tool banner ->
///   3 equal-height Bento KPI cards (`readout`, `ring/arc270/split`, `readout` speed with peak/samples) ->
///   raw-scale skyline trend `bars` (unified `M/d` dates) -> 5-column `composition` (v2.8.1+) ->
///   `30d/90d` 13-week `heatmap` -> collapsible Top-6 wash models -> collapsible Top-5 Tools / Projects switch.
public enum UsageDeclarativePresenter {
    public static let pluginID = "com.aibro.plugin.local-usage"
    public static let pluginVersion = "1.5.3"

    /// Semantic version comparison for optional Host enhancements (`nil`/empty defaults to `defaultIfUnknown`).
    public static func isHostVersionAtLeast(
        _ hostVersion: String?,
        major: Int,
        minor: Int,
        patch: Int = 0,
        defaultIfUnknown: Bool = false
    ) -> Bool {
        guard let raw = hostVersion?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return defaultIfUnknown
        }
        let core = raw.split(separator: "-", maxSplits: 1).first.map(String.init) ?? raw
        let parts = core.split(separator: ".").compactMap { Int($0) }
        guard parts.count >= 2 else { return defaultIfUnknown }
        let hMajor = parts[0]
        let hMinor = parts[1]
        let hPatch = parts.count >= 3 ? parts[2] : 0
        if hMajor != major { return hMajor > major }
        if hMinor != minor { return hMinor > minor }
        return hPatch >= patch
    }

    /// Host v1.3.0+ renders native 24pt indented tree rows with a 6pt dot when `indentLevel >= 1`.
    public static func supportsHierarchicalListRows(hostVersion: String?) -> Bool {
        isHostVersionAtLeast(hostVersion, major: 1, minor: 3, patch: 0, defaultIfUnknown: true)
    }

    /// Host v2.7.3+ automatically increments `popoverRevisions` when `page.action` returns, so
    /// plugins should skip emitting a redundant `host.ui.invalidate(target: "popover")`.
    public static func hostAutoRefreshesPopoverAfterAction(hostVersion: String?) -> Bool {
        isHostVersionAtLeast(hostVersion, major: 2, minor: 7, patch: 3, defaultIfUnknown: false)
    }

    // MARK: - Formatting & Normalization

    /// Pick the unit from the original count before rounding. Adaptive precision keeps
    /// every readout crisp and prevents overflow in narrow 380pt popovers and 980pt cards:
    /// `< 10` up to 2 decimals, `10..<100` up to 1 decimal, `>= 100` integer (trailing zeros stripped).
    public static func formatCompactTokens(_ count: Int64) -> String {
        let magnitude = max(0, count)
        guard magnitude >= 1_000 else { return String(magnitude) }
        let (divisor, unit): (Int64, String) = magnitude >= 1_000_000_000 ? (1_000_000_000, "B")
            : magnitude >= 1_000_000 ? (1_000_000, "M") : (1_000, "k")
        let whole = magnitude / divisor
        let rem = magnitude % divisor
        if whole >= 100 {
            let rounded = whole + (rem >= divisor / 2 ? 1 : 0)
            let clamped = divisor < 1_000_000_000 ? min(rounded, 999) : rounded
            return "\(clamped)\(unit)"
        } else if whole >= 10 {
            let tenths = whole * 10 + (rem * 10 + divisor / 2) / divisor
            if tenths >= 1_000 { return "100\(unit)" }
            let fraction = tenths % 10
            return fraction == 0 ? "\(tenths / 10)\(unit)" : "\(tenths / 10).\(fraction)\(unit)"
        } else {
            // Divide first so even large values never lose precision to floating-point rounding.
            let centi = whole * 100 + (rem * 100 + divisor / 2) / divisor
            if centi >= 1_000 { return "10\(unit)" }
            let fraction = centi % 100
            let digits = fraction == 0 ? "" : fraction % 10 == 0 ? ".\(fraction / 10)"
                : fraction < 10 ? ".0\(fraction)" : ".\(fraction)"
            return "\(centi / 100)\(digits)\(unit)"
        }
    }

    public static func formatCompactTokensWithUnit(_ count: Int64) -> (value: String, unit: String?) {
        let formatted = formatCompactTokens(count)
        return (formatted, formatted.last.flatMap { "kMB".contains($0) ? String($0) : nil })
    }

    /// Zero-allocation decimal thousands grouping (replaces per-call `NumberFormatter` heap allocations).
    public static func formatInteger(_ value: Int64) -> String {
        let raw = String(max(0, value))
        let count = raw.count
        guard count > 3 else { return raw }
        var out = ""
        out.reserveCapacity(count + (count - 1) / 3)
        var nextComma = count % 3
        if nextComma == 0 { nextComma = 3 }
        var idx = 0
        for ch in raw {
            if idx > 0 && idx == nextComma {
                out.append(",")
                nextComma += 3
            }
            out.append(ch)
            idx += 1
        }
        return out
    }

    /// Thread-safe, zero-allocation UTC RFC 3339 timestamp formatting.
    private static func formatISO8601UTC(_ date: Date) -> String {
        var seconds = time_t(date.timeIntervalSince1970.rounded(.towardZero))
        var utc = tm()
        gmtime_r(&seconds, &utc)
        return String(
            format: "%04d-%02d-%02dT%02d:%02d:%02dZ",
            Int(utc.tm_year) + 1900,
            Int(utc.tm_mon) + 1,
            Int(utc.tm_mday),
            Int(utc.tm_hour),
            Int(utc.tm_min),
            Int(utc.tm_sec)
        )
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
        let quantizedSecondaryGauge = (payload["secondaryGaugeFraction"] as? Double).map { Int(($0 * 100.0).rounded()) } ?? -1
        return [
            payload["pluginName"] as? String ?? "",
            payload["symbol"] as? String ?? "",
            payload["compactText"] as? String ?? "",
            payload["standardText"] as? String ?? "",
            payload["detailedText"] as? String ?? "",
            payload["tone"] as? String ?? "",
            String(quantizedGauge),
            String(quantizedSecondaryGauge),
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

    private static func menuBarWindowToken(_ window: UsageDashboardWindow, locale: String) -> String {
        switch window {
        case .hours24: return "24h"
        case .days7: return "7d"
        case .days30: return "30d"
        case .days90: return "90d"
        case .allTime: return t("全部", "All", locale: locale)
        }
    }

    private static func windowShortLabel(_ window: UsageDashboardWindow, locale: String) -> String {
        switch window {
        case .hours24: return t("24 小时", "24h", locale: locale)
        case .days7: return t("7 天", "7d", locale: locale)
        case .days30: return t("30 天", "30d", locale: locale)
        case .days90: return t("90 天", "90d", locale: locale)
        case .allTime: return t("全部", "All", locale: locale)
        }
    }

    private static func windowLongLabel(_ window: UsageDashboardWindow, locale: String) -> String {
        switch window {
        case .hours24: return t("近 24 小时", "Last 24h", locale: locale)
        case .days7: return t("近 7 天", "Last 7d", locale: locale)
        case .days30: return t("近 30 天", "Last 30d", locale: locale)
        case .days90: return t("近 90 天", "Last 90d", locale: locale)
        case .allTime: return t("全部历史", "All time", locale: locale)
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
            let rounded = formatCompactTokens(max(1, Int64(tps.rounded())))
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

    // MARK: - Tool -> Model Hierarchy (Popover: Clear Parent Wash vs Indented Tree Models + Clickable Expand)

    private static func buildPopoverToolModelRows(
        tools: [UsageToolGroupRow],
        grandTotal: Int64,
        locale: String,
        supportsRowIndent: Bool,
        supportsWash: Bool,
        expanded: Bool
    ) -> [[String: Any]] {
        guard !tools.isEmpty else { return [] }

        let maxToolTotal = tools.first?.tokens.total ?? 1
        let visibleTools: [UsageToolGroupRow]
        let perToolModelCaps: [Int]
        let overflowTools: [UsageToolGroupRow]

        if expanded {
            // Expanded view: show all active tools (up to 15) + their top models, with a collapse row at bottom.
            visibleTools = Array(tools.prefix(15))
            let baseCap = visibleTools.count == 1 ? 10 : (visibleTools.count == 2 ? 4 : 2)
            // Never emit a pointless "1 more model" row when showing that 1 model takes the exact same row height.
            perToolModelCaps = visibleTools.map { tool in
                tool.models.count == baseCap + 1 ? tool.models.count : baseCap
            }
            overflowTools = Array(tools.dropFirst(visibleTools.count))
        } else if tools.count == 1 {
            // 1 tool + up to 3 models (or 4 if total == 4, avoiding a pointless "1 more model" row).
            visibleTools = [tools[0]]
            perToolModelCaps = [tools[0].models.count == 4 ? 4 : 3]
            overflowTools = []
        } else if tools.count == 2 {
            // 2 tools: show up to 3 models in 5 rows; if only 1 extra model exists across both tools (total <= 4 models),
            // show it directly in row 6 instead of wasting row 6 on "Show 1 more model".
            visibleTools = Array(tools.prefix(2))
            let m0 = tools[0].models.count
            let m1 = tools[1].models.count
            if m0 + m1 <= 4 {
                perToolModelCaps = [m0, m1]
            } else if m0 <= 1 {
                perToolModelCaps = [1, 2]
            } else {
                perToolModelCaps = [2, 1]
            }
            overflowTools = []
        } else {
            // Top 2 tools (1 top model each) + clickable overflow row => compact 5 rows until user clicks Expand.
            visibleTools = Array(tools.prefix(2))
            perToolModelCaps = [1, 1]
            overflowTools = Array(tools.dropFirst(2))
        }

        var rows: [[String: Any]] = []
        var totalHiddenModelsInCompact = 0

        for (toolIndex, tool) in visibleTools.enumerated() {
            let isLeaderTool = toolIndex == 0
            let toolTitle = localizedSourceTitle(tool.source, locale: locale)
            // Parent Agent Tool row: 24x24 icon tile + subtle wash proportion band creates clear visual
            // separation from unshaded indented child model rows directly beneath it.
            var toolRow: [String: Any] = [
                "id": "tool-\(tool.source.rawValue)",
                "title": toolTitle,
                "symbol": toolSymbol(for: tool.source),
                "secondaryValue": formatShare(tool.tokens.total, of: grandTotal),
                "value": formatCompactTokens(tool.tokens.total),
                "badgeTone": isLeaderTool ? "accent" : "neutral",
            ]
            if supportsWash {
                toolRow["progress"] = relativeProgress(tool.tokens.total, maxTotal: maxToolTotal)
                toolRow["visual"] = ["form": "wash"]
            }
            rows.append(toolRow)

            let cap = perToolModelCaps[toolIndex]
            let visibleModels = Array(tool.models.prefix(cap))
            let hiddenModelsForTool = max(0, tool.models.count - visibleModels.count)
            totalHiddenModelsInCompact += hiddenModelsForTool

            let showInlineMoreModelsRow = (expanded && hiddenModelsForTool > 0)
                || (!expanded && tools.count == 1 && hiddenModelsForTool > 0)

            for (mIdx, modelRow) in visibleModels.enumerated() {
                let isLeaderModel = isLeaderTool && mIdx == 0
                let isLastChild = (mIdx == visibleModels.count - 1) && !showInlineMoreModelsRow
                let branchPrefix = isLastChild ? "└ " : "├ "
                let secondaryText: String
                if let speed = modelRow.speed, let tps = speed.tokensPerSecond {
                    secondaryText = "\(formatCompactTokens(max(1, Int64(tps.rounded())))) tok/s"
                } else if modelRow.requests > 0 {
                    secondaryText = t("\(formatInteger(modelRow.requests)) 次", "\(formatInteger(modelRow.requests))r", locale: locale)
                } else {
                    secondaryText = formatShare(modelRow.tokens.total, of: grandTotal)
                }
                // Pure unshaded readout child row with explicit tree branch connector (`├` / `└`)
                // so parent Agent Tool vs subordinate Model is immediately distinct at a glance.
                rows.append([
                    "id": "tool-\(tool.source.rawValue)-model::\(modelRow.model)",
                    "title": "\(branchPrefix)\(modelRow.model)",
                    "secondaryValue": secondaryText,
                    "value": formatCompactTokens(modelRow.tokens.total),
                    "badgeTone": isLeaderModel ? "accent" : "neutral",
                    "visual": ["form": "readout"],
                    "indentLevel": supportsRowIndent ? 1 : 0,
                ])
            }

            if showInlineMoreModelsRow {
                let hiddenTokens = tool.models.dropFirst(visibleModels.count).reduce(Int64(0)) { $0 &+ $1.tokens.total }
                let label = t("└ 其余 \(hiddenModelsForTool) 个模型", "└ \(hiddenModelsForTool) more models", locale: locale)
                var moreRow: [String: Any] = [
                    "id": "tool-\(tool.source.rawValue)-more",
                    "title": label,
                    "value": formatCompactTokens(hiddenTokens),
                    "badgeTone": "neutral",
                    "visual": ["form": "readout"],
                    "indentLevel": supportsRowIndent ? 1 : 0,
                ]
                if !expanded && tools.count == 1 {
                    moreRow["action"] = [
                        "id": "popover.toggleExpand",
                        "title": t("展开", "Expand", locale: locale),
                        "style": "quiet",
                    ]
                }
                rows.append(moreRow)
            }
        }

        if !expanded {
            if !overflowTools.isEmpty {
                let overflowTokens = overflowTools.reduce(Int64(0)) { $0 &+ $1.tokens.total }
                let rawFirstExtra = localizedSourceTitle(overflowTools[0].source, locale: locale)
                let shortFirstExtra = truncateDisplayWidth(
                    rawFirstExtra.replacingOccurrences(of: " / Cowork", with: ""),
                    maxUnits: 12
                )
                let label = overflowTools.count == 1
                    ? t("其余 1 个工具（\(shortFirstExtra)）", "1 more (\(shortFirstExtra))", locale: locale)
                    : t("其余 \(overflowTools.count) 个工具（\(shortFirstExtra) 等）", "\(overflowTools.count) more (\(shortFirstExtra)…)", locale: locale)
                // Clickable Expand row: keeps default popover sleek while letting user pull open all tools & models.
                rows.append([
                    "id": "tools-overflow",
                    "symbol": "square.stack.3d.up",
                    "title": label,
                    "secondaryValue": formatShare(overflowTokens, of: grandTotal),
                    "value": formatCompactTokens(overflowTokens),
                    "badgeTone": "neutral",
                    "action": [
                        "id": "popover.toggleExpand",
                        "title": t("展开", "Expand", locale: locale),
                        "style": "quiet",
                    ],
                ])
            } else if tools.count == 2 && totalHiddenModelsInCompact > 0 {
                rows.append([
                    "id": "tools-overflow",
                    "symbol": "chevron.down",
                    "title": t("展开其余 \(totalHiddenModelsInCompact) 个模型", "Show \(totalHiddenModelsInCompact) more models", locale: locale),
                    "badgeTone": "neutral",
                    "action": [
                        "id": "popover.toggleExpand",
                        "title": t("展开", "Expand", locale: locale),
                        "style": "quiet",
                    ],
                ])
            }
            return Array(rows.prefix(6))
        }

        // Expanded state: add tail summary if >15 tools + clickable Collapse control at bottom.
        if !overflowTools.isEmpty {
            let overflowTokens = overflowTools.reduce(Int64(0)) { $0 &+ $1.tokens.total }
            rows.append([
                "id": "tools-overflow",
                "symbol": "square.stack.3d.up",
                "title": t("其余 \(overflowTools.count) 个工具", "\(overflowTools.count) more tools", locale: locale),
                "secondaryValue": formatShare(overflowTokens, of: grandTotal),
                "value": formatCompactTokens(overflowTokens),
                "badgeTone": "neutral",
            ])
        }
        rows.append([
            "id": "popover-tools-collapse",
            "symbol": "chevron.up",
            "title": t("收起工具列表", "Collapse Tools", locale: locale),
            "badgeTone": "neutral",
            "action": [
                "id": "popover.toggleExpand",
                "title": t("收起", "Collapse", locale: locale),
                "style": "quiet",
            ],
        ])
        return Array(rows.prefix(96))
    }

    // MARK: - Main Page Tool Distribution Rows (Click-to-Focus)

    private static func buildToolSummaryRows(
        tools: [UsageToolGroupRow],
        grandTotal: Int64,
        focusedSource: UsageSource?,
        locale: String,
        supportsWash: Bool,
        expanded: Bool
    ) -> [[String: Any]] {
        let maxToolTotal = tools.first?.tokens.total ?? 1
        let defaultCap = 5
        let capped: [UsageToolGroupRow]
        if expanded || tools.count <= defaultCap {
            capped = Array(tools.prefix(20))
        } else {
            var top = Array(tools.prefix(defaultCap))
            if let focusedSource,
               !top.contains(where: { $0.source == focusedSource }),
               let focusedRow = tools.first(where: { $0.source == focusedSource }) {
                top[defaultCap - 1] = focusedRow
            }
            capped = top
        }

        var rows: [[String: Any]] = capped.enumerated().map { idx, tool in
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
            if supportsWash {
                row["visual"] = ["form": "wash"]
            }
            if !subParts.isEmpty {
                row["subtitle"] = subParts.joined(separator: " · ")
            }
            return row
        }

        if tools.count > defaultCap {
            let visibleLimit = min(20, tools.count)
            rows.append([
                "id": "tools-toggle-expand",
                "symbol": expanded ? "chevron.up" : "chevron.down",
                "title": expanded
                    ? t("收起工具列表", "Collapse Tools", locale: locale)
                    : t("展开全部 \(visibleLimit) 个工具", "Show All \(visibleLimit) Tools", locale: locale),
                "badgeTone": "neutral",
                "action": [
                    "id": "tools.toggleExpand",
                    "title": expanded ? t("收起", "Collapse", locale: locale) : t("展开", "Expand", locale: locale),
                    "style": "quiet",
                ],
            ])
        }
        return rows
    }

    private static func buildProjectSummaryRows(
        projects: [UsageProjectSummaryRow],
        grandTotal: Int64,
        locale: String,
        supportsWash: Bool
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
                "id": "project::\(item.project)",
                "title": item.project,
                "symbol": "folder",
                "secondaryValue": formatShare(item.tokens.total, of: grandTotal),
                "value": formatCompactTokens(item.tokens.total),
                "badgeTone": rankTone(idx),
                "progress": relativeProgress(item.tokens.total, maxTotal: maxProjectTotal),
            ]
            if supportsWash {
                row["visual"] = ["form": "wash"]
            }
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

    // MARK: - Period controls

    private static func menuPeriods(_ summary: UsageDashboardSummary, locale: String) -> [String: Any] {
        let periods: [(UsageDashboardWindow, String, String)] = [
            (.hours24, "menu.today", t("今天", "Today", locale: locale)),
            (.days7, "menu.7d", t("近 7 天", "7 days", locale: locale)),
            (.days30, "menu.30d", t("近 30 天", "30 days", locale: locale)),
            (.allTime, "menu.all", t("全部", "All time", locale: locale))
        ]
        let historical = summary.probe?.hourly == true && summary.trendBuckets.first?.start != summary.probe?.calendar.startOfDay(for: summary.generatedAt)
        let items = periods.map { window, id, label in
            ["id": id, "title": label, "style": !historical && summary.window == window ? "primary" : "quiet"]
        }
        return ["type": "actions", "id": "pop-window-actions", "items": items]
    }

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
        compact: Bool,
        capabilities: UsageHostCapabilities
    ) -> [String: Any] {
        // Tier 1: Measured decode speed available
        if let speed = summary.overallSpeed, let tps = speed.tokensPerSecond {
            let rounded = formatCompactTokens(max(1, Int64(tps.rounded())))
            let rawBadge: String
            if let ttft = speed.averageTTFTSeconds, ttft > 0 {
                // In compact 380pt popover cards, round >=10s TTFT to integer seconds (`首字 11s`) so
                // `解码速度` never truncates to `解码速...` when a vertical scrollbar narrows the card.
                let sec = (compact && ttft >= 10.0)
                    ? "\(Int(ttft.rounded()))"
                    : String(format: "%.1f", ttft)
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
            // Host v2.8.1 Principle 2 (Row Weight Parity): keep all 3 main KPI cards within the same
            // ~98–104pt visual height band (Readout | split 270° Arc | Readout) so `card-total` and
            // `card-cache` never get stretched with a 55–65pt empty dead zone underneath.
            card["visual"] = ["form": "readout"]
            if !compact {
                var dParts: [String] = []
                if let peakTPS = summary.speedTrendPoints.map(\.tokensPerSecond).filter({ $0.isFinite && $0 > 0 }).max(),
                   peakTPS > tps * 1.15 {
                    let peakRounded = max(1, Int(peakTPS.rounded()))
                    dParts.append(t("峰值 \(peakRounded)", "Peak \(peakRounded)", locale: locale))
                }
                dParts.append(t("\(formatInteger(speed.samples)) 次计时", "\(formatInteger(speed.samples)) timed", locale: locale))
                if dParts.count < 2, let reasoning = summary.totalTokens.reasoning, reasoning > 0 {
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
            let rawBadge = compact ? t("输出 \(share)", "\(share) out", locale: locale) : t("占输出 \(share)", "\(share) of output", locale: locale)
            var card: [String: Any] = [
                "id": id,
                "symbol": "brain",
                "label": t("推理输出", "Reasoning", locale: locale),
                "value": pair.value,
                "badge": compact ? truncateDisplayWidth(rawBadge, maxUnits: 10) : rawBadge,
                "badgeTone": "neutral",
                "tone": "neutral",
            ]
            if compact {
                card["visual"] = ["form": "readout"]
            } else {
                card["progress"] = ratio
                if capabilities.supportsChartStyles {
                    card["visual"] = [
                        "form": "ring",
                        "dialStyle": "arc270",
                        "cardLayout": "split",
                        "showTicks": true,
                    ]
                } else {
                    card["visual"] = ["form": "track"]
                }
            }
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
        case let .scanning(progress, currentSource, complete, total):
            if summary.probe != nil {
                let status = t("同步中", "Syncing", locale: locale)
                let source = currentSource ?? t("本机日志", "Local logs", locale: locale)
                var result: [String: Any] = [
                    "pluginID": pluginID, "pluginName": name, "symbol": "arrow.triangle.2.circlepath",
                    "compactText": status, "standardText": status, "detailedText": "\(status) · \(source)",
                    "tone": "neutral", "tooltip": "\(name) · \(status) · \(source)", "needsAttention": false
                ]
                if total > 0 && complete > 0 { result["gaugeFraction"] = min(1, Double(complete) / Double(total)) }
                return result
            }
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
                "secondaryGaugeFraction": 1.0,
                // Protocol §3.0: always emit canonical "healthy" for full compatibility across v2.2.0–v2.8.0+.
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
        let day = summary.probe?.hourly == true ? summary.trendBuckets.first?.start : nil
        let winPrefix = day.flatMap { date in
            summary.probe?.calendar.isDate(date, inSameDayAs: summary.generatedAt) == true
                ? t("今天", "Today", locale: locale) : summary.probe?.dateToken(date, short: true)
        } ?? menuBarWindowToken(summary.window, locale: locale)
        let windowName = day.flatMap { summary.probe?.dateToken($0, english: isEnglish(locale)) }
            ?? windowLongLabel(summary.window, locale: locale)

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
        case "decode_speed":
            if let tps = summary.overallSpeed?.tokensPerSecond {
                let rounded = formatCompactTokens(max(1, Int64(tps.rounded())))
                compactText = "\(rounded)t/s"
                standardText = "\(rounded) tok/s"
                detailedText = "\(rounded) tok/s · \(winPrefix) \(compactTotal)"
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
        let speedSuffix: String
        if let tps = summary.overallSpeed?.tokensPerSecond {
            speedSuffix = " · \(formatCompactTokens(max(1, Int64(tps.rounded())))) tok/s"
        } else {
            speedSuffix = ""
        }
        let headerLine = isEnglish(locale)
            ? "\(name) (\(windowName)): \(formatCompactTokens(total)) tokens\(deltaSuffix)\(speedSuffix)"
            : "\(name)（\(windowName)）：\(formatCompactTokens(total)) Token\(deltaSuffix)\(speedSuffix)"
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
        // Host v2.8 `AIBroMark.dialImage` renders concentric dual arcs: outer = cache hit rate,
        // inner (`secondaryGaugeFraction`) = current period pace relative to preceding period.
        if let prev = summary.previousPeriodTotalTokens, prev > 0, total > 0 {
            payload["secondaryGaugeFraction"] = min(1.0, max(0.02, Double(total) / Double(prev)))
        }
        return payload
    }

    private static func popoverWindowLabel(_ summary: UsageDashboardSummary, locale: String) -> String {
        if let probe = summary.probe, probe.hourly, let start = summary.trendBuckets.first?.start {
            return probe.calendar.isDate(start, inSameDayAs: summary.generatedAt)
                ? t("今天", "Today", locale: locale) : probe.dateToken(start, english: isEnglish(locale))
        }
        return windowLongLabel(summary.window, locale: locale)
    }

    // MARK: - Popover Document (`popover.render`, 380pt)

    public static func popoverDocument(
        summary: UsageDashboardSummary,
        locale: String = "zh-Hans",
        isRefreshing: Bool = false,
        supportsRowIndent: Bool = true,
        scanState: UsageScanVisualState = .idle,
        popoverExpanded: Bool = false,
        supportsTimeline: Bool = true,
        capabilities: UsageHostCapabilities = .v28Full
    ) -> [String: Any] {
        let name = t("AI 用量", "AI Usage", locale: locale)
        let total = summary.totalTokens.total
        let resolvedScan = effectiveScanState(summary: summary, explicit: scanState, isRefreshing: isRefreshing, locale: locale)
        if supportsTimeline, let probe = summary.probe { return timeline(probe, summary, resolvedScan, locale, compact: true) }
        let effectiveIndent = supportsRowIndent && capabilities.supportsRowIndent
        var blocks: [[String: Any]] = []

        blocks.append(menuPeriods(summary, locale: locale))

        if (total == 0 || summary.tools.isEmpty) && !resolvedScan.isScanning {
            blocks.append([
                "type": "empty",
                "id": "pop-empty",
                "systemImage": "chart.bar",
                "title": t("\(popoverWindowLabel(summary, locale: locale))无本地记录", "No Local Logs in \(popoverWindowLabel(summary, locale: locale))", locale: locale),
                "message": t("切换时间范围或重新扫描本机日志。", "Change the period or rescan local logs.", locale: locale),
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

        // Block 2: Constant-ID `pop-hero` (Idle raw-scale smooth sparkline <-> Scanning adaptive LED <-> Done green lock)
        blocks.append(buildPopoverHero(summary: summary, scanState: resolvedScan, locale: locale, capabilities: capabilities))

        if total > 0 && !summary.tools.isEmpty {
            // Block 3: Symmetric 2-Column Compact Readout KPI Cards (strict Row Weight Parity per v2.8.1 Principle 2)
            let cacheRate = summary.totalTokens.cacheHitRate
            var cacheCard: [String: Any] = [
                "id": "pop-cache",
                "symbol": "tray.2",
                "label": t("缓存命中", "Cache Hit", locale: locale),
                "value": formatPercent(cacheRate),
                "visual": ["form": "readout"],
                "tone": cacheRateTone(cacheRate),
            ]
            if cacheRate != nil {
                cacheCard["unit"] = "%"
            }
            if summary.totalTokens.cacheRead > 0 {
                let rawRead = t("读 \(formatCompactTokens(summary.totalTokens.cacheRead))", "Read \(formatCompactTokens(summary.totalTokens.cacheRead))", locale: locale)
                cacheCard["badge"] = truncateDisplayWidth(rawRead, maxUnits: 10)
                cacheCard["badgeTone"] = "neutral"
            }

            let speedCard = buildAdaptiveSpeedCard(
                id: "pop-speed",
                summary: summary,
                locale: locale,
                compact: true,
                capabilities: capabilities
            )

            blocks.append([
                "type": "metrics",
                "id": "pop-kpis",
                "style": "bento",
                "items": [cacheCard, speedCard],
            ])

            // Block 4: Tool -> Model Hierarchy (parent wash bar + indented tree models + clickable Expand/Collapse)
            let groupedRows = buildPopoverToolModelRows(
                tools: summary.tools,
                grandTotal: total,
                locale: locale,
                supportsRowIndent: effectiveIndent,
                supportsWash: capabilities.supportsChartStyles,
                expanded: popoverExpanded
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
        locale: String,
        capabilities: UsageHostCapabilities
    ) -> [String: Any] {
        // Window-scoped ID keeps in-place 3-state morphing & refresh damping within a window while
        // ensuring Host v2.8 refreshes the hero title cleanly across window switches.
        let heroID = "pop-hero-\(summary.window.rawValue)"
        let segmentsSpec: Any = capabilities.supportsChartStyles ? "auto" : 16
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
                "id": heroID,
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
                "visual": ["form": "segments", "segments": segmentsSpec],
                "tone": "accent",
            ]

        case let .completed(addedTokens, totalSources):
            let totalPair = formatCompactTokensWithUnit(summary.totalTokens.total)
            let titleText = addedTokens > 0
                ? t("同步完成 · +\(formatCompactTokens(addedTokens)) 新增", "Sync Complete · +\(formatCompactTokens(addedTokens)) New", locale: locale)
                : t("同步完成 · 数据已最新", "Sync Complete · Up to Date", locale: locale)
            var hero: [String: Any] = [
                "type": "hero",
                "id": heroID,
                "state": "done",
                "title": titleText,
                "value": totalPair.value,
                "subtitle": t(
                    "\(totalSources) 个来源已核验 · 只读元数据",
                    "\(totalSources) sources verified · metadata only",
                    locale: locale
                ),
                "progress": 1.0,
                "visual": ["form": "segments", "segments": segmentsSpec],
                "tone": "success",
            ]
            if let unit = totalPair.unit {
                hero["unit"] = unit
            }
            return hero

        case .idle:
            let totalPair = formatCompactTokensWithUnit(summary.totalTokens.total)
            let winLong = popoverWindowLabel(summary, locale: locale)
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
                "id": heroID,
                "title": titleText,
                "value": totalPair.value,
                "subtitle": subtitleText,
                "tone": "accent",
            ]
            if let unit = totalPair.unit {
                hero["unit"] = unit
            }

            let visibleBuckets = summary.probe?.hourly == true
                ? summary.trendBuckets.filter { $0.start <= summary.generatedAt }
                : summary.trendBuckets
            let sparkBuckets = visibleBuckets.count >= 2 ? visibleBuckets : summary.trendBuckets
            let totals = sparkBuckets.map(\.totalTokens)
            if capabilities.supportsChartRawScale, totals.count >= 2, (totals.max() ?? 0) > 0 {
                let avgTokens = summary.totalTokens.total / Int64(max(1, totals.count))
                let average = Double(summary.totalTokens.total) / Double(totals.count)
                let scale: [String: Any] = [
                    "mode": "raw",
                    "unit": "tok",
                    "min": 0.0,
                    "benchmark": average,
                    "benchmarkLabel": t("均 \(formatCompactTokens(avgTokens))", "Avg \(formatCompactTokens(avgTokens))", locale: locale),
                    "labels": sparkBuckets.map(\.tooltipPrefix),
                ]
                hero["sparkline"] = totals.map(Double.init)
                hero["visual"] = [
                    "curveStyle": "smooth",
                    "showBenchmark": true,
                    "interactiveProbe": true,
                    "scale": scale,
                ]
            } else if let primaryTrace = logScaledSeries(totals.map { Double($0) }) {
                // Legacy host (< v2.8.0) dual-track log1p sparkline fallback.
                hero["sparkline"] = primaryTrace
                if let outputTrace = logScaledSeries(sparkBuckets.map { Double($0.outputTokens) }) {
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
        toolsExpanded: Bool = false,
        distributionMode: UsageDistributionMode = .tools,
        scanState: UsageScanVisualState = .idle,
        heatmapDays: [UsageHeatmapDay] = [],
        capabilities: UsageHostCapabilities = .v28Full
    ) -> [String: Any] {
        let name = t("AI 用量", "AI Usage", locale: locale)
        let resolvedScan = effectiveScanState(summary: summary, explicit: scanState, isRefreshing: isRefreshing, locale: locale)
        if let probe = summary.probe { return timeline(probe, summary, resolvedScan, locale, compact: false, inspector: capabilities.supportsInspector) }
        var effectiveCaps = capabilities
        effectiveCaps.supportsBarsBlock = supportsBarsBlock && capabilities.supportsBarsBlock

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
            modelsExpanded: modelsExpanded,
            toolsExpanded: toolsExpanded,
            distributionMode: distributionMode,
            scanState: resolvedScan,
            heatmapDays: heatmapDays,
            capabilities: effectiveCaps
        )

        return [
            "title": name,
            "subtitle": subtitle,
            "headerActions": [] as [[String: Any]],
            "blocks": blocks,
            "refreshedAt": formatISO8601UTC(summary.generatedAt),
        ]
    }

    private static func timeline(
        _ probe: UsageProbeData, _ summary: UsageDashboardSummary, _ scan: UsageScanVisualState,
        _ locale: String, compact: Bool, inspector: Bool = false
    ) -> [String: Any] {
        var blocks: [[String: Any]] = []
        var status: [String: Any]?
        switch scan {
        case let .scanning(_, source, completed, total):
            let value = source ?? t("本机日志", "Local logs", locale: locale)
            var item: [String: Any] = ["id": "sync", "state": "running", "label": t("正在同步", "Syncing", locale: locale), "value": value]
            if total > 0 && completed > 0 { item["progress"] = min(1, Double(completed) / Double(total)) }
            status = item
        case let .completed(added, _):
            status = ["id": "sync", "state": "done", "label": t("已同步", "Synced", locale: locale),
                      "value": "+\(formatCompactTokens(added)) tokens"]
        case .idle:
            break
        }
        if compact {
            blocks.append(menuPeriods(summary, locale: locale))
            let label = summary.window == .allTime ? t("累计用量", "All-time total", locale: locale)
                : t("合计", "Total", locale: locale)
            let total = formatCompactTokens(summary.totalTokens.total)
            let row = ["id": "period-total", "title": label, "value": "\(total) tokens"]
            blocks.append(["type": "list", "layout": "compact", "id": "pop-total", "rows": [row]])
        }
        if let status { blocks.append(["type": "metrics", "id": "sync-status", "items": [status]]) }
        let analysis = ["id":"view.analysis", "title":t("更多分析","Analysis",locale:locale),
                        "style":"quiet", "systemImage":"chart.xyaxis.line"]
        var payload = probe.payload(summary,locale:locale)
        if inspector {
            let count = summary.tools.filter { $0.tokens.total > 0 && (summary.sourceFilter == nil || $0.source == summary.sourceFilter) }.count
            payload["inspector"] = [
                "title":t("时段明细","Period details",locale:locale),
                "caption":coverageCaption(summary, locale: locale),
                "count":t("\(count) 个来源", count == 1 ? "1 source" : "\(count) sources",locale:locale),
                "action":analysis
            ] as [String:Any]
        }
        blocks.append(["type":"linkedProbe", "id":"usage-timeline", "probe":payload])
        var document: [String: Any] = ["title": t("AI 用量", "AI Usage", locale: locale), "blocks": blocks]
        if !compact {
            let headerAnalysis: [String: Any] = [
                "id": "view.analysis",
                "title": t("更多分析", "Analysis", locale: locale),
                "style": "quiet",
            ]
            if inspector {
                document["headerActions"] = [
                    headerAnalysis,
                    ["id": "view.sources", "title": t("采集来源", "Sources", locale: locale), "style": "quiet"],
                ]
            } else {
                document["headerActions"] = [headerAnalysis]
            }
            document["refreshedAt"] = formatISO8601UTC(summary.generatedAt)
        }
        return document
    }

    private static func buildOverviewBlocks(
        summary: UsageDashboardSummary,
        locale: String,
        modelsExpanded: Bool,
        toolsExpanded: Bool,
        distributionMode: UsageDistributionMode,
        scanState: UsageScanVisualState,
        heatmapDays: [UsageHeatmapDay],
        capabilities: UsageHostCapabilities
    ) -> [[String: Any]] {
        var blocks: [[String: Any]] = []
        let total = summary.totalTokens.total

        // Main analysis retains its rolling and 90-day windows.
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
                    "仅展示 \(toolTitle) 在\(winLong)的趋势、构成、缓存率与模型明细",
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
            let winLong = windowLongLabel(summary.window, locale: locale)
            if let focused = summary.sourceFilter {
                let toolTitle = localizedSourceTitle(focused, locale: locale)
                blocks.append([
                    "type": "empty",
                    "id": "page-empty",
                    "systemImage": "chart.bar",
                    "title": t("\(toolTitle) \(winLong)无本地记录", "No \(toolTitle) Logs in \(winLong)", locale: locale),
                    "message": t("可切换更长周期查看该工具历史，或返回查看全部活跃工具。", "Switch to a longer period for this tool, or return to all active tools.", locale: locale),
                    "action": [
                        "id": "filter.clear",
                        "title": t("查看全部工具", "Show All Tools", locale: locale),
                        "systemImage": "arrow.uturn.backward",
                        "style": "secondary",
                    ],
                ])
            } else {
                blocks.append([
                    "type": "empty",
                    "id": "page-empty",
                    "systemImage": "chart.bar",
                    "title": t("\(winLong)无本地记录", "No Local Logs in \(winLong)", locale: locale),
                    "message": t("可切换 7 天 / 30 天 / 90 天查看历史，或手动重新扫描本机 AI 工具日志。", "Switch to 7d / 30d / 90d or scan local AI tool logs again.", locale: locale),
                    "action": [
                        "id": "refresh",
                        "title": t("重新扫描", "Rescan", locale: locale),
                        "systemImage": "arrow.clockwise",
                        "style": "secondary",
                    ],
                ])
            }
            return blocks
        }

        // Block 2: 3-Column Differentiated Bento KPI Grid (Readout | 270° Arc Dial | Raw Decode Curve)
        let totalCard = buildMainTotalCard(
            summary: summary,
            scanState: scanState,
            locale: locale,
            capabilities: capabilities
        )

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
            if capabilities.supportsChartStyles {
                cacheCard["visual"] = [
                    "form": "ring",
                    "dialStyle": "arc270",
                    "cardLayout": "split",
                    "showTicks": true,
                ]
            } else {
                cacheCard["visual"] = ["form": "track"]
            }
        } else {
            cacheCard["visual"] = ["form": "readout"]
        }
        if summary.totalTokens.cacheRead > 0 {
            cacheCard["badge"] = t("读 \(formatCompactTokens(summary.totalTokens.cacheRead))", "Read \(formatCompactTokens(summary.totalTokens.cacheRead))", locale: locale)
            cacheCard["badgeTone"] = "neutral"
        }

        let speedCard = buildAdaptiveSpeedCard(
            id: "card-speed",
            summary: summary,
            locale: locale,
            compact: false,
            capabilities: capabilities
        )

        blocks.append([
            "type": "metrics",
            "id": "page-bento-kpis",
            "style": "bento",
            "items": [totalCard, cacheCard, speedCard],
        ])

        // Block 3: Precision Skyline Trend Bars (24h | 7d | 30d | 90d; raw scale, benchmark line & 0-RPC hover probe)
        if capabilities.supportsBarsBlock,
           let peak = summary.trendBuckets.max(by: { $0.totalTokens < $1.totalTokens }),
           peak.totalTokens > 0 {
            let maxBucket = peak.totalTokens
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
            case .allTime:
                baseTrendTitle = t("历史用量", "Usage history", locale: locale)
                switch summary.trendUnit {
                case .year: avgUnit = t("年", "yr", locale: locale)
                case .month: avgUnit = t("月", "mo", locale: locale)
                default: avgUnit = t("日", "d", locale: locale)
                }
            case .days90:
                baseTrendTitle = t("近 90 天趋势", "Last 90 Days", locale: locale)
                avgUnit = t("日", "d", locale: locale)
            }
            let trendTitle = summary.sourceFilter.map { "\(baseTrendTitle) · \(localizedSourceTitle($0, locale: locale))" } ?? baseTrendTitle
            let bucketCount = max(1, Int64(summary.trendBuckets.count))
            let avgTokens = total / bucketCount
            let average = Double(total) / Double(bucketCount)
            let trendSubtitle: String
            if capabilities.supportsChartRawScale {
                // Host v2.8+ renders the exact peak value badge on the right; keep subtitle concise and non-redundant.
                trendSubtitle = t(
                    "峰值 \(peak.tooltipPrefix) · 均 \(formatCompactTokens(avgTokens))/\(avgUnit)",
                    "Peak \(peak.tooltipPrefix) · Avg \(formatCompactTokens(avgTokens))/\(avgUnit)",
                    locale: locale
                )
            } else {
                trendSubtitle = t(
                    "峰值 \(peak.tooltipPrefix) · \(formatCompactTokens(peak.totalTokens)) · 均 \(formatCompactTokens(avgTokens))/\(avgUnit)",
                    "Peak \(peak.tooltipPrefix) · \(formatCompactTokens(peak.totalTokens)) · Avg \(formatCompactTokens(avgTokens))/\(avgUnit)",
                    locale: locale
                )
            }

            let barItems: [[String: Any]] = summary.trendBuckets.enumerated().map { idx, bucket in
                let fraction = bucket.totalTokens > 0 ? max(0.04, Double(bucket.totalTokens) / Double(maxBucket)) : 0
                let isPeak = bucket.totalTokens == maxBucket
                // Keep `valueText` ultra-short (e.g. `575M`) so bar footers never truncate into `17...`.
                let shortValueText = bucket.totalTokens > 0 ? formatCompactTokens(bucket.totalTokens) : ""
                var item: [String: Any] = [
                    "id": "trend-\(idx)",
                    "label": bucket.label,
                    "fraction": fraction,
                    "valueText": shortValueText,
                    "tone": isPeak ? "accent" : "neutral",
                ]
                if capabilities.supportsChartRawScale {
                    item["value"] = Double(bucket.totalTokens)
                    item["highlight"] = isPeak
                }
                return item
            }

            var barsBlock: [String: Any] = [
                "type": "bars",
                "id": "page-trend-bars-\(summary.window.rawValue)",
                "title": trendTitle,
                "subtitle": trendSubtitle,
                "items": barItems,
            ]
            if capabilities.supportsChartRawScale {
                let compactAvg = formatCompactTokens(avgTokens)
                let benchLabel = isEnglish(locale) ? "Avg \(compactAvg)" : "均\(compactAvg)"
                let scaleDict: [String: Any] = [
                    "mode": "raw",
                    "unit": "tok",
                    "min": 0.0,
                    "benchmark": average,
                    "benchmarkLabel": benchLabel,
                    "labels": summary.trendBuckets.map(\.tooltipPrefix),
                ]
                barsBlock["scale"] = scaleDict
                barsBlock["visual"] = [
                    "barStyle": "skyline",
                    "showGrid": true,
                    "showBenchmark": true,
                    "interactiveProbe": true,
                    "scale": scaleDict,
                ]
            }
            blocks.append(barsBlock)
        }

        // Block 4: Token Composition Breakdown (Host v2.8.1 native 5-col wide layout; 4-col fallback on v2.8.0)
        if capabilities.supportsComposition,
           let compositionBlock = buildTokenCompositionBlock(
               summary: summary,
               locale: locale,
               supportsFiveColumns: capabilities.supportsFiveColumnComposition
           ) {
            blocks.append(compositionBlock)
        }

        // Block 4b: 13-Week Activity Heatmap shown exclusively in multi-week/month windows (`30d` / `90d`)
        // right below Token Composition so `24h / 7d` stay focused on immediate telemetry and compact in payload size.
        if capabilities.supportsHeatmap,
           (summary.window == .days30 || summary.window == .days90),
           let heatmapBlock = buildActivityHeatmapBlock(
               days: heatmapDays,
               focusedSource: summary.sourceFilter,
               locale: locale
           ) {
            blocks.append(heatmapBlock)
        }

        // Block 5: Compact Model Breakdown (Top 6 collapsible, semantic IDs, wash bars on v2.8)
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
                var item: [String: Any] = [
                    "id": "model::\(row.model)",
                    "title": row.model,
                    "subtitle": subtitle,
                    "secondaryValue": formatShare(row.tokens.total, of: total),
                    "value": formatCompactTokens(row.tokens.total),
                    "badgeTone": rankTone(idx),
                    "progress": relativeProgress(row.tokens.total, maxTotal: maxModelTotal),
                ]
                if capabilities.supportsChartStyles {
                    item["visual"] = ["form": "wash"]
                }
                return item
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

        // Block 6: Tool / Project Distribution (same stable block ID, wash bars on v2.8)
        if distributionMode == .projects && !summary.projects.isEmpty {
            var projectRows = buildProjectSummaryRows(
                projects: summary.projects,
                grandTotal: total,
                locale: locale,
                supportsWash: capabilities.supportsChartStyles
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
                locale: locale,
                supportsWash: capabilities.supportsChartStyles,
                expanded: toolsExpanded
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

    private static func buildTokenCompositionBlock(
        summary: UsageDashboardSummary,
        locale: String,
        supportsFiveColumns: Bool
    ) -> [String: Any]? {
        let tokens = summary.totalTokens
        let inputTotal = max(0, tokens.input)
        let outputTotal = max(0, tokens.output)
        let grandTotal = inputTotal &+ outputTotal
        guard grandTotal > 0 else { return nil }

        // Closed mathematical decomposition (input = cacheRead + cacheWrite + freshInput; output = standardOutput + reasoning).
        let cacheRead = max(0, min(tokens.cacheRead, inputTotal))
        let cacheWrite = max(0, min(tokens.cacheWrite, max(0, inputTotal - cacheRead)))
        let freshInput = max(0, inputTotal - cacheRead - cacheWrite)
        let reasoning = max(0, min(tokens.reasoning ?? 0, outputTotal))
        let standardOutput = max(0, outputTotal - reasoning)

        // Host v2.8.1+ renders 5 columns cleanly in a single row on wide windows (>= 720pt).
        // Only merge output + reasoning on v2.8.0 (4-column grid) to avoid a 4+1 orphan tile.
        let combineOutputForRowBalance = !supportsFiveColumns
            && (cacheRead > 0 && freshInput > 0 && cacheWrite > 0 && standardOutput > 0 && reasoning > 0)

        let rawSlices: [(id: String, label: String, count: Int64, series: String, extraDetail: String?)]
        if combineOutputForRowBalance {
            rawSlices = [
                ("cache-read", t("缓存读取", "Cache Read", locale: locale), cacheRead, "series1", nil),
                ("uncached-input", t("新增输入", "Fresh Input", locale: locale), freshInput, "series2", nil),
                ("cache-write", t("缓存写入", "Cache Write", locale: locale), cacheWrite, "series3", nil),
                (
                    "output",
                    t("总输出", "Output", locale: locale),
                    outputTotal,
                    "series4",
                    t("含推理 \(formatCompactTokens(reasoning))", "Incl. reasoning \(formatCompactTokens(reasoning))", locale: locale)
                ),
            ]
        } else {
            rawSlices = [
                ("cache-read", t("缓存读取", "Cache Read", locale: locale), cacheRead, "series1", nil),
                ("uncached-input", t("新增输入", "Fresh Input", locale: locale), freshInput, "series2", nil),
                ("cache-write", t("缓存写入", "Cache Write", locale: locale), cacheWrite, "series3", nil),
                ("standard-output", t("常规输出", "Output", locale: locale), standardOutput, "series4", nil),
                ("reasoning", t("推理思考", "Reasoning", locale: locale), reasoning, "series5", nil),
            ]
        }

        let segments: [[String: Any]] = rawSlices.compactMap { slice in
            guard slice.count > 0 else { return nil }
            let heroCompact = formatCompactTokens(slice.count)
            let share = formatShare(slice.count, of: grandTotal)
            let detail = slice.extraDetail.map { "\(heroCompact) (\(share)) · \($0)" } ?? "\(heroCompact) (\(share))"
            // Host v2.8 automatically renders each segment's percentage on the legend card, so `valueText` stays pure volume.
            return [
                "id": slice.id,
                "label": slice.label,
                "value": Double(slice.count),
                "valueText": heroCompact,
                "detail": detail,
                "series": slice.series,
            ]
        }
        guard !segments.isEmpty else { return nil }

        let baseTitle = t("Token 构成", "Token Breakdown", locale: locale)
        let title = summary.sourceFilter.map { "\(baseTitle) · \(localizedSourceTitle($0, locale: locale))" } ?? baseTitle
        var subParts: [String] = []
        if let rate = tokens.cacheHitRate {
            subParts.append(t("缓存读占输入 \(formatPercent(rate))", "Cache read \(formatPercent(rate)) of input", locale: locale))
        }
        if outputTotal > 0 && inputTotal > 0 {
            let ratio = Double(inputTotal) / Double(outputTotal)
            let ratioStr = ratio >= 10 ? "\(Int(ratio.rounded())):1" : String(format: "%.1f:1", ratio)
            subParts.append(t("输入/输出 \(ratioStr)", "In/Out \(ratioStr)", locale: locale))
        }
        if combineOutputForRowBalance {
            subParts.append(t("含推理 \(formatCompactTokens(reasoning))", "Reasoning \(formatCompactTokens(reasoning))", locale: locale))
        }

        var block: [String: Any] = [
            "type": "composition",
            "id": "page-token-composition-\(summary.window.rawValue)",
            "title": title,
            "totalText": formatCompactTokens(grandTotal),
            "segments": segments,
        ]
        if !subParts.isEmpty {
            block["subtitle"] = subParts.joined(separator: " · ")
        }
        return block
    }

    private static func buildActivityHeatmapBlock(
        days: [UsageHeatmapDay],
        focusedSource: UsageSource?,
        locale: String
    ) -> [String: Any]? {
        guard !days.isEmpty else { return nil }
        let activeDays = days.filter { $0.totalTokens > 0 }.count
        guard activeDays > 0 else { return nil }

        let total91d = days.reduce(Int64(0)) { $0 &+ $1.totalTokens }
        let peakDay = days.max { $0.totalTokens < $1.totalTokens }
        let weeks = max(1, (days.count + 6) / 7)
        let baseTitle = t("近 \(weeks) 周用量节律", "\(weeks)-Week Activity Rhythm", locale: locale)
        let title = focusedSource.map { "\(baseTitle) · \(localizedSourceTitle($0, locale: locale))" } ?? baseTitle
        let summaryText = t(
            "活跃 \(activeDays)/\(days.count) 天 · 合计 \(formatCompactTokens(total91d))",
            "\(activeDays)/\(days.count) active days · \(formatCompactTokens(total91d)) total",
            locale: locale
        )

        // Avoid repeating `summaryText` (already rendered in bottom-left legend); surface peak & active-day average in subtitle.
        var subtitleParts: [String] = []
        if let peakDay, peakDay.totalTokens > 0 {
            subtitleParts.append(t(
                "单日峰值 \(peakDay.label) · \(formatCompactTokens(peakDay.totalTokens))",
                "Peak \(peakDay.label) · \(formatCompactTokens(peakDay.totalTokens))",
                locale: locale
            ))
        }
        let avgActiveDay = total91d / Int64(max(1, activeDays))
        if avgActiveDay > 0 {
            subtitleParts.append(t(
                "活跃日均 \(formatCompactTokens(avgActiveDay))",
                "Active avg \(formatCompactTokens(avgActiveDay))/d",
                locale: locale
            ))
        }

        let cells: [[String: Any]] = days.map { day in
            let valueText: String
            if day.totalTokens > 0 {
                let reqPart = t(
                    "\(formatInteger(day.requests)) 请求",
                    pluralInt64(day.requests, singular: "req", plural: "reqs"),
                    locale: locale
                )
                valueText = "\(formatCompactTokens(day.totalTokens)) · \(reqPart)"
            } else {
                valueText = t("无记录", "No logs", locale: locale)
            }
            return [
                "id": "hm-\(day.dateKey)",
                "date": day.dateKey,
                "label": day.label,
                "value": Double(day.totalTokens),
                "valueText": valueText,
                "level": day.level,
            ]
        }

        return [
            "type": "heatmap",
            "id": "page-activity-heatmap",
            "title": title,
            "subtitle": subtitleParts.joined(separator: " · "),
            "summary": summaryText,
            "columns": weeks,
            "rows": 7,
            "cells": cells,
            "visual": ["interactiveProbe": true],
        ]
    }

    private static func buildMainTotalCard(
        summary: UsageDashboardSummary,
        scanState: UsageScanVisualState,
        locale: String,
        capabilities: UsageHostCapabilities
    ) -> [String: Any] {
        let segmentsSpec: Any = capabilities.supportsChartStyles ? "auto" : 16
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
                "visual": ["form": "segments", "segments": segmentsSpec],
                "detail": t("增量解析 \(srcText)\(countPart)", "Parsing \(srcText)\(countPart)", locale: locale),
                "tone": "accent",
            ]

        case let .completed(addedTokens, totalSources):
            let totalPair = formatCompactTokensWithUnit(summary.totalTokens.total)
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
                "visual": ["form": "segments", "segments": segmentsSpec],
                "detail": t("已核验 \(totalSources) 个来源 · 只读元数据", "\(totalSources) sources verified · metadata only", locale: locale),
                "tone": "success",
            ]
            if let unit = totalPair.unit {
                card["unit"] = unit
            }
            return card

        case .idle:
            let totalPair = formatCompactTokensWithUnit(summary.totalTokens.total)
            let reqPart = t(
                "\(formatInteger(summary.totalRequests)) 请求",
                pluralInt64(summary.totalRequests, singular: "req", plural: "reqs"),
                locale: locale
            )
            let badge: String
            let badgeShowsRequests: Bool
            if summary.sourceFilter != nil, summary.allToolsGrandTotal > 0 {
                badge = formatShare(summary.totalTokens.total, of: summary.allToolsGrandTotal)
                badgeShowsRequests = false
            } else if let delta = formatPeriodDelta(current: summary.totalTokens.total, previous: summary.previousPeriodTotalTokens) {
                badge = delta
                badgeShowsRequests = false
            } else {
                badge = reqPart
                badgeShowsRequests = true
            }
            let detail: String
            if summary.sourceFilter != nil, summary.allToolsGrandTotal > 0 {
                // Share is already shown in `badge`; avoid repeating it in `detail` (v2.8.1 anti-duplication).
                detail = t(
                    "\(reqPart) · 输入 \(formatCompactTokens(summary.totalTokens.input)) · 输出 \(formatCompactTokens(summary.totalTokens.output))",
                    "\(reqPart) · In \(formatCompactTokens(summary.totalTokens.input)) · Out \(formatCompactTokens(summary.totalTokens.output))",
                    locale: locale
                )
            } else if badgeShowsRequests {
                // Avoid repeating `reqPart` already shown in `badge` (§4.2 anti-duplication rule).
                let avgPerReq = summary.totalRequests > 0 ? summary.totalTokens.total / summary.totalRequests : 0
                if avgPerReq > 0 {
                    detail = t(
                        "输入 \(formatCompactTokens(summary.totalTokens.input)) · 输出 \(formatCompactTokens(summary.totalTokens.output)) · 均 \(formatCompactTokens(avgPerReq))/次",
                        "In \(formatCompactTokens(summary.totalTokens.input)) · Out \(formatCompactTokens(summary.totalTokens.output)) · Avg \(formatCompactTokens(avgPerReq))/req",
                        locale: locale
                    )
                } else {
                    detail = t(
                        "输入 \(formatCompactTokens(summary.totalTokens.input)) · 输出 \(formatCompactTokens(summary.totalTokens.output))",
                        "In \(formatCompactTokens(summary.totalTokens.input)) · Out \(formatCompactTokens(summary.totalTokens.output))",
                        locale: locale
                    )
                }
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
