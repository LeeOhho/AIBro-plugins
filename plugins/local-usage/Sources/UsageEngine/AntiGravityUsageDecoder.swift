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
    struct PartialDecodedRecord: Sendable {
        var eventID: String
        var rawResponseID: String
        var model: String
        var tokens: UsageTokens
        var date: Date?
    }

    /// Decoded `steps.metadata` (`exa.cortex_pb.CortexStepMetadata`) model call with Magpie timing fields:
    /// field 1 = `created_at` (`began`), field 6 = `viewable_at` (`first`), field 7 = `finished_generating_at` (`ended`),
    /// field 9 = usage (`f2` input, `f3` output, `f4` cacheWrite, `f5` cacheRead, `f9` thinking, `f11` responseId),
    /// field 20.3 = `gen_metadata.idx` (absent for generator 0).
    struct DecodedStep: Sendable {
        var stepIndex: Int64
        var genIndex: Int64
        var responseID: String?
        var at: Date
        var began: Date
        var first: Date?
        var ended: Date?
        var tokens: UsageTokens
    }

    /// Strips Google's single-letter deployment suffix from Gemini served model IDs (aligned with Magpie's `GeminiDeployment`),
    /// e.g. `gemini-3.8-flash-n` -> `gemini-3.8-flash`, `gemini-4-argon-d` -> `gemini-4-argon`.
    static func normalizeModelName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        if let dash = trimmed.lastIndex(of: "-") {
            let suffix = trimmed[trimmed.index(after: dash)...]
            if suffix.count == 1, let ch = suffix.unicodeScalars.first, ch >= "a" && ch <= "z" {
                let base = String(trimmed[..<dash])
                if base.hasPrefix("gemini-"), base.count > "gemini-".count {
                    return base
                }
            }
        }
        return trimmed
    }

    /// Reads the model name from `gen_metadata.data` aligned with Magpie's `agAppModel`:
    /// prefers field 1.19 (served model ID), falling back to 1.21 (display name), then 1.22.
    static func decodeModel(_ data: Data) throws -> String? {
        let limit = 32 * 1_024 * 1_024
        guard let model = try UsageWireMessage(data, selecting: [1], maximumBytes: limit)
            .message(1, selecting: [19, 21, 22], maximumBytes: limit) else { return nil }
        for field in [19, 21, 22] {
            if let raw = try model.string(field)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty, raw.count <= 200 {
                return normalizeModelName(raw)
            }
        }
        return nil
    }

    static func responseTimestamp(_ metadata: Data) throws -> (id: String, date: Date)? {
        let step = try UsageWireMessage(metadata, selecting: [1, 9], maximumBytes: 32 * 1_024 * 1_024)
        guard let response = try step.message(9, selecting: [11])?.string(11), !response.isEmpty else { return nil }
        return try (usageHash(response), date(step.message(1, selecting: [1, 2])))
    }

    /// Decodes a `steps.metadata` row (Magpie's `agAppStep` + `stepTimesOf`).
    /// Returns `(step, responseDateFallback)` where `step` is non-nil when usage > 0 and start time is valid,
    /// and `responseDateFallback` captures `(responseID, startDate)` even on legacy zero-usage step stubs.
    static func decodeStep(
        _ metadata: Data,
        stepIndex: Int64
    ) throws -> (step: DecodedStep?, responseDateFallback: (rawID: String, date: Date)?) {
        let limit = 32 * 1_024 * 1_024
        let msg = try UsageWireMessage(metadata, selecting: [1, 6, 7, 9, 20], maximumBytes: limit)
        guard let usage = try msg.message(9, selecting: [2, 3, 4, 5, 9, 11], maximumBytes: limit) else {
            return (nil, nil)
        }
        guard let startDate = try? date(msg.message(1, selecting: [1, 2])) else {
            return (nil, nil)
        }
        let responseID = try usage.string(11).flatMap { $0.isEmpty ? nil : $0 }
        let fallback = responseID.map { ($0, startDate) }

        let input = try usage.count(2)
        let output = try usage.count(3)
        let cacheWrite = try usage.count(4)
        let cacheRead = try usage.count(5)
        let thinking = try usage.count(9)
        guard input + output + cacheWrite + cacheRead + thinking > 0 else {
            return (nil, fallback)
        }

        // AntiGravity's `output` (f3) already includes `thinking` (f9) (verified against transcript_full.jsonl
        // and Magpie's `antigravity_app.go`); fall back additively only if an older row ever reports thinking > output.
        let totalOutput = thinking <= output ? output : output + thinking
        let tokens = UsageTokens(
            input: input + cacheRead + cacheWrite,
            output: totalOutput,
            cacheRead: cacheRead,
            cacheWrite: cacheWrite,
            reasoning: thinking > 0 ? thinking : nil
        )
        let firstDate = try? date(msg.message(6, selecting: [1, 2]))
        let endedDate = try? date(msg.message(7, selecting: [1, 2]))
        let genIndex = Int64(try msg.message(20, selecting: [3], maximumBytes: limit)?.number(3) ?? 0)
        return (
            DecodedStep(
                stepIndex: stepIndex,
                genIndex: genIndex,
                responseID: responseID,
                at: startDate,
                began: startDate,
                first: firstDate,
                ended: endedDate,
                tokens: tokens
            ),
            fallback
        )
    }

    private static func date(_ timestamp: UsageWireMessage?) throws -> Date {
        guard let seconds = try timestamp?.number(1), seconds > 0, seconds < 253_402_300_800 else { throw UsageReadError.incompatible }
        let nanos = try timestamp?.number(2) ?? 0
        guard nanos < 1_000_000_000 else { throw UsageReadError.incompatible }
        return Date(timeIntervalSince1970: Double(seconds) + Double(nanos) / 1_000_000_000)
    }

    /// Decodes a `gen_metadata.data` row (fallback when `steps` lacks usage or for legacy/unit-test DBs).
    static func decodePartial(_ data: Data) throws -> PartialDecodedRecord? {
        let limit = 32 * 1_024 * 1_024
        guard let model = try UsageWireMessage(data, selecting: [1], maximumBytes: limit)
            .message(1, selecting: [4, 9, 19, 21, 22], maximumBytes: limit),
              let usage = try model.message(4, selecting: [2, 3, 4, 5, 9, 11], maximumBytes: limit) else { return nil }
        let input = try usage.count(2), output = try usage.count(3)
        let cacheWrite = try usage.count(4), cacheRead = try usage.count(5), thinking = try usage.count(9)
        guard input + output + cacheWrite + cacheRead + thinking > 0 else { return nil }
        guard let response = try usage.string(11), !response.isEmpty else { throw UsageReadError.incompatible }
        let id = usageHash(response)
        let ownTime = try model.message(9, selecting: [4])?.message(4, selecting: [1, 2])
        let timestamp = try ownTime.map(date)
        let rawName: String? = [19, 21, 22].lazy.compactMap { field in
            guard let s = try? model.string(field)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !s.isEmpty, s.count <= 200 else { return nil }
            return s
        }.first
        guard let rawName else { throw UsageReadError.incompatible }
        let name = normalizeModelName(rawName)
        let totalOutput = thinking <= output ? output : output + thinking
        return PartialDecodedRecord(
            eventID: id,
            rawResponseID: response,
            model: name,
            tokens: UsageTokens(
                input: input + cacheRead + cacheWrite,
                output: totalOutput,
                cacheRead: cacheRead,
                cacheWrite: cacheWrite,
                reasoning: thinking > 0 ? thinking : nil
            ),
            date: timestamp
        )
    }

    static func decode(_ data: Data, responseTimes: [String: Date] = [:]) throws -> UsageRecord? {
        guard let partial = try decodePartial(data) else { return nil }
        guard let timestamp = partial.date ?? responseTimes[partial.eventID] else { throw UsageReadError.incompatible }
        return UsageRecord(source: .antigravity, eventID: partial.eventID, date: timestamp, model: partial.model, tokens: partial.tokens)
    }
}
