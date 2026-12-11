import CoreWLAN
import Foundation

// MARK: - Wi-Fi Location Auth & SSID Matching

public enum AttendanceWifiAuthStatus: String, Codable, Equatable, Hashable, Sendable {
    case authorized
    case notDetermined
    case denied
    case restricted
    case disabled
    case hostUpgradeRequired

    public init(rawHostValue: String?) {
        switch (rawHostValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines) {
        case "authorized": self = .authorized
        case "notDetermined": self = .notDetermined
        case "denied": self = .denied
        case "restricted": self = .restricted
        case "disabled": self = .disabled
        default: self = .notDetermined
        }
    }
}

public struct AttendanceWifiStatus: Equatable, Hashable, Sendable {
    public let interfaceName: String?
    public let isPowerOn: Bool
    public let currentSSID: String?
    public let savedSSIDs: [String]
    public let locationAuthStatus: AttendanceWifiAuthStatus

    public init(
        interfaceName: String? = nil,
        isPowerOn: Bool = false,
        currentSSID: String? = nil,
        savedSSIDs: [String] = [],
        locationAuthStatus: AttendanceWifiAuthStatus = .notDetermined
    ) {
        self.interfaceName = interfaceName
        self.isPowerOn = isPowerOn
        self.currentSSID = AttendanceWifiSSIDMatcher.normalize(currentSSID)
        self.savedSSIDs = savedSSIDs
        self.locationAuthStatus = locationAuthStatus
    }

    public var hasWifiInterface: Bool {
        interfaceName != nil
    }

    public static let unavailable = AttendanceWifiStatus(
        interfaceName: nil,
        isPowerOn: false,
        currentSSID: nil,
        savedSSIDs: [],
        locationAuthStatus: .notDetermined
    )
}

public enum AttendanceWifiMatchStatus: Equatable, Hashable, Sendable {
    case unrestricted
    case matched(ssid: String)
    case notMatched(currentSSID: String?)
    case unavailable(authStatus: AttendanceWifiAuthStatus)

    public var isMatched: Bool {
        if case .matched = self { return true }
        return false
    }

    public var isUnavailable: Bool {
        if case .unavailable = self { return true }
        return false
    }
}

public struct AttendanceWifiScopeState: Equatable, Sendable {
    public let companySSIDs: [String]
    public let hardware: AttendanceWifiStatus
    public let matchStatus: AttendanceWifiMatchStatus

    public init(
        companySSIDs: [String],
        hardware: AttendanceWifiStatus
    ) {
        let cleanList = companySSIDs.compactMap { AttendanceWifiSSIDMatcher.normalize($0) }
        self.companySSIDs = cleanList
        self.hardware = hardware
        self.matchStatus = AttendanceWifiSSIDMatcher.evaluate(companySSIDs: cleanList, status: hardware)
    }

    public var isRestricted: Bool {
        !companySSIDs.isEmpty
    }

    public static let unrestricted = AttendanceWifiScopeState(
        companySSIDs: [],
        hardware: .unavailable
    )
}

public enum AttendanceWifiSSIDMatcher {
    public static func normalize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.lowercased() != "<redacted>" else { return nil }
        return String(trimmed.prefix(64))
    }

    /// Parses multiline or comma/semicolon-separated SSID names while preserving internal spaces.
    public static func parseList(_ raw: String) -> [String] {
        let normalized = raw
            .replacingOccurrences(of: "，", with: "\n")
            .replacingOccurrences(of: "；", with: "\n")
            .replacingOccurrences(of: ";", with: "\n")
            .replacingOccurrences(of: ",", with: "\n")

        var result: [String] = []
        var seenLower: Set<String> = []
        for segment in normalized.split(whereSeparator: \.isNewline) {
            guard let clean = normalize(String(segment)) else { continue }
            if seenLower.insert(clean.lowercased()).inserted {
                result.append(clean)
            }
        }
        return result
    }

    public static func contains(ssid: String, in list: [String]) -> Bool {
        guard let clean = normalize(ssid) else { return false }
        let target = clean.lowercased()
        return list.contains { normalize($0)?.lowercased() == target }
    }

    public static func evaluate(
        companySSIDs: [String],
        status: AttendanceWifiStatus
    ) -> AttendanceWifiMatchStatus {
        let cleanList = companySSIDs.compactMap { normalize($0) }
        guard !cleanList.isEmpty else {
            return .unrestricted
        }
        guard status.isPowerOn else {
            return .notMatched(currentSSID: nil)
        }
        if let current = normalize(status.currentSSID) {
            if contains(ssid: current, in: cleanList) {
                return .matched(ssid: current)
            }
            return .notMatched(currentSSID: current)
        }
        if status.locationAuthStatus != .authorized {
            return .unavailable(authStatus: status.locationAuthStatus)
        }
        return .notMatched(currentSSID: nil)
    }
}

// MARK: - Read-Only CoreWLAN Probe

public protocol WifiStateProbing: Sendable {
    func currentStatus() -> AttendanceWifiStatus
    func currentStatus(includeSavedSSIDs: Bool) -> AttendanceWifiStatus
    func startMonitoring(onChange: @escaping @Sendable () -> Void)
    func stopMonitoring()
}

public extension WifiStateProbing {
    func currentStatus(includeSavedSSIDs: Bool) -> AttendanceWifiStatus {
        currentStatus()
    }
}

/// Strictly read-only macOS CoreWLAN probe (never toggles Wi-Fi power).
/// When running under a Host advertising `host.wifi`, `AttendanceServer` overlays the
/// CoreLocation-authorized SSID returned by `host.wifi.status` / `host.wifi.requestAuthorization`.
public final class CoreWLANWifiProbe: WifiStateProbing, @unchecked Sendable {
    private static let eventDebounceSeconds: TimeInterval = 0.5
    private static let eventSettleFollowUpSeconds: TimeInterval = 2.5

    private let lock = NSLock()
    private let callbackQueue = DispatchQueue(label: "com.aibro.plugin.attendance.wlan-events", qos: .utility)
    private var delegateProxy: AttendanceWifiEventProxy?
    private var cachedInterfaceName: String?
    private var cachedSavedSSIDs: [String] = []
    private var pendingDebounceWork: DispatchWorkItem?
    private var pendingSettleWork: DispatchWorkItem?

    public init() {}

    public func currentStatus() -> AttendanceWifiStatus {
        currentStatus(includeSavedSSIDs: true)
    }

    public func currentStatus(includeSavedSSIDs: Bool) -> AttendanceWifiStatus {
        guard let iface = resolvePrimaryInterface() else {
            return .unavailable
        }
        let name = iface.interfaceName
        let isPowerOn = iface.powerOn()
        let directSSID = isPowerOn ? AttendanceWifiSSIDMatcher.normalize(iface.ssid()) : nil
        let saved: [String]
        if includeSavedSSIDs {
            let fresh = extractSavedSSIDs(from: iface)
            lock.withLock {
                cachedInterfaceName = name
                cachedSavedSSIDs = fresh
            }
            saved = fresh
        } else {
            saved = lock.withLock {
                cachedInterfaceName = name
                return cachedSavedSSIDs
            }
        }
        return AttendanceWifiStatus(
            interfaceName: name,
            isPowerOn: isPowerOn,
            currentSSID: directSSID,
            savedSSIDs: saved,
            locationAuthStatus: directSSID != nil ? .authorized : .notDetermined
        )
    }

    public func startMonitoring(onChange: @escaping @Sendable () -> Void) {
        let notify: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.scheduleDebouncedNotification(onChange: onChange)
        }
        let proxy = AttendanceWifiEventProxy(onChange: notify)
        let client = CWWiFiClient.shared()
        lock.withLock {
            delegateProxy = proxy
        }
        client.delegate = proxy
        try? client.startMonitoringEvent(with: .powerDidChange)
        try? client.startMonitoringEvent(with: .linkDidChange)
        try? client.startMonitoringEvent(with: .ssidDidChange)
    }

    public func stopMonitoring() {
        let client = CWWiFiClient.shared()
        try? client.stopMonitoringAllEvents()
        client.delegate = nil
        let (debounce, settle) = lock.withLock { () -> (DispatchWorkItem?, DispatchWorkItem?) in
            delegateProxy = nil
            let d = pendingDebounceWork
            let s = pendingSettleWork
            pendingDebounceWork = nil
            pendingSettleWork = nil
            return (d, s)
        }
        debounce?.cancel()
        settle?.cancel()
    }

    /// Coalesces rapid bursts of `powerDidChange` / `linkDidChange` / `ssidDidChange` callbacks
    /// on wake or AP roaming into a single debounced update plus one settle follow-up.
    private func scheduleDebouncedNotification(onChange: @escaping @Sendable () -> Void) {
        let debounceItem = DispatchWorkItem {
            onChange()
        }
        let settleItem = DispatchWorkItem {
            onChange()
        }
        let (oldDebounce, oldSettle) = lock.withLock { () -> (DispatchWorkItem?, DispatchWorkItem?) in
            let prevD = pendingDebounceWork
            let prevS = pendingSettleWork
            pendingDebounceWork = debounceItem
            pendingSettleWork = settleItem
            return (prevD, prevS)
        }
        oldDebounce?.cancel()
        oldSettle?.cancel()
        callbackQueue.asyncAfter(deadline: .now() + Self.eventDebounceSeconds, execute: debounceItem)
        callbackQueue.asyncAfter(deadline: .now() + Self.eventSettleFollowUpSeconds, execute: settleItem)
    }

    private func resolvePrimaryInterface() -> CWInterface? {
        let client = CWWiFiClient.shared()
        if let primary = client.interface() {
            return primary
        }
        if let cached = lock.withLock({ cachedInterfaceName }),
           let matched = client.interface(withName: cached) {
            return matched
        }
        if let names = client.interfaceNames(), let first = names.first {
            return client.interface(withName: first)
        }
        return nil
    }

    private func extractSavedSSIDs(from interface: CWInterface) -> [String] {
        guard let profiles = interface.configuration()?.networkProfiles.array as? [CWNetworkProfile] else {
            return []
        }
        var result: [String] = []
        var seen: Set<String> = []
        for profile in profiles {
            guard let ssid = AttendanceWifiSSIDMatcher.normalize(profile.ssid) else { continue }
            if seen.insert(ssid.lowercased()).inserted {
                result.append(ssid)
            }
            if result.count >= 25 { break }
        }
        return result
    }
}

private final class AttendanceWifiEventProxy: NSObject, CWEventDelegate, @unchecked Sendable {
    private let onChange: @Sendable () -> Void

    init(onChange: @escaping @Sendable () -> Void) {
        self.onChange = onChange
    }

    func powerStateDidChangeForWiFiInterface(withName interfaceName: String) {
        onChange()
    }

    func linkDidChangeForWiFiInterface(withName interfaceName: String) {
        onChange()
    }

    func ssidDidChangeForWiFiInterface(withName interfaceName: String) {
        onChange()
    }

    func clientConnectionInterrupted() {
        onChange()
    }
}
