import Foundation

public enum MarketSessionState: String, Sendable, Equatable {
    case open
    case closed

    public func label(for market: MarketKind, locale: MarketLocale) -> String {
        switch (market, self) {
        case (.goldGlobal, .open), (.goldCN, .open):
            return locale.t("实时", "Live")
        case (.goldGlobal, .closed), (.goldCN, .closed):
            return locale.t("休市", "Closed")
        case (.hkIndex, .open), (.hkStock, .open):
            return locale.t("延迟 15m", "15m delay")
        case (.hkIndex, .closed), (.hkStock, .closed):
            return locale.t("已收盘", "Closed")
        case (.cnIndex, .open), (.cnStock, .open):
            return locale.t("盘中", "Open")
        case (.cnIndex, .closed), (.cnStock, .closed):
            return locale.t("已收盘", "Closed")
        case (.usIndex, .open), (.usStock, .open):
            return locale.t("盘中", "Open")
        case (.usIndex, .closed), (.usStock, .closed):
            return locale.t("已休市", "Closed")
        }
    }
}

/// Timezone-aware market hours estimator for adaptive polling backoff & quiet badges.
public enum MarketSchedule {
    private static let shanghaiTZ = TimeZone(identifier: "Asia/Shanghai") ?? TimeZone(secondsFromGMT: 8 * 3600)!
    private static let newYorkTZ = TimeZone(identifier: "America/New_York") ?? TimeZone(secondsFromGMT: -5 * 3600)!

    public static func sessionState(for market: MarketKind, at date: Date = .now) -> MarketSessionState {
        switch market {
        case .cnIndex, .cnStock:
            let (weekday, mins) = weekdayAndMinutes(in: shanghaiTZ, at: date)
            guard (2...6).contains(weekday) else { return .closed }
            let morning = (9 * 60 + 25)...(11 * 60 + 30)
            let afternoon = (13 * 60)...(15 * 60)
            return (morning.contains(mins) || afternoon.contains(mins)) ? .open : .closed

        case .hkIndex, .hkStock:
            let (weekday, mins) = weekdayAndMinutes(in: shanghaiTZ, at: date)
            guard (2...6).contains(weekday) else { return .closed }
            let morning = (9 * 60 + 30)...(12 * 60)
            let afternoon = (13 * 60)...(16 * 60)
            return (morning.contains(mins) || afternoon.contains(mins)) ? .open : .closed

        case .usIndex, .usStock:
            let (weekday, mins) = weekdayAndMinutes(in: newYorkTZ, at: date)
            guard (2...6).contains(weekday) else { return .closed }
            let regular = (9 * 60 + 30)...(16 * 60)
            return regular.contains(mins) ? .open : .closed

        case .goldCN:
            // Shanghai Gold Exchange: Mon-Fri 09:00-15:30, Mon-Thu night 20:00-02:30 (next morning Tue-Fri)
            let (weekday, mins) = weekdayAndMinutes(in: shanghaiTZ, at: date)
            if (2...6).contains(weekday) && ((9 * 60)...(15 * 60 + 30)).contains(mins) {
                return .open
            }
            if (2...5).contains(weekday) && mins >= 20 * 60 {
                return .open
            }
            if (3...6).contains(weekday) && mins <= 2 * 60 + 30 {
                return .open
            }
            return .closed

        case .goldGlobal:
            // Spot Gold trades nearly 24x5: Sun 18:00 ET -> Fri 17:00 ET (1h break 17:00-18:00 ET daily)
            let (weekday, mins) = weekdayAndMinutes(in: newYorkTZ, at: date)
            if weekday == 7 { return .closed } // Saturday
            if weekday == 1 { return mins >= 18 * 60 ? .open : .closed } // Sunday open 18:00 ET
            if weekday == 6 { return mins < 17 * 60 ? .open : .closed }  // Friday close 17:00 ET
            return (mins >= 17 * 60 && mins < 18 * 60) ? .closed : .open
        }
    }

    /// Adaptive snapshot polling cadence:
    /// - Active UI viewing while any watched market (incl. 24x5 spot gold / US futures) is open: 5s
    /// - Background idle while open: 15s
    /// - Full weekend closure: 300s backoff
    public static func recommendedSnapshotInterval(
        for instruments: [MarketInstrument],
        isUIActive: Bool = false,
        at date: Date = .now
    ) -> TimeInterval {
        let anyOpen = instruments.contains { sessionState(for: $0.market, at: date) == .open }
        guard anyOpen else { return 300 }
        return isUIActive ? 5 : 15
    }

    /// Preserve the first open quote when a five-minute closed window crosses a market opening.
    static func nextPollInterval(
        for instruments: [MarketInstrument], isUIActive: Bool, at date: Date
    ) -> TimeInterval {
        let base = recommendedSnapshotInterval(for: instruments, isUIActive: isUIActive, at: date)
        guard base == 300 else { return base }
        let minute = (date.timeIntervalSince1970 / 60).rounded(.down) * 60
        for offset in 1...5 {
            let next = Date(timeIntervalSince1970: minute + 60 * Double(offset))
            if instruments.contains(where: { sessionState(for: $0.market, at: next) == .open }) {
                return max(1, next.timeIntervalSince(date))
            }
        }
        return base
    }

    /// Adaptive trend polling cadence: 60s for intraday when open, 5–10 minutes for multi-day or closed markets.
    public static func recommendedTrendInterval(
        for instruments: [MarketInstrument],
        range: MarketRange,
        at date: Date = .now
    ) -> TimeInterval {
        let anyOpen = instruments.contains { sessionState(for: $0.market, at: date) == .open }
        if !anyOpen { return 600 }
        return range == .intraday ? 60 : 300
    }

    private static func weekdayAndMinutes(in tz: TimeZone, at date: Date) -> (Int, Int) {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let comps = cal.dateComponents([.weekday, .hour, .minute], from: date)
        let weekday = comps.weekday ?? 1 // 1 = Sun, 2 = Mon, ..., 7 = Sat
        let mins = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        return (weekday, mins)
    }
}
