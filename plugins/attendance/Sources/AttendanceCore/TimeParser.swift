import Foundation

public enum AttendanceTime {
    /// Maximum supported clock-out minutes from local midnight (30:00 = next day 06:00).
    public static let maxOvernightMinutes = 30 * 60

    public static func dateKey(for date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", comps.year ?? 2026, comps.month ?? 1, comps.day ?? 1)
    }

    public static func dateKey(year: Int, month: Int, day: Int) -> String {
        String(format: "%04d-%02d-%02d", year, month, day)
    }

    public static func parseDateKey(_ raw: String, calendar: Calendar = .current) -> Date? {
        let cleaned = normalizeASCII(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = cleaned.split(separator: "-")
        guard parts.count == 3,
              parts[0].count == 4,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              (2000...2100).contains(year),
              (1...12).contains(month),
              (1...31).contains(day) else {
            return nil
        }
        var comps = DateComponents()
        comps.calendar = calendar
        comps.timeZone = calendar.timeZone
        comps.year = year
        comps.month = month
        comps.day = day
        comps.hour = 0
        comps.minute = 0
        comps.second = 0
        guard let date = calendar.date(from: comps) else { return nil }
        let check = calendar.dateComponents([.year, .month, .day], from: date)
        guard check.year == year, check.month == month, check.day == day else { return nil }
        return date
    }

    public static func canonicalDateKey(_ raw: String, calendar: Calendar = .current) -> String? {
        guard let date = parseDateKey(raw, calendar: calendar) else { return nil }
        return dateKey(for: date, calendar: calendar)
    }

    public static func minutesOfDay(for date: Date, calendar: Calendar = .current) -> Int {
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        return (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
    }

    /// Parses user-entered time strings:
    /// `09:05`, `9:05`, `09:05:30`, `0905`, `09：05`, `24:30`, `+1 00:30`, `次日 00:30`.
    public static func parseTimeMinutes(_ raw: String, allowOvernight: Bool) -> Int? {
        var text = normalizeASCII(raw).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        var extraDayMinutes = 0
        if text.hasPrefix("+1") {
            guard allowOvernight else { return nil }
            extraDayMinutes = 24 * 60
            text = String(text.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if text.hasPrefix("次日") {
            guard allowOvernight else { return nil }
            extraDayMinutes = 24 * 60
            text = String(text.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let hour: Int
        let minute: Int
        if text.contains(":") {
            let parts = text.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2 || parts.count == 3,
                  let h = Int(parts[0]),
                  let m = Int(parts[1]),
                  parts[1].count == 2 || parts[1].count == 1 else {
                return nil
            }
            if parts.count == 3 {
                guard let s = Int(parts[2]), (0...59).contains(s) else { return nil }
            }
            hour = h
            minute = m
        } else if text.count == 4, text.allSatisfy(\.isNumber) {
            guard let h = Int(text.prefix(2)), let m = Int(text.suffix(2)) else { return nil }
            hour = h
            minute = m
        } else {
            return nil
        }

        guard (0...59).contains(minute), (0...30).contains(hour) else { return nil }
        let total = extraDayMinutes + hour * 60 + minute
        if allowOvernight {
            // Explicit next-day notation is a civil clock, distinct from a legacy elapsed-hour entry.
            guard extraDayMinutes > 0 ? hour < 24 : total <= maxOvernightMinutes else { return nil }
        } else {
            guard extraDayMinutes == 0 && total >= 0 && total < 24 * 60 else { return nil }
        }
        return total
    }

    /// Display clock time for lists & subtitles (`09:05`, or `+1 00:30` / `次日 00:30` for overnight).
    public static func formatClockMinutes(_ minutes: Int, locale: AttendanceLocale = .zhHans) -> String {
        let clamped = max(0, minutes)
        if clamped >= 24 * 60 {
            let overflow = clamped - 24 * 60
            let h = overflow / 60
            let m = overflow % 60
            let prefix = locale.t("次日 ", "+1 ")
            return String(format: "%@%02d:%02d", prefix, h, m)
        }
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    /// Compact range display (`09:05–18:35` or `09:05–24:30`).
    public static func formatCompactClockMinutes(_ minutes: Int) -> String {
        let clamped = max(0, minutes)
        return String(format: "%02d:%02d", clamped / 60, clamped % 60)
    }

    /// Round-trip safe time value for form prefill (`09:05` or `24:30`).
    public static func formatFormMinutes(_ minutes: Int) -> String {
        formatCompactClockMinutes(minutes)
    }

    public static func formatClockDate(_ date: Date, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", comps.hour ?? 0, comps.minute ?? 0)
    }

    public static func formatDuration(minutes: Int, compact: Bool = false) -> String {
        let clamped = max(0, minutes)
        let h = clamped / 60
        let m = clamped % 60
        if h == 0 {
            return "\(m)m"
        }
        if compact {
            return String(format: "%dh%02dm", h, m)
        }
        return String(format: "%dh %02dm", h, m)
    }

    public static func formatDecimalHours(minutes: Double) -> String {
        let hours = max(0, minutes) / 60.0
        return String(format: "%.1fh", hours)
    }

    public static func formatCount(_ count: Int) -> String {
        let value = max(0, count)
        let raw = String(value)
        guard raw.count > 3 else { return raw }
        var chars: [Character] = []
        chars.reserveCapacity(raw.count + raw.count / 3)
        for (offset, ch) in raw.reversed().enumerated() {
            if offset > 0 && offset % 3 == 0 {
                chars.append(",")
            }
            chars.append(ch)
        }
        return String(chars.reversed())
    }

    public static func formatDayLabel(_ date: Date, locale: AttendanceLocale, calendar: Calendar = .current) -> String {
        let comps = calendar.dateComponents([.month, .day, .weekday], from: date)
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let weekday = comps.weekday ?? 1 // 1 = Sunday
        if locale.isEnglish {
            let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
            let wd = weekdays[max(0, min(6, weekday - 1))]
            return String(format: "%02d-%02d %@", month, day, wd)
        }
        let weekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let wd = weekdays[max(0, min(6, weekday - 1))]
        return String(format: "%02d-%02d %@", month, day, wd)
    }

    public static func normalizeASCII(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        for scalar in raw.unicodeScalars {
            switch scalar.value {
            case 0xFF10...0xFF19: // Full-width 0-9
                out.unicodeScalars.append(UnicodeScalar(scalar.value - 0xFF10 + 0x30)!)
            case 0xFF1A: // Full-width colon
                out.append(":")
            case 0xFF0D, 0x2013, 0x2014: // Full-width / en / em dash
                out.append("-")
            case 0x3000: // Ideographic space
                out.append(" ")
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }
}
