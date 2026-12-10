import CryptoKit
import Darwin
import Foundation

// MARK: - Enriched PATH Resolver (Handles LaunchServices + nvm/volta/fnm/Homebrew/uv/opencode)

public enum CLIPathResolver {
    public static func enrichedSearchDirectories(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        var dirs: [String] = []
        let home = homeDirectory.path
        let fm = FileManager.default

        func appendIfDir(_ path: String) {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue, !dirs.contains(path) {
                dirs.append(path)
            }
        }

        appendIfDir("/opt/homebrew/bin")
        appendIfDir("/opt/homebrew/sbin")
        appendIfDir("/usr/local/bin")
        appendIfDir("\(home)/.local/bin")
        appendIfDir("\(home)/.opencode/bin")
        appendIfDir("\(home)/.bun/bin")
        appendIfDir("\(home)/.volta/bin")
        appendIfDir("\(home)/.fnm/aliases/default/bin")
        appendIfDir("\(home)/.mise/shims")
        appendIfDir("\(home)/.asdf/shims")
        appendIfDir("\(home)/.cargo/bin")

        // Discover highest installed nvm Node version bin directory
        let nvmRoot = URL(fileURLWithPath: "\(home)/.nvm/versions/node", isDirectory: true)
        if let versions = try? fm.contentsOfDirectory(at: nvmRoot, includingPropertiesForKeys: [.isDirectoryKey]) {
            let sorted = versions.sorted { lhs, rhs in
                EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: lhs.lastPathComponent, candidate: rhs.lastPathComponent)
            }
            for verDir in sorted.reversed() {
                appendIfDir(verDir.appendingPathComponent("bin").path)
            }
        }

        if let inherited = ProcessInfo.processInfo.environment["PATH"] {
            for seg in inherited.split(separator: ":") {
                let s = String(seg)
                if !s.isEmpty, !dirs.contains(s) {
                    dirs.append(s)
                }
            }
        }
        return dirs
    }

    public static func enrichedPathString(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        enrichedSearchDirectories(homeDirectory: homeDirectory).joined(separator: ":")
    }

    public static func findExecutable(_ name: String, in directories: [String]) -> String? {
        let fm = FileManager.default
        for dir in directories {
            let candidate = (dir as NSString).appendingPathComponent(name)
            if fm.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }
}

// MARK: - Curated AI Desktop App Catalog (Strictly AI Apps Only — Never Non-AI macOS Apps)

public struct AIDesktopAppDescriptor: Sendable {
    public let displayName: String
    public let bundleIDs: Set<String>
    public let appNames: Set<String>
    public let homebrewCaskToken: String?
    public let preferAppUpdateYMLFirst: Bool
    public let fallbackSparkleURL: String?

    public init(
        displayName: String,
        bundleIDs: Set<String>,
        appNames: Set<String>,
        homebrewCaskToken: String? = nil,
        preferAppUpdateYMLFirst: Bool = false,
        fallbackSparkleURL: String? = nil
    ) {
        self.displayName = displayName
        self.bundleIDs = Set(bundleIDs.map { $0.lowercased() })
        self.appNames = Set(appNames.map { $0.lowercased() })
        self.homebrewCaskToken = homebrewCaskToken
        self.preferAppUpdateYMLFirst = preferAppUpdateYMLFirst
        self.fallbackSparkleURL = fallbackSparkleURL
    }
}

public enum AIDesktopAppCatalog {
    public static let descriptors: [AIDesktopAppDescriptor] = [
        AIDesktopAppDescriptor(
            displayName: "ChatGPT",
            bundleIDs: ["com.openai.codex"],
            appNames: ["chatgpt"],
            homebrewCaskToken: "chatgpt",
            fallbackSparkleURL: "https://persistent.oaistatic.com/codex-app-prod/appcast.xml"
        ),
        AIDesktopAppDescriptor(
            displayName: "ChatGPT Classic",
            bundleIDs: ["com.openai.chat"],
            appNames: ["chatgpt classic"],
            homebrewCaskToken: "chatgpt-classic"
        ),
        AIDesktopAppDescriptor(
            displayName: "Codex",
            bundleIDs: ["com.openai.codex.desktop"],
            appNames: ["codex"],
            homebrewCaskToken: "codex-app",
            fallbackSparkleURL: "https://persistent.oaistatic.com/codex-app-prod/appcast.xml"
        ),
        AIDesktopAppDescriptor(
            displayName: "ZCode",
            bundleIDs: ["dev.zcode.app"],
            appNames: ["zcode"],
            homebrewCaskToken: "zcode"
        ),
        AIDesktopAppDescriptor(
            displayName: "Antigravity",
            bundleIDs: ["com.google.antigravity"],
            appNames: ["antigravity"],
            homebrewCaskToken: "antigravity"
        ),
        AIDesktopAppDescriptor(
            displayName: "OpenCode",
            bundleIDs: ["ai.opencode.desktop"],
            appNames: ["opencode"],
            homebrewCaskToken: "opencode-desktop",
            preferAppUpdateYMLFirst: true
        ),
        AIDesktopAppDescriptor(
            displayName: "MiniMax Inside Code",
            bundleIDs: ["com.minimax.agent.cn.inside", "com.minimax.agent"],
            appNames: ["minimax inside code", "minimax agent"],
            homebrewCaskToken: nil,
            preferAppUpdateYMLFirst: true
        ),
        AIDesktopAppDescriptor(
            displayName: "Claude",
            bundleIDs: ["com.anthropic.claudefordesktop"],
            appNames: ["claude"],
            homebrewCaskToken: "claude"
        ),
        AIDesktopAppDescriptor(
            displayName: "Cursor",
            bundleIDs: ["com.todesktop.230313mzl4w4u92"],
            appNames: ["cursor"],
            homebrewCaskToken: "cursor",
            preferAppUpdateYMLFirst: true
        ),
        AIDesktopAppDescriptor(
            displayName: "Windsurf",
            bundleIDs: ["com.exafunction.windsurf"],
            appNames: ["windsurf"],
            homebrewCaskToken: "windsurf",
            preferAppUpdateYMLFirst: true
        ),
        AIDesktopAppDescriptor(
            displayName: "Trae",
            bundleIDs: ["com.trae.app", "cn.trae.app"],
            appNames: ["trae", "trae cn"],
            homebrewCaskToken: "trae"
        ),
        AIDesktopAppDescriptor(
            displayName: "Cherry Studio",
            bundleIDs: ["com.kangfenmao.cherrystudio"],
            appNames: ["cherry studio"],
            homebrewCaskToken: "cherry-studio"
        ),
        AIDesktopAppDescriptor(
            displayName: "Ollama",
            bundleIDs: ["com.electron.ollama"],
            appNames: ["ollama"],
            homebrewCaskToken: "ollama-app"
        ),
        AIDesktopAppDescriptor(
            displayName: "LM Studio",
            bundleIDs: ["ai.elementlabs.lmstudio"],
            appNames: ["lm studio"],
            homebrewCaskToken: "lm-studio"
        ),
        AIDesktopAppDescriptor(
            displayName: "Kiro",
            bundleIDs: ["dev.kiro.desktop", "com.aws.kiro"],
            appNames: ["kiro"],
            homebrewCaskToken: "kiro"
        ),
        AIDesktopAppDescriptor(
            displayName: "Jan",
            bundleIDs: ["jan.ai.app"],
            appNames: ["jan"],
            homebrewCaskToken: "jan"
        ),
        AIDesktopAppDescriptor(
            displayName: "ChatWise",
            bundleIDs: ["app.chatwise"],
            appNames: ["chatwise"],
            homebrewCaskToken: "chatwise",
            preferAppUpdateYMLFirst: true
        ),
        AIDesktopAppDescriptor(
            displayName: "Qoder",
            bundleIDs: ["com.qoder.ide", "com.alibaba.qoder"],
            appNames: ["qoder"],
            homebrewCaskToken: "qoder",
            preferAppUpdateYMLFirst: true
        ),
        AIDesktopAppDescriptor(
            displayName: "CodeBuddy",
            bundleIDs: ["com.tencent.codebuddy"],
            appNames: ["codebuddy", "codebuddy ide"],
            homebrewCaskToken: nil,
            preferAppUpdateYMLFirst: true
        ),
        AIDesktopAppDescriptor(
            displayName: "Doubao",
            bundleIDs: ["com.bytedance.doubao", "com.volcengine.doubao"],
            appNames: ["doubao", "豆包"],
            homebrewCaskToken: "doubao"
        ),
        AIDesktopAppDescriptor(
            displayName: "Perplexity",
            bundleIDs: ["ai.perplexity.mac"],
            appNames: ["perplexity"],
            homebrewCaskToken: "perplexity"
        ),
        AIDesktopAppDescriptor(
            displayName: "Msty",
            bundleIDs: ["app.msty.app"],
            appNames: ["msty"],
            homebrewCaskToken: "msty",
            preferAppUpdateYMLFirst: true
        ),
        AIDesktopAppDescriptor(
            displayName: "AnythingLLM",
            bundleIDs: ["com.anythingllm"],
            appNames: ["anythingllm"],
            homebrewCaskToken: "anythingllm",
            preferAppUpdateYMLFirst: true
        ),
        AIDesktopAppDescriptor(
            displayName: "ego lite",
            bundleIDs: ["com.citrolabs.ego.lite"],
            appNames: ["ego lite"],
            homebrewCaskToken: nil,
            preferAppUpdateYMLFirst: true
        ),
    ]

    public static func match(bundleID: String?, appFileName: String) -> AIDesktopAppDescriptor? {
        let bid = (bundleID ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let strippedName = appFileName
            .replacingOccurrences(of: ".app", with: "", options: [.caseInsensitive, .anchored, .backwards])
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        if !bid.isEmpty, let byID = descriptors.first(where: { $0.bundleIDs.contains(bid) }) {
            return byID
        }
        return descriptors.first(where: { $0.appNames.contains(strippedName) })
    }
}

// MARK: - Synchronous Bounded HTTPS Fetcher (Strict HTTPS + Redirect Downgrade & SSRF Guard)

private final class StrictHTTPSRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let allowRedirects: Bool

    init(allowRedirects: Bool = true) {
        self.allowRedirects = allowRedirects
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard allowRedirects,
              let targetURL = request.url,
              BoundedHTTPSClient.isSafeExternalHTTPSURL(targetURL) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }
}

public enum BoundedHTTPSClient {
    private static let maxFeedBytes = 4 * 1_024 * 1_024
    public static let maxArchiveBytes: Int64 = 2 * 1_073_741_824 // 2 GiB safety cap

    private static let sharedFeedDelegate = StrictHTTPSRedirectDelegate(allowRedirects: true)
    private static let sharedNoRedirectDelegate = StrictHTTPSRedirectDelegate(allowRedirects: false)

    private static let sharedFeedSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10.0
        config.timeoutIntervalForResource = 15.0
        return URLSession(configuration: config, delegate: sharedFeedDelegate, delegateQueue: nil)
    }()

    private static let sharedNoRedirectSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6.0
        config.timeoutIntervalForResource = 8.0
        return URLSession(configuration: config, delegate: sharedNoRedirectDelegate, delegateQueue: nil)
    }()

    /// Validates that a URL is strictly HTTPS targeting a public external host (never loopback/LAN/link-local).
    public static func isSafeExternalHTTPSURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let rawHost = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !rawHost.isEmpty else {
            return false
        }
        let host = rawHost.hasPrefix("[") && rawHost.hasSuffix("]")
            ? String(rawHost.dropFirst().dropLast())
            : rawHost
        if host == "localhost" || host.hasSuffix(".localhost") || host.hasSuffix(".local") {
            return false
        }
        if host == "::1" || host == "::" || host.hasPrefix("fe80:") || host.hasPrefix("fc") || host.hasPrefix("fd") {
            return false
        }
        // Reject IPv4 loopback, link-local, RFC1918 private networks, and 0.0.0.0
        let octets = host.split(separator: ".").compactMap { Int($0) }
        if octets.count == 4 && octets.allSatisfy({ (0...255).contains($0) }) {
            let a = octets[0]
            let b = octets[1]
            if a == 0 || a == 10 || a == 127 { return false }
            if a == 169 && b == 254 { return false }
            if a == 172 && (16...31).contains(b) { return false }
            if a == 192 && b == 168 { return false }
        }
        return true
    }

    public static func fetchData(urlString: String, timeoutSeconds: TimeInterval = 8.0) -> Data? {
        guard let url = URL(string: urlString), isSafeExternalHTTPSURL(url) else {
            return nil
        }

        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        request.setValue("AIBro-AIEnv/\(MacMonitorPresenter.pluginVersion) (macOS; arm64)", forHTTPHeaderField: "User-Agent")

        let sem = DispatchSemaphore(value: 0)
        final class ResultBox: @unchecked Sendable {
            var data: Data?
        }
        let box = ResultBox()

        let task = sharedFeedSession.dataTask(with: request) { data, response, error in
            defer { sem.signal() }
            guard error == nil,
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let data,
                  data.count <= maxFeedBytes else {
                return
            }
            box.data = data
        }
        task.resume()
        if sem.wait(timeout: .now() + timeoutSeconds + 2.0) == .timedOut {
            task.cancel()
            return nil
        }
        return box.data
    }

    /// Resolves `https://github.com/<owner>/<repo>/releases/latest` via HTTP 302 `Location` header
    /// without consuming unauthenticated GitHub REST API rate limits (60 req/hr per IP).
    public static func fetchGitHubLatestTagViaRedirect(repo: String, timeoutSeconds: TimeInterval = 6.0) -> String? {
        guard let url = URL(string: "https://github.com/\(repo)/releases/latest"),
              isSafeExternalHTTPSURL(url) else {
            return nil
        }
        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        request.httpMethod = "HEAD"
        request.setValue("AIBro-AIEnv/\(MacMonitorPresenter.pluginVersion) (macOS; arm64)", forHTTPHeaderField: "User-Agent")

        let sem = DispatchSemaphore(value: 0)
        final class LocationBox: @unchecked Sendable { var location: String? }
        let box = LocationBox()

        let task = sharedNoRedirectSession.dataTask(with: request) { _, response, error in
            defer { sem.signal() }
            guard error == nil, let http = response as? HTTPURLResponse else { return }
            if (300...399).contains(http.statusCode),
               let loc = http.value(forHTTPHeaderField: "Location") {
                box.location = loc
            } else if let finalURL = http.url?.absoluteString {
                box.location = finalURL
            }
        }
        task.resume()
        if sem.wait(timeout: .now() + timeoutSeconds + 2.0) == .timedOut {
            task.cancel()
            return nil
        }
        guard let location = box.location else { return nil }
        return EnvironmentUpdateAlgorithms.parseGitHubRedirectLocationTag(location)
    }

    public static func downloadFile(
        urlString: String,
        to destinationURL: URL,
        timeoutSeconds: TimeInterval = 180.0
    ) -> Bool {
        guard let url = URL(string: urlString), isSafeExternalHTTPSURL(url) else {
            return false
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20.0
        config.timeoutIntervalForResource = timeoutSeconds
        let delegate = StrictHTTPSRedirectDelegate(allowRedirects: true)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue("AIBro-AIEnv/\(MacMonitorPresenter.pluginVersion) (macOS; arm64)", forHTTPHeaderField: "User-Agent")

        let sem = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable { var ok = false }
        let box = Box()

        let task = session.downloadTask(with: request) { tempURL, response, error in
            defer { sem.signal() }
            guard error == nil,
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  let tempURL else {
                return
            }
            let size = (try? tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            guard size > 0, size <= maxArchiveBytes else { return }
            do {
                try? FileManager.default.removeItem(at: destinationURL)
                try FileManager.default.moveItem(at: tempURL, to: destinationURL)
                box.ok = true
            } catch {
                box.ok = false
            }
        }
        task.resume()
        if sem.wait(timeout: .now() + timeoutSeconds + 5.0) == .timedOut {
            task.cancel()
            return false
        }
        return box.ok
    }
}

// MARK: - Cryptographic & Atomic In-Place App Bundle Updater

public enum AtomicAppBundleInstaller {
    public enum InstallResult: Sendable, Equatable {
        case installed
        case deferredRunning
        case failed(String)
    }

    /// Streams file through `CryptoKit.SHA256` and verifies exact hex digest match.
    public static func verifySHA256(fileURL: URL, expectedHex: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return false }
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = (try? handle.read(upToCount: 1_048_576)) ?? Data()
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        let actual = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return actual.lowercased() == expectedHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Streams file through `CryptoKit.SHA512` and verifies exact Base64 digest match (Electron `latest-mac.yml`).
    public static func verifySHA512Base64(fileURL: URL, expectedBase64: String) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return false }
        defer { try? handle.close() }
        var hasher = SHA512()
        while autoreleasepool(invoking: {
            let chunk = (try? handle.read(upToCount: 1_048_576)) ?? Data()
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        let actual = Data(hasher.finalize()).base64EncodedString()
        return actual == expectedBase64.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Extracts the Apple Developer TeamIdentifier of an `.app` bundle using `/usr/bin/codesign -dv --verbose=2`.
    public static func readCodesignTeamIdentifier(appURL: URL) -> String? {
        guard let res = BoundedCommandRunner.runWithResult(
            executable: "/usr/bin/codesign",
            arguments: ["-dv", "--verbose=2", appURL.path],
            timeoutSeconds: 8.0,
            captureStderr: true
        ), !res.timedOut, res.exitCode == 0 else {
            return nil
        }
        return EnvironmentUpdateAlgorithms.parseCodesignTeamIdentifier(res.stderrText + "\n" + res.stdoutText)
    }

    /// Atomically swaps `stagedAppURL` into `targetAppURL` with automatic rollback on failure,
    /// enforcing bundle-ID match, optional codesign + signing TeamIdentifier match, same-volume staging,
    /// and user-writability (zero root prompts).
    public static func atomicReplaceApp(
        stagedAppURL: URL,
        targetAppURL: URL,
        expectedBundleID: String,
        verifyCodesign: Bool = true,
        teamIdentifierProvider: ((URL) -> String?)? = nil,
        digestVerified: Bool = false
    ) -> InstallResult {
        let fm = FileManager.default
        guard fm.fileExists(atPath: stagedAppURL.path),
              fm.fileExists(atPath: targetAppURL.path) else {
            return .failed("目标应用路径不存在")
        }
        guard fm.isWritableFile(atPath: targetAppURL.path),
              fm.isWritableFile(atPath: targetAppURL.deletingLastPathComponent().path) else {
            return .failed("应用目录无写入权限")
        }

        // Verify CFBundleIdentifier matches exactly so a mismatched package can never overwrite the wrong app
        let infoPlistURL = stagedAppURL.appendingPathComponent("Contents/Info.plist", isDirectory: false)
        guard let plistData = try? Data(contentsOf: infoPlistURL),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any],
              let stagedID = (plist["CFBundleIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              stagedID.lowercased() == expectedBundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else {
            return .failed("安装包 Bundle ID 不匹配，已中止替换")
        }

        if verifyCodesign {
            guard BoundedCommandRunner.run(
                executable: "/usr/bin/codesign",
                arguments: ["--verify", "--deep", "--strict", stagedAppURL.path],
                timeoutSeconds: 20.0
            ) != nil else {
                return .failed("代码签名校验失败，已中止替换")
            }
        }

        // Supply-chain guard: if the currently installed app has a Developer TeamIdentifier,
        // the replacement app MUST be signed by the exact same TeamIdentifier.
        if verifyCodesign || teamIdentifierProvider != nil {
            let reader = teamIdentifierProvider ?? readCodesignTeamIdentifier(appURL:)
            if let existingTeam = reader(targetAppURL), !existingTeam.isEmpty {
                let stagedTeam = reader(stagedAppURL)
                guard stagedTeam == existingTeam else {
                    return .failed("开发者签名主体不匹配，已中止替换")
                }
            } else if !digestVerified {
                // No Team ID means the installed app is ad-hoc or unsigned, so
                // `codesign --verify` alone proves nothing: any self-signed bundle
                // passes it. Without a publisher identity we require a pinned
                // checksum AND a Gatekeeper-approved (notarized) bundle.
                guard notarizationPassed(stagedAppURL) else {
                    return .failed("无法验证发布方：安装包未通过 Gatekeeper 校验且缺少校验和，已中止替换")
                }
            }
        }

        let parentDir = targetAppURL.deletingLastPathComponent()
        let token = UUID().uuidString
        let stagedInParentURL = parentDir.appendingPathComponent(".\(targetAppURL.lastPathComponent).aibro-new-\(token)")
        let backupURL = parentDir.appendingPathComponent(".\(targetAppURL.lastPathComponent).aibro-backup-\(token)")

        // Stage the complete new bundle on the SAME filesystem before touching `targetAppURL`
        // so the swap itself is two instant POSIX renames with zero half-copied app window.
        do {
            try fm.copyItem(at: stagedAppURL, to: stagedInParentURL)
        } catch {
            try? fm.removeItem(at: stagedInParentURL)
            return .failed("无法准备临时应用副本，已取消替换")
        }

        do {
            try fm.moveItem(at: targetAppURL, to: backupURL)
        } catch {
            try? fm.removeItem(at: stagedInParentURL)
            return .failed("无法备份现有应用，已取消替换")
        }

        do {
            try fm.moveItem(at: stagedInParentURL, to: targetAppURL)
        } catch {
            // Instant rollback on rename failure
            try? fm.removeItem(at: stagedInParentURL)
            try? fm.removeItem(at: targetAppURL)
            try? fm.moveItem(at: backupURL, to: targetAppURL)
            return .failed("写入新版本失败，已自动回滚")
        }

        // Quarantine is only cleared when the bundle is provably ours: either it
        // passed Gatekeeper (notarized), or a pinned checksum was verified. An
        // ad-hoc bundle with neither must keep its quarantine flag so macOS still
        // gates its first launch.
        if digestVerified || notarizationPassed(targetAppURL) {
            _ = BoundedCommandRunner.run(
                executable: "/usr/bin/xattr",
                arguments: ["-dr", "com.apple.quarantine", targetAppURL.path],
                timeoutSeconds: 5.0
            )
        }
        try? fm.removeItem(at: backupURL)
        return .installed
    }

    /// Asks Gatekeeper whether the bundle would actually be allowed to run
    /// (`spctl` evaluates signature, team identity and notarization together,
    /// unlike `codesign --verify`, which any self-signed certificate satisfies).
    public static func notarizationPassed(_ appURL: URL) -> Bool {
        BoundedCommandRunner.run(
            executable: "/usr/sbin/spctl",
            arguments: ["--assess", "--type", "exec", "--verbose", appURL.path],
            timeoutSeconds: 20.0
        ) != nil
    }

    /// Downloads, verifies SHA-256 / SHA-512, extracts `.zip` or mounts `.dmg`, checks running state,
    /// and atomically replaces the installed AI `.app` bundle.
    public static func downloadAndInstall(
        downloadURL: String,
        sha256: String?,
        sha512Base64: String?,
        targetAppURL: URL,
        expectedBundleID: String,
        appName: String,
        silent: Bool,
        runningBundleIDsProvider: any RunningAppBundleProviding,
        cancellation: CommandCancellation? = nil
    ) -> InstallResult {
        let lowerBundleID = expectedBundleID.lowercased()
        let isRunning = (runningBundleIDsProvider.activeBundleIdentifiers() ?? []).contains(lowerBundleID)
        if isRunning {
            if silent {
                // Silent auto-update NEVER interrupts a running AI app.
                return .deferredRunning
            }
            // Manual 1-click update: politely ask running app processes to exit; NEVER SIGKILL unsaved work.
            if !politelyTerminateApp(atPath: targetAppURL.path, waitSeconds: 3.5) {
                return .failed("请先退出 \(appName) 后重试")
            }
        }

        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("aibro-app-update-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        } catch {
            return .failed("无法创建临时更新目录")
        }
        defer { try? fm.removeItem(at: stagingDir) }

        let lowerURL = downloadURL.lowercased()
        if lowerURL.contains(".pkg") {
            return .failed("该安装包为 .pkg，请在应用内更新")
        }
        let isDMG = lowerURL.contains(".dmg")
        let archiveFile = stagingDir.appendingPathComponent(isDMG ? "update.dmg" : "update.zip")

        guard BoundedHTTPSClient.downloadFile(urlString: downloadURL, to: archiveFile, timeoutSeconds: 180.0) else {
            return .failed("下载安装包失败")
        }

        var digestVerified = false
        if let expected256 = sha256, !expected256.isEmpty {
            guard verifySHA256(fileURL: archiveFile, expectedHex: expected256) else {
                return .failed("SHA-256 校验失败，已中止安装")
            }
            digestVerified = true
        } else if let expected512 = sha512Base64, !expected512.isEmpty {
            guard verifySHA512Base64(fileURL: archiveFile, expectedBase64: expected512) else {
                return .failed("SHA-512 校验失败，已中止安装")
            }
            digestVerified = true
        }

        if isDMG {
            let mountDir = stagingDir.appendingPathComponent("mount", isDirectory: true)
            try? fm.createDirectory(at: mountDir, withIntermediateDirectories: true)
            guard BoundedCommandRunner.run(
                executable: "/usr/bin/hdiutil",
                arguments: ["attach", "-nobrowse", "-readonly", "-noverify", "-mountpoint", mountDir.path, archiveFile.path],
                timeoutSeconds: 30.0,
                cancellation: cancellation
            ) != nil else {
                return .failed("挂载 DMG 映像失败")
            }
            defer {
                _ = BoundedCommandRunner.run(
                    executable: "/usr/bin/hdiutil",
                    arguments: ["detach", "-force", mountDir.path],
                    timeoutSeconds: 10.0
                )
            }
            guard let stagedApp = findAppBundle(in: mountDir, preferredName: targetAppURL.lastPathComponent) else {
                return .failed("DMG 内未找到有效应用包")
            }
            return atomicReplaceApp(
                stagedAppURL: stagedApp,
                targetAppURL: targetAppURL,
                expectedBundleID: expectedBundleID,
                verifyCodesign: true,
                digestVerified: digestVerified
            )
        } else {
            let extractDir = stagingDir.appendingPathComponent("extract", isDirectory: true)
            try? fm.createDirectory(at: extractDir, withIntermediateDirectories: true)
            guard BoundedCommandRunner.run(
                executable: "/usr/bin/ditto",
                arguments: ["-xk", archiveFile.path, extractDir.path],
                timeoutSeconds: 45.0,
                cancellation: cancellation
            ) != nil else {
                return .failed("解压 ZIP 更新包失败")
            }
            guard let stagedApp = findAppBundle(in: extractDir, preferredName: targetAppURL.lastPathComponent) else {
                return .failed("更新包内未找到有效应用包")
            }
            return atomicReplaceApp(
                stagedAppURL: stagedApp,
                targetAppURL: targetAppURL,
                expectedBundleID: expectedBundleID,
                verifyCodesign: true,
                digestVerified: digestVerified
            )
        }
    }

    private static func findAppBundle(in directory: URL, preferredName: String) -> URL? {
        let fm = FileManager.default
        let direct = directory.appendingPathComponent(preferredName)
        if fm.fileExists(atPath: direct.path) { return direct }
        guard let children = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return nil
        }
        if let app = children.first(where: { $0.pathExtension.lowercased() == "app" }) {
            return app
        }
        // Handle single nested wrapper directory
        for child in children {
            if let nested = try? fm.contentsOfDirectory(at: child, includingPropertiesForKeys: nil),
               let app = nested.first(where: { $0.pathExtension.lowercased() == "app" }) {
                return app
            }
        }
        return nil
    }

    /// Sends polite `SIGTERM` ONLY to processes whose executable path resides inside `appPath + "/"`.
    /// Never uses `SIGKILL` so unsaved work is never lost.
    public static func politelyTerminateApp(atPath appPath: String, waitSeconds: TimeInterval) -> Bool {
        let prefix = appPath.hasSuffix("/") ? appPath : appPath + "/"
        func matchingPIDs() -> [pid_t] {
            guard let output = BoundedCommandRunner.runText(
                executable: "/bin/ps",
                arguments: ["-Aeo", "pid=,comm="],
                timeoutSeconds: 2.0
            ) else {
                return []
            }
            var pids: [pid_t] = []
            for raw in output.split(whereSeparator: \.isNewline) {
                let trimmed = raw.trimmingCharacters(in: .whitespaces)
                let parts = trimmed.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
                guard parts.count == 2,
                      let pid = Int32(parts[0]),
                      pid > 0 else { continue }
                let comm = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                if comm.hasPrefix(prefix) {
                    pids.append(pid)
                }
            }
            return pids
        }

        let initial = matchingPIDs()
        if initial.isEmpty { return true }
        for pid in initial {
            _ = Darwin.kill(pid, SIGTERM)
        }
        let deadline = Date.now.addingTimeInterval(waitSeconds)
        while Date.now < deadline {
            Thread.sleep(forTimeInterval: 0.25)
            if matchingPIDs().isEmpty { return true }
        }
        return matchingPIDs().isEmpty
    }
}

// MARK: - Live Scanner & Executor Protocols (Cleanly Mockable for Unit Tests)

public protocol EnvironmentScanning: Sendable {
    func scanEnvironment(onProgress: @escaping @Sendable (_ fraction: Double, _ detail: String) -> Void) -> [EnvironmentSoftwareItem]
}

public protocol EnvironmentItemUpdating: Sendable {
    func update(item: EnvironmentSoftwareItem, silent: Bool) -> AtomicAppBundleInstaller.InstallResult
    func verifyInstalledVersion(for item: EnvironmentSoftwareItem) -> String?
}

public extension EnvironmentItemUpdating {
    func verifyInstalledVersion(for item: EnvironmentSoftwareItem) -> String? { nil }
}

public struct LiveEnvironmentScanner: EnvironmentScanning {
    private let homeDirectory: URL
    private let runningAppsProvider: any RunningAppBundleProviding
    private let cancellation: CommandCancellation?

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        runningAppsProvider: any RunningAppBundleProviding = ProcessBundleIdentifierProvider(),
        cancellation: CommandCancellation? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.runningAppsProvider = runningAppsProvider
        self.cancellation = cancellation
    }

    public func scanEnvironment(onProgress: @escaping @Sendable (_ fraction: Double, _ detail: String) -> Void) -> [EnvironmentSoftwareItem] {
        let searchDirs = CLIPathResolver.enrichedSearchDirectories(homeDirectory: homeDirectory)
        let pathEnv = searchDirs.joined(separator: ":")
        let brewPath = CLIPathResolver.findExecutable("brew", in: searchDirs)
        let runningBundleIDs = runningAppsProvider.activeBundleIdentifiers() ?? []

        onProgress(0.15, "扫描已安装 AI 应用…")
        let installedBrewCasks = fetchInstalledBrewCasks(brewPath: brewPath, pathEnv: pathEnv)
        var items: [EnvironmentSoftwareItem] = scanInstalledAIApps(
            installedBrewCasks: installedBrewCasks,
            runningBundleIDs: runningBundleIDs
        )
        if cancellation?.isCancelled == true { return [] }

        onProgress(0.45, "扫描 Homebrew 与 npm CLI…")
        var discoveredCLINames: Set<String> = []
        func recordCLIs(_ found: [EnvironmentSoftwareItem]) {
            for item in found {
                discoveredCLINames.insert(item.name.lowercased())
                discoveredCLINames.insert(EnvironmentUpdateAlgorithms.canonicalCLIName(fromPackage: item.name))
                items.append(item)
            }
        }

        if let brewPath {
            recordCLIs(scanHomebrewFormulae(brewPath: brewPath, pathEnv: pathEnv))
        }
        if let npmPath = CLIPathResolver.findExecutable("npm", in: searchDirs) {
            let npmBinDir = (npmPath as NSString).deletingLastPathComponent
            recordCLIs(scanNpmGlobalCLIs(npmPath: npmPath, binDir: npmBinDir, pathEnv: pathEnv))
        }
        if let pnpmPath = CLIPathResolver.findExecutable("pnpm", in: searchDirs) {
            let pnpmBinDir = (pnpmPath as NSString).deletingLastPathComponent
            recordCLIs(scanPnpmGlobalCLIs(pnpmPath: pnpmPath, binDir: pnpmBinDir, pathEnv: pathEnv))
        }
        if let bunPath = CLIPathResolver.findExecutable("bun", in: searchDirs) {
            let bunBinDir = (bunPath as NSString).deletingLastPathComponent
            recordCLIs(scanBunGlobalCLIs(bunPath: bunPath, binDir: bunBinDir))
        }
        if cancellation?.isCancelled == true { return [] }

        onProgress(0.75, "扫描 uv / pipx 与独立 CLI…")
        if let uvPath = CLIPathResolver.findExecutable("uv", in: searchDirs) {
            recordCLIs(scanUvToolCLIs(uvPath: uvPath, pathEnv: pathEnv))
        }
        if let pipxPath = CLIPathResolver.findExecutable("pipx", in: searchDirs) {
            recordCLIs(scanPipxCLIs(pipxPath: pipxPath, pathEnv: pathEnv))
        }

        items.append(contentsOf: scanStandaloneSelfUpdatingCLIs(
            searchDirs: searchDirs,
            pathEnv: pathEnv,
            alreadyManagedByPackageManager: discoveredCLINames
        ))

        onProgress(0.95, "整理版本状态…")
        return EnvironmentUpdateAlgorithms.sortItems(items)
    }

    // MARK: AI Desktop Apps Discovery & Feed Check

    private func fetchInstalledBrewCasks(brewPath: String?, pathEnv: String) -> Set<String> {
        guard let brewPath,
              let text = BoundedCommandRunner.run(
                  executable: brewPath,
                  arguments: ["list", "--cask"],
                  timeoutSeconds: 6.0,
                  extraEnvironment: ["PATH": pathEnv, "HOMEBREW_NO_AUTO_UPDATE": "1"],
                  cancellation: cancellation
              ).map({ String(decoding: $0, as: UTF8.self) }) else {
            return []
        }
        return Set(text.split(whereSeparator: \.isNewline).map { String($0).trimmingCharacters(in: .whitespaces).lowercased() })
    }

    private func scanInstalledAIApps(
        installedBrewCasks: Set<String>,
        runningBundleIDs: Set<String>
    ) -> [EnvironmentSoftwareItem] {
        let appDirs = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            homeDirectory.appendingPathComponent("Applications", isDirectory: true),
        ]
        var seenBundleIDs: Set<String> = []

        struct DiscoveredApp: Sendable {
            let appURL: URL
            let descriptor: AIDesktopAppDescriptor
            let bundleID: String?
            let dedupeKey: String
            let installedVer: String
            let isRunning: Bool
            let sparkleFeedURL: String?
        }

        var discovered: [DiscoveredApp] = []
        for dir in appDirs {
            guard let bundles = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for appURL in bundles where appURL.pathExtension.lowercased() == "app" {
                let infoURL = appURL.appendingPathComponent("Contents/Info.plist", isDirectory: false)
                guard let plistData = try? Data(contentsOf: infoURL),
                      let plist = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil) as? [String: Any] else {
                    continue
                }
                let bid = (plist["CFBundleIdentifier"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let descriptor = AIDesktopAppCatalog.match(bundleID: bid, appFileName: appURL.lastPathComponent) else {
                    continue
                }
                let dedupeKey = (bid ?? appURL.lastPathComponent).lowercased()
                guard seenBundleIDs.insert(dedupeKey).inserted else { continue }

                let rawVer = (plist["CFBundleShortVersionString"] as? String)
                    ?? (plist["CFBundleVersion"] as? String)
                    ?? "0.0.0"
                let installedVer = EnvironmentUpdateAlgorithms.normalizeVersion(rawVer)
                let isRunning = bid.map { runningBundleIDs.contains($0.lowercased()) } ?? false
                let sparkleFeed = plist["SUFeedURL"] as? String

                discovered.append(DiscoveredApp(
                    appURL: appURL,
                    descriptor: descriptor,
                    bundleID: bid,
                    dedupeKey: dedupeKey,
                    installedVer: installedVer,
                    isRunning: isRunning,
                    sparkleFeedURL: sparkleFeed
                ))
            }
        }

        guard !discovered.isEmpty else { return [] }
        let collector = LockedItemsBox()
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 6

        for entry in discovered {
            opQueue.addOperation {
                guard self.cancellation?.isCancelled != true else { return }
                let resolved = self.resolveAIAppUpdate(
                    appURL: entry.appURL,
                    sparkleFeedURL: entry.sparkleFeedURL,
                    descriptor: entry.descriptor,
                    installedVersion: entry.installedVer,
                    installedBrewCasks: installedBrewCasks
                )
                let hasUpdate = resolved.latestVersion.map {
                    EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: entry.installedVer, candidate: $0)
                } ?? false

                let built = EnvironmentSoftwareItem(
                    id: "app-\(entry.dedupeKey)",
                    name: entry.descriptor.displayName,
                    kind: .aiApp,
                    sourceLabel: "AI 应用",
                    installedVersion: entry.installedVer,
                    latestVersion: resolved.latestVersion,
                    bundleIdentifier: entry.bundleID,
                    installPath: entry.appURL.path,
                    updateSource: resolved.source,
                    status: hasUpdate ? .updateAvailable : .upToDate,
                    isRunning: entry.isRunning,
                    silentAutoUpdateEligible: true
                )
                collector.append(built)
            }
        }
        opQueue.waitUntilAllOperationsAreFinished()
        return collector.snapshot()
    }

    private func resolveAIAppUpdate(
        appURL: URL,
        sparkleFeedURL: String?,
        descriptor: AIDesktopAppDescriptor,
        installedVersion: String,
        installedBrewCasks: Set<String>
    ) -> (latestVersion: String?, source: EnvironmentUpdateSource) {
        func tryElectronYML() -> (String, EnvironmentUpdateSource)? {
            let ymlURL = appURL.appendingPathComponent("Contents/Resources/app-update.yml", isDirectory: false)
            guard let cfg = try? String(contentsOf: ymlURL, encoding: .utf8),
                  let feedURL = EnvironmentUpdateAlgorithms.parseElectronAppUpdateConfig(cfg),
                  let data = BoundedHTTPSClient.fetchData(urlString: feedURL, timeoutSeconds: 6.0),
                  let feedText = String(data: data, encoding: .utf8),
                  let rel = EnvironmentUpdateAlgorithms.parseElectronMacYML(feedText, baseURL: feedURL) else {
                return nil
            }
            return (rel.version, .directArchive(url: rel.downloadURL, sha256: nil, sha512Base64: rel.sha512Base64))
        }

        func tryHomebrewCaskAPI() -> (String, EnvironmentUpdateSource)? {
            guard let token = descriptor.homebrewCaskToken else { return nil }
            let apiURL = "https://formulae.brew.sh/api/cask/\(token).json"
            guard let data = BoundedHTTPSClient.fetchData(urlString: apiURL, timeoutSeconds: 6.0),
                  let rel = EnvironmentUpdateAlgorithms.parseHomebrewCaskJSON(data, preferArm64: true) else {
                return nil
            }
            if installedBrewCasks.contains(token.lowercased()) {
                return (rel.version, .homebrewCask(token: token))
            }
            return (rel.version, .directArchive(url: rel.downloadURL, sha256: rel.sha256, sha512Base64: nil))
        }

        func trySparkle() -> (String, EnvironmentUpdateSource)? {
            let feedURL = sparkleFeedURL ?? descriptor.fallbackSparkleURL
            guard let feedURL,
                  let parsedURL = URL(string: feedURL),
                  BoundedHTTPSClient.isSafeExternalHTTPSURL(parsedURL),
                  let data = BoundedHTTPSClient.fetchData(urlString: feedURL, timeoutSeconds: 6.0),
                  let xml = String(data: data, encoding: .utf8),
                  let rel = EnvironmentUpdateAlgorithms.parseSparkleAppcastXML(xml) else {
                return nil
            }
            return (rel.version, .directArchive(url: rel.downloadURL, sha256: nil, sha512Base64: nil))
        }

        if descriptor.preferAppUpdateYMLFirst {
            if let r = tryElectronYML() { return r }
            if let r = tryHomebrewCaskAPI() { return r }
            if let r = trySparkle() { return r }
        } else {
            if let r = tryHomebrewCaskAPI() { return r }
            if let r = tryElectronYML() { return r }
            if let r = trySparkle() { return r }
        }
        return (nil, .checkOnly)
    }

    // MARK: Local CLIs Discovery & Outdated Checks

    private func scanHomebrewFormulae(brewPath: String, pathEnv: String) -> [EnvironmentSoftwareItem] {
        let listEnv = ["PATH": pathEnv, "HOMEBREW_NO_AUTO_UPDATE": "1"]
        guard let listData = BoundedCommandRunner.run(
            executable: brewPath,
            arguments: ["list", "--formula", "--installed-on-request", "--versions"],
            timeoutSeconds: 8.0,
            extraEnvironment: listEnv,
            cancellation: cancellation
        ) else {
            return []
        }
        let installed = EnvironmentUpdateAlgorithms.parseHomebrewFormulaVersions(String(decoding: listData, as: UTF8.self))
        guard !installed.isEmpty else { return [] }

        var outdatedByName: [String: String] = [:]
        let outdatedEnv = ["PATH": pathEnv, "HOMEBREW_AUTO_UPDATE_SECS": "3600"]
        if let outRes = BoundedCommandRunner.runWithResult(
            executable: brewPath,
            arguments: ["outdated", "--formula", "--json=v2"],
            timeoutSeconds: 20.0,
            extraEnvironment: outdatedEnv,
            cancellation: cancellation
        ), !outRes.timedOut {
            for entry in EnvironmentUpdateAlgorithms.parseHomebrewOutdatedFormulaeJSON(outRes.stdout) {
                outdatedByName[entry.name] = entry.latest
            }
        }

        return installed.map { name, ver in
            let latest = outdatedByName[name]
            let hasUpdate = latest.map { EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: ver, candidate: $0) } ?? false
            return EnvironmentSoftwareItem(
                id: "brew-\(name)",
                name: name,
                kind: .cli,
                sourceLabel: "Homebrew",
                installedVersion: ver,
                latestVersion: latest ?? ver,
                updateSource: .homebrewFormula(name: name),
                status: hasUpdate ? .updateAvailable : .upToDate,
                silentAutoUpdateEligible: EnvironmentUpdateAlgorithms.isCuratedAICLI(name)
            )
        }
    }

    private func scanNpmGlobalCLIs(npmPath: String, binDir: String, pathEnv: String) -> [EnvironmentSoftwareItem] {
        let env = ["PATH": "\(binDir):\(pathEnv)"]
        guard let lsRes = BoundedCommandRunner.runWithResult(
            executable: npmPath,
            arguments: ["ls", "-g", "--depth=0", "--json"],
            timeoutSeconds: 10.0,
            extraEnvironment: env,
            cancellation: cancellation
        ), !lsRes.timedOut else {
            return []
        }
        let packages = EnvironmentUpdateAlgorithms.parseNpmGlobalListJSON(lsRes.stdout)
        guard !packages.isEmpty else { return [] }

        var outdatedMap: [String: (current: String, latest: String)] = [:]
        // Note: `npm outdated -g --json` intentionally exits with status 1 when outdated packages exist!
        if let outRes = BoundedCommandRunner.runWithResult(
            executable: npmPath,
            arguments: ["outdated", "-g", "--json"],
            timeoutSeconds: 18.0,
            extraEnvironment: env,
            cancellation: cancellation
        ), !outRes.timedOut {
            outdatedMap = EnvironmentUpdateAlgorithms.parseNpmOutdatedJSON(outRes.stdout)
        }

        return packages.map { pkg, ver in
            let candidate = outdatedMap[pkg]?.latest
            let hasUpdate = candidate.map { EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: ver, candidate: $0) } ?? false
            return EnvironmentSoftwareItem(
                id: "npm-\(pkg)",
                name: pkg,
                kind: .cli,
                sourceLabel: "npm",
                installedVersion: ver,
                latestVersion: candidate ?? ver,
                updateSource: .npmGlobal(package: pkg, npmExecutable: npmPath, binDir: binDir),
                status: hasUpdate ? .updateAvailable : .upToDate,
                silentAutoUpdateEligible: EnvironmentUpdateAlgorithms.isCuratedAICLI(pkg)
            )
        }
    }

    private func scanPnpmGlobalCLIs(pnpmPath: String, binDir: String, pathEnv: String) -> [EnvironmentSoftwareItem] {
        let env = ["PATH": "\(binDir):\(pathEnv)"]
        guard let lsRes = BoundedCommandRunner.runWithResult(
            executable: pnpmPath,
            arguments: ["ls", "-g", "--depth=0", "--json"],
            timeoutSeconds: 8.0,
            extraEnvironment: env,
            cancellation: cancellation
        ), !lsRes.timedOut,
              let arr = try? JSONSerialization.jsonObject(with: lsRes.stdout) as? [[String: Any]],
              let first = arr.first,
              let deps = first["dependencies"] as? [String: Any] else {
            return []
        }

        let pairs: [(String, String)] = deps.compactMap { pkg, rawVal in
            guard let meta = rawVal as? [String: Any],
                  let verRaw = meta["version"] as? String else { return nil }
            return (pkg, EnvironmentUpdateAlgorithms.normalizeVersion(verRaw))
        }
        guard !pairs.isEmpty else { return [] }

        let collector = LockedItemsBox()
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 6

        for (pkg, ver) in pairs {
            opQueue.addOperation {
                guard self.cancellation?.isCancelled != true else { return }
                let encoded = pkg.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? pkg
                var latest: String?
                if let data = BoundedHTTPSClient.fetchData(urlString: "https://registry.npmjs.org/\(encoded)/latest", timeoutSeconds: 5.0),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let l = obj["version"] as? String {
                    latest = EnvironmentUpdateAlgorithms.normalizeVersion(l)
                }
                let hasUpdate = latest.map { EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: ver, candidate: $0) } ?? false
                collector.append(EnvironmentSoftwareItem(
                    id: "pnpm-\(pkg)",
                    name: pkg,
                    kind: .cli,
                    sourceLabel: "pnpm",
                    installedVersion: ver,
                    latestVersion: latest ?? ver,
                    updateSource: .pnpmGlobal(package: pkg, pnpmExecutable: pnpmPath, binDir: binDir),
                    status: hasUpdate ? .updateAvailable : .upToDate,
                    silentAutoUpdateEligible: EnvironmentUpdateAlgorithms.isCuratedAICLI(pkg)
                ))
            }
        }
        opQueue.waitUntilAllOperationsAreFinished()
        return collector.snapshot()
    }

    private func scanBunGlobalCLIs(bunPath: String, binDir: String) -> [EnvironmentSoftwareItem] {
        let pkgURL = homeDirectory
            .appendingPathComponent(".bun/install/global/package.json", isDirectory: false)
        guard let data = try? Data(contentsOf: pkgURL) else { return [] }
        let packages = EnvironmentUpdateAlgorithms.parseBunGlobalPackageJSON(data)
        guard !packages.isEmpty else { return [] }

        let collector = LockedItemsBox()
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 6

        for (pkg, ver) in packages {
            opQueue.addOperation {
                guard self.cancellation?.isCancelled != true else { return }
                let encoded = pkg.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? pkg
                var latest: String?
                if let regData = BoundedHTTPSClient.fetchData(urlString: "https://registry.npmjs.org/\(encoded)/latest", timeoutSeconds: 5.0),
                   let obj = try? JSONSerialization.jsonObject(with: regData) as? [String: Any],
                   let l = obj["version"] as? String {
                    latest = EnvironmentUpdateAlgorithms.normalizeVersion(l)
                }
                let hasUpdate = latest.map { EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: ver, candidate: $0) } ?? false
                let built = EnvironmentSoftwareItem(
                    id: "bun-\(pkg)",
                    name: pkg,
                    kind: .cli,
                    sourceLabel: "bun",
                    installedVersion: ver,
                    latestVersion: latest ?? ver,
                    updateSource: .bunGlobal(package: pkg, bunExecutable: bunPath, binDir: binDir),
                    status: hasUpdate ? .updateAvailable : .upToDate,
                    silentAutoUpdateEligible: EnvironmentUpdateAlgorithms.isCuratedAICLI(pkg)
                )
                collector.append(built)
            }
        }
        opQueue.waitUntilAllOperationsAreFinished()
        return collector.snapshot()
    }

    private func scanUvToolCLIs(uvPath: String, pathEnv: String) -> [EnvironmentSoftwareItem] {
        guard let data = BoundedCommandRunner.run(
            executable: uvPath,
            arguments: ["tool", "list"],
            timeoutSeconds: 6.0,
            extraEnvironment: ["PATH": pathEnv],
            cancellation: cancellation
        ) else {
            return []
        }
        let tools = EnvironmentUpdateAlgorithms.parseUvToolList(String(decoding: data, as: UTF8.self))
        guard !tools.isEmpty else { return [] }

        let collector = LockedItemsBox()
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 6

        for (pkg, ver) in tools {
            opQueue.addOperation {
                guard self.cancellation?.isCancelled != true else { return }
                let encoded = pkg.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? pkg
                let latest = BoundedHTTPSClient.fetchData(urlString: "https://pypi.org/pypi/\(encoded)/json", timeoutSeconds: 5.0)
                    .flatMap(EnvironmentUpdateAlgorithms.parsePyPILatestVersion)
                let hasUpdate = latest.map { EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: ver, candidate: $0) } ?? false
                collector.append(EnvironmentSoftwareItem(
                    id: "uvtool-\(pkg)",
                    name: pkg,
                    kind: .cli,
                    sourceLabel: "uv",
                    installedVersion: ver,
                    latestVersion: latest ?? ver,
                    updateSource: .uvTool(package: pkg, uvExecutable: uvPath),
                    status: hasUpdate ? .updateAvailable : .upToDate,
                    silentAutoUpdateEligible: EnvironmentUpdateAlgorithms.isCuratedAICLI(pkg)
                ))
            }
        }
        opQueue.waitUntilAllOperationsAreFinished()
        return collector.snapshot()
    }

    private func scanPipxCLIs(pipxPath: String, pathEnv: String) -> [EnvironmentSoftwareItem] {
        guard let data = BoundedCommandRunner.run(
            executable: pipxPath,
            arguments: ["list", "--json"],
            timeoutSeconds: 6.0,
            extraEnvironment: ["PATH": pathEnv],
            cancellation: cancellation
        ) else {
            return []
        }
        let tools = EnvironmentUpdateAlgorithms.parsePipxListJSON(data)
        guard !tools.isEmpty else { return [] }

        let collector = LockedItemsBox()
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 6

        for (pkg, ver) in tools {
            opQueue.addOperation {
                guard self.cancellation?.isCancelled != true else { return }
                let encoded = pkg.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? pkg
                let latest = BoundedHTTPSClient.fetchData(urlString: "https://pypi.org/pypi/\(encoded)/json", timeoutSeconds: 5.0)
                    .flatMap(EnvironmentUpdateAlgorithms.parsePyPILatestVersion)
                let hasUpdate = latest.map { EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: ver, candidate: $0) } ?? false
                collector.append(EnvironmentSoftwareItem(
                    id: "pipx-\(pkg)",
                    name: pkg,
                    kind: .cli,
                    sourceLabel: "pipx",
                    installedVersion: ver,
                    latestVersion: latest ?? ver,
                    updateSource: .pipxTool(package: pkg, pipxExecutable: pipxPath),
                    status: hasUpdate ? .updateAvailable : .upToDate,
                    silentAutoUpdateEligible: EnvironmentUpdateAlgorithms.isCuratedAICLI(pkg)
                ))
            }
        }
        opQueue.waitUntilAllOperationsAreFinished()
        return collector.snapshot()
    }

    private func scanStandaloneSelfUpdatingCLIs(
        searchDirs: [String],
        pathEnv: String,
        alreadyManagedByPackageManager: Set<String>
    ) -> [EnvironmentSoftwareItem] {
        struct StandaloneSpec {
            let name: String
            let binary: String
            let versionArgs: [String]
            let upgradeArgs: [String]
            let githubRepo: String?
            let npmPackage: String?
            let isAICLI: Bool
        }

        let specs: [StandaloneSpec] = [
            StandaloneSpec(name: "opencode", binary: "opencode", versionArgs: ["--version"], upgradeArgs: ["upgrade"], githubRepo: "anomalyco/opencode", npmPackage: nil, isAICLI: true),
            StandaloneSpec(name: "uv", binary: "uv", versionArgs: ["--version"], upgradeArgs: ["self", "update"], githubRepo: "astral-sh/uv", npmPackage: nil, isAICLI: true),
            StandaloneSpec(name: "claude", binary: "claude", versionArgs: ["--version"], upgradeArgs: ["update"], githubRepo: nil, npmPackage: "@anthropic-ai/claude-code", isAICLI: true),
            StandaloneSpec(name: "mole", binary: "mo", versionArgs: ["--version"], upgradeArgs: ["update"], githubRepo: "tw93/Mole", npmPackage: nil, isAICLI: true),
            StandaloneSpec(name: "bun", binary: "bun", versionArgs: ["--version"], upgradeArgs: ["upgrade"], githubRepo: "oven-sh/bun", npmPackage: nil, isAICLI: false),
            StandaloneSpec(name: "deno", binary: "deno", versionArgs: ["--version"], upgradeArgs: ["upgrade"], githubRepo: "denoland/deno", npmPackage: nil, isAICLI: false),
        ]

        let collector = LockedItemsBox()
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 6

        for spec in specs {
            if alreadyManagedByPackageManager.contains(spec.name) || alreadyManagedByPackageManager.contains(spec.binary) {
                continue
            }
            guard let binPath = CLIPathResolver.findExecutable(spec.binary, in: searchDirs) else { continue }
            // Skip package-manager-owned binaries (already covered by Homebrew/npm/pnpm/bun/uv/pipx)
            let resolvedPath = URL(fileURLWithPath: binPath).resolvingSymlinksInPath().path
            if resolvedPath.contains("/Cellar/")
                || resolvedPath.contains("/node_modules/")
                || resolvedPath.contains("/pnpm/")
                || resolvedPath.contains("/.bun/install/global/")
                || resolvedPath.contains("/uv/tools/")
                || resolvedPath.contains("/pipx/venvs/") {
                continue
            }

            opQueue.addOperation {
                guard self.cancellation?.isCancelled != true else { return }
                guard let verRes = BoundedCommandRunner.runWithResult(
                    executable: binPath,
                    arguments: spec.versionArgs,
                    timeoutSeconds: 4.0,
                    extraEnvironment: ["PATH": pathEnv],
                    cancellation: self.cancellation
                ), !verRes.timedOut,
                      let installedVer = EnvironmentUpdateAlgorithms.extractVersionToken(from: verRes.stdoutText) else {
                    return
                }

                var latest: String?
                if let repo = spec.githubRepo {
                    // Prefer zero-rate-limit GitHub `/releases/latest` 302 Location header; fallback to REST API.
                    latest = BoundedHTTPSClient.fetchGitHubLatestTagViaRedirect(repo: repo, timeoutSeconds: 6.0)
                        ?? BoundedHTTPSClient.fetchData(urlString: "https://api.github.com/repos/\(repo)/releases/latest", timeoutSeconds: 6.0)
                            .flatMap(EnvironmentUpdateAlgorithms.parseGitHubReleaseTag)
                } else if let npmPkg = spec.npmPackage {
                    let enc = npmPkg.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? npmPkg
                    if let data = BoundedHTTPSClient.fetchData(urlString: "https://registry.npmjs.org/\(enc)/latest", timeoutSeconds: 5.0),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let l = obj["version"] as? String {
                        latest = EnvironmentUpdateAlgorithms.normalizeVersion(l)
                    }
                }

                let hasUpdate = latest.map { EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: installedVer, candidate: $0) } ?? false
                let built = EnvironmentSoftwareItem(
                    id: "cli-\(spec.name)",
                    name: spec.name,
                    kind: .cli,
                    sourceLabel: "CLI",
                    installedVersion: installedVer,
                    latestVersion: latest ?? installedVer,
                    installPath: binPath,
                    updateSource: .standaloneCLI(
                        executablePath: binPath,
                        upgradeArgs: spec.upgradeArgs,
                        extraPathDir: (binPath as NSString).deletingLastPathComponent
                    ),
                    status: hasUpdate ? .updateAvailable : .upToDate,
                    silentAutoUpdateEligible: spec.isAICLI
                )
                collector.append(built)
            }
        }
        opQueue.waitUntilAllOperationsAreFinished()
        return collector.snapshot()
    }
}

private final class LockedItemsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [EnvironmentSoftwareItem] = []

    func append(_ item: EnvironmentSoftwareItem) {
        lock.withLock { storage.append(item) }
    }

    func snapshot() -> [EnvironmentSoftwareItem] {
        lock.withLock { storage }
    }
}

public struct LiveEnvironmentItemUpdater: EnvironmentItemUpdating {
    private let homeDirectory: URL
    private let runningAppsProvider: any RunningAppBundleProviding
    private let cancellation: CommandCancellation?

    public init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        runningAppsProvider: any RunningAppBundleProviding = ProcessBundleIdentifierProvider(),
        cancellation: CommandCancellation? = nil
    ) {
        self.homeDirectory = homeDirectory
        self.runningAppsProvider = runningAppsProvider
        self.cancellation = cancellation
    }

    public func verifyInstalledVersion(for item: EnvironmentSoftwareItem) -> String? {
        if item.kind == .aiApp, let installPath = item.installPath {
            let infoURL = URL(fileURLWithPath: installPath).appendingPathComponent("Contents/Info.plist", isDirectory: false)
            guard let data = try? Data(contentsOf: infoURL),
                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let raw = (plist["CFBundleShortVersionString"] as? String) ?? (plist["CFBundleVersion"] as? String) else {
                return nil
            }
            let ver = EnvironmentUpdateAlgorithms.normalizeVersion(raw)
            return ver.isEmpty ? nil : ver
        }
        if case let .standaloneCLI(executablePath, _, extraPathDir) = item.updateSource {
            let searchDirs = CLIPathResolver.enrichedSearchDirectories(homeDirectory: homeDirectory)
            let pathEnv = extraPathDir.map { "\($0):\(searchDirs.joined(separator: ":"))" } ?? searchDirs.joined(separator: ":")
            if let res = BoundedCommandRunner.runWithResult(
                executable: executablePath,
                arguments: ["--version"],
                timeoutSeconds: 4.0,
                extraEnvironment: ["PATH": pathEnv],
                cancellation: cancellation
            ), !res.timedOut {
                return EnvironmentUpdateAlgorithms.extractVersionToken(from: res.stdoutText)
            }
        }
        return nil
    }

    public func update(item: EnvironmentSoftwareItem, silent: Bool) -> AtomicAppBundleInstaller.InstallResult {
        let searchDirs = CLIPathResolver.enrichedSearchDirectories(homeDirectory: homeDirectory)
        let pathEnv = searchDirs.joined(separator: ":")

        switch item.updateSource {
        case let .directArchive(url, sha256, sha512Base64):
            guard let installPath = item.installPath,
                  let bundleID = item.bundleIdentifier else {
                return .failed("缺少应用路径或 Bundle ID")
            }
            return AtomicAppBundleInstaller.downloadAndInstall(
                downloadURL: url,
                sha256: sha256,
                sha512Base64: sha512Base64,
                targetAppURL: URL(fileURLWithPath: installPath),
                expectedBundleID: bundleID,
                appName: item.name,
                silent: silent,
                runningBundleIDsProvider: runningAppsProvider,
                cancellation: cancellation
            )

        case let .homebrewCask(token):
            let isRunning = item.bundleIdentifier.map {
                (runningAppsProvider.activeBundleIdentifiers() ?? []).contains($0.lowercased())
            } ?? false
            if isRunning {
                if silent {
                    return .deferredRunning
                }
                if let installPath = item.installPath,
                   !AtomicAppBundleInstaller.politelyTerminateApp(atPath: installPath, waitSeconds: 3.5) {
                    return .failed("请先退出 \(item.name) 后重试")
                }
            }
            guard let brewPath = CLIPathResolver.findExecutable("brew", in: searchDirs) else {
                return .failed("未找到 Homebrew")
            }
            let ok = BoundedCommandRunner.run(
                executable: brewPath,
                arguments: ["upgrade", "--cask", token],
                timeoutSeconds: 180.0,
                extraEnvironment: ["PATH": pathEnv, "HOMEBREW_AUTO_UPDATE_SECS": "300"],
                cancellation: cancellation
            ) != nil
            return ok ? .installed : .failed("brew upgrade --cask 失败")

        case let .homebrewFormula(name):
            guard let brewPath = CLIPathResolver.findExecutable("brew", in: searchDirs) else {
                return .failed("未找到 Homebrew")
            }
            let ok = BoundedCommandRunner.run(
                executable: brewPath,
                arguments: ["upgrade", name],
                timeoutSeconds: 180.0,
                extraEnvironment: ["PATH": pathEnv, "HOMEBREW_AUTO_UPDATE_SECS": "300"],
                cancellation: cancellation
            ) != nil
            return ok ? .installed : .failed("brew upgrade 失败")

        case let .npmGlobal(package, npmExecutable, binDir):
            let targetSpec = item.latestVersion.map { "\(package)@\($0)" } ?? "\(package)@latest"
            let ok = BoundedCommandRunner.run(
                executable: npmExecutable,
                arguments: ["install", "-g", targetSpec],
                timeoutSeconds: 120.0,
                extraEnvironment: ["PATH": "\(binDir):\(pathEnv)"],
                cancellation: cancellation
            ) != nil
            return ok ? .installed : .failed("npm 更新失败")

        case let .pnpmGlobal(package, pnpmExecutable, binDir):
            let targetSpec = item.latestVersion.map { "\(package)@\($0)" } ?? "\(package)@latest"
            let ok = BoundedCommandRunner.run(
                executable: pnpmExecutable,
                arguments: ["add", "-g", targetSpec],
                timeoutSeconds: 120.0,
                extraEnvironment: ["PATH": "\(binDir):\(pathEnv)"],
                cancellation: cancellation
            ) != nil
            return ok ? .installed : .failed("pnpm 更新失败")

        case let .bunGlobal(package, bunExecutable, binDir):
            let targetSpec = item.latestVersion.map { "\(package)@\($0)" } ?? "\(package)@latest"
            let ok = BoundedCommandRunner.run(
                executable: bunExecutable,
                arguments: ["add", "-g", targetSpec],
                timeoutSeconds: 120.0,
                extraEnvironment: ["PATH": "\(binDir):\(pathEnv)"],
                cancellation: cancellation
            ) != nil
            return ok ? .installed : .failed("bun 更新失败")

        case let .uvTool(package, uvExecutable):
            let ok = BoundedCommandRunner.run(
                executable: uvExecutable,
                arguments: ["tool", "upgrade", package],
                timeoutSeconds: 120.0,
                extraEnvironment: ["PATH": pathEnv],
                cancellation: cancellation
            ) != nil
            return ok ? .installed : .failed("uv tool upgrade 失败")

        case let .pipxTool(package, pipxExecutable):
            let ok = BoundedCommandRunner.run(
                executable: pipxExecutable,
                arguments: ["upgrade", package],
                timeoutSeconds: 120.0,
                extraEnvironment: ["PATH": pathEnv],
                cancellation: cancellation
            ) != nil
            return ok ? .installed : .failed("pipx upgrade 失败")

        case let .standaloneCLI(executablePath, upgradeArgs, extraPathDir):
            let combinedPath = extraPathDir.map { "\($0):\(pathEnv)" } ?? pathEnv
            let ok = BoundedCommandRunner.run(
                executable: executablePath,
                arguments: upgradeArgs,
                timeoutSeconds: 120.0,
                extraEnvironment: ["PATH": combinedPath],
                cancellation: cancellation
            ) != nil
            return ok ? .installed : .failed("\(item.name) 自更新失败")

        case .checkOnly:
            return .failed("暂不支持自动覆盖，请在应用内更新")
        }
    }
}

// MARK: - Persistent Update History & Coordinator

public struct EnvironmentUpdateHistoryRecord: Codable, Sendable, Equatable {
    public var lastCheckedAt: Date?
    public var totalSilentUpdates: Int
    public var lastSilentSummary: EnvironmentUpdateSummary?

    public init(
        lastCheckedAt: Date? = nil,
        totalSilentUpdates: Int = 0,
        lastSilentSummary: EnvironmentUpdateSummary? = nil
    ) {
        self.lastCheckedAt = lastCheckedAt
        self.totalSilentUpdates = totalSilentUpdates
        self.lastSilentSummary = lastSilentSummary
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
        lock.withLock {
            historyFileURL = target
            if let data = try? Data(contentsOf: target) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                if let loaded = try? decoder.decode(EnvironmentUpdateHistoryRecord.self, from: data) {
                    history = loaded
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
            guard !self.lock.withLock({ self.isCancelled }) else {
                self.lock.withLock { self.phase = .idle }
                return
            }

            let checkedAt = Date.now
            self.lock.withLock {
                // Preserve `.updated` badge for items that already match latest version from earlier in the session
                let recentlyUpdatedIDs = Set(self.items.filter { $0.status == .updated }.map(\.id))
                self.items = EnvironmentUpdateAlgorithms.sortItems(scanned.map { item in
                    var copy = item
                    if copy.status == .upToDate && recentlyUpdatedIDs.contains(copy.id) {
                        copy.status = .updated
                    }
                    return copy
                })
                self.history.lastCheckedAt = checkedAt
                self.phase = .idle
            }
            self.persistHistory()
            onStateChange(self.currentState(now: checkedAt))

            if silentAutoUpdateAfterCheck {
                // Safety guardrail: unattended background silent updates ONLY run on AI apps & curated AI CLIs
                // (never general system Homebrew/npm/uv/pipx infrastructure or breaking major SemVer jumps).
                let silentTargets = self.lock.withLock {
                    self.items.filter { $0.canSilentAutoUpdate }
                }
                if !silentTargets.isEmpty {
                    self.runUpdateBatch(
                        targetIDs: silentTargets.map(\.id),
                        silent: true,
                        onStateChange: onStateChange,
                        onCompleted: onSilentCompleted
                    )
                }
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
            let cancelled = self.lock.withLock { () -> Bool in
                self.isBackgroundChecking = false
                return self.isCancelled
            }
            guard !cancelled else { return }
            // Avoid overwriting cached software inventory or timestamp when offline/failed scan yields empty results.
            guard !scanned.isEmpty else { return }

            let checkedAt = Date.now
            self.lock.withLock {
                let recentlyUpdatedIDs = Set(self.items.filter { $0.status == .updated }.map(\.id))
                self.items = EnvironmentUpdateAlgorithms.sortItems(scanned.map { item in
                    var copy = item
                    if copy.status == .upToDate && recentlyUpdatedIDs.contains(copy.id) {
                        copy.status = .updated
                    }
                    return copy
                })
                self.history.lastCheckedAt = checkedAt
            }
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

        for (index, itemID) in targetIDs.enumerated() {
            if lock.withLock({ isCancelled }) {
                lock.withLock { phase = .idle }
                return
            }

            let stepStart = Date.now
            let itemOpt: EnvironmentSoftwareItem? = lock.withLock {
                guard let idx = items.firstIndex(where: { $0.id == itemID }) else { return nil }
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
                return items[idx]
            }
            guard let item = itemOpt else { continue }
            onStateChange(currentState(now: .now))

            let result = itemUpdater.update(item: item, silent: silent)
            let verifiedVersion: String? = result == .installed
                ? itemUpdater.verifyInstalledVersion(for: item)
                : nil

            lock.withLock {
                if let idx = items.firstIndex(where: { $0.id == itemID }) {
                    switch result {
                    case .installed:
                        if let verified = verifiedVersion, !verified.isEmpty {
                            items[idx].installedVersion = verified
                        } else if let latest = items[idx].latestVersion, !latest.isEmpty {
                            items[idx].installedVersion = latest
                        }
                        items[idx].status = .updated
                        items[idx].updatedAt = Date.now
                        updatedCount += 1
                        updatedNames.append(items[idx].name)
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
        if silent && updatedCount > 0 {
            persistHistory()
        }

        onStateChange(currentState(now: finishedAt))
        onCompleted(summary)
    }

    private func persistHistory() {
        let (record, url) = lock.withLock { (history, historyFileURL) }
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
