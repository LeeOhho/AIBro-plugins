import Foundation

public final class WifiScheduleStore: @unchecked Sendable {
    public static let maxPersistedLogs = 30
    public static let firedRetentionSeconds: TimeInterval = 7 * 86_400
    public static let warnedRetentionSeconds: TimeInterval = 3 * 86_400
    public static let allowedWifiRecoveryRetentionSeconds: TimeInterval = 48 * 3600

    public let calendar: Calendar
    public private(set) var config: WifiScheduleConfig
    private var fileURL: URL?
    private var dirty = false

    public init(calendar: Calendar = .current, initialConfig: WifiScheduleConfig = WifiScheduleConfig()) {
        self.calendar = calendar
        self.config = initialConfig
    }

    @discardableResult
    public func configure(dataDirectory: String?, now: Date = .now) -> String? {
        guard let raw = dataDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            fileURL = nil
            return nil
        }

        let dirURL = URL(fileURLWithPath: raw, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            return "无法创建插件数据目录：\(error.localizedDescription)"
        }

        let target = dirURL.appendingPathComponent("schedule.json")
        fileURL = target

        guard FileManager.default.fileExists(atPath: target.path) else {
            return nil
        }

        do {
            let data = try Data(contentsOf: target)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            var loaded = try decoder.decode(WifiScheduleConfig.self, from: data)
            loaded.workdays = ScheduleWeekdays.sanitize(loaded.workdays)
            if loaded.workdays.isEmpty {
                loaded.workdays = ScheduleWeekdays.defaultWorkdays
            }
            config = loaded
            pruneExpiredRuntimeState(now: now)
            return nil
        } catch {
            config = WifiScheduleConfig()
            return "本地定时断网配置损坏，已重置为默认空配置：\(error.localizedDescription)"
        }
    }

    public func flushIfDirty(force: Bool = false) {
        guard dirty || force, let fileURL else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(config)
            try data.write(to: fileURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            dirty = false
        } catch {
            // Leave dirty = true so a subsequent mutation retries persistence.
        }
    }

    // MARK: - Workdays, Allowed Wi-Fi SSIDs & Rules CRUD

    public func updateWorkdays(_ days: [Int], now: Date = .now) -> Result<[Int], ScheduleValidationError> {
        let sanitized = ScheduleWeekdays.sanitize(days)
        guard !sanitized.isEmpty else {
            return .failure(.emptyWorkdays)
        }
        config.workdays = sanitized
        for idx in config.rules.indices where config.rules[idx].dayScope == .workdays || config.rules[idx].dayScope == .nonWorkdays {
            config.rules[idx].updatedAt = now
        }
        dirty = true
        flushIfDirty()
        return .success(sanitized)
    }

    @discardableResult
    public func updateAllowedSSIDs(
        rawText: String,
        addCurrentSSID: Bool,
        pickSavedSSID: String,
        clearAll: Bool,
        currentSSID: String?,
        now: Date = .now
    ) -> [String] {
        if clearAll {
            config.allowedSSIDs = []
            config.pendingAllowedWifiRecoveryKeys = [:]
            config.pendingAllowedWifiDisconnectAt = nil
            dirty = true
            flushIfDirty()
            return []
        }

        var list = WifiSSIDMatcher.parseList(rawText)

        if addCurrentSSID,
           let cleanCurrent = WifiSSIDMatcher.normalize(currentSSID),
           !WifiSSIDMatcher.contains(ssid: cleanCurrent, in: list) {
            list.append(cleanCurrent)
        }

        if let picked = WifiSSIDMatcher.normalize(pickSavedSSID),
           picked != "__none__",
           !WifiSSIDMatcher.contains(ssid: picked, in: list) {
            list.append(picked)
        }

        config.allowedSSIDs = list
        if list.isEmpty {
            config.pendingAllowedWifiRecoveryKeys = [:]
            config.pendingAllowedWifiDisconnectAt = nil
        }
        for idx in config.rules.indices {
            config.rules[idx].updatedAt = now
        }
        dirty = true
        flushIfDirty()
        return list
    }

    /// 1-click enrollment of a Wi-Fi SSID into the allowed list.
    public func addAllowedSSID(_ rawSSID: String, now: Date = .now) -> Result<(ssid: String, alreadyPresent: Bool), ScheduleValidationError> {
        guard let clean = WifiSSIDMatcher.normalize(rawSSID) else {
            return .failure(.emptyWifiName)
        }
        if WifiSSIDMatcher.contains(ssid: clean, in: config.allowedSSIDs) {
            return .success((clean, true))
        }
        config.allowedSSIDs.append(clean)
        for idx in config.rules.indices {
            config.rules[idx].updatedAt = now
        }
        dirty = true
        flushIfDirty()
        return .success((clean, false))
    }

    @discardableResult
    public func removeAllowedSSID(_ rawSSID: String, now: Date = .now) -> Bool {
        guard let clean = WifiSSIDMatcher.normalize(rawSSID) else { return false }
        let target = clean.lowercased()
        let before = config.allowedSSIDs.count
        config.allowedSSIDs.removeAll { WifiSSIDMatcher.normalize($0)?.lowercased() == target }
        guard config.allowedSSIDs.count != before else { return false }
        if config.allowedSSIDs.isEmpty {
            config.pendingAllowedWifiRecoveryKeys = [:]
            config.pendingAllowedWifiDisconnectAt = nil
        }
        for idx in config.rules.indices {
            config.rules[idx].updatedAt = now
        }
        dirty = true
        flushIfDirty()
        return true
    }

    public func recordAllowedWifiDisconnect(windowEndKey: String?, at now: Date) {
        if let windowEndKey {
            config.pendingAllowedWifiRecoveryKeys[windowEndKey] = now
        }
        config.pendingAllowedWifiDisconnectAt = now
        pruneExpiredRuntimeState(now: now)
        dirty = true
        flushIfDirty()
    }

    public func clearPendingAllowedWifiDisconnect(matchingEventKey: String? = nil) {
        var changed = false
        if let matchingEventKey, config.pendingAllowedWifiRecoveryKeys.removeValue(forKey: matchingEventKey) != nil {
            changed = true
        }
        if matchingEventKey == nil && !config.pendingAllowedWifiRecoveryKeys.isEmpty {
            config.pendingAllowedWifiRecoveryKeys.removeAll()
            changed = true
        }
        if config.pendingAllowedWifiDisconnectAt != nil {
            config.pendingAllowedWifiDisconnectAt = nil
            changed = true
        }
        if changed {
            dirty = true
            flushIfDirty()
        }
    }

    public func addRule(
        nameRaw: String,
        offTimeRaw: String,
        onTimeRaw: String,
        dayScopeRaw: String,
        customWeekdaysRaw: String,
        enabled: Bool,
        now: Date = .now
    ) -> Result<WifiScheduleRule, ScheduleValidationError> {
        switch parseAndValidateRuleFields(
            nameRaw: nameRaw,
            offTimeRaw: offTimeRaw,
            onTimeRaw: onTimeRaw,
            dayScopeRaw: dayScopeRaw,
            customWeekdaysRaw: customWeekdaysRaw
        ) {
        case let .failure(err):
            return .failure(err)
        case let .success(parsed):
            let rule = WifiScheduleRule(
                name: parsed.name,
                enabled: enabled,
                offTimeMinutes: parsed.offMinutes,
                onTimeMinutes: parsed.onMinutes,
                dayScope: parsed.dayScope,
                customWeekdays: parsed.customWeekdays,
                createdAt: now,
                updatedAt: now
            )
            config.rules.append(rule)
            dirty = true
            flushIfDirty()
            return .success(rule)
        }
    }

    public func updateRule(
        id: String,
        nameRaw: String,
        offTimeRaw: String,
        onTimeRaw: String,
        dayScopeRaw: String,
        customWeekdaysRaw: String,
        enabled: Bool,
        deleteRule: Bool,
        now: Date = .now
    ) -> Result<WifiScheduleRule?, ScheduleValidationError> {
        guard let index = config.rules.firstIndex(where: { $0.id == id }) else {
            return .failure(.ruleNotFound)
        }

        if deleteRule {
            let removed = config.rules.remove(at: index)
            if config.snooze?.eventKey.hasPrefix("\(removed.id)|") == true {
                config.snooze = nil
            }
            dirty = true
            flushIfDirty()
            return .success(nil)
        }

        switch parseAndValidateRuleFields(
            nameRaw: nameRaw,
            offTimeRaw: offTimeRaw,
            onTimeRaw: onTimeRaw,
            dayScopeRaw: dayScopeRaw,
            customWeekdaysRaw: customWeekdaysRaw
        ) {
        case let .failure(err):
            return .failure(err)
        case let .success(parsed):
            var updated = config.rules[index]
            updated.name = parsed.name
            updated.offTimeMinutes = parsed.offMinutes
            updated.onTimeMinutes = parsed.onMinutes
            updated.dayScope = parsed.dayScope
            updated.customWeekdays = parsed.customWeekdays
            updated.enabled = enabled
            updated.updatedAt = now
            config.rules[index] = updated
            if config.snooze?.eventKey.hasPrefix("\(updated.id)|") == true {
                config.snooze = nil
            }
            dirty = true
            flushIfDirty()
            return .success(updated)
        }
    }

    @discardableResult
    public func toggleRule(id: String, now: Date = .now) -> WifiScheduleRule? {
        guard let index = config.rules.firstIndex(where: { $0.id == id }) else { return nil }
        config.rules[index].enabled.toggle()
        config.rules[index].updatedAt = now
        if !config.rules[index].enabled, config.snooze?.eventKey.hasPrefix("\(id)|") == true {
            config.snooze = nil
        }
        dirty = true
        flushIfDirty()
        return config.rules[index]
    }

    @discardableResult
    public func applyRecommendedPreset(locale: ScheduleLocale, now: Date = .now) -> WifiScheduleRule {
        let rule = WifiScheduleRule(
            name: locale.t("下班断网", "After-Hours Offline"),
            enabled: true,
            offTimeMinutes: 22 * 60 + 30,
            onTimeMinutes: 8 * 60 + 30,
            dayScope: .workdays,
            customWeekdays: [],
            createdAt: now,
            updatedAt: now
        )
        config.rules.append(rule)
        config.globalPaused = false
        dirty = true
        flushIfDirty()
        return rule
    }

    // MARK: - Runtime Controls

    @discardableResult
    public func toggleGlobalPaused(now: Date = .now) -> Bool {
        config.globalPaused.toggle()
        if !config.globalPaused {
            for idx in config.rules.indices {
                config.rules[idx].updatedAt = now
            }
        }
        dirty = true
        flushIfDirty()
        return config.globalPaused
    }

    @discardableResult
    public func toggleSkipToday(now: Date = .now) -> Bool {
        let todayKey = ScheduleTime.dateKey(for: now, calendar: calendar)
        if config.skippedDateKey == todayKey {
            config.skippedDateKey = nil
            for idx in config.rules.indices {
                config.rules[idx].updatedAt = now
            }
            dirty = true
            flushIfDirty()
            return false
        } else {
            config.skippedDateKey = todayKey
            config.snooze = nil
            dirty = true
            flushIfDirty()
            return true
        }
    }

    public func snoozeNextTurnOff(
        event: ScheduledWifiEvent,
        addMinutes: Int = 30,
        now: Date = .now
    ) -> WifiSnoozeState {
        let baseTime: Date
        let totalAdded: Int
        if let existing = config.snooze, existing.eventKey == event.key {
            baseTime = max(now, existing.delayedUntil)
            totalAdded = existing.addedMinutes + addMinutes
        } else {
            baseTime = max(now, event.scheduledAt)
            totalAdded = addMinutes
        }

        var delayedUntil = baseTime.addingTimeInterval(TimeInterval(addMinutes * 60))
        if let windowEnd = event.windowEndAt, delayedUntil > windowEnd {
            delayedUntil = windowEnd
        }

        let state = WifiSnoozeState(
            eventKey: event.key,
            delayedUntil: delayedUntil,
            ruleName: event.ruleName,
            addedMinutes: totalAdded
        )
        config.snooze = state
        config.warnedEventKeys.removeValue(forKey: event.key)
        dirty = true
        flushIfDirty()
        return state
    }

    public func clearSnooze() {
        guard config.snooze != nil else { return }
        config.snooze = nil
        dirty = true
        flushIfDirty()
    }

    // MARK: - Deduplication & Logs

    public func markEventsFired(_ keys: [String], at now: Date) {
        guard !keys.isEmpty else { return }
        for key in keys {
            config.firedEventKeys[key] = now
        }
        pruneExpiredRuntimeState(now: now)
        dirty = true
        flushIfDirty()
    }

    public func markEventWarned(_ key: String, at now: Date) {
        config.warnedEventKeys[key] = now
        pruneExpiredRuntimeState(now: now)
        dirty = true
        flushIfDirty()
    }

    public func clearExpiredOverrides(clearSnooze: Bool, clearSkipDate: Bool) {
        var changed = false
        if clearSnooze && config.snooze != nil {
            config.snooze = nil
            changed = true
        }
        if clearSkipDate && config.skippedDateKey != nil {
            config.skippedDateKey = nil
            changed = true
        }
        if changed {
            dirty = true
            flushIfDirty()
        }
    }

    public func appendLog(_ entry: WifiExecutionLogEntry) {
        config.logs.insert(entry, at: 0)
        if config.logs.count > Self.maxPersistedLogs {
            config.logs = Array(config.logs.prefix(Self.maxPersistedLogs))
        }
        dirty = true
        flushIfDirty()
    }

    private func pruneExpiredRuntimeState(now: Date) {
        let firedCutoff = now.addingTimeInterval(-Self.firedRetentionSeconds)
        config.firedEventKeys = config.firedEventKeys.filter { $0.value >= firedCutoff }

        let warnedCutoff = now.addingTimeInterval(-Self.warnedRetentionSeconds)
        config.warnedEventKeys = config.warnedEventKeys.filter { $0.value >= warnedCutoff }

        let recoveryCutoff = now.addingTimeInterval(-Self.allowedWifiRecoveryRetentionSeconds)
        config.pendingAllowedWifiRecoveryKeys = config.pendingAllowedWifiRecoveryKeys.filter { $0.value >= recoveryCutoff }
        if let lastOff = config.pendingAllowedWifiDisconnectAt, lastOff < recoveryCutoff {
            config.pendingAllowedWifiDisconnectAt = nil
        }

        let todayKey = ScheduleTime.dateKey(for: now, calendar: calendar)
        if let skipped = config.skippedDateKey, skipped < todayKey {
            config.skippedDateKey = nil
        }
    }

    // MARK: - Field Validation

    private struct ParsedRuleFields {
        let name: String
        let offMinutes: Int?
        let onMinutes: Int?
        let dayScope: RuleDayScope
        let customWeekdays: [Int]
    }

    private func parseAndValidateRuleFields(
        nameRaw: String,
        offTimeRaw: String,
        onTimeRaw: String,
        dayScopeRaw: String,
        customWeekdaysRaw: String
    ) -> Result<ParsedRuleFields, ScheduleValidationError> {
        let trimmedOff = offTimeRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedOn = onTimeRaw.trimmingCharacters(in: .whitespacesAndNewlines)

        if trimmedOff.isEmpty && trimmedOn.isEmpty {
            return .failure(.bothTimesEmpty)
        }

        let offMinutes: Int?
        if trimmedOff.isEmpty {
            offMinutes = nil
        } else {
            guard let parsed = ScheduleTime.parseClockMinutes(trimmedOff) else {
                return .failure(.invalidOffTime)
            }
            offMinutes = parsed
        }

        let onMinutes: Int?
        if trimmedOn.isEmpty {
            onMinutes = nil
        } else {
            guard let parsed = ScheduleTime.parseClockMinutes(trimmedOn) else {
                return .failure(.invalidOnTime)
            }
            onMinutes = parsed
        }

        if let off = offMinutes, let on = onMinutes, off == on {
            return .failure(.identicalOffAndOnTime)
        }

        let scope = RuleDayScope(rawValue: dayScopeRaw.trimmingCharacters(in: .whitespacesAndNewlines)) ?? .workdays
        let customWeekdays: [Int]
        if scope == .custom {
            guard let parsedDays = ScheduleWeekdays.parseCustomWeekdays(customWeekdaysRaw) else {
                return .failure(.invalidCustomWeekdays)
            }
            customWeekdays = parsedDays
        } else {
            customWeekdays = []
        }

        let cleanName = String(nameRaw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        return .success(
            ParsedRuleFields(
                name: cleanName,
                offMinutes: offMinutes,
                onMinutes: onMinutes,
                dayScope: scope,
                customWeekdays: customWeekdays
            )
        )
    }
}
