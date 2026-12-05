import Foundation

/// A bounded, immutable UI projection. Build off the main actor, never inside a SwiftUI body.
public struct UsageReport: Sendable {
    public var summary: UsageSummary
    public var analytics: UsageAnalytics
    public var cindy: [UsageSummaryRow]
    public var cindyTotal: Int64
    public var hasCreditSnapshots: Bool
    public var start: Date
    public var end: Date
    public var rangeIsValid: Bool
    public var calendar: Calendar
    public var recordedMessages: Int
    public var userMessages: Int
    public var generationSeconds: Double?
    public var responseSpanSeconds: Double?
    public var typicalSessionSpan: Double?

    public static func build(_ snapshot: UsageSnapshot, days: Int = 7, from customStart: Date = .now,
                             through customEnd: Date = .now, source: UsageSource? = nil, now: Date = .now,
                             calendar: Calendar = .current) -> UsageReport {
        let endDay = calendar.startOfDay(for: days == 0 ? min(customEnd, now) : now)
        let end = min(calendar.date(byAdding: .day, value: 1, to: endDay)!, now.addingTimeInterval(0.001))
        let start = days == 0 ? calendar.startOfDay(for: customStart) :
            calendar.date(byAdding: .day, value: 1 - min(90, max(1, days)), to: endDay)!
        let count = (calendar.dateComponents([.day], from: start, to: endDay).day ?? 0) + 1
        let valid = (1...90).contains(count) && start < end
        var selected = snapshot
        selected.records = valid ? snapshot.records.filter { $0.date >= start && $0.date < end && (source == nil || $0.source == source) } : []
        let cindy = Dictionary(grouping: selected.records.filter { $0.source == .cindy }, by: \.model)
            .map { UsageSummaryRow(id: $0.key, tokens: $0.value.reduce(UsageTokens(reasoning: 0)) { $0 + $1.tokens }) }
            .sorted { $0.tokens.total > $1.tokens.total }
        // Cindy has daily aggregates, not event IDs comparable to native logs. Never sum both ledgers.
        selected.records.removeAll { $0.source == .cindy }
        selected.activities = valid ? snapshot.activities.filter { $0.date >= start && $0.date < end && (source == nil || $0.source == source) } : []
        selected.activitySegments = valid ? snapshot.activitySegments.filter { $0.first >= start && $0.first < end && (source == nil || $0.source == source) } : []
        if !valid || (source != nil && source != .kiro) { selected.creditSnapshots = [] }
        let summary = selected.summary(days: valid ? count : 1, now: end.addingTimeInterval(-0.001), calendar: calendar)
        let analytics = selected.analytics(from: start, to: end, calendar: calendar)
        let generation = analytics.sessions.compactMap(\.generationSeconds)
        let responses = analytics.sessions.compactMap(\.responseSpanSeconds)
        let spans = analytics.sessions.filter { $0.messages > 1 }.map(\.duration).sorted()
        return UsageReport(summary: summary, analytics: analytics, cindy: cindy, cindyTotal: cindy.reduce(0) { $0 + $1.tokens.total },
            hasCreditSnapshots: selected.creditSnapshots.contains { $0.date < end }, start: start, end: end,
            rangeIsValid: valid, calendar: calendar, recordedMessages: analytics.sessions.reduce(0) { $0 + $1.messages },
            userMessages: analytics.sessions.reduce(0) { $0 + $1.userMessages },
            generationSeconds: generation.isEmpty ? nil : generation.reduce(0, +),
            responseSpanSeconds: responses.isEmpty ? nil : responses.reduce(0, +),
            typicalSessionSpan: spans.isEmpty ? nil : spans[spans.count / 2])
    }
}
