import CoreGraphics
import Darwin
import Foundation
import IOKit
import IOKit.pwr_mgt

// MARK: - Keep Screen Awake & External Display Power Control Models

public enum KeepAwakePauseReason: String, Sendable, Equatable {
    case lowBattery
    case criticalThermal

    public func localizedLabel(_ locale: MonitorLocale) -> String {
        switch self {
        case .lowBattery:
            return locale.text("低电量暂停", "Low Battery")
        case .criticalThermal:
            return locale.text("过热暂停", "Thermal")
        }
    }
}

public struct DisplayPowerState: Sendable, Equatable {
    public var keepAwakeEnabled: Bool
    public var keepAwakeAssertionActive: Bool
    public var keepAwakeStartedAt: Date?
    public var keepAwakePauseReason: KeepAwakePauseReason?
    public var hasBuiltinDisplay: Bool
    public var activeExternalDisplayCount: Int
    public var disabledExternalDisplayCount: Int
    public var externalDisplayNames: [String]

    public static let initial = DisplayPowerState(
        keepAwakeEnabled: false,
        keepAwakeAssertionActive: false,
        keepAwakeStartedAt: nil,
        keepAwakePauseReason: nil,
        hasBuiltinDisplay: false,
        activeExternalDisplayCount: 0,
        disabledExternalDisplayCount: 0,
        externalDisplayNames: []
    )

    public init(
        keepAwakeEnabled: Bool = false,
        keepAwakeAssertionActive: Bool = false,
        keepAwakeStartedAt: Date? = nil,
        keepAwakePauseReason: KeepAwakePauseReason? = nil,
        hasBuiltinDisplay: Bool = false,
        activeExternalDisplayCount: Int = 0,
        disabledExternalDisplayCount: Int = 0,
        externalDisplayNames: [String] = []
    ) {
        self.keepAwakeEnabled = keepAwakeEnabled
        self.keepAwakeAssertionActive = keepAwakeAssertionActive
        self.keepAwakeStartedAt = keepAwakeStartedAt
        self.keepAwakePauseReason = keepAwakePauseReason
        self.hasBuiltinDisplay = hasBuiltinDisplay
        self.activeExternalDisplayCount = activeExternalDisplayCount
        self.disabledExternalDisplayCount = disabledExternalDisplayCount
        self.externalDisplayNames = externalDisplayNames
    }

    public var hasAnyExternalDisplay: Bool {
        activeExternalDisplayCount > 0 || disabledExternalDisplayCount > 0
    }

    /// True when at least one other active display remains (MacBook built-in + external, or desktop Mac with 2+ monitors)
    /// so external video can be toggled off/on for the current session without stranding the user.
    public var supportsSessionExternalToggle: Bool {
        if hasBuiltinDisplay && hasAnyExternalDisplay { return true }
        if !hasBuiltinDisplay && (activeExternalDisplayCount + disabledExternalDisplayCount) >= 2 { return true }
        return false
    }

    /// True whenever one or more physical external displays are currently disabled for this session
    /// and can be re-enabled by the user.
    public var externalDisplaySessionDisabled: Bool {
        disabledExternalDisplayCount > 0
    }

    public func formattedAwakeDuration(now: Date, locale: MonitorLocale) -> String? {
        guard keepAwakeEnabled, keepAwakeAssertionActive, let started = keepAwakeStartedAt else {
            return nil
        }
        let elapsedSeconds = max(0, Int(now.timeIntervalSince(started)))
        let totalMinutes = elapsedSeconds / 60
        if totalMinutes < 1 {
            return nil
        }
        let hours = totalMinutes / 60
        let mins = totalMinutes % 60
        if hours > 0 {
            return locale.isEnglish ? "\(hours)h \(mins)m" : "\(hours)h\(mins)m"
        }
        return "\(mins)m"
    }
}

public struct DisplayPowerActionResult: Sendable, Equatable {
    public let success: Bool
    public let mode: String
    public let messageZh: String
    public let messageEn: String

    public init(success: Bool, mode: String, messageZh: String, messageEn: String) {
        self.success = success
        self.mode = mode
        self.messageZh = messageZh
        self.messageEn = messageEn
    }

    public func localizedMessage(_ locale: MonitorLocale) -> String {
        locale.text(messageZh, messageEn)
    }
}

// MARK: - Pure Physical External Display Classification (Unit-Testable, Rejects Virtual/Dummy/AirPlay/Sidecar)

public struct PhysicalExternalDisplaySignature: Sendable, Equatable {
    public let vendorID: UInt32
    public let productID: UInt32
    public let productName: String
    public let transport: String

    public init(vendorID: UInt32, productID: UInt32, productName: String, transport: String) {
        self.vendorID = vendorID
        self.productID = productID
        self.productName = productName
        self.transport = transport
    }
}

public enum DisplayPowerControllerLogic {
    /// Apple's virtual/headless/unknown vendor sentinel (`'unkn'` = `0x756e6b6e`).
    public static let virtualUnknownVendorID: UInt32 = 0x756E_6B6E
    private static let physicalExternalTransports = ["DP", "HDMI", "DVI", "VGA", "TB", "THUNDERBOLT"]
    private static let virtualOrInternalTransports = ["VIRTUAL", "AIRPLAY", "SIDECAR", "EMBEDDED", "EDP", "MIPI", "DSI"]

    public static func isPhysicalExternalTransport(upstream: String, downstream: String) -> Bool {
        let combined = "\(upstream) \(downstream)".uppercased()
        if combined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return false
        }
        for bad in virtualOrInternalTransports where combined.contains(bad) {
            return false
        }
        return physicalExternalTransports.contains { combined.contains($0) }
    }

    /// Determines whether a CoreGraphics display ID represents a REAL physical external monitor,
    /// strictly filtering out built-in panels, mirror copies, BetterDisplay/headless virtual dummies,
    /// AirPlay targets, and Sidecar iPads.
    public static func isRealPhysicalExternalDisplay(
        isBuiltin: Bool,
        isMirrorSlave: Bool,
        vendorID: UInt32,
        modelID: UInt32,
        physicalWidthMM: Double,
        physicalHeightMM: Double,
        hardwareSignaturesAvailable: Bool,
        hardwareSignatures: [PhysicalExternalDisplaySignature]
    ) -> Bool {
        guard !isBuiltin, !isMirrorSlave else { return false }
        guard vendorID != 0,
              vendorID != virtualUnknownVendorID,
              vendorID != 0xFFFF_FFFF,
              modelID != 0xFFFF_FFFF else {
            return false
        }
        // Reject zero-sized / virtual dummy framebuffers without real EDID panel dimensions (< 50mm)
        guard physicalWidthMM >= 50.0, physicalHeightMM >= 50.0 else {
            return false
        }
        // On Apple Silicon where IOMobileFramebuffer exposes real wire transport (DP/HDMI/Thunderbolt),
        // require an explicit physical transport match so AirPlay/Sidecar/virtual screens never masquerade as external monitors.
        if hardwareSignaturesAvailable {
            return hardwareSignatures.contains { $0.vendorID == vendorID && $0.productID == modelID }
        }
        return true
    }
}

// MARK: - Display Hardware Backend Abstraction (Allows Deterministic Tests of Real State Machine)

public struct DisplayTopologySnapshot: Sendable, Equatable {
    public let allOnlineIDs: [CGDirectDisplayID]
    public let hasBuiltinActive: Bool
    public let activeExternalIDs: [CGDirectDisplayID]
    public let inactiveExternalIDs: [CGDirectDisplayID]
    public let externalNames: [String]
    public let mainDisplayID: CGDirectDisplayID?

    public init(
        allOnlineIDs: [CGDirectDisplayID],
        hasBuiltinActive: Bool,
        activeExternalIDs: [CGDirectDisplayID],
        inactiveExternalIDs: [CGDirectDisplayID],
        externalNames: [String],
        mainDisplayID: CGDirectDisplayID? = nil
    ) {
        self.allOnlineIDs = allOnlineIDs
        self.hasBuiltinActive = hasBuiltinActive
        self.activeExternalIDs = activeExternalIDs
        self.inactiveExternalIDs = inactiveExternalIDs
        self.externalNames = externalNames
        self.mainDisplayID = mainDisplayID
    }
}

public protocol DisplayHardwareBackend: Sendable {
    func inspectTopology(trackedDisabledIDs: Set<CGDirectDisplayID>) -> DisplayTopologySnapshot
    /// Attempts to enable or disable `displayIDs`, returning the subset of IDs that succeeded.
    func setDisplaysEnabled(_ displayIDs: [CGDirectDisplayID], enabled: Bool) -> [CGDirectDisplayID]
    func sleepDisplaysNow() -> Bool
    func currentBootTimeSeconds() -> Int64
}

public struct LiveDisplayHardwareBackend: DisplayHardwareBackend {
    private typealias CGSConfigureDisplayEnabledFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError
    private typealias CGSGetDisplayListFn = @convention(c) (UInt32, UnsafeMutablePointer<CGDirectDisplayID>?, UnsafeMutablePointer<UInt32>?) -> CGError

    public init() {}

    public func currentBootTimeSeconds() -> Int64 {
        var boottime = timeval()
        var size = MemoryLayout<timeval>.size
        guard sysctlbyname("kern.boottime", &boottime, &size, nil, 0) == 0, boottime.tv_sec > 0 else {
            return 0
        }
        return Int64(boottime.tv_sec)
    }

    public func sleepDisplaysNow() -> Bool {
        BoundedCommandRunner.run(
            executable: "/usr/bin/pmset",
            arguments: ["displaysleepnow"],
            timeoutSeconds: 4.0
        ) != nil
    }

    public func inspectTopology(trackedDisabledIDs: Set<CGDirectDisplayID>) -> DisplayTopologySnapshot {
        var online: [CGDirectDisplayID] = Array(repeating: 0, count: 16)
        var count: UInt32 = 0
        let onlineIDs: [CGDirectDisplayID]
        if CGGetOnlineDisplayList(UInt32(online.count), &online, &count) == .success, count > 0 {
            onlineIDs = Array(online.prefix(Int(count)))
        } else {
            onlineIDs = []
        }

        // Also inspect CGSGetDisplayList ONLY for previously tracked disabled IDs (never raw unpopulated display slots).
        var candidateIDs = onlineIDs
        if !trackedDisabledIDs.isEmpty, let getAll = Self.cgsGetDisplayListSymbol {
            var allBuf: [CGDirectDisplayID] = Array(repeating: 0, count: 32)
            var allCount: UInt32 = 0
            if getAll(UInt32(allBuf.count), &allBuf, &allCount) == .success, allCount > 0 {
                let onlineSet = Set(onlineIDs)
                for id in allBuf.prefix(Int(allCount)) where trackedDisabledIDs.contains(id) && !onlineSet.contains(id) {
                    candidateIDs.append(id)
                }
            }
        }

        let hwQuery = queryAppleSiliconPhysicalExternalDisplays()
        var hasBuiltinActive = false
        var activeExternal: [CGDirectDisplayID] = []
        var inactiveExternal: [CGDirectDisplayID] = []
        var names: [String] = []
        var mainID: CGDirectDisplayID?

        for id in candidateIDs {
            let isBuiltin = CGDisplayIsBuiltin(id) != 0
            let isActive = CGDisplayIsActive(id) != 0
            if isActive && CGDisplayIsMain(id) != 0 {
                mainID = id
            }
            if isBuiltin {
                if isActive { hasBuiltinActive = true }
                continue
            }

            let isTrackedDisabled = trackedDisabledIDs.contains(id)
            let vendor = CGDisplayVendorNumber(id)
            let model = CGDisplayModelNumber(id)
            let physicalSize = CGDisplayScreenSize(id)
            let isMirrorSlave = CGDisplayMirrorsDisplay(id) != kCGNullDirectDisplay

            let isPhysical = isTrackedDisabled || DisplayPowerControllerLogic.isRealPhysicalExternalDisplay(
                isBuiltin: false,
                isMirrorSlave: isMirrorSlave,
                vendorID: vendor,
                modelID: model,
                physicalWidthMM: Double(physicalSize.width),
                physicalHeightMM: Double(physicalSize.height),
                hardwareSignaturesAvailable: hwQuery.available,
                hardwareSignatures: hwQuery.signatures
            )
            guard isPhysical else { continue }

            if let match = hwQuery.signatures.first(where: { $0.vendorID == vendor && $0.productID == model }),
               !match.productName.isEmpty,
               !names.contains(match.productName) {
                names.append(match.productName)
            }

            if isActive {
                activeExternal.append(id)
            } else {
                inactiveExternal.append(id)
            }
        }

        return DisplayTopologySnapshot(
            allOnlineIDs: onlineIDs,
            hasBuiltinActive: hasBuiltinActive,
            activeExternalIDs: activeExternal,
            inactiveExternalIDs: inactiveExternal,
            externalNames: names,
            mainDisplayID: mainID
        )
    }

    public func setDisplaysEnabled(_ displayIDs: [CGDirectDisplayID], enabled: Bool) -> [CGDirectDisplayID] {
        guard !displayIDs.isEmpty, let fn = Self.configureDisplayEnabledSymbol else { return [] }

        // First try atomic batch transaction
        if applySingleTransaction(fn: fn, displayIDs: displayIDs, enabled: enabled) {
            return displayIDs
        }

        // If a multi-display batch failed (e.g. one monitor was physically unplugged while disabled),
        // retry each display individually so healthy monitors still recover cleanly.
        guard displayIDs.count > 1 else { return [] }
        var succeeded: [CGDirectDisplayID] = []
        for id in displayIDs {
            if applySingleTransaction(fn: fn, displayIDs: [id], enabled: enabled) {
                succeeded.append(id)
            }
        }
        return succeeded
    }

    private func applySingleTransaction(
        fn: CGSConfigureDisplayEnabledFn,
        displayIDs: [CGDirectDisplayID],
        enabled: Bool
    ) -> Bool {
        var config: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&config) == .success, let config else {
            return false
        }
        for id in displayIDs {
            let err = fn(config, id, enabled)
            if err != .success {
                CGCancelDisplayConfiguration(config)
                return false
            }
        }
        return CGCompleteDisplayConfiguration(config, .forSession) == .success
    }

    private func queryAppleSiliconPhysicalExternalDisplays() -> (available: Bool, signatures: [PhysicalExternalDisplaySignature]) {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOMobileFramebuffer"), &iter) == KERN_SUCCESS else {
            return (false, [])
        }
        defer { IOObjectRelease(iter) }

        var sawAnyFramebuffer = false
        var signatures: [PhysicalExternalDisplaySignature] = []
        while true {
            let svc = IOIteratorNext(iter)
            if svc == 0 { break }
            defer { IOObjectRelease(svc) }
            sawAnyFramebuffer = true

            var propsRef: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(svc, &propsRef, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let props = propsRef?.takeRetainedValue() as? [String: Any] else {
                continue
            }
            guard let transport = props["Transport"] as? [String: Any] else { continue }
            let upstream = transport["Upstream"] as? String ?? ""
            let downstream = transport["Downstream"] as? String ?? ""
            guard DisplayPowerControllerLogic.isPhysicalExternalTransport(upstream: upstream, downstream: downstream) else {
                continue
            }
            guard let attrs = props["DisplayAttributes"] as? [String: Any],
                  let prod = attrs["ProductAttributes"] as? [String: Any],
                  let vendor = (prod["LegacyManufacturerID"] as? NSNumber)?.uint32Value,
                  let product = (prod["ProductID"] as? NSNumber)?.uint32Value else {
                continue
            }
            let name = (prod["ProductName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            signatures.append(PhysicalExternalDisplaySignature(
                vendorID: vendor,
                productID: product,
                productName: name,
                transport: downstream.isEmpty ? upstream : downstream
            ))
        }
        return (sawAnyFramebuffer, signatures)
    }

    private static let configureDisplayEnabledSymbol: CGSConfigureDisplayEnabledFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY),
              let sym = dlsym(handle, "CGSConfigureDisplayEnabled") else {
            return nil
        }
        return unsafeBitCast(sym, to: CGSConfigureDisplayEnabledFn.self)
    }()

    private static let cgsGetDisplayListSymbol: CGSGetDisplayListFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY),
              let sym = dlsym(handle, "CGSGetDisplayList") else {
            return nil
        }
        return unsafeBitCast(sym, to: CGSGetDisplayListFn.self)
    }()
}

// MARK: - Protocol for Clean Testing (Unit Tests Never Sleep Real Displays)

public protocol DisplayPowerControlling: AnyObject, Sendable {
    func configureDataDirectory(_ path: String?)
    func currentState(now: Date) -> DisplayPowerState
    func toggleKeepAwake(now: Date) -> DisplayPowerActionResult
    func evaluateSafetyGuards(power: PowerSnapshot, thermal: ThermalPressureLevel, now: Date)
    func toggleOrSleepExternalDisplay(now: Date) -> DisplayPowerActionResult
    func shutdown()
}

public extension DisplayPowerControlling {
    func configureDataDirectory(_ path: String?) {}
}

// MARK: - Boot-Scoped Persistence Record for Session-Disabled External Displays

private struct PersistedDisabledDisplayRecord: Codable, Sendable {
    let bootTimeSeconds: Int64
    let displayIDs: [UInt32]
    let displayNames: [String]
    let disabledAt: Date?
}

// MARK: - Native IOKit & CoreGraphics Implementation (Zero Subprocess Keep-Awake, Zero Root)

public final class LiveDisplayPowerController: DisplayPowerControlling, @unchecked Sendable {
    private let lock = NSLock()
    private let backend: any DisplayHardwareBackend
    private let disableGraceSeconds: TimeInterval

    private var keepAwakeEnabled = false
    private var assertionID: IOPMAssertionID = 0
    private var hasAssertion = false
    private var startedAt: Date?
    private var pauseReason: KeepAwakePauseReason?
    private var sessionDisabledExternalIDs: [CGDirectDisplayID] = []
    private var sessionDisabledNames: [String] = []
    private var lastDisabledAt: Date?
    private var persistenceFileURL: URL?

    public init(
        backend: any DisplayHardwareBackend = LiveDisplayHardwareBackend(),
        disableGraceSeconds: TimeInterval = 2.5
    ) {
        self.backend = backend
        self.disableGraceSeconds = max(0, disableGraceSeconds)
    }

    deinit {
        shutdown()
    }

    public func configureDataDirectory(_ path: String?) {
        guard let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return
        }
        let target = URL(fileURLWithPath: trimmed, isDirectory: true)
            .appendingPathComponent("display-power-state.json", isDirectory: false)
        let currentBoot = backend.currentBootTimeSeconds()

        var loadedRecord: PersistedDisabledDisplayRecord?
        if let data = try? Data(contentsOf: target) {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            loadedRecord = try? decoder.decode(PersistedDisabledDisplayRecord.self, from: data)
        }

        let shouldPurgeStale: Bool = lock.withLock {
            persistenceFileURL = target
            guard let rec = loadedRecord, !rec.displayIDs.isEmpty else {
                return false
            }
            // `.forSession` display disable only survives within the same macOS boot.
            if currentBoot > 0 && rec.bootTimeSeconds > 0 && abs(currentBoot - rec.bootTimeSeconds) > 5 {
                return true
            }
            if sessionDisabledExternalIDs.isEmpty {
                sessionDisabledExternalIDs = rec.displayIDs
                sessionDisabledNames = rec.displayNames
                lastDisabledAt = rec.disabledAt
            }
            return false
        }

        if shouldPurgeStale {
            try? FileManager.default.removeItem(at: target)
        }
    }

    public func currentState(now: Date = .now) -> DisplayPowerState {
        let trackedSnapshot = lock.withLock { Set(sessionDisabledExternalIDs) }
        let topology = backend.inspectTopology(trackedDisabledIDs: trackedSnapshot)

        var shouldPersistChange = false
        let state: DisplayPowerState = lock.withLock {
            let withinGrace: Bool = {
                guard let disabledAt = lastDisabledAt else { return false }
                let delta = now.timeIntervalSince(disabledAt)
                return delta >= -1.0 && delta < disableGraceSeconds
            }()

            // IMPORTANT:
            // 1. NEVER drop a tracked ID just because it left `CGGetOnlineDisplayList` — on Apple Silicon,
            //    `CGSConfigureDisplayEnabled(..., false)` marks the display offline (`online=0, active=0`).
            // 2. During the short post-disable grace window, ignore transient `active=1` reports while
            //    WindowServer/DCP finishes tearing down the video link asynchronously.
            if !withinGrace && !sessionDisabledExternalIDs.isEmpty {
                let activeSet = Set(topology.activeExternalIDs)
                let beforeCount = sessionDisabledExternalIDs.count
                sessionDisabledExternalIDs.removeAll { activeSet.contains($0) }
                if sessionDisabledExternalIDs.count != beforeCount {
                    shouldPersistChange = true
                    if sessionDisabledExternalIDs.isEmpty {
                        sessionDisabledNames.removeAll()
                        lastDisabledAt = nil
                    }
                }
            }

            let trackedSet = Set(sessionDisabledExternalIDs)
            let effectiveActiveExternal: [CGDirectDisplayID] = withinGrace
                ? topology.activeExternalIDs.filter { !trackedSet.contains($0) }
                : topology.activeExternalIDs
            let disabledUnion = trackedSet.union(topology.inactiveExternalIDs)

            var mergedNames = topology.externalNames
            for name in sessionDisabledNames where !name.isEmpty && !mergedNames.contains(name) {
                mergedNames.append(name)
            }

            return DisplayPowerState(
                keepAwakeEnabled: keepAwakeEnabled,
                keepAwakeAssertionActive: hasAssertion,
                keepAwakeStartedAt: startedAt,
                keepAwakePauseReason: pauseReason,
                hasBuiltinDisplay: topology.hasBuiltinActive,
                activeExternalDisplayCount: effectiveActiveExternal.count,
                disabledExternalDisplayCount: disabledUnion.count,
                externalDisplayNames: mergedNames
            )
        }

        if shouldPersistChange {
            persistDisabledState()
        }
        return state
    }

    public func toggleKeepAwake(now: Date = .now) -> DisplayPowerActionResult {
        lock.withLock {
            if keepAwakeEnabled {
                keepAwakeEnabled = false
                pauseReason = nil
                startedAt = nil
                releaseAssertionLocked()
                return DisplayPowerActionResult(
                    success: true,
                    mode: "keep_awake_off",
                    messageZh: "已关闭屏幕常亮，恢复系统自动休眠策略",
                    messageEn: "Keep Screen Awake disabled; normal sleep restored"
                )
            }

            if acquireAssertionLocked() {
                keepAwakeEnabled = true
                pauseReason = nil
                startedAt = now
                return DisplayPowerActionResult(
                    success: true,
                    mode: "keep_awake_on",
                    messageZh: "已开启屏幕常亮（低电量或过热时将自动保护暂停）",
                    messageEn: "Keep Screen Awake enabled (auto-pauses on low battery or critical thermals)"
                )
            }

            return DisplayPowerActionResult(
                success: false,
                mode: "failed",
                messageZh: "无法创建系统防休眠声明，请稍后重试",
                messageEn: "Failed to create macOS keep-awake assertion"
            )
        }
    }

    /// Implements Mole's battery & thermal protection guards:
    /// - Pauses keep-awake when on battery at ≤ 20%, resumes when plugged in or > 25%.
    /// - Pauses keep-awake under `.critical` thermal pressure, resumes once `.nominal` or `.fair`.
    public func evaluateSafetyGuards(power: PowerSnapshot, thermal: ThermalPressureLevel, now: Date = .now) {
        lock.withLock {
            guard keepAwakeEnabled else { return }

            let lowBattery = power.hasBattery && !power.isPluggedIn && (power.batteryPercent ?? 100) <= 20
            let criticalThermal = thermal == .critical

            if lowBattery {
                if hasAssertion { releaseAssertionLocked() }
                pauseReason = .lowBattery
                return
            }

            if criticalThermal {
                if hasAssertion { releaseAssertionLocked() }
                pauseReason = .criticalThermal
                return
            }

            if let existingReason = pauseReason {
                let canResume: Bool = switch existingReason {
                case .lowBattery:
                    power.isPluggedIn || (power.batteryPercent ?? 100) > 25
                case .criticalThermal:
                    thermal == .nominal || thermal == .fair
                }
                if canResume, acquireAssertionLocked() {
                    pauseReason = nil
                    if startedAt == nil { startedAt = now }
                }
            }
        }
    }

    public func toggleOrSleepExternalDisplay(now: Date = .now) -> DisplayPowerActionResult {
        let trackedSnapshot = lock.withLock { Set(sessionDisabledExternalIDs) }
        let topology = backend.inspectTopology(trackedDisabledIDs: trackedSnapshot)

        // Step 1: Restore any session-disabled physical external display(s) first.
        // Do NOT filter tracked IDs by `allOnlineIDs` because disabled displays often drop out of CGGetOnlineDisplayList.
        let (toRestore, hadTrackedIDs): ([CGDirectDisplayID], Bool) = lock.withLock {
            var combined: [CGDirectDisplayID] = []
            for id in sessionDisabledExternalIDs where !combined.contains(id) {
                combined.append(id)
            }
            for id in topology.inactiveExternalIDs where !combined.contains(id) {
                combined.append(id)
            }
            return (combined, !sessionDisabledExternalIDs.isEmpty)
        }

        if !toRestore.isEmpty {
            let restored = backend.setDisplaysEnabled(toRestore, enabled: true)
            lock.withLock {
                sessionDisabledExternalIDs.removeAll()
                sessionDisabledNames.removeAll()
                lastDisabledAt = nil
            }
            persistDisabledState()

            if !restored.isEmpty {
                return DisplayPowerActionResult(
                    success: true,
                    mode: "external_enabled",
                    messageZh: "已恢复外接显示器视频输出",
                    messageEn: "External display video output restored"
                )
            }

            if hadTrackedIDs {
                return DisplayPowerActionResult(
                    success: false,
                    mode: "restore_failed",
                    messageZh: "未能恢复外接显示器（可能已断开连接，请尝试重新拔插线缆）",
                    messageEn: "Could not restore external display (it may be disconnected; try re-plugging)"
                )
            }
        }

        // Step 2: Require a real physical external display
        if topology.activeExternalIDs.isEmpty && topology.inactiveExternalIDs.isEmpty {
            return DisplayPowerActionResult(
                success: false,
                mode: "no_external",
                messageZh: "未检测到真实的物理外接显示器",
                messageEn: "No physical external display detected"
            )
        }

        // Step 3: Multi-display session disconnect (MacBook built-in + external, or desktop Mac with 2+ external monitors)
        let sessionDisableTargets: [CGDirectDisplayID] = {
            if topology.hasBuiltinActive {
                return topology.activeExternalIDs
            }
            if topology.activeExternalIDs.count >= 2 {
                // Keep main display active; disable only secondary external display(s)
                let nonMain = topology.activeExternalIDs.filter { $0 != topology.mainDisplayID }
                return nonMain.isEmpty ? Array(topology.activeExternalIDs.dropFirst()) : nonMain
            }
            return []
        }()

        if !sessionDisableTargets.isEmpty {
            let disabled = backend.setDisplaysEnabled(sessionDisableTargets, enabled: false)
            if !disabled.isEmpty {
                lock.withLock {
                    sessionDisabledExternalIDs = disabled
                    sessionDisabledNames = topology.externalNames
                    lastDisabledAt = now
                }
                persistDisabledState()
                return DisplayPowerActionResult(
                    success: true,
                    mode: "external_disabled",
                    messageZh: "已关闭外接显示器视频输出（USB-C 供电与扩展坞保持连接）",
                    messageEn: "External display disabled (USB-C charging & dock stay connected)"
                )
            }
        }

        // Step 4: Desktop Mac with a single physical external display (e.g. Mac mini + Mi Monitor) — or fallback.
        // Immediately sleep the display cleanly without disabling the sole display permanently (wakes on mouse/key).
        if backend.sleepDisplaysNow() {
            let targetName = topology.externalNames.first
            return DisplayPowerActionResult(
                success: true,
                mode: "display_sleep",
                messageZh: targetName.map { "已熄灭外接显示器（\($0)），移动鼠标或按键即可唤醒" }
                    ?? "已熄灭外接显示器，移动鼠标或按任意键即可唤醒",
                messageEn: targetName.map { "External display (\($0)) put to sleep; move mouse or press a key to wake" }
                    ?? "External display put to sleep; move mouse or press any key to wake"
            )
        }

        return DisplayPowerActionResult(
            success: false,
            mode: "failed",
            messageZh: "关闭外接显示器失败，请稍后重试",
            messageEn: "Failed to turn off external display"
        )
    }

    public func shutdown() {
        lock.withLock {
            keepAwakeEnabled = false
            pauseReason = nil
            startedAt = nil
            releaseAssertionLocked()
        }
        // Intentionally preserve persisted `display-power-state.json` on disk so restarting the plugin
        // within the same macOS session still presents the "Enable External Display" recovery control.
    }

    // MARK: Private Persistence & IOKit Helpers

    private func persistDisabledState() {
        let (url, ids, names, disabledAt) = lock.withLock {
            (persistenceFileURL, sessionDisabledExternalIDs, sessionDisabledNames, lastDisabledAt)
        }
        guard let url else { return }
        if ids.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let record = PersistedDisabledDisplayRecord(
            bootTimeSeconds: backend.currentBootTimeSeconds(),
            displayIDs: ids,
            displayNames: names,
            disabledAt: disabledAt
        )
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

    private func acquireAssertionLocked() -> Bool {
        if hasAssertion { return true }
        var newID: IOPMAssertionID = 0
        let reason = "AI Bro AI Environment Keep Screen Awake" as CFString
        let rc = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason,
            &newID
        )
        guard rc == kIOReturnSuccess else { return false }
        assertionID = newID
        hasAssertion = true
        return true
    }

    private func releaseAssertionLocked() {
        guard hasAssertion else { return }
        _ = IOPMAssertionRelease(assertionID)
        assertionID = 0
        hasAssertion = false
    }
}
