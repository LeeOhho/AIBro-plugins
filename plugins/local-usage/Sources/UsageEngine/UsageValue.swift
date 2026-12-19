import AIBroDomain
import Foundation

enum UsageValue {
    static func at(_ object: [String: Any], _ path: String) -> Any? {
        if let direct = object[path] { return direct }
        var current: Any = object
        for segment in path.split(separator: ".") {
            guard let value = (current as? [String: Any])?[String(segment)] else { return nil }
            current = value
        }
        return current
    }
    static func string(_ value: Any?) -> String? {
        if let value = value as? String, !value.isEmpty { return String(value.prefix(512)) }
        if let value = value as? NSNumber { return value.stringValue }
        return nil
    }
    static func project(_ value: Any?) -> String? {
        guard let raw = string(value) else { return nil }
        let normalized = raw.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return normalized.split(separator: "/").last.map {
            String($0.prefix(160)) + (raw.contains("/") || raw.contains("\\") ? " · " + usageHash(raw).prefix(6) : "")
        }
    }
    static func date(_ value: Any?, scale: Double? = nil) throws -> Date {
        if let number = value as? NSNumber {
            let raw = number.doubleValue
            guard CFGetTypeID(number) != CFBooleanGetTypeID(), raw.isFinite, raw > 0 else { throw UsageReadError.incompatible }
            let result = Date(timeIntervalSince1970: raw / (scale ?? (raw >= 1_000_000_000_000 ? 1000 : 1)))
            guard result.timeIntervalSince1970 < 253_402_300_800 else { throw UsageReadError.incompatible }
            return result
        }
        guard let raw = value as? String else { throw UsageReadError.incompatible }
        return try UsageLogParser.date(raw)
    }
    static func count(_ object: [String: Any], _ path: String, required: Bool = false) throws -> Int64 {
        guard let value = at(object, path), !(value is NSNull) else {
            if !required { return 0 }
            throw UsageReadError.incompatible
        }
        if let text = value as? String, let number = Int64(text), number >= 0, number <= 1_000_000_000_000 { return number }
        return try UsageLogParser.count(["value": value], "value")
    }
    static func tokens(_ object: [String: Any], input: String, output: String, read: String? = nil, write: String? = nil,
                       reasoning: String? = nil, inputIncludesCache: Bool = false, outputIncludesReasoning: Bool = true) throws -> UsageTokens {
        guard at(object, input) != nil || at(object, output) != nil else { throw UsageReadError.incompatible }
        let i = try count(object, input), o = try count(object, output)
        let r = try read.map { try count(object, $0) } ?? 0, w = try write.map { try count(object, $0) } ?? 0
        let t = try reasoning.flatMap { at(object, $0) == nil || at(object, $0) is NSNull ? nil : try count(object, $0) }
        let result = UsageTokens(input: i + (inputIncludesCache ? 0 : r + w), output: o + (outputIncludesReasoning ? 0 : t ?? 0),
                                 cacheRead: r, cacheWrite: w, reasoning: t)
        guard result.cacheRead + result.cacheWrite <= result.input, (result.reasoning ?? 0) <= result.output else { throw UsageReadError.incompatible }
        return result
    }
}

struct UsageDecoded {
    var records: [UsageRecord] = []
    var activities: [UsageActivity] = []
    var credits: [UsageCredit] = []
    var speed: [UsageSpeedRow] = []
    mutating func merge(_ other: UsageDecoded) {
        records += other.records
        activities += other.activities
        credits += other.credits
        speed += other.speed
    }
}
