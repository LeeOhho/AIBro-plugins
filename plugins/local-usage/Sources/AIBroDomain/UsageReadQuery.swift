import Foundation

public struct UsageReadQuery: Codable, Hashable, Sendable {
    public enum Activity: Codable, Hashable, Sendable { case none, overview, page(Int) }
    public var start: Date
    public var end: Date
    public var source: UsageSource?
    public var projects: Bool
    public var activity: Activity
    public var includeRecentActivity = false
    public static let activityPageSize = 100

    public init(start: Date, end: Date, source: UsageSource? = nil, projects: Bool = true, activity: Activity = .none) {
        self.start = start; self.end = end; self.source = source; self.projects = projects; self.activity = activity
    }
    public static func window(days: Int, from: Date = .now, through: Date = .now, source: UsageSource? = nil,
                              projects: Bool = false, activity: Activity = .none, now: Date = .now, calendar: Calendar = .current) -> Self {
        let last = calendar.startOfDay(for: days == 0 ? min(through, now) : now)
        let first = days == 0 ? calendar.startOfDay(for: from) : calendar.date(byAdding: .day, value: 1 - min(90, max(1, days)), to: last)!
        return .init(start: first, end: calendar.date(byAdding: .day, value: 1, to: last)!, source: source, projects: projects, activity: activity)
    }
}
