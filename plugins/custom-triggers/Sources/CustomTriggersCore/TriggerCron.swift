import Foundation

/// Deterministic 5-field standard Cron expression (`minute hour dayOfMonth month dayOfWeek`).
///
/// Supported syntax per field:
/// - `*` (wildcard)
/// - `*/step` (step over full range)
/// - `a` (single value)
/// - `a-b` (inclusive range)
/// - `a-b/step` (stepped range)
/// - Comma-separated lists of the above (e.g. `1,15`, `9-18/2`, `1-5`)
///
/// Day of week accepts `0` or `7` for Sunday, `1` = Monday ... `6` = Saturday.
/// Follows standard Vixie cron semantics when both `dayOfMonth` and `dayOfWeek` are restricted
/// (matches when EITHER day-of-month OR day-of-week matches).
public struct TriggerCronExpression: Equatable, Hashable, Sendable {
    public let raw: String
    public let minutes: Set<Int>       // 0...59
    public let hours: Set<Int>         // 0...23
    public let daysOfMonth: Set<Int>   // 1...31
    public let months: Set<Int>        // 1...12
    public let daysOfWeek: Set<Int>    // ISO 1 (Mon) ... 7 (Sun)
    public let domWildcard: Bool
    public let dowWildcard: Bool

    public static func parse(_ input: String) -> TriggerCronExpression? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let fields = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard fields.count == 5 else { return nil }

        guard let mins = parseField(fields[0], min: 0, max: 59, isDOW: false),
              let hrs = parseField(fields[1], min: 0, max: 23, isDOW: false),
              let doms = parseField(fields[2], min: 1, max: 31, isDOW: false),
              let mons = parseField(fields[3], min: 1, max: 12, isDOW: false),
              let dows = parseField(fields[4], min: 0, max: 7, isDOW: true) else {
            return nil
        }

        return TriggerCronExpression(
            raw: fields.joined(separator: " "),
            minutes: mins,
            hours: hrs,
            daysOfMonth: doms,
            months: mons,
            daysOfWeek: dows,
            domWildcard: fields[2] == "*",
            dowWildcard: fields[4] == "*"
        )
    }

    public func matches(date: Date, calendar: Calendar) -> Bool {
        let comps = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        guard let month = comps.month,
              let day = comps.day,
              let hour = comps.hour,
              let minute = comps.minute else {
            return false
        }
        guard months.contains(month), hours.contains(hour), minutes.contains(minute) else {
            return false
        }
        let iso = TriggerWeekdays.isoWeekday(for: date, calendar: calendar)
        if domWildcard && dowWildcard {
            return true
        }
        if domWildcard {
            return daysOfWeek.contains(iso)
        }
        if dowWildcard {
            return daysOfMonth.contains(day)
        }
        return daysOfMonth.contains(day) || daysOfWeek.contains(iso)
    }

    /// Returns all matching dates within `[start, end]` at minute resolution (seconds == 0).
    /// Caps search to prevent runaway loops on sparse expressions (e.g. Feb 29).
    public func matchingDates(
        from start: Date,
        through end: Date,
        calendar: Calendar,
        limit: Int = 64
    ) -> [Date] {
        guard start <= end, limit > 0 else { return [] }
        guard var cursor = floorToMinute(start, calendar: calendar) else { return [] }
        if cursor < start {
            guard let nextMin = calendar.date(byAdding: .minute, value: 1, to: cursor) else { return [] }
            cursor = nextMin
        }

        var results: [Date] = []
        var iterations = 0
        let maxIterations = 60_000

        while cursor <= end && results.count < limit && iterations < maxIterations {
            iterations += 1
            let comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: cursor)
            guard let month = comps.month,
                  let day = comps.day,
                  let hour = comps.hour,
                  let minute = comps.minute else {
                break
            }

            if !months.contains(month) {
                guard let nextMonth = startOfNextMonth(after: cursor, calendar: calendar) else { break }
                cursor = nextMonth
                continue
            }

            let iso = TriggerWeekdays.isoWeekday(for: cursor, calendar: calendar)
            let dayMatches: Bool = {
                if domWildcard && dowWildcard { return true }
                if domWildcard { return daysOfWeek.contains(iso) }
                if dowWildcard { return daysOfMonth.contains(day) }
                return daysOfMonth.contains(day) || daysOfWeek.contains(iso)
            }()
            if !dayMatches {
                guard let nextDay = startOfNextDay(after: cursor, calendar: calendar) else { break }
                cursor = nextDay
                continue
            }

            if !hours.contains(hour) {
                guard let nextHour = startOfNextHour(after: cursor, calendar: calendar) else { break }
                cursor = nextHour
                continue
            }

            if minutes.contains(minute) {
                results.append(cursor)
            }

            guard let nextMin = calendar.date(byAdding: .minute, value: 1, to: cursor) else { break }
            cursor = nextMin
        }
        return results
    }

    /// Finds the earliest matching date strictly after `date` within a 4-year horizon.
    public func nextDate(after date: Date, calendar: Calendar) -> Date? {
        guard let start = floorToMinute(date, calendar: calendar),
              let nextMin = calendar.date(byAdding: .minute, value: 1, to: start),
              let horizon = calendar.date(byAdding: .year, value: 4, to: nextMin) else {
            return nil
        }
        return matchingDates(from: nextMin, through: horizon, calendar: calendar, limit: 1).first
    }

    // MARK: - Private Parsing & Stepping

    private static func parseField(_ raw: String, min: Int, max: Int, isDOW: Bool) -> Set<Int>? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        var values = Set<Int>()
        for segment in trimmed.split(separator: ",", omittingEmptySubsequences: false).map(String.init) {
            guard !segment.isEmpty else { return nil }
            let stepParts = segment.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard stepParts.count == 1 || stepParts.count == 2 else { return nil }

            let step: Int
            if stepParts.count == 2 {
                guard let parsedStep = Int(stepParts[1]), parsedStep >= 1 else { return nil }
                step = parsedStep
            } else {
                step = 1
            }

            let rangePart = stepParts[0]
            let lower: Int
            let upper: Int
            if rangePart == "*" {
                lower = min
                upper = isDOW ? 6 : max
            } else if rangePart.contains("-") {
                let bounds = rangePart.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
                guard bounds.count == 2,
                      let a = Int(bounds[0]),
                      let b = Int(bounds[1]),
                      a >= min, a <= max, b >= min, b <= max, a <= b else {
                    return nil
                }
                lower = a
                upper = b
            } else {
                guard let single = Int(rangePart), single >= min, single <= max else { return nil }
                if stepParts.count == 2 {
                    lower = single
                    upper = isDOW ? 7 : max
                } else {
                    lower = single
                    upper = single
                }
            }

            var v = lower
            while v <= upper {
                if isDOW {
                    // Normalize 0 and 7 to ISO Sunday (7)
                    values.insert(v == 0 ? 7 : v)
                } else {
                    values.insert(v)
                }
                v += step
            }
        }
        return values.isEmpty ? nil : values
    }

    private func floorToMinute(_ date: Date, calendar: Calendar) -> Date? {
        var comps = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        comps.second = 0
        comps.nanosecond = 0
        return calendar.date(from: comps)
    }

    private func startOfNextHour(after date: Date, calendar: Calendar) -> Date? {
        guard let floored = floorToMinute(date, calendar: calendar) else { return nil }
        var comps = calendar.dateComponents([.year, .month, .day, .hour], from: floored)
        comps.minute = 0
        comps.second = 0
        guard let hourStart = calendar.date(from: comps) else { return nil }
        return calendar.date(byAdding: .hour, value: 1, to: hourStart)
    }

    private func startOfNextDay(after date: Date, calendar: Calendar) -> Date? {
        let dayStart = calendar.startOfDay(for: date)
        return calendar.date(byAdding: .day, value: 1, to: dayStart)
    }

    private func startOfNextMonth(after date: Date, calendar: Calendar) -> Date? {
        var comps = calendar.dateComponents([.year, .month], from: date)
        comps.day = 1
        comps.hour = 0
        comps.minute = 0
        comps.second = 0
        guard let monthStart = calendar.date(from: comps) else { return nil }
        return calendar.date(byAdding: .month, value: 1, to: monthStart)
    }
}
