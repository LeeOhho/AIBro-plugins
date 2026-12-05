import Foundation

/// Bounded, in-memory projection for a JSONL record spanning read batches. Only
/// accounting fields survive; arbitrarily large message/tool bodies are scanned
/// without buffering. The durable cursor stays at the start until LF commits it.
struct UsageJSONProjection {
    private struct Frame {
        var object: Bool
        var emit: Bool
        var allKeys: Bool
        var key = ""
        var phase = 0 // object: key, colon, value, separator; array: value, separator
        var count = 0
    }
    private static let keys: Set<String> = [
        "type", "role", "id", "uuid", "sessionId", "session_id", "sessionID", "parentSession", "seedLength", "inherited",
        "timestamp", "time", "ts", "createdAt", "createTime", "created_at", "created", "completedAt", "completed_at",
        "cwd", "directory", "directories", "gitRoot", "root", "path", "context", "model", "modelId", "modelID",
        "model_name", "requestModelId", "requestModelName", "status", "state", "message", "payload", "data", "params",
        "update", "sessionUpdate", "turnId", "message_id", "seq", "providerData", "source", "info", "subagent",
        "thread_spawn", "parent_thread_id", "forked_from_id", "usage", "rawUsage", "usageMetadata", "tokens", "token_usage",
        "total_token_usage", "last_token_usage", "modelMetrics", "modelUsage", "say", "agent_start", "agent_end",
        "tags", "key", "value", "startTime", "spanID", "commandName", "output", "usageBreakdownList", "usageBreakdowns",
        "resourceType", "unit", "currentUsageWithPrecision", "currentUsage", "freeTrialInfo", "freeTrialUsage",
        "nextDateReset", "resetDate", "history_mode", "history_base", "thread_id", "end_ordinal_exclusive", "response_id"
    ]
    private static let metricObjects: Set<String> = ["usage", "rawUsage", "usageMetadata", "tokens", "token_usage", "total_token_usage", "last_token_usage"]
    private var frames: [Frame] = []
    private var output = Data()
    private var token = Data()
    private var inString = false
    private var escape = false
    private var keyString = false
    private var scalar = false
    private var emitToken = false
    private var started = false
    private var invalid = false
    private let retainText: Bool
    init(retainText: Bool = false) { self.retainText = retainText }
    var bufferedBytes: Int { output.count + token.count }

    mutating func append(_ data: Data) {
        guard !invalid else { return }
        data.withUnsafeBytes { bytes in
            for byte in bytes {
                if inString {
                    if keyString {
                        if token.count < 4096 { token.append(byte) } else { invalid = true; break }
                    } else if emitToken { write(byte) }
                    if escape { escape = false }
                    else if byte == 92 { escape = true }
                    else if byte == 34 {
                        inString = false
                        if keyString {
                            guard let key = try? JSONSerialization.jsonObject(with: token, options: .fragmentsAllowed) as? String,
                                  !frames.isEmpty else { invalid = true; break }
                            frames[frames.count - 1].key = key
                            frames[frames.count - 1].phase = 1
                            token.removeAll(keepingCapacity: true)
                        }
                    }
                    if invalid { break }
                    continue
                }
                if scalar {
                    if ![UInt8(9), 10, 13, 32, 44, 125, 93].contains(byte) {
                        if emitToken { write(byte) }
                        continue
                    }
                    scalar = false
                }
                if [UInt8(9), 10, 13, 32].contains(byte) { continue }
                if byte == 125 || byte == 93 {
                    guard let frame = frames.popLast(), frame.object == (byte == 125),
                          frame.object ? [0, 3].contains(frame.phase) : [0, 1].contains(frame.phase) else { invalid = true; break }
                    if frame.emit { write(byte) }
                    continue
                }
                if let frame = frames.last {
                    if frame.object && frame.phase == 0 {
                        guard byte == 34 else { invalid = true; break }
                        keyString = true; inString = true; token = Data([34]); continue
                    }
                    if frame.object && frame.phase == 1 {
                        guard byte == 58 else { invalid = true; break }
                        frames[frames.count - 1].phase = 2; continue
                    }
                    if frame.object ? frame.phase == 3 : frame.phase == 1 {
                        guard byte == 44 else { invalid = true; break }
                        frames[frames.count - 1].phase = 0; continue
                    }
                } else if started { invalid = true; break }

                var emit = true, allKeys = false
                if var parent = frames.popLast() {
                    let dynamicModel = parent.key == "modelMetrics" || parent.key == "modelUsage"
                    emit = parent.emit && (!parent.object || parent.allKeys || Self.keys.contains(parent.key) || (retainText && parent.key == "text"))
                    allKeys = parent.allKeys || Self.metricObjects.contains(parent.key) || dynamicModel
                    if emit {
                        if parent.count > 0 { write(44) }
                        if parent.object {
                            if let key = try? JSONSerialization.data(withJSONObject: parent.key, options: .fragmentsAllowed) { write(key) }
                            else { invalid = true; break }
                            write(58)
                        }
                        parent.count += 1
                    }
                    parent.phase = parent.object ? 3 : 1
                    frames.append(parent)
                } else { started = true }
                emitToken = emit
                if byte == 123 || byte == 91 {
                    guard frames.count < 128 else { invalid = true; break }
                    if emit { write(byte) }
                    frames.append(Frame(object: byte == 123, emit: emit, allKeys: allKeys))
                } else if byte == 34 {
                    keyString = false; inString = true
                    if emit { write(byte) }
                } else {
                    scalar = true
                    if emit { write(byte) }
                }
                if invalid { break }
            }
        }
    }

    func finish() throws -> Data {
        guard !invalid, started, frames.isEmpty, !inString else { throw UsageReadError.incompatible }
        _ = try JSONSerialization.jsonObject(with: output)
        return output
    }

    private mutating func write(_ byte: UInt8) {
        if output.count < 262_144 { output.append(byte) } else { invalid = true }
    }
    private mutating func write(_ data: Data) {
        if output.count + data.count <= 262_144 { output.append(data) } else { invalid = true }
    }
}

struct UsagePartialLog {
    var projection: UsageJSONProjection
    var prefix: Data
    var start: UInt64
    var readOffset: UInt64
    var boundary: String
    var signature: String
    var layer: String
    var waitingForAppend = false
}
