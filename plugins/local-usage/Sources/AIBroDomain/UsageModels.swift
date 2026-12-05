import Foundation

public enum UsageSource: String, Codable, CaseIterable, Sendable, Identifiable {
    case codex, zcode, openclaw, pi, antigravity
    case claudeCode, grok, copilot, craftAgent, gemini, opencode, omp, qwen, kimi
    case amp, alma, droid, dsh, trae, hermes, mcode, mimocode, dimagent, cline, roo, workbuddy, cindy, kiro
    case qoder, qoderCn
    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .codex: "Codex"; case .zcode: "zCode"; case .openclaw: "OpenClaw"; case .pi: "PI"; case .antigravity: "AntiGravity"
        case .claudeCode: "Claude Code / Cowork"; case .grok: "Grok"; case .copilot: "Copilot CLI"; case .craftAgent: "CraftAgent"
        case .gemini: "Gemini CLI"; case .opencode: "OpenCode"; case .omp: "Oh My Pi"; case .qwen: "Qwen Code"; case .kimi: "Kimi Code"
        case .amp: "Amp"; case .alma: "Alma"; case .droid: "Droid"; case .dsh: "DSH"; case .trae: "Trae CLI"
        case .hermes: "Hermes"; case .mcode: "MiniMax Code"; case .mimocode: "MiMoCode"; case .dimagent: "DimAgent"
        case .cline: "Cline"; case .roo: "Roo Code"; case .workbuddy: "WorkBuddy"; case .cindy: "Cindy 用量账本"; case .kiro: "Kiro 积分日志"
        case .qoder: "Qoder"; case .qoderCn: "Qoder CN"
        }
    }
    public var locationDescription: String {
        switch self {
        case .codex: "默认 .codex 的 sessions 与 archived_sessions"
        case .zcode: "默认 .zcode/cli/db/db.sqlite 的用量字段"
        case .openclaw: "默认 .openclaw/agents 中的会话用量字段"
        case .pi: "默认 .pi/agent/sessions 中的会话用量字段"
        case .antigravity: "默认 .gemini/antigravity 与 .gemini/antigravity-cli 下 conversations/*.db 的用量元数据；旧版 .pb 暂不支持"
        case .claudeCode: ".claude 的 projects/transcripts、.claude-* 配置及 Claude Desktop 的本机会话日志"
        case .grok: ".grok/sessions 的用量事件"
        case .copilot: ".copilot/session-state 的事件与累计用量"
        case .craftAgent: ".craft-agent/workspaces 中 .pi-sessions 用量记录"
        case .gemini: ".gemini/tmp 中 chats 的 JSON/JSONL 记录"
        case .opencode: ".local/share/opencode 的数据库或历史 message JSON"
        case .omp: ".omp 的默认与多配置 sessions"
        case .qwen: ".qwen/tmp 中 chats 用量记录"
        case .kimi: ".kimi-code 与 .kimi 的 wire 用量事件"
        case .amp: ".local/share/amp/threads 的用量账本"
        case .alma: "Application Support/alma/chat_threads.db 的用量账本"
        case .droid: ".factory/sessions 的时间与累计用量"
        case .dsh: ".dsh/sessions 的 JSONL/Zstandard 用量日志；压缩记录需要本机 zstd"
        case .trae: "Library/Caches/trae-cli/sessions 的遥测用量，不包含 Trae IDE"
        case .hermes: ".hermes 默认及 profiles 的 state.db 用量字段"
        case .mcode: ".minimax/v2/sqlite/runtime-state.sqlite 的 Token 账本"
        case .mimocode: ".local/share/mimocode/mimocode.db 的用量字段"
        case .dimagent: ".dimcode/v2/dimcode.sqlite 的 usage_ledger"
        case .cline, .roo: "本机 VS Code 系编辑器及独立 Cline 的任务用量字段"
        case .workbuddy: ".workbuddy-ai/.workbuddy 的 projects 用量记录"
        case .cindy: "Application Support/CindyGlobal 与 Cindy 的 daily_model_usage，不读取账号凭据"
        case .kiro: "Application Support/Kiro/logs 的已记录积分快照，不读取正文估算 Token"
        case .qoder: "Application Support/Qoder / SharedClientCache 的 IDE 用量库，CLI/桌面转录暂不支持"
        case .qoderCn: "Application Support/QoderCN / SharedClientCache 的 IDE 用量库，CLI/桌面转录暂不支持"
        }
    }
}

/// Input includes cache reads/writes; output includes reasoning. Subsets are never added twice.
public struct UsageTokens: Codable, Equatable, Sendable {
    public var input: Int64
    public var output: Int64
    public var cacheRead: Int64
    public var cacheWrite: Int64
    public var reasoning: Int64?
    public var total: Int64 { input + output }
    public var uncachedInput: Int64 { input - cacheRead - cacheWrite }
    public var nonReasoningOutput: Int64? { reasoning.map { output - $0 } }
    /// Ratio of recorded cache-read tokens to all input, calculated after aggregation.
    public var cacheHitRate: Double? {
        guard input > 0, cacheRead >= 0, cacheWrite >= 0, cacheRead <= input,
              cacheWrite <= input - cacheRead else { return nil }
        return Double(cacheRead) / Double(input)
    }
    public init(input: Int64 = 0, output: Int64 = 0, cacheRead: Int64 = 0, cacheWrite: Int64 = 0, reasoning: Int64? = nil) {
        self.input = input; self.output = output; self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite; self.reasoning = reasoning
    }
    public static func + (lhs: Self, rhs: Self) -> Self {
        Self(input: lhs.input + rhs.input, output: lhs.output + rhs.output,
             cacheRead: lhs.cacheRead + rhs.cacheRead, cacheWrite: lhs.cacheWrite + rhs.cacheWrite,
             reasoning: lhs.reasoning.flatMap { l in rhs.reasoning.map { l + $0 } })
    }
}

public struct UsageRecord: Codable, Equatable, Sendable {
    public var source: UsageSource
    public var eventID: String
    public var date: Date
    public var model: String
    public var tokens: UsageTokens
    public var project: String?
    public var session: String?
    public init(source: UsageSource, eventID: String, date: Date, model: String, tokens: UsageTokens, project: String? = nil, session: String? = nil) {
        self.source = source; self.eventID = eventID; self.date = date; self.model = model; self.tokens = tokens
        self.project = project; self.session = session
    }
}

public struct UsageSourceStatus: Codable, Equatable, Sendable, Identifiable {
    public var source: UsageSource
    public var enabled = true
    public var message = "等待首次采集"
    public var lastCheckedAt: Date?
    public var pending: Bool?
    public var rebuildingHistory: Bool?
    public var incomplete: Bool?
    public var historyNotice: String?
    public var id: String { source.rawValue }
    public init(source: UsageSource) { self.source = source }
}

public struct UsageSummaryRow: Identifiable, Equatable, Sendable {
    public var id: String
    public var tokens: UsageTokens
    public init(id: String, tokens: UsageTokens) { self.id = id; self.tokens = tokens }
}

public struct UsageDay: Identifiable, Equatable, Sendable {
    public var date: Date
    public var total: Int64
    public var hasRecords = true
    public var id: Date { date }
}

/// One measured decode-speed sample of a real model call.
/// decode = completion − first token (no queue/TTFT); ttft = request start → first token.
/// Only sources that provably record both boundary timestamps produce rows; inferred rates are never stored.
public struct UsageSpeedRow: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var source: UsageSource
    public var date: Date
    public var model: String
    public var session: String?
    public var outputTokens: Int64
    public var decodeMilliseconds: Int64
    public var firstTokenMilliseconds: Int64?

    public var tokensPerSecond: Double? {
        decodeMilliseconds > 0 ? Double(outputTokens) / (Double(decodeMilliseconds) / 1_000) : nil
    }

    public init(id: String, source: UsageSource, date: Date, model: String, session: String? = nil,
                outputTokens: Int64, decodeMilliseconds: Int64, firstTokenMilliseconds: Int64? = nil) {
        self.id = id; self.source = source; self.date = date; self.model = model; self.session = session
        self.outputTokens = outputTokens; self.decodeMilliseconds = decodeMilliseconds
        self.firstTokenMilliseconds = firstTokenMilliseconds
    }
}

/// A windowed decode-speed aggregate for one source+model; token-weighted across samples.
public struct UsageSpeedSummary: Codable, Equatable, Sendable {
    public var source: String
    public var model: String
    public var outputTokens: Int64 = 0
    public var decodeMilliseconds: Int64 = 0
    public var firstTokenMillisecondsSum: Int64 = 0
    public var firstTokenMillisecondsCount: Int64 = 0
    public var samples: Int64 = 0

    public var tokensPerSecond: Double? { decodeMilliseconds > 0 ? Double(outputTokens) / (Double(decodeMilliseconds) / 1_000) : nil }
    public var firstTokenMilliseconds: Double? { firstTokenMillisecondsCount > 0 ? Double(firstTokenMillisecondsSum) / Double(firstTokenMillisecondsCount) : nil }

    public init(source: String, model: String, outputTokens: Int64 = 0, decodeMilliseconds: Int64 = 0,
                firstTokenMillisecondsSum: Int64 = 0, firstTokenMillisecondsCount: Int64 = 0, samples: Int64 = 0) {
        self.source = source; self.model = model; self.outputTokens = outputTokens
        self.decodeMilliseconds = decodeMilliseconds
        self.firstTokenMillisecondsSum = firstTokenMillisecondsSum
        self.firstTokenMillisecondsCount = firstTokenMillisecondsCount; self.samples = samples
    }
}

/// Exact recent event timestamps, independent of fifteen-minute chart rollups.
public struct UsageRecentTool: Codable, Hashable, Sendable, Identifiable {
    public var source: UsageSource
    public var tokens: Int64
    public var lastEventAt: Date
    public var id: String { source.rawValue }
    public init(source: UsageSource, tokens: Int64, lastEventAt: Date) {
        self.source = source; self.tokens = tokens; self.lastEventAt = lastEventAt
    }
}

public struct UsageSnapshot: Codable, Sendable {
    /// nil is reserved for in-memory fixtures that do not have an owner revision.
    public var dataRevision: Int64?
    public var dataTimeBucket: Int64?
    public var nextDataChangeAt: Date?
    public var recentTools: [UsageRecentTool] = []
    public var activityTotalSessions: Int?
    public var sources: [UsageSourceStatus] = UsageSource.allCases.map(UsageSourceStatus.init)
    public var records: [UsageRecord] = []
    public var activities: [UsageActivity] = []
    public var activitySegments: [UsageActivitySegment] = []
    public var roots: [UsageRootProjection] = []
    public var creditSnapshots: [UsageCredit] = []
    public var pendingSources: [UsageSource] { sources.filter { $0.enabled && ($0.pending == true || $0.rebuildingHistory == true) }.map(\.source) }
    public var collectionInterval: TimeInterval { pendingSources.isEmpty ? 60 : 0.05 }
    public init() {}
    public func summary(days: Int, now: Date = .now, calendar: Calendar = .current) -> UsageSummary {
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: 1 - days, to: today)!
        let selected = records.filter { $0.source != .cindy && $0.date >= start && $0.date <= now }
        let zero = UsageTokens(reasoning: 0)
        func groups(_ key: (UsageRecord) -> String) -> [UsageSummaryRow] {
            Dictionary(grouping: selected, by: key).map { key, rows in
                UsageSummaryRow(id: key, tokens: rows.reduce(zero) { $0 + $1.tokens })
            }.sorted { $0.tokens.total == $1.tokens.total ? $0.id < $1.id : $0.tokens.total > $1.tokens.total }
        }
        let byDate = Dictionary(grouping: selected) { calendar.startOfDay(for: $0.date) }
        return UsageSummary(tokens: selected.reduce(zero) { $0 + $1.tokens },
            byTool: groups { $0.source.title }, byModel: groups { $0.model },
            days: (0..<days).map { offset in
                let date = calendar.date(byAdding: .day, value: offset, to: start)!
                let records = byDate[date, default: []]
                return UsageDay(date: date, total: records.reduce(0) { $0 + $1.tokens.total }, hasRecords: !records.isEmpty)
            }, hasRecords: !selected.isEmpty)
    }
}

public struct UsageSummary: Sendable {
    public var tokens: UsageTokens
    public var byTool: [UsageSummaryRow]
    public var byModel: [UsageSummaryRow]
    public var days: [UsageDay]
    public var hasRecords: Bool
}
