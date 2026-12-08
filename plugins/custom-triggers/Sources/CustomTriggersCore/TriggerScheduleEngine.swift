import Foundation

public struct ScheduledScriptEvent: Equatable, Hashable, Sendable {
    public let slotKey: String
    public let scriptID: String
    public let scriptName: String
    public let scheduledAt: Date

    public init(slotKey: String, scriptID: String, scriptName: String, scheduledAt: Date) {
        self.slotKey = slotKey
        self.scriptID = scriptID
        self.scriptName = scriptName
        self.scheduledAt = scheduledAt
    }
}

public struct TriggerScheduleSnapshot: Equatable, Sendable {
    public let nextEvent: ScheduledScriptEvent?
    public let nextByScriptID: [String: Date]
    public let armedScheduleCount: Int
    public let timedArmedCount: Int
    public let eventArmedCount: Int
    public let todayRunCount: Int
}

public struct TriggerTickOutcome: Equatable, Sendable {
    public let eventsToRun: [ScheduledScriptEvent]
    public let missedEvents: [ScheduledScriptEvent]
    public let slotKeysToMarkFired: [String]
    public let intervalScriptIDsTriggered: [String]
    public let onceScriptIDsToDisable: [String]
    public let nextWakeupSeconds: TimeInterval?
}

/// Pure, deterministic schedule calculator for Custom Triggers.
/// Supports `manual`, `interval`, `daily`, `workdays`, `weekly`, `monthly`, `once`, and `cron`
/// timed schedules with idempotent slot keys and macOS sleep/wake grace window handling,
/// plus accounting for event-driven triggers (`onWake`, `onLaunch`, `fileWatch`).
public enum TriggerScheduleEngine {
    /// Grace window for clock-based schedules after Mac sleep/wake or dispatch jitter (2 minutes).
    public static let clockGraceSeconds: TimeInterval = 120
    /// Lookahead horizon (8 days covers every weekly schedule including wrap-around).
    public static let lookaheadDays = 8

    public static func buildSnapshot(
        config: CustomTriggersConfig,
        now: Date,
        calendar: Calendar = .current
    ) -> TriggerScheduleSnapshot {
        var nextByScriptID: [String: Date] = [:]
        var soonest: ScheduledScriptEvent?
        var timedArmedCount = 0
        var eventArmedCount = 0

        for script in config.scripts where script.schedule.isArmed {
            if script.schedule.kind.isEventDriven {
                eventArmedCount += 1
                continue
            }
            timedArmedCount += 1
            guard !config.globalPaused else { continue }
            if let nextDate = nextScheduledDate(for: script, firedSlots: config.firedSlots, now: now, calendar: calendar) {
                nextByScriptID[script.id] = nextDate
                let event = ScheduledScriptEvent(
                    slotKey: slotKey(scriptID: script.id, scheduledAt: nextDate, kind: script.schedule.kind, calendar: calendar),
                    scriptID: script.id,
                    scriptName: script.displayName,
                    scheduledAt: nextDate
                )
                if soonest == nil || nextDate < soonest!.scheduledAt {
                    soonest = event
                }
            }
        }

        let todayKey = TriggerTimeHelper.dateKey(now, calendar: calendar)
        let todayRuns = config.logs.filter {
            TriggerTimeHelper.dateKey($0.timestamp, calendar: calendar) == todayKey
                && $0.outcome != .missedDuringSleep
                && $0.outcome != .skippedOverlap
        }.count

        return TriggerScheduleSnapshot(
            nextEvent: soonest,
            nextByScriptID: nextByScriptID,
            armedScheduleCount: timedArmedCount + eventArmedCount,
            timedArmedCount: timedArmedCount,
            eventArmedCount: eventArmedCount,
            todayRunCount: todayRuns
        )
    }

    /// Read-only wakeup delay calculator used when re-arming timers after UI actions.
    /// Unlike `evaluateTick`, if any timed trigger is already due right now it returns `1`s
    /// instead of skipping to the next cycle, so no due trigger is ever dropped or delayed 60s.
    public static func nextWakeupSeconds(
        config: CustomTriggersConfig,
        now: Date,
        calendar: Calendar = .current
    ) -> TimeInterval? {
        let eval = evaluateTick(config: config, now: now, calendar: calendar)
        if !eval.eventsToRun.isEmpty || !eval.missedEvents.isEmpty {
            return 1
        }
        return eval.nextWakeupSeconds
    }

    public static func evaluateTick(
        config: CustomTriggersConfig,
        now: Date,
        calendar: Calendar = .current
    ) -> TriggerTickOutcome {
        let armedTimed = config.scripts.filter { $0.schedule.isArmed && $0.schedule.kind.isTimed }
        guard !armedTimed.isEmpty, !config.globalPaused else {
            return TriggerTickOutcome(
                eventsToRun: [],
                missedEvents: [],
                slotKeysToMarkFired: [],
                intervalScriptIDsTriggered: [],
                onceScriptIDsToDisable: [],
                nextWakeupSeconds: nil
            )
        }

        var eventsToRun: [ScheduledScriptEvent] = []
        var missedEvents: [ScheduledScriptEvent] = []
        var slotKeysToMark: [String] = []
        var intervalTriggered: [String] = []
        var onceToDisable: [String] = []
        var earliestFuture: Date?

        func recordFuture(_ candidate: Date) {
            if earliestFuture == nil || candidate < earliestFuture! {
                earliestFuture = candidate
            }
        }

        for script in armedTimed {
            let floorDate = max(script.schedule.updatedAt, config.lastTickAt ?? script.schedule.updatedAt)

            switch script.schedule.kind {
            case .manual, .onWake, .onLaunch, .fileWatch:
                continue

            case .interval:
                let mins = max(1, min(1440, script.schedule.intervalMinutes ?? 60))
                let intervalSecs = TimeInterval(mins * 60)
                let anchor = script.schedule.lastScheduledAt ?? script.schedule.updatedAt
                let dueAt = anchor.addingTimeInterval(intervalSecs)
                if now >= dueAt {
                    let key = slotKey(scriptID: script.id, scheduledAt: now, kind: .interval, calendar: calendar)
                    eventsToRun.append(ScheduledScriptEvent(
                        slotKey: key,
                        scriptID: script.id,
                        scriptName: script.displayName,
                        scheduledAt: dueAt
                    ))
                    intervalTriggered.append(script.id)
                    recordFuture(now.addingTimeInterval(intervalSecs))
                } else {
                    recordFuture(dueAt)
                }

            case .daily, .workdays, .weekly:
                let candidates = clockCandidates(for: script, around: now, calendar: calendar)
                for candidate in candidates {
                    let key = slotKey(scriptID: script.id, scheduledAt: candidate, kind: script.schedule.kind, calendar: calendar)
                    if config.firedSlots[key] != nil { continue }
                    if candidate <= now {
                        guard candidate >= script.schedule.updatedAt else { continue }
                        let lag = now.timeIntervalSince(candidate)
                        if lag <= clockGraceSeconds {
                            eventsToRun.append(ScheduledScriptEvent(
                                slotKey: key,
                                scriptID: script.id,
                                scriptName: script.displayName,
                                scheduledAt: candidate
                            ))
                            slotKeysToMark.append(key)
                        } else if candidate >= floorDate {
                            missedEvents.append(ScheduledScriptEvent(
                                slotKey: key,
                                scriptID: script.id,
                                scriptName: script.displayName,
                                scheduledAt: candidate
                            ))
                            slotKeysToMark.append(key)
                        }
                    } else {
                        recordFuture(candidate)
                        break
                    }
                }

            case .monthly:
                let candidates = monthlyCandidates(for: script, around: now, calendar: calendar)
                for candidate in candidates {
                    let key = slotKey(scriptID: script.id, scheduledAt: candidate, kind: .monthly, calendar: calendar)
                    if config.firedSlots[key] != nil { continue }
                    if candidate <= now {
                        guard candidate >= script.schedule.updatedAt else { continue }
                        let lag = now.timeIntervalSince(candidate)
                        if lag <= clockGraceSeconds {
                            eventsToRun.append(ScheduledScriptEvent(
                                slotKey: key,
                                scriptID: script.id,
                                scriptName: script.displayName,
                                scheduledAt: candidate
                            ))
                            slotKeysToMark.append(key)
                        } else if candidate >= floorDate {
                            missedEvents.append(ScheduledScriptEvent(
                                slotKey: key,
                                scriptID: script.id,
                                scriptName: script.displayName,
                                scheduledAt: candidate
                            ))
                            slotKeysToMark.append(key)
                        }
                    } else {
                        recordFuture(candidate)
                        break
                    }
                }

            case .once:
                guard let target = script.schedule.onceAt else { continue }
                let key = slotKey(scriptID: script.id, scheduledAt: target, kind: .once, calendar: calendar)
                if config.firedSlots[key] != nil {
                    onceToDisable.append(script.id)
                    continue
                }
                if target <= now {
                    let lag = now.timeIntervalSince(target)
                    if lag <= clockGraceSeconds && target >= script.schedule.updatedAt.addingTimeInterval(-clockGraceSeconds) {
                        eventsToRun.append(ScheduledScriptEvent(
                            slotKey: key,
                            scriptID: script.id,
                            scriptName: script.displayName,
                            scheduledAt: target
                        ))
                        slotKeysToMark.append(key)
                        onceToDisable.append(script.id)
                    } else {
                        if target >= floorDate {
                            missedEvents.append(ScheduledScriptEvent(
                                slotKey: key,
                                scriptID: script.id,
                                scriptName: script.displayName,
                                scheduledAt: target
                            ))
                        }
                        slotKeysToMark.append(key)
                        onceToDisable.append(script.id)
                    }
                } else {
                    recordFuture(target)
                }

            case .cron:
                guard let rawExpr = script.schedule.cronExpression,
                      let expr = TriggerCronExpression.parse(rawExpr) else {
                    continue
                }
                let lookbackStart = max(
                    script.schedule.updatedAt,
                    max(
                        floorDate.addingTimeInterval(-clockGraceSeconds),
                        now.addingTimeInterval(-86_400)
                    )
                )
                let pastMatches = expr.matchingDates(from: lookbackStart, through: now, calendar: calendar, limit: 32)
                var latestMissed: ScheduledScriptEvent?
                for candidate in pastMatches {
                    let key = slotKey(scriptID: script.id, scheduledAt: candidate, kind: .cron, calendar: calendar)
                    if config.firedSlots[key] != nil { continue }
                    let lag = now.timeIntervalSince(candidate)
                    if lag <= clockGraceSeconds {
                        eventsToRun.append(ScheduledScriptEvent(
                            slotKey: key,
                            scriptID: script.id,
                            scriptName: script.displayName,
                            scheduledAt: candidate
                        ))
                        slotKeysToMark.append(key)
                    } else if candidate >= floorDate {
                        // Collapse multiple missed cron slots during long sleep into the latest one.
                        latestMissed = ScheduledScriptEvent(
                            slotKey: key,
                            scriptID: script.id,
                            scriptName: script.displayName,
                            scheduledAt: candidate
                        )
                        slotKeysToMark.append(key)
                    }
                }
                if let latestMissed {
                    missedEvents.append(latestMissed)
                }
                if let nextFuture = expr.nextDate(after: now, calendar: calendar) {
                    recordFuture(nextFuture)
                }
            }
        }

        let wakeup: TimeInterval? = {
            guard let earliestFuture else { return nil }
            let delta = earliestFuture.timeIntervalSince(now)
            return min(60, max(1, ceil(delta)))
        }()

        return TriggerTickOutcome(
            eventsToRun: eventsToRun,
            missedEvents: missedEvents,
            slotKeysToMarkFired: slotKeysToMark,
            intervalScriptIDsTriggered: intervalTriggered,
            onceScriptIDsToDisable: onceToDisable,
            nextWakeupSeconds: wakeup
        )
    }

    public static func nextScheduledDate(
        for script: CustomScriptTrigger,
        firedSlots: [String: Date],
        now: Date,
        calendar: Calendar = .current
    ) -> Date? {
        guard script.schedule.isArmed else { return nil }
        switch script.schedule.kind {
        case .manual, .onWake, .onLaunch, .fileWatch:
            return nil
        case .interval:
            let mins = max(1, min(1440, script.schedule.intervalMinutes ?? 60))
            let anchor = script.schedule.lastScheduledAt ?? script.schedule.updatedAt
            let due = anchor.addingTimeInterval(TimeInterval(mins * 60))
            return due > now ? due : now
        case .daily, .workdays, .weekly:
            for candidate in clockCandidates(for: script, around: now, calendar: calendar) {
                let key = slotKey(scriptID: script.id, scheduledAt: candidate, kind: script.schedule.kind, calendar: calendar)
                if firedSlots[key] != nil { continue }
                if candidate > now {
                    return candidate
                }
            }
            return nil
        case .monthly:
            for candidate in monthlyCandidates(for: script, around: now, calendar: calendar) {
                let key = slotKey(scriptID: script.id, scheduledAt: candidate, kind: .monthly, calendar: calendar)
                if firedSlots[key] != nil { continue }
                if candidate > now {
                    return candidate
                }
            }
            return nil
        case .once:
            guard let target = script.schedule.onceAt else { return nil }
            let key = slotKey(scriptID: script.id, scheduledAt: target, kind: .once, calendar: calendar)
            if firedSlots[key] != nil { return nil }
            return target > now ? target : nil
        case .cron:
            guard let raw = script.schedule.cronExpression,
                  let expr = TriggerCronExpression.parse(raw) else {
                return nil
            }
            return expr.nextDate(after: now, calendar: calendar)
        }
    }

    private static func clockCandidates(
        for script: CustomScriptTrigger,
        around now: Date,
        calendar: Calendar
    ) -> [Date] {
        guard let timeMinutes = script.schedule.timeMinutes else { return [] }
        let hour = timeMinutes / 60
        let minute = timeMinutes % 60
        let startOfToday = calendar.startOfDay(for: now)

        let allowedWeekdays: Set<Int>
        switch script.schedule.kind {
        case .daily:
            allowedWeekdays = Set(1...7)
        case .workdays:
            allowedWeekdays = Set(TriggerWeekdays.workdays)
        case .weekly:
            allowedWeekdays = Set(TriggerWeekdays.sanitize(script.schedule.weekdays))
        case .manual, .interval, .monthly, .once, .cron, .onWake, .onLaunch, .fileWatch:
            return []
        }
        guard !allowedWeekdays.isEmpty else { return [] }

        var dates: [Date] = []
        for offset in -1...lookaheadDays {
            guard let day = calendar.date(byAdding: .day, value: offset, to: startOfToday) else { continue }
            let iso = TriggerWeekdays.isoWeekday(for: day, calendar: calendar)
            guard allowedWeekdays.contains(iso) else { continue }
            var comps = calendar.dateComponents([.year, .month, .day], from: day)
            comps.hour = hour
            comps.minute = minute
            comps.second = 0
            if let candidate = calendar.date(from: comps) {
                dates.append(candidate)
            }
        }
        return dates.sorted()
    }

    private static func monthlyCandidates(
        for script: CustomScriptTrigger,
        around now: Date,
        calendar: Calendar
    ) -> [Date] {
        guard let timeMinutes = script.schedule.timeMinutes else { return [] }
        let configuredDays = TriggerMonthDays.sanitize(script.schedule.monthDays)
        guard !configuredDays.isEmpty else { return [] }

        let hour = timeMinutes / 60
        let minute = timeMinutes % 60
        let baseComps = calendar.dateComponents([.year, .month], from: now)
        guard let startOfCurrentMonth = calendar.date(from: DateComponents(year: baseComps.year, month: baseComps.month, day: 1)) else {
            return []
        }

        var dates: Set<Date> = []
        for monthOffset in -1...3 {
            guard let monthStart = calendar.date(byAdding: .month, value: monthOffset, to: startOfCurrentMonth),
                  let dayRange = calendar.range(of: .day, in: .month, for: monthStart) else {
                continue
            }
            let lastDay = dayRange.upperBound - 1
            let ym = calendar.dateComponents([.year, .month], from: monthStart)
            for configured in configuredDays {
                let actualDay = configured == TriggerMonthDays.lastDaySentinel ? lastDay : configured
                guard dayRange.contains(actualDay) else { continue }
                var comps = DateComponents()
                comps.year = ym.year
                comps.month = ym.month
                comps.day = actualDay
                comps.hour = hour
                comps.minute = minute
                comps.second = 0
                if let date = calendar.date(from: comps) {
                    dates.insert(date)
                }
            }
        }
        return dates.sorted()
    }

    public static func slotKey(
        scriptID: String,
        scheduledAt: Date,
        kind: TriggerScheduleKind,
        calendar: Calendar
    ) -> String {
        if kind == .interval {
            return "interval|\(scriptID)|\(Int(scheduledAt.timeIntervalSince1970))"
        }
        let day = TriggerTimeHelper.dateKey(scheduledAt, calendar: calendar)
        let clock = TriggerTimeHelper.formatClockDate(scheduledAt, calendar: calendar)
        return "\(scriptID)|\(day)|\(clock)"
    }
}
