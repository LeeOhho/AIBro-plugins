import CoreGraphics
import Darwin
import Foundation
import IOKit.pwr_mgt

// MARK: - Keep Screen Awake & External Display Power Control Models

public enum KeepAwakePauseReason: String, Sendable, Equatable {
    case lowBattery
    case criticalThermal

    public func localizedLabel(_ locale: MonitorLocale) -> String {
        switch self {
        case .lowBattery:
            return locale.text("低电量暂停", "Paused (Low Battery)")
        case .criticalThermal:
            return locale.text("过热暂停", "Paused (Thermal)")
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

    public static let initial = DisplayPowerState(
        keepAwakeEnabled: false,
        keepAwakeAssertionActive: false,
        keepAwakeStartedAt: nil,
        keepAwakePauseReason: nil,
        hasBuiltinDisplay: false,
        activeExternalDisplayCount: 0,
        disabledExternalDisplayCount: 0
    )

    public init(
        keepAwakeEnabled: Bool = false,
        keepAwakeAssertionActive: Bool = false,
        keepAwakeStartedAt: Date? = nil,
        keepAwakePauseReason: KeepAwakePauseReason? = nil,
        hasBuiltinDisplay: Bool = false,
        activeExternalDisplayCount: Int = 0,
        disabledExternalDisplayCount: Int = 0
    ) {
        self.keepAwakeEnabled = keepAwakeEnabled
        self.keepAwakeAssertionActive = keepAwakeAssertionActive
        self.keepAwakeStartedAt = keepAwakeStartedAt
        self.keepAwakePauseReason = keepAwakePauseReason
        self.hasBuiltinDisplay = hasBuiltinDisplay
        self.activeExternalDisplayCount = activeExternalDisplayCount
        self.disabledExternalDisplayCount = disabledExternalDisplayCount
    }

    public var hasAnyExternalDisplay: Bool {
        activeExternalDisplayCount > 0 || disabledExternalDisplayCount > 0
    }

    /// True on multi-display Macs (e.g. MacBook + external monitor) where external display video can be
    /// toggled off/on for the current login session while keeping USB-C charging & dock peripherals alive.
    public var supportsSessionExternalToggle: Bool {
        hasBuiltinDisplay && hasAnyExternalDisplay
    }

    public var externalDisplaySessionDisabled: Bool {
        disabledExternalDisplayCount > 0 && activeExternalDisplayCount == 0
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
            return locale.isEnglish ? "\(hours)h \(mins)m" : "\(hours)小时\(mins)分"
        }
        return locale.isEnglish ? "\(mins)m" : "\(mins)m"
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

    public init() {}

    deinit {
        shutdown()
    }

    public func currentState(now: Date = .now) -> DisplayPowerState {
        let topology = inspectDisplayTopology()
        return lock.withLock {
            // Reconcile tracked session-disabled IDs against currently online displays
            let onlineSet = Set(topology.allOnlineIDs)
            sessionDisabledExternalIDs.removeAll { id in
                !onlineSet.contains(id) || topology.activeExternalIDs.contains(id)
            }
            let disabledCount = max(sessionDisabledExternalIDs.count, topology.inactiveExternalIDs.count)
            return DisplayPowerState(
                keepAwakeEnabled: keepAwakeEnabled,
                keepAwakeAssertionActive: hasAssertion,
                keepAwakeStartedAt: startedAt,
                keepAwakePauseReason: pauseReason,
                hasBuiltinDisplay: topology.hasBuiltinActive,
                activeExternalDisplayCount: topology.activeExternalIDs.count,
                disabledExternalDisplayCount: disabledCount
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
                if hasAssertion {
                    releaseAssertionLocked()
                }
                pauseReason = .lowBattery
                return
            }

            if criticalThermal {
                if hasAssertion {
                    releaseAssertionLocked()
                }
                pauseReason = .criticalThermal
                return
            }

            // Resume automatically once safe
            if let existingReason = pauseReason {
                let canResume: Bool = switch existingReason {
                case .lowBattery:
                    power.isPluggedIn || (power.batteryPercent ?? 100) > 25
                case .criticalThermal:
                    thermal == .nominal || thermal == .fair
                }
                if canResume {
                    if acquireAssertionLocked() {
                        pauseReason = nil
                        if startedAt == nil { startedAt = now }
                    }
                }
            }
        }
    }

    public func toggleOrSleepExternalDisplay(now: Date = .now) -> DisplayPowerActionResult {
        let topology = inspectDisplayTopology()

        // Step 1: If external display(s) were disabled for this session on a multi-display Mac, restore them!
        let toRestore: [CGDirectDisplayID] = lock.withLock {
            let tracked = sessionDisabledExternalIDs.filter { topology.allOnlineIDs.contains($0) }
            if !tracked.isEmpty { return tracked }
            return topology.inactiveExternalIDs
        }
        if topology.hasBuiltinActive && !toRestore.isEmpty && topology.activeExternalIDs.isEmpty {
            if configureDisplaysEnabled(displayIDs: toRestore, enabled: true) {
                lock.withLock { sessionDisabledExternalIDs.removeAll() }
                return DisplayPowerActionResult(
                    success: true,
                    mode: "external_enabled",
                    messageZh: "已恢复外接显示器视频输出",
                    messageEn: "External display video output restored"
                )
            }
        }

        // Step 2: No external display attached
        if topology.activeExternalIDs.isEmpty && topology.inactiveExternalIDs.isEmpty {
            return DisplayPowerActionResult(
                success: false,
                mode: "no_external",
                messageZh: "未检测到已连接的外接显示器",
                messageEn: "No external display detected"
            )
        }

        // Step 3: MacBook with active built-in display + external display(s)
        // Session-level disconnect turns off external video while preserving USB-C PD charging & dock peripherals.
        if topology.hasBuiltinActive && !topology.activeExternalIDs.isEmpty {
            if configureDisplaysEnabled(displayIDs: topology.activeExternalIDs, enabled: false) {
                lock.withLock {
                    sessionDisabledExternalIDs = topology.activeExternalIDs
                }
                return DisplayPowerActionResult(
                    success: true,
                    mode: "external_disabled",
                    messageZh: "已关闭外接显示器视频输出（USB-C 供电与扩展坞保持连接）",
                    messageEn: "External display disabled (USB-C charging & dock stay connected)"
                )
            }
            // Fall through safely to `pmset displaysleepnow` if session-level API declines on this hardware
        }

        // Step 4: Desktop Mac with external display(s) only (e.g. Mac mini / Mac Studio) — or fallback.
        // Never disable the sole display permanently; immediately sleep the display cleanly (wakes on mouse/key).
        let slept = BoundedCommandRunner.run(
            executable: "/usr/bin/pmset",
            arguments: ["displaysleepnow"],
            timeoutSeconds: 4.0
        ) != nil
        if slept {
            return DisplayPowerActionResult(
                success: true,
                mode: "display_sleep",
                messageZh: "已关闭外接显示器，移动鼠标或按任意键即可唤醒",
                messageEn: "External display turned off; move mouse or press any key to wake"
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
    }

    private func inspectDisplayTopology() -> DisplayTopology {
        var online: [CGDirectDisplayID] = Array(repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(online.count), &online, &count) == .success, count > 0 else {
            return DisplayTopology(allOnlineIDs: [], hasBuiltinActive: false, activeExternalIDs: [], inactiveExternalIDs: [])
        }
        let ids = Array(online.prefix(Int(count)))
        var hasBuiltinActive = false
        var activeExternal: [CGDirectDisplayID] = []
        var inactiveExternal: [CGDirectDisplayID] = []

        for id in ids {
            let isBuiltin = CGDisplayIsBuiltin(id) != 0
            let isActive = CGDisplayIsActive(id) != 0
            if isBuiltin {
                if isActive { hasBuiltinActive = true }
            } else {
                if isActive {
                    activeExternal.append(id)
                } else {
                    inactiveExternal.append(id)
                }
            }
        }
        return DisplayTopology(
            allOnlineIDs: ids,
            hasBuiltinActive: hasBuiltinActive,
            activeExternalIDs: activeExternal,
            inactiveExternalIDs: inactiveExternal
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
