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
        appendIfDir("\(home)/.deno/bin")
        appendIfDir("\(home)/Library/pnpm")
        appendIfDir("\(home)/.local/share/pnpm")
        appendIfDir("\(home)/.npm-global/bin")
        appendIfDir("\(home)/.volta/bin")
        appendIfDir("\(home)/Library/Application Support/fnm/aliases/default/bin")
        appendIfDir("\(home)/.local/share/fnm/aliases/default/bin")
        appendIfDir("\(home)/.fnm/aliases/default/bin")
        appendIfDir("\(home)/.local/share/mise/shims")
        appendIfDir("\(home)/.mise/shims")
        appendIfDir("\(home)/.asdf/shims")
        appendIfDir("\(home)/.pyenv/shims")
        appendIfDir("\(home)/.cargo/bin")
        appendIfDir("\(home)/go/bin")
        appendIfDir("\(home)/.orbstack/bin")
        appendIfDir("/Applications/Docker.app/Contents/Resources/bin")
        appendIfDir("\(home)/miniforge3/bin")
        appendIfDir("\(home)/miniconda3/bin")
        appendIfDir("\(home)/anaconda3/bin")
        appendIfDir("/opt/homebrew/Caskroom/miniconda/base/bin")
        appendIfDir("\(home)/.nix-profile/bin")
        appendIfDir("/nix/var/nix/profiles/default/bin")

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

// MARK: - Curated AI Desktop App Catalog (Backed by Unified `AIEcosystemCatalog`)

public enum AIDesktopAppCatalog {
    public static var descriptors: [AIDesktopAppDescriptor] {
        AIEcosystemCatalog.desktopApps
    }

    public static func match(bundleID: String?, appFileName: String) -> AIDesktopAppDescriptor? {
        AIEcosystemCatalog.matchDesktopApp(bundleID: bundleID, appFileName: appFileName)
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
            if isAppManagementPermissionDenied(error, targetAppURL: targetAppURL) {
                return .failed("缺少 macOS「App 管理」权限：请在「系统设置 → 隐私与安全性 → App 管理」中开启 AI Bro 后重试")
            }
            return .failed("无法准备临时应用副本，已取消替换")
        }

        do {
            try fm.moveItem(at: targetAppURL, to: backupURL)
        } catch {
            try? fm.removeItem(at: stagedInParentURL)
            if isAppManagementPermissionDenied(error, targetAppURL: targetAppURL) {
                return .failed("缺少 macOS「App 管理」权限：请在「系统设置 → 隐私与安全性 → App 管理」中开启 AI Bro 后重试")
            }
            return .failed("无法备份现有应用，已取消替换")
        }

        do {
            try fm.moveItem(at: stagedInParentURL, to: targetAppURL)
        } catch {
            // Instant rollback on rename failure
            try? fm.removeItem(at: stagedInParentURL)
            try? fm.removeItem(at: targetAppURL)
            try? fm.moveItem(at: backupURL, to: targetAppURL)
            if isAppManagementPermissionDenied(error, targetAppURL: targetAppURL) {
                return .failed("缺少 macOS「App 管理」权限：请在「系统设置 → 隐私与安全性 → App 管理」中开启 AI Bro 后重试")
            }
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

    /// Detects macOS 13+ App Management TCC rejection (`EPERM` / `NSFileWriteNoPermissionError`)
    /// when modifying another signed `.app` bundle under `/Applications` or `~/Applications`.
    public static func isAppManagementPermissionDenied(_ error: Error, targetAppURL: URL) -> Bool {
        let normalizedPath = targetAppURL.standardizedFileURL.path
        let isApplicationsBundle = normalizedPath.hasPrefix("/Applications/")
            || normalizedPath.contains("/Applications/")
        guard isApplicationsBundle else { return false }
        return hasPermissionDeniedCode(error as NSError)
    }

    private static func hasPermissionDeniedCode(_ nsError: NSError) -> Bool {
        if nsError.domain == NSPOSIXErrorDomain && (nsError.code == Int(EPERM) || nsError.code == Int(EACCES)) {
            return true
        }
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileWriteNoPermissionError {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
            return hasPermissionDeniedCode(underlying)
        }
        return false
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

