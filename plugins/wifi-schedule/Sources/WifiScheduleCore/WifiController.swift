import CoreWLAN
import Darwin
import Foundation

public protocol WifiControlling: Sendable {
    func currentStatus() -> WifiHardwareStatus
    func setPower(_ enabled: Bool) -> Result<WifiHardwareStatus, WifiControlError>
    func startMonitoring(onPowerChange: @escaping @Sendable (WifiHardwareStatus) -> Void)
    func stopMonitoring()
}

/// Real macOS Wi-Fi controller built on CoreWLAN (`CWInterface.setPower(_:)`) with
/// `/usr/sbin/networksetup` fallback and real-time `CWEventDelegate` power/link/SSID monitoring.
/// When running under a Host advertising `host.wifi`, `WifiScheduleServer` overlays the
/// CoreLocation-authorized SSID read inside the signed `AI Pro.app` bundle.
public final class CoreWLANWifiController: WifiControlling, @unchecked Sendable {
    private let lock = NSLock()
    private let callbackQueue = DispatchQueue(label: "com.aibro.plugin.wifi-schedule.wlan-events", qos: .utility)
    private var delegateProxy: WifiEventDelegateProxy?
    private var cachedInterfaceName: String?
    private var lastError: WifiControlError?

    public init() {}

    public func currentStatus() -> WifiHardwareStatus {
        let err = lock.withLock { lastError }

        if let iface = resolvePrimaryInterface() {
            let name = iface.interfaceName
            lock.withLock { cachedInterfaceName = name }
            return buildStatus(interface: iface, interfaceName: name, isPowerOn: iface.powerOn(), lastError: err)
        }

        if let fallbackName = discoverInterfaceNameViaNetworksetup() {
            lock.withLock { cachedInterfaceName = fallbackName }
            let powerOn = readPowerViaNetworksetup(interfaceName: fallbackName) ?? false
            return WifiHardwareStatus(
                interfaceName: fallbackName,
                isPowerOn: powerOn,
                currentSSID: nil,
                savedSSIDs: listPreferredNetworksViaNetworksetup(interfaceName: fallbackName),
                locationAuthStatus: .notDetermined,
                hasActiveEthernet: detectActiveEthernet(excluding: fallbackName),
                lastError: err
            )
        }

        return WifiHardwareStatus(
            interfaceName: nil,
            isPowerOn: false,
            currentSSID: nil,
            savedSSIDs: [],
            locationAuthStatus: .notDetermined,
            hasActiveEthernet: detectActiveEthernet(excluding: nil),
            lastError: .noInterface
        )
    }

    public func setPower(_ enabled: Bool) -> Result<WifiHardwareStatus, WifiControlError> {
        if let iface = resolvePrimaryInterface() {
            let name = iface.interfaceName
            lock.withLock { cachedInterfaceName = name }
            do {
                try iface.setPower(enabled)
                lock.withLock { lastError = nil }
                return .success(buildStatus(interface: iface, interfaceName: name, isPowerOn: iface.powerOn(), lastError: nil))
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

    public func startMonitoring(onPowerChange: @escaping @Sendable (WifiHardwareStatus) -> Void) {
        let notify: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.callbackQueue.async {
                onPowerChange(self.currentStatus())
            }
            // Follow-up refresh once Wi-Fi association finishes settling.
            self.callbackQueue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self else { return }
                onPowerChange(self.currentStatus())
            }
        }
        let proxy = WifiEventDelegateProxy(onChange: notify)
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
        lock.withLock {
            delegateProxy = nil
        }
    }

    // MARK: - Private Helpers

    private func buildStatus(
        interface: CWInterface,
        interfaceName: String?,
        isPowerOn: Bool,
        lastError: WifiControlError?
    ) -> WifiHardwareStatus {
        let directSSID = isPowerOn ? WifiSSIDMatcher.normalize(interface.ssid()) : nil
        let saved = extractSavedSSIDs(from: interface)
        return WifiHardwareStatus(
            interfaceName: interfaceName,
            isPowerOn: isPowerOn,
            currentSSID: directSSID,
            savedSSIDs: saved,
            locationAuthStatus: directSSID != nil ? .authorized : .notDetermined,
            hasActiveEthernet: detectActiveEthernet(excluding: interfaceName),
            lastError: lastError
        )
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
            guard let ssid = WifiSSIDMatcher.normalize(profile.ssid) else { continue }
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
            guard let clean = WifiSSIDMatcher.normalize(String(rawLine)) else { continue }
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

    private func setPowerViaNetworksetup(interfaceName: String, enabled: Bool) -> Result<WifiHardwareStatus, WifiControlError> {
        let result = runNetworksetup(["-setairportpower", interfaceName, enabled ? "on" : "off"])
        if result.exitCode == 0 {
            lock.withLock { lastError = nil }
            let actualOn = readPowerViaNetworksetup(interfaceName: interfaceName) ?? enabled
            return .success(
                WifiHardwareStatus(
                    interfaceName: interfaceName,
                    isPowerOn: actualOn,
                    currentSSID: nil,
                    savedSSIDs: listPreferredNetworksViaNetworksetup(interfaceName: interfaceName),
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

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            return (-1, "", error.localizedDescription)
        }

        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        return (
            process.terminationStatus,
            String(data: outData, encoding: .utf8) ?? "",
            String(data: errData, encoding: .utf8) ?? ""
        )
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

private final class WifiEventDelegateProxy: NSObject, CWEventDelegate, @unchecked Sendable {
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
