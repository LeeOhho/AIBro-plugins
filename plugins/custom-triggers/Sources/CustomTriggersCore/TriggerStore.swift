import Foundation

public struct BatchEnrollOutcome: Equatable, Sendable {
    public let added: [CustomScriptTrigger]
    public let skippedDuplicateNames: [String]
    public let failures: [String]
}

public final class TriggerStore: @unchecked Sendable {
    public static let maxScripts = 60
    public static let maxPersistedLogs = 30
    public static let firedSlotRetentionSeconds: TimeInterval = 14 * 86_400

    public let calendar: Calendar
    public let homeDirectory: String
    public private(set) var config: CustomTriggersConfig
    private var fileURL: URL?
    private var dirty = false

    public init(
        calendar: Calendar = .current,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path,
        initialConfig: CustomTriggersConfig = CustomTriggersConfig()
    ) {
        self.calendar = calendar
        self.homeDirectory = homeDirectory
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

        let target = dirURL.appendingPathComponent("triggers.json")
        fileURL = target

        guard FileManager.default.fileExists(atPath: target.path) else {
            return nil
        }

        do {
            let data = try Data(contentsOf: target)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            config = try decoder.decode(CustomTriggersConfig.self, from: data)
            pruneExpiredSlots(now: now)
            return nil
        } catch {
            config = CustomTriggersConfig()
            return "本地自定义触发配置损坏，已重置为默认空配置：\(error.localizedDescription)"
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
            // Keep dirty = true so a subsequent mutation retries persistence.
        }
    }

    public func script(id: String) -> CustomScriptTrigger? {
        config.scripts.first { $0.id == id }
    }

    // MARK: - Enrollment & CRUD

    public func enrollPaths(
        _ rawPaths: [String],
        now: Date = .now,
        locale: TriggerLocale,
        verifyNotDirectory: Bool = true
    ) -> BatchEnrollOutcome {
        var added: [CustomScriptTrigger] = []
        var duplicates: [String] = []
        var failures: [String] = []

        for raw in rawPaths {
            switch addScript(
                nameRaw: "",
                pathRaw: raw,
                runModeRaw: ScriptRunMode.auto.rawValue,
                argumentsRaw: "",
                workingDirectoryModeRaw: WorkingDirectoryMode.scriptDir.rawValue,
                showInMenuBar: true,
                now: now,
                verifyNotDirectory: verifyNotDirectory
            ) {
            case let .success(created):
                added.append(created)
            case let .failure(.duplicatePath(existingName)):
                duplicates.append(existingName)
            case let .failure(err):
                failures.append(err.localizedMessage(locale: locale))
            }
        }
        return BatchEnrollOutcome(added: added, skippedDuplicateNames: duplicates, failures: failures)
    }

    public func addScript(
        nameRaw: String,
        pathRaw: String,
        runModeRaw: String,
        argumentsRaw: String,
        workingDirectoryModeRaw: String,
        showInMenuBar: Bool,
        now: Date = .now,
        verifyNotDirectory: Bool = true
    ) -> Result<CustomScriptTrigger, TriggerValidationError> {
        guard config.scripts.count < Self.maxScripts else {
            return .failure(.maxScriptsReached(Self.maxScripts))
        }
        let normalizedPath: String
        switch TriggerPathHelper.normalizePath(pathRaw, homeDirectory: homeDirectory) {
        case let .success(p): normalizedPath = p
        case let .failure(err): return .failure(err)
        }

        if verifyNotDirectory {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: normalizedPath, isDirectory: &isDir), isDir.boolValue {
                return .failure(.directoryNotSupported(TriggerPathHelper.abbreviateHome(normalizedPath, homeDirectory: homeDirectory)))
            }
        }

        if let disallowedExt = TriggerPathHelper.nonScriptExtensionIfDisallowed(for: normalizedPath) {
            return .failure(.unsupportedNonScriptFile(disallowedExt))
        }

        if let existing = config.scripts.first(where: { $0.scriptPath == normalizedPath }) {
            return .failure(.duplicatePath(existing.displayName))
        }

        let cleanedArgs = argumentsRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        if case let .failure(err) = TriggerArgumentParser.tokenize(cleanedArgs) {
            return .failure(err)
        }

        let runMode = ScriptRunMode(rawValue: runModeRaw) ?? .auto
        let cwdMode = WorkingDirectoryMode(rawValue: workingDirectoryModeRaw) ?? .scriptDir
        let cleanedName = String(nameRaw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))

        let trigger = CustomScriptTrigger(
            id: generateShortID(),
            name: cleanedName,
            scriptPath: normalizedPath,
            runMode: runMode,
            arguments: cleanedArgs,
            workingDirectoryMode: cwdMode,
            timeoutSeconds: CustomScriptTrigger.defaultTimeoutSeconds,
            schedule: TriggerSchedule(kind: .manual, enabled: true, updatedAt: now),
            showInMenuBar: showInMenuBar,
            createdAt: now,
            updatedAt: now
        )
        config.scripts.append(trigger)
        dirty = true
        flushIfDirty()
        return .success(trigger)
    }

    public func updateScript(
        id: String,
        nameRaw: String,
        pathRaw: String,
        runModeRaw: String,
        argumentsRaw: String,
        workingDirectoryModeRaw: String,
        showInMenuBar: Bool,
        removeScript: Bool,
        now: Date = .now,
        verifyNotDirectory: Bool = true
    ) -> Result<CustomScriptTrigger?, TriggerValidationError> {
        guard let idx = config.scripts.firstIndex(where: { $0.id == id }) else {
            return .failure(.scriptNotFound)
        }
        if removeScript {
            config.scripts.remove(at: idx)
            dirty = true
            flushIfDirty()
            return .success(nil)
        }

        let normalizedPath: String
        switch TriggerPathHelper.normalizePath(pathRaw, homeDirectory: homeDirectory) {
        case let .success(p): normalizedPath = p
        case let .failure(err): return .failure(err)
        }

        if verifyNotDirectory {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: normalizedPath, isDirectory: &isDir), isDir.boolValue {
                return .failure(.directoryNotSupported(TriggerPathHelper.abbreviateHome(normalizedPath, homeDirectory: homeDirectory)))
            }
        }

        if let disallowedExt = TriggerPathHelper.nonScriptExtensionIfDisallowed(for: normalizedPath) {
            return .failure(.unsupportedNonScriptFile(disallowedExt))
        }

        if let duplicate = config.scripts.first(where: { $0.id != id && $0.scriptPath == normalizedPath }) {
            return .failure(.duplicatePath(duplicate.displayName))
        }

        let cleanedArgs = argumentsRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        if case let .failure(err) = TriggerArgumentParser.tokenize(cleanedArgs) {
            return .failure(err)
        }

        var updated = config.scripts[idx]
        updated.name = String(nameRaw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        updated.scriptPath = normalizedPath
        updated.runMode = ScriptRunMode(rawValue: runModeRaw) ?? updated.runMode
        updated.arguments = cleanedArgs
        updated.workingDirectoryMode = WorkingDirectoryMode(rawValue: workingDirectoryModeRaw) ?? updated.workingDirectoryMode
        updated.showInMenuBar = showInMenuBar
        updated.updatedAt = now

        config.scripts[idx] = updated
        dirty = true
        flushIfDirty()
        return .success(updated)
    }

    public func relinkScriptPath(
        id: String,
        pathRaw: String,
        now: Date = .now,
        verifyNotDirectory: Bool = true
    ) -> Result<CustomScriptTrigger, TriggerValidationError> {
        guard let idx = config.scripts.firstIndex(where: { $0.id == id }) else {
            return .failure(.scriptNotFound)
        }
        let normalizedPath: String
        switch TriggerPathHelper.normalizePath(pathRaw, homeDirectory: homeDirectory) {
        case let .success(p): normalizedPath = p
        case let .failure(err): return .failure(err)
        }
        if verifyNotDirectory {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: normalizedPath, isDirectory: &isDir), isDir.boolValue {
                return .failure(.directoryNotSupported(TriggerPathHelper.abbreviateHome(normalizedPath, homeDirectory: homeDirectory)))
            }
        }
        if let disallowedExt = TriggerPathHelper.nonScriptExtensionIfDisallowed(for: normalizedPath) {
            return .failure(.unsupportedNonScriptFile(disallowedExt))
        }

        if let duplicate = config.scripts.first(where: { $0.id != id && $0.scriptPath == normalizedPath }) {
            return .failure(.duplicatePath(duplicate.displayName))
        }
        var updated = config.scripts[idx]
        updated.scriptPath = normalizedPath
        updated.updatedAt = now
        if updated.lastOutcome == .missingFile {
            updated.lastOutcome = nil
            updated.lastOutputSummary = nil
        }
        config.scripts[idx] = updated
        dirty = true
        flushIfDirty()
        return .success(updated)
    }

    public func updateSchedule(
        scriptID: String,
        kindRaw: String,
        timeRaw: String,
        intervalRaw: String,
        weekdaysRaw: String,
        enabled: Bool,
        now: Date = .now
    ) -> Result<CustomScriptTrigger, TriggerValidationError> {
        guard let idx = config.scripts.firstIndex(where: { $0.id == scriptID }) else {
            return .failure(.scriptNotFound)
        }

        let kind = TriggerScheduleKind(rawValue: kindRaw) ?? .manual
        var timeMinutes: Int? = config.scripts[idx].schedule.timeMinutes
        var intervalMinutes: Int? = config.scripts[idx].schedule.intervalMinutes
        var weekdays: [Int] = config.scripts[idx].schedule.weekdays

        switch kind {
        case .manual:
            break

        case .interval:
            let trimmed = intervalRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let mins = TriggerTimeHelper.parseIntervalMinutes(trimmed) else {
                return .failure(.invalidScheduleInterval(trimmed.isEmpty ? "空" : trimmed))
            }
            intervalMinutes = mins

        case .daily, .workdays:
            let trimmed = timeRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let mins = TriggerTimeHelper.parseClockMinutes(trimmed) else {
                return .failure(.invalidScheduleTime(trimmed.isEmpty ? "空" : trimmed))
            }
            timeMinutes = mins

        case .weekly:
            let trimmedTime = timeRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let mins = TriggerTimeHelper.parseClockMinutes(trimmedTime) else {
                return .failure(.invalidScheduleTime(trimmedTime.isEmpty ? "空" : trimmedTime))
            }
            let trimmedDays = weekdaysRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsedDays = TriggerWeekdays.parse(trimmedDays), !parsedDays.isEmpty else {
                return .failure(.invalidScheduleWeekdays(trimmedDays.isEmpty ? "空" : trimmedDays))
            }
            timeMinutes = mins
            weekdays = parsedDays
        }

        var updated = config.scripts[idx]
        updated.schedule = TriggerSchedule(
            kind: kind,
            enabled: kind == .manual ? true : enabled,
            timeMinutes: timeMinutes,
            intervalMinutes: intervalMinutes,
            weekdays: weekdays,
            updatedAt: now,
            lastScheduledAt: nil
        )
        updated.updatedAt = now

        config.scripts[idx] = updated
        // Clear any prior fired slots for this script so an edited time today can still fire cleanly.
        let prefix = "\(scriptID)|"
        config.firedSlots = config.firedSlots.filter { !$0.key.hasPrefix(prefix) }
        dirty = true
        flushIfDirty()
        return .success(updated)
    }

    @discardableResult
    public func toggleGlobalPaused(now: Date = .now) -> Bool {
        config.globalPaused.toggle()
        config.lastTickAt = now
        dirty = true
        flushIfDirty()
        return config.globalPaused
    }

    // MARK: - Execution & Tick Recording

    public func applyTickState(
        slotKeys: [String],
        intervalScriptIDs: [String],
        missedEvents: [ScheduledScriptEvent],
        now: Date
    ) {
        var changed = false
        for key in slotKeys {
            config.firedSlots[key] = now
            changed = true
        }
        for scriptID in intervalScriptIDs {
            if let idx = config.scripts.firstIndex(where: { $0.id == scriptID }) {
                config.scripts[idx].schedule.lastScheduledAt = now
                changed = true
            }
        }
        for missed in missedEvents {
            appendLog(
                TriggerExecutionLogEntry(
                    timestamp: now,
                    scriptID: missed.scriptID,
                    scriptName: missed.scriptName,
                    source: .scheduled,
                    outcome: .missedDuringSleep,
                    outputSummary: TriggerTimeHelper.formatClockDate(missed.scheduledAt, calendar: calendar)
                ),
                flush: false
            )
            changed = true
        }
        config.lastTickAt = now
        pruneExpiredSlots(now: now)
        if changed {
            dirty = true
            flushIfDirty()
        }
    }

    public func recordExecutionResult(
        scriptID: String,
        scriptName: String,
        source: TriggerRunSource,
        result: ScriptExecutionResult,
        finishedAt: Date
    ) {
        if let idx = config.scripts.firstIndex(where: { $0.id == scriptID }) {
            config.scripts[idx].lastRunAt = finishedAt
            config.scripts[idx].lastOutcome = result.outcome
            config.scripts[idx].lastExitCode = result.exitCode
            config.scripts[idx].lastDurationSeconds = result.durationSeconds
            config.scripts[idx].lastOutputSummary = result.outputSummary
        }
        appendLog(
            TriggerExecutionLogEntry(
                timestamp: finishedAt,
                scriptID: scriptID,
                scriptName: scriptName,
                source: source,
                outcome: result.outcome,
                exitCode: result.exitCode,
                durationSeconds: result.durationSeconds,
                outputSummary: result.outputSummary
            ),
            flush: true
        )
    }

    public func appendLog(_ entry: TriggerExecutionLogEntry, flush: Bool = true) {
        config.logs.insert(entry, at: 0)
        if config.logs.count > Self.maxPersistedLogs {
            config.logs = Array(config.logs.prefix(Self.maxPersistedLogs))
        }
        dirty = true
        if flush {
            flushIfDirty()
        }
    }

    private func pruneExpiredSlots(now: Date) {
        config.firedSlots = config.firedSlots.filter {
            now.timeIntervalSince($0.value) <= Self.firedSlotRetentionSeconds
        }
    }

    private func generateShortID() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8).lowercased())
    }
}
