import AIBroDomain
import Darwin
import Foundation

enum UsageJSONLines {
    /// Foundation Data indexing per byte is costly on multi-GB rollouts. Find only line boundaries.
    static func ranges(_ data: Data) -> [Range<Int>] {
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return [] }
            var start = 0, result: [Range<Int>] = []
            result.reserveCapacity(max(16, buffer.count / 1024))
            while start < buffer.count, let newline = memchr(base.advanced(by: start), 10, buffer.count - start) {
                let end = base.distance(to: newline)
                result.append(start..<end)
                start = end + 1
            }
            return result
        }
    }

    /// Zero-copy streaming iteration over newline-delimited slices in a buffer; returns bytes consumed.
    @inline(__always)
    static func forEachLine(in data: Data, _ body: (UnsafeRawBufferPointer) throws -> Void) rethrows -> Int {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return 0 }
            let count = buffer.count
            var start = 0
            while start < count, let newline = memchr(base.advanced(by: start), 10, count - start) {
                let end = base.distance(to: newline)
                try body(UnsafeRawBufferPointer(start: base.advanced(by: start), count: end - start))
                start = end + 1
            }
            return start
        }
    }
}

/// Projects the known Codex envelope before decoding JSON. Tool output and message bodies
/// are never materialized as Swift objects, and unrelated response items are skipped early
/// in a single zero-copy pass over raw UTF-8 bytes.
enum UsageCodexMetadata {
    /// Paginated rollouts are successive parts of one thread, not competing full copies.
    static func pageStartOrdinal(_ payload: [String: Any]) throws -> Int64? {
        guard let value = payload["history_base"], !(value is NSNull) else { return nil }
        guard payload["history_mode"] as? String == "paginated",
              let base = value as? [String: Any],
              let thread = base["thread_id"] as? String, !thread.isEmpty else { throw UsageReadError.incompatible }
        return try UsageLogParser.count(base, "end_ordinal_exclusive")
    }

    /// A positive match is safe even if the rest of this JSONL record is not in the current batch.
    static func ignores(_ data: Data) -> Bool {
        data.withUnsafeBytes { ignores($0) }
    }

    static func ignores(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count > 0 else { return false }
        if fastRejectEnvelope(base: base, count: bytes.count) { return true }
        var reader = Reader(base: base, count: bytes.count)
        return (try? reader.checkIgnored()) ?? false
    }

    static func decode(_ data: Data) throws -> [String: Any]? {
        try data.withUnsafeBytes { try decode($0) }
    }

    static func decode(_ bytes: UnsafeRawBufferPointer) throws -> [String: Any]? {
        guard let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count > 0 else {
            throw UsageReadError.incompatible
        }
        // Magpie-inspired zero-allocation head fast-reject:
        // Codex rollouts write `{"timestamp":"...","type":"...","payload":{"type":"...",...}}`
        // or `{"type":"...","payload":{"type":"...",...}}`.
        if fastRejectEnvelope(base: base, count: bytes.count) {
            return nil
        }
        var reader = Reader(base: base, count: bytes.count)
        return try reader.decodeEnvelope()
    }

    /// Mathematically exact, zero-allocation prefix check for canonical Codex JSONL lines.
    /// Only returns true when top-level `"type"` (and for `"event_msg"`, `"payload":{"type":"..."`)
    /// is parsed directly from the object start with zero ambiguity and is not an accounting type.
    @inline(__always)
    private static func fastRejectEnvelope(base: UnsafePointer<UInt8>, count: Int) -> Bool {
        guard count >= 14, base[0] == 123 else { return false } // '{'
        var pos = 1
        // Optional leading `"timestamp":"<unescaped>",`
        if count >= 28 && memcmp(base.advanced(by: 1), "\"timestamp\":\"", 13) == 0 {
            var q = 14
            let limit = min(count, 64)
            while q < limit {
                let b = base[q]
                if b == 34 { break }
                if b == 92 || b < 32 { return false }
                q += 1
            }
            guard q < limit, base[q] == 34, q + 1 < count, base[q + 1] == 44 else { return false }
            pos = q + 2
        }
        // Must immediately see `"type":"`
        guard pos + 8 < count, memcmp(base.advanced(by: pos), "\"type\":\"", 8) == 0 else { return false }
        let valStart = pos + 8
        let valLimit = min(count, valStart + 64)
        var valEnd = valStart
        while valEnd < valLimit {
            let b = base[valEnd]
            if b == 34 { break }
            if b == 92 || b < 32 { return false }
            valEnd += 1
        }
        guard valEnd < valLimit, base[valEnd] == 34 else { return false }
        let valLen = valEnd - valStart

        if valLen == 13 && memcmp(base.advanced(by: valStart), "response_item", 13) == 0 { return true }
        if valLen == 9 && memcmp(base.advanced(by: valStart), "compacted", 9) == 0 { return true }
        if valLen == 9 && memcmp(base.advanced(by: valStart), "event_msg", 9) == 0 {
            // Check immediate `,"payload":{"type":"`
            let pKeyPos = valEnd + 1
            guard pKeyPos + 20 < count, memcmp(base.advanced(by: pKeyPos), ",\"payload\":{\"type\":\"", 20) == 0 else {
                return false
            }
            let pStart = pKeyPos + 20
            let pLimit = min(count, pStart + 64)
            var pEnd = pStart
            while pEnd < pLimit {
                let b = base[pEnd]
                if b == 34 { break }
                if b == 92 || b < 32 { return false }
                pEnd += 1
            }
            guard pEnd < pLimit, base[pEnd] == 34 else { return false }
            let pLen = pEnd - pStart
            if (pLen == 11 && memcmp(base.advanced(by: pStart), "token_count", 11) == 0)
                || (pLen == 12 && memcmp(base.advanced(by: pStart), "user_message", 12) == 0)
                || (pLen == 13 && memcmp(base.advanced(by: pStart), "agent_message", 13) == 0)
                || (pLen == 13 && memcmp(base.advanced(by: pStart), "task_complete", 13) == 0) {
                return false
            }
            return true
        }
        if (valLen == 12 && memcmp(base.advanced(by: valStart), "session_meta", 12) == 0)
            || (valLen == 12 && memcmp(base.advanced(by: valStart), "turn_context", 12) == 0)
            || (valLen == 18 && memcmp(base.advanced(by: valStart), "token_usage_record", 18) == 0) {
            return false
        }
        return true
    }

    /// Fast single-pass extractor for Codex `replayTokens` (only `token_count` events with `total_token_usage`).
    static func decodeReplayTokenCount(_ bytes: UnsafeRawBufferPointer) -> [String: Any]? {
        guard let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count > 0 else { return nil }
        var reader = Reader(base: base, count: bytes.count)
        return try? reader.decodeReplayTokenCount()
    }

    private enum TopKey {
        case type, timestamp, payload, other
    }

    private enum PayloadKey {
        case type, id, model, cwd, timestamp, source, forkedFromID, parentThreadID, info
        case historyMode, historyBase, responseID, usage
        case turnID, startedAt, completedAt, durationMS, timeToFirstTokenMS, rootTurnID
        case other

        var name: String {
            switch self {
            case .type: "type"
            case .id: "id"
            case .model: "model"
            case .cwd: "cwd"
            case .timestamp: "timestamp"
            case .source: "source"
            case .forkedFromID: "forked_from_id"
            case .parentThreadID: "parent_thread_id"
            case .info: "info"
            case .historyMode: "history_mode"
            case .historyBase: "history_base"
            case .responseID: "response_id"
            case .usage: "usage"
            case .turnID: "turn_id"
            case .startedAt: "started_at"
            case .completedAt: "completed_at"
            case .durationMS: "duration_ms"
            case .timeToFirstTokenMS: "time_to_first_token_ms"
            case .rootTurnID: "root_turn_id"
            case .other: ""
            }
        }
    }

    private static let payloadKeySet: Set<String> = [
        "type", "id", "model", "cwd", "timestamp", "source", "forked_from_id", "parent_thread_id", "info",
        "history_mode", "history_base", "response_id", "usage",
        "turn_id", "started_at", "completed_at", "duration_ms", "time_to_first_token_ms", "root_turn_id",
    ]

    private struct Reader {
        let base: UnsafePointer<UInt8>
        let count: Int
        var index = 0

        @inline(__always)
        private static func isWS(_ b: UInt8) -> Bool {
            b == 32 || b == 9 || b == 10 || b == 13
        }

        @inline(__always)
        private static func isScalarStop(_ b: UInt8) -> Bool {
            b == 32 || b == 9 || b == 10 || b == 13 || b == 44 || b == 125 || b == 93
        }

        @inline(__always)
        mutating func whitespace() {
            while index < count && Self.isWS(base[index]) { index += 1 }
        }

        @inline(__always)
        mutating func string() throws -> (range: Range<Int>, hasEscape: Bool) {
            let start = index
            guard index < count, base[index] == 34 else { throw UsageReadError.incompatible }
            index += 1
            var hasEscape = false
            while index < count {
                let byte = base[index]
                index += 1
                if byte == 34 { return (start..<index, hasEscape) }
                if byte == 92 {
                    hasEscape = true
                    guard index < count else { throw UsageReadError.incompatible }
                    index += 1
                } else if byte < 32 {
                    throw UsageReadError.incompatible
                }
            }
            throw UsageReadError.incompatible
        }

        /// Fast skip over an ignored JSON string without checking intermediate ASCII beyond quote/escape.
        @inline(__always)
        mutating func skipString() throws {
            guard index < count, base[index] == 34 else { throw UsageReadError.incompatible }
            index += 1
            while index < count {
                let byte = base[index]
                index += 1
                if byte == 34 { return }
                if byte == 92 {
                    guard index < count else { throw UsageReadError.incompatible }
                    index += 1
                } else if byte < 32 {
                    throw UsageReadError.incompatible
                }
            }
            throw UsageReadError.incompatible
        }

        mutating func value() throws -> Range<Int> {
            whitespace()
            let start = index
            guard index < count else { throw UsageReadError.incompatible }
            let first = base[index]
            if first == 34 {
                try skipString()
                return start..<index
            }
            if first == 123 || first == 91 {
                var depth = 0
                var stack: [UInt8] = []
                stack.reserveCapacity(16)
                repeat {
                    guard index < count else { throw UsageReadError.incompatible }
                    let byte = base[index]
                    if byte == 34 { try skipString(); continue }
                    index += 1
                    if byte == 123 {
                        stack.append(125); depth += 1
                    } else if byte == 91 {
                        stack.append(93); depth += 1
                    } else if byte == 125 || byte == 93 {
                        guard stack.popLast() == byte else { throw UsageReadError.incompatible }
                        depth -= 1
                    }
                    guard depth <= 256 else { throw UsageReadError.incompatible }
                } while depth > 0
            } else {
                while index < count && !Self.isScalarStop(base[index]) { index += 1 }
                guard index > start else { throw UsageReadError.incompatible }
            }
            return start..<index
        }

        @inline(__always)
        private func unquotedEquals(_ range: Range<Int>, _ literal: StaticString) -> Bool {
            let contentStart = range.lowerBound + 1
            let contentLen = range.count - 2
            guard contentLen == literal.utf8CodeUnitCount else { return false }
            return memcmp(base.advanced(by: contentStart), literal.utf8Start, contentLen) == 0
        }

        @inline(__always)
        private func isKeptTopType(_ range: Range<Int>, hasEscape: Bool) throws -> (kept: Bool, isEventMsg: Bool, value: String) {
            if !hasEscape {
                if unquotedEquals(range, "event_msg") { return (true, true, "event_msg") }
                if unquotedEquals(range, "token_usage_record") { return (true, false, "token_usage_record") }
                if unquotedEquals(range, "turn_context") { return (true, false, "turn_context") }
                if unquotedEquals(range, "session_meta") { return (true, false, "session_meta") }
                return (false, false, "")
            }
            guard let decoded = try decodedValue(range) as? String else { throw UsageReadError.incompatible }
            switch decoded {
            case "event_msg": return (true, true, decoded)
            case "session_meta", "turn_context", "token_usage_record": return (true, false, decoded)
            default: return (false, false, decoded)
            }
        }

        @inline(__always)
        private func isKeptEventType(_ range: Range<Int>, hasEscape: Bool) throws -> (kept: Bool, value: String) {
            if !hasEscape {
                if unquotedEquals(range, "token_count") { return (true, "token_count") }
                if unquotedEquals(range, "user_message") { return (true, "user_message") }
                if unquotedEquals(range, "agent_message") { return (true, "agent_message") }
                if unquotedEquals(range, "task_complete") { return (true, "task_complete") }
                return (false, "")
            }
            guard let decoded = try decodedValue(range) as? String else { throw UsageReadError.incompatible }
            switch decoded {
            case "token_count", "user_message", "agent_message", "task_complete": return (true, decoded)
            default: return (false, decoded)
            }
        }

        @inline(__always)
        private func matchTopKey(_ range: Range<Int>, hasEscape: Bool) throws -> TopKey {
            if !hasEscape {
                let len = range.count - 2
                if len == 4 && unquotedEquals(range, "type") { return .type }
                if len == 7 && unquotedEquals(range, "payload") { return .payload }
                if len == 9 && unquotedEquals(range, "timestamp") { return .timestamp }
                return .other
            }
            guard let key = try decodedValue(range) as? String else { throw UsageReadError.incompatible }
            switch key {
            case "type": return .type
            case "timestamp": return .timestamp
            case "payload": return .payload
            default: return .other
            }
        }

        @inline(__always)
        private func matchPayloadKey(_ range: Range<Int>, hasEscape: Bool) throws -> (PayloadKey, String?) {
            if !hasEscape {
                let len = range.count - 2
                switch len {
                case 2:
                    if unquotedEquals(range, "id") { return (.id, nil) }
                case 3:
                    if unquotedEquals(range, "cwd") { return (.cwd, nil) }
                case 4:
                    if unquotedEquals(range, "type") { return (.type, nil) }
                    if unquotedEquals(range, "info") { return (.info, nil) }
                case 5:
                    if unquotedEquals(range, "model") { return (.model, nil) }
                    if unquotedEquals(range, "usage") { return (.usage, nil) }
                case 6:
                    if unquotedEquals(range, "source") { return (.source, nil) }
                case 7:
                    if unquotedEquals(range, "turn_id") { return (.turnID, nil) }
                case 9:
                    if unquotedEquals(range, "timestamp") { return (.timestamp, nil) }
                case 10:
                    if unquotedEquals(range, "started_at") { return (.startedAt, nil) }
                case 11:
                    if unquotedEquals(range, "response_id") { return (.responseID, nil) }
                    if unquotedEquals(range, "duration_ms") { return (.durationMS, nil) }
                case 12:
                    if unquotedEquals(range, "history_mode") { return (.historyMode, nil) }
                    if unquotedEquals(range, "history_base") { return (.historyBase, nil) }
                    if unquotedEquals(range, "completed_at") { return (.completedAt, nil) }
                    if unquotedEquals(range, "root_turn_id") { return (.rootTurnID, nil) }
                case 14:
                    if unquotedEquals(range, "forked_from_id") { return (.forkedFromID, nil) }
                case 16:
                    if unquotedEquals(range, "parent_thread_id") { return (.parentThreadID, nil) }
                case 22:
                    if unquotedEquals(range, "time_to_first_token_ms") { return (.timeToFirstTokenMS, nil) }
                default:
                    return (.other, nil)
                }
                return (.other, nil)
            }
            guard let key = try decodedValue(range) as? String else { throw UsageReadError.incompatible }
            if UsageCodexMetadata.payloadKeySet.contains(key) {
                return (key == "type" ? .type : .other, key)
            }
            return (.other, nil)
        }

        private func decodedValue(_ range: Range<Int>) throws -> Any {
            guard range.count <= 1_048_576 else { throw UsageReadError.incompatible }
            let first = base[range.lowerBound]
            // Fast path for unescaped JSON strings — avoids Data copy & NSJSONSerialization overhead
            if first == 34, range.count >= 2, base[range.upperBound - 1] == 34 {
                let innerStart = range.lowerBound + 1
                let innerLen = range.count - 2
                if innerLen == 0 { return "" }
                if memchr(base.advanced(by: innerStart), 92, innerLen) == nil {
                    let buf = UnsafeBufferPointer(start: base.advanced(by: innerStart), count: innerLen)
                    return String(decoding: buf, as: UTF8.self)
                }
            } else if first == 110, range.count == 4, memcmp(base.advanced(by: range.lowerBound), "null", 4) == 0 {
                return NSNull()
            }
            let slice = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base.advanced(by: range.lowerBound)),
                             count: range.count, deallocator: .none)
            return try JSONSerialization.jsonObject(with: slice, options: [.fragmentsAllowed])
        }

        /// Used by `ignores(_:)`: returns true ONLY when proven unrelated even on a truncated batch prefix.
        mutating func checkIgnored() throws -> Bool {
            whitespace()
            guard index < count, base[index] == 123 else { throw UsageReadError.incompatible }
            index += 1
            var topIsEventMsg: Bool?
            var payloadType: (range: Range<Int>, hasEscape: Bool)?
            while true {
                whitespace()
                guard index < count else { throw UsageReadError.incompatible }
                if base[index] == 125 { return false }
                let (keyRange, keyEsc) = try string()
                let key = try matchTopKey(keyRange, hasEscape: keyEsc)
                whitespace()
                guard index < count, base[index] == 58 else { throw UsageReadError.incompatible }
                index += 1
                switch key {
                case .type:
                    whitespace()
                    let (valRange, valEsc) = try string()
                    let info = try isKeptTopType(valRange, hasEscape: valEsc)
                    if !info.kept { return true }
                    topIsEventMsg = info.isEventMsg
                    if !info.isEventMsg { return false }
                    if let pt = payloadType {
                        return !(try isKeptEventType(pt.range, hasEscape: pt.hasEscape).kept)
                    }
                case .payload:
                    if topIsEventMsg == true {
                        return try checkPayloadEventIgnored()
                    }
                    // Payload appeared before type: peek payload.type only if we haven't seen top type yet
                    let saved = index
                    if let pt = try? peekPayloadType() {
                        payloadType = pt
                    }
                    index = saved
                    _ = try value()
                default:
                    _ = try value()
                }
                whitespace()
                guard index < count else { throw UsageReadError.incompatible }
                if base[index] == 125 { return false }
                guard base[index] == 44 else { throw UsageReadError.incompatible }
                index += 1
            }
        }

        private mutating func peekPayloadType() throws -> (range: Range<Int>, hasEscape: Bool)? {
            whitespace()
            guard index < count, base[index] == 123 else { return nil }
            index += 1
            while true {
                whitespace()
                guard index < count else { return nil }
                if base[index] == 125 { return nil }
                let (keyRange, keyEsc) = try string()
                whitespace()
                guard index < count, base[index] == 58 else { return nil }
                index += 1
                let isType = (!keyEsc && unquotedEquals(keyRange, "type"))
                    || (keyEsc && (try? decodedValue(keyRange) as? String) == "type")
                if isType {
                    whitespace()
                    return try string()
                }
                _ = try value()
                whitespace()
                guard index < count else { return nil }
                if base[index] == 125 { return nil }
                guard base[index] == 44 else { return nil }
                index += 1
            }
        }

        private mutating func checkPayloadEventIgnored() throws -> Bool {
            whitespace()
            guard index < count, base[index] == 123 else { throw UsageReadError.incompatible }
            index += 1
            while true {
                whitespace()
                guard index < count else { throw UsageReadError.incompatible }
                if base[index] == 125 { return false }
                let (keyRange, keyEsc) = try string()
                whitespace()
                guard index < count, base[index] == 58 else { throw UsageReadError.incompatible }
                index += 1
                let isType = (!keyEsc && unquotedEquals(keyRange, "type"))
                    || (keyEsc && (try? decodedValue(keyRange) as? String) == "type")
                if isType {
                    whitespace()
                    let (valRange, valEsc) = try string()
                    return !(try isKeptEventType(valRange, hasEscape: valEsc).kept)
                }
                _ = try value()
                whitespace()
                guard index < count else { throw UsageReadError.incompatible }
                if base[index] == 125 { return false }
                guard base[index] == 44 else { throw UsageReadError.incompatible }
                index += 1
            }
        }

        /// Single-pass envelope decoder: skips unrelated records immediately without touching huge payloads.
        mutating func decodeEnvelope() throws -> [String: Any]? {
            whitespace()
            guard index < count, base[index] == 123 else { throw UsageReadError.incompatible }
            index += 1
            var topType: String?
            var isEventMsg = false
            var timestampRange: Range<Int>?
            var payloadRange: Range<Int>?
            var decodedPayload: [String: Any]?

            while true {
                whitespace()
                guard index < count else { throw UsageReadError.incompatible }
                if base[index] == 125 { index += 1; break }
                let (keyRange, keyEsc) = try string()
                let key = try matchTopKey(keyRange, hasEscape: keyEsc)
                whitespace()
                guard index < count, base[index] == 58 else { throw UsageReadError.incompatible }
                index += 1

                switch key {
                case .type:
                    whitespace()
                    let (valRange, valEsc) = try string()
                    let info = try isKeptTopType(valRange, hasEscape: valEsc)
                    if !info.kept { return nil }
                    topType = info.value
                    isEventMsg = info.isEventMsg
                case .timestamp:
                    timestampRange = try value()
                case .payload:
                    if topType != nil {
                        // Top type already validated: parse payload inline (and abort early for ignored event_msg!)
                        guard let parsed = try decodePayloadObject(filterEventType: isEventMsg) else { return nil }
                        decodedPayload = parsed
                    } else {
                        payloadRange = try value()
                    }
                case .other:
                    _ = try value()
                }
                whitespace()
                guard index < count else { throw UsageReadError.incompatible }
                if base[index] == 125 { index += 1; break }
                guard base[index] == 44 else { throw UsageReadError.incompatible }
                index += 1
            }

            guard let topType else { return nil }
            var fields: [String: Any] = ["type": topType]
            if let timestampRange {
                fields["timestamp"] = try decodedValue(timestampRange)
            }
            if let decodedPayload {
                fields["payload"] = decodedPayload
            } else if let range = payloadRange {
                var sub = Reader(base: base.advanced(by: range.lowerBound), count: range.count)
                guard let parsed = try sub.decodePayloadObject(filterEventType: isEventMsg) else { return nil }
                fields["payload"] = parsed
            }
            return fields
        }

        /// Fast decoder for Codex `replayTokens` — skips everything except `event_msg` + `token_count` with non-null `info`.
        mutating func decodeReplayTokenCount() throws -> [String: Any]? {
            whitespace()
            guard index < count, base[index] == 123 else { return nil }
            index += 1
            var fields: [String: Any] = [:]
            var sawType = false
            var payloadRange: Range<Int>?
            var decodedPayload: [String: Any]?

            while true {
                whitespace()
                guard index < count else { return nil }
                if base[index] == 125 { index += 1; break }
                let (keyRange, keyEsc) = try string()
                let key = try matchTopKey(keyRange, hasEscape: keyEsc)
                whitespace()
                guard index < count, base[index] == 58 else { return nil }
                index += 1
                switch key {
                case .type:
                    whitespace()
                    let (valRange, valEsc) = try string()
                    let info = try isKeptTopType(valRange, hasEscape: valEsc)
                    guard info.isEventMsg else { return nil }
                    sawType = true
                    fields["type"] = "event_msg"
                case .timestamp:
                    let range = try value()
                    fields["timestamp"] = try decodedValue(range)
                case .payload:
                    if sawType {
                        guard let parsed = try decodeReplayPayload() else { return nil }
                        decodedPayload = parsed
                    } else {
                        payloadRange = try value()
                    }
                case .other:
                    _ = try value()
                }
                whitespace()
                guard index < count else { return nil }
                if base[index] == 125 { index += 1; break }
                guard base[index] == 44 else { return nil }
                index += 1
            }
            guard sawType else { return nil }
            if let decodedPayload {
                fields["payload"] = decodedPayload
            } else if let range = payloadRange {
                var sub = Reader(base: base.advanced(by: range.lowerBound), count: range.count)
                guard let parsed = try sub.decodeReplayPayload() else { return nil }
                fields["payload"] = parsed
            }
            return fields
        }

        private mutating func decodeReplayPayload() throws -> [String: Any]? {
            whitespace()
            guard index < count, base[index] == 123 else { return nil }
            index += 1
            var result: [String: Any] = [:]
            var isTokenCount = false
            while true {
                whitespace()
                guard index < count else { return nil }
                if base[index] == 125 { index += 1; break }
                let (keyRange, keyEsc) = try string()
                whitespace()
                guard index < count, base[index] == 58 else { return nil }
                index += 1
                if !keyEsc && unquotedEquals(keyRange, "type") {
                    whitespace()
                    let (valRange, valEsc) = try string()
                    guard !valEsc ? unquotedEquals(valRange, "token_count") : (try decodedValue(valRange) as? String == "token_count") else {
                        return nil
                    }
                    isTokenCount = true
                    result["type"] = "token_count"
                } else if !keyEsc && unquotedEquals(keyRange, "info") {
                    let range = try value()
                    if range.count == 4, memcmp(base.advanced(by: range.lowerBound), "null", 4) == 0 {
                        return nil
                    }
                    result["info"] = try decodedValue(range)
                } else {
                    _ = try value()
                }
                whitespace()
                guard index < count else { return nil }
                if base[index] == 125 { index += 1; break }
                guard base[index] == 44 else { return nil }
                index += 1
            }
            return isTokenCount && result["info"] != nil ? result : nil
        }

        private mutating func decodePayloadObject(filterEventType: Bool) throws -> [String: Any]? {
            whitespace()
            guard index < count, base[index] == 123 else { throw UsageReadError.incompatible }
            index += 1
            var result: [String: Any] = [:]
            var sawEventType = false
            while true {
                whitespace()
                guard index < count else { throw UsageReadError.incompatible }
                if base[index] == 125 { index += 1; break }
                let (keyRange, keyEsc) = try string()
                let (pkey, escapedName) = try matchPayloadKey(keyRange, hasEscape: keyEsc)
                whitespace()
                guard index < count, base[index] == 58 else { throw UsageReadError.incompatible }
                index += 1

                if pkey == .type {
                    whitespace()
                    if filterEventType {
                        let (valRange, valEsc) = try string()
                        let info = try isKeptEventType(valRange, hasEscape: valEsc)
                        if !info.kept { return nil }
                        sawEventType = true
                        result["type"] = info.value
                    } else {
                        let range = try value()
                        result["type"] = try decodedValue(range)
                    }
                } else if pkey != .other {
                    let range = try value()
                    result[pkey.name] = try decodedValue(range)
                } else if let escapedName {
                    let range = try value()
                    result[escapedName] = try decodedValue(range)
                } else {
                    _ = try value()
                }
                whitespace()
                guard index < count else { throw UsageReadError.incompatible }
                if base[index] == 125 { index += 1; break }
                guard base[index] == 44 else { throw UsageReadError.incompatible }
                index += 1
            }
            if filterEventType && !sawEventType { return nil }
            return result
        }
    }
}

/// Fast zero-copy byte-level pre-filter for non-Codex JSONL logs (inspired by Magpie's ccLineType / ccDecodeLess).
/// Rejects provably non-accounting lines (tool outputs, progress ticks, snapshots) before JSONSerialization
/// and projects oversized lines without copying unused text/content fields.
enum UsageLineFilter {
    /// Returns true if a non-Codex JSONL line can be safely skipped without JSON decoding.
    /// Conservative: whenever uncertain (escaped keys, unexpected layout, missing type in prefix), returns false.
    static func canSkip(_ bytes: UnsafeRawBufferPointer, source: UsageSource) -> Bool {
        guard let base = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self), bytes.count > 0 else { return true }
        switch source {
        case .kiro:
            let needle = "GetUsageLimitsCommand"
            return needle.withCString { ptr in
                memmem(base, bytes.count, ptr, 21) == nil
            }
        case .claudeCode:
            // Only `user` and `assistant` records carry activity or token usage, unless top-level `cwd`/`sessionId`
            // needs to be captured — wait: cwd/sessionId also appear on user/assistant lines.
            // Check top-level "type" when it appears cleanly in the first 512 bytes before any nested object/array.
            guard let kind = leadingTopLevelType(base: base, count: min(bytes.count, 512)) else { return false }
            if equals(base, kind, "user") || equals(base, kind, "assistant") { return false }
            // Skip known noisy non-accounting Claude Code line types (progress, file-history-snapshot, queue-operation, etc.)
            return equals(base, kind, "progress")
                || equals(base, kind, "file-history-snapshot")
                || equals(base, kind, "queue-operation")
                || equals(base, kind, "system")
                || equals(base, kind, "summary")
                || equals(base, kind, "custom-title")
        case .dsh:
            guard let kind = leadingTopLevelType(base: base, count: min(bytes.count, 256)) else { return false }
            if equals(base, kind, "session")
                || equals(base, kind, "step/start")
                || equals(base, kind, "user/message")
                || equals(base, kind, "assistant/message") {
                return false
            }
            return true
        case .pi, .omp, .craftAgent, .openclaw, .droid:
            guard let kind = leadingTopLevelType(base: base, count: min(bytes.count, 256)) else { return false }
            if equals(base, kind, "session")
                || equals(base, kind, "session_start")
                || equals(base, kind, "message")
                || equals(base, kind, "model_change")
                || equals(base, kind, "usage")
                || equals(base, kind, "model_usage")
                || equals(base, kind, "compaction")
                || equals(base, kind, "branch_summary") {
                return false
            }
            // Only skip if the line doesn't carry top-level cwd/sessionId needed for cursor attribution
            if memmem(base, min(bytes.count, 512), "\"cwd\"", 5) != nil { return false }
            return true
        default:
            return false
        }
    }

    /// Scans top-level `"type":"<value>"` in the opening bytes of a JSON object before any nested `{`/`[` opens.
    private static func leadingTopLevelType(base: UnsafePointer<UInt8>, count: Int) -> Range<Int>? {
        var i = 0
        while i < count && (base[i] == 32 || base[i] == 9 || base[i] == 10 || base[i] == 13) { i += 1 }
        guard i < count, base[i] == 123 else { return nil }
        let searchStart = i + 1
        let searchLen = count - searchStart
        guard searchLen >= 10 else { return nil }
        guard let found = memmem(base.advanced(by: searchStart), searchLen, "\"type\"", 6) else { return nil }
        let pos = base.distance(to: found.assumingMemoryBound(to: UInt8.self))
        // Ensure no nested object/array opened between `{` and `"type"` (guaranteeing top-level field!)
        for k in searchStart..<pos {
            let b = base[k]
            if b == 123 || b == 91 { return nil }
        }
        var j = pos + 6
        while j < count && (base[j] == 32 || base[j] == 9) { j += 1 }
        guard j < count, base[j] == 58 else { return nil }
        j += 1
        while j < count && (base[j] == 32 || base[j] == 9) { j += 1 }
        guard j < count, base[j] == 34 else { return nil }
        let valStart = j + 1
        j = valStart
        while j < count {
            let b = base[j]
            if b == 92 { return nil } // escaped string: fall back to full parser
            if b == 34 { return valStart..<j }
            j += 1
        }
        return nil
    }

    @inline(__always)
    private static func equals(_ base: UnsafePointer<UInt8>, _ range: Range<Int>, _ literal: StaticString) -> Bool {
        range.count == literal.utf8CodeUnitCount && memcmp(base.advanced(by: range.lowerBound), literal.utf8Start, range.count) == 0
    }
}
