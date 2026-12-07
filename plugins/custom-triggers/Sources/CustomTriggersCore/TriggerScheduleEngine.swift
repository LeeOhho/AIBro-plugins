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
    public let todayRunCount: Int
}

public struct TriggerTickOutcome: Equatable, Sendable {
    public let eventsToRun: [ScheduledScriptEvent]
    public let missedEvents: [ScheduledScriptEvent]
    public let slotKeysToMarkFired: [String]
    public let intervalScriptIDsTriggered: [String]
    public let nextWakeupSeconds: TimeInterval?
}

/// Pure, deterministic schedule calculator for Custom Triggers.
/// Supports `manual`, `interval`, `daily`, `workdays`, and `weekly` schedules with
/// idempotent slot keys and macOS sleep/wake grace window handling.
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
        var armedCount = 0

        for script in config.scripts where script.schedule.isArmed {
            armedCount += 1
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
            armedScheduleCount: armedCount,
            todayRunCount: todayRuns
        )
    }

    public static func evaluateTick(
        config: CustomTriggersConfig,
        now: Date,
        calendar: Calendar = .current
    ) -> TriggerTickOutcome {
        let armedScripts = config.scripts.filter { $0.schedule.isArmed }
        guard !armedScripts.isEmpty, !config.globalPaused else {
            return TriggerTickOutcome(
                eventsToRun: [],
                missedEvents: [],
                slotKeysToMarkFired: [],
                intervalScriptIDsTriggered: [],
                nextWakeupSeconds: nil
            )
        }

        var eventsToRun: [ScheduledScriptEvent] = []
        var missedEvents: [ScheduledScriptEvent] = []
        var slotKeysToMark: [String] = []
        var intervalTriggered: [String] = []
        var earliestFuture: Date?

        for script in armedScripts {
            switch script.schedule.kind {
            case .manual:
                continue

            case .interval:
                let mins = max(1, min(1440, script.schedule.intervalMinutes ?? 60))
                let intervalSecs = TimeInterval(mins * 60)
                let anchor = script.schedule.lastScheduledAt ?? script.schedule.updatedAt
                let dueAt = anchor.addingTimeInterval(intervalSecs)
                if now >= dueAt {
                    let key = "interval|\(script.id)|\(Int(now.timeIntervalSince1970))"
                    eventsToRun.append(ScheduledScriptEvent(
                        slotKey: key,
                        scriptID: script.id,
                        scriptName: script.displayName,
                        scheduledAt: dueAt
                    ))
                    intervalTriggered.append(script.id)
                    let nextFuture = now.addingTimeInterval(intervalSecs)
                    if earliestFuture == nil || nextFuture < earliestFuture! {
                        earliestFuture = nextFuture
                    }
                } else {
                    if earliestFuture == nil || dueAt < earliestFuture! {
                        earliestFuture = dueAt
                    }
                }

            case .daily, .workdays, .weekly:
                let candidates = clockCandidates(for: script, around: now, calendar: calendar)
                let floorDate = max(script.schedule.updatedAt, config.lastTickAt ?? script.schedule.updatedAt)
                for candidate in candidates {
                    let key = slotKey(scriptID: script.id, scheduledAt: candidate, kind: script.schedule.kind, calendar: calendar)
                    if config.firedSlots[key] != nil {
                        continue
                    }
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
                        if earliestFuture == nil || candidate < earliestFuture! {
                            earliestFuture = candidate
                        }
                        break
                    }
                }
            }
        }

        let wakeup: TimeInterval? = {
            guard let earliestFuture else { return 60 }
            let delta = earliestFuture.timeIntervalSince(now)
            return min(60, max(1, ceil(delta)))
        }()

        return TriggerTickOutcome(
            eventsToRun: eventsToRun,
            missedEvents: missedEvents,
            slotKeysToMarkFired: slotKeysToMark,
            intervalScriptIDsTriggered: intervalTriggered,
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
        case .manual:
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
        case .manual, .interval:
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
