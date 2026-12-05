import AIBroDomain
import Foundation

/// Selective zero-copy protobuf wire reader; does not decode prompts, workspaces or execution steps.
struct UsageWireMessage {
    enum Value { case integer(UInt64), bytes(Data) }
    private var fields: [Int: Value] = [:]

    init(_ data: Data, selecting: Set<Int>? = nil, maximumBytes: Int = 1_048_576) throws {
        guard data.count <= maximumBytes else { throw UsageReadError.incompatible }
        try data.withUnsafeBytes { raw in
            try self.parse(raw, selecting: selecting)
        }
    }

    init(_ raw: UnsafeRawBufferPointer, selecting: Set<Int>? = nil, maximumBytes: Int = 1_048_576) throws {
        guard raw.count <= maximumBytes else { throw UsageReadError.incompatible }
        try self.parse(raw, selecting: selecting)
    }

    private mutating func parse(_ raw: UnsafeRawBufferPointer, selecting: Set<Int>?) throws {
        guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
        let count = raw.count
        var offset = 0
        @inline(__always) func integer() throws -> UInt64 {
            var result: UInt64 = 0
            for index in 0..<10 {
                guard offset < count else { throw UsageReadError.incompatible }
                let byte = base[offset]; offset += 1
                if index == 9, byte > 1 { throw UsageReadError.incompatible }
                result |= UInt64(byte & 127) << (index * 7)
                if byte & 128 == 0 { return result }
            }
            throw UsageReadError.incompatible
        }
        while offset < count {
            let tag = try integer()
            guard tag >> 3 > 0, tag >> 3 <= 536_870_911 else { throw UsageReadError.incompatible }
            let field = Int(tag >> 3)
            switch tag & 7 {
            case 0:
                let value = try integer()
                if selecting == nil || selecting!.contains(field) { fields[field] = .integer(value) }
            case 2:
                let length = try integer()
                guard length <= UInt64(count - offset) else { throw UsageReadError.incompatible }
                if selecting == nil || selecting!.contains(field) {
                    fields[field] = .bytes(Data(bytes: base.advanced(by: offset), count: Int(length)))
                }
                offset += Int(length)
            case 1, 5:
                let length = tag & 7 == 1 ? 8 : 4
                guard length <= count - offset else { throw UsageReadError.incompatible }
                offset += length
            default: throw UsageReadError.incompatible
            }
        }
    }

    func number(_ field: Int) throws -> UInt64? {
        guard let value = fields[field] else { return nil }
        guard case let .integer(number) = value else { throw UsageReadError.incompatible }
        return number
    }
    func bytes(_ field: Int) throws -> Data? {
        guard let value = fields[field] else { return nil }
        guard case let .bytes(data) = value else { throw UsageReadError.incompatible }
        return data
    }
    func message(_ field: Int, selecting: Set<Int>? = nil, maximumBytes: Int = 1_048_576) throws -> Self? {
        try bytes(field).map { try Self($0, selecting: selecting, maximumBytes: maximumBytes) }
    }
    func string(_ field: Int) throws -> String? {
        guard let data = try bytes(field) else { return nil }
        guard data.count <= 512, let value = String(data: data, encoding: .utf8) else { throw UsageReadError.incompatible }
        return value
    }
    func count(_ field: Int) throws -> Int64 {
        let value = try number(field) ?? 0 // Omitted protobuf scalar means zero, not a missing JSON field.
        guard value <= 1_000_000_000_000 else { throw UsageReadError.incompatible }
        return Int64(value)
    }
}

enum AntiGravityUsageDecoder {
    struct PartialDecodedRecord {
        var eventID: String
        var model: String
        var tokens: UsageTokens
        var date: Date?
    }

    static func responseTimestamp(_ metadata: Data) throws -> (id: String, date: Date)? {
        let step = try UsageWireMessage(metadata, selecting: [1, 9], maximumBytes: 32 * 1_024 * 1_024)
        guard let response = try step.message(9, selecting: [11])?.string(11), !response.isEmpty else { return nil }
        return try (usageHash(response), date(step.message(1, selecting: [1, 2])))
    }

    private static func date(_ timestamp: UsageWireMessage?) throws -> Date {
        guard let seconds = try timestamp?.number(1), seconds > 0, seconds < 253_402_300_800 else { throw UsageReadError.incompatible }
        let nanos = try timestamp?.number(2) ?? 0
        guard nanos < 1_000_000_000 else { throw UsageReadError.incompatible }
        return Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1_000_000_000)
    }

    /// Decodes a generator row without requiring `steps` table metadata up front; `date` is nil only when fallback is needed.
    static func decodePartial(_ data: Data) throws -> PartialDecodedRecord? {
        let limit = 32 * 1_024 * 1_024
        guard let model = try UsageWireMessage(data, selecting: [1], maximumBytes: limit)
            .message(1, selecting: [4, 9, 19, 21], maximumBytes: limit),
              let usage = try model.message(4, selecting: [2, 3, 5, 9, 11], maximumBytes: limit) else { return nil }
        let input = try usage.count(2), output = try usage.count(3)
        let cache = try usage.count(5), thinking = try usage.count(9)
        guard input + output + cache + thinking > 0 else { return nil }
        guard let response = try usage.string(11), !response.isEmpty else { throw UsageReadError.incompatible }
        let id = usageHash(response)
        let ownTime = try model.message(9, selecting: [4])?.message(4, selecting: [1, 2])
        let timestamp = try ownTime.map(date)
        let name = try model.string(21) ?? model.string(19)
        guard let name, !name.isEmpty else { throw UsageReadError.incompatible }
        return PartialDecodedRecord(
            eventID: id,
            model: name,
            tokens: UsageTokens(input: input + cache, output: output + thinking, cacheRead: cache, reasoning: thinking),
            date: timestamp
        )
    }

    static func decode(_ data: Data, responseTimes: [String: Date] = [:]) throws -> UsageRecord? {
        guard let partial = try decodePartial(data) else { return nil }
        guard let timestamp = partial.date ?? responseTimes[partial.eventID] else { throw UsageReadError.incompatible }
        return UsageRecord(source: .antigravity, eventID: partial.eventID, date: timestamp, model: partial.model, tokens: partial.tokens)
    }
}
