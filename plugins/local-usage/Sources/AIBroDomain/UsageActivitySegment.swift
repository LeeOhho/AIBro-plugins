import Foundation

/// A composable summary of one session in a 15-minute UTC bucket. Boundary state preserves
/// generation pairs and assistant response runs across buckets without retaining every event.
public struct UsageActivitySegment: Codable, Equatable, Sendable {
    public var source: UsageSource
    public var session: String
    public var project: String?
    public var bucket: Date
    public var first: Date
    public var last: Date
    public var messages: Int
    public var userMessages: Int
    public var generationSeconds: Double?
    public var responseSpanSeconds: Double?
    private var hasGeneration: Bool
    private var headEnd: Date?
    private var tailStart: Date?
    private var headResponse: ResponseRun
    private var tailResponse: ResponseRun

    private struct ResponseRun: Codable, Equatable, Sendable {
        var first: Date?
        var last: Date?
        func appending(_ other: Self) -> Self {
            Self(first: first ?? other.first, last: other.last ?? last)
        }
    }

    public init(_ event: UsageActivity) {
        source = event.source; session = event.session; project = event.project
        bucket = Self.bucket(event.date); first = event.date; last = event.date
        messages = event.role == .user || event.role == .assistant ? 1 : 0
        userMessages = event.role == .user ? 1 : 0
        hasGeneration = event.role == .generationStart || event.role == .generationEnd
        headEnd = event.role == .generationEnd ? event.date : nil
        tailStart = event.role == .generationStart ? event.date : nil
        headResponse = ResponseRun(first: event.role == .assistant ? event.date : nil,
                                   last: event.role == .assistant ? event.date : nil)
        tailResponse = headResponse
    }

    public static func bucket(_ date: Date) -> Date {
        Date(timeIntervalSince1970: floor(date.timeIntervalSince1970 / 900) * 900)
    }

    /// Call in chronological order, within a single source/session. Same-time events use ID order.
    public func appending(_ next: Self) -> Self {
        precondition(source == next.source && session == next.session)
        var result = self
        func sum(_ a: Double?, _ b: Double?) -> Double? {
            a == nil && b == nil ? nil : (a ?? 0) + (b ?? 0)
        }
        result.generationSeconds = sum(generationSeconds, next.generationSeconds)
        if let start = tailStart, let end = next.headEnd {
            result.generationSeconds = (result.generationSeconds ?? 0) + end.timeIntervalSince(start)
        }
        result.headEnd = hasGeneration ? headEnd : next.headEnd
        result.tailStart = next.hasGeneration ? next.tailStart : tailStart
        result.hasGeneration = hasGeneration || next.hasGeneration
        result.responseSpanSeconds = sum(responseSpanSeconds, next.responseSpanSeconds)
        if let left = tailResponse.last, let right = next.headResponse.first {
            result.responseSpanSeconds = (result.responseSpanSeconds ?? 0) + right.timeIntervalSince(left)
        }
        result.headResponse = userMessages > 0 ? headResponse : headResponse.appending(next.headResponse)
        result.tailResponse = next.userMessages > 0 ? next.tailResponse : tailResponse.appending(next.tailResponse)
        result.last = next.last
        result.messages += next.messages; result.userMessages += next.userMessages
        return result
    }

    public static func summarize(_ events: [UsageActivity]) -> [Self] {
        struct Key: Hashable { var source: UsageSource; var session: String; var bucket: Date }
        return Dictionary(grouping: events) { Key(source: $0.source, session: $0.session, bucket: bucket($0.date)) }
            .values.compactMap { values in
                let ordered = values.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date < $1.date }
                guard let first = ordered.first else { return nil }
                return ordered.dropFirst().reduce(Self(first)) { $0.appending(Self($1)) }
            }
    }

    public var summary: UsageSessionSummary {
        UsageSessionSummary(id: source.rawValue + "|" + session, source: source, project: project ?? "未提供项目",
            first: first, last: last, messages: messages, userMessages: userMessages,
            generationSeconds: generationSeconds, responseSpanSeconds: responseSpanSeconds)
    }
}
