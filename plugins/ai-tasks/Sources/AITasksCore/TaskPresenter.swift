import Foundation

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
    var entries: [Entry]
}

enum TaskPresenter {
    static let pluginID = "com.aibro.plugin.ai-tasks"
    static let pluginVersion = "1.1.1"

    static func isEnglish(_ locale: String) -> Bool {
        locale.lowercased().hasPrefix("en")
    }

    static func fingerprint(snapshot: AITaskSnapshot, options: TaskOptions) -> TaskRenderFingerprint {
        TaskRenderFingerprint(
            english: options.english,
            showProject: options.showProject,
            entries: snapshot.tasks.map { task in
                TaskRenderFingerprint.Entry(
                    id: task.id,
                    toolName: task.toolName,
                    title: task.title,
                    project: options.showProject ? task.project : nil,
                    phase: task.phase,
                    formattedElapsed: TaskSession.formatElapsed(task.elapsedSeconds),
                    facts: task.facts
                )
            }
        )
    }

    static func menuBarPayload(snapshot: AITaskSnapshot, options: TaskOptions) -> [String: Any] {
        let english = options.english
        let name = english ? "AI Tasks" : "AI 任务"
        let lead = snapshot.tasks.first
        let hasRunning = snapshot.tasks.contains { $0.phase == .running }
        let needsDecision = snapshot.tasks.contains { $0.phase == .attention }
        let hasFailed = snapshot.tasks.contains { $0.phase == .failed }
        let symbol = "timer"
        let compact: String
        let standard: String
        var detailed: String
        let tone: String
        let tooltip: String
        if snapshot.tasks.isEmpty {
            let idle = english ? "Idle" : "空闲"
            compact = idle
            standard = idle
            detailed = idle
            tone = "neutral"
            tooltip = english ? "AI Tasks: Idle" : "AI 任务：空闲"
        } else if snapshot.tasks.count == 1, let lead {
            let elapsed = lead.elapsedSeconds.map { TaskSession.formatElapsed($0) }
            compact = elapsed.map { "\(lead.toolName) \($0)" } ?? lead.toolName
            let project = options.showProject ? menuProject(lead.project) : nil
            if let project {
                standard = "\(compact) · \(project)"
                detailed = elapsed.map { "\(lead.toolName) · \($0) · \(project)" } ?? "\(lead.toolName) · \(project)"
            } else {
                standard = compact
                detailed = elapsed.map { "\(lead.toolName) · \($0)" } ?? lead.toolName
            }
            tone = menuTone(needsDecision: needsDecision, hasFailed: hasFailed, hasRunning: hasRunning)
            if let metrics = metricLine(for: lead, english: english) {
                detailed += " · \(metrics)"
            }
            tooltip = detailed
        } else {
            let count = snapshot.tasks.count
            compact = "\(count)"
            standard = english ? "\(count) tasks" : "\(count) 个任务"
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
            let lines = snapshot.tasks.prefix(4).map { task -> String in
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
        }
        return [
            "pluginID": pluginID,
            "pluginName": name,
            "symbol": symbol,
            "compactText": compact,
            "standardText": standard,
            "detailedText": detailed,
            "tone": tone,
            "tooltip": tooltip,
            "needsAttention": needsDecision,
        ]
    }

    static func popoverDocument(snapshot: AITaskSnapshot, options: TaskOptions) -> [String: Any] {
        let english = options.english
        return [
            "title": english ? "AI Tasks" : "AI 任务",
            "blocks": blocks(snapshot: snapshot, options: options, rowLimit: 6),
        ]
    }

    static func pageDocument(snapshot: AITaskSnapshot, options: TaskOptions) -> [String: Any] {
        let english = options.english
        let runningCount = snapshot.tasks.filter { $0.phase == .running }.count
        let attentionCount = snapshot.tasks.filter { $0.phase == .attention }.count
        let failedCount = snapshot.tasks.filter { $0.phase == .failed }.count
        let subtitle: String
        if snapshot.tasks.isEmpty {
            subtitle = english ? "Live local AI agents" : "实时监测本机 AI 代理"
        } else if attentionCount > 0 {
            subtitle = english ? "\(attentionCount) need a decision" : "\(attentionCount) 个待决定"
        } else if failedCount > 0 {
            subtitle = english ? "\(failedCount) failed" : "\(failedCount) 个出错"
        } else if runningCount > 0 {
            subtitle = english ? "\(runningCount) running" : "\(runningCount) 个进行中"
        } else {
            subtitle = english ? "\(snapshot.tasks.count) waiting" : "\(snapshot.tasks.count) 个等待中"
        }
        var document: [String: Any] = [
            "title": english ? "AI Tasks" : "AI 任务",
            "subtitle": subtitle,
            "headerActions": [] as [[String: Any]],
            "blocks": blocks(snapshot: snapshot, options: options, rowLimit: 24),
        ]
        let formatter = ISO8601DateFormatter()
        document["refreshedAt"] = formatter.string(from: snapshot.collectedAt == .distantPast ? .now : snapshot.collectedAt)
        return document
    }

    private static func blocks(snapshot: AITaskSnapshot, options: TaskOptions, rowLimit: Int) -> [[String: Any]] {
        let english = options.english
        if snapshot.tasks.isEmpty {
            return [[
                "type": "empty",
                "id": "task-empty",
                "systemImage": "timer",
                "title": english ? "Standby" : "当前待机",
                "message": english
                    ? "Tracks automatically when an AI agent starts a turn."
                    : "AI 代理开始一轮后自动计时。",
            ]]
        }

        let runningCount = snapshot.tasks.filter { $0.phase == .running }.count
        let attentionCount = snapshot.tasks.filter { $0.phase == .attention }.count
        let failedCount = snapshot.tasks.filter { $0.phase == .failed }.count
        let waitingCount = snapshot.tasks.count - runningCount - attentionCount - failedCount
        let countDetail: String
        if attentionCount > 0 && runningCount > 0 {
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

        let countCard: [String: Any] = [
            "id": "task-count",
            "label": english ? "Tasks" : "任务",
            "value": "\(snapshot.tasks.count)",
            "detail": countDetail,
            "tone": attentionCount > 0 ? "warning" : (failedCount > 0 ? "critical" : (runningCount > 0 ? "accent" : "neutral")),
        ]
        var longestCard: [String: Any] = [
            "id": "task-longest",
            "label": english ? "Longest" : "最久",
            "value": "—",
            "tone": "neutral",
        ]
        if let longest = snapshot.tasks
            .compactMap({ task in task.elapsedSeconds.map { (task, $0) } })
            .max(by: { $0.1 < $1.1 }) {
            longestCard["value"] = TaskSession.formatElapsed(longest.1)
            longestCard["detail"] = longest.0.toolName
        }

        let rows = listRows(tasks: snapshot.tasks, options: options, rowLimit: rowLimit)
        return [
            [
                "type": "metrics",
                "id": "task-summary",
                "style": "bento",
                "items": [countCard, longestCard],
            ],
            [
                "type": "list",
                "id": "task-list",
                "title": english ? "Live" : "当前任务",
                "layout": "compact",
                "rows": rows,
            ],
        ]
    }

    private static func toolSymbol(for toolName: String) -> String {
        switch toolName {
        case "AntiGravity", "Cursor Agent":
            return "sparkles"
        default:
            return "terminal"
        }
    }

    private static func listRows(tasks: [AITask], options: TaskOptions, rowLimit: Int) -> [[String: Any]] {
        let tools = toolsInOrder(tasks)
        guard tools.count > 1 else {
            return tasks.prefix(rowLimit).map { sessionRow($0, options: options, indent: 0) }
        }
        var rows: [[String: Any]] = []
        for tool in tools {
            let children = tasks.filter { $0.toolName == tool }
            if rows.count + 1 >= rowLimit, !rows.isEmpty { break }
            rows.append([
                "id": "group-\(tool)",
                "title": tool,
                "symbol": toolSymbol(for: tool),
                "value": "\(children.count)",
            ])
            for child in children {
                if rows.count >= rowLimit { break }
                rows.append(sessionRow(child, options: options, indent: 1))
            }
        }
        return rows
    }

    private static func sessionRow(_ task: AITask, options: TaskOptions, indent: Int) -> [String: Any] {
        let english = options.english
        var row: [String: Any] = [
            "id": task.id,
            "title": task.title ?? task.toolName,
            "symbol": toolSymbol(for: task.toolName),
            "value": TaskSession.formatElapsed(task.elapsedSeconds),
            "badge": phaseLabel(task.phase, english: english),
            "badgeTone": badgeTone(task.phase),
        ]
        let subtitle = detailLine(for: task, options: options)
        if !subtitle.isEmpty {
            row["subtitle"] = subtitle
        }
        if indent > 0 {
            row["indentLevel"] = indent
        }
        return row
    }

    private static func detailLine(for task: AITask, options: TaskOptions) -> String {
        var parts: [String] = []
        if task.title != nil {
            parts.append(task.toolName)
        }
        if options.showProject, let project = task.project, !project.isEmpty {
            parts.append(project)
        }
        parts.append(contentsOf: metricParts(task.facts, english: options.english))
        return capped(parts, limit: 80)
    }

    private static func metricLine(for task: AITask, english: Bool) -> String? {
        let line = capped(metricParts(task.facts, english: english), limit: 48)
        return line.isEmpty ? nil : line
    }

    private static func metricParts(_ facts: TaskFacts, english: Bool) -> [String] {
        var parts: [String] = []
        if let tool = facts.currentTool { parts.append(tool) }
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
        }
    }

    private static func phaseLabel(_ phase: AITaskPhase, english: Bool) -> String {
        switch phase {
        case .running: english ? "Running" : "进行中"
        case .waiting: english ? "Waiting" : "等待中"
        case .attention: english ? "Ask" : "待决定"
        case .failed: english ? "Error" : "出错"
        }
    }

    private static func menuProject(_ project: String?) -> String? {
        guard let project, !project.isEmpty, project.count <= 16 else { return nil }
        return project
    }
}
