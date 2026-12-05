import AIBroDomain
import CryptoKit
import Foundation

enum UsageReadError: Error, LocalizedError {
    case incompatible, unsafePath, storage, budget, compression
    var errorDescription: String? {
        switch self {
        case .incompatible: "记录格式不兼容，未计入无法核验的部分"
        case .unsafePath: "数据目录含链接或访问受限，未读取"
        case .storage: "本机统计未能保存，请重试"
        case .budget: "正在分批索引，统计尚不完整"
        case .compression: "压缩 DSH 记录需要本机 zstd；安装后重新索引即可，不会读取正文估算 Token"
        }
    }
}

func usageHash(_ value: String) -> String {
    SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
}

struct UsageLogCursor: Codable, Sendable {
    var offset: UInt64 = 0
    var signature = ""
    var modified: Double = 0
    var session = ""
    var model = "未标注模型"
    var totals = UsageTokens(reasoning: 0)
    var excluded = false
    var incomplete = false
    var boundaryHash = ""
    var rewritten = false
    var project: String?
    var position: Int?
    var lastTime: Date?
    var parent: String?
    var inheritedCount: Int?
    var generation: String?
    var layer: String?
    var forkTime: Date?
    var firstTime: Date?
    var traceCategory: String?
    var replaySkip: Int?
    var tokenPosition: Int?
    var ledgerIdentity: String?
    var ledgerSize: UInt64?
    var counterEpoch: Int?
    var skippingLine: Bool?
    var canonicalSession: String?
    var codexContinuation: Bool?
    var codexResponseUsage: Bool?
    /// DSH V4：最近一次 step/start 的（turn,step,毫秒时刻），用于给同名的
    /// assistant/message 配对 TTFT；不匹配的消息不补造 TTFT。
    var dshStepKey: String?
    var dshStepTimeMilliseconds: Int64?
    /// Codex：按 turn_id 累计逐次响应的输出 Token，等到 task_complete 到达时
    /// 与该 turn 的 started/completed/TTFT 配对成巡航样本；容量有界，防止长会话膨胀。
    var codexTurnOutputs: [String: Int64]?
    /// Codex：task_complete 一次只出一份样本；重复 resume 不再追加。
    var codexTurnsCompleted: Set<String>?
}

enum UsageLogParser {
    private static let wholeSeconds = Date.ISO8601FormatStyle()
    private static let fractionalSeconds = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    static func count(_ values: [String: Any], _ key: String, optional: Bool = false) throws -> Int64 {
        guard let value = values[key], !(value is NSNull) else {
            if optional { return 0 }
            throw UsageReadError.incompatible
        }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0, number.doubleValue <= 1_000_000_000_000,
              number.doubleValue.rounded() == number.doubleValue else { throw UsageReadError.incompatible }
        return number.int64Value
    }

    static func date(_ value: Any?) throws -> Date {
        if let string = value as? String {
            let format = string.contains(".") ? fractionalSeconds : wholeSeconds
            if let date = try? format.parse(string) { return date }
        }
        throw UsageReadError.incompatible
    }

    static func parse(_ data: Data, source: UsageSource, cursor: inout UsageLogCursor) throws -> UsageRecord? {
        guard let item = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw UsageReadError.incompatible
        }
        return try parse(item, source: source, cursor: &cursor)
    }

    static func parse(_ item: [String: Any], source: UsageSource, cursor: inout UsageLogCursor) throws -> UsageRecord? {
        let type = item["type"] as? String
        if source == .codex {
            let payload = item["payload"] as? [String: Any] ?? [:]
            if type == "session_meta" {
                guard let id = payload["id"] as? String else { throw UsageReadError.incompatible }
                let identity = usageHash(id)
                if let canonical = cursor.canonicalSession, identity != canonical { return nil }
                cursor.canonicalSession = identity
                cursor.session = identity
                cursor.project = UsageValue.project(payload["cwd"])
                cursor.codexContinuation = try UsageCodexMetadata.pageStartOrdinal(payload) != nil
                let parent = UsageValue.string(payload["forked_from_id"] ?? payload["parent_thread_id"] ??
                    UsageValue.at(payload, "source.subagent.thread_spawn.parent_thread_id"))
                cursor.parent = parent.map(usageHash)
                let isSubagent = payload["source"] as? String == "subagent" ||
                    UsageValue.at(payload, "source.subagent") != nil
                cursor.excluded = (parent != nil || isSubagent) && cursor.replaySkip == nil
                cursor.incomplete = cursor.incomplete || cursor.excluded
                return nil
            }
            if type == "turn_context", let model = payload["model"] as? String {
                cursor.model = String(model.prefix(160)); return nil
            }
            if type == "token_usage_record" {
                // New rollouts provide one authoritative entry per response. Their compatibility
                // counter snapshots can omit real calls, so do not add both representations.
                cursor.codexResponseUsage = true
                guard !cursor.excluded, (cursor.tokenPosition ?? 0) >= (cursor.replaySkip ?? 0) else { return nil }
                guard !cursor.session.isEmpty, let response = payload["response_id"] as? String, !response.isEmpty,
                      let usage = payload["usage"] as? [String: Any] else { throw UsageReadError.incompatible }
                let tokens = try codexCounters(usage)
                if let turn = payload["turn_id"] as? String, !turn.isEmpty {
                    var buckets = cursor.codexTurnOutputs ?? [:]
                    buckets[turn, default: 0] += tokens.output
                    if buckets.count > 512 { buckets = Dictionary(buckets.suffix(256), uniquingKeysWith: { _, new in new }) }
                    cursor.codexTurnOutputs = buckets
                }
                guard tokens.total > 0 else { return nil }
                return UsageRecord(source: source, eventID: usageHash("codex-response|\(cursor.session)|\(response)"),
                    date: try date(item["timestamp"]), model: cursor.model, tokens: tokens)
            }
            if type == "event_msg", payload["type"] as? String == "task_complete" {
                // 巡航任务完成事件由 UsageAdditionalLogs 处理（与 UsageDecoded.speed 配套发射）；
                // token 用量仍按逐次响应/快照各自处理，不改计量归属。
                return nil
            }
            guard type == "event_msg", payload["type"] as? String == "token_count" else { return nil }
            guard !cursor.excluded else { return nil }
            if payload["info"] == nil || payload["info"] is NSNull { return nil }
            guard !cursor.session.isEmpty, let info = payload["info"] as? [String: Any],
                  let usage = info["total_token_usage"] as? [String: Any] else { throw UsageReadError.incompatible }
            let tokens = try codexCounters(usage)
            let timestamp = try date(item["timestamp"])
            let previous = cursor.totals
            let firstContinuation = cursor.codexContinuation == true && (cursor.tokenPosition ?? 0) == 0
            let reasoningReset = tokens.reasoning.flatMap { current in previous.reasoning.map { current < $0 } } ?? false
            let reset = tokens.input < previous.input || tokens.output < previous.output || tokens.cacheRead < previous.cacheRead ||
                tokens.cacheWrite < previous.cacheWrite || reasoningReset
            if reset { cursor.counterEpoch = (cursor.counterEpoch ?? 0) + 1 }
            cursor.tokenPosition = (cursor.tokenPosition ?? 0) + 1
            if (cursor.tokenPosition ?? 0) <= (cursor.replaySkip ?? 0) {
                cursor.totals = tokens; return nil
            }
            if cursor.codexResponseUsage == true { cursor.totals = tokens; return nil }
            let delta: UsageTokens
            if reset || firstContinuation {
                guard let last = info["last_token_usage"] as? [String: Any] else {
                    cursor.totals = tokens; cursor.incomplete = true; return nil
                }
                delta = try codexCounters(last)
                guard delta.input <= tokens.input, delta.output <= tokens.output, delta.cacheRead <= tokens.cacheRead,
                      delta.cacheWrite <= tokens.cacheWrite else { throw UsageReadError.incompatible }
            } else {
                delta = UsageTokens(input: tokens.input - previous.input, output: tokens.output - previous.output,
                    cacheRead: tokens.cacheRead - previous.cacheRead, cacheWrite: tokens.cacheWrite - previous.cacheWrite,
                    reasoning: tokens.reasoning.flatMap { current in previous.reasoning.map { current - $0 } })
            }
            guard delta.cacheRead <= delta.input, delta.cacheWrite >= 0, delta.cacheWrite <= delta.input - delta.cacheRead,
                  (delta.reasoning ?? 0) <= delta.output else { throw UsageReadError.incompatible }
            cursor.totals = tokens
            guard delta.total > 0 else { return nil }
            let epoch = cursor.counterEpoch.map { "|\($0)" } ?? ""
            return UsageRecord(source: source,
                eventID: usageHash("\(cursor.session)|\(tokens.input)|\(tokens.output)|\(tokens.cacheRead)\(epoch)"),
                date: timestamp, model: cursor.model, tokens: delta)
        }
        if type == "session" {
            guard let id = item["id"] as? String, !id.isEmpty else { throw UsageReadError.incompatible }
            cursor.session = usageHash(id)
            return nil
        }
        guard type == "message", let message = item["message"] as? [String: Any],
              message["role"] as? String == "assistant" else { return nil }
        guard !cursor.session.isEmpty, let usage = message["usage"] as? [String: Any] else { throw UsageReadError.incompatible }
        let id = UsageValue.string(item["id"] ?? message["id"]) ?? "line-\(cursor.position ?? 0)"
        let model = UsageValue.string(message["model"] ?? message["modelId"] ?? item["model"] ?? item["modelId"]) ?? "未标注模型"
        let input = try count(usage, "input")
        let output = try count(usage, "output")
        let cacheRead = try count(usage, "cacheRead", optional: true)
        let cacheWrite = try count(usage, "cacheWrite", optional: true)
        let reasoningKey = usage["reasoning"] == nil ? "reasoningTokens" : "reasoning"
        let reasoning = try usage[reasoningKey] == nil ? nil : count(usage, reasoningKey)
        guard reasoning == nil || reasoning! <= output else { throw UsageReadError.incompatible }
        let tokens = UsageTokens(input: input + cacheRead + cacheWrite, output: output,
                                 cacheRead: cacheRead, cacheWrite: cacheWrite, reasoning: reasoning)
        return UsageRecord(source: source, eventID: usageHash(cursor.session + "|" + id), date: try UsageValue.date(item["timestamp"] ?? message["timestamp"]),
                           model: String(model.prefix(160)), tokens: tokens)
    }

    private static func codexCounters(_ value: [String: Any]) throws -> UsageTokens {
        let tokens = try UsageTokens(input: count(value, "input_tokens"), output: count(value, "output_tokens"),
            cacheRead: count(value, "cached_input_tokens", optional: true),
            cacheWrite: count(value, "cache_write_input_tokens", optional: true),
            reasoning: value["reasoning_output_tokens"] == nil || value["reasoning_output_tokens"] is NSNull ?
                nil : count(value, "reasoning_output_tokens"))
        guard tokens.cacheRead <= tokens.input, tokens.cacheWrite <= tokens.input - tokens.cacheRead,
              (tokens.reasoning ?? 0) <= tokens.output else { throw UsageReadError.incompatible }
        return tokens
    }
}
