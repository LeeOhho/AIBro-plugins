import Foundation

// MARK: - Schedule Engine Data Structures

public struct ScheduledWifiEvent: Equatable, Hashable, Sendable {
    public let key: String
    public let action: WifiActionKind
    public let scheduledAt: Date
    public let originalScheduledAt: Date
    public let ruleID: String
    public let ruleName: String
    public let ruleUpdatedAt: Date
    public let isOvernightRecovery: Bool
    public let isSnoozed: Bool
    public let windowEndAt: Date?
    public let windowEndKey: String?

    public init(
        key: String,
        action: WifiActionKind,
        scheduledAt: Date,
        originalScheduledAt: Date,
        ruleID: String,
        ruleName: String,
        ruleUpdatedAt: Date,
        isOvernightRecovery: Bool = false,
        isSnoozed: Bool = false,
        windowEndAt: Date? = nil,
        windowEndKey: String? = nil
    ) {
        self.key = key
        self.action = action
        self.scheduledAt = scheduledAt
        self.originalScheduledAt = originalScheduledAt
        self.ruleID = ruleID
        self.ruleName = ruleName
        self.ruleUpdatedAt = ruleUpdatedAt
        self.isOvernightRecovery = isOvernightRecovery
        self.isSnoozed = isSnoozed
        self.windowEndAt = windowEndAt
        self.windowEndKey = windowEndKey
    }
}

public struct MergedOfflineInterval: Equatable, Sendable {
    public let start: Date
    public let end: Date
    public let startKey: String
    public let endKey: String
    public let startRuleID: String
    public let startRuleName: String
    public let startRuleUpdatedAt: Date
    public let endRuleID: String
    public let endRuleName: String
    public let endRuleUpdatedAt: Date
    public let originalStart: Date
    public let isOvernightEnd: Bool
    public let isSnoozed: Bool
}

public struct WeeklyCoverageDay: Equatable, Sendable {
    public let isoWeekday: Int
    public let date: Date
    public let offlineMinutes: Int
    public let isToday: Bool
    public let isWorkday: Bool

    public var fraction: Double {
        min(1.0, max(0.0, Double(offlineMinutes) / 1440.0))
    }
}

public struct ScheduleSnapshot: Equatable, Sendable {
    public let nextEvent: ScheduledWifiEvent?
    public let nextTurnOff: ScheduledWifiEvent?
    public let nextTurnOn: ScheduledWifiEvent?
    public let activeOfflineInterval: MergedOfflineInterval?
    public let isManualOverride: Bool
    public let isTodayWorkday: Bool
    public let isTodaySkipped: Bool
    public let enabledRuleCount: Int
    public let totalRuleCount: Int
    public let todayActiveRuleCount: Int
    public let weeklyCoverage: [WeeklyCoverageDay]
    public let wifiMatchStatus: WifiMatchStatus
    public let isPendingWifiRecovery: Bool
}

public struct ScheduleTickOutcome: Equatable, Sendable {
    public let actionToExecute: ScheduledWifiEvent?
    public let actionSource: WifiLogSource
    public let wifiMatchStatus: WifiMatchStatus
    public let missedOffEventsToLog: [ScheduledWifiEvent]
    public let skippedByWifiFilterEvents: [ScheduledWifiEvent]
    public let eventKeysToMarkFired: [String]
    public let warningEvent: ScheduledWifiEvent?
    public let shouldClearExpiredSnooze: Bool
    public let shouldClearExpiredSkipDate: Bool
    public let nextWakeupSeconds: TimeInterval
}

// MARK: - Pure Scheduling Engine

public enum WifiScheduleEngine {
    public static let turnOffGraceSeconds: TimeInterval = 5 * 60
    public static let turnOnWakeRecoveryWindowSeconds: TimeInterval = 12 * 3600
    public static let preDisconnectWarningSeconds: TimeInterval = 60

    public static func eventKey(ruleID: String, action: WifiActionKind, dateKey: String, minuteOfDay: Int) -> String {
        "\(ruleID)|\(action.rawValue)|\(dateKey)|\(ScheduleTime.formatClockMinutes(minuteOfDay))"
    }

    // MARK: - Interval & Event Expansion

    public static func buildTimeline(
        config: WifiScheduleConfig,
        referenceDate: Date,
        dayOffsetStart: Int = -2,
        dayOffsetEnd: Int = 8,
        respectRuntimeOverrides: Bool = true,
        locale: ScheduleLocale = .zhHans,
        calendar: Calendar = .current
    ) -> (intervals: [MergedOfflineInterval], events: [ScheduledWifiEvent]) {
        let enabledRules = config.rules.filter(\.enabled)
        guard !enabledRules.isEmpty else { return ([], []) }

        let todayStart = calendar.startOfDay(for: referenceDate)
        let skippedKey = respectRuntimeOverrides ? config.skippedDateKey : nil
        let snooze = respectRuntimeOverrides ? config.snooze : nil

        var rawIntervals: [MergedOfflineInterval] = []
        var standaloneEvents: [ScheduledWifiEvent] = []

        for offset in dayOffsetStart...dayOffsetEnd {
            guard let dayStart = calendar.date(byAdding: .day, value: offset, to: todayStart) else { continue }
            let isoDay = ScheduleWeekdays.isoWeekday(for: dayStart, calendar: calendar)
            let dayKey = ScheduleTime.dateKey(for: dayStart, calendar: calendar)
            let isDaySkipped = (skippedKey != nil && skippedKey == dayKey)

            for rule in enabledRules {
                let activeDays = rule.effectiveWeekdays(workdays: config.workdays)
                guard activeDays.contains(isoDay) else { continue }
                let label = rule.displayName(locale: locale)

                if let offMins = rule.offTimeMinutes, let onMins = rule.onTimeMinutes {
                    if isDaySkipped { continue }

                    let originalStart = ScheduleTime.date(on: dayStart, minuteOfDay: offMins, calendar: calendar)
                    let endDayStart: Date
                    let isOvernight: Bool
                    if onMins > offMins {
                        endDayStart = dayStart
                        isOvernight = false
                    } else {
                        endDayStart = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
                        isOvernight = true
                    }
                    let endDate = ScheduleTime.date(on: endDayStart, minuteOfDay: onMins, calendar: calendar)
                    let endDayKey = ScheduleTime.dateKey(for: endDayStart, calendar: calendar)

                    let startKey = eventKey(ruleID: rule.id, action: .turnOff, dateKey: dayKey, minuteOfDay: offMins)
                    let endKey = eventKey(ruleID: rule.id, action: .turnOn, dateKey: endDayKey, minuteOfDay: onMins)

                    var effectiveStart = originalStart
                    var isSnoozed = false
                    if let snooze, snooze.eventKey == startKey {
                        if snooze.delayedUntil >= endDate {
                            continue
                        }
                        if snooze.delayedUntil > effectiveStart {
                            effectiveStart = snooze.delayedUntil
                            isSnoozed = true
                        }
                    }

                    rawIntervals.append(
                        MergedOfflineInterval(
                            start: effectiveStart,
                            end: endDate,
                            startKey: startKey,
                            endKey: endKey,
                            startRuleID: rule.id,
                            startRuleName: label,
                            startRuleUpdatedAt: rule.updatedAt,
                            endRuleID: rule.id,
                            endRuleName: label,
                            endRuleUpdatedAt: rule.updatedAt,
                            originalStart: originalStart,
                            isOvernightEnd: isOvernight,
                            isSnoozed: isSnoozed
                        )
                    )
                } else if let offMins = rule.offTimeMinutes {
                    if isDaySkipped { continue }

                    let originalTime = ScheduleTime.date(on: dayStart, minuteOfDay: offMins, calendar: calendar)
                    let key = eventKey(ruleID: rule.id, action: .turnOff, dateKey: dayKey, minuteOfDay: offMins)
                    var effectiveTime = originalTime
                    var isSnoozed = false
                    if let snooze, snooze.eventKey == key, snooze.delayedUntil > effectiveTime {
                        effectiveTime = snooze.delayedUntil
                        isSnoozed = true
                    }

                    standaloneEvents.append(
                        ScheduledWifiEvent(
                            key: key,
                            action: .turnOff,
                            scheduledAt: effectiveTime,
                            originalScheduledAt: originalTime,
                            ruleID: rule.id,
                            ruleName: label,
                            ruleUpdatedAt: rule.updatedAt,
                            isOvernightRecovery: false,
                            isSnoozed: isSnoozed,
                            windowEndAt: nil,
                            windowEndKey: nil
                        )
                    )
                } else if let onMins = rule.onTimeMinutes {
                    if isDaySkipped { continue }

                    let time = ScheduleTime.date(on: dayStart, minuteOfDay: onMins, calendar: calendar)
                    let key = eventKey(ruleID: rule.id, action: .turnOn, dateKey: dayKey, minuteOfDay: onMins)
                    standaloneEvents.append(
                        ScheduledWifiEvent(
                            key: key,
                            action: .turnOn,
                            scheduledAt: time,
                            originalScheduledAt: time,
                            ruleID: rule.id,
                            ruleName: label,
                            ruleUpdatedAt: rule.updatedAt,
                            isOvernightRecovery: false,
                            isSnoozed: false,
                            windowEndAt: nil,
                            windowEndKey: nil
                        )
                    )
                }
            }
        }

        let sortedIntervals = rawIntervals.sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            return $0.end < $1.end
        }

        var merged: [MergedOfflineInterval] = []
        for interval in sortedIntervals {
            if let last = merged.last, interval.start <= last.end {
                let takesNewEnd = interval.end >= last.end
                let combined = MergedOfflineInterval(
                    start: last.start,
                    end: takesNewEnd ? interval.end : last.end,
                    startKey: last.startKey,
                    endKey: takesNewEnd ? interval.endKey : last.endKey,
                    startRuleID: last.startRuleID,
                    startRuleName: last.startRuleName,
                    startRuleUpdatedAt: min(last.startRuleUpdatedAt, interval.startRuleUpdatedAt),
                    endRuleID: takesNewEnd ? interval.endRuleID : last.endRuleID,
                    endRuleName: takesNewEnd ? interval.endRuleName : last.endRuleName,
                    endRuleUpdatedAt: takesNewEnd ? interval.endRuleUpdatedAt : last.endRuleUpdatedAt,
                    originalStart: last.originalStart,
                    isOvernightEnd: takesNewEnd ? interval.isOvernightEnd : last.isOvernightEnd,
                    isSnoozed: last.isSnoozed
                )
                merged[merged.count - 1] = combined
            } else {
                merged.append(interval)
            }
        }

        var events: [ScheduledWifiEvent] = []
        events.reserveCapacity(merged.count * 2 + standaloneEvents.count)
        for interval in merged {
            events.append(
                ScheduledWifiEvent(
                    key: interval.startKey,
                    action: .turnOff,
                    scheduledAt: interval.start,
                    originalScheduledAt: interval.originalStart,
                    ruleID: interval.startRuleID,
                    ruleName: interval.startRuleName,
                    ruleUpdatedAt: interval.startRuleUpdatedAt,
                    isOvernightRecovery: false,
                    isSnoozed: interval.isSnoozed,
                    windowEndAt: interval.end,
                    windowEndKey: interval.endKey
                )
            )
            events.append(
                ScheduledWifiEvent(
                    key: interval.endKey,
                    action: .turnOn,
                    scheduledAt: interval.end,
                    originalScheduledAt: interval.end,
                    ruleID: interval.endRuleID,
                    ruleName: interval.endRuleName,
                    ruleUpdatedAt: interval.endRuleUpdatedAt,
                    isOvernightRecovery: interval.isOvernightEnd,
                    isSnoozed: false,
                    windowEndAt: nil,
                    windowEndKey: nil
                )
            )
        }

        for ev in standaloneEvents {
            let duplicated = events.contains {
                $0.action == ev.action && abs($0.scheduledAt.timeIntervalSince(ev.scheduledAt)) < 1
            }
            if !duplicated {
                events.append(ev)
            }
        }

        events.sort { lhs, rhs in
            if lhs.scheduledAt != rhs.scheduledAt { return lhs.scheduledAt < rhs.scheduledAt }
            if lhs.action != rhs.action { return lhs.action == .turnOff }
            return lhs.key < rhs.key
        }

        return (merged, events)
    }

    // MARK: - Tick Evaluation (Edge-Triggered, Idempotent, Sleep-Safe, Wi-Fi Allowlist Gated)

    public static func evaluateTick(
        config: WifiScheduleConfig,
        hardware: WifiHardwareStatus,
        now: Date,
        alertMode: DisconnectAlertMode,
        locale: ScheduleLocale = .zhHans,
        calendar: Calendar = .current
    ) -> ScheduleTickOutcome {
        let todayKey = ScheduleTime.dateKey(for: now, calendar: calendar)
        let shouldClearExpiredSkipDate: Bool = {
            guard let skipped = config.skippedDateKey else { return false }
            return skipped < todayKey
        }()

        let shouldClearExpiredSnooze: Bool = {
            guard let snooze = config.snooze else { return false }
            return config.firedEventKeys[snooze.eventKey] != nil || now.timeIntervalSince(snooze.delayedUntil) > turnOffGraceSeconds
        }()

        let wifiMatchStatus = WifiSSIDMatcher.evaluate(allowedSSIDs: config.allowedSSIDs, hardware: hardware)

        guard !config.globalPaused else {
            return ScheduleTickOutcome(
                actionToExecute: nil,
                actionSource: .scheduled,
                wifiMatchStatus: wifiMatchStatus,
                missedOffEventsToLog: [],
                skippedByWifiFilterEvents: [],
                eventKeysToMarkFired: [],
                warningEvent: nil,
                shouldClearExpiredSnooze: shouldClearExpiredSnooze,
                shouldClearExpiredSkipDate: shouldClearExpiredSkipDate,
                nextWakeupSeconds: 30
            )
        }

        let (intervals, events) = buildTimeline(
            config: config,
            referenceDate: now,
            dayOffsetStart: -2,
            dayOffsetEnd: 8,
            respectRuntimeOverrides: true,
            locale: locale,
            calendar: calendar
        )

        var keysToMarkFired: [String] = []
        var freshDueEvents: [ScheduledWifiEvent] = []
        var missedOffToLog: [ScheduledWifiEvent] = []
        var skippedByWifiFilter: [ScheduledWifiEvent] = []
        var wakeRecoveryTurnOn: ScheduledWifiEvent?

        for event in events where event.scheduledAt <= now {
            if config.firedEventKeys[event.key] != nil {
                continue
            }
            if event.scheduledAt < event.ruleUpdatedAt {
                continue
            }

            let age = now.timeIntervalSince(event.scheduledAt)
            if age <= turnOffGraceSeconds {
                freshDueEvents.append(event)
                keysToMarkFired.append(event.key)
            } else {
                keysToMarkFired.append(event.key)
                switch event.action {
                case .turnOff:
                    if age <= turnOnWakeRecoveryWindowSeconds && wifiMatchStatus.isAllowedForScheduledOff {
                        missedOffToLog.append(event)
                    }
                case .turnOn:
                    if age <= turnOnWakeRecoveryWindowSeconds {
                        wakeRecoveryTurnOn = event
                    }
                }
            }
        }

        let insideActiveOfflineWindow = intervals.contains { $0.start <= now && now < $0.end }

        var actionToExecute: ScheduledWifiEvent?
        var actionSource: WifiLogSource = .scheduled

        if let latestFresh = freshDueEvents.last {
            if isAllowedByWifiFilter(
                event: latestFresh,
                wifiMatchStatus: wifiMatchStatus,
                config: config,
                hardware: hardware,
                now: now
            ) {
                actionToExecute = latestFresh
                actionSource = .scheduled
            } else if latestFresh.action == .turnOff || !hardware.isPowerOn {
                skippedByWifiFilter.append(latestFresh)
            }
        } else if let recoveryOn = wakeRecoveryTurnOn,
                  !insideActiveOfflineWindow,
                  hardware.hasWifiInterface,
                  !hardware.isPowerOn {
            if isAllowedByWifiFilter(
                event: recoveryOn,
                wifiMatchStatus: wifiMatchStatus,
                config: config,
                hardware: hardware,
                now: now
            ) {
                actionToExecute = recoveryOn
                actionSource = .wakeRecovery
            } else {
                skippedByWifiFilter.append(recoveryOn)
            }
        }

        // Only send pre-disconnect 60s warning when current Wi-Fi matches the allowlist (or unrestricted).
        let firedSet = Set(config.firedEventKeys.keys).union(keysToMarkFired)
        let upcomingEvents = events.filter { $0.scheduledAt > now && !firedSet.contains($0.key) }
        let nextTurnOff = upcomingEvents.first { $0.action == .turnOff }

        var warningEvent: ScheduledWifiEvent?
        if alertMode.warnsBeforeDisconnect,
           hardware.hasWifiInterface,
           hardware.isPowerOn,
           wifiMatchStatus.isAllowedForScheduledOff,
           let nextTurnOff {
            let lead = nextTurnOff.scheduledAt.timeIntervalSince(now)
            if lead > 0 && lead <= preDisconnectWarningSeconds && config.warnedEventKeys[nextTurnOff.key] == nil {
                warningEvent = nextTurnOff
            }
        }

        let nextWakeup = computeNextWakeupSeconds(
            now: now,
            upcomingEvents: upcomingEvents,
            nextTurnOff: nextTurnOff,
            calendar: calendar
        )

        return ScheduleTickOutcome(
            actionToExecute: actionToExecute,
            actionSource: actionSource,
            wifiMatchStatus: wifiMatchStatus,
            missedOffEventsToLog: missedOffToLog,
            skippedByWifiFilterEvents: skippedByWifiFilter,
            eventKeysToMarkFired: keysToMarkFired,
            warningEvent: warningEvent,
            shouldClearExpiredSnooze: shouldClearExpiredSnooze,
            shouldClearExpiredSkipDate: shouldClearExpiredSkipDate,
            nextWakeupSeconds: nextWakeup
        )
    }

    public static func isAllowedByWifiFilter(
        event: ScheduledWifiEvent,
        wifiMatchStatus: WifiMatchStatus,
        config: WifiScheduleConfig,
        hardware: WifiHardwareStatus,
        now: Date
    ) -> Bool {
        switch wifiMatchStatus {
        case .unrestricted, .matched:
            return true
        case .notMatched, .unavailable:
            switch event.action {
            case .turnOff:
                return false
            case .turnOn:
                // Allow closed-loop recovery when Wi-Fi was turned off earlier while connected to an allowed Wi-Fi
                // (while Wi-Fi is OFF it has no active SSID).
                if config.pendingAllowedWifiRecoveryKeys[event.key] != nil {
                    return true
                }
                if let lastOffAt = config.pendingAllowedWifiDisconnectAt,
                   !hardware.isPowerOn,
                   now.timeIntervalSince(lastOffAt) >= 0,
                   now.timeIntervalSince(lastOffAt) <= 36 * 3600 {
                    return true
                }
                return false
            }
        }
    }

    // MARK: - UI Snapshot & Weekly Coverage

    public static func buildSnapshot(
        config: WifiScheduleConfig,
        hardware: WifiHardwareStatus,
        now: Date,
        locale: ScheduleLocale = .zhHans,
        calendar: Calendar = .current
    ) -> ScheduleSnapshot {
        let enabledRules = config.rules.filter(\.enabled)
        let todayIso = ScheduleWeekdays.isoWeekday(for: now, calendar: calendar)
        let workdaySet = Set(ScheduleWeekdays.sanitize(config.workdays))
        let isTodayWorkday = workdaySet.contains(todayIso)
        let isTodaySkipped = config.isSkippedToday(now: now, calendar: calendar)

        let todayActiveRuleCount = enabledRules.filter {
            $0.effectiveWeekdays(workdays: config.workdays).contains(todayIso)
        }.count

        let weeklyCoverage = buildWeeklyCoverage(config: config, now: now, locale: locale, calendar: calendar)
        let wifiMatchStatus = WifiSSIDMatcher.evaluate(allowedSSIDs: config.allowedSSIDs, hardware: hardware)
        let isPendingRecovery: Bool = {
            guard config.hasWifiRestriction, !hardware.isPowerOn else { return false }
            if !config.pendingAllowedWifiRecoveryKeys.isEmpty { return true }
            if let lastOff = config.pendingAllowedWifiDisconnectAt, now.timeIntervalSince(lastOff) <= 36 * 3600 {
                return true
            }
            return false
        }()

        guard !config.globalPaused else {
            return ScheduleSnapshot(
                nextEvent: nil,
                nextTurnOff: nil,
                nextTurnOn: nil,
                activeOfflineInterval: nil,
                isManualOverride: false,
                isTodayWorkday: isTodayWorkday,
                isTodaySkipped: isTodaySkipped,
                enabledRuleCount: enabledRules.count,
                totalRuleCount: config.rules.count,
                todayActiveRuleCount: todayActiveRuleCount,
                weeklyCoverage: weeklyCoverage,
                wifiMatchStatus: wifiMatchStatus,
                isPendingWifiRecovery: isPendingRecovery
            )
        }

        let (intervals, events) = buildTimeline(
            config: config,
            referenceDate: now,
            dayOffsetStart: -2,
            dayOffsetEnd: 8,
            respectRuntimeOverrides: true,
            locale: locale,
            calendar: calendar
        )

        let upcoming = events.filter {
            $0.scheduledAt > now && config.firedEventKeys[$0.key] == nil
        }

        let nextEvent = upcoming.first
        let nextTurnOff = upcoming.first { $0.action == .turnOff }
        let nextTurnOn = upcoming.first { $0.action == .turnOn }

        let activeInterval = intervals.first { $0.start <= now && now < $0.end }
        let isManualOverride: Bool = {
            guard let activeInterval else { return false }
            let startAlreadyFired = config.firedEventKeys[activeInterval.startKey] != nil
            return startAlreadyFired
                && hardware.hasWifiInterface
                && hardware.isPowerOn
                && wifiMatchStatus.isAllowedForScheduledOff
        }()

        return ScheduleSnapshot(
            nextEvent: nextEvent,
            nextTurnOff: nextTurnOff,
            nextTurnOn: nextTurnOn,
            activeOfflineInterval: activeInterval,
            isManualOverride: isManualOverride,
            isTodayWorkday: isTodayWorkday,
            isTodaySkipped: isTodaySkipped,
            enabledRuleCount: enabledRules.count,
            totalRuleCount: config.rules.count,
            todayActiveRuleCount: todayActiveRuleCount,
            weeklyCoverage: weeklyCoverage,
            wifiMatchStatus: wifiMatchStatus,
            isPendingWifiRecovery: isPendingRecovery
        )
    }

    public static func buildWeeklyCoverage(
        config: WifiScheduleConfig,
        now: Date,
        locale: ScheduleLocale = .zhHans,
        calendar: Calendar = .current
    ) -> [WeeklyCoverageDay] {
        let todayStart = calendar.startOfDay(for: now)
        let todayIso = ScheduleWeekdays.isoWeekday(for: now, calendar: calendar)
        let daysSinceMonday = todayIso - 1
        let mondayStart = calendar.date(byAdding: .day, value: -daysSinceMonday, to: todayStart) ?? todayStart
        let workdaySet = Set(ScheduleWeekdays.sanitize(config.workdays))

        let (intervals, _) = buildTimeline(
            config: config,
            referenceDate: mondayStart,
            dayOffsetStart: -1,
            dayOffsetEnd: 7,
            respectRuntimeOverrides: false,
            locale: locale,
            calendar: calendar
        )

        return (0..<7).map { offset in
            let dayStart = calendar.date(byAdding: .day, value: offset, to: mondayStart) ?? mondayStart
            let dayEnd = calendar.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86_400)
            let isoDay = offset + 1

            var totalSeconds: TimeInterval = 0
            for interval in intervals {
                let overlapStart = max(interval.start, dayStart)
                let overlapEnd = min(interval.end, dayEnd)
                if overlapEnd > overlapStart {
                    totalSeconds += overlapEnd.timeIntervalSince(overlapStart)
                }
            }
            let minutes = min(1440, Int((totalSeconds / 60.0).rounded()))
            return WeeklyCoverageDay(
                isoWeekday: isoDay,
                date: dayStart,
                offlineMinutes: minutes,
                isToday: isoDay == todayIso,
                isWorkday: workdaySet.contains(isoDay)
            )
        }
    }

    private static func computeNextWakeupSeconds(
        now: Date,
        upcomingEvents: [ScheduledWifiEvent],
        nextTurnOff: ScheduledWifiEvent?,
        calendar: Calendar
    ) -> TimeInterval {
        var candidates: [TimeInterval] = [30.0]

        if let first = upcomingEvents.first {
            let delta = first.scheduledAt.timeIntervalSince(now)
            if delta > 0 {
                candidates.append(delta)
                if delta <= 600 {
                    candidates.append(min(delta, 15.0))
                }
            }
        }

        if let nextTurnOff {
            let warnDelta = nextTurnOff.scheduledAt.timeIntervalSince(now) - preDisconnectWarningSeconds
            if warnDelta > 0 {
                candidates.append(warnDelta)
            }
            let fiveMinDelta = nextTurnOff.scheduledAt.timeIntervalSince(now) - 300
            if fiveMinDelta > 0 {
                candidates.append(fiveMinDelta)
            }
        }

        let todayStart = calendar.startOfDay(for: now)
        if let nextMidnight = calendar.date(byAdding: .day, value: 1, to: todayStart) {
            let midnightDelta = nextMidnight.timeIntervalSince(now)
            if midnightDelta > 0 {
                candidates.append(midnightDelta)
            }
        }

        let shortest = candidates.min() ?? 30.0
        return max(1.0, min(30.0, shortest))
    }
}
