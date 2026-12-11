import CryptoKit
import Darwin
import Foundation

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

        onProgress(0.75, "扫描 uv / pipx / cargo 与独立 CLI…")
        if let uvPath = CLIPathResolver.findExecutable("uv", in: searchDirs) {
            recordCLIs(scanUvToolCLIs(uvPath: uvPath, pathEnv: pathEnv))
        }
        if let pipxPath = CLIPathResolver.findExecutable("pipx", in: searchDirs) {
            recordCLIs(scanPipxCLIs(pipxPath: pipxPath, pathEnv: pathEnv))
        }
        if let cargoPath = CLIPathResolver.findExecutable("cargo", in: searchDirs) {
            recordCLIs(scanCargoCLIs(cargoPath: cargoPath, pathEnv: pathEnv))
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

    private func scanCargoCLIs(cargoPath: String, pathEnv: String) -> [EnvironmentSoftwareItem] {
        guard let data = BoundedCommandRunner.run(
            executable: cargoPath,
            arguments: ["install", "--list"],
            timeoutSeconds: 6.0,
            extraEnvironment: ["PATH": pathEnv],
            cancellation: cancellation
        ) else {
            return []
        }
        let crates = EnvironmentUpdateAlgorithms.parseCargoInstallList(String(decoding: data, as: UTF8.self))
            .filter { EnvironmentUpdateAlgorithms.isCuratedAICLI($0.crate) }
        guard !crates.isEmpty else { return [] }

        let collector = LockedItemsBox()
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 4

        for (crate, ver) in crates {
            opQueue.addOperation {
                guard self.cancellation?.isCancelled != true else { return }
                let encoded = crate.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? crate
                let latest = BoundedHTTPSClient.fetchData(urlString: "https://crates.io/api/v1/crates/\(encoded)", timeoutSeconds: 5.0)
                    .flatMap(EnvironmentUpdateAlgorithms.parseCratesIOLatestVersion)
                let hasUpdate = latest.map { EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: ver, candidate: $0) } ?? false
                collector.append(EnvironmentSoftwareItem(
                    id: "cargo-\(crate)",
                    name: crate,
                    kind: .cli,
                    sourceLabel: "cargo",
                    installedVersion: ver,
                    latestVersion: latest ?? ver,
                    updateSource: .cargoCrate(crate: crate, cargoExecutable: cargoPath),
                    status: hasUpdate ? .updateAvailable : .upToDate,
                    silentAutoUpdateEligible: EnvironmentUpdateAlgorithms.isCuratedAICLI(crate)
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
        let specs = AIEcosystemCatalog.standaloneCLIs

        let collector = LockedItemsBox()
        let opQueue = OperationQueue()
        opQueue.maxConcurrentOperationCount = 6

        for spec in specs {
            if alreadyManagedByPackageManager.contains(spec.name) || alreadyManagedByPackageManager.contains(spec.binary) {
                continue
            }
            guard let binPath = CLIPathResolver.findExecutable(spec.binary, in: searchDirs) else { continue }
            // Skip package-manager-owned or app-bundle-embedded binaries (already covered above)
            let resolvedPath = URL(fileURLWithPath: binPath).resolvingSymlinksInPath().path
            if resolvedPath.contains("/Cellar/")
                || resolvedPath.contains("/node_modules/")
                || resolvedPath.contains("/pnpm/")
                || resolvedPath.contains("/.bun/install/global/")
                || resolvedPath.contains("/uv/tools/")
                || resolvedPath.contains("/pipx/venvs/")
                || resolvedPath.contains("/.cargo/bin/")
                || resolvedPath.contains(".app/Contents/") {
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
                let updSource: EnvironmentUpdateSource = spec.upgradeArgs.isEmpty
                    ? .checkOnly
                    : .standaloneCLI(
                        executablePath: binPath,
                        upgradeArgs: spec.upgradeArgs,
                        extraPathDir: (binPath as NSString).deletingLastPathComponent
                    )
                let built = EnvironmentSoftwareItem(
                    id: "cli-\(spec.name)",
                    name: spec.name,
                    kind: .cli,
                    sourceLabel: "CLI",
                    installedVersion: installedVer,
                    latestVersion: latest ?? installedVer,
                    installPath: binPath,
                    updateSource: updSource,
                    status: hasUpdate ? .updateAvailable : .upToDate,
                    silentAutoUpdateEligible: spec.isAICLI && !spec.upgradeArgs.isEmpty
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

        case let .cargoCrate(crate, cargoExecutable):
            let ok = BoundedCommandRunner.run(
                executable: cargoExecutable,
                arguments: ["install", crate],
                timeoutSeconds: 300.0,
                extraEnvironment: ["PATH": pathEnv],
                cancellation: cancellation
            ) != nil
            return ok ? .installed : .failed("cargo install 更新失败")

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

