import Foundation
import Darwin

enum UsageJSONLines {
    /// Foundation Data indexing per byte is costly on multi-GB rollouts. Find only line boundaries.
    static func ranges(_ data: Data) -> [Range<Int>] {
        data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return [] }
            var start = 0, result: [Range<Int>] = []
            while start < buffer.count, let newline = memchr(base.advanced(by: start), 10, buffer.count - start) {
                let end = base.distance(to: newline)
                result.append(start..<end)
                start = end + 1
            }
            return result
        }
    }
}

/// Projects the known Codex envelope before decoding JSON. Tool output and message bodies
/// are never materialized as Swift objects, and unrelated response items are skipped early.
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
        (try? data.withUnsafeBytes { bytes in
            var root = Reader(bytes: bytes)
            guard let kind = try root.object(keys: ["type"], earlyKind: true)["type"] as? String else { return false }
            if kind != "event_msg" { return !["session_meta", "turn_context", "token_usage_record"].contains(kind) }
            var event = Reader(bytes: bytes)
            guard let kind = try event.object(keys: [], payloadKind: true)["type"] as? String else { return false }
            return !["token_count", "user_message", "agent_message", "task_complete"].contains(kind)
        }) ?? false
    }

    static func decode(_ data: Data) throws -> [String: Any]? {
        if ignores(data) { return nil }
        return try data.withUnsafeBytes { bytes in
            var reader = Reader(bytes: bytes)
            var fields = try reader.object(keys: ["type", "timestamp"], payload: true)
            guard let type = fields["type"] as? String,
                  ["session_meta", "turn_context", "event_msg", "token_usage_record"].contains(type) else { return nil }
            if let range = reader.payloadRange {
                var payload = Reader(bytes: UnsafeRawBufferPointer(rebasing: bytes[range]))
                fields["payload"] = try payload.object(keys: [
                    "type", "id", "model", "cwd", "timestamp", "source", "forked_from_id", "parent_thread_id", "info",
                    "history_mode", "history_base", "response_id", "usage",
                    "turn_id", "started_at", "completed_at", "duration_ms", "time_to_first_token_ms", "root_turn_id"
                ])
            }
            return fields
        }
    }

    private struct Reader {
        let bytes: UnsafeRawBufferPointer
        var index = 0
        var payloadRange: Range<Int>?
        mutating func whitespace() {
            while index < bytes.count, [UInt8(9), 10, 13, 32].contains(bytes[index]) { index += 1 }
        }
        mutating func string() throws -> Range<Int> {
            let start = index
            guard index < bytes.count, bytes[index] == 34 else { throw UsageReadError.incompatible }
            index += 1
            while index < bytes.count {
                let byte = bytes[index]; index += 1
                if byte == 34 { return start..<index }
                if byte == 92 {
                    guard index < bytes.count else { throw UsageReadError.incompatible }
                    index += 1
                } else if byte < 32 { throw UsageReadError.incompatible }
            }
            throw UsageReadError.incompatible
        }
        mutating func value() throws -> Range<Int> {
            whitespace()
            let start = index
            guard index < bytes.count else { throw UsageReadError.incompatible }
            if bytes[index] == 34 { return try string() }
            if bytes[index] == 123 || bytes[index] == 91 {
                var endings: [UInt8] = []
                repeat {
                    guard index < bytes.count else { throw UsageReadError.incompatible }
                    let byte = bytes[index]
                    if byte == 34 { _ = try string(); continue }
                    index += 1
                    if byte == 123 { endings.append(125) }
                    else if byte == 91 { endings.append(93) }
                    else if byte == 125 || byte == 93 {
                        guard endings.popLast() == byte else { throw UsageReadError.incompatible }
                    }
                    guard endings.count <= 256 else { throw UsageReadError.incompatible }
                } while !endings.isEmpty
            } else {
                while index < bytes.count, ![UInt8(9), 10, 13, 32, 44, 125, 93].contains(bytes[index]) { index += 1 }
                guard index > start else { throw UsageReadError.incompatible }
            }
            return start..<index
        }
        func decoded(_ range: Range<Int>) throws -> Any {
            guard range.count <= 1_048_576 else { throw UsageReadError.incompatible }
            return try JSONSerialization.jsonObject(with: Data(bytes[range]), options: [.fragmentsAllowed])
        }
        mutating func object(keys: Set<String>, payload: Bool = false, earlyKind: Bool = false, payloadKind: Bool = false) throws -> [String: Any] {
            whitespace()
            guard index < bytes.count, bytes[index] == 123 else { throw UsageReadError.incompatible }
            index += 1
            var result: [String: Any] = [:]
            while true {
                whitespace()
                guard index < bytes.count else { throw UsageReadError.incompatible }
                if bytes[index] == 125 { index += 1; return result }
                let keyRange = try string()
                guard let key = try decoded(keyRange) as? String else { throw UsageReadError.incompatible }
                whitespace()
                guard index < bytes.count, bytes[index] == 58 else { throw UsageReadError.incompatible }
                index += 1
                if payloadKind, key == "payload" { return try object(keys: ["type"], earlyKind: true) }
                let range = try value()
                if keys.contains(key) { result[key] = try decoded(range) }
                if earlyKind, key == "type" { return result }
                if payload, key == "payload" { payloadRange = range }
                if payload, key == "type", let type = result[key] as? String,
                   !["session_meta", "turn_context", "event_msg", "token_usage_record"].contains(type) { return result }
                whitespace()
                guard index < bytes.count else { throw UsageReadError.incompatible }
                if bytes[index] == 125 { index += 1; return result }
                guard bytes[index] == 44 else { throw UsageReadError.incompatible }
                index += 1
            }
        }
    }
}
