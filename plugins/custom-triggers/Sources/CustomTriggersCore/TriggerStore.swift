import Foundation

public struct BatchEnrollOutcome: Equatable, Sendable {
    public let added: [CustomScriptTrigger]
    public let skippedDuplicateNames: [String]
    public let failures: [String]
}

public final class TriggerStore: @unchecked Sendable {
    /// Capped at 32 triggers so 3 rows/trigger = 96 rows, strictly within the host protocol 100-row list limit.
    public static let maxScripts = 32
    public static let maxPersistedLogs = 30
    public static let firedSlotRetentionSeconds: TimeInterval = 14 * 86_400

    public let calendar: Calendar
    public let homeDirectory: String
    public private(set) var config: CustomTriggersConfig
    private var fileURL: URL?
    private var dirty = false
    private var writeBlocked = false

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
    public func configure(dataDirectory: String?, now: Date = .now, locale: TriggerLocale = .zhHans) -> String? {
        fileURL = nil
        writeBlocked = false
        dirty = false
        guard let raw = dataDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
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
            writeBlocked = true
            config = CustomTriggersConfig()
            return locale.t(
                "无法创建插件数据目录：\(error.localizedDescription)",
                "Failed to create plugin data directory: \(error.localizedDescription)"
            )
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
            let loaded = try decoder.decode(CustomTriggersConfig.self, from: data)
            guard (1...2).contains(loaded.schemaVersion),
                  Set(loaded.scripts.map(\.id)).count == loaded.scripts.count else {
                writeBlocked = true
                config = CustomTriggersConfig()
                return locale.t("无法读取触发配置，原文件已保留。", "Cannot load triggers. The original file is unchanged.")
            }
            config = loaded
            pruneExpiredSlots(now: now)
            return nil
        } catch {
            // Never silently discard a user's trigger list. Preserve the unreadable
            // file next to the fresh one so it can be recovered by hand, instead of
            // letting the next mutation overwrite it with an empty config.
            let stamp = Self.corruptionStampFormatter.string(from: now)
            let backup = dirURL.appendingPathComponent("triggers.corrupt-\(stamp).json")
            var preserved = false
            if !FileManager.default.fileExists(atPath: backup.path) {
                preserved = (try? FileManager.default.copyItem(at: target, to: backup)) != nil
            }
            config = CustomTriggersConfig()
            dirty = false
            writeBlocked = !preserved
            let backupName = backup.lastPathComponent
            return preserved
                ? locale.t(
                    "本地自定义触发配置损坏，原文件已备份为 \(backupName)，已重置为空配置：\(error.localizedDescription)",
                    "Local Custom Triggers config was corrupted; the original was kept as \(backupName) and a fresh empty config was started: \(error.localizedDescription)"
                )
                : locale.t(
                    "无法读取触发配置，原文件已保留。",
                    "Cannot load triggers. The original file is unchanged."
                )
        }
    }

    private static let corruptionStampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    public func flushIfDirty(force: Bool = false) {
        guard !writeBlocked, dirty || force, let fileURL else { return }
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

    var hasActiveSchedules: Bool {
        !config.globalPaused && config.scripts.contains { $0.schedule.isArmed }
    }

    // Pausing individual entries keeps them off after an undo, even if another entry is enabled later.
    func pauseForRemoval(now: Date) -> Bool {
        guard hasActiveSchedules else { return true }
        return writeChange { next in
            for i in next.scripts.indices where next.scripts[i].schedule.isArmed {
                next.scripts[i].schedule.enabled = false
                next.scripts[i].schedule.updatedAt = now
            }
        }
    }

    public func armedTriggers(for kind: TriggerScheduleKind) -> [CustomScriptTrigger] {
        guard !config.globalPaused else { return [] }
        return config.scripts.filter { $0.schedule.isArmed && $0.schedule.kind == kind }
    }

    public func logEntry(id: String) -> TriggerExecutionLogEntry? {
        config.logs.first { $0.id == id }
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
            let normalized: String
            switch TriggerPathHelper.normalizePath(raw, homeDirectory: homeDirectory) {
            case let .success(p): normalized = p
            case let .failure(err):
                failures.append(err.localizedMessage(locale: locale))
                continue
            }

            let inferred = TriggerPathHelper.inferFinderEnrollment(for: normalized)
            let defaultTimeout = inferred.kind == .script ? CustomScriptTrigger.defaultTimeoutSeconds : 30

            switch addTrigger(
                targetKindRaw: inferred.kind.rawValue,
                nameRaw: "",
                pathRaw: normalized,
                commandOrURLRaw: "",
                runModeRaw: inferred.runMode.rawValue,
                appLaunchModeRaw: AppLaunchMode.normal.rawValue,
                openItemModeRaw: OpenItemMode.openDefault.rawValue,
                openWithAppRaw: "",
                argumentsRaw: "",
                workingDirectoryModeRaw: WorkingDirectoryMode.scriptDir.rawValue,
                customWorkingDirectoryRaw: "",
                customEnvironmentRaw: "",
                confirmBeforeRun: false,
                timeoutRaw: "\(defaultTimeout)",
                showInMenuBar: true,
                now: now,
                verifyOnDisk: verifyNotDirectory
            ) {
            case let .success(created):
                added.append(created)
            case let .failure(.duplicateTarget(existingName)):
                duplicates.append(existingName)
            case let .failure(err):
                failures.append(err.localizedMessage(locale: locale))
            }
        }
        return BatchEnrollOutcome(added: added, skippedDuplicateNames: duplicates, failures: failures)
    }

    public func addTrigger(
        targetKindRaw: String,
        nameRaw: String,
        pathRaw: String,
        commandOrURLRaw: String,
        runModeRaw: String,
        appLaunchModeRaw: String = AppLaunchMode.normal.rawValue,
        openItemModeRaw: String = OpenItemMode.openDefault.rawValue,
        openWithAppRaw: String = "",
        argumentsRaw: String,
        workingDirectoryModeRaw: String,
        customWorkingDirectoryRaw: String = "",
        customEnvironmentRaw: String = "",
        confirmBeforeRun: Bool = false,
        timeoutRaw: String = "",
        showInMenuBar: Bool,
        now: Date = .now,
        verifyOnDisk: Bool = true
    ) -> Result<CustomScriptTrigger, TriggerValidationError> {
        guard config.scripts.count < Self.maxScripts else {
            return .failure(.maxScriptsReached(Self.maxScripts))
        }

        var kind = TriggerTargetKind(rawValue: targetKindRaw) ?? .script
        let validatedTarget: (path: String, commandOrURL: String)
        switch validateTargetFields(
            kind: &kind,
            pathRaw: pathRaw,
            commandOrURLRaw: commandOrURLRaw,
            excludingID: nil,
            verifyOnDisk: verifyOnDisk
        ) {
        case let .success(pair): validatedTarget = pair
        case let .failure(err): return .failure(err)
        }

        let cleanedArgs = argumentsRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == .script || kind == .application {
            if case let .failure(err) = TriggerArgumentParser.tokenize(cleanedArgs) {
                return .failure(err)
            }
        }

        let cleanedCwd: String
        switch normalizeOptionalWorkingDirectory(customWorkingDirectoryRaw) {
        case let .success(dir): cleanedCwd = dir
        case let .failure(err): return .failure(err)
        }

        let cleanedEnv = customEnvironmentRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == .script || kind == .shellCommand {
            if case let .failure(err) = TriggerEnvironmentParser.parse(cleanedEnv) {
                return .failure(err)
            }
        }

        let cleanedOpenWith = normalizeOptionalOpenWithApp(openWithAppRaw)

        let defaultTimeout = (kind == .application || kind == .openItem || kind == .url) ? 30 : CustomScriptTrigger.defaultTimeoutSeconds
        let timeoutSeconds: Int
        if timeoutRaw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            timeoutSeconds = defaultTimeout
        } else if let parsedTimeout = TriggerTimeHelper.parseTimeoutSeconds(timeoutRaw) {
            timeoutSeconds = parsedTimeout
        } else {
            return .failure(.invalidTimeout(timeoutRaw.trimmingCharacters(in: .whitespacesAndNewlines)))
        }

        let runMode = ScriptRunMode(rawValue: runModeRaw) ?? .auto
        let appLaunchMode = AppLaunchMode(rawValue: appLaunchModeRaw) ?? .normal
        let openItemMode = OpenItemMode(rawValue: openItemModeRaw) ?? .openDefault
        let cwdMode = WorkingDirectoryMode(rawValue: workingDirectoryModeRaw) ?? (kind == .shellCommand ? .home : .scriptDir)
        let cleanedName = String(nameRaw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))

        let trigger = CustomScriptTrigger(
            id: generateShortID(),
            name: cleanedName,
            targetKind: kind,
            scriptPath: validatedTarget.path,
            commandOrURL: validatedTarget.commandOrURL,
            runMode: runMode,
            appLaunchMode: appLaunchMode,
            openItemMode: openItemMode,
            openWithApp: cleanedOpenWith,
            arguments: (kind == .script || kind == .application) ? cleanedArgs : "",
            workingDirectoryMode: cwdMode,
            customWorkingDirectory: (kind == .script || kind == .shellCommand) ? cleanedCwd : "",
            customEnvironment: (kind == .script || kind == .shellCommand) ? cleanedEnv : "",
            confirmBeforeRun: confirmBeforeRun,
            timeoutSeconds: timeoutSeconds,
            schedule: TriggerSchedule(kind: .manual, enabled: true, updatedAt: now),
            showInMenuBar: showInMenuBar,
            createdAt: now,
            updatedAt: now
        )
        guard writeChange({ $0.scripts.append(trigger) }) else { return .failure(.saveFailed) }
        return .success(trigger)
    }

    /// Convenience wrapper preserving legacy script-only enrollment calls.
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
        let inferred = TriggerPathHelper.isApplicationBundlePath(pathRaw) ? TriggerTargetKind.application : .script
        return addTrigger(
            targetKindRaw: inferred.rawValue,
            nameRaw: nameRaw,
            pathRaw: pathRaw,
            commandOrURLRaw: "",
            runModeRaw: runModeRaw,
            argumentsRaw: argumentsRaw,
            workingDirectoryModeRaw: workingDirectoryModeRaw,
            timeoutRaw: "",
            showInMenuBar: showInMenuBar,
            now: now,
            verifyOnDisk: verifyNotDirectory
        )
    }

    public func updateTrigger(
        id: String,
        targetKindRaw: String? = nil,
        nameRaw: String,
        pathRaw: String,
        commandOrURLRaw: String,
        runModeRaw: String?,
        appLaunchModeRaw: String?,
        openItemModeRaw: String? = nil,
        openWithAppRaw: String? = nil,
        argumentsRaw: String?,
        workingDirectoryModeRaw: String?,
        customWorkingDirectoryRaw: String? = nil,
        customEnvironmentRaw: String? = nil,
        confirmBeforeRun: Bool? = nil,
        timeoutRaw: String?,
        showInMenuBar: Bool,
        moveToTop: Bool = false,
        removeScript: Bool,
        now: Date = .now,
        verifyOnDisk: Bool = true
    ) -> Result<CustomScriptTrigger?, TriggerValidationError> {
        guard let idx = config.scripts.firstIndex(where: { $0.id == id }) else {
            return .failure(.scriptNotFound)
        }
        if removeScript {
            guard writeChange({ next in
                next.scripts.remove(at: idx)
                next.firedSlots = next.firedSlots.filter { !$0.key.hasPrefix("\(id)|") }
            }) else { return .failure(.saveFailed) }
            return .success(nil)
        }

        var updated = config.scripts[idx]
        var kind = targetKindRaw.flatMap(TriggerTargetKind.init(rawValue:)) ?? updated.targetKind

        let validatedTarget: (path: String, commandOrURL: String)
        switch validateTargetFields(
            kind: &kind,
            pathRaw: pathRaw,
            commandOrURLRaw: commandOrURLRaw,
            excludingID: id,
            verifyOnDisk: verifyOnDisk
        ) {
        case let .success(pair): validatedTarget = pair
        case let .failure(err): return .failure(err)
        }

        let cleanedArgs = (argumentsRaw ?? updated.arguments).trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == .script || kind == .application {
            if case let .failure(err) = TriggerArgumentParser.tokenize(cleanedArgs) {
                return .failure(err)
            }
        }

        if let customWorkingDirectoryRaw {
            switch normalizeOptionalWorkingDirectory(customWorkingDirectoryRaw) {
            case let .success(dir):
                updated.customWorkingDirectory = (kind == .script || kind == .shellCommand) ? dir : ""
            case let .failure(err):
                return .failure(err)
            }
        }

        if let customEnvironmentRaw {
            let trimmedEnv = customEnvironmentRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            if kind == .script || kind == .shellCommand {
                if case let .failure(err) = TriggerEnvironmentParser.parse(trimmedEnv) {
                    return .failure(err)
                }
                updated.customEnvironment = trimmedEnv
            } else {
                updated.customEnvironment = ""
            }
        }

        if let timeoutRaw {
            let trimmed = timeoutRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                guard let parsed = TriggerTimeHelper.parseTimeoutSeconds(trimmed) else {
                    return .failure(.invalidTimeout(trimmed))
                }
                updated.timeoutSeconds = parsed
            }
        }

        updated.targetKind = kind
        updated.name = String(nameRaw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        updated.scriptPath = validatedTarget.path
        updated.commandOrURL = validatedTarget.commandOrURL
        if let runModeRaw, let parsed = ScriptRunMode(rawValue: runModeRaw) {
            updated.runMode = parsed
        }
        if let appLaunchModeRaw, let parsed = AppLaunchMode(rawValue: appLaunchModeRaw) {
            updated.appLaunchMode = parsed
        }
        if let openItemModeRaw, let parsed = OpenItemMode(rawValue: openItemModeRaw) {
            updated.openItemMode = parsed
        }
        if let openWithAppRaw {
            updated.openWithApp = normalizeOptionalOpenWithApp(openWithAppRaw)
        }
        updated.arguments = (kind == .script || kind == .application) ? cleanedArgs : ""
        if let workingDirectoryModeRaw, let parsed = WorkingDirectoryMode(rawValue: workingDirectoryModeRaw) {
            updated.workingDirectoryMode = parsed
        }
        if let confirmBeforeRun {
            updated.confirmBeforeRun = confirmBeforeRun
        }
        updated.showInMenuBar = showInMenuBar
        updated.updatedAt = now

        guard writeChange({ next in
            next.scripts.remove(at: idx)
            next.scripts.insert(updated, at: moveToTop ? 0 : idx)
        }) else { return .failure(.saveFailed) }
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
        var updated = config.scripts[idx]
        var kind = updated.targetKind
        if !kind.isFileBased {
            kind = TriggerPathHelper.inferTargetKindForFinderPath(pathRaw)
        }
        let validatedTarget: (path: String, commandOrURL: String)
        switch validateTargetFields(
            kind: &kind,
            pathRaw: pathRaw,
            commandOrURLRaw: "",
            excludingID: id,
            verifyOnDisk: verifyNotDirectory
        ) {
        case let .success(pair): validatedTarget = pair
        case let .failure(err): return .failure(err)
        }

        updated.targetKind = kind
        updated.scriptPath = validatedTarget.path
        updated.updatedAt = now
        if updated.lastOutcome == .missingFile {
            updated.lastOutcome = nil
            updated.lastOutputSummary = nil
        }
        guard writeChange({ $0.scripts[idx] = updated }) else { return .failure(.saveFailed) }
        return .success(updated)
    }

    public func updateSchedule(
        scriptID: String,
        kindRaw: String,
        timeRaw: String,
        ruleRaw: String = "",
        intervalRaw: String = "",
        weekdaysRaw: String = "",
        watchPathRaw: String = "",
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
        var monthDays: [Int] = config.scripts[idx].schedule.monthDays
        var onceAt: Date? = config.scripts[idx].schedule.onceAt
        var cronExpression: String? = config.scripts[idx].schedule.cronExpression
        var watchPath: String? = config.scripts[idx].schedule.watchPath

        let trimmedRule = ruleRaw.trimmingCharacters(in: .whitespacesAndNewlines)

        switch kind {
        case .manual, .onWake, .onLaunch:
            break

        case .interval:
            let effective = !trimmedRule.isEmpty ? trimmedRule : intervalRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let mins = TriggerTimeHelper.parseIntervalMinutes(effective) else {
                return .failure(.invalidScheduleInterval(effective.isEmpty ? nil : effective))
            }
            intervalMinutes = mins

        case .daily, .workdays:
            let trimmed = timeRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let mins = TriggerTimeHelper.parseClockMinutes(trimmed) else {
                return .failure(.invalidScheduleTime(trimmed.isEmpty ? nil : trimmed))
            }
            timeMinutes = mins

        case .weekly:
            let trimmedTime = timeRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let mins = TriggerTimeHelper.parseClockMinutes(trimmedTime) else {
                return .failure(.invalidScheduleTime(trimmedTime.isEmpty ? nil : trimmedTime))
            }
            let effectiveDays = !trimmedRule.isEmpty ? trimmedRule : weekdaysRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsedDays = TriggerWeekdays.parse(effectiveDays), !parsedDays.isEmpty else {
                return .failure(.invalidScheduleWeekdays(effectiveDays.isEmpty ? nil : effectiveDays))
            }
            timeMinutes = mins
            weekdays = parsedDays

        case .monthly:
            let trimmedTime = timeRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let mins = TriggerTimeHelper.parseClockMinutes(trimmedTime) else {
                return .failure(.invalidScheduleTime(trimmedTime.isEmpty ? nil : trimmedTime))
            }
            guard let parsedDays = TriggerMonthDays.parse(trimmedRule), !parsedDays.isEmpty else {
                return .failure(.invalidScheduleMonthDays(trimmedRule.isEmpty ? nil : trimmedRule))
            }
            timeMinutes = mins
            monthDays = parsedDays

        case .once:
            let trimmedTime = timeRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let resolved = TriggerTimeHelper.parseOnceDate(trimmedTime, now: now, calendar: calendar) else {
                return .failure(.invalidScheduleOnceDate(trimmedTime.isEmpty ? nil : trimmedTime))
            }
            onceAt = resolved

        case .cron:
            guard let parsedCron = TriggerCronExpression.parse(trimmedRule) else {
                return .failure(.invalidCronExpression(trimmedRule.isEmpty ? nil : trimmedRule))
            }
            cronExpression = parsedCron.raw

        case .fileWatch:
            let trimmedPath = watchPathRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            switch TriggerPathHelper.normalizePath(trimmedPath, homeDirectory: homeDirectory) {
            case let .success(normalized):
                watchPath = normalized
            case .failure:
                return .failure(.invalidWatchPath(trimmedPath.isEmpty ? nil : trimmedPath))
            }
        }

        var updated = config.scripts[idx]
        updated.schedule = TriggerSchedule(
            kind: kind,
            enabled: kind == .manual ? true : enabled,
            timeMinutes: timeMinutes,
            intervalMinutes: intervalMinutes,
            weekdays: weekdays,
            monthDays: monthDays,
            onceAt: onceAt,
            cronExpression: cronExpression,
            watchPath: watchPath,
            updatedAt: now,
            lastScheduledAt: nil
        )
        updated.updatedAt = now

        guard writeChange({ next in
            next.scripts[idx] = updated
            next.firedSlots = next.firedSlots.filter { !$0.key.hasPrefix("\(scriptID)|") }
        }) else { return .failure(.saveFailed) }
        return .success(updated)
    }

    private func writeChange(_ change: (inout CustomTriggersConfig) -> Void) -> Bool {
        let prior = config, hadChanges = dirty
        guard !writeBlocked else { return false }
        change(&config)
        return commit(orRestore: prior, wasDirty: hadChanges)
    }

    private func commit(orRestore prior: CustomTriggersConfig, wasDirty: Bool) -> Bool {
        dirty = true
        flushIfDirty()
        if writeBlocked || (fileURL != nil && dirty) {
            config = prior
            dirty = wasDirty
            return false
        }
        return true
    }

    // Convert an existing global pause without ever arming another task.
    private static func separatePauses(_ config: inout CustomTriggersConfig, now:Date) {
        guard config.globalPaused else { return }
        for i in config.scripts.indices where config.scripts[i].schedule.isArmed {
            config.scripts[i].schedule.enabled = false
        }
        config.globalPaused = false
        config.lastTickAt = now
    }

    private func conflicts(_ task: CustomScriptTrigger, enabling: Bool) -> Bool {
        config.scripts.contains { other in
            guard other.id != task.id, other.targetKind == task.targetKind, other.scriptPath == task.scriptPath,
                  other.commandOrURL == task.commandOrURL, other.arguments == task.arguments else { return false }
            let a = task.schedule, b = other.schedule
            if a.kind == .manual || b.kind == .manual { return a.kind == b.kind }
            guard enabling, b.isArmed, !config.globalPaused else { return false }
            return a.overlaps(b,calendar:calendar)
        }
    }

    func saveTask(id:String?, path:String?, frequency:String, time:String, now:Date, locale l:TriggerLocale) -> String? {
        let i = id.flatMap { key in config.scripts.firstIndex { $0.id == key } }
        let previous = i.map { config.scripts[$0] }
        guard i != nil || id == nil else { return l.t("任务已移除","Task was removed") }
        guard i != nil || config.scripts.count < Self.maxScripts else { return l.t("任务数量已达上限","Task limit reached") }
        let target = path ?? previous?.scriptPath ?? ""
        var item: CustomScriptTrigger
        if let previous, target == previous.scriptPath {
            item = previous
        } else {
            guard case let .success(normalized) = TriggerPathHelper.normalizePath(target,homeDirectory:homeDirectory),
                  FileManager.default.fileExists(atPath:normalized) else { return l.t("请选择可用的文件或应用","Choose an available file or app") }
            let inferred = TriggerPathHelper.inferFinderEnrollment(for: normalized)
            var kind = inferred.kind
            guard case .success = validateTargetFields(kind:&kind,pathRaw:normalized,commandOrURLRaw:"",
                excludingID:id,verifyOnDisk:true,checkDuplicate:false) else { return l.t("无法使用所选文件","Cannot use that file") }
            // A replacement target must not inherit the arguments or environment of a different executable.
            item = CustomScriptTrigger(id:id ?? generateShortID(),targetKind:kind,scriptPath:normalized,runMode:inferred.runMode,
                confirmBeforeRun:previous?.confirmBeforeRun ?? false,timeoutSeconds:kind == .script ? CustomScriptTrigger.defaultTimeoutSeconds : 30,
                showInMenuBar:previous?.showInMenuBar ?? true,createdAt:previous?.createdAt ?? now,updatedAt:now)
        }
        guard let kind = TriggerScheduleKind(rawValue:frequency) else { return l.t("请选择触发条件","Choose when to run") }
        switch kind {
        case .manual: item.schedule = TriggerSchedule(kind:.manual,updatedAt:now)
        case .daily, .workdays:
            guard let clock = TriggerTimeHelper.parseClockMinutes(time) else { return l.t("请选择执行时间","Enter a valid time") }
            let enabled = previous == nil || previous?.schedule.kind == .manual ||
                (previous?.schedule.enabled == true && !config.globalPaused)
            item.schedule = TriggerSchedule(kind:kind,enabled:enabled,timeMinutes:clock,updatedAt:now)
        default:
            guard let previous, previous.schedule.kind == kind, previous.scriptPath == target else {
                return l.t("请选择触发条件","Choose when to run")
            }
            item.schedule = previous.schedule
        }
        if conflicts(item, enabling: item.schedule.isArmed) {
            return l.t("此操作已有相同或重叠的触发时间。","This action already has a matching or overlapping schedule.")
        }
        item.updatedAt = now
        let saved = writeChange { config in
            if item.schedule.isArmed && (i == nil || previous?.schedule.kind == .manual) {
                Self.separatePauses(&config,now:now)
            }
            if let i { config.scripts[i] = item }
            else { config.scripts.append(item) }
        }
        return saved ? nil : l.t("未能保存，请重试","Could not save. Try again.")
    }

    func removeTask(id:String) -> (CustomScriptTrigger, Int)? {
        guard let i = config.scripts.firstIndex(where:{ $0.id == id }) else { return nil }
        let entry = config.scripts[i]
        guard writeChange({ $0.scripts.remove(at:i) }) else { return nil }
        return (entry,i)
    }

    func restoreTask(_ removal:(CustomScriptTrigger, Int), now:Date) -> Bool {
        var (entry,index) = removal
        // Undo restores the entry, not an opportunity to backfill a missed one-shot run.
        if entry.schedule.kind == .once, (entry.schedule.onceAt ?? .distantPast) <= now {
            entry.schedule.enabled = false
        }
        guard !config.scripts.contains(where:{ $0.id == entry.id }), config.scripts.count < Self.maxScripts,
              !conflicts(entry, enabling: entry.schedule.isArmed && !config.globalPaused) else { return false }
        entry.schedule.updatedAt = now
        if entry.schedule.kind == .interval { entry.schedule.lastScheduledAt = now }
        return writeChange { $0.scripts.insert(entry,at:min(index,$0.scripts.count)) }
    }

    @discardableResult
    func setScheduleEnabled(id: String, enabled: Bool, now: Date) -> Bool {
        guard let i = config.scripts.firstIndex(where: { $0.id == id }),
              config.scripts[i].schedule.kind != .manual else { return false }
        var item = config.scripts[i]
        if (item.schedule.enabled && !config.globalPaused) == enabled { return true }
        if enabled && conflicts(item, enabling:true) { return false }
        if enabled, item.schedule.kind == .once, (item.schedule.onceAt ?? .distantPast) <= now { return false }
        // Retain fired slots so toggling cannot re-run the current slot.
        item.schedule.enabled = enabled
        item.schedule.updatedAt = now
        if enabled && item.schedule.kind == .interval { item.schedule.lastScheduledAt = now }
        item.updatedAt = now
        return writeChange { config in
            if enabled { Self.separatePauses(&config,now:now) }
            config.scripts[i] = item
        }
    }

    @discardableResult
    public func toggleGlobalPaused(now: Date = .now) -> Bool {
        _ = writeChange { next in
            next.globalPaused.toggle()
            next.lastTickAt = now
            if !next.globalPaused {
                // Resume from now rather than replaying slots from the pause.
                for idx in next.scripts.indices where next.scripts[idx].schedule.kind == .interval {
                    next.scripts[idx].schedule.lastScheduledAt = now
                }
            }
        }
        return config.globalPaused
    }

    @discardableResult
    public func clearLogs() -> Bool {
        config.logs.isEmpty || writeChange { $0.logs.removeAll() }
    }

    // Commit the slot, interval anchor and one-shot disarm before dispatch.
    @discardableResult
    public func applyTickState(
        slotKeys: [String],
        intervalScriptIDs: [String],
        onceScriptIDsToDisable: [String] = [],
        missedEvents: [ScheduledScriptEvent],
        now: Date
    ) -> Bool {
        let prior = config, wasDirty = dirty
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
        for scriptID in onceScriptIDsToDisable {
            if let idx = config.scripts.firstIndex(where: { $0.id == scriptID }),
               config.scripts[idx].schedule.kind == .once {
                config.scripts[idx].schedule.enabled = false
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
        return !changed || commit(orRestore: prior, wasDirty: wasDirty)
    }

    public func recordExecutionResult(
        scriptID: String,
        scriptName: String,
        source: TriggerRunSource,
        result: ScriptExecutionResult,
        finishedAt: Date
    ) {
        guard let idx = config.scripts.firstIndex(where: { $0.id == scriptID }) else {
            // Trigger was deleted while running: skip writing a ghost log entry.
            return
        }
        config.scripts[idx].lastRunAt = finishedAt
        config.scripts[idx].lastOutcome = result.outcome
        config.scripts[idx].lastExitCode = result.exitCode
        config.scripts[idx].lastDurationSeconds = result.durationSeconds
        config.scripts[idx].lastOutputSummary = result.outputSummary

        appendLog(
            TriggerExecutionLogEntry(
                timestamp: finishedAt,
                scriptID: scriptID,
                scriptName: scriptName,
                source: source,
                outcome: result.outcome,
                exitCode: result.exitCode,
                durationSeconds: result.durationSeconds,
                outputSummary: result.outputSummary,
                outputDetail: result.outputDetail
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

    // MARK: - Private Validation Helpers

    private func normalizeOptionalWorkingDirectory(_ raw: String) -> Result<String, TriggerValidationError> {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .success("") }
        switch TriggerPathHelper.normalizePath(trimmed, homeDirectory: homeDirectory) {
        case let .success(path): return .success(path)
        case .failure: return .failure(.invalidWorkingDirectory(trimmed))
        }
    }

    private func normalizeOptionalOpenWithApp(_ raw: String) -> String {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "" }
        if cleaned.hasPrefix("~/") || cleaned == "~" {
            if case let .success(expanded) = TriggerPathHelper.normalizePath(cleaned, homeDirectory: homeDirectory) {
                cleaned = expanded
            }
        }
        return String(cleaned.prefix(160))
    }

    private func validateTargetFields(
        kind: inout TriggerTargetKind,
        pathRaw: String,
        commandOrURLRaw: String,
        excludingID: String?,
        verifyOnDisk: Bool,
        checkDuplicate: Bool = true
    ) -> Result<(path: String, commandOrURL: String), TriggerValidationError> {
        switch kind {
        case .script, .application, .openItem:
            let normalizedPath: String
            switch TriggerPathHelper.normalizePath(pathRaw, homeDirectory: homeDirectory) {
            case let .success(p): normalizedPath = p
            case let .failure(err): return .failure(err)
            }

            // Auto-promote .app selected under .script to .application so Finder & manual entry both feel effortless.
            if kind == .script && TriggerPathHelper.isApplicationBundlePath(normalizedPath) {
                kind = .application
            }

            switch kind {
            case .application:
                guard TriggerPathHelper.isApplicationBundlePath(normalizedPath) else {
                    return .failure(.invalidApplicationBundle(TriggerPathHelper.abbreviateHome(normalizedPath, homeDirectory: homeDirectory)))
                }
            case .script:
                if verifyOnDisk {
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: normalizedPath, isDirectory: &isDir), isDir.boolValue {
                        if !TriggerPathHelper.isRunnableScriptBundlePath(normalizedPath) {
                            return .failure(.directoryNotSupported(TriggerPathHelper.abbreviateHome(normalizedPath, homeDirectory: homeDirectory)))
                        }
                    }
                }
                if let disallowedExt = TriggerPathHelper.nonScriptExtensionIfDisallowed(for: normalizedPath) {
                    return .failure(.unsupportedNonScriptFile(disallowedExt))
                }
            case .openItem:
                // Any file or directory is valid for openItem.
                break
            default:
                break
            }

            if checkDuplicate, let existing = config.scripts.first(where: {
                $0.id != excludingID && $0.targetKind == kind && $0.scriptPath == normalizedPath
            }) {
                return .failure(.duplicateTarget(existing.displayName))
            }
            return .success((path: normalizedPath, commandOrURL: ""))

        case .url:
            let validatedURL: String
            switch TriggerPathHelper.validateURL(commandOrURLRaw) {
            case let .success(u): validatedURL = u
            case let .failure(err): return .failure(err)
            }
            if let existing = config.scripts.first(where: {
                $0.id != excludingID && $0.targetKind == .url && $0.commandOrURL == validatedURL
            }) {
                return .failure(.duplicateTarget(existing.displayName))
            }
            return .success((path: "", commandOrURL: validatedURL))

        case .shortcut:
            let trimmed = commandOrURLRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return .failure(.emptyCommandOrURL(.shortcut))
            }
            if let existing = config.scripts.first(where: {
                $0.id != excludingID && $0.targetKind == .shortcut && $0.commandOrURL == trimmed
            }) {
                return .failure(.duplicateTarget(existing.displayName))
            }
            return .success((path: "", commandOrURL: trimmed))

        case .shellCommand:
            let trimmed = commandOrURLRaw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return .failure(.emptyCommandOrURL(.shellCommand))
            }
            return .success((path: "", commandOrURL: trimmed))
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

private extension TriggerSchedule {
    var weekdaysForClock: Set<Int>? {
        switch kind {
        case .daily: Set(1...7)
        case .workdays: Set(1...5)
        case .weekly: Set(weekdays)
        default: nil
        }
    }

    func overlaps(_ other: TriggerSchedule, calendar: Calendar) -> Bool {
        if let days = weekdaysForClock, let repeatDays = other.weekdaysForClock {
            return timeMinutes == other.timeMinutes && !days.isDisjoint(with:repeatDays)
        }
        if kind == .once {
            guard let at = onceAt else { return false }
            if other.kind == .once, let second = other.onceAt { return calendar.isDate(at,equalTo:second,toGranularity:.minute) }
            guard other.timeMinutes == calendar.component(.hour,from:at)*60 + calendar.component(.minute,from:at) else { return false }
            if let days = other.weekdaysForClock {
                return days.contains((calendar.component(.weekday,from:at)+5)%7+1)
            }
            if other.kind == .monthly {
                let day = calendar.component(.day,from:at)
                return other.monthDays.contains(day) || other.monthDays.contains(-1) && calendar.range(of:.day,in:.month,for:at)?.last == day
            }
            return false
        }
        if other.kind == .once { return other.overlaps(self, calendar:calendar) }
        if kind == .monthly || other.kind == .monthly {
            guard timeMinutes == other.timeMinutes else { return false }
            if kind != other.kind { return weekdaysForClock != nil || other.weekdaysForClock != nil }
            func dates(_ days:[Int]) -> Set<Int> {
                days.contains(-1) ? Set(days).union(28...31) : Set(days)
            }
            return !dates(monthDays).isDisjoint(with:dates(other.monthDays))
        }
        guard kind == other.kind else { return false }
        return intervalMinutes == other.intervalMinutes && cronExpression == other.cronExpression && watchPath == other.watchPath
    }
}
