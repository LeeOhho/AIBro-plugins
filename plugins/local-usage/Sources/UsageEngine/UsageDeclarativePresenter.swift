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

public enum LocalUsagePageMode: String, Sendable {
    case overview
    case sources
}

public struct LocalUsageBanner: Equatable, Sendable {
    public var title: String
    public var message: String
    public var tone: String // neutral | accent | success | warning | critical

    public init(title: String, message: String, tone: String = "neutral") {
        self.title = title
        self.message = message
        self.tone = tone
    }
}

/// Builds Host-First native declarative documents (`PluginPageDocument`, `PluginPopoverDocument`, `PluginMenuBarPayload`)
/// for `com.aibro.plugin.local-usage` (AI用量 v1.1.3+):
/// - Defaults to rolling 24-hour window instead of calendar "today".
/// - Main page adopts Magpie-inspired crisp model breakdown (swatch, proportional bar, requests, speed, timed samples, TTFT, share — zero cost estimation).
/// - Menu bar popover follows Tool-icon header -> indented nested Models hierarchy for instant 380pt scanability.
public enum UsageDeclarativePresenter {
    public static let pluginID = "com.aibro.plugin.local-usage"
    public static let pluginVersion = "1.1.3"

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

    /// Strict 2-accent semantic role discipline (`accent` + `success`) + structural `neutral` gray.
    private static func rankTone(_ index: Int) -> String {
        switch index {
        case 0: return "accent"
        case 1: return "success"
        default: return "neutral"
        }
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

    private static func menuBarWindowToken(_ window: UsageDashboardWindow) -> String {
        switch window {
        case .hours24: return "24h"
        case .days7: return "7d"
        case .days30: return "30d"
        }
    }

    private static func windowShortLabel(_ window: UsageDashboardWindow, locale: String) -> String {
        switch window {
        case .hours24: return t("24小时", "24h", locale: locale)
        case .days7: return t("7天", "7d", locale: locale)
        case .days30: return t("30天", "30d", locale: locale)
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

    /// Magpie-style factual model telemetry subtitle (requests · speed · timed · TTFT · share, ZERO cost estimation).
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
            parts.append(compact
                ? t("\(reqStr) 请求", "\(reqStr) reqs", locale: locale)
                : t("\(reqStr) 个请求", "\(reqStr) reqs", locale: locale))
        }
        if let speed, let tps = speed.tokensPerSecond {
            let rounded = max(1, Int(tps.rounded()))
            parts.append(compact
                ? "\(rounded) tok/s"
                : t("\(rounded) token/秒", "\(rounded) tok/s", locale: locale))
            if !compact, speed.samples > 0 {
                parts.append(t("\(formatInteger(speed.samples)) 次计时", "\(formatInteger(speed.samples)) timed", locale: locale))
            }
            if let ttft = speed.averageTTFTSeconds, ttft > 0 {
                let sec = String(format: "%.1f", ttft)
                parts.append(compact
                    ? t("首字 \(sec)s", "TTFT \(sec)s", locale: locale)
                    : t("首字 \(sec) 秒", "TTFT \(sec)s", locale: locale))
            }
        } else if let rate = tokens.cacheHitRate {
            let pct = String(format: "%.1f%%", min(1, max(0, rate)) * 100.0)
            parts.append(compact
                ? t("缓存 \(pct)", "Cache \(pct)", locale: locale)
                : t("缓存命中 \(pct)", "Cache \(pct)", locale: locale))
        }
        if !compact {
            parts.append(formatShare(tokens.total, of: grandTotal))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Grouped Tool -> Nested Model Rows (Image 3 Hierarchy)

    private static func buildGroupedToolModelRows(
        tools: [UsageToolGroupRow],
        grandTotal: Int64,
        locale: String,
        maxTools: Int,
        maxModelsPerTool: Int,
        compact: Bool
    ) -> [[String: Any]] {
        let visibleTools = Array(tools.prefix(maxTools))
        let maxModelTotal = visibleTools.flatMap(\.models).map(\.tokens.total).max() ?? 1
        var rows: [[String: Any]] = []

        for (toolIndex, tool) in visibleTools.enumerated() {
            let tone = rankTone(toolIndex)
            let toolTitle = tool.source.title.uppercased()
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
                    "title": "    • \(modelRow.model)",
                    "value": formatCompactTokens(modelRow.tokens.total),
                    "badgeTone": tone,
                    "progress": relativeProgress(modelRow.tokens.total, maxTotal: maxModelTotal),
                ]
                if !telemetry.isEmpty {
                    item["subtitle"] = "      \(telemetry)"
                }
                rows.append(item)
            }

            let hiddenCount = tool.models.count - visibleModels.count
            if hiddenCount > 0 {
                rows.append([
                    "id": "tool-\(tool.source.rawValue)-more",
                    "title": t("    • 其余 \(hiddenCount) 个模型", "    • \(hiddenCount) more models", locale: locale),
                    "badgeTone": "neutral",
                ])
            }
        }

        if compact, tools.count > visibleTools.count {
            let hiddenTools = tools.count - visibleTools.count
            rows.append([
                "id": "tools-overflow",
                "title": t("其余 \(hiddenTools) 个工具（主窗口查看全部）", "\(hiddenTools) more tools (open main window)", locale: locale),
                "badgeTone": "neutral",
            ])
        }

        return rows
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

    private static func addRootAction(locale: String) -> [String: Any] {
        let choices: [[String: String]] = UsageSource.allCases.map { src in
            ["value": src.rawValue, "label": src.title]
        }
        return [
            "id": "root.add",
            "title": t("添加目录", "Add Folder", locale: locale),
            "systemImage": "folder.badge.plus",
            "style": "secondary",
            "form": [
                "title": t("添加自定义记录目录", "Add Custom Usage Folder", locale: locale),
                "subtitle": t("仅只读扫描所选工具的本机用量元数据，不读取对话正文。", "Read-only scan of local usage metadata; prompts are never read.", locale: locale),
                "submitTitle": t("添加", "Add", locale: locale),
                "fields": [
                    [
                        "key": "source",
                        "label": t("目标工具", "Tool", locale: locale),
                        "kind": "choice",
                        "defaultValue": UsageSource.codex.rawValue,
                        "required": true,
                        "choices": choices,
                    ],
                    [
                        "key": "path",
                        "label": t("目录路径", "Folder Path", locale: locale),
                        "kind": "text",
                        "placeholder": "~/.factory/sessions",
                        "required": true,
                    ],
                ],
            ],
        ]
    }

    // MARK: - Menu Bar Payload (`menubar.render` & `host.menubar.push`)

    public static func menuBarPayload(
        summary: UsageDashboardSummary,
        options: LocalUsageOptions,
        locale: String = "zh-Hans"
    ) -> [String: Any] {
        let name = t("AI用量", "AI Usage", locale: locale)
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

        var tipLines = ["\(name)（\(windowLongLabel(summary.window, locale: locale))）：\(formatCompactTokens(total, hero: true)) Token"]
        for tool in summary.tools.prefix(4) {
            let modelsText = tool.models.prefix(2).map { "\($0.model) \(formatCompactTokens($0.tokens.total))" }.joined(separator: " / ")
            tipLines.append("\(tool.source.title): \(formatCompactTokens(tool.tokens.total))" + (modelsText.isEmpty ? "" : " (\(modelsText))"))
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
        isRefreshing: Bool = false
    ) -> [String: Any] {
        let name = t("AI用量", "AI Usage", locale: locale)
        let total = summary.totalTokens.total
        var blocks: [[String: Any]] = []

        // 1. Compact rolling window switcher (24h default | 7d | 30d | Refresh)
        blocks.append(periodActionsBlock(activeWindow: summary.window, locale: locale, includeRefresh: true))

        // 2. 2-Column Bento Summary Cards (Total + 24h Sparkline | Cache Hit + Active Tools)
        let winLabel = windowShortLabel(summary.window, locale: locale)
        let reqBadge = t("\(formatInteger(summary.totalRequests)) 请求", "\(formatInteger(summary.totalRequests)) reqs", locale: locale)
        var card1: [String: Any] = [
            "id": "pop-total",
            "symbol": "chart.bar.fill",
            "label": winLabel,
            "value": total > 0 ? formatCompactTokens(total, hero: true) : "—",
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

        let scopeBadge = t("\(summary.tools.count) 工具", "\(summary.tools.count) tools", locale: locale)
        let cacheDetail: String
        if let speed = summary.overallSpeed, let tps = speed.tokensPerSecond {
            cacheDetail = t(
                "缓存读 \(formatCompactTokens(summary.totalTokens.cacheRead)) · 均速 \(Int(tps.rounded())) tok/s",
                "Read \(formatCompactTokens(summary.totalTokens.cacheRead)) · \(Int(tps.rounded())) tok/s",
                locale: locale
            )
        } else {
            cacheDetail = t(
                "缓存读 \(formatCompactTokens(summary.totalTokens.cacheRead)) · 写 \(formatCompactTokens(summary.totalTokens.cacheWrite))",
                "Read \(formatCompactTokens(summary.totalTokens.cacheRead)) · Write \(formatCompactTokens(summary.totalTokens.cacheWrite))",
                locale: locale
            )
        }
        var card2: [String: Any] = [
            "id": "pop-cache",
            "symbol": "bolt.horizontal.circle",
            "label": t("缓存命中", "Cache Hit", locale: locale),
            "value": formatPercent(summary.totalTokens.cacheHitRate),
            "badge": scopeBadge,
            "badgeTone": "neutral",
            "detail": cacheDetail,
            "tone": "success",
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

        // 3. Image-3 Grouped Tool -> Nested Model List
        if summary.tools.isEmpty {
            blocks.append([
                "type": "empty",
                "id": "pop-empty",
                "systemImage": "chart.bar",
                "title": t("\(windowLongLabel(summary.window, locale: locale))暂无记录", "No usage in \(windowLongLabel(summary.window, locale: locale))", locale: locale),
                "message": t("可切换 7天 / 30天 或刷新本机日志。", "Switch to 7d / 30d or refresh local logs.", locale: locale),
                "action": [
                    "id": "refresh",
                    "title": t("刷新", "Refresh", locale: locale),
                    "systemImage": "arrow.clockwise",
                    "style": "secondary",
                ],
            ])
        } else {
            let groupedRows = buildGroupedToolModelRows(
                tools: summary.tools,
                grandTotal: total,
                locale: locale,
                maxTools: 6,
                maxModelsPerTool: 4,
                compact: true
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
                    "正在增量同步 \(summary.pendingSources.count) 个来源的记录。",
                    "Incrementally syncing \(summary.pendingSources.count) sources.",
                    locale: locale
                ),
                "tone": "neutral",
            ])
        }

        let badgeText = total > 0 ? "\(windowShortLabel(summary.window, locale: locale)) \(formatCompactTokens(total))" : windowShortLabel(summary.window, locale: locale)
        return [
            "title": name,
            "badge": badgeText,
            "badgeTone": "accent",
            "blocks": blocks,
        ]
    }

    // MARK: - Main Page Document (`page.render`, Magpie-Inspired Quality)

    public static func pageDocument(
        summary: UsageDashboardSummary,
        mode: LocalUsagePageMode = .overview,
        locale: String = "zh-Hans",
        supportsBarsBlock: Bool = true,
        isRefreshing: Bool = false,
        banner: LocalUsageBanner? = nil
    ) -> [String: Any] {
        let name = t("AI用量", "AI Usage", locale: locale)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        let subtitle: String
        if isRefreshing {
            subtitle = t("正在增量采集本机 AI 工具日志…", "Incrementally scanning local AI tool logs…", locale: locale)
        } else if mode == .sources {
            let enabledCount = summary.sources.filter(\.enabled).count
            subtitle = t(
                "已启用 \(enabledCount)/\(summary.sources.count) 个本机来源 · 只读元数据，不读正文、不上传",
                "\(enabledCount)/\(summary.sources.count) local sources enabled · Metadata only, never uploads",
                locale: locale
            )
        } else {
            var parts = [
                windowLongLabel(summary.window, locale: locale),
                t("\(summary.tools.count) 个工具", "\(summary.tools.count) tools", locale: locale),
                t("\(summary.models.count) 个模型", "\(summary.models.count) models", locale: locale),
            ]
            if let checked = summary.lastCheckedAt {
                parts.append(t("更新于 \(formatClockTime(checked))", "Updated \(formatClockTime(checked))", locale: locale))
            }
            subtitle = parts.joined(separator: " · ")
        }

        var headerActions: [[String: Any]] = []
        if mode == .sources {
            headerActions.append([
                "id": "view.overview",
                "title": t("返回用量", "Back", locale: locale),
                "style": "secondary",
            ])
            headerActions.append(addRootAction(locale: locale))
            headerActions.append([
                "id": "reindex",
                "title": t("重新索引", "Reindex", locale: locale),
                "style": "secondary",
            ])
        } else {
            headerActions.append([
                "id": "view.sources",
                "title": t("采集来源", "Sources", locale: locale),
                "style": "secondary",
            ])
            headerActions.append(addRootAction(locale: locale))
        }

        var blocks: [[String: Any]] = []
        if let banner {
            blocks.append([
                "type": "callout",
                "id": "usage-banner",
                "title": banner.title,
                "message": banner.message,
                "tone": banner.tone,
                "action": [
                    "id": "banner.dismiss",
                    "title": t("知道了", "Dismiss", locale: locale),
                    "style": "quiet",
                ],
            ])
        }

        if mode == .sources {
            blocks.append(contentsOf: buildSourcesModeBlocks(summary: summary, locale: locale))
        } else {
            blocks.append(contentsOf: buildOverviewBlocks(summary: summary, locale: locale, supportsBarsBlock: supportsBarsBlock))
        }

        return [
            "title": name,
            "subtitle": subtitle,
            "headerActions": headerActions,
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
            let names = summary.pendingSources.prefix(4).map(\.source.title).joined(separator: "、")
            blocks.append([
                "type": "callout",
                "id": "page-pending",
                "title": t("正在补齐历史记录", "Syncing Historical Logs", locale: locale),
                "message": t("\(names) 正在后台增量同步，数值将自动刷新。", "Syncing \(names) in background; totals update automatically.", locale: locale),
                "tone": "neutral",
                "action": [
                    "id": "view.sources",
                    "title": t("查看来源", "View Sources", locale: locale),
                    "style": "quiet",
                ],
            ])
        } else if !summary.incompleteSources.isEmpty {
            let names = summary.incompleteSources.prefix(4).map(\.source.title).joined(separator: "、")
            blocks.append([
                "type": "callout",
                "id": "page-incomplete",
                "title": t("部分来源读取受限", "Partial Collection", locale: locale),
                "message": t("\(names) 存在格式不支持或缺少依赖（如 DSH 需本机 zstd）。", "\(names) had unsupported entries or missing dependencies.", locale: locale),
                "tone": "warning",
                "action": [
                    "id": "view.sources",
                    "title": t("查看来源", "Sources", locale: locale),
                    "style": "quiet",
                ],
            ])
        }

        // 1. Period Switcher (Rolling 24h default | 7d | 30d)
        blocks.append(periodActionsBlock(activeWindow: summary.window, locale: locale, includeRefresh: false))

        // 2. 3-Column Bento Summary Cards
        let winLabel = t("\(windowShortLabel(summary.window, locale: locale))总量", "\(windowShortLabel(summary.window, locale: locale)) Total", locale: locale)
        var totalCard: [String: Any] = [
            "id": "card-total",
            "symbol": "chart.bar.fill",
            "label": winLabel,
            "value": total > 0 ? formatCompactTokens(total, hero: true) : "—",
            "badge": t("\(formatInteger(summary.totalRequests)) 次请求", "\(formatInteger(summary.totalRequests)) reqs", locale: locale),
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
            "symbol": "bolt.horizontal.circle",
            "label": t("缓存命中率", "Cache Hit Rate", locale: locale),
            "value": formatPercent(summary.totalTokens.cacheHitRate),
            "badge": t("读 \(formatCompactTokens(summary.totalTokens.cacheRead))", "Read \(formatCompactTokens(summary.totalTokens.cacheRead))", locale: locale),
            "badgeTone": "neutral",
            "detail": t(
                "缓存写 \(formatCompactTokens(summary.totalTokens.cacheWrite)) · 新增输入 \(formatCompactTokens(summary.totalTokens.uncachedInput))",
                "Write \(formatCompactTokens(summary.totalTokens.cacheWrite)) · Uncached \(formatCompactTokens(summary.totalTokens.uncachedInput))",
                locale: locale
            ),
            "tone": "success",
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
                dParts.append(t("平均首字 \(String(format: "%.1f", ttft)) 秒", "Avg TTFT \(String(format: "%.1f", ttft))s", locale: locale))
            }
            if let reasoning = summary.totalTokens.reasoning, reasoning > 0 {
                dParts.append(t("推理 \(formatCompactTokens(reasoning))", "Reasoning \(formatCompactTokens(reasoning))", locale: locale))
            }
            speedDetail = dParts.isEmpty ? t("加权输出解码吞吐", "Token-weighted decode speed", locale: locale) : dParts.joined(separator: " · ")
        } else if let reasoning = summary.totalTokens.reasoning, reasoning > 0 {
            speedValue = formatCompactTokens(reasoning)
            speedBadge = t("推理输出", "Reasoning", locale: locale)
            speedDetail = t("占总输出 \(formatShare(reasoning, of: summary.totalTokens.output))", "\(formatShare(reasoning, of: summary.totalTokens.output)) of output", locale: locale)
        } else {
            speedValue = "—"
            speedBadge = t("无计时样本", "No timing", locale: locale)
            speedDetail = t("仅记录日志自带耗时与首字延迟", "Measured only when logged natively", locale: locale)
        }
        let speedCard: [String: Any] = [
            "id": "card-speed",
            "symbol": "gauge.with.dots.needle.67percent",
            "label": (summary.overallSpeed?.tokensPerSecond != nil)
                ? t("实测解码速度", "Decode Speed", locale: locale)
                : t("推理与速度", "Reasoning & Speed", locale: locale),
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

        if total == 0 {
            blocks.append([
                "type": "empty",
                "id": "page-empty",
                "systemImage": "chart.bar",
                "title": t("\(windowLongLabel(summary.window, locale: locale))暂无用量记录", "No Usage in \(windowLongLabel(summary.window, locale: locale))", locale: locale),
                "message": t("可切换到 7 天 / 30 天，或在「采集来源」确认工具目录。", "Switch to 7d / 30d or inspect configured tools in Sources.", locale: locale),
                "action": [
                    "id": "view.sources",
                    "title": t("管理采集来源", "Manage Sources", locale: locale),
                    "style": "secondary",
                ],
            ])
            return blocks
        }

        // 3. Trend Bars (24 hourly bars for 24h | 7/30 daily bars)
        if supportsBarsBlock, let peak = summary.trendBuckets.max(by: { $0.totalTokens < $1.totalTokens }), peak.totalTokens > 0 {
            let maxBucket = peak.totalTokens
            let barItems: [[String: Any]] = summary.trendBuckets.enumerated().map { idx, bucket in
                let fraction = bucket.totalTokens > 0 ? max(0.04, Double(bucket.totalTokens) / Double(maxBucket)) : 0
                let isPeak = bucket.totalTokens == maxBucket
                let tip = bucket.totalTokens > 0
                    ? "\(bucket.tooltipPrefix) · \(formatCompactTokens(bucket.totalTokens, hero: true)) (\(formatInteger(bucket.requests)) \(t("请求", "reqs", locale: locale)))"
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

        // 4. Magpie-Style Model Breakdown (Image 1!)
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
                "symbol": "app.fill",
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

        // 5. Grouped Tools -> Nested Models Breakdown (Image 3!)
        let groupedRows = buildGroupedToolModelRows(
            tools: summary.tools,
            grandTotal: total,
            locale: locale,
            maxTools: 20,
            maxModelsPerTool: 8,
            compact: false
        )
        blocks.append([
            "type": "list",
            "id": "page-tools-hierarchy",
            "title": t("来源与模型", "Tools & Models", locale: locale),
            "layout": "compact",
            "rows": groupedRows,
        ])

        return blocks
    }

    private static func buildSourcesModeBlocks(
        summary: UsageDashboardSummary,
        locale: String
    ) -> [[String: Any]] {
        var blocks: [[String: Any]] = []
        let activeTotalsBySource = Dictionary(uniqueKeysWithValues: summary.tools.map { ($0.source, $0.tokens.total) })

        // Partition into detected/active sources first, then undetected sources
        let sortedSources = summary.sources.sorted { lhs, rhs in
            let lActive = activeTotalsBySource[lhs.source] ?? 0
            let rActive = activeTotalsBySource[rhs.source] ?? 0
            if lActive != rActive { return lActive > rActive }
            let lFound = !(lhs.message.contains("未找到数据目录"))
            let rFound = !(rhs.message.contains("未找到数据目录"))
            if lFound != rFound { return lFound }
            return lhs.source.title < rhs.source.title
        }

        let detected = sortedSources.filter { (activeTotalsBySource[$0.source] ?? 0) > 0 || !$0.message.contains("未找到数据目录") }
        let others = sortedSources.filter { (activeTotalsBySource[$0.source] ?? 0) == 0 && $0.message.contains("未找到数据目录") }

        func makeSourceRow(_ status: UsageSourceStatus) -> [String: Any] {
            let activeTokens = activeTotalsBySource[status.source] ?? 0
            let valueText = activeTokens > 0 ? formatCompactTokens(activeTokens) : (status.enabled ? t("已开启", "On", locale: locale) : t("已关闭", "Off", locale: locale))
            let tone: String
            if !status.enabled { tone = "neutral" }
            else if status.incomplete == true { tone = "warning" }
            else if activeTokens > 0 { tone = "success" }
            else { tone = "neutral" }
            return [
                "id": "src-\(status.source.rawValue)",
                "title": status.source.title,
                "subtitle": status.message,
                "symbol": toolSymbol(for: status.source),
                "value": valueText,
                "badgeTone": tone,
                "action": [
                    "id": "source.toggle",
                    "title": status.enabled ? t("停用", "Disable", locale: locale) : t("启用", "Enable", locale: locale),
                    "style": "quiet",
                    "payload": [
                        "source": status.source.rawValue,
                        "enabled": !status.enabled,
                    ],
                ],
            ]
        }

        if !detected.isEmpty {
            blocks.append([
                "type": "list",
                "id": "sources-detected",
                "title": t("已检测到的本机工具", "Detected Local Tools", locale: locale),
                "layout": "compact",
                "rows": detected.map(makeSourceRow),
            ])
        }

        if !summary.roots.isEmpty {
            let rootRows: [[String: Any]] = summary.roots.map { root in
                [
                    "id": "root-\(root.id.uuidString)",
                    "title": "\(root.source.title) · \(root.name)",
                    "subtitle": t("用户添加的只读目录", "User-added read-only folder", locale: locale),
                    "symbol": "folder",
                    "badgeTone": "accent",
                    "action": [
                        "id": "root.remove",
                        "title": t("移除", "Remove", locale: locale),
                        "style": "destructive",
                        "payload": ["id": root.id.uuidString],
                    ],
                ]
            }
            blocks.append([
                "type": "list",
                "id": "sources-custom-roots",
                "title": t("自定义目录", "Custom Folders", locale: locale),
                "layout": "compact",
                "rows": rootRows,
            ])
        }

        if !others.isEmpty {
            blocks.append([
                "type": "list",
                "id": "sources-other",
                "title": t("其他支持的工具（共 \(summary.sources.count) 项）", "Other Supported Tools (\(summary.sources.count) total)", locale: locale),
                "layout": "compact",
                "rows": others.map(makeSourceRow),
            ])
        }

        return blocks
    }
}
