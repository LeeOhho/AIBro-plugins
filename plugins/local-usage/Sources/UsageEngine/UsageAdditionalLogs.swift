import AIBroDomain
import Foundation

enum UsageAdditionalLogs {
    static func decode(_ object: [String: Any], source: UsageSource, cursor: inout UsageLogCursor) throws -> UsageDecoded {
        var result = UsageDecoded()
        let type = UsageValue.string(object["type"]) ?? ""
        let message = object["message"] as? [String: Any] ?? [:]
        let payload = object["payload"] as? [String: Any] ?? [:]
        let data = object["data"] as? [String: Any] ?? [:]
        if let project = UsageValue.project(object["lastCwd"] ?? object["cwd"] ?? object["directory"] ?? (object["directories"] as? [String])?.first) { cursor.project = project }
        if let id = UsageValue.string(object["sessionId"] ?? object["session_id"]) { cursor.session = usageHash(id) }
        if type == "session", let id = UsageValue.string(object["id"]) {
            cursor.session = usageHash(id)
            cursor.parent = UsageValue.string(object["parentSession"]).map(usageHash)
            cursor.inheritedCount = (object["seedLength"] as? NSNumber)?.intValue
        }
        let rawTime = object["timestamp"] ?? object["time"] ?? object["ts"] ?? object["createdAt"] ?? object["createTime"] ??
            object["created_at"] ?? message["createdAt"]
        let eventTime = try? UsageValue.date(rawTime)
        if let time = eventTime, source != .droid { cursor.lastTime = time }
        func eventID(_ identifier: Any?, suffix: String = "") -> String {
            usageHash(cursor.session + "|" + (UsageValue.string(identifier) ?? String(cursor.position ?? 0)) + "|" + suffix)
        }
        func add(_ tokens: UsageTokens, model: Any?, id: Any?, date: Date? = nil, cumulative: Bool = false) throws {
            guard let time = date ?? eventTime else { throw UsageReadError.incompatible }
            guard tokens.total > 0 else { return }
            let name = UsageValue.string(model) ?? cursor.model
            let identifier = cumulative ? usageHash(cursor.session + "|summary|" + name) : eventID(id, suffix: name)
            result.records.append(UsageRecord(source: source, eventID: identifier, date: time, model: String(name.prefix(160)),
                tokens: tokens, project: cursor.project, session: cursor.session))
        }
        func activity(_ role: UsageActivity.Role, id: Any? = nil, date: Date? = nil) {
            guard let time = date ?? eventTime, !cursor.session.isEmpty else { return }
            result.activities.append(UsageActivity(source: source, id: eventID(id, suffix: role.rawValue),
                session: cursor.session, project: cursor.project, date: time, role: role))
        }
        switch source {
        case .claudeCode:
            if type == "user" { activity(.user, id: object["uuid"]) }
            guard type == "assistant" else { return result }
            activity(.assistant, id: message["id"] ?? object["uuid"])
            guard var usage = message["usage"] as? [String: Any] else { return result }
            if let split = usage["cache_creation"] as? [String: Any] {
                let detailed = try UsageValue.count(split, "ephemeral_5m_input_tokens") + UsageValue.count(split, "ephemeral_1h_input_tokens")
                usage["cache_creation_input_tokens"] = try max(UsageValue.count(usage, "cache_creation_input_tokens"), detailed)
            }
            try add(UsageValue.tokens(usage, input: "input_tokens", output: "output_tokens", read: "cache_read_input_tokens",
                write: "cache_creation_input_tokens"), model: message["model"], id: message["id"] ?? object["uuid"])
            if !result.records.isEmpty, let id = UsageValue.string(message["id"]) {
                result.records[0].eventID = usageHash("claude|" + id)
            }
        case .gemini, .qwen:
            let role = UsageValue.string(object["type"] ?? object["role"])
            if role == "user" { activity(.user, id: object["id"] ?? object["uuid"]) }
            guard ["assistant", "gemini", "model"].contains(role ?? "") else { return result }
            activity(.assistant, id: object["id"] ?? object["uuid"])
            if let usage = object["tokens"] as? [String: Any] {
                try add(UsageValue.tokens(usage, input: "input", output: "output", read: "cached", reasoning: "thoughts", inputIncludesCache: true),
                    model: object["model"], id: object["id"] ?? object["uuid"])
            } else if let usage = object["usageMetadata"] as? [String: Any] ?? object["usage"] as? [String: Any] {
                let input = usage["promptTokenCount"] == nil ? "input_tokens" : "promptTokenCount"
                let output = usage["candidatesTokenCount"] == nil ? "output_tokens" : "candidatesTokenCount"
                try add(UsageValue.tokens(usage, input: input, output: output, read: "cachedContentTokenCount", reasoning: "thoughtsTokenCount", inputIncludesCache: true),
                    model: object["model"], id: object["id"] ?? object["uuid"])
            }
        case .copilot:
            if let project = UsageValue.project(UsageValue.at(data, "context.gitRoot") ?? UsageValue.at(data, "context.cwd")) { cursor.project = project }
            if type == "user.message" { activity(.user, id: object["id"]) }
            if type == "assistant.message" { activity(.assistant, id: object["id"]) }
            if type == "assistant.turn_start" { activity(.generationStart, id: object["id"]) }
            if type == "assistant.turn_end" { activity(.generationEnd, id: object["id"]) }
            if type == "session.shutdown", let metrics = data["modelMetrics"] as? [String: [String: Any]] {
                for (model, metric) in metrics {
                    guard let usage = metric["usage"] as? [String: Any] else { continue }
                    try add(UsageValue.tokens(usage, input: "inputTokens", output: "outputTokens", read: "cacheReadTokens",
                        write: "cacheWriteTokens", inputIncludesCache: true), model: model, id: nil, cumulative: true)
                }
            }
        case .grok:
            if type == "turn_started" { activity(.generationStart, id: object["turnId"] ?? object["id"]) }
            if type == "turn_ended" { activity(.generationEnd, id: object["turnId"] ?? object["id"]) }
            guard let update = UsageValue.at(object, "params.update") as? [String: Any] else { return result }
            let kind = update["sessionUpdate"] as? String
            if kind == "user_message_chunk" { activity(.user, id: object["id"]) }
            if kind == "agent_message_chunk" { activity(.assistant, id: object["id"]) }
            guard kind == "turn_completed", let usage = update["usage"] as? [String: Any] else { return result }
            let models = usage["modelUsage"] as? [String: [String: Any]] ?? [cursor.model: usage]
            for (model, values) in models {
                try add(UsageValue.tokens(values, input: "inputTokens", output: "outputTokens", read: "cachedReadTokens",
                    reasoning: "reasoningTokens", inputIncludesCache: true), model: model, id: update["turnId"] ?? object["id"])
            }
        case .kimi:
            let envelope = object["message"] as? [String: Any] ?? object
            let legacyPayload = envelope["payload"] as? [String: Any] ?? payload
            let eventType = envelope["type"] as? String ?? type
            if type == "turn.prompt" || eventType == "TurnBegin" { activity(.user, id: object["id"]) }
            if type == "usage.record", let usage = object["usage"] as? [String: Any] {
                try add(UsageValue.tokens(usage, input: "inputOther", output: "output", read: "inputCacheRead", write: "inputCacheCreation"),
                    model: object["model"], id: object["id"])
                activity(.assistant, id: object["id"])
            } else if eventType == "StatusUpdate", let usage = legacyPayload["token_usage"] as? [String: Any] {
                try add(UsageValue.tokens(usage, input: "input_other", output: "output", read: "input_cache_read", write: "input_cache_creation"),
                    model: legacyPayload["model"], id: legacyPayload["message_id"])
                activity(.assistant, id: legacyPayload["message_id"])
            }
        case .dsh:
            if type == "step/start" {
                // 记住最近的 step/start 时刻；同名 turn+step 的 assistant/message 才能据此配对 TTFT。
                if let time = eventTime, let turn = UsageValue.string(data["turn"]), let step = UsageValue.string(data["step"]) {
                    cursor.dshStepKey = turn + "|" + step
                    cursor.dshStepTimeMilliseconds = Int64(time.timeIntervalSince1970 * 1_000)
                }
                return result
            }
            if type == "user/message" { activity(.user, id: object["seq"]) }
            guard type == "assistant/message" else { return result }
            activity(.assistant, id: object["seq"])
            if let usage = data["usage"] as? [String: Any] {
                let tokens = try UsageValue.tokens(usage, input: "inputTokens", output: "outputTokens", read: "cacheReadTokens",
                    write: "cacheWriteTokens", reasoning: "reasoningTokens")
                try add(tokens, model: UsageValue.at(data, "message.source.model"), id: object["seq"])
                // 速度只跟明确的 step 计量绑定：取消/中断的步、无内嵌流或无法定位首 token 的步不计，
                // decode 为 0 或没有输出 token 的记录也不是速度样本。
                let cancelled = data["interrupted"] as? Bool == true
                if !cancelled, let time = eventTime, tokens.output > 0,
                   let firstToken = UsageDSHFormat.streamFirstTokenMilliseconds(data["stream"] as? [[String: Any]] ?? []) {
                    let completedMs = Int64(time.timeIntervalSince1970 * 1_000)
                    let decode = completedMs - firstToken
                    guard decode > 0 else { return result }
                    let turnStep = [UsageValue.string(data["turn"]), UsageValue.string(data["step"])].compactMap { $0 }.joined(separator: "|")
                    let ttft: Int64? = (!turnStep.isEmpty && cursor.dshStepKey == turnStep ? cursor.dshStepTimeMilliseconds : nil)
                        .map { max(0, firstToken - $0) }
                    let model = UsageValue.string(UsageValue.at(data, "message.source.model")) ?? cursor.model
                    result.speed.append(UsageSpeedRow(
                        id: usageHash("dsh-speed|" + cursor.session + "|" + turnStep),
                        source: source, date: time, model: String(model.prefix(160)), session: cursor.session.isEmpty ? nil : cursor.session,
                        outputTokens: tokens.output, decodeMilliseconds: decode, firstTokenMilliseconds: ttft))
                }
            }
        case .cline, .roo:
            if type == "ask" || (type == "say" && object["say"] as? String == "user_feedback") { activity(.user, id: object["ts"]) }
            guard type == "say", object["say"] as? String == "api_req_started",
                let raw = object["text"] as? String,
                let usage = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any] else { return result }
            try add(UsageValue.tokens(usage, input: "tokensIn", output: "tokensOut", read: "cacheReads", write: "cacheWrites"),
                model: usage["model"], id: object["ts"])
            activity(.assistant, id: object["ts"])
        case .workbuddy:
            let role = UsageValue.string(object["role"] ?? message["role"])
            if role == "user" { activity(.user, id: object["id"]) }
            let status = UsageValue.string(object["status"] ?? message["status"] ?? object["state"]) ?? ""
            guard (type == "function_call") || (type == "message" && ["completed", "complete", "success"].contains(status)) else { return result }
            let provider = object["providerData"] as? [String: Any] ?? [:]
            guard let usage = provider["usage"] as? [String: Any] ?? message["usage"] as? [String: Any] ?? provider["rawUsage"] as? [String: Any] else { return result }
            let raw = provider["rawUsage"] as? [String: Any] ?? [:]
            func detail(_ value: Any?, _ keys: [String]) -> Any? {
                let items = (value as? [[String: Any]]) ?? (value as? [String: Any]).map { [$0] } ?? []
                for item in items { for key in keys { if let value = item[key] { return value } } }
                return nil
            }
            var normalized = usage
            normalized["i"] = usage["inputTokens"] ?? usage["input_tokens"] ?? usage["prompt_tokens"] ?? raw["prompt_tokens"]
            normalized["o"] = usage["outputTokens"] ?? usage["output_tokens"] ?? usage["completion_tokens"] ?? raw["completion_tokens"]
            normalized["r"] = detail(usage["input_details"] ?? usage["inputDetails"] ?? usage["inputTokensDetails"] ?? usage["prompt_tokens_details"] ??
                raw["prompt_tokens_details"], ["cached_tokens", "cachedTokens"]) ??
                usage["cachedInputTokens"] ?? usage["cacheReadInputTokens"] ?? usage["cache_read_input_tokens"] ??
                usage["prompt_cache_hit_tokens"] ?? raw["prompt_cache_hit_tokens"] ?? raw["cache_read_input_tokens"]
            normalized["t"] = detail(usage["output_details"] ?? usage["outputDetails"] ?? usage["outputTokensDetails"] ?? usage["completion_tokens_details"] ??
                raw["completion_tokens_details"], ["reasoning_tokens", "reasoningTokens"]) ??
                usage["reasoningOutputTokens"] ?? usage["reasoningTokens"] ?? usage["reasoning_tokens"] ??
                usage["completion_thinking_tokens"] ?? raw["completion_thinking_tokens"]
            if raw["prompt_cache_miss_tokens"] != nil {
                normalized["i"] = try UsageValue.count(raw, "prompt_cache_miss_tokens") + UsageValue.count(normalized, "r")
            }
            let time = try UsageValue.date(object["completedAt"] ?? object["completed_at"] ?? rawTime)
            // Some WorkBuddy providers report reasoning separately. Only add it when the
            // provider's explicit total reconciles exactly, never from the relative sizes.
            let input = try UsageValue.count(normalized, "i")
            let output = try UsageValue.count(normalized, "o")
            let reasoning = try UsageValue.count(normalized, "t")
            let totals = [usage["totalTokens"], usage["total_tokens"], raw["total_tokens"]]
                .compactMap { $0 }.filter { !($0 is NSNull) }
            let known = ["i","o"].allSatisfy { normalized[$0] != nil && !(normalized[$0] is NSNull) }
            let separate = known && reasoning > 0 && !totals.isEmpty && totals.allSatisfy {
                (try? UsageValue.count(["total":$0], "total", required:true)) == input + output + reasoning
            }
            try add(UsageValue.tokens(normalized, input: "i", output: "o", read: "r", reasoning: "t",
                                     inputIncludesCache: true, outputIncludesReasoning: !separate),
                model: provider["requestModelId"] ?? object["requestModelName"] ?? provider["model"], id: object["id"], date: time)
            activity(.assistant, id: object["id"], date: time)
        case .trae:
            if object["agent_start"] != nil { activity(.user, id: object["id"], date: try? UsageValue.date(object["created_at"])) }
            if object["agent_end"] != nil { activity(.assistant, id: object["id"], date: try? UsageValue.date(object["created_at"])) }
            guard let tags = object["tags"] as? [[String: Any]] else { return result }
            var fields: [String: Any] = [:]
            for tag in tags { if let key = tag["key"] as? String { fields[key] = tag["value"] } }
            let category = fields["span.category"] as? String ?? ""
            let selected = cursor.traceCategory ?? "primary"
            guard selected == "primary" ? ["model.stream.eino", "model.generate"].contains(category) : category == selected else { return result }
            let time = try UsageValue.date(object["startTime"], scale: 1_000_000)
            try add(UsageValue.tokens(fields, input: "usage.input_tokens", output: "usage.output_tokens", read: "usage.cache_read_tokens",
                reasoning: "usage.reasoning_tokens", outputIncludesReasoning: false),
                model: fields["model.name"] ?? fields["semantic.name"], id: object["spanID"] ?? object["startTime"], date: time)
        case .amp:
            if type == "amp_message", let role = UsageActivity.Role(rawValue: object["role"] as? String ?? ""), [.user, .assistant].contains(role) {
                activity(role, id: object["id"])
            }
            if type == "amp_usage", let usage = object["usage"] as? [String: Any] {
                try add(UsageValue.tokens(usage, input: usage["inputTokens"] == nil ? "input" : "inputTokens",
                    output: usage["outputTokens"] == nil ? "output" : "outputTokens", read: "cacheReadInputTokens",
                    write: "cacheCreationInputTokens"), model: object["model"], id: object["id"])
            }
        case .opencode:
            let role = object["role"] as? String ?? ""
            let time = try? UsageValue.date(UsageValue.at(object, "time.created"))
            if let path = UsageValue.project(UsageValue.at(object, "path.root") ?? UsageValue.at(object, "path.cwd")) { cursor.project = path }
            if let session = UsageValue.string(object["sessionID"]) { cursor.session = usageHash(session) }
            if let activityRole = UsageActivity.Role(rawValue: role), [.user, .assistant].contains(activityRole) {
                activity(activityRole, id: object["id"], date: time)
            }
            if role == "assistant", let usage = object["tokens"] as? [String: Any] {
                try add(UsageLedgerSchema.tokens(usage, source: .opencode), model: object["modelID"], id: object["id"], date: time)
                if !result.records.isEmpty, let id = UsageValue.string(object["id"]) {
                    result.records[0].eventID = usageHash("opencode||" + id)
                }
            }
        case .droid:
            if type == "session_start" {
                if let calling = UsageValue.string(object["callingSessionId"]), !calling.isEmpty {
                    cursor.session = usageHash(calling)
                }
                if let forked = UsageValue.string(object["forkedAtMessageId"]), !forked.isEmpty {
                    cursor.droidForkUntil = forked
                }
                return result
            }
            if type == "message" {
                if let forkUntil = cursor.droidForkUntil {
                    if UsageValue.string(object["id"]) == forkUntil {
                        cursor.droidForkUntil = nil
                    }
                    return result
                }
                if let time = eventTime {
                    if cursor.firstTime == nil { cursor.firstTime = time }
                    if let prev = cursor.lastTime {
                        if time > prev { cursor.lastTime = time }
                    } else {
                        cursor.lastTime = time
                    }
                }
                if let role = UsageActivity.Role(rawValue: message["role"] as? String ?? ""), [.user, .assistant].contains(role) {
                    activity(role, id: object["id"])
                }
            }
        case .pi, .omp, .craftAgent, .openclaw:
            if type == "message", message["role"] as? String == "user" { activity(.user, id: object["id"]) }
            if type == "message", message["role"] as? String == "assistant" { activity(.assistant, id: object["id"]) }
            if var record = try UsageLogParser.parse(object, source: source, cursor: &cursor) {
                record.project = cursor.project; record.session = cursor.session; result.records.append(record)
                // Magpie `calls_pi.go`: omp / pi record explicit `ttft` and `duration`/`durationMs` (ms) on assistant messages.
                if type == "message", message["role"] as? String == "assistant", record.tokens.output > 0,
                   let ttftNum = (message["ttft"] as? NSNumber)?.doubleValue, ttftNum.isFinite, ttftNum > 0 {
                    let durMs = max(
                        (message["durationMs"] as? NSNumber)?.doubleValue ?? 0,
                        (message["duration"] as? NSNumber)?.doubleValue ?? 0
                    )
                    if durMs.isFinite, durMs > ttftNum {
                        let ttftMs = max(Int64(1), Int64(ttftNum.rounded()))
                        let decodeMs = max(Int64(1), Int64((durMs - ttftNum).rounded()))
                        result.speed.append(UsageSpeedRow(
                            id: usageHash("pi-speed|" + record.eventID),
                            source: source,
                            date: record.date,
                            model: record.model,
                            session: cursor.session.isEmpty ? nil : cursor.session,
                            outputTokens: record.tokens.output,
                            decodeMilliseconds: decodeMs,
                            firstTokenMilliseconds: ttftMs
                        ))
                    }
                }
            }
        case .codex:
            if type == "event_msg", !cursor.excluded, (cursor.tokenPosition ?? 0) >= (cursor.replaySkip ?? 0) {
                if payload["type"] as? String == "user_message" { activity(.user, id: object["timestamp"]) }
                if payload["type"] as? String == "agent_message" { activity(.assistant, id: object["timestamp"]) }
                if payload["type"] as? String == "task_complete" {
                    // Codex 巡航：任务级（可能含多次模型调用+工具等待）的吞吐，单点 decode 已另有来源。
                    // started_at/completed_at 是**秒**戳而 duration_ms 是毫秒；优先取 duration_ms，
                    // 只在没有时才用秒差×1000 补齐；避免把两套刻度混作一减。
                    if let turnId = UsageValue.string(payload["turn_id"]) ?? UsageValue.string(payload["root_turn_id"]),
                       let ttftMs = UsageValue.string(payload["time_to_first_token_ms"]).flatMap(Int64.init),
                       let time = eventTime {
                        let durationMs: Int64?
                        if let explicit = UsageValue.string(payload["duration_ms"]).flatMap(Int64.init) {
                            durationMs = explicit
                        } else if let completedAt = UsageValue.string(payload["completed_at"]).flatMap(Int64.init),
                                  let startedAt = UsageValue.string(payload["started_at"]).flatMap(Int64.init) {
                            durationMs = (completedAt - startedAt) * 1_000
                        } else { durationMs = nil }
                        let output = cursor.codexTurnOutputs?[turnId] ?? 0
                        let already = cursor.codexTurnsCompleted?.contains(turnId) == true
                        if let durationMs {
                            let decode = durationMs - max(0, ttftMs)
                            if output > 0, decode > 0, !already {
                                cursor.codexTurnsCompleted = (cursor.codexTurnsCompleted ?? []).union([turnId])
                                result.speed.append(UsageSpeedRow(
                                    id: usageHash("codex-cruise|" + cursor.session + "|" + turnId),
                                    source: source, date: time, model: cursor.model, session: cursor.session.isEmpty ? nil : cursor.session,
                                    outputTokens: output, decodeMilliseconds: decode, firstTokenMilliseconds: max(0, ttftMs)))
                            }
                        }
                        cursor.codexTurnOutputs?.removeValue(forKey: turnId)
                    }
                }
            }
            if var record = try UsageLogParser.parse(object, source: source, cursor: &cursor) {
                record.project = cursor.project; record.session = cursor.session; result.records.append(record)
            }
        default: break
        }
        return result
    }
}
