import Foundation

struct HostCapabilities: Equatable, Sendable {
    var instrument: Bool = false
    var visual: Bool = false
    var activityState: Bool = false
    var chartStyles: Bool = false
    var chartRawScale: Bool = false
    var composition: Bool = false

    static let none = HostCapabilities()

    static let allV28 = HostCapabilities(
        visual: true,
        activityState: true,
        chartStyles: true,
        chartRawScale: true,
        composition: true
    )

    init(
        visual: Bool = false,
        activityState: Bool = false,
        chartStyles: Bool = false,
        chartRawScale: Bool = false,
        composition: Bool = false
    ) {
        self.visual = visual
        self.activityState = activityState
        self.chartStyles = chartStyles
        self.chartRawScale = chartRawScale
        self.composition = composition
    }

    init(rawList: [String]) {
        let set = Set(rawList)
        instrument = set.contains("ui.instrument")
        self.visual = set.contains("ui.visual")
        self.activityState = set.contains("ui.activityState")
        self.chartStyles = set.contains("ui.chartStyles")
        self.chartRawScale = set.contains("ui.chartRawScale")
        self.composition = set.contains("ui.composition")
    }
}

enum TaskFilter: String, Equatable, Sendable {
    case all
    case running
    case waiting
    case attention
    case done
    case analysis

    func matches(_ phase: AITaskPhase) -> Bool {
        switch self {
        case .all, .analysis:
            return true
        case .done:
            return phase == .done
        case .running:
            return phase == .running
        case .waiting:
            return phase == .waiting
        case .attention:
            return phase == .attention || phase == .failed
        }
    }
}

struct TaskOptions: Sendable, Equatable {
    var showProject: Bool = true
    var english: Bool = false

    mutating func apply(raw: [String: Any]) {
        if let value = raw["showProject"] as? Bool {
            showProject = value
        } else if let value = raw["showProject"] as? NSNumber {
            showProject = value.boolValue
        }
        if let locale = raw["locale"] as? String {
            english = TaskPresenter.isEnglish(locale)
        }
    }
}

struct TaskRenderFingerprint: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        var id: String
        var toolName: String
        var title: String?
        var project: String?
        var phase: AITaskPhase
        var formattedElapsed: String
        var facts: TaskFacts
    }

    var english: Bool
    var showProject: Bool
    var filter: TaskFilter
    var capabilities: HostCapabilities
    var entries: [Entry]
    var concurrencySampleCount: Int
    var concurrencyPeak: Int
}

enum TaskPresenter {
    static let pluginID = "com.aibro.plugin.ai-tasks"
    static let pluginVersion = "1.3.2"

    private static let shortToolCodes: [String: String] = [
        "AntiGravity": "AG",
        "Claude Code": "CC",
        "Codex": "CDX",
        "Cursor Agent": "CUR",
        "Gemini": "GEM",
        "OpenCode": "OC",
        "WorkBuddy": "WB",
        "MiniMax": "MM",
        "Hermes": "HRM",
        "zCode": "ZC",
        "Aider": "ADR",
        "Qwen": "QWN",
        "Kimi": "KM",
        "DeepSeek": "DS",
        "Droid": "DRD",
        "Copilot": "CP",
        "Goose": "GSE",
        "Trae": "TRE",
        "Qoder": "QDR",
    ]

    static func isEnglish(_ locale: String) -> Bool {
        locale.lowercased().hasPrefix("en")
    }

    static func fingerprint(
        snapshot: AITaskSnapshot,
        options: TaskOptions,
        capabilities: HostCapabilities = .none,
        filter: TaskFilter = .all,
        concurrencyHistory: [Double] = []
    ) -> TaskRenderFingerprint {
        TaskRenderFingerprint(
            english: options.english,
            showProject: options.showProject,
            filter: filter,
            capabilities: capabilities,
            entries: snapshot.tasks.map { task in
                TaskRenderFingerprint.Entry(
                    id: task.id,
                    toolName: task.toolName,
                    title: task.title,
                    project: options.showProject ? task.project : nil,
                    phase: task.phase,
                    formattedElapsed: capabilities.instrument ? duration(task.elapsedSeconds) : TaskSession.formatElapsed(task.elapsedSeconds),
                    facts: task.facts
                )
            },
            concurrencySampleCount: concurrencyHistory.count,
            concurrencyPeak: Int(concurrencyHistory.max() ?? 0)
        )
    }

    static func menuBarPayload(snapshot: AITaskSnapshot, options: TaskOptions) -> [String: Any] {
        let english = options.english
        let name = english ? "AI Tasks" : "AI 任务"
        let active = snapshot.tasks.filter { $0.phase != .done }
        let lead = active.first
        let runningCount = active.filter { $0.phase == .running }.count
        let attentionCount = active.filter { $0.phase == .attention }.count
        let failedCount = active.filter { $0.phase == .failed }.count
        let hasRunning = runningCount > 0
        let needsDecision = attentionCount > 0
        let hasFailed = failedCount > 0
        let symbol = needsDecision ? "hand.raised" : (hasFailed ? "exclamationmark.triangle" : "timer")
        let compact: String
        let standard: String
        var detailed: String
        let tone: String
        let tooltip: String
        var gaugeFraction: Double?
        var secondaryGaugeFraction: Double?

        if active.isEmpty {
            let idle = english ? "Idle" : "空闲"
            compact = idle
            standard = idle
            detailed = idle
            tone = "neutral"
            tooltip = english ? "AI Tasks: Idle" : "AI 任务：空闲"
        } else if active.count == 1, let lead {
            let elapsed = lead.elapsedSeconds.map { TaskSession.formatElapsed($0) }
            compact = compactSingleText(task: lead, elapsed: elapsed, english: english)
            let standardBase = hasRunning ? (elapsed.map { "\(lead.toolName) \($0)" } ?? lead.toolName)
                : lead.toolName + " · " + phaseLabel(lead.phase, english:english)
            let project = options.showProject ? menuProject(lead.project) : nil
            if let project {
                standard = "\(standardBase) · \(project)"
                detailed = elapsed.map { "\(lead.toolName) · \($0) · \(project)" } ?? "\(lead.toolName) · \(project)"
            } else {
                standard = standardBase
                detailed = elapsed.map { "\(lead.toolName) · \($0)" } ?? lead.toolName
            }
            if !hasRunning { detailed += " · " + phaseLabel(lead.phase, english:english) }
            tone = menuTone(needsDecision: needsDecision, hasFailed: hasFailed, hasRunning: hasRunning)
            if let metrics = metricLine(for: lead, english: english) {
                detailed += " · \(metrics)"
            }
            tooltip = detailed
            gaugeFraction = hasRunning ? 1.0 : 0.0
            if needsDecision || hasFailed {
                secondaryGaugeFraction = 1.0
            }
        } else {
            let count = active.count
            if needsDecision {
                compact = english ? "Ask \(attentionCount)" : "待决 \(attentionCount)"
            } else if hasFailed {
                compact = english ? "Err \(failedCount)" : "出错 \(failedCount)"
            } else {
                compact = "\(count)"
            }
            if needsDecision || hasFailed {
                let count = attentionCount + failedCount
                standard = english ? "\(count) need attention" : "\(count) 个需处理"
            } else {
                standard = english ? "\(count) tasks" : "\(count) 个任务"
            }
            if let lead {
                if let elapsed = lead.elapsedSeconds.map({ TaskSession.formatElapsed($0) }) {
                    detailed = "\(standard) · \(lead.toolName) \(elapsed)"
                } else {
                    detailed = "\(standard) · \(lead.toolName)"
                }
            } else {
                detailed = standard
            }
            tone = menuTone(needsDecision: needsDecision, hasFailed: hasFailed, hasRunning: hasRunning)
            let lines = active.prefix(4).map { task -> String in
                let phase = phaseLabel(task.phase, english: english)
                let label = task.title ?? task.toolName
                var parts = [label]
                if let elapsed = task.elapsedSeconds.map({ TaskSession.formatElapsed($0) }) {
                    parts.append(elapsed)
                }
                if options.showProject, let project = menuProject(task.project) {
                    parts.append(project)
                }
                return "\(parts.joined(separator: " · ")) (\(phase))"
            }
            tooltip = lines.joined(separator: "\n")
            let alertCount = attentionCount + failedCount
            gaugeFraction = Double(runningCount) / Double(count)
            if alertCount > 0 {
                secondaryGaugeFraction = min(1.0, Double(alertCount) / Double(count))
            }
        }

        var payload: [String: Any] = [
            "pluginID": pluginID,
            "pluginName": name,
            "symbol": symbol,
            "compactText": compact,
            "standardText": standard,
            "detailedText": detailed,
            "tone": tone,
            "tooltip": tooltip,
            "needsAttention": needsDecision || hasFailed,
        ]
        if let gaugeFraction {
            payload["gaugeFraction"] = gaugeFraction
        }
        if let secondaryGaugeFraction {
            payload["secondaryGaugeFraction"] = secondaryGaugeFraction
        }
        return payload
    }

    static func popoverDocument(
        snapshot: AITaskSnapshot,
        options: TaskOptions,
        capabilities: HostCapabilities = .none,
        filter: TaskFilter = .all
    ) -> [String: Any] {
        if capabilities.instrument {
            let selection = filter != .analysis && snapshot.tasks.contains { filter.matches($0.phase) } ? filter : .all
            return instruments(snapshot, options: options, filter: selection, mini: true)
        }
        let english = options.english
        return [
            "title": english ? "AI Tasks" : "AI 任务",
            "blocks": popoverBlocks(snapshot: snapshot, options: options, capabilities: capabilities),
        ]
    }

    static func pageDocument(
        snapshot: AITaskSnapshot,
        options: TaskOptions,
        capabilities: HostCapabilities = .none,
        filter: TaskFilter = .all,
        concurrencyHistory: [Double] = []
    ) -> [String: Any] {
        if capabilities.instrument && filter != .analysis {
            return instruments(snapshot, options: options, filter: filter, mini: false)
        }
        let english = options.english
        let active = snapshot.tasks.filter { $0.phase != .done }
        let runningCount = active.filter { $0.phase == .running }.count
        let attentionCount = active.filter { $0.phase == .attention }.count
        let failedCount = active.filter { $0.phase == .failed }.count
        let doneCount = snapshot.tasks.count - active.count

        let subtitle: String
        if active.isEmpty {
            if doneCount > 0 {
                subtitle = english ? "\(doneCount) just finished" : "\(doneCount) 个刚完成"
            } else {
                subtitle = english ? "Live local AI agents" : "实时监测本机 AI 代理"
            }
        } else if attentionCount > 0 {
            subtitle = english ? "\(attentionCount) need a decision" : "\(attentionCount) 个待决定"
        } else if failedCount > 0 {
            subtitle = english ? "\(failedCount) failed" : "\(failedCount) 个出错"
        } else if runningCount > 0 {
            subtitle = english ? "\(runningCount) running" : "\(runningCount) 个进行中"
        } else {
            subtitle = english ? "\(active.count) waiting" : "\(active.count) 个等待中"
        }

        var document: [String: Any] = [
            "title": english ? "AI Tasks" : "AI 任务",
            "subtitle": subtitle,
            "headerActions": [] as [[String: Any]],
            "blocks": pageBlocks(
                snapshot: snapshot,
                options: options,
                capabilities: capabilities,
                filter: filter,
                concurrencyHistory: concurrencyHistory
            ),
        ]
        let formatter = ISO8601DateFormatter()
        document["refreshedAt"] = formatter.string(from: snapshot.collectedAt == .distantPast ? .now : snapshot.collectedAt)
        if filter == .analysis {
            document["headerActions"] = [["id": "filter:all", "style": "quiet", "systemImage": "chevron.left",
                                          "title": english ? "Back to sessions" : "返回会话"]]
        }
        return document
    }

    // MARK: - Popover Blocks (Strict 380pt <= 460pt zero-scroll budget)

    private static func popoverBlocks(
        snapshot: AITaskSnapshot,
        options: TaskOptions,
        capabilities: HostCapabilities
    ) -> [[String: Any]] {
        if snapshot.tasks.isEmpty {
            return [emptyBlock(english: options.english)]
        }
        let summaryCards = coreSummaryCards(tasks: snapshot.tasks, english: options.english, capabilities: capabilities)
        let rowLimit = 6
        let rows = popoverListRows(tasks: snapshot.tasks, options: options, capabilities: capabilities, rowLimit: rowLimit)
        let visibleTaskCount = rows.filter { ($0["id"] as? String)?.hasPrefix("group-") != true }.count
        let listTitle: String
        if visibleTaskCount < snapshot.tasks.count {
            listTitle = options.english
                ? "Live · \(visibleTaskCount)/\(snapshot.tasks.count)"
                : "当前任务 · \(visibleTaskCount)/\(snapshot.tasks.count)"
        } else {
            listTitle = options.english ? "Live" : "当前任务"
        }
        return [
            [
                "type": "metrics",
                "id": "task-summary",
                "style": "bento",
                "items": summaryCards,
            ],
            [
                "type": "list",
                "id": "task-list",
                "title": listTitle,
                "layout": "compact",
                "rows": rows,
            ],
        ]
    }

    // MARK: - Main Page Blocks (Full 3-column v2.8 experience)

    private static func pageBlocks(
        snapshot: AITaskSnapshot,
        options: TaskOptions,
        capabilities: HostCapabilities,
        filter: TaskFilter,
        concurrencyHistory: [Double]
    ) -> [[String: Any]] {
        let english = options.english
        if snapshot.tasks.isEmpty {
            return [emptyBlock(english: english)]
        }

        let tasks = snapshot.tasks
        var cards = coreSummaryCards(tasks: tasks, english: english, capabilities: capabilities)
        cards.append(agentsSummaryCard(tasks: tasks, english: english))

        var result: [[String: Any]] = [[
            "type": "metrics",
            "id": "task-summary",
            "style": "bento",
            "items": cards,
        ]]

        // Middle band (v2.8.1 Principle 2 & 5): keep chart cards off the pure-readout KPI row.
        if capabilities.composition, let composition = compositionBlock(tasks: tasks, english: english) {
            result.append(composition)
        } else if capabilities.chartRawScale,
                  let trendBlock = concurrencyTrendBlock(
                      tasks: tasks,
                      english: english,
                      capabilities: capabilities,
                      concurrencyHistory: concurrencyHistory
                  ) {
            result.append(trendBlock)
        }

        // State filter bar (v2.7.3 `AIBroChoiceBar`) only when there is genuine phase diversity
        // (both running/waiting and attention/failed are non-empty), avoiding empty `0` buckets.
        let active = tasks.filter { $0.phase != .done }
        let runningCount = active.filter { $0.phase == .running }.count
        let alertCount = active.filter { $0.phase == .attention || $0.phase == .failed }.count
        let showFilter = alertCount > 0 && runningCount > 0
        let effectiveFilter: TaskFilter
        if showFilter {
            let candidate = tasks.filter { filter.matches($0.phase) }
            effectiveFilter = candidate.isEmpty ? .all : filter
            result.append(filterActionsBlock(
                selected: effectiveFilter,
                totalCount: tasks.count,
                runningCount: runningCount,
                alertCount: alertCount,
                english: english
            ))
        } else {
            effectiveFilter = .all
        }

        let displayed = effectiveFilter == .all ? tasks : tasks.filter { effectiveFilter.matches($0.phase) }
        let rows = groupedListRows(tasks: displayed, options: options, capabilities: capabilities, rowLimit: 24)
        result.append([
            "type": "list",
            "id": "task-list",
            "title": english ? "Live" : "当前任务",
            "layout": "compact",
            "rows": rows,
        ])
        return result
    }

    private static func emptyBlock(english: Bool) -> [String: Any] {
        [
            "type": "empty",
            "id": "task-empty",
            "systemImage": "timer",
            "title": english ? "Standby" : "当前待机",
            "message": english
                ? "Tracks automatically when an AI agent starts a turn."
                : "AI 代理开始一轮后自动计时。",
        ]
    }

    private static func coreSummaryCards(
        tasks: [AITask],
        english: Bool,
        capabilities: HostCapabilities
    ) -> [[String: Any]] {
        let active = tasks.filter { $0.phase != .done }
        let runningCount = active.filter { $0.phase == .running }.count
        let attentionCount = active.filter { $0.phase == .attention }.count
        let failedCount = active.filter { $0.phase == .failed }.count
        let waitingCount = active.count - runningCount - attentionCount - failedCount
        let doneCount = tasks.count - active.count

        let countDetail: String
        if active.isEmpty && doneCount > 0 {
            countDetail = english ? "\(doneCount) just finished" : "\(doneCount) 个刚完成"
        } else if attentionCount > 0 && runningCount > 0 {
            countDetail = english
                ? "\(attentionCount) to decide · \(runningCount) running"
                : "\(attentionCount) 待决定 · \(runningCount) 进行中"
        } else if attentionCount > 0 {
            countDetail = english ? "\(attentionCount) to decide" : "\(attentionCount) 个待决定"
        } else if runningCount > 0 && failedCount > 0 {
            countDetail = english
                ? "\(failedCount) failed · \(runningCount) running"
                : "\(failedCount) 出错 · \(runningCount) 进行中"
        } else if runningCount > 0 && waitingCount > 0 {
            countDetail = english
                ? "\(runningCount) running · \(waitingCount) waiting"
                : "\(runningCount) 进行中 · \(waitingCount) 等待中"
        } else if runningCount > 0 {
            countDetail = english ? "\(runningCount) running" : "\(runningCount) 个进行中"
        } else if failedCount > 0 {
            countDetail = english ? "\(failedCount) failed" : "\(failedCount) 个出错"
        } else {
            countDetail = english ? "Waiting" : "等待中"
        }

        let displayCount = active.isEmpty ? doneCount : active.count
        let countTone: String
        if active.isEmpty && doneCount > 0 {
            countTone = "success"
        } else if attentionCount > 0 {
            countTone = "warning"
        } else if failedCount > 0 {
            countTone = "critical"
        } else if runningCount > 0 {
            countTone = "accent"
        } else {
            countTone = "neutral"
        }

        var countCard: [String: Any] = [
            "id": "task-count",
            "label": english ? "Tasks" : "任务",
            "value": "\(displayCount)",
            "detail": countDetail,
            "tone": countTone,
        ]
        if capabilities.activityState {
            if runningCount > 0 {
                countCard["state"] = "running"
            } else if active.isEmpty && doneCount > 0 {
                countCard["state"] = "done"
            }
        }

        var longestCard: [String: Any] = [
            "id": "task-longest",
            "label": english ? "Longest" : "最久",
            "value": "—",
            "tone": "neutral",
        ]
        let timedPool = active.isEmpty ? tasks : active
        if let longest = timedPool
            .compactMap({ task in task.elapsedSeconds.map { (task, $0) } })
            .max(by: { $0.1 < $1.1 }) {
            longestCard["value"] = TaskSession.formatElapsed(longest.1)
            longestCard["detail"] = longest.0.toolName
            if capabilities.visual, let unit = TaskSession.singleElapsedUnit(longest.1) {
                longestCard["unit"] = unit
            }
        }
        return [countCard, longestCard]
    }

    private static func agentsSummaryCard(tasks: [AITask], english: Bool) -> [String: Any] {
        let active = tasks.filter { $0.phase != .done }
        let tools = toolsInOrder(active.isEmpty ? tasks : active)
        let detail = tools.prefix(2).joined(separator: " · ")
        var card: [String: Any] = [
            "id": "task-agents",
            "label": english ? "Agents" : "活跃工具",
            "value": "\(tools.count)",
            "tone": "neutral",
        ]
        if !detail.isEmpty {
            card["detail"] = detail
        }
        return card
    }

    private static func concurrencyTrendBlock(
        tasks: [AITask],
        english: Bool,
        capabilities: HostCapabilities,
        concurrencyHistory: [Double]
    ) -> [String: Any]? {
        guard concurrencyHistory.count >= 3 else { return nil }
        let activeCount = tasks.filter { $0.phase != .done }.count
        let peak = Int(concurrencyHistory.max() ?? 0)
        var visual: [String: Any] = [
            "scale": [
                "mode": "raw",
                "unit": english ? "live" : "个",
                "min": 0.0,
            ] as [String: Any],
        ]
        if capabilities.chartStyles {
            visual["curveStyle"] = "step"
            visual["interactiveProbe"] = true
        }
        let card: [String: Any] = [
            "id": "task-concurrency",
            "label": english ? "Concurrency" : "并发趋势",
            "value": "\(activeCount)",
            "sparkline": Array(concurrencyHistory.suffix(60)),
            "detail": english ? "Peak \(peak)" : "峰值 \(peak)",
            "tone": activeCount > 0 ? "accent" : "neutral",
            "span": 3,
            "visual": visual,
        ]
        return [
            "type": "metrics",
            "id": "task-trend",
            "style": "bento",
            "items": [card],
        ]
    }

    private static func compositionBlock(tasks: [AITask], english: Bool) -> [String: Any]? {
        let active = tasks.filter { $0.phase != .done }
        let tools = toolsInOrder(active)
        guard tools.count >= 2 else { return nil }
        var segments: [[String: Any]] = []
        for (index, tool) in tools.prefix(12).enumerated() {
            let group = active.filter { $0.toolName == tool }
            let count = group.count
            let hasAttention = group.contains { $0.phase == .attention }
            let hasFailed = group.contains { $0.phase == .failed }
            var seg: [String: Any] = [
                "id": "comp-\(tool)",
                "label": tool,
                "value": Double(count),
                "valueText": "\(count)",
                "series": "series\((index % 6) + 1)",
            ]
            if hasAttention {
                seg["tone"] = "warning"
            } else if hasFailed {
                seg["tone"] = "critical"
            }
            segments.append(seg)
        }
        return [
            "type": "composition",
            "id": "task-composition",
            "title": english ? "Agent Split" : "工具分布",
            "totalText": "\(active.count)",
            "segments": segments,
        ]
    }

    private static func filterActionsBlock(
        selected: TaskFilter,
        totalCount: Int,
        runningCount: Int,
        alertCount: Int,
        english: Bool
    ) -> [String: Any] {
        let items: [(TaskFilter, String)] = [
            (.all, english ? "All \(totalCount)" : "全部 \(totalCount)"),
            (.running, english ? "Running \(runningCount)" : "进行中 \(runningCount)"),
            (.attention, english ? "Attention \(alertCount)" : "待处理 \(alertCount)"),
        ]
        let actions: [[String: Any]] = items.map { filter, title in
            [
                "id": "filter:\(filter.rawValue)",
                "title": title,
                "style": selected == filter ? "primary" : "quiet",
            ]
        }
        return [
            "type": "actions",
            "id": "task-filter",
            "actions": actions,
        ]
    }

    // MARK: - List Rows

    private static func popoverListRows(
        tasks: [AITask],
        options: TaskOptions,
        capabilities: HostCapabilities,
        rowLimit: Int
    ) -> [[String: Any]] {
        let tools = toolsInOrder(tasks)
        let hasMultiChildTool = tools.contains { tool in
            tasks.filter { $0.toolName == tool }.count >= 2
        }
        let maxElapsed = washMaxElapsed(for: tasks, capabilities: capabilities)
        // Only spend popover vertical slots on group headers when grouping actually saves repetition
        // and does not hide distinct tools under the 6-row budget.
        let totalGroupedRows = tools.count + tasks.count
        guard tools.count > 1, hasMultiChildTool, totalGroupedRows <= rowLimit else {
            return tasks.prefix(rowLimit).map {
                sessionRow($0, options: options, capabilities: capabilities, indent: 0, maxElapsed: maxElapsed)
            }
        }
        return groupedListRows(tasks: tasks, options: options, capabilities: capabilities, rowLimit: rowLimit)
    }

    private static func groupedListRows(
        tasks: [AITask],
        options: TaskOptions,
        capabilities: HostCapabilities,
        rowLimit: Int
    ) -> [[String: Any]] {
        let tools = toolsInOrder(tasks)
        let maxElapsed = washMaxElapsed(for: tasks, capabilities: capabilities)
        guard tools.count > 1 else {
            return tasks.prefix(rowLimit).map {
                sessionRow($0, options: options, capabilities: capabilities, indent: 0, maxElapsed: maxElapsed)
            }
        }
        var rows: [[String: Any]] = []
        for tool in tools {
            let children = tasks.filter { $0.toolName == tool }
            if rows.count + 1 >= rowLimit, !rows.isEmpty { break }
            rows.append([
                "id": "group-\(tool)",
                "title": tool,
                "symbol": toolSymbol(for: tool, phase: nil),
                "value": "\(children.count)",
            ])
            for child in children {
                if rows.count >= rowLimit { break }
                rows.append(sessionRow(child, options: options, capabilities: capabilities, indent: 1, maxElapsed: maxElapsed))
            }
        }
        return rows
    }

    private static func washMaxElapsed(for tasks: [AITask], capabilities: HostCapabilities) -> Int? {
        guard capabilities.chartStyles else { return nil }
        let timed = tasks.filter { $0.phase != .done }.compactMap(\.elapsedSeconds).filter { $0 > 0 }
        guard timed.count >= 2, let maximum = timed.max(), maximum > 0 else { return nil }
        return maximum
    }

    private static func sessionRow(
        _ task: AITask,
        options: TaskOptions,
        capabilities: HostCapabilities,
        indent: Int,
        maxElapsed: Int?
    ) -> [String: Any] {
        let english = options.english
        let rowTitle = resolvedRowTitle(for: task, options: options, indent: indent)
        let secondary = secondaryFact(for: task, english: english)
        var row: [String: Any] = [
            "id": task.id,
            "title": rowTitle,
            "symbol": toolSymbol(for: task.toolName, phase: task.phase),
            "value": TaskSession.formatElapsed(task.elapsedSeconds),
            "badge": phaseLabel(task.phase, english: english),
            "badgeTone": badgeTone(task.phase),
        ]
        if let secondary {
            row["secondaryValue"] = secondary
        }
        let subtitle = detailLine(for: task, options: options, rowTitle: rowTitle, indent: indent, omittedSecondary: secondary)
        if !subtitle.isEmpty {
            row["subtitle"] = subtitle
        }
        if indent > 0 {
            row["indentLevel"] = indent
        }
        if capabilities.activityState {
            switch task.phase {
            case .running:
                row["state"] = "running"
            case .done:
                row["state"] = "done"
            case .waiting, .attention, .failed:
                break
            }
        }
        if let maxElapsed, task.phase != .done, let elapsed = task.elapsedSeconds, elapsed > 0 {
            let fraction = min(1.0, max(0.08, Double(elapsed) / Double(maxElapsed)))
            row["progress"] = fraction
            row["visual"] = ["form": "wash"]
        }
        return row
    }

    private static func resolvedRowTitle(for task: AITask, options: TaskOptions, indent: Int) -> String {
        if let title = task.title, !title.isEmpty {
            return title
        }
        if indent > 0 {
            if options.showProject, let project = task.project, !project.isEmpty {
                return project
            }
            if let model = task.facts.model, !model.isEmpty {
                return model
            }
        }
        return task.toolName
    }

    private static func secondaryFact(for task: AITask, english: Bool) -> String? {
        if let tool = task.facts.currentTool {
            return localizedToolToken(tool, english: english)
        }
        if let steps = task.facts.stepCount, steps > 0 {
            return english ? "\(steps) steps" : "\(steps) 步"
        }
        if let files = task.facts.fileCount, files > 0 {
            return english ? "\(files) files" : "\(files) 文件"
        }
        if let todos = task.facts.openTodos, todos > 0 {
            return english ? "\(todos) todos" : "\(todos) 待办"
        }
        return nil
    }

    private static func detailLine(
        for task: AITask,
        options: TaskOptions,
        rowTitle: String,
        indent: Int,
        omittedSecondary: String?
    ) -> String {
        var parts: [String] = []
        if indent == 0, task.title != nil {
            parts.append(task.toolName)
        }
        if options.showProject, let project = task.project, !project.isEmpty, project != rowTitle {
            parts.append(project)
        }
        for part in metricParts(task.facts, english: options.english) {
            if part == omittedSecondary || part == rowTitle { continue }
            parts.append(part)
        }
        return capped(parts, limit: 80)
    }

    private static func metricLine(for task: AITask, english: Bool) -> String? {
        let line = capped(metricParts(task.facts, english: english), limit: 48)
        return line.isEmpty ? nil : line
    }

    private static func metricParts(_ facts: TaskFacts, english: Bool) -> [String] {
        var parts: [String] = []
        if let tool = facts.currentTool { parts.append(localizedToolToken(tool, english: english)) }
        if let model = facts.model { parts.append(model) }
        if let effort = facts.effort { parts.append(effort) }
        if let branch = facts.branch { parts.append(branch) }
        if let files = fileFact(facts, english: english) { parts.append(files) }
        if let steps = facts.stepCount, steps > 0 {
            parts.append(english ? "\(steps) steps" : "\(steps) 步")
        }
        if let todos = facts.openTodos, todos > 0 {
            parts.append(english ? "\(todos) todos" : "\(todos) 待办")
        }
        if facts.nested {
            parts.append(english ? "Subtask" : "子会话")
        }
        if let agent = facts.agentName, !agent.isEmpty {
            parts.append(agent)
        }
        return parts
    }

    static func localizedToolToken(_ token: String, english: Bool) -> String {
        guard !english else { return token }
        switch token {
        case "Read": return "读取"
        case "test", "pytest", "xctest": return "执行测试"
        case "Shell": return "命令"
        case "Edit": return "改文件"
        case "Thinking": return "思考"
        case "Writing": return "回复"
        case "Web": return "搜索"
        case "Compacting": return "压缩"
        case "Subagent": return "子代理"
        case "Image": return "图像"
        case "Sleep": return "等待"
        default: return token
        }
    }

    private static func fileFact(_ facts: TaskFacts, english: Bool) -> String? {
        let added = facts.additions ?? 0
        let removed = facts.deletions ?? 0
        var bits: [String] = []
        if let files = facts.fileCount, files > 0 {
            bits.append(english ? "\(files) files" : "\(files) 文件")
        }
        if added > 0 && removed > 0 {
            bits.append("+\(added) -\(removed)")
        } else if added > 0 {
            bits.append("+\(added)")
        } else if removed > 0 {
            bits.append("-\(removed)")
        }
        guard !bits.isEmpty else { return nil }
        return bits.joined(separator: " ")
    }

    private static func compactSingleText(task: AITask, elapsed: String?, english: Bool) -> String {
        if task.phase == .attention {
            return english ? "Ask 1" : "待决 1"
        }
        if task.phase == .failed {
            return english ? "Err 1" : "出错 1"
        }
        if task.phase == .waiting { return english ? "Waiting" : "等待中" }
        let code = shortToolCodes[task.toolName] ?? String(task.toolName.prefix(3)).uppercased()
        if let elapsed {
            let candidate = "\(code) \(elapsed)"
            if candidate.count <= 8 {
                return candidate
            }
            return elapsed
        }
        return code
    }

    private static func toolSymbol(for toolName: String, phase: AITaskPhase?) -> String {
        if let phase {
            switch phase {
            case .attention: return "hand.raised"
            case .failed: return "exclamationmark.triangle"
            case .done: return "checkmark.circle"
            case .running, .waiting: break
            }
        }
        switch toolName {
        case "Codex", "Codex CLI": return "chevron.left.chevron.right"
        case "Claude", "Claude Code": return "sun.max.fill"
        case "Cursor", "Cursor Agent": return "cube"
        case "OpenCode", "opencode": return "rectangle.split.2x1"
        case "AntiGravity", "WorkBuddy": return "sparkles"
        default:
            return "terminal"
        }
    }

    private static func capped(_ parts: [String], limit: Int) -> String {
        var kept: [String] = []
        var length = 0
        for part in parts {
            let next = length + (kept.isEmpty ? 0 : 3) + part.count
            if next > limit, !kept.isEmpty { break }
            kept.append(part)
            length = next
        }
        return kept.joined(separator: " · ")
    }

    private static func toolsInOrder(_ tasks: [AITask]) -> [String] {
        var seen = Set<String>()
        var tools: [String] = []
        for task in tasks where seen.insert(task.toolName).inserted {
            tools.append(task.toolName)
        }
        return tools
    }

    private static func menuTone(needsDecision: Bool, hasFailed: Bool, hasRunning: Bool) -> String {
        if needsDecision { return "warning" }
        if hasFailed { return "critical" }
        return hasRunning ? "healthy" : "neutral"
    }

    private static func badgeTone(_ phase: AITaskPhase) -> String {
        switch phase {
        case .attention: "warning"
        case .failed: "critical"
        case .running: "accent"
        case .waiting: "neutral"
        case .done: "success"
        }
    }

    private static func phaseLabel(_ phase: AITaskPhase, english: Bool) -> String {
        switch phase {
        case .running: english ? "Running" : "进行中"
        case .waiting: english ? "Waiting" : "等待中"
        case .attention: english ? "Ask" : "待决定"
        case .failed: english ? "Error" : "出错"
        case .done: english ? "Done" : "已完成"
        }
    }

    private static func menuProject(_ project: String?) -> String? {
        guard let project, !project.isEmpty, project.count <= 16 else { return nil }
        return project
    }
}

extension TaskPresenter {
    private static func duration(_ seconds: Int?) -> String {
        guard let n = seconds, n >= 0 else { return "—" }
        if n >= 3600 { return String(format: "%d:%02d:%02d", n/3600, n/60%60, n%60) }
        return String(format: "%02d:%02d", n/60, n%60)
    }

    private static func instruments(_ snapshot: AITaskSnapshot, options: TaskOptions, filter: TaskFilter, mini: Bool) -> [String: Any] {
        let en = options.english
        var seen = Set<String>()
        let tasks = snapshot.tasks.filter { seen.insert($0.id).inserted }
        func t(_ zh: String, _ english: String) -> String { en ? english : zh }
        var blocks = [[String: Any]]()
        func add(_ id: String, _ panel: [String: Any]) {
            blocks.append(["id": id, "type": "instrument", "panel": panel])
        }
        let groups: [(TaskFilter, String, String)] = [
            (.attention, tasks.contains { $0.phase == .failed } ? t("需处理", "Needs attention") : t("待确认", "Needs input"), "hand.raised"),
            (.running, t("运行中", "Running"), "waveform"),
            (.waiting, t("等待中", "Waiting"), "clock"),
            (.done, t("刚刚完成", "Just finished"), "checkmark.circle"),
        ]
        let populated = groups.compactMap { group -> (TaskFilter,String,String,Int)? in
            let count = tasks.filter { group.0.matches($0.phase) }.count
            return count > 0 ? (group.0,group.1,group.2,count) : nil
        }
        if populated.count > 1 {
            let board: [[String: Any]] = populated.map { group in
                let target = filter == group.0 ? TaskFilter.all : group.0
                let caption: String = switch group.0 {
                case .attention where mini: t(group.1, "Review")
                case .done where mini: t("已完成", "Done")
                default: group.1
                }
                return ["id": group.0.rawValue, "title": caption, "systemImage": group.2, "value": String(group.3),
                        "tone": group.0 == .attention ? "warning" : "neutral",
                        "selected": filter == group.0, "action": ["id": (mini ? "menu.filter:" : "filter:") + target.rawValue,
                            "title": target == .all ? t("显示全部","Show all") : group.1, "style": "quiet"]]
            }
            add("counts", ["layout": "summary", "items": board])
        }
        let filtered = populated.filter { filter == .all || filter == $0.0 }.flatMap { group in
            tasks.filter { group.0.matches($0.phase) }
        }
        var rows = [[String: Any]]()
        for (i, task) in filtered.prefix(128).enumerated() {
            let title = resolvedRowTitle(for: task, options: options, indent: 0)
            let status = task.phase == .attention ? t("等待确认", "Needs input") : phaseLabel(task.phase, english: en)
            let tool = task.facts.currentTool.map { localizedToolToken($0, english: en) }
            let detail = detailLine(for: task, options: options, rowTitle: title, indent: 1, omittedSecondary: nil)
            let tone = task.phase == .running ? "success" : (task.phase == .done ? "neutral" : badgeTone(task.phase))
            let hint: String? = switch task.phase {
            case .failed: t("在 \(task.toolName) 中查看出错原因", "Check \(task.toolName) for the error")
            case .attention: t("回到 \(task.toolName) 查看需要确认的内容", "Open \(task.toolName) to review the request")
            default: nil
            }
            var item: [String: Any] = [
                "id": task.id, "systemImage": toolSymbol(for: task.toolName, phase: nil),
                "title": String((mini ? task.toolName : title).prefix(110)),
                "subtitle": mini ? (title == task.toolName ? detail : title) : (title == task.toolName ? detail : task.toolName),
                "status": task.phase == .running ? tool ?? status : status, "tone": tone,
                "value": duration(task.elapsedSeconds), "selected": i == 0 && !mini,
            ]
            if let hint {
                item["detail"] = hint
                if title != task.toolName && !detail.isEmpty { item["badge"] = detail }
            } else if title != task.toolName && !detail.isEmpty {
                item["detail"] = detail
            }
            if mini {
                item["action"] = ["id": "filter:all", "title": t("显示会话", "Show session"), "style": "quiet"]
            }
            item["samples"] = snapshot.activity[task.id]
            if let stages = snapshot.stages[task.id], stages.count > 1 {
                item["milestones"] = stages.map { stage in
                    switch stage {
                    case .phase(let value): return phaseLabel(value, english: en)
                    case .tool(let name): return localizedToolToken(name, english: en)
                    }
                }
            }
            rows.append(item)
        }
        if rows.isEmpty {
            let idle = tasks.isEmpty
            blocks.append(["type": "empty", "id": "no-sessions", "systemImage": "waveform",
                           "title": idle ? t("当前没有活动会话", "No active sessions") : t("筛选结果为空", "No matching sessions"),
                           "message": idle ? t("检测到本机会话后会自动显示。", "Local sessions will appear here.") :
                            t("点按「显示全部」查看其他会话。", "Choose Show All to see other sessions.")])
        } else {
            let heading = filter != .all || populated.count == 1 ? populated.first { $0.0 == filter || filter == .all }?.1 : nil
            var panel: [String: Any] = ["layout": "events", "title": heading ?? t("本机会话", "Local sessions"), "items": rows]
            if mini, filter == .all, populated.count == 1, let urgent = populated.first, urgent.0 == .attention {
                panel["title"] = t("本机会话", "Local sessions")
                panel["subtitle"] = t("\(urgent.3) 个\(urgent.1)", urgent.3 == 1 ? "1 needs attention" : "\(urgent.3) need attention")
                panel["tone"] = "warning"
            } else if mini && filtered.count > rows.count {
                panel["subtitle"] = "\(rows.count) / \(filtered.count)"
            } else { panel["subtitle"] = t("耗时", "Elapsed") }
            add("sessions", panel)
        }
        var doc: [String: Any] = ["title": t("AI 任务", "AI Tasks")]
        if !mini {
            if !tasks.isEmpty {
                let note: [String:Any] = ["layout":"note","actions":[["id":"filter:analysis","title":t("并发趋势","Concurrency"),"style":"quiet"]]]
                add("task-actions", note)
            }
            if filter != .all {
                doc["headerActions"] = [["id": "filter:all", "title": t("显示全部", "Show All"), "style": "quiet"]]
            }
        }
        doc["blocks"] = blocks
        return doc
    }
}
