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

    /// These feeds use HTTPS DNS names. Do not resolve IP literals, local aliases or userinfo.
    public static func isSafeExternalHTTPSURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.user == nil, url.password == nil,
              let host = url.host?.lowercased(), host.utf8.count <= 253,
              !host.hasSuffix(".local"), !host.hasSuffix(".localhost"),
              !host.hasSuffix(".internal"), !host.hasSuffix(".home.arpa") else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2, let suffix = labels.last, suffix.contains(where: \.isLetter),
              !suffix.hasPrefix("0x") else { return false }
        return labels.allSatisfy { label in
            (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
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

    struct BundleSnapshot: Equatable {
        let device: UInt64
        let inode: UInt64
        let version: String
        let info: Data
    }

    static func snapshot(at app: URL, expectedID: String) -> BundleSnapshot? {
        let fm = FileManager.default
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let url = contents.appendingPathComponent("Info.plist")
        guard !expectedID.isEmpty, app.pathExtension.lowercased() == "app",
              let root = try? fm.attributesOfItem(atPath: app.path),
              root[.type] as? FileAttributeType == .typeDirectory,
              let device = root[.systemNumber] as? NSNumber,
              let inode = root[.systemFileNumber] as? NSNumber,
              (try? fm.attributesOfItem(atPath: contents.path)[.type] as? FileAttributeType) == .typeDirectory,
              let attrs = try? fm.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular,
              let size = attrs[.size] as? NSNumber, size.intValue <= 4 * 1_024 * 1_024,
              let data = try? Data(contentsOf: url),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              let id = plist["CFBundleIdentifier"] as? String, id.lowercased() == expectedID.lowercased(),
              let version = EnvironmentUpdateAlgorithms.measuredVersion(
                (plist["CFBundleShortVersionString"] as? String) ?? (plist["CFBundleVersion"] as? String)
              ) else { return nil }
        return BundleSnapshot(device: device.uint64Value, inode: inode.uint64Value, version: version, info: data)
    }

    /// Verify the exact same-volume copy that will be exchanged. No delete-then-restore window.
    public static func atomicReplaceApp(
        stagedAppURL: URL,
        targetAppURL: URL,
        expectedBundleID: String,
        verifyCodesign: Bool = true,
        teamIdentifierProvider: ((URL) -> String?)? = nil,
        digestVerified: Bool = false,
        currentVersion: String? = nil,
        targetVersion: String? = nil,
        finalPreflight: (() -> InstallResult?)? = nil
    ) -> InstallResult {
        let fm = FileManager.default
        let parent = targetAppURL.deletingLastPathComponent()
        guard let original = snapshot(at: targetAppURL, expectedID: expectedBundleID),
              currentVersion.map({ EnvironmentUpdateAlgorithms.normalizeVersion($0) == original.version }) ?? true
        else { return .failed("软件已变化，请重新检查") }
        guard let source = snapshot(at: stagedAppURL, expectedID: expectedBundleID) else {
            return .failed("安装包 Bundle ID 不匹配，已中止替换")
        }
        guard EnvironmentUpdateAlgorithms.verifiedUpgrade(from: original.version,
                target: targetVersion ?? source.version, measured: source.version) != nil else {
            return .failed("未能确认新版本")
        }
        guard fm.isWritableFile(atPath: targetAppURL.path), fm.isWritableFile(atPath: parent.path) else {
            return .failed("应用目录无写入权限")
        }

        let workspace = parent.appendingPathComponent(".aibro-update-\(UUID().uuidString)", isDirectory: true)
        let next = workspace.appendingPathComponent(targetAppURL.lastPathComponent, isDirectory: true)
        let denied = "缺少 macOS「App 管理」权限：请在「系统设置 → 隐私与安全性 → App 管理」中开启 AI Bro 后重试"
        var ownsWorkspace = false
        defer { if ownsWorkspace { try? fm.removeItem(at: workspace) } }
        do {
            try fm.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            ownsWorkspace = true
            try fm.copyItem(at: stagedAppURL, to: next)
        } catch {
            return .failed(isAppManagementPermissionDenied(error, targetAppURL: targetAppURL)
                ? denied : "无法准备临时应用副本，已取消替换")
        }
        guard let prepared = snapshot(at: next, expectedID: expectedBundleID), prepared.info == source.info else {
            return .failed("软件已变化，请重新检查")
        }
        if verifyCodesign, BoundedCommandRunner.run(
            executable: "/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", next.path],
            timeoutSeconds: 20
        ) == nil { return .failed("代码签名校验失败，已中止替换") }
        if verifyCodesign || teamIdentifierProvider != nil {
            let reader = teamIdentifierProvider ?? readCodesignTeamIdentifier(appURL:)
            if let team = reader(targetAppURL), !team.isEmpty {
                guard reader(next) == team else { return .failed("开发者签名主体不匹配，已中止替换") }
            } else if !digestVerified && !notarizationPassed(next) {
                return .failed("无法验证发布方：安装包未通过 Gatekeeper 校验且缺少校验和，已中止替换")
            }
        }
        if let blocked = finalPreflight?() { return blocked }
        guard snapshot(at: targetAppURL, expectedID: expectedBundleID) == original,
              snapshot(at: next, expectedID: expectedBundleID) == prepared else {
            return .failed("软件已变化，请重新检查")
        }

        func exchange() -> Bool {
            renamex_np(next.path, targetAppURL.path, UInt32(RENAME_SWAP)) == 0
        }
        guard exchange() else {
            return .failed(errno == EPERM || errno == EACCES ? denied : "无法替换应用")
        }
        // In doubt, retain the old bundle in the private workspace. Never delete an unknown replacement.
        ownsWorkspace = false
        let visible = snapshot(at: targetAppURL, expectedID: expectedBundleID)
        let previous = snapshot(at: next, expectedID: expectedBundleID)
        guard visible == prepared, previous == original else {
            if visible == prepared, exchange(), snapshot(at: next, expectedID: expectedBundleID) == prepared {
                ownsWorkspace = true
            }
            return .failed("软件已变化，请重新检查")
        }
        ownsWorkspace = true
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
        currentVersion: String? = nil,
        targetVersion: String? = nil,
        cancellation: CommandCancellation? = nil
    ) -> InstallResult {
        let lowerBundleID = expectedBundleID.lowercased()
        guard let initial = runningBundleIDsProvider.activeBundleIdentifiers() else {
            return silent ? .deferredRunning : .failed("无法确认应用已退出")
        }
        if silent && initial.contains(lowerBundleID) { return .deferredRunning }
        guard cancellation?.isCancelled != true,
              let original = snapshot(at: targetAppURL, expectedID: expectedBundleID) else {
            return .failed("软件已变化，请重新检查")
        }
        func preflight() -> InstallResult? {
            guard cancellation?.isCancelled != true,
                  snapshot(at: targetAppURL, expectedID: expectedBundleID) == original else {
                return .failed("软件已变化，请重新检查")
            }
            return ensureNotRunning(id: lowerBundleID, path: targetAppURL.path, name: appName,
                                    silent: silent, provider: runningBundleIDsProvider)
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
                arguments: ["attach", "-nobrowse", "-readonly", "-mountpoint", mountDir.path, archiveFile.path],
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
                digestVerified: digestVerified,
                currentVersion: currentVersion,
                targetVersion: targetVersion,
                finalPreflight: preflight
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
                digestVerified: digestVerified,
                currentVersion: currentVersion,
                targetVersion: targetVersion,
                finalPreflight: preflight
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

    static func ensureNotRunning(id: String, path: String, name: String, silent: Bool,
                                 provider: any RunningAppBundleProviding) -> InstallResult? {
        guard let running = provider.activeBundleIdentifiers() else {
            return silent ? .deferredRunning : .failed("无法确认应用已退出")
        }
        guard running.contains(id.lowercased()) else { return nil }
        if silent { return .deferredRunning }
        guard politelyTerminateApp(atPath: path, waitSeconds: 3.5),
              provider.activeBundleIdentifiers()?.contains(id.lowercased()) == false else {
            return .failed("请先退出 \(name) 后重试")
        }
        return nil
    }

    /// Recheck the executable before sending SIGTERM. An unreadable process list cannot prove exit.
    public static func politelyTerminateApp(atPath appPath: String, waitSeconds: TimeInterval) -> Bool {
        guard appPath.hasPrefix("/"), appPath.hasSuffix(".app") else { return false }
        let prefix = appPath + "/"
        func matchingPIDs() -> [pid_t]? {
            guard let output = BoundedCommandRunner.runText(
                executable: "/bin/ps", arguments: ["-Aeo", "pid=,comm="], timeoutSeconds: 2.0
            ), !output.isEmpty else { return nil }
            return output.split(whereSeparator: \.isNewline).compactMap { row in
                let parts = row.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                guard parts.count == 2, let pid = Int32(parts[0]), pid > 1,
                      parts[1].trimmingCharacters(in: .whitespaces).hasPrefix(prefix) else { return nil }
                return pid
            }
        }
        guard let initial = matchingPIDs() else { return false }
        if initial.isEmpty { return true }
        for pid in initial {
            var path = [CChar](repeating: 0, count: 4096)
            let n = path.withUnsafeMutableBytes { proc_pidpath(pid, $0.baseAddress!, UInt32($0.count)) }
            guard n > 0, String(decoding: path.prefix(Int(n)).map { UInt8(bitPattern: $0) }, as: UTF8.self).hasPrefix(prefix),
                  Darwin.kill(pid, SIGTERM) == 0 else { return false }
        }
        let deadline = DispatchTime.now() + waitSeconds
        repeat {
            Thread.sleep(forTimeInterval: 0.25)
            guard let remaining = matchingPIDs() else { return false }
            if remaining.isEmpty { return true }
        } while DispatchTime.now() < deadline
        return false
    }
}
