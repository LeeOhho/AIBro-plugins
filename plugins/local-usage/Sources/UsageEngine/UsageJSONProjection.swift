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
        "cwd", "lastCwd", "directory", "directories", "gitRoot", "root", "path", "context", "model", "modelId", "modelID", "provider",
        "model_name", "requestModelId", "requestModelName", "status", "state", "message", "payload", "data", "params",
        "update", "sessionUpdate", "turnId", "message_id", "seq", "providerData", "source", "info", "subagent",
        "thread_spawn", "parent_thread_id", "forked_from_id", "callingSessionId", "forkedAtMessageId", "durationMs", "duration", "ttft",
        "usage", "rawUsage", "usageMetadata", "tokens", "token_usage",
        "total_token_usage", "last_token_usage", "modelMetrics", "modelUsage", "say", "agent_start", "agent_end",
        "tags", "key", "value", "startTime", "spanID", "commandName", "output", "usageBreakdownList", "usageBreakdowns",
        "resourceType", "unit", "currentUsageWithPrecision", "currentUsage", "freeTrialInfo", "freeTrialUsage",
        "nextDateReset", "resetDate", "history_mode", "history_base", "thread_id", "end_ordinal_exclusive", "response_id",
        "turn", "step", "interrupted", "stream", "time0", "dt", "texts", "args", "name", "chunk",
    ]
    private static let metricObjects: Set<String> = ["usage", "rawUsage", "usageMetadata", "tokens", "token_usage", "total_token_usage", "last_token_usage", "stream"]
    private var frames: [Frame] = []
    private var output = Data()
    private var token = Data()
    private var inString = false
    private var escape = false
    private var keyString = false
    private var keyHasEscape = false
    private var scalar = false
    private var emitToken = false
    private var started = false
    private var invalid = false
    private let retainText: Bool
    init(retainText: Bool = false) {
        self.retainText = retainText
        frames.reserveCapacity(16)
        output.reserveCapacity(1024)
        token.reserveCapacity(64)
    }
    var bufferedBytes: Int { output.count + token.count }

    @inline(__always)
    private static func isWS(_ b: UInt8) -> Bool {
        b == 32 || b == 9 || b == 10 || b == 13
    }

    @inline(__always)
    private static func isScalarStop(_ b: UInt8) -> Bool {
        b == 32 || b == 9 || b == 10 || b == 13 || b == 44 || b == 125 || b == 93
    }

    mutating func append(_ data: Data) {
        data.withUnsafeBytes { append($0) }
    }

    mutating func append(_ raw: UnsafeRawBufferPointer) {
        guard !invalid, let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
        let count = raw.count
        var i = 0
        while i < count {
            let byte = base[i]
            i += 1
            if inString {
                if keyString {
                    if token.count < 4096 { token.append(byte) } else { invalid = true; break }
                } else if emitToken {
                    write(byte)
                } else if !escape {
                    // Fast skip inside non-emitted string bodies (e.g. huge tool outputs / thinking text)
                    if byte == 34 {
                        inString = false
                        continue
                    } else if byte == 92 {
                        escape = true
                        continue
                    }
                    while i < count {
                        let b = base[i]
                        if b == 34 || b == 92 { break }
                        i += 1
                    }
                    continue
                }
                if escape { escape = false }
                else if byte == 92 {
                    escape = true
                    if keyString { keyHasEscape = true }
                } else if byte == 34 {
                    inString = false
                    if keyString {
                        let key: String
                        if !keyHasEscape, token.count >= 2 {
                            key = token.withUnsafeBytes { buf -> String in
                                let ptr = buf.baseAddress!.assumingMemoryBound(to: UInt8.self)
                                return String(decoding: UnsafeBufferPointer(start: ptr.advanced(by: 1), count: buf.count - 2), as: UTF8.self)
                            }
                        } else if let decoded = try? JSONSerialization.jsonObject(with: token, options: .fragmentsAllowed) as? String {
                            key = decoded
                        } else {
                            invalid = true; break
                        }
                        guard !frames.isEmpty else { invalid = true; break }
                        frames[frames.count - 1].key = key
                        frames[frames.count - 1].phase = 1
                        token.removeAll(keepingCapacity: true)
                    }
                }
                if invalid { break }
                continue
            }
            if scalar {
                if !Self.isScalarStop(byte) {
                    if emitToken { write(byte) }
                    continue
                }
                scalar = false
            }
            if Self.isWS(byte) { continue }
            if byte == 125 || byte == 93 {
                guard let frame = frames.popLast(), frame.object == (byte == 125),
                      frame.object ? (frame.phase == 0 || frame.phase == 3) : (frame.phase == 0 || frame.phase == 1) else { invalid = true; break }
                if frame.emit { write(byte) }
                continue
            }
            if let frame = frames.last {
                if frame.object && frame.phase == 0 {
                    guard byte == 34 else { invalid = true; break }
                    keyString = true; keyHasEscape = false; inString = true
                    token.removeAll(keepingCapacity: true); token.append(34)
                    continue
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
                        writeEscapedKey(parent.key)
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

    func finish() throws -> Data {
        guard !invalid, started, frames.isEmpty, !inString else { throw UsageReadError.incompatible }
        _ = try JSONSerialization.jsonObject(with: output)
        return output
    }

    private mutating func writeEscapedKey(_ key: String) {
        let isSimpleASCII = key.utf8.allSatisfy { $0 >= 32 && $0 < 127 && $0 != 34 && $0 != 92 }
        if isSimpleASCII {
            write(34)
            key.utf8.withContiguousStorageIfAvailable { ptr in
                if output.count + ptr.count <= 262_144 {
                    output.append(ptr.baseAddress!, count: ptr.count)
                } else {
                    invalid = true
                }
            } ?? write(Data(key.utf8))
            write(34)
        } else if let data = try? JSONSerialization.data(withJSONObject: key, options: .fragmentsAllowed) {
            write(data)
        } else {
            invalid = true
        }
    }

    @inline(__always)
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
