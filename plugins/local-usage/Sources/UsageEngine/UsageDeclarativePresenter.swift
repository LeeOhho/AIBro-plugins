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

/// Builds Host-First native declarative documents (`PluginPageDocument`, `PluginPopoverDocument`, `PluginMenuBarPayload`)
/// for `com.aibro.plugin.local-usage` (AI用量 v1.1.3+):
/// - Defaults to rolling 24-hour window instead of calendar "today".
/// - Main page adopts Magpie-inspired crisp model breakdown (swatch, proportional bar, requests, speed, timed samples, TTFT, share — zero cost estimation).
/// - Menu bar popover follows Tool-icon header -> indented nested Models hierarchy for instant 380pt scanability.
public enum UsageDeclarativePresenter {
    public static let pluginID = "com.aibro.plugin.local-usage"
    public static let pluginVersion = "1.1.7"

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

    // MARK: - Formatting

    /// Magpie-inspired compact Token formatting: `219M`, `25M`, `6.6M`, `6.3M`, `812K`, `4.2K`, `950`.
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

    private static func relativeProgress(_ part: Int64, maxTotal: Int64) -> Double {
        guard maxTotal > 0, part > 0 else { return 0 }
        return min(1.0, max(0.02, Double(part) / Double(maxTotal)))
    }

    /// Single Signal Orange focal anchor on rank #1; calm monochrome neutral for remaining rows.
    private static func rankTone(_ index: Int) -> String {
        index == 0 ? "accent" : "neutral"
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
        case .cindy: return isEnglish(locale) ? "Cindy" : "Cindy"
        case .kiro: return isEnglish(locale) ? "Kiro" : "Kiro"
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

    private static func sparklineSeries(from buckets: [UsageTrendBucket]) -> [Double]? {
        guard buckets.count >= 2 else { return nil }
        let maxVal = buckets.map(\.totalTokens).max() ?? 0
        guard maxVal > 0 else { return nil }
        return buckets.map { Double($0.totalTokens) / Double(maxVal) }
    }

    /// Factual model telemetry subtitle (requests · speed · timed · TTFT · share, ZERO cost estimation).
    public static func magpieModelSubtitle(
        requests: Int64,
        tokens: UsageTokens,
        speed: UsageSpeedMetric?,
        grandTotal: Int64,
        locale: String,
        compact: Bool = false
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
        } else if let rate = tokens.cacheHitRate {
            let pct = String(format: "%.1f%%", min(1, max(0, rate)) * 100.0)
            parts.append(t("缓存 \(pct)", "Cache \(pct)", locale: locale))
        }
        if !compact {
            parts.append(formatShare(tokens.total, of: grandTotal))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Grouped Tool -> Nested Model Rows (Compact Popover Hierarchy)

    private static func buildGroupedToolModelRows(
        tools: [UsageToolGroupRow],
        grandTotal: Int64,
        locale: String,
        maxTools: Int,
        maxModelsPerTool: Int,
        compact: Bool,
        supportsRowIndent: Bool = true
    ) -> [[String: Any]] {
        let visibleTools = Array(tools.prefix(maxTools))
        let maxModelTotal = visibleTools.flatMap(\.models).map(\.tokens.total).max() ?? 1
        var rows: [[String: Any]] = []

        for (toolIndex, tool) in visibleTools.enumerated() {
            let tone = rankTone(toolIndex)
            let toolTitle = localizedSourceTitle(tool.source, locale: locale)
            let toolRow: [String: Any] = [
                "id": "tool-\(tool.source.rawValue)",
                "title": toolTitle,
                "symbol": toolSymbol(for: tool.source),
                "secondaryValue": formatShare(tool.tokens.total, of: grandTotal),
                "value": formatCompactTokens(tool.tokens.total),
                "badgeTone": tone,
            ]
            rows.append(toolRow)

            let visibleModels = Array(tool.models.prefix(maxModelsPerTool))
            for (mIdx, modelRow) in visibleModels.enumerated() {
                let telemetry = magpieModelSubtitle(
                    requests: modelRow.requests,
                    tokens: modelRow.tokens,
                    speed: modelRow.speed,
                    grandTotal: grandTotal,
                    locale: locale,
                    compact: true
                )
                var item: [String: Any] = [
                    "id": "tool-\(tool.source.rawValue)-model-\(mIdx)",
                    "title": supportsRowIndent ? modelRow.model : "↳ \(modelRow.model)",
                    "value": formatCompactTokens(modelRow.tokens.total),
                    "badgeTone": tone,
                    "progress": relativeProgress(modelRow.tokens.total, maxTotal: maxModelTotal),
                    "indentLevel": 1,
                ]
                if !telemetry.isEmpty {
                    item["subtitle"] = telemetry
                }
                rows.append(item)
            }

            let hiddenCount = tool.models.count - visibleModels.count
            if hiddenCount > 0 {
                let label = t("其余 \(hiddenCount) 个模型", "\(hiddenCount) more", locale: locale)
                rows.append([
                    "id": "tool-\(tool.source.rawValue)-more",
                    "title": supportsRowIndent ? label : "↳ \(label)",
                    "badgeTone": "neutral",
                    "indentLevel": 1,
                ])
            }
        }

        if compact, tools.count > visibleTools.count {
            let hiddenTools = tools.count - visibleTools.count
            rows.append([
                "id": "tools-overflow",
                "title": t("其余 \(hiddenTools) 个工具", "\(plural(hiddenTools, singular: "more tool", plural: "more tools"))", locale: locale),
                "badgeTone": "neutral",
            ])
        }

        return rows
    }

    private static func buildToolSummaryRows(
        tools: [UsageToolGroupRow],
        grandTotal: Int64,
        locale: String
    ) -> [[String: Any]] {
        let maxToolTotal = tools.first?.tokens.total ?? 1
        return tools.prefix(20).enumerated().map { idx, tool in
            let tone = rankTone(idx)
            var subParts: [String] = []
            let topModels = tool.models.prefix(3).map(\.model)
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
            var row: [String: Any] = [
                "id": "tool-summary-\(tool.source.rawValue)",
                "title": localizedSourceTitle(tool.source, locale: locale),
                "symbol": toolSymbol(for: tool.source),
                "secondaryValue": formatShare(tool.tokens.total, of: grandTotal),
                "value": formatCompactTokens(tool.tokens.total),
                "badgeTone": tone,
                "progress": relativeProgress(tool.tokens.total, maxTotal: maxToolTotal),
            ]
            if !subParts.isEmpty {
                row["subtitle"] = subParts.joined(separator: " · ")
            }
            return row
        }
    }

    // MARK: - Period Actions Block

    private static func periodActionsBlock(
        activeWindow: UsageDashboardWindow,
        locale: String,
        includeRefresh: Bool
    ) -> [String: Any] {
        var items: [[String: Any]] = UsageDashboardWindow.allCases.map { win in
            [
                "id": "window.\(win.rawValue)",
                "title": windowShortLabel(win, locale: locale),
                "style": win == activeWindow ? "primary" : "quiet",
            ]
        }
        if includeRefresh {
            items.append([
                "id": "refresh",
                "title": t("刷新", "Refresh", locale: locale),
                "systemImage": "arrow.clockwise",
                "style": "quiet",
            ])
        }
        return [
            "type": "actions",
            "id": "usage-window-actions",
            "items": items,
        ]
    }

    // MARK: - Menu Bar Payload (`menubar.render` & `host.menubar.push`)

    public static func menuBarPayload(
        summary: UsageDashboardSummary,
        options: LocalUsageOptions,
        locale: String = "zh-Hans"
    ) -> [String: Any] {
        let name = t("AI 用量", "AI Usage", locale: locale)
        let total = summary.totalTokens.total
        let compactTotal = total > 0 ? formatCompactTokens(total) : "0"
        let winPrefix = menuBarWindowToken(summary.window)

        let compactText: String
        let standardText: String
        let detailedText: String
        switch options.menuBarMetric {
        case "cache_hit":
            let pct = formatPercent(summary.totalTokens.cacheHitRate)
            compactText = pct
            standardText = "\(t("缓存", "Cache", locale: locale)) \(pct)"
            detailedText = "\(winPrefix) \(compactTotal) · \(t("缓存", "Cache", locale: locale)) \(pct)"
        case "top_model":
            if let top = summary.models.first {
                let topTokens = formatCompactTokens(top.tokens.total)
                compactText = topTokens
                standardText = "\(top.model) \(topTokens)"
                detailedText = "\(top.model) \(topTokens) / \(compactTotal)"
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

        let headerLine = isEnglish(locale)
            ? "\(name) (\(windowLongLabel(summary.window, locale: locale))): \(formatCompactTokens(total, hero: true)) tokens"
            : "\(name)（\(windowLongLabel(summary.window, locale: locale))）：\(formatCompactTokens(total, hero: true)) Token"
        var tipLines = [headerLine]
        for tool in summary.tools.prefix(4) {
            let toolTitle = localizedSourceTitle(tool.source, locale: locale)
            let modelsText = tool.models.prefix(2).map { "\($0.model) \(formatCompactTokens($0.tokens.total))" }.joined(separator: " / ")
            tipLines.append("\(toolTitle): \(formatCompactTokens(tool.tokens.total))" + (modelsText.isEmpty ? "" : " (\(modelsText))"))
        }

        var payload: [String: Any] = [
            "pluginID": pluginID,
            "pluginName": name,
            "symbol": "chart.bar.fill",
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

    // MARK: - Popover Document (`popover.render`, 380pt, Image 3 Tool -> Model Layout)

    public static func popoverDocument(
        summary: UsageDashboardSummary,
        locale: String = "zh-Hans",
        isRefreshing: Bool = false,
        supportsRowIndent: Bool = true
    ) -> [String: Any] {
        let name = t("AI 用量", "AI Usage", locale: locale)
        let total = summary.totalTokens.total
        var blocks: [[String: Any]] = []

        // 1. Compact rolling window switcher (24h default | 7d | 30d | Refresh)
        blocks.append(periodActionsBlock(activeWindow: summary.window, locale: locale, includeRefresh: true))

        if total == 0 || summary.tools.isEmpty {
            blocks.append([
                "type": "empty",
                "id": "pop-empty",
                "systemImage": "chart.bar",
                "title": t("\(windowLongLabel(summary.window, locale: locale))无本地记录", "No local logs in \(windowLongLabel(summary.window, locale: locale))", locale: locale),
                "message": t("可切换 7 天 / 30 天查看历史，或手动重新扫描。", "Switch to 7d / 30d or scan local logs again.", locale: locale),
                "action": [
                    "id": "refresh",
                    "title": t("刷新", "Refresh", locale: locale),
                    "systemImage": "arrow.clockwise",
                    "style": "secondary",
                ],
            ])
        } else {
            // 2. 2-Column Hairline Matrix Summary Cards (Total + Sparkline | Cache Hit + Active Tools)
            let winLabel = windowShortLabel(summary.window, locale: locale)
            let reqBadge = t(
                "\(formatInteger(summary.totalRequests)) 请求",
                pluralInt64(summary.totalRequests, singular: "req", plural: "reqs"),
                locale: locale
            )
            var card1: [String: Any] = [
                "id": "pop-total",
                "label": winLabel,
                "value": formatCompactTokens(total, hero: true),
                "badge": isRefreshing ? t("更新中", "Updating", locale: locale) : reqBadge,
                "badgeTone": isRefreshing ? "accent" : "neutral",
                "detail": t(
                    "输入 \(formatCompactTokens(summary.totalTokens.input)) · 输出 \(formatCompactTokens(summary.totalTokens.output))",
                    "In \(formatCompactTokens(summary.totalTokens.input)) · Out \(formatCompactTokens(summary.totalTokens.output))",
                    locale: locale
                ),
                "tone": "accent",
            ]
            if let spark = sparklineSeries(from: summary.trendBuckets) {
                card1["sparkline"] = spark
            }

            let scopeBadge = t(
                "\(summary.tools.count) 工具",
                plural(summary.tools.count, singular: "tool", plural: "tools"),
                locale: locale
            )
            let cacheDetail: String
            if let speed = summary.overallSpeed, let tps = speed.tokensPerSecond {
                cacheDetail = t(
                    "均速 \(Int(tps.rounded())) tok/s",
                    "\(Int(tps.rounded())) tok/s avg",
                    locale: locale
                )
            } else {
                cacheDetail = t(
                    "缓存读 \(formatCompactTokens(summary.totalTokens.cacheRead))",
                    "Read \(formatCompactTokens(summary.totalTokens.cacheRead))",
                    locale: locale
                )
            }
            var card2: [String: Any] = [
                "id": "pop-cache",
                "label": t("缓存命中", "Cache Hit", locale: locale),
                "value": formatPercent(summary.totalTokens.cacheHitRate),
                "badge": scopeBadge,
                "badgeTone": "neutral",
                "detail": cacheDetail,
                "tone": "neutral",
            ]
            if let rate = summary.totalTokens.cacheHitRate {
                card2["progress"] = min(1, max(0, rate))
            }

            blocks.append([
                "type": "metrics",
                "id": "pop-bento-summary",
                "style": "bento",
                "items": [card1, card2],
            ])

            // 3. Grouped Tool -> Nested Model List
            let groupedRows = buildGroupedToolModelRows(
                tools: summary.tools,
                grandTotal: total,
                locale: locale,
                maxTools: 6,
                maxModelsPerTool: 4,
                compact: true,
                supportsRowIndent: supportsRowIndent
            )
            blocks.append([
                "type": "list",
                "id": "pop-tool-model-hierarchy",
                "layout": "compact",
                "rows": groupedRows,
            ])
        }

        // 4. Keep compact 380pt popover quiet: show status banner only while actively backfilling history
        if !summary.pendingSources.isEmpty {
            blocks.append([
                "type": "callout",
                "id": "pop-pending",
                "title": t("正在补齐历史", "Syncing History", locale: locale),
                "message": t(
                    "正在增量同步 \(summary.pendingSources.count) 个来源。",
                    "Syncing \(plural(summary.pendingSources.count, singular: "source", plural: "sources")).",
                    locale: locale
                ),
                "tone": "neutral",
            ])
        }

        return [
            "title": name,
            "blocks": blocks,
        ]
    }

    // MARK: - Main Page Document (`page.render`)

    public static func pageDocument(
        summary: UsageDashboardSummary,
        locale: String = "zh-Hans",
        supportsBarsBlock: Bool = true,
        isRefreshing: Bool = false
    ) -> [String: Any] {
        let name = t("AI 用量", "AI Usage", locale: locale)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        let subtitle: String
        if isRefreshing {
            subtitle = t("正在扫描本机 AI 工具日志…", "Scanning local AI tool logs…", locale: locale)
        } else {
            var parts = [
                windowLongLabel(summary.window, locale: locale),
                t("\(summary.tools.count) 个工具", plural(summary.tools.count, singular: "tool", plural: "tools"), locale: locale),
                t("\(summary.models.count) 个模型", plural(summary.models.count, singular: "model", plural: "models"), locale: locale),
            ]
            if let checked = summary.lastCheckedAt {
                parts.append(t("更新于 \(formatClockTime(checked))", "Updated \(formatClockTime(checked))", locale: locale))
            }
            subtitle = parts.joined(separator: " · ")
        }

        let blocks = buildOverviewBlocks(summary: summary, locale: locale, supportsBarsBlock: supportsBarsBlock)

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
        supportsBarsBlock: Bool
    ) -> [[String: Any]] {
        var blocks: [[String: Any]] = []
        let total = summary.totalTokens.total

        if !summary.pendingSources.isEmpty {
            let sep = isEnglish(locale) ? ", " : "、"
            let names = summary.pendingSources.prefix(4).map { localizedSourceTitle($0.source, locale: locale) }.joined(separator: sep)
            blocks.append([
                "type": "callout",
                "id": "page-pending",
                "title": t("正在补齐历史", "Syncing History", locale: locale),
                "message": t("\(names) 正在后台增量同步。", "Syncing \(names) in background.", locale: locale),
                "tone": "neutral",
            ])
        }

        // 1. Period Switcher (Rolling 24h default | 7d | 30d)
        blocks.append(periodActionsBlock(activeWindow: summary.window, locale: locale, includeRefresh: false))

        if total == 0 {
            blocks.append([
                "type": "empty",
                "id": "page-empty",
                "systemImage": "chart.bar",
                "title": t("\(windowLongLabel(summary.window, locale: locale))无本地记录", "No Local Logs in \(windowLongLabel(summary.window, locale: locale))", locale: locale),
                "message": t("可切换 7 天 / 30 天查看历史，或手动重新扫描。", "Switch to 7d / 30d or scan local logs again.", locale: locale),
                "action": [
                    "id": "refresh",
                    "title": t("刷新", "Refresh", locale: locale),
                    "systemImage": "arrow.clockwise",
                    "style": "secondary",
                ],
            ])
            return blocks
        }

        // 2. 3-Column Hairline Matrix Summary Cards
        let winLabel = t("\(windowShortLabel(summary.window, locale: locale))总量", "\(windowShortLabel(summary.window, locale: locale)) Total", locale: locale)
        var totalCard: [String: Any] = [
            "id": "card-total",
            "label": winLabel,
            "value": formatCompactTokens(total, hero: true),
            "badge": t("\(formatInteger(summary.totalRequests)) 请求", pluralInt64(summary.totalRequests, singular: "req", plural: "reqs"), locale: locale),
            "badgeTone": "neutral",
            "detail": t(
                "输入 \(formatCompactTokens(summary.totalTokens.input)) · 输出 \(formatCompactTokens(summary.totalTokens.output))",
                "In \(formatCompactTokens(summary.totalTokens.input)) · Out \(formatCompactTokens(summary.totalTokens.output))",
                locale: locale
            ),
            "tone": "accent",
        ]
        if let spark = sparklineSeries(from: summary.trendBuckets) {
            totalCard["sparkline"] = spark
        }

        var cacheCard: [String: Any] = [
            "id": "card-cache",
            "label": t("缓存命中率", "Cache Hit Rate", locale: locale),
            "value": formatPercent(summary.totalTokens.cacheHitRate),
            "badge": t("读 \(formatCompactTokens(summary.totalTokens.cacheRead))", "Read \(formatCompactTokens(summary.totalTokens.cacheRead))", locale: locale),
            "badgeTone": "neutral",
            "detail": t(
                "写 \(formatCompactTokens(summary.totalTokens.cacheWrite)) · 新增 \(formatCompactTokens(summary.totalTokens.uncachedInput))",
                "Write \(formatCompactTokens(summary.totalTokens.cacheWrite)) · Uncached \(formatCompactTokens(summary.totalTokens.uncachedInput))",
                locale: locale
            ),
            "tone": "neutral",
        ]
        if let rate = summary.totalTokens.cacheHitRate {
            cacheCard["progress"] = min(1, max(0, rate))
        }

        let speedValue: String
        let speedBadge: String
        let speedDetail: String
        if let speed = summary.overallSpeed, let tps = speed.tokensPerSecond {
            speedValue = "\(Int(tps.rounded())) tok/s"
            speedBadge = t("\(formatInteger(speed.samples)) 次计时", "\(formatInteger(speed.samples)) timed", locale: locale)
            var dParts: [String] = []
            if let ttft = speed.averageTTFTSeconds, ttft > 0 {
                dParts.append(t("首字 \(String(format: "%.1f", ttft))s", "TTFT \(String(format: "%.1f", ttft))s", locale: locale))
            }
            if let reasoning = summary.totalTokens.reasoning, reasoning > 0 {
                dParts.append(t("推理 \(formatCompactTokens(reasoning))", "Reasoning \(formatCompactTokens(reasoning))", locale: locale))
            }
            speedDetail = dParts.isEmpty ? t("实测输出速率", "Measured decode speed", locale: locale) : dParts.joined(separator: " · ")
        } else if let reasoning = summary.totalTokens.reasoning, reasoning > 0 {
            speedValue = formatCompactTokens(reasoning)
            speedBadge = t("推理输出", "Reasoning", locale: locale)
            speedDetail = t("占总输出 \(formatShare(reasoning, of: summary.totalTokens.output))", "\(formatShare(reasoning, of: summary.totalTokens.output)) of output", locale: locale)
        } else {
            speedValue = "—"
            speedBadge = t("无计时样本", "No timing", locale: locale)
            speedDetail = t("暂无日志计时数据", "No timing metadata logged", locale: locale)
        }
        let speedCard: [String: Any] = [
            "id": "card-speed",
            "label": (summary.overallSpeed?.tokensPerSecond != nil)
                ? t("解码速度", "Decode Speed", locale: locale)
                : t("推理与速度", "Reasoning", locale: locale),
            "value": speedValue,
            "badge": speedBadge,
            "badgeTone": "neutral",
            "detail": speedDetail,
            "tone": "neutral",
        ]

        blocks.append([
            "type": "metrics",
            "id": "page-bento-kpis",
            "style": "bento",
            "items": [totalCard, cacheCard, speedCard],
        ])

        // 3. Trend Bars (24 hourly bars for 24h | 7/30 daily bars)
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
            let trendTitle: String
            switch summary.window {
            case .hours24: trendTitle = t("24 小时趋势", "Last 24 Hours", locale: locale)
            case .days7: trendTitle = t("近 7 天趋势", "Last 7 Days", locale: locale)
            case .days30: trendTitle = t("近 30 天趋势", "Last 30 Days", locale: locale)
            }
            let trendSubtitle = t(
                "峰值 \(peak.tooltipPrefix) · \(formatCompactTokens(peak.totalTokens, hero: true))",
                "Peak \(peak.tooltipPrefix) · \(formatCompactTokens(peak.totalTokens, hero: true))",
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

        // 4. Clean Model Breakdown (zero generic `app.fill` icon spam)
        let maxModelTotal = summary.models.first?.tokens.total ?? 1
        let modelRows: [[String: Any]] = summary.models.prefix(20).enumerated().map { idx, row in
            let subtitle = magpieModelSubtitle(
                requests: row.requests,
                tokens: row.tokens,
                speed: row.speed,
                grandTotal: total,
                locale: locale,
                compact: false
            )
            return [
                "id": "model-\(idx)-\(row.model)",
                "title": row.model,
                "subtitle": subtitle,
                "value": formatCompactTokens(row.tokens.total),
                "badgeTone": rankTone(idx),
                "progress": relativeProgress(row.tokens.total, maxTotal: maxModelTotal),
            ]
        }
        blocks.append([
            "type": "list",
            "id": "page-magpie-models",
            "title": t("模型消耗", "Models", locale: locale),
            "layout": "standard",
            "rows": modelRows,
        ])

        // 5. Tool Distribution Summary (1 crisp row per tool, zero duplicated nested model rows)
        blocks.append([
            "type": "list",
            "id": "page-tools-hierarchy",
            "title": t("工具分布", "Tools", locale: locale),
            "layout": "compact",
            "rows": buildToolSummaryRows(tools: summary.tools, grandTotal: total, locale: locale),
        ])

        return blocks
    }
}
