import CryptoKit
import Darwin
import Foundation

// MARK: - Persistent Update History & Coordinator

public struct EnvironmentUpdateHistoryRecord: Codable, Sendable, Equatable {
    public var lastCheckedAt: Date?
    public var totalSilentUpdates: Int
    public var lastSilentSummary: EnvironmentUpdateSummary?
    public var cachedItems: [EnvironmentSoftwareItem]?

    public init(
        lastCheckedAt: Date? = nil,
        totalSilentUpdates: Int = 0,
        lastSilentSummary: EnvironmentUpdateSummary? = nil,
        cachedItems: [EnvironmentSoftwareItem]? = nil
    ) {
        self.lastCheckedAt = lastCheckedAt
        self.totalSilentUpdates = totalSilentUpdates
        self.lastSilentSummary = lastSilentSummary
        self.cachedItems = cachedItems
    }
}

public protocol EnvironmentUpdating: AnyObject, Sendable {
    func configureDataDirectory(_ path: String?)
    func currentState(now: Date) -> EnvironmentUpdateUIState
    func triggerCheck(
        now: Date,
        silentAutoUpdateAfterCheck: Bool,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onSilentCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) -> Bool
    func triggerUpdateAll(
        now: Date,
        silent: Bool,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) -> Bool
    func triggerUpdateItem(
        itemID: String,
        now: Date,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) -> Bool
    func shouldRunScheduledCheck(now: Date, intervalHours: Double) -> Bool
    func triggerSilentBackgroundCheck(
        now: Date,
        minAgeSeconds: TimeInterval,
        onCompleted: @escaping @Sendable (EnvironmentUpdateUIState) -> Void
    ) -> Bool
    func retryDeferredSilentUpdatesIfExited(
        activeBundleIDs: Set<String>,
        now: Date,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) -> Bool
    func dismissBanner()
    func cancel()
}

public extension EnvironmentUpdating {
    @discardableResult
    func triggerSilentBackgroundCheck(
        now: Date,
        minAgeSeconds: TimeInterval,
        onCompleted: @escaping @Sendable (EnvironmentUpdateUIState) -> Void
    ) -> Bool {
        false
    }

    @discardableResult
    func retryDeferredSilentUpdatesIfExited(
        activeBundleIDs: Set<String>,
        now: Date,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) -> Bool {
        false
    }
}

public final class EnvironmentUpdateCoordinator: EnvironmentUpdating, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.aibro.plugin.ai-env.updates", qos: .utility)

    private let cancellation: CommandCancellation
    private let scanner: any EnvironmentScanning
    private let itemUpdater: any EnvironmentItemUpdating
    private let minStepDurationSeconds: TimeInterval

    private var phase: EnvironmentUpdatePhase = .idle
    private var items: [EnvironmentSoftwareItem] = []
    private var history = EnvironmentUpdateHistoryRecord()
    private var historyFileURL: URL?
    private var isCancelled = false
    private var isBackgroundChecking = false
    private var hasCachedInventory = false

    public init(
        scanner: (any EnvironmentScanning)? = nil,
        itemUpdater: (any EnvironmentItemUpdating)? = nil,
        minStepDurationSeconds: TimeInterval = 0.16
    ) {
        let cancelToken = CommandCancellation()
        self.cancellation = cancelToken
        self.scanner = scanner ?? LiveEnvironmentScanner(cancellation: cancelToken)
        self.itemUpdater = itemUpdater ?? LiveEnvironmentItemUpdater(cancellation: cancelToken)
        self.minStepDurationSeconds = max(0, minStepDurationSeconds)
    }

    public func configureDataDirectory(_ path: String?) {
        guard let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return
        }
        let target = URL(fileURLWithPath: trimmed, isDirectory: true)
            .appendingPathComponent("env-updates.json", isDirectory: false)
        var loadedRecord: EnvironmentUpdateHistoryRecord?
        if let data = try? Data(contentsOf: target) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            loadedRecord = try? decoder.decode(EnvironmentUpdateHistoryRecord.self, from: data)
        }
        lock.withLock {
            historyFileURL = target
            if let loaded = loadedRecord {
                history = loaded
                if items.isEmpty, let persistedItems = loaded.cachedItems, !persistedItems.isEmpty {
                    hasCachedInventory = true
                items = EnvironmentUpdateAlgorithms.sortItems(persistedItems.map { item in
                        var copy = item
                        if copy.status == .updating {
                            copy.status = .updateAvailable
                        }
                        return copy
                    })
                }
            }
        }
    }

    public func currentState(now: Date = .now) -> EnvironmentUpdateUIState {
        lock.withLock {
            EnvironmentUpdateUIState(
                phase: phase,
                items: items,
                lastCheckedAt: history.lastCheckedAt,
                lastSilentSummary: history.lastSilentSummary,
                totalSilentUpdates: history.totalSilentUpdates
            )
        }
    }

    public func shouldRunScheduledCheck(now: Date, intervalHours: Double) -> Bool {
        lock.withLock {
            switch phase {
            case .checking, .updating: return false
            default: break
            }
            guard let last = history.lastCheckedAt else { return true }
            return now.timeIntervalSince(last) >= max(1.0, intervalHours) * 3_600.0
        }
    }

    public func dismissBanner() {
        lock.withLock {
            if case let .finished(summary, _) = phase {
                phase = .finished(summary: summary, dismissed: true)
            }
        }
    }

    public func cancel() {
        lock.withLock { isCancelled = true }
        cancellation.cancel()
    }

    @discardableResult
    public func triggerCheck(
        now: Date = .now,
        silentAutoUpdateAfterCheck: Bool,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onSilentCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) -> Bool {
        let accepted: Bool = lock.withLock {
            if isBackgroundChecking { return false }
            switch phase {
            case .checking, .updating: return false
            default:
                isCancelled = false
                cancellation.reset()
                phase = .checking(progressFraction: 0.12, detail: "正在检查 AI 软件与 CLI 版本…")
                return true
            }
        }
        guard accepted else { return false }

        queue.async { [weak self] in
            guard let self else { return }
            let scanned = self.scanner.scanEnvironment { [weak self] frac, detail in
                guard let self, !self.lock.withLock({ self.isCancelled }) else { return }
                self.lock.withLock {
                    self.phase = .checking(progressFraction: min(0.95, max(0.1, frac)), detail: detail)
                }
                onStateChange(self.currentState(now: .now))
            }
            let checkedAt = Date.now
            let targets = self.lock.withLock { () -> [String]? in
                guard !self.isCancelled else {
                    self.phase = .idle
                    return nil
                }
                self.acceptScan(scanned, at: checkedAt)
                let pending = silentAutoUpdateAfterCheck ? self.items.filter(\.canSilentAutoUpdate) : []
                if let first = pending.first {
                    self.phase = .updating(stepIndex: 1, totalSteps: pending.count, currentName: first.name,
                        progressFraction: 0.08, updatedSoFar: 0, wasSilent: true)
                } else {
                    self.phase = .idle
                }
                return pending.map(\.id)
            }
            guard let targets else { return }
            self.persistHistory()
            onStateChange(self.currentState(now: checkedAt))
            if !targets.isEmpty {
                self.runUpdateBatch(targetIDs: targets, silent: true, onStateChange: onStateChange,
                    onCompleted: onSilentCompleted)
            }
        }
        return true
    }

    /// Runs a quiet, read-only update check in the background without transitioning `phase` to `.checking`,
    /// so an active "Optimization Finished" completion card is never interrupted.
    /// Ideal for piggybacking on `optimize-now` when the last check is older than `minAgeSeconds` (default 30 min).
    @discardableResult
    public func triggerSilentBackgroundCheck(
        now: Date = .now,
        minAgeSeconds: TimeInterval = 30 * 60,
        onCompleted: @escaping @Sendable (EnvironmentUpdateUIState) -> Void
    ) -> Bool {
        let accepted: Bool = lock.withLock {
            if isBackgroundChecking { return false }
            switch phase {
            case .checking, .updating: return false
            default: break
            }
            if let last = history.lastCheckedAt, now.timeIntervalSince(last) < max(0, minAgeSeconds) {
                return false
            }
            isCancelled = false
            cancellation.reset()
            isBackgroundChecking = true
            return true
        }
        guard accepted else { return false }

        queue.async { [weak self] in
            guard let self else { return }
            let scanned = self.scanner.scanEnvironment { _, _ in }
            let checkedAt = Date.now
            let accepted = self.lock.withLock { () -> Bool in
                defer { self.isBackgroundChecking = false }
                guard !self.isCancelled, !scanned.isEmpty else { return false }
                self.acceptScan(scanned, at: checkedAt)
                return true
            }
            guard accepted else { return }
            self.persistHistory()
            onCompleted(self.currentState(now: checkedAt))
        }
        return true
    }

    @discardableResult
    public func triggerUpdateAll(
        now: Date = .now,
        silent: Bool,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) -> Bool {
        let targets: [EnvironmentSoftwareItem] = lock.withLock {
            if isBackgroundChecking { return [] }
            switch phase {
            case .checking, .updating: return []
            default:
                let list = items.filter { silent ? $0.canSilentAutoUpdate : $0.canOneClickUpdate }
                guard !list.isEmpty else { return [] }
                isCancelled = false
                cancellation.reset()
                phase = .updating(
                    stepIndex: 1,
                    totalSteps: list.count,
                    currentName: list[0].name,
                    progressFraction: 0.08,
                    updatedSoFar: 0,
                    wasSilent: silent
                )
                return list
            }
        }
        guard !targets.isEmpty else { return false }

        queue.async { [weak self] in
            self?.runUpdateBatch(
                targetIDs: targets.map(\.id),
                silent: silent,
                onStateChange: onStateChange,
                onCompleted: onCompleted
            )
        }
        return true
    }

    @discardableResult
    public func triggerUpdateItem(
        itemID: String,
        now: Date = .now,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) -> Bool {
        let accepted: Bool = lock.withLock {
            if isBackgroundChecking { return false }
            switch phase {
            case .checking, .updating: return false
            default:
                guard let target = items.first(where: { $0.id == itemID && $0.canRetryOrUpdate }) else {
                    return false
                }
                isCancelled = false
                cancellation.reset()
                phase = .updating(
                    stepIndex: 1,
                    totalSteps: 1,
                    currentName: target.name,
                    progressFraction: 0.12,
                    updatedSoFar: 0,
                    wasSilent: false
                )
                return true
            }
        }
        guard accepted else { return false }

        queue.async { [weak self] in
            self?.runUpdateBatch(
                targetIDs: [itemID],
                silent: false,
                onStateChange: onStateChange,
                onCompleted: onCompleted
            )
        }
        return true
    }

    @discardableResult
    public func retryDeferredSilentUpdatesIfExited(
        activeBundleIDs: Set<String>,
        now: Date = .now,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) -> Bool {
        let activeLower = Set(activeBundleIDs.map { $0.lowercased() })
        let targets: [EnvironmentSoftwareItem] = lock.withLock {
            if isBackgroundChecking { return [] }
            switch phase {
            case .checking, .updating:
                return []
            default:
                let eligible = items.filter { item in
                    guard item.status == .deferredRunning, item.canSilentAutoUpdate else { return false }
                    if let bid = item.bundleIdentifier?.lowercased(), !bid.isEmpty {
                        return !activeLower.contains(bid)
                    }
                    return false
                }
                guard !eligible.isEmpty else { return [] }
                isCancelled = false
                cancellation.reset()
                phase = .updating(
                    stepIndex: 1,
                    totalSteps: eligible.count,
                    currentName: eligible[0].name,
                    progressFraction: 0.08,
                    updatedSoFar: 0,
                    wasSilent: true
                )
                return eligible
            }
        }
        guard !targets.isEmpty else { return false }

        queue.async { [weak self] in
            self?.runUpdateBatch(
                targetIDs: targets.map(\.id),
                silent: true,
                onStateChange: onStateChange,
                onCompleted: onCompleted
            )
        }
        return true
    }

    // Called under lock. Preserve the badge only for the exact version we last observed.
    private func acceptScan(_ scanned: [EnvironmentSoftwareItem], at now: Date) {
        let previous = items.filter { $0.status == .updated }
        let byID = Dictionary(grouping: scanned, by: \.id)
        items = EnvironmentUpdateAlgorithms.sortItems(scanned.compactMap { item in
            guard byID[item.id]?.count == 1 else { return nil }
            var copy = item
            if item.status == .upToDate, let known = previous.first(where: {
                $0.id == item.id && $0.installedVersion == item.installedVersion
            }) {
                copy.status = .updated
                copy.updatedAt = known.updatedAt
            }
            return copy
        })
        hasCachedInventory = false
        history.lastCheckedAt = now
    }

    private func runUpdateBatch(
        targetIDs: [String],
        silent: Bool,
        onStateChange: @escaping @Sendable (EnvironmentUpdateUIState) -> Void,
        onCompleted: @escaping @Sendable (EnvironmentUpdateSummary) -> Void
    ) {
        let wallStart = Date.now
        var updatedCount = 0
        var deferredCount = 0
        var failedCount = 0
        var updatedNames: [String] = []
        let total = targetIDs.count

        // Cached commands, paths and download URLs are display data. Re-resolve before execution.
        let fresh = lock.withLock({ hasCachedInventory && !isCancelled })
            ? Dictionary(grouping: scanner.scanEnvironment { _, _ in }, by: \.id) : nil
        for (index, itemID) in targetIDs.enumerated() {
            if lock.withLock({ isCancelled }) {
                lock.withLock { phase = .idle }
                return
            }

            let stepStart = Date.now
            let itemOpt: EnvironmentSoftwareItem? = lock.withLock {
                guard let idx = items.firstIndex(where: { $0.id == itemID }) else { return nil }
                let original = items[idx]
                items[idx].status = .updating
                let frac = max(0.08, Double(index) / Double(max(1, total)))
                phase = .updating(
                    stepIndex: index + 1,
                    totalSteps: total,
                    currentName: items[idx].name,
                    progressFraction: frac,
                    updatedSoFar: updatedCount,
                    wasSilent: silent
                )
                return original
            }
            guard let item = itemOpt else { continue }
            onStateChange(currentState(now: .now))

            let result: AtomicAppBundleInstaller.InstallResult
            if let fresh {
                if let matches = fresh[item.id], matches.count == 1, let live = matches.first,
                   live.installedVersion == item.installedVersion, live.latestVersion == item.latestVersion,
                   live.updateSource == item.updateSource, live.installPath == item.installPath,
                   live.bundleIdentifier == item.bundleIdentifier, live.kind == item.kind,
                   silent ? live.canSilentAutoUpdate : live.canOneClickUpdate {
                    result = itemUpdater.update(item: live, silent: silent)
                } else {
                    result = .failed("软件已变化，请重新检查")
                }
            } else {
                result = itemUpdater.update(item: item, silent: silent)
            }
            let measured = result == .installed && !cancellation.isCancelled
                ? itemUpdater.verifyInstalledVersion(for: item)
                : nil

            lock.withLock {
                if let idx = items.firstIndex(where: { $0.id == itemID }) {
                    guard !isCancelled else {
                        items[idx].status = item.status
                        return
                    }
                    switch result {
                    case .installed:
                        if let verified = EnvironmentUpdateAlgorithms.verifiedUpgrade(
                            from: item.installedVersion, target: item.latestVersion, measured: measured
                        ) {
                            items[idx].installedVersion = verified
                            items[idx].latestVersion = verified
                            items[idx].status = .updated
                            items[idx].updatedAt = Date.now
                            updatedCount += 1
                            updatedNames.append(items[idx].name)
                        } else {
                            if let actual = EnvironmentUpdateAlgorithms.measuredVersion(measured) {
                                items[idx].installedVersion = actual
                            }
                            items[idx].status = .failed("未能确认新版本")
                            items[idx].updatedAt = nil
                            failedCount += 1
                        }
                    case .deferredRunning:
                        items[idx].status = .deferredRunning
                        items[idx].isRunning = true
                        deferredCount += 1
                    case let .failed(reason):
                        items[idx].status = .failed(reason)
                        failedCount += 1
                    }
                    // Mole-style ordering: immediately move completed items below remaining pending items!
                    items = EnvironmentUpdateAlgorithms.sortItems(items)
                }
            }

            if minStepDurationSeconds > 0 && !silent {
                let remaining = minStepDurationSeconds - Date.now.timeIntervalSince(stepStart)
                if remaining > 0.01 && !lock.withLock({ isCancelled }) {
                    let endFrac = min(0.95, Double(index + 1) / Double(max(1, total)))
                    lock.withLock {
                        phase = .updating(
                            stepIndex: index + 1,
                            totalSteps: total,
                            currentName: item.name,
                            progressFraction: endFrac,
                            updatedSoFar: updatedCount,
                            wasSilent: silent
                        )
                    }
                    onStateChange(currentState(now: .now))
                    Thread.sleep(forTimeInterval: remaining)
                }
            }
        }

        if lock.withLock({ isCancelled }) {
            lock.withLock { phase = .idle }
            return
        }

        let finishedAt = Date.now
        let summary = EnvironmentUpdateSummary(
            completedAt: finishedAt,
            updatedCount: updatedCount,
            deferredCount: deferredCount,
            failedCount: failedCount,
            totalAttempted: total,
            durationSeconds: max(0.1, finishedAt.timeIntervalSince(wallStart)),
            wasSilent: silent,
            updatedNames: updatedNames
        )

        lock.withLock {
            if silent {
                if updatedCount > 0 {
                    history.totalSilentUpdates += updatedCount
                    history.lastSilentSummary = summary
                }
                phase = .idle
            } else {
                phase = .finished(summary: summary, dismissed: false)
            }
        }
        persistHistory()

        onStateChange(currentState(now: finishedAt))
        onCompleted(summary)
    }

    private func persistHistory() {
        let (record, url) = lock.withLock { () -> (EnvironmentUpdateHistoryRecord, URL?) in
            history.cachedItems = items
            return (history, historyFileURL)
        }
        guard let url else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(record) {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? data.write(to: url, options: .atomic)
        }
    }
}
