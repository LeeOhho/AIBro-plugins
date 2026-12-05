import CoreFoundation
import Darwin
import Foundation
import Security

private let kPluginID = "com.aibro.plugin.codex-quota"
private let kPluginVersion = "1.0.0"

private enum QuotaWindow: String, Codable, Hashable, Sendable {
    case fiveHour
    case sevenDay
    case monthly
    case overall
}

private enum QuotaMetric: Codable, Equatable, Sendable {
    case remainingPercent(window: QuotaWindow, amount: Double)
}

private struct CodexAccountPayload: Codable, Sendable {
    let maskedEmail: String?
    let quota: [QuotaMetric]
    let lastCheckedAt: Date
    let resetDates: [QuotaWindow: Date]?
}

private struct CodexReadResponse: Codable, Sendable {
    let status: String
    let account: CodexAccountPayload?
}

private enum StaticCodeIdentityVerifier {
    static func check(at url: URL, requirement text: String) -> Bool {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode else { return false }
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(text as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        let flags = SecCSFlags(rawValue: (1 << 0) | (1 << 4))
        return SecStaticCodeCheckValidity(staticCode, flags, requirement) == errSecSuccess
    }
}

private enum CodexRuntimeError: Error {
    case componentChanged
    case invalidMessage
    case signedOut
    case timeout
    case outputLimit
}

private final class CodexReader {
    private static let applicationURL = URL(fileURLWithPath: "/Applications/ChatGPT.app", isDirectory: true)
    private static let executableRelativePaths = [
        "Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
        "Contents/Resources/codex",
    ]

    struct Component {
        let applicationURL: URL
        let executableURL: URL
        let directories: [URL]
    }

    struct FileFingerprint: Equatable {
        let device: UInt64
        let inode: UInt64
        let mode: UInt32
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
    }

    private var verified: (executableURL: URL, fingerprint: [FileFingerprint])?

    func read() -> CodexReadResponse {
        guard let component = Self.locateComponent() else {
            return CodexReadResponse(status: "applicationMissing", account: nil)
        }
        guard let fingerprint = trustedFingerprint(of: component) else {
            return CodexReadResponse(status: "unavailable", account: nil)
        }
        do {
            let account = try Self.readTransaction(component: component, fingerprint: fingerprint, now: .now)
            return CodexReadResponse(status: "available", account: account)
        } catch CodexRuntimeError.signedOut {
            return CodexReadResponse(status: "signedOut", account: nil)
        } catch {
            return CodexReadResponse(status: "unavailable", account: nil)
        }
    }

    private func trustedFingerprint(of component: Component) -> [FileFingerprint]? {
        if let verified, verified.executableURL == component.executableURL,
           Self.componentFingerprint(component) == verified.fingerprint {
            return verified.fingerprint
        }
        guard let before = Self.componentFingerprint(component),
              StaticCodeIdentityVerifier.check(
                at: component.applicationURL,
                requirement: "anchor apple generic and certificate leaf[subject.OU] = \"2DC432GLL2\" and (identifier \"com.openai.chat\" or identifier \"com.openai.codex\")"
              ),
              StaticCodeIdentityVerifier.check(
                at: component.executableURL,
                requirement: "anchor apple generic and certificate leaf[subject.OU] = \"2DC432GLL2\" and identifier \"codex\""
              ),
              Self.componentFingerprint(component) == before else { return nil }
        verified = (component.executableURL, before)
        return before
    }

    private static func locateComponent() -> Component? {
        for relativePath in executableRelativePaths {
            let executableURL = applicationURL.appendingPathComponent(relativePath)
            var details = stat()
            guard lstat(executableURL.path, &details) == 0 else { continue }
            var directory = applicationURL
            var directories = [directory]
            for part in relativePath.split(separator: "/").dropLast() {
                directory.appendPathComponent(String(part), isDirectory: true)
                directories.append(directory)
            }
            return Component(applicationURL: applicationURL, executableURL: executableURL, directories: directories)
        }
        return nil
    }

    private static func fingerprint(_ url: URL, kind: mode_t) -> FileFingerprint? {
        var details = stat()
        guard lstat(url.path, &details) == 0,
              (details.st_mode & S_IFMT) == kind else { return nil }
        return FileFingerprint(
            device: UInt64(details.st_dev),
            inode: UInt64(details.st_ino),
            mode: UInt32(details.st_mode),
            size: Int64(details.st_size),
            modifiedSeconds: Int64(details.st_mtimespec.tv_sec),
            modifiedNanoseconds: Int64(details.st_mtimespec.tv_nsec)
        )
    }

    private static func componentFingerprint(_ component: Component) -> [FileFingerprint]? {
        var directories = [FileFingerprint]()
        for directory in component.directories {
            guard let value = fingerprint(directory, kind: S_IFDIR) else { return nil }
            directories.append(value)
        }
        guard let executable = fingerprint(component.executableURL, kind: S_IFREG),
              executable.mode & 0o111 != 0,
              executable.mode & 0o022 == 0 else { return nil }
        return directories + [executable]
    }

    private static func readTransaction(component: Component, fingerprint: [FileFingerprint], now: Date) throws -> CodexAccountPayload {
        guard componentFingerprint(component) == fingerprint else { throw CodexRuntimeError.componentChanged }
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = component.executableURL
        process.arguments = ["app-server", "--stdio"]
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        process.environment = boundedEnvironment()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        guard componentFingerprint(component) == fingerprint else {
            stop(process)
            throw CodexRuntimeError.componentChanged
        }
        defer {
            try? input.fileHandleForWriting.close()
            try? output.fileHandleForReading.close()
            stop(process)
        }

        let reader = BoundedLineReader(fileHandle: output.fileHandleForReading)
        try send([
            "id": "init",
            "method": "initialize",
            "params": [
                "clientInfo": ["name": "aibro-plugin-codex-quota", "title": "AI Pro", "version": kPluginVersion],
                "capabilities": [
                    "experimentalApi": true,
                    "requestAttestation": false,
                    "optOutNotificationMethods": [
                        "command/exec/outputDelta",
                        "item/agentMessage/delta",
                        "item/plan/delta",
                        "item/fileChange/outputDelta",
                        "item/reasoning/summaryTextDelta",
                        "item/reasoning/textDelta",
                    ],
                ],
            ],
        ], to: input.fileHandleForWriting)
        guard try reader.message(id: "init")["error"] == nil else { throw CodexRuntimeError.invalidMessage }
        try send(["method": "initialized"], to: input.fileHandleForWriting)
        try send([
            "id": "account",
            "method": "account/read",
            "params": ["refreshToken": false],
        ], to: input.fileHandleForWriting)
        let accountMessage = try reader.message(id: "account")
        guard accountMessage["error"] == nil,
              let result = accountMessage["result"] as? [String: Any],
              let account = result["account"] as? [String: Any],
              normalizedString(account["type"])?.lowercased() == "chatgpt" else {
            throw CodexRuntimeError.signedOut
        }
        let email = normalizedString(account["email"])

        try send(["id": "quota", "method": "account/rateLimits/read"], to: input.fileHandleForWriting)
        let quotaMessage = try reader.message(id: "quota")
        guard quotaMessage["error"] == nil,
              let quotaResult = quotaMessage["result"] as? [String: Any],
              let payload = projectQuota(quotaResult, email: email, at: now) else {
            throw CodexRuntimeError.invalidMessage
        }
        return payload
    }

    private static func boundedEnvironment() -> [String: String] {
        var environment = [
            "HOME": NSHomeDirectory(),
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "NO_COLOR": "1",
            "FORCE_COLOR": "0",
        ]
        for name in ["LANG", "LC_ALL", "LOGNAME", "TMPDIR", "USER"] {
            if let value = ProcessInfo.processInfo.environment[name], value.utf8.count <= 4096, !value.contains("\0") {
                environment[name] = value
            }
        }
        return environment
    }

    private static func send(_ value: [String: Any], to handle: FileHandle) throws {
        var data = try JSONSerialization.data(withJSONObject: value)
        guard data.count <= 256 * 1024 else { throw CodexRuntimeError.outputLimit }
        data.append(0x0A)
        try handle.write(contentsOf: data)
    }

    private static func stop(_ process: Process) {
        if process.isRunning {
            kill(process.processIdentifier, SIGTERM)
            for _ in 0..<20 where process.isRunning { usleep(10_000) }
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            for _ in 0..<50 where process.isRunning { usleep(10_000) }
        }
        guard !process.isRunning else { return }
        _ = process.terminationStatus
    }
}

private final class BoundedLineReader {
    private static let maximumLineBytes = 256 * 1024
    private static let maximumOutputBytes = 1 * 1024 * 1024
    private static let maximumMessages = 256
    private static let timeoutMilliseconds: Int32 = 8_000

    private let descriptor: Int32
    private var buffer = Data()
    private var totalBytes = 0
    private var messageCount = 0

    init(fileHandle: FileHandle) { descriptor = fileHandle.fileDescriptor }

    func message(id: String) throws -> [String: Any] {
        while messageCount < Self.maximumMessages {
            let line = try readLine()
            messageCount += 1
            guard let value = try JSONSerialization.jsonObject(with: line) as? [String: Any],
                  normalizedString(value["id"]) == id else { continue }
            return value
        }
        throw CodexRuntimeError.outputLimit
    }

    private func readLine() throws -> Data {
        while true {
            if let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[..<newline])
                buffer.removeSubrange(...newline)
                guard !line.isEmpty, line.count <= Self.maximumLineBytes else { throw CodexRuntimeError.outputLimit }
                return line.last == 0x0D ? Data(line.dropLast()) : line
            }
            var polling = pollfd(fd: descriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
            let status = Darwin.poll(&polling, 1, Self.timeoutMilliseconds)
            guard status > 0 else { throw CodexRuntimeError.timeout }
            var bytes = [UInt8](repeating: 0, count: 16 * 1024)
            let count = Darwin.read(descriptor, &bytes, bytes.count)
            guard count > 0 else { throw CodexRuntimeError.invalidMessage }
            totalBytes += count
            guard totalBytes <= Self.maximumOutputBytes else { throw CodexRuntimeError.outputLimit }
            buffer.append(contentsOf: bytes.prefix(count))
            guard buffer.count <= Self.maximumLineBytes else { throw CodexRuntimeError.outputLimit }
        }
    }
}

private func projectQuota(_ result: [String: Any], email: String?, at date: Date) -> CodexAccountPayload? {
    guard let rateLimits = preferredRateLimits(result) else { return nil }
    var windows = [QuotaWindow: Double]()
    var resetDates = [QuotaWindow: Date]()
    for key in ["primary", "secondary"] {
        guard let raw = rateLimits[key] else { continue }
        if raw is NSNull { continue }
        guard let window = raw as? [String: Any],
              let parsed = parseQuotaWindow(window) else { return nil }
        if let existing = windows[parsed.window], existing != parsed.remaining { return nil }
        windows[parsed.window] = parsed.remaining
        if let raw = window["resetsAt"] as? NSNumber, CFGetTypeID(raw) != CFBooleanGetTypeID(),
           raw.doubleValue.isFinite, raw.doubleValue > 0, raw.doubleValue < 32_503_680_000 {
            resetDates[parsed.window] = Date(timeIntervalSince1970: raw.doubleValue)
        }
    }
    guard !windows.isEmpty else { return nil }
    let order: [QuotaWindow] = [.fiveHour, .sevenDay]
    let quota = order.compactMap { w in windows[w].map { QuotaMetric.remainingPercent(window: w, amount: $0) } }
    return CodexAccountPayload(
        maskedEmail: maskedEmail(email),
        quota: quota,
        lastCheckedAt: date,
        resetDates: resetDates.isEmpty ? nil : resetDates
    )
}

private func preferredRateLimits(_ result: [String: Any]) -> [String: Any]? {
    if let byID = result["rateLimitsByLimitId"] as? [String: Any] {
        for key in byID.keys.sorted() where isCodexLimit(key) {
            if let candidate = byID[key] as? [String: Any], containsQuotaWindow(candidate) { return candidate }
        }
    }
    if let rateLimits = result["rateLimits"] as? [String: Any] {
        if containsQuotaWindow(rateLimits) { return rateLimits }
        for key in rateLimits.keys.sorted() where isCodexLimit(key) {
            if let candidate = rateLimits[key] as? [String: Any], containsQuotaWindow(candidate) { return candidate }
        }
    }
    if let items = result["rateLimits"] as? [[String: Any]] {
        for item in items {
            let identifier = normalizedString(item["limitId"] ?? item["limit_id"] ?? item["id"])
            if let identifier, isCodexLimit(identifier), containsQuotaWindow(item) { return item }
        }
    }
    return nil
}

private func containsQuotaWindow(_ value: [String: Any]) -> Bool {
    value["primary"] is [String: Any] || value["secondary"] is [String: Any]
}

private func parseQuotaWindow(_ value: [String: Any]) -> (window: QuotaWindow, remaining: Double)? {
    let remaining = percentage(value["remainingPercent"])
    let used = percentage(value["usedPercent"])
    if let remaining, let used, remaining != 100 - used { return nil }
    guard let resolved = remaining ?? used.map({ 100 - $0 }) else { return nil }
    let durationValues = [
        value["windowDurationMins"], value["window_duration_mins"],
        value["windowMinutes"], value["window_minutes"],
        value["durationMinutes"], value["duration_minutes"],
    ].compactMap(integer)
    guard let duration = durationValues.first, Set(durationValues).count == 1 else { return nil }
    switch duration {
    case 300: return (.fiveHour, resolved)
    case 10_080: return (.sevenDay, resolved)
    default: return nil
    }
}

private func percentage(_ value: Any?) -> Double? {
    let number: Double?
    if let value = value as? NSNumber { number = value.doubleValue }
    else if let value = value as? String { number = Double(value.trimmingCharacters(in: CharacterSet(charactersIn: "%"))) }
    else { number = nil }
    guard let number, number.isFinite, number >= 0, number <= 100 else { return nil }
    return number.rounded()
}

private func integer(_ value: Any?) -> Int? {
    if let value = value as? NSNumber {
        let number = value.doubleValue
        guard number.isFinite, number == number.rounded(), number > 0 else { return nil }
        return Int(number)
    }
    if let value = value as? String, let number = Int(value) { return number > 0 ? number : nil }
    return nil
}

private func normalizedString(_ value: Any?) -> String? {
    guard let value = value as? String else { return nil }
    let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
}

private func isCodexLimit(_ value: String) -> Bool {
    let lower = value.lowercased()
    return lower == "codex" || lower.hasPrefix("codex_") || lower.hasPrefix("codex-")
}

private func maskedEmail(_ value: String?) -> String? {
    guard let value = normalizedString(value),
          let at = value.firstIndex(of: "@"),
          at != value.startIndex,
          value[value.index(after: at)...].contains(where: { !$0.isWhitespace }) else { return nil }
    return "\(value[..<at].prefix(2))***\(value[at...])"
}

// MARK: - JSON-RPC 2.0 stdio loop

private struct IncomingRequest: Decodable {
    let id: String?
    let method: String
}

private struct HandshakeResult: Encodable {
    let protocolVersion = 1
    let pluginID = kPluginID
    let pluginVersion = kPluginVersion
    let capabilities = ["quota.provider"]
}

private struct RPCResponse<ResultType: Encodable>: Encodable {
    let jsonrpc = "2.0"
    let id: String
    let result: ResultType
}

private struct RPCErrorBody: Encodable {
    let code: Int
    let message: String
}

private struct RPCErrorResponse: Encodable {
    let jsonrpc = "2.0"
    let id: String
    let error: RPCErrorBody
}

private func writeLine<T: Encodable>(_ payload: T) {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    guard var data = try? encoder.encode(payload) else { return }
    data.append(0x0A)
    FileHandle.standardOutput.write(data)
}

private let codexReader = CodexReader()
while let line = readLine(strippingNewline: true) {
    guard !line.isEmpty,
          let data = line.data(using: .utf8),
          let request = try? JSONDecoder().decode(IncomingRequest.self, from: data) else {
        continue
    }
    if request.method == "plugin.shutdown" {
        exit(0)
    }
    if request.method == "plugin.cancel" {
        continue
    }
    guard let requestID = request.id else { continue }
    switch request.method {
    case "plugin.handshake":
        writeLine(RPCResponse(id: requestID, result: HandshakeResult()))
    case "plugin.health":
        writeLine(RPCResponse(id: requestID, result: ["ok": true]))
    case "codex.readQuota":
        writeLine(RPCResponse(id: requestID, result: codexReader.read()))
    default:
        writeLine(RPCErrorResponse(id: requestID, error: RPCErrorBody(code: -32601, message: "unsupported method: \(request.method)")))
    }
}
