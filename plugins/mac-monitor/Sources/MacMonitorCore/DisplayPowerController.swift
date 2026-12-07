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

    public var externalDisplaySessionDisabled: Bool {
        disabledExternalDisplayCount > 0 && (hasBuiltinDisplay ? activeExternalDisplayCount == 0 : true)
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

// MARK: - Protocol for Clean Testing (Unit Tests Never Sleep Real Displays)

public protocol DisplayPowerControlling: AnyObject, Sendable {
    func currentState(now: Date) -> DisplayPowerState
    func toggleKeepAwake(now: Date) -> DisplayPowerActionResult
    func evaluateSafetyGuards(power: PowerSnapshot, thermal: ThermalPressureLevel, now: Date)
    func toggleOrSleepExternalDisplay(now: Date) -> DisplayPowerActionResult
    func shutdown()
}

// MARK: - Native IOKit & CoreGraphics Implementation (Zero Subprocess Keep-Awake, Zero Root)

public final class LiveDisplayPowerController: DisplayPowerControlling, @unchecked Sendable {
    private typealias CGSConfigureDisplayEnabledFn = @convention(c) (CGDisplayConfigRef?, CGDirectDisplayID, Bool) -> CGError

    private let lock = NSLock()
    private var keepAwakeEnabled = false
    private var assertionID: IOPMAssertionID = 0
    private var hasAssertion = false
    private var startedAt: Date?
    private var pauseReason: KeepAwakePauseReason?
    private var sessionDisabledExternalIDs: [CGDirectDisplayID] = []
    private var sessionDisabledNames: [String] = []

    public init() {}

    deinit {
        shutdown()
    }

    public func currentState(now: Date = .now) -> DisplayPowerState {
        let topology = inspectDisplayTopology()
        return lock.withLock {
            let onlineSet = Set(topology.allOnlineIDs)
            sessionDisabledExternalIDs.removeAll { id in
                !onlineSet.contains(id) || topology.activeExternalIDs.contains(id)
            }
            if sessionDisabledExternalIDs.isEmpty {
                sessionDisabledNames.removeAll()
            }
            let disabledCount = max(sessionDisabledExternalIDs.count, topology.inactiveExternalIDs.count)
            let names = topology.externalNames.isEmpty ? sessionDisabledNames : topology.externalNames
            return DisplayPowerState(
                keepAwakeEnabled: keepAwakeEnabled,
                keepAwakeAssertionActive: hasAssertion,
                keepAwakeStartedAt: startedAt,
                keepAwakePauseReason: pauseReason,
                hasBuiltinDisplay: topology.hasBuiltinActive,
                activeExternalDisplayCount: topology.activeExternalIDs.count,
                disabledExternalDisplayCount: disabledCount,
                externalDisplayNames: names
            )
        }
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
        let topology = inspectDisplayTopology()

        // Step 1: Restore any session-disabled physical external display(s) first
        let toRestore: [CGDirectDisplayID] = lock.withLock {
            let tracked = sessionDisabledExternalIDs.filter { topology.allOnlineIDs.contains($0) }
            if !tracked.isEmpty { return tracked }
            return topology.inactiveExternalIDs
        }
        let hasAnotherActiveScreen = topology.hasBuiltinActive || !topology.activeExternalIDs.isEmpty
        if hasAnotherActiveScreen && !toRestore.isEmpty {
            if configureDisplaysEnabled(displayIDs: toRestore, enabled: true) {
                lock.withLock {
                    sessionDisabledExternalIDs.removeAll()
                    sessionDisabledNames.removeAll()
                }
                return DisplayPowerActionResult(
                    success: true,
                    mode: "external_enabled",
                    messageZh: "已恢复外接显示器视频输出",
                    messageEn: "External display video output restored"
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
                let nonMain = topology.activeExternalIDs.filter { CGDisplayIsMain($0) == 0 }
                return nonMain.isEmpty ? Array(topology.activeExternalIDs.dropFirst()) : nonMain
            }
            return []
        }()

        if !sessionDisableTargets.isEmpty {
            if configureDisplaysEnabled(displayIDs: sessionDisableTargets, enabled: false) {
                lock.withLock {
                    sessionDisabledExternalIDs = sessionDisableTargets
                    sessionDisabledNames = topology.externalNames
                }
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
        let slept = BoundedCommandRunner.run(
            executable: "/usr/bin/pmset",
            arguments: ["displaysleepnow"],
            timeoutSeconds: 4.0
        ) != nil
        if slept {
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
    }

    // MARK: Private IOKit & CoreGraphics Helpers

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

    private struct DisplayTopology {
        let allOnlineIDs: [CGDirectDisplayID]
        let hasBuiltinActive: Bool
        let activeExternalIDs: [CGDirectDisplayID]
        let inactiveExternalIDs: [CGDirectDisplayID]
        let externalNames: [String]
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

    private func inspectDisplayTopology() -> DisplayTopology {
        var online: [CGDirectDisplayID] = Array(repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(online.count), &online, &count) == .success, count > 0 else {
            return DisplayTopology(allOnlineIDs: [], hasBuiltinActive: false, activeExternalIDs: [], inactiveExternalIDs: [], externalNames: [])
        }
        let ids = Array(online.prefix(Int(count)))
        let hwQuery = queryAppleSiliconPhysicalExternalDisplays()
        let trackedDisabled = lock.withLock { Set(sessionDisabledExternalIDs) }

        var hasBuiltinActive = false
        var activeExternal: [CGDirectDisplayID] = []
        var inactiveExternal: [CGDirectDisplayID] = []
        var names: [String] = []

        for id in ids {
            let isBuiltin = CGDisplayIsBuiltin(id) != 0
            let isActive = CGDisplayIsActive(id) != 0
            if isBuiltin {
                if isActive { hasBuiltinActive = true }
                continue
            }

            let isTrackedDisabled = trackedDisabled.contains(id)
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
        return DisplayTopology(
            allOnlineIDs: ids,
            hasBuiltinActive: hasBuiltinActive,
            activeExternalIDs: activeExternal,
            inactiveExternalIDs: inactiveExternal,
            externalNames: names
        )
    }

    private func configureDisplaysEnabled(displayIDs: [CGDirectDisplayID], enabled: Bool) -> Bool {
        guard !displayIDs.isEmpty else { return false }
        guard let fn = Self.resolveConfigureDisplayEnabled() else { return false }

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
        let commitErr = CGCompleteDisplayConfiguration(config, .forSession)
        return commitErr == .success
    }

    private static let configureDisplayEnabledSymbol: CGSConfigureDisplayEnabledFn? = {
        guard let handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_LAZY),
              let sym = dlsym(handle, "CGSConfigureDisplayEnabled") else {
            return nil
        }
        return unsafeBitCast(sym, to: CGSConfigureDisplayEnabledFn.self)
    }()

    private static func resolveConfigureDisplayEnabled() -> CGSConfigureDisplayEnabledFn? {
        configureDisplayEnabledSymbol
    }
}
