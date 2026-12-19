import CoreWLAN
import Darwin
import Foundation

// MARK: - Wi-Fi Location Auth, Control Errors & SSID Matching

public enum AttendanceWifiAuthStatus: String, Codable, Equatable, Hashable, Sendable {
    case authorized
    case notDetermined
    case denied
    case restricted
    case disabled
    case hostUpgradeRequired
    /// User explicitly turned off `system.wifiSSID` reuse for this plugin in AI Bro Settings -> Permissions (`-32006`).
    case permissionRevokedByHost

    public init(rawHostValue: String?) {
        switch (rawHostValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines) {
        case "authorized": self = .authorized
        case "notDetermined": self = .notDetermined
        case "denied": self = .denied
        case "restricted": self = .restricted
        case "disabled": self = .disabled
        case "revoked", "permissionRevoked": self = .permissionRevokedByHost
        default: self = .notDetermined
        }
    }
}

public enum WifiControlError: Error, Equatable, Hashable, Sendable {
    case noInterface
    case authorizationRequired(String)
    case privilegedHelperNotInstalled
    case privilegedHelperRequiresApproval
    case privilegedHelperPermissionRevoked
    case commandFailed(String)

    public var isPermissionError: Bool {
        switch self {
        case .authorizationRequired,
             .privilegedHelperNotInstalled,
             .privilegedHelperRequiresApproval,
             .privilegedHelperPermissionRevoked:
            return true
        case .noInterface, .commandFailed:
            return false
        }
    }

    public var isPrivilegedHelperError: Bool {
        switch self {
        case .privilegedHelperNotInstalled,
             .privilegedHelperRequiresApproval,
             .privilegedHelperPermissionRevoked:
            return true
        case .noInterface, .authorizationRequired, .commandFailed:
            return false
        }
    }

    public func localizedTitle(locale: AttendanceLocale) -> String {
        switch self {
        case .noInterface:
            return locale.t("未检测到本机 Wi-Fi 网卡", "No Wi-Fi Interface Detected")
        case .authorizationRequired:
            return locale.t("系统已锁定 Wi-Fi 开关权限", "Administrator Authorization Required")
        case .privilegedHelperNotInstalled:
            return locale.t("Wi-Fi 开关受限", "Wi-Fi control restricted")
        case .privilegedHelperRequiresApproval:
            return locale.t("需要批准 AI Bro 后台项", "Allow AI Bro in the background")
        case .privilegedHelperPermissionRevoked:
            return locale.t("未允许切换 Wi-Fi", "Wi-Fi control disabled")
        case .commandFailed:
            return locale.t("Wi-Fi 切换失败", "Wi-Fi Switch Failed")
        }
    }

    public func localizedMessage(locale: AttendanceLocale) -> String {
        switch self {
        case .noInterface:
            return locale.t(
                "当前 Mac 未发现可用 Wi-Fi 硬件接口，自动断网功能无法执行。",
                "No Wi-Fi hardware interface was found on this Mac."
            )
        case .authorizationRequired:
            return locale.t(
                "系统要求管理员授权，请手动切换 Wi-Fi。",
                "Administrator approval is required. Switch Wi-Fi manually."
            )
        case .privilegedHelperNotInstalled:
            return locale.t(
                "系统已锁定 Wi-Fi 开关，请手动切换。",
                "Wi-Fi controls are locked. Switch Wi-Fi manually."
            )
        case .privilegedHelperRequiresApproval:
            return locale.t(
                "请在系统设置的「通用 → 登录项与扩展」中允许 AI Bro 在后台运行。",
                "Allow AI Bro to run in the background in System Settings → General → Login Items & Extensions."
            )
        case .privilegedHelperPermissionRevoked:
            return locale.t(
                "请手动切换 Wi-Fi。",
                "Switch Wi-Fi manually."
            )
        case let .commandFailed(detail):
            return locale.t("系统返回错误：\(detail)", "System returned an error: \(detail)")
        }
    }
}

public struct AttendanceWifiStatus: Equatable, Hashable, Sendable {
    public let interfaceName: String?
    public let isPowerOn: Bool
    public let currentSSID: String?
    public let savedSSIDs: [String]
    public let locationAuthStatus: AttendanceWifiAuthStatus
    public let hasActiveEthernet: Bool
    public let lastError: WifiControlError?

    public init(
        interfaceName: String? = nil,
        isPowerOn: Bool = false,
        currentSSID: String? = nil,
        savedSSIDs: [String] = [],
        locationAuthStatus: AttendanceWifiAuthStatus = .notDetermined,
        hasActiveEthernet: Bool = false,
        lastError: WifiControlError? = nil
    ) {
        self.interfaceName = interfaceName
        self.isPowerOn = isPowerOn
        self.currentSSID = AttendanceWifiSSIDMatcher.normalize(currentSSID)
        self.savedSSIDs = savedSSIDs
        self.locationAuthStatus = locationAuthStatus
        self.hasActiveEthernet = hasActiveEthernet
        self.lastError = lastError
    }

    public var hasWifiInterface: Bool {
        interfaceName != nil
    }

    public static let unavailable = AttendanceWifiStatus(
        interfaceName: nil,
        isPowerOn: false,
        currentSSID: nil,
        savedSSIDs: [],
        locationAuthStatus: .notDetermined,
        hasActiveEthernet: false,
        lastError: nil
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

    public var isAllowedForScheduledOff: Bool {
        switch self {
        case .unrestricted, .matched: true
        case .notMatched, .unavailable: false
        }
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

        return distinctNames(normalized.components(separatedBy:.newlines))
    }

    // Stored SSIDs are individual names. Punctuation inside a name is significant.
    static func distinctNames(_ names: [String]) -> [String] {
        var result: [String] = []
        var seenLower: Set<String> = []
        for segment in names {
            guard let clean = normalize(segment) else { continue }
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

// MARK: - Unified CoreWLAN Probe & Power Controller

public protocol WifiStateProbing: Sendable {
    func currentStatus() -> AttendanceWifiStatus
    func currentStatus(includeSavedSSIDs: Bool) -> AttendanceWifiStatus
    func setPower(_ enabled: Bool) -> Result<AttendanceWifiStatus, WifiControlError>
    func clearLastError()
    func startMonitoring(onChange: @escaping @Sendable () -> Void)
    func stopMonitoring()
}

public extension WifiStateProbing {
    func currentStatus(includeSavedSSIDs: Bool) -> AttendanceWifiStatus {
        currentStatus()
    }

    func clearLastError() {}

    func setPower(_ enabled: Bool) -> Result<AttendanceWifiStatus, WifiControlError> {
        let current = currentStatus()
        guard current.hasWifiInterface else {
            return .failure(.noInterface)
        }
        // A read-only probe cannot prove a switch occurred.
        return .failure(.commandFailed("Wi-Fi"))
    }
}

/// Unified macOS CoreWLAN probe & power controller with `/usr/sbin/networksetup` fallback,
/// debounced `CWEventDelegate` power/link/SSID monitoring, lazy `savedSSIDs` fetching,
/// and active wired Ethernet detection.
/// When running under a Host advertising `host.wifi`, `AttendanceServer` overlays the
/// CoreLocation-authorized SSID returned by `host.wifi.status` / `host.wifi.requestAuthorization`.
public final class CoreWLANWifiProbe: WifiStateProbing, @unchecked Sendable {
    private static let eventDebounceSeconds: TimeInterval = 0.5
    private static let eventSettleFollowUpSeconds: TimeInterval = 2.5
    private static let savedSSIDsCacheTTLSeconds: TimeInterval = 300.0
    private static let ethernetCacheTTLSeconds: TimeInterval = 60.0

    private let lock = NSLock()
    private let callbackQueue = DispatchQueue(label: "com.aibro.plugin.attendance.wlan-events", qos: .utility)
    private var delegateProxy: AttendanceWifiEventProxy?
    private var cachedInterfaceName: String?
    private var cachedSavedSSIDs: [String] = []
    private var lastSavedSSIDsFetchAt: Date = .distantPast
    private var cachedActiveEthernet = false
    private var lastEthernetCheckAt: Date = .distantPast
    private var lastError: WifiControlError?
    private var pendingDebounceWork: DispatchWorkItem?
    private var pendingSettleWork: DispatchWorkItem?

    public init() {}

    public func currentStatus() -> AttendanceWifiStatus {
        currentStatus(includeSavedSSIDs: true)
    }

    public func currentStatus(includeSavedSSIDs: Bool) -> AttendanceWifiStatus {
        let now = Date()
        let (err, shouldRefreshSaved, cachedSaved, shouldRefreshEth, cachedEth) = lock.withLock {
            () -> (WifiControlError?, Bool, [String], Bool, Bool) in
            let savedStale = includeSavedSSIDs && (cachedSavedSSIDs.isEmpty || now.timeIntervalSince(lastSavedSSIDsFetchAt) >= Self.savedSSIDsCacheTTLSeconds)
            let ethStale = includeSavedSSIDs || now.timeIntervalSince(lastEthernetCheckAt) >= Self.ethernetCacheTTLSeconds
            return (lastError, savedStale, cachedSavedSSIDs, ethStale, cachedActiveEthernet)
        }

        if let iface = resolvePrimaryInterface() {
            let name = iface.interfaceName
            let isPowerOn = iface.powerOn()
            let directSSID = isPowerOn ? AttendanceWifiSSIDMatcher.normalize(iface.ssid()) : nil
            let saved: [String]
            if shouldRefreshSaved {
                let fresh = extractSavedSSIDs(from: iface)
                lock.withLock {
                    cachedInterfaceName = name
                    cachedSavedSSIDs = fresh
                    lastSavedSSIDsFetchAt = now
                }
                saved = fresh
            } else {
                lock.withLock { cachedInterfaceName = name }
                saved = cachedSaved
            }
            let hasEth: Bool
            if shouldRefreshEth {
                let freshEth = detectActiveEthernet(excluding: name)
                lock.withLock {
                    cachedActiveEthernet = freshEth
                    lastEthernetCheckAt = now
                }
                hasEth = freshEth
            } else {
                hasEth = cachedEth
            }
            return AttendanceWifiStatus(
                interfaceName: name,
                isPowerOn: isPowerOn,
                currentSSID: directSSID,
                savedSSIDs: saved,
                locationAuthStatus: directSSID != nil ? .authorized : .notDetermined,
                hasActiveEthernet: hasEth,
                lastError: err
            )
        }

        if let fallbackName = discoverInterfaceNameViaNetworksetup(),
           let powerOn = readPowerViaNetworksetup(interfaceName: fallbackName) {
            let saved: [String]
            if shouldRefreshSaved {
                let fresh = listPreferredNetworksViaNetworksetup(interfaceName: fallbackName)
                lock.withLock {
                    cachedInterfaceName = fallbackName
                    cachedSavedSSIDs = fresh
                    lastSavedSSIDsFetchAt = now
                }
                saved = fresh
            } else {
                lock.withLock { cachedInterfaceName = fallbackName }
                saved = cachedSaved
            }
            let hasEth: Bool
            if shouldRefreshEth {
                let freshEth = detectActiveEthernet(excluding: fallbackName)
                lock.withLock {
                    cachedActiveEthernet = freshEth
                    lastEthernetCheckAt = now
                }
                hasEth = freshEth
            } else {
                hasEth = cachedEth
            }
            return AttendanceWifiStatus(
                interfaceName: fallbackName,
                isPowerOn: powerOn,
                currentSSID: nil,
                savedSSIDs: saved,
                locationAuthStatus: .notDetermined,
                hasActiveEthernet: hasEth,
                lastError: err
            )
        }

        let hasEth = shouldRefreshEth ? detectActiveEthernet(excluding: nil) : cachedEth
        if shouldRefreshEth {
            lock.withLock {
                cachedActiveEthernet = hasEth
                lastEthernetCheckAt = now
            }
        }
        return AttendanceWifiStatus(
            interfaceName: nil,
            isPowerOn: false,
            currentSSID: nil,
            savedSSIDs: [],
            locationAuthStatus: .notDetermined,
            hasActiveEthernet: hasEth,
            lastError: err ?? .noInterface
        )
    }

    public func clearLastError() {
        lock.withLock { lastError = nil }
    }

    public func setPower(_ enabled: Bool) -> Result<AttendanceWifiStatus, WifiControlError> {
        if let iface = resolvePrimaryInterface() {
            let name = iface.interfaceName
            lock.withLock { cachedInterfaceName = name }
            do {
                try iface.setPower(enabled)
                lock.withLock { lastError = nil }
                let isPowerOn = iface.powerOn()
                guard isPowerOn == enabled else { return .failure(.commandFailed("Wi-Fi")) }
                let directSSID = isPowerOn ? AttendanceWifiSSIDMatcher.normalize(iface.ssid()) : nil
                let saved = lock.withLock { cachedSavedSSIDs }
                return .success(
                    AttendanceWifiStatus(
                        interfaceName: name,
                        isPowerOn: isPowerOn,
                        currentSSID: directSSID,
                        savedSSIDs: saved,
                        locationAuthStatus: directSSID != nil ? .authorized : .notDetermined,
                        hasActiveEthernet: detectActiveEthernet(excluding: name),
                        lastError: nil
                    )
                )
            } catch {
                let nsError = error as NSError
                if Self.isAuthorizationError(nsError) {
                    let mapped = WifiControlError.authorizationRequired(nsError.localizedDescription)
                    lock.withLock { lastError = mapped }
                    return .failure(mapped)
                }
                if let bsdName = name {
                    return setPowerViaNetworksetup(interfaceName: bsdName, enabled: enabled)
                }
                let mapped = WifiControlError.commandFailed(nsError.localizedDescription)
                lock.withLock { lastError = mapped }
                return .failure(mapped)
            }
        }

        guard let fallbackName = discoverInterfaceNameViaNetworksetup() else {
            lock.withLock { lastError = .noInterface }
            return .failure(.noInterface)
        }
        return setPowerViaNetworksetup(interfaceName: fallbackName, enabled: enabled)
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

    // MARK: - Private CoreWLAN & networksetup Helpers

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

    private func discoverInterfaceNameViaNetworksetup() -> String? {
        let result = runNetworksetup(["-listallhardwareports"])
        guard result.exitCode == 0 else { return nil }
        var sawWifiPort = false
        for rawLine in result.stdout.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("Hardware Port:") {
                let lower = line.lowercased()
                sawWifiPort = lower.contains("wi-fi") || lower.contains("wifi") || lower.contains("airport")
            } else if sawWifiPort && line.hasPrefix("Device:") {
                let dev = line.dropFirst("Device:".count).trimmingCharacters(in: .whitespacesAndNewlines)
                if !dev.isEmpty { return dev }
                sawWifiPort = false
            }
        }
        return nil
    }

    private func listPreferredNetworksViaNetworksetup(interfaceName: String) -> [String] {
        let result = runNetworksetup(["-listpreferredwirelessnetworks", interfaceName])
        guard result.exitCode == 0 else { return [] }
        var out: [String] = []
        var seen: Set<String> = []
        for rawLine in result.stdout.split(whereSeparator: \.isNewline).dropFirst() {
            guard let clean = AttendanceWifiSSIDMatcher.normalize(String(rawLine)) else { continue }
            if seen.insert(clean.lowercased()).inserted {
                out.append(clean)
            }
            if out.count >= 25 { break }
        }
        return out
    }

    private func readPowerViaNetworksetup(interfaceName: String) -> Bool? {
        let result = runNetworksetup(["-getairportpower", interfaceName])
        guard result.exitCode == 0 else { return nil }
        let lower = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasSuffix(": on") { return true }
        if lower.hasSuffix(": off") { return false }
        return nil
    }

    private func setPowerViaNetworksetup(interfaceName: String, enabled: Bool) -> Result<AttendanceWifiStatus, WifiControlError> {
        let result = runNetworksetup(["-setairportpower", interfaceName, enabled ? "on" : "off"])
        if result.exitCode == 0 {
            lock.withLock { lastError = nil }
            guard let actualOn = readPowerViaNetworksetup(interfaceName: interfaceName), actualOn == enabled else {
                return .failure(.commandFailed("Wi-Fi"))
            }
            let saved = lock.withLock { cachedSavedSSIDs }
            return .success(
                AttendanceWifiStatus(
                    interfaceName: interfaceName,
                    isPowerOn: actualOn,
                    currentSSID: nil,
                    savedSSIDs: saved,
                    locationAuthStatus: .notDetermined,
                    hasActiveEthernet: detectActiveEthernet(excluding: interfaceName),
                    lastError: nil
                )
            )
        }

        let detail = [result.stderr, result.stdout]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? "exit \(result.exitCode)"
        let lower = detail.lowercased()
        let mapped: WifiControlError
        if lower.contains("admin") || lower.contains("authoriz") || lower.contains("privilege") || lower.contains("permission") {
            mapped = .authorizationRequired(detail)
        } else {
            mapped = .commandFailed(detail)
        }
        lock.withLock { lastError = mapped }
        return .failure(mapped)
    }

    private func runNetworksetup(_ arguments: [String]) -> (exitCode: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/networksetup")
        process.arguments = arguments

        return Self.readCommand(process)
    }

    // Drain both descriptors as the command runs. A long preferred-network list can
    // fill a pipe before networksetup exits. Never parse partial output as a power state.
    static func readCommand(_ process: Process, timeout: DispatchTimeInterval = .seconds(3))
        -> (exitCode: Int32, stdout: String, stderr: String) {
        let output = Pipe(), error = Pipe(), done = DispatchSemaphore(value: 0)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = error
        process.terminationHandler = { _ in done.signal() }
        let deadline = DispatchTime.now() + timeout
        let failure: (Int32, String, String) = (-1, "", "networksetup")
        do { try process.run() } catch { return failure }
        defer {
            if process.isRunning {
                process.terminate()
                if done.wait(timeout: .now() + .milliseconds(200)) == .timedOut, process.isRunning {
                    kill(process.processIdentifier, SIGKILL)
                }
            }
        }
        var fds = [output, error].map { pollfd(fd: $0.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0) }
        var chunks = [Data(), Data()], bytes = [UInt8](repeating: 0, count: 8192)
        while fds.contains(where: { $0.fd >= 0 }) {
            let now = DispatchTime.now()
            guard now < deadline else { return failure }
            let ms = Int32(clamping: (deadline.uptimeNanoseconds - now.uptimeNanoseconds) / 1_000_000 + 1)
            let ready = poll(&fds, 2, ms)
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return failure }
            for index in fds.indices where fds[index].revents != 0 {
                let n = Darwin.read(fds[index].fd, &bytes, bytes.count)
                if n < 0 && errno == EINTR { continue }
                guard n >= 0, chunks[index].count + n <= 256 * 1024 else { return failure }
                if n == 0 { fds[index].fd = -1 } else { chunks[index].append(contentsOf: bytes[..<n]) }
            }
        }
        guard done.wait(timeout: deadline) == .success, process.terminationReason == .exit else { return failure }
        return (process.terminationStatus, String(data: chunks[0], encoding: .utf8) ?? "",
                String(data: chunks[1], encoding: .utf8) ?? "")
    }

    private func detectActiveEthernet(excluding wifiName: String?) -> Bool {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return false }
        defer { freeifaddrs(ifaddrPtr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0,
                  (flags & IFF_RUNNING) != 0,
                  (flags & IFF_LOOPBACK) == 0,
                  let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            let name = String(cString: current.pointee.ifa_name)
            guard name.hasPrefix("en"), name != wifiName else { continue }

            let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            let ip = UInt32(bigEndian: sin.sin_addr.s_addr)
            let isLinkLocal = (ip & 0xFFFF_0000) == 0xA9FE_0000
            if ip != 0 && !isLinkLocal {
                return true
            }
        }
        return false
    }

    private static func isAuthorizationError(_ error: NSError) -> Bool {
        if [-3930, -3908, -60005, -60006, 1, 13].contains(error.code) {
            return true
        }
        let lower = error.localizedDescription.lowercased()
        return lower.contains("authoriz")
            || lower.contains("permission")
            || lower.contains("not permitted")
            || lower.contains("administrator")
            || lower.contains("privilege")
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
