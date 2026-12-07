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
/// `/usr/sbin/networksetup` fallback and real-time `CWEventDelegate` power monitoring.
/// Never queries SSID so macOS Location Services permission is never requested.
public final class CoreWLANWifiController: WifiControlling, @unchecked Sendable {
    private let lock = NSLock()
    private let callbackQueue = DispatchQueue(label: "com.aibro.plugin.wifi-schedule.wlan-events", qos: .utility)
    private var delegateProxy: WifiEventDelegateProxy?
    private var cachedInterfaceName: String?
    private var lastError: WifiControlError?

    public init() {}

    public func currentStatus() -> WifiHardwareStatus {
        let err = lock.withLock { lastError }
        let hasEth = detectActiveEthernet(excluding: nil)

        if let iface = resolvePrimaryInterface() {
            let name = iface.interfaceName
            lock.withLock { cachedInterfaceName = name }
            let eth = detectActiveEthernet(excluding: name)
            return WifiHardwareStatus(
                interfaceName: name,
                isPowerOn: iface.powerOn(),
                hasActiveEthernet: eth,
                lastError: err
            )
        }

        if let fallbackName = discoverInterfaceNameViaNetworksetup() {
            lock.withLock { cachedInterfaceName = fallbackName }
            let powerOn = readPowerViaNetworksetup(interfaceName: fallbackName) ?? false
            let eth = detectActiveEthernet(excluding: fallbackName)
            return WifiHardwareStatus(
                interfaceName: fallbackName,
                isPowerOn: powerOn,
                hasActiveEthernet: eth,
                lastError: err
            )
        }

        return WifiHardwareStatus(
            interfaceName: nil,
            isPowerOn: false,
            hasActiveEthernet: hasEth,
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
                let eth = detectActiveEthernet(excluding: name)
                let status = WifiHardwareStatus(
                    interfaceName: name,
                    isPowerOn: iface.powerOn(),
                    hasActiveEthernet: eth,
                    lastError: nil
                )
                return .success(status)
            } catch {
                let nsError = error as NSError
                if Self.isAuthorizationError(nsError) {
                    let mapped = WifiControlError.authorizationRequired(nsError.localizedDescription)
                    lock.withLock { lastError = mapped }
                    return .failure(mapped)
                }
                // Non-authorization CoreWLAN error: try networksetup fallback before failing.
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
        let proxy = WifiEventDelegateProxy { [weak self] in
            guard let self else { return }
            self.callbackQueue.async {
                onPowerChange(self.currentStatus())
            }
        }
        let client = CWWiFiClient.shared()
        lock.withLock {
            delegateProxy = proxy
        }
        client.delegate = proxy
        try? client.startMonitoringEvent(with: .powerDidChange)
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
                if !dev.isEmpty {
                    return dev
                }
                sawWifiPort = false
            }
        }
        return nil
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
            let eth = detectActiveEthernet(excluding: interfaceName)
            return .success(
                WifiHardwareStatus(
                    interfaceName: interfaceName,
                    isPowerOn: actualOn,
                    hasActiveEthernet: eth,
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

    /// Lightweight zero-subprocess check via `getifaddrs` to detect whether another `en*` interface
    /// (typically wired Ethernet on Mac Studio / Mac mini / docks) has an active non-link-local IPv4 address.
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

            // Exclude link-local 169.254.x.x self-assigned addresses.
            let sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            let ip = UInt32(bigEndian: sin.sin_addr.s_addr)
            let isLinkLocal = (ip & 0xFFFF_0000) == 0xA9FE_0000
            if !isLinkLocal {
                return true
            }
        }
        return false
    }

    private static func isAuthorizationError(_ error: NSError) -> Bool {
        // CoreWLAN CWError.errNoPermission / errNotPermitted / Security errAuthorizationDenied (-60005/-60006)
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

    func clientConnectionInterrupted() {
        onChange()
    }
}
