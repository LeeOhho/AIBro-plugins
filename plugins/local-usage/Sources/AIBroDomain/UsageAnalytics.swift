import Foundation

public struct UsageActivity: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable { case user, assistant, generationStart, generationEnd }
    public var source: UsageSource
    public var id: String
    public var session: String
    public var project: String?
    public var date: Date
    public var role: Role
    public init(source: UsageSource, id: String, session: String, project: String? = nil, date: Date, role: Role) {
        self.source = source; self.id = id; self.session = session; self.project = project; self.date = date; self.role = role
    }
}

public struct UsageCredit: Codable, Equatable, Sendable {
    public var id: String
    public var date: Date
    public var period: String
    public var cumulative: Double
    public init(id: String, date: Date, period: String, cumulative: Double) {
        self.id = id; self.date = date; self.period = period; self.cumulative = cumulative
    }
}

public struct UsageRootProjection: Codable, Identifiable, Equatable, Sendable {
    public var id: UUID
    public var source: UsageSource
    public var name: String
    public init(id: UUID, source: UsageSource, name: String) { self.id = id; self.source = source; self.name = name }
}

public struct UsageSessionSummary: Identifiable, Equatable, Sendable {
    public var id: String
    public var source: UsageSource
    public var project: String
    public var first: Date
    public var last: Date
    public var messages: Int
    public var userMessages: Int
    public var generationSeconds: Double?
    public var responseSpanSeconds: Double?
    public var duration: TimeInterval { last.timeIntervalSince(first) }
}

public struct UsageAnalytics: Sendable {
    public var projects: [UsageSummaryRow]
    public var halfHours: [UsageDay]
    public var sessions: [UsageSessionSummary]
    public var credits: Double
    public var creditIntervals: Int
    public var hourlyPrompts: [Int]
}

extension UsageSnapshot {
    public func analytics(from start: Date, to end: Date, calendar: Calendar = .current) -> UsageAnalytics {
        let selected = records.filter { $0.source != .cindy && $0.date >= start && $0.date < end }
        let zero = UsageTokens(reasoning: 0)
        let groups = Dictionary(grouping: selected) { $0.project ?? "未提供项目" }
        let projects = groups.map { UsageSummaryRow(id: $0.key, tokens: $0.value.reduce(zero) { $0 + $1.tokens }) }
            .sorted { $0.tokens.total > $1.tokens.total }
        let buckets = Dictionary(grouping: selected) {
            let offset = Double(calendar.timeZone.secondsFromGMT(for: $0.date) % 1800)
            return floor(($0.date.timeIntervalSince1970 + offset) / 1800) * 1800 - offset
        }
        let halfHours = buckets.map { UsageDay(date: Date(timeIntervalSince1970: $0.key), total: $0.value.reduce(0) { $0 + $1.tokens.total }) }
            .sorted { $0.date < $1.date }
        let selectedActivities = activities.filter { $0.date >= start && $0.date < end }
        let segments = activitySegments.filter { $0.first >= start && $0.first < end } + UsageActivitySegment.summarize(selectedActivities)
        let sessionGroups = Dictionary(grouping: segments) { $0.source.rawValue + "|" + $0.session }
        let sessions = sessionGroups.values.compactMap { segments -> UsageSessionSummary? in
            let ordered = segments.sorted { $0.first < $1.first }
            guard let first = ordered.first else { return nil }
            return ordered.dropFirst().reduce(first) { $0.appending($1) }.summary
        }.sorted { $0.last > $1.last }
        var creditTotal = 0.0
        var creditIntervals = 0
        var previous: [String: UsageCredit] = [:]
        for credit in creditSnapshots.sorted(by: { $0.date < $1.date }) {
            if let old = previous[credit.period], credit.cumulative >= old.cumulative,
               credit.date >= start, credit.date < end {
                creditTotal += credit.cumulative - old.cumulative
                creditIntervals += 1
            }
            previous[credit.period] = credit
        }
        var hours = [Int](repeating: 0, count: 24)
        for segment in segments {
            hours[calendar.component(.hour, from: segment.first)] += segment.userMessages
        }
        return UsageAnalytics(projects: projects, halfHours: halfHours, sessions: sessions,
            credits: creditTotal, creditIntervals: creditIntervals, hourlyPrompts: hours)
    }
}
