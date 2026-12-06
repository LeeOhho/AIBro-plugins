import Foundation

struct TaskOptions: Sendable, Equatable {
    var refreshSeconds: Double = 3
    var showProject: Bool = true
    var english: Bool = false

    mutating func apply(raw: [String: Any]) {
        if let value = raw["refreshSeconds"] as? String, let seconds = Double(value) {
            refreshSeconds = min(30, max(2, seconds))
        } else if let value = raw["refreshSeconds"] as? NSNumber {
            refreshSeconds = min(30, max(2, value.doubleValue))
        }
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

enum TaskPresenter {
    static let pluginID = "com.aibro.plugin.ai-tasks"
    static let pluginVersion = "1.0.7"

    static func isEnglish(_ locale: String) -> Bool {
        locale.lowercased().hasPrefix("en")
    }

    static func menuBarPayload(snapshot: AITaskSnapshot, options: TaskOptions) -> [String: Any] {
        let english = options.english
        let name = english ? "AI Tasks" : "AI 任务"
        let lead = snapshot.tasks.first
        let hasRunning = snapshot.tasks.contains { $0.phase == .running }
        let needsDecision = snapshot.tasks.contains { $0.phase == .attention }
        let symbol = "timer"
        let compact: String
        let standard: String
        let detailed: String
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
            let elapsed = TaskSession.formatElapsed(lead.elapsedSeconds)
            compact = "\(lead.toolName) \(elapsed)"
            if let project = menuProject(lead.project) {
                standard = "\(lead.toolName) \(elapsed) · \(project)"
                detailed = "\(lead.toolName) · \(elapsed) · \(project)"
            } else {
                standard = compact
                detailed = "\(lead.toolName) · \(elapsed)"
            }
            tone = needsDecision ? "warning" : (hasRunning ? "healthy" : "neutral")
            tooltip = detailed
        } else {
            let count = snapshot.tasks.count
            compact = "\(count)"
            standard = english ? "\(count) tasks" : "\(count) 个任务"
            if let lead {
                let elapsed = TaskSession.formatElapsed(lead.elapsedSeconds)
                detailed = "\(standard) · \(lead.toolName) \(elapsed)"
            } else {
                detailed = standard
            }
            tone = needsDecision ? "warning" : (hasRunning ? "healthy" : "neutral")
            let lines = snapshot.tasks.prefix(4).map { task -> String in
                let elapsed = TaskSession.formatElapsed(task.elapsedSeconds)
                let phase = phaseLabel(task.phase, english: english)
                let name = task.title ?? task.toolName
                if let project = menuProject(task.project) {
                    return "\(name) · \(elapsed) · \(project) (\(phase))"
                }
                return "\(name) · \(elapsed) (\(phase))"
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
        let interval = Int(options.refreshSeconds.rounded())
        let runningCount = snapshot.tasks.filter { $0.phase == .running }.count
        let attentionCount = snapshot.tasks.filter { $0.phase == .attention }.count
        let subtitle: String
        if snapshot.tasks.isEmpty {
            subtitle = english
                ? "Live local AI agents · Every \(interval)s"
                : "实时监测本机 AI 代理 · 每 \(interval) 秒"
        } else if attentionCount > 0 {
            subtitle = english
                ? "\(attentionCount) need a decision · Every \(interval)s"
                : "\(attentionCount) 个待决定 · 每 \(interval) 秒"
        } else if runningCount > 0 {
            subtitle = english
                ? "\(runningCount) running · Every \(interval)s"
                : "\(runningCount) 个进行中 · 每 \(interval) 秒"
        } else {
            subtitle = english
                ? "\(snapshot.tasks.count) waiting · Every \(interval)s"
                : "\(snapshot.tasks.count) 个等待中 · 每 \(interval) 秒"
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
        let waitingCount = snapshot.tasks.count - runningCount - attentionCount
        let countDetail: String
        if attentionCount > 0 && runningCount > 0 {
            countDetail = english
                ? "\(attentionCount) to decide · \(runningCount) running"
                : "\(attentionCount) 待决定 · \(runningCount) 进行中"
        } else if attentionCount > 0 {
            countDetail = english ? "\(attentionCount) to decide" : "\(attentionCount) 个待决定"
        } else if runningCount > 0 && waitingCount > 0 {
            countDetail = english
                ? "\(runningCount) running · \(waitingCount) waiting"
                : "\(runningCount) 进行中 · \(waitingCount) 等待中"
        } else if runningCount > 0 {
            countDetail = english ? "\(runningCount) running" : "\(runningCount) 个进行中"
        } else {
            countDetail = english ? "Waiting" : "等待中"
        }

        let countCard: [String: Any] = [
            "id": "task-count",
            "label": english ? "Tasks" : "任务",
            "value": "\(snapshot.tasks.count)",
            "detail": countDetail,
            "tone": attentionCount > 0 ? "warning" : (runningCount > 0 ? "accent" : "neutral"),
        ]
        var longestCard: [String: Any] = [
            "id": "task-longest",
            "label": english ? "Longest" : "最久",
            "value": snapshot.tasks.first.map { TaskSession.formatElapsed($0.elapsedSeconds) } ?? "—",
            "tone": "neutral",
        ]
        if let longest = snapshot.tasks.max(by: { $0.elapsedSeconds < $1.elapsedSeconds }) {
            longestCard["value"] = TaskSession.formatElapsed(longest.elapsedSeconds)
            longestCard["detail"] = longest.title ?? longest.toolName
        }

        let rows: [[String: Any]] = snapshot.tasks.prefix(rowLimit).map { task in
            var row: [String: Any] = [
                "id": task.id,
                "title": task.title ?? task.toolName,
                "symbol": toolSymbol(for: task.toolName),
                "value": TaskSession.formatElapsed(task.elapsedSeconds),
                "badge": phaseLabel(task.phase, english: english),
                "badgeTone": task.phase == .attention ? "warning" : (task.phase == .running ? "accent" : "neutral"),
            ]
            if let project = task.project, task.title != nil {
                row["subtitle"] = "\(task.toolName) · \(project)"
            } else if let project = task.project {
                row["subtitle"] = project
            } else if task.title != nil {
                row["subtitle"] = task.toolName
            }
            return row
        }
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

    private static func phaseLabel(_ phase: AITaskPhase, english: Bool) -> String {
        switch phase {
        case .running: english ? "Running" : "进行中"
        case .waiting: english ? "Waiting" : "等待中"
        case .attention: english ? "Ask" : "待决定"
        }
    }

    private static func menuProject(_ project: String?) -> String? {
        guard let project, !project.isEmpty, project.count <= 16 else { return nil }
        return project
    }
}
