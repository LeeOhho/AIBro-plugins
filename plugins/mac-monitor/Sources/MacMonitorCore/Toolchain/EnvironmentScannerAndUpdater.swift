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
        let runningBundleIDs = runningAppsProvider.activeBundleIdentifiers()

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
        runningBundleIDs: Set<String>?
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

                guard let bid, let installedVer = AtomicAppBundleInstaller.snapshot(
                    at: appURL, expectedID: bid
                )?.version else { continue }
                let isRunning = runningBundleIDs?.contains(bid.lowercased()) ?? true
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
        ), !lsRes.timedOut, lsRes.exitCode == 0 else {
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
        ), !lsRes.timedOut, lsRes.exitCode == 0 else { return [] }
        // Never send private package names to the public registry.
        let pairs = EnvironmentUpdateAlgorithms.parseNpmGlobalListJSON(lsRes.stdout)
            .filter { EnvironmentUpdateAlgorithms.isCuratedAICLI($0.package) }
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
        // The dependency range (for example ^1.0.0) is not an installed version.
        let packages = EnvironmentUpdateAlgorithms.parseBunGlobalPackageJSON(data).compactMap { pkg, _ -> (String, String)? in
            guard EnvironmentUpdateAlgorithms.isCuratedAICLI(pkg),
                  let version = EnvironmentUpdateAlgorithms.installedBunVersion(package: pkg, home: homeDirectory)
            else { return nil }
            return (pkg, version)
        }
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
            .filter { EnvironmentUpdateAlgorithms.isCuratedAICLI($0.package) }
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
            .filter { EnvironmentUpdateAlgorithms.isCuratedAICLI($0.package) }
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
                ), !verRes.timedOut, verRes.exitCode == 0,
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
        typealias Algorithms = EnvironmentUpdateAlgorithms
        guard cancellation?.isCancelled != true else { return nil }
        if item.kind == .aiApp {
            guard let path = item.installPath, let id = item.bundleIdentifier else { return nil }
            return AtomicAppBundleInstaller.snapshot(at: URL(fileURLWithPath: path), expectedID: id)?.version
        }
        let dirs = CLIPathResolver.enrichedSearchDirectories(homeDirectory: homeDirectory)
        func read(_ path: String, _ arguments: [String], prefix: String? = nil) -> Data? {
            var env = ["PATH": ([prefix].compactMap { $0 } + dirs).joined(separator: ":")]
            env["HOMEBREW_NO_AUTO_UPDATE"] = "1"
            return BoundedCommandRunner.run(executable: path, arguments: arguments, timeoutSeconds: 10,
                                            extraEnvironment: env, cancellation: cancellation)
        }
        let version: String?
        switch item.updateSource {
        case let .homebrewFormula(name):
            guard let brew = CLIPathResolver.findExecutable("brew", in: dirs),
                  let data = read(brew, ["list", "--formula", "--versions", name]) else { return nil }
            version = Algorithms.parseHomebrewFormulaVersions(String(decoding: data, as: UTF8.self))
                .first { $0.name == name }?.version
        case let .npmGlobal(package, executable, bin), let .pnpmGlobal(package, executable, bin):
            guard let data = read(executable, ["ls", "-g", "--depth=0", "--json"], prefix: bin) else { return nil }
            version = Algorithms.parseNpmGlobalListJSON(data).first { $0.package == package }?.version
        case let .bunGlobal(package, _, _):
            version = Algorithms.installedBunVersion(package: package, home: homeDirectory)
        case let .pipxTool(package, executable):
            guard let data = read(executable, ["list", "--json"]) else { return nil }
            version = Algorithms.parsePipxListJSON(data).first { $0.package == package }?.version
        case let .uvTool(package, executable):
            guard let data = read(executable, ["tool", "list"]) else { return nil }
            version = Algorithms.parseUvToolList(String(decoding: data, as: UTF8.self))
                .first { $0.package == package }?.version
        case let .cargoCrate(crate, executable):
            guard let data = read(executable, ["install", "--list"]) else { return nil }
            version = Algorithms.parseCargoInstallList(String(decoding: data, as: UTF8.self))
                .first { $0.crate == crate }?.version
        case let .standaloneCLI(path, _, extra):
            guard let spec = AIEcosystemCatalog.standaloneCLIs.first(where: { $0.name == item.name }),
                  let data = read(path, spec.versionArgs, prefix: extra) else { return nil }
            version = Algorithms.extractVersionToken(from: String(decoding: data, as: UTF8.self))
        case .checkOnly, .directArchive, .homebrewCask:
            return nil
        }
        return Algorithms.measuredVersion(version)
    }

    public func update(item: EnvironmentSoftwareItem, silent: Bool) -> AtomicAppBundleInstaller.InstallResult {
        let searchDirs = CLIPathResolver.enrichedSearchDirectories(homeDirectory: homeDirectory)
        let pathEnv = searchDirs.joined(separator: ":")

        guard let target = EnvironmentUpdateAlgorithms.measuredVersion(item.latestVersion),
              let installed = EnvironmentUpdateAlgorithms.measuredVersion(item.installedVersion),
              EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: installed, candidate: target),
              verifyInstalledVersion(for: item) == installed else {
            return .failed("软件已变化，请重新检查")
        }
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
                currentVersion: item.installedVersion,
                targetVersion: item.latestVersion,
                cancellation: cancellation
            )

        case let .homebrewCask(token):
            guard let brewPath = CLIPathResolver.findExecutable("brew", in: searchDirs) else {
                return .failed("未找到 Homebrew")
            }
            guard let id = item.bundleIdentifier, let path = item.installPath else {
                return .failed("缺少应用路径或 Bundle ID")
            }
            if let blocked = AtomicAppBundleInstaller.ensureNotRunning(id: id, path: path, name: item.name,
                silent: silent, provider: runningAppsProvider) { return blocked }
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
            let targetSpec = "\(package)@\(target)"
            let ok = BoundedCommandRunner.run(
                executable: npmExecutable,
                arguments: ["install", "-g", targetSpec],
                timeoutSeconds: 120.0,
                extraEnvironment: ["PATH": "\(binDir):\(pathEnv)"],
                cancellation: cancellation
            ) != nil
            return ok ? .installed : .failed("npm 更新失败")

        case let .pnpmGlobal(package, pnpmExecutable, binDir):
            let targetSpec = "\(package)@\(target)"
            let ok = BoundedCommandRunner.run(
                executable: pnpmExecutable,
                arguments: ["add", "-g", targetSpec],
                timeoutSeconds: 120.0,
                extraEnvironment: ["PATH": "\(binDir):\(pathEnv)"],
                cancellation: cancellation
            ) != nil
            return ok ? .installed : .failed("pnpm 更新失败")

        case let .bunGlobal(package, bunExecutable, binDir):
            let targetSpec = "\(package)@\(target)"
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

