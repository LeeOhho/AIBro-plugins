import CoreGraphics
import Foundation
import Testing
@testable import MacMonitorCore

// MARK: - AI Software & CLI Update Parser, Crypto Installer & Coordinator Tests

@Test("EnvironmentUpdateAlgorithms compares SemVer/CalVer, protects stable channel from betas, and sorts Mole-style")
func environmentUpdateVersionAndSortingAlgorithms() {
    // SemVer & CalVer comparison
    #expect(EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: "26.1123.101703", candidate: "26.1201.41126") == true)
    #expect(EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: "26.1201.41126", candidate: "26.1123.101703") == false)
    #expect(EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: "v2.3.2", candidate: "2.4.5") == true)
    #expect(EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: "4.1.2,102", candidate: "4.1.2") == false)
    #expect(EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: "2.0.0-beta.1", candidate: "2.0.0") == true)

    // Mole stable-channel protection: stable installs never get nagged by prerelease/beta/rc/nightly
    #expect(EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: "2.4.5", candidate: "2.5.0-beta.1") == false)
    #expect(EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: "2.4.5", candidate: "2.5.0-rc.2") == false)
    #expect(EnvironmentUpdateAlgorithms.isUpdateAvailable(installed: "2.4.5", candidate: "2.5.0-nightly.3") == false)

    // Mole sorting: updating -> updateAvailable (AI Apps before CLIs) -> deferredRunning -> failed -> updated -> upToDate
    let items = [
        EnvironmentSoftwareItem(id: "cli-latest", name: "gh", kind: .cli, sourceLabel: "Homebrew", installedVersion: "2.89.0", status: .upToDate),
        EnvironmentSoftwareItem(id: "cli-done", name: "uv", kind: .cli, sourceLabel: "CLI", installedVersion: "0.13.13", status: .updated),
        EnvironmentSoftwareItem(id: "cli-upd", name: "opencode", kind: .cli, sourceLabel: "CLI", installedVersion: "2.4.3", latestVersion: "2.4.5", status: .updateAvailable),
        EnvironmentSoftwareItem(id: "app-upd", name: "ChatGPT", kind: .aiApp, sourceLabel: "AI 应用", installedVersion: "26.1123", latestVersion: "26.1201", status: .updateAvailable),
        EnvironmentSoftwareItem(id: "app-def", name: "OpenCode", kind: .aiApp, sourceLabel: "AI 应用", installedVersion: "2.3.2", latestVersion: "2.4.5", status: .deferredRunning),
        EnvironmentSoftwareItem(id: "cli-fail", name: "bad-cli", kind: .cli, sourceLabel: "npm", installedVersion: "1.0.0", latestVersion: "1.1.0", status: .failed("timeout")),
        EnvironmentSoftwareItem(id: "app-now", name: "ZCode", kind: .aiApp, sourceLabel: "AI 应用", installedVersion: "4.1.2", latestVersion: "4.2.0", status: .updating),
    ]
    let sorted = EnvironmentUpdateAlgorithms.sortItems(items)
    #expect(sorted.map(\.id) == ["app-now", "app-upd", "cli-upd", "app-def", "cli-fail", "cli-done", "cli-latest"])
}

@Test("AIDesktopAppCatalog strictly matches AI desktop apps and excludes non-AI apps")
func aiDesktopAppCatalogStrictFiltering() {
    #expect(AIDesktopAppCatalog.match(bundleID: "com.openai.codex", appFileName: "ChatGPT.app")?.displayName == "ChatGPT")
    #expect(AIDesktopAppCatalog.match(bundleID: "dev.zcode.app", appFileName: "ZCode.app")?.displayName == "ZCode")
    #expect(AIDesktopAppCatalog.match(bundleID: "com.google.antigravity", appFileName: "Antigravity.app")?.displayName == "Antigravity")
    #expect(AIDesktopAppCatalog.match(bundleID: "ai.opencode.desktop", appFileName: "OpenCode.app")?.displayName == "OpenCode")
    #expect(AIDesktopAppCatalog.match(bundleID: "com.minimax.agent.cn.inside", appFileName: "MiniMax Inside Code.app")?.displayName == "MiniMax Inside Code")
    #expect(AIDesktopAppCatalog.match(bundleID: "com.anthropic.claudefordesktop", appFileName: "Claude.app")?.displayName == "Claude")
    #expect(AIDesktopAppCatalog.match(bundleID: "com.todesktop.230313mzl4w4u92", appFileName: "Cursor.app")?.displayName == "Cursor")

    // Strictly excludes non-AI desktop software
    #expect(AIDesktopAppCatalog.match(bundleID: "com.google.Chrome", appFileName: "Google Chrome.app") == nil)
    #expect(AIDesktopAppCatalog.match(bundleID: "com.tencent.qq", appFileName: "QQ.app") == nil)
    #expect(AIDesktopAppCatalog.match(bundleID: "com.tencent.xinWeChat", appFileName: "WeChat.app") == nil)
    #expect(AIDesktopAppCatalog.match(bundleID: "com.apple.Safari", appFileName: "Safari.app") == nil)
}

@Test("Official feed parsers handle Cask arm64, Electron app-update/latest-mac, Sparkle XML, Homebrew, npm, bun, uv, pipx, PyPI, and GitHub")
func officialFeedAndCLIParsers() throws {
    // 1. Homebrew Cask JSON with arm64 variation
    let caskJSON = """
    {
      "version": "26.1201.41126,170000",
      "url": "https://cdn.example.com/app-x64.zip",
      "sha256": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "variations": {
        "arm64_sequoia": {
          "version": "26.1201.41126",
          "url": "https://cdn.example.com/app-arm64.zip",
          "sha256": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        }
      }
    }
    """.data(using: .utf8)!
    let caskRel = try #require(EnvironmentUpdateAlgorithms.parseHomebrewCaskJSON(caskJSON, preferArm64: true))
    #expect(caskRel.version == "26.1201.41126")
    #expect(caskRel.downloadURL == "https://cdn.example.com/app-arm64.zip")
    #expect(caskRel.sha256 == "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb")

    // 2. Electron app-update.yml rejects dev localhost, accepts HTTPS generic & GitHub
    let devLocalhostYML = "provider: generic\nurl: http://localhost:8081\n"
    #expect(EnvironmentUpdateAlgorithms.parseElectronAppUpdateConfig(devLocalhostYML) == nil)
    let prodElectronYML = "provider: generic\nurl: https://releases.example.com/desktop\nchannel: inside\n"
    #expect(EnvironmentUpdateAlgorithms.parseElectronAppUpdateConfig(prodElectronYML) == "https://releases.example.com/desktop/inside-mac.yml")
    let ghElectronYML = "provider: github\nowner: anomalyco\nrepo: opencode\n"
    #expect(EnvironmentUpdateAlgorithms.parseElectronAppUpdateConfig(ghElectronYML) == "https://github.com/anomalyco/opencode/releases/latest/download/latest-mac.yml")

    // 3. Electron latest-mac.yml prefers arm64 .zip and parses Base64 SHA-512
    let latestMacYML = """
    version: 2.4.5
    files:
      - url: OpenCode-2.4.5-x64.zip
        sha512: X64HASH==
      - url: OpenCode-2.4.5-arm64.zip
        sha512: ARM64HASH==
    """
    let electronRel = try #require(EnvironmentUpdateAlgorithms.parseElectronMacYML(latestMacYML, baseURL: "https://cdn.example.com/releases/latest-mac.yml"))
    #expect(electronRel.version == "2.4.5")
    #expect(electronRel.downloadURL == "https://cdn.example.com/releases/OpenCode-2.4.5-arm64.zip")
    #expect(electronRel.sha512Base64 == "ARM64HASH==")

    // 4. Sparkle XML appcast
    let sparkleXML = """
    <rss><channel>
      <item><enclosure url="https://cdn.example.com/App-1.0.zip" sparkle:shortVersionString="1.0.0"/></item>
      <item><enclosure url="https://cdn.example.com/App-1.2.zip" sparkle:shortVersionString="1.2.0"/></item>
    </channel></rss>
    """
    let sparkleRel = try #require(EnvironmentUpdateAlgorithms.parseSparkleAppcastXML(sparkleXML))
    #expect(sparkleRel.version == "1.2.0")
    #expect(sparkleRel.downloadURL == "https://cdn.example.com/App-1.2.zip")

    // 5. Homebrew outdated JSON resilient against leading API download banner & pinned formulae
    let brewOutdated = """
    ==> Downloading Homebrew API data
    {"formulae": [
      {"name": "gh", "installed_versions": ["2.88.0"], "current_version": "2.89.0", "pinned": false},
      {"name": "pinned-cli", "installed_versions": ["1.0.0"], "current_version": "2.0.0", "pinned": true}
    ]}
    """.data(using: .utf8)!
    let brewParsed = EnvironmentUpdateAlgorithms.parseHomebrewOutdatedFormulaeJSON(brewOutdated)
    #expect(brewParsed.count == 1)
    #expect(brewParsed[0].name == "gh" && brewParsed[0].latest == "2.89.0")

    // 6. npm global list skips core npm & corepack
    let npmList = """
    {"dependencies": {
      "npm": {"version": "11.0.0"},
      "corepack": {"version": "0.31.0"},
      "@larksuite/cli": {"version": "1.0.99"},
      "@anthropic-ai/claude-code": {"version": "2.1.337"}
    }}
    """.data(using: .utf8)!
    let npmPkgs = EnvironmentUpdateAlgorithms.parseNpmGlobalListJSON(npmList)
    #expect(npmPkgs.map(\.package) == ["@anthropic-ai/claude-code", "@larksuite/cli"])

    let npmOutdated = """
    {"@larksuite/cli": {"current": "1.0.99", "latest": "1.0.100"}}
    """.data(using: .utf8)!
    let npmOutMap = EnvironmentUpdateAlgorithms.parseNpmOutdatedJSON(npmOutdated)
    #expect(npmOutMap["@larksuite/cli"]?.latest == "1.0.100")

    // 7. bun global package.json, uv tool list, pipx list, PyPI, GitHub, CLI --version
    let bunPkg = #"{"dependencies": {"@openai/codex": "^0.10.2", "opencode-ai": "~2.4.0"}}"#.data(using: .utf8)!
    let bunPkgs = EnvironmentUpdateAlgorithms.parseBunGlobalPackageJSON(bunPkg)
    #expect(bunPkgs.count == 2)
    #expect(bunPkgs[0].package == "@openai/codex" && bunPkgs[0].version == "0.10.2")

    let uvList = "google-colab-cli v0.8.0\n- colab\n"
    let uvTools = EnvironmentUpdateAlgorithms.parseUvToolList(uvList)
    #expect(uvTools.count == 1 && uvTools[0].package == "google-colab-cli" && uvTools[0].version == "0.8.0")

    let pipxJSON = #"{"venvs": {"aider-chat": {"metadata": {"main_package": {"package_version": "0.85.0"}}}}}"#.data(using: .utf8)!
    let pipxTools = EnvironmentUpdateAlgorithms.parsePipxListJSON(pipxJSON)
    #expect(pipxTools.count == 1 && pipxTools[0].package == "aider-chat" && pipxTools[0].version == "0.85.0")

    #expect(EnvironmentUpdateAlgorithms.parsePyPILatestVersion(#"{"info": {"version": "0.8.1"}}"#.data(using: .utf8)!) == "0.8.1")
    #expect(EnvironmentUpdateAlgorithms.parseGitHubReleaseTag(#"{"tag_name": "v0.13.13"}"#.data(using: .utf8)!) == "0.13.13")
    #expect(EnvironmentUpdateAlgorithms.extractVersionToken(from: "uv 0.13.10 (abc123 2026-11-01)") == "0.13.10")
}

@Test("AtomicAppBundleInstaller verifies SHA-256/SHA-512, rejects bundle ID mismatch, and swaps atomically")
func atomicAppBundleInstallerCryptoAndSwap() throws {
    let root = try makeIsolatedTempDir("installer")
    defer { try? FileManager.default.removeItem(at: root) }
    let fm = FileManager.default

    // Hash checks (SHA-256 of "hello" = 2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824)
    let sampleFile = root.appendingPathComponent("payload.bin")
    try Data("hello".utf8).write(to: sampleFile)
    #expect(AtomicAppBundleInstaller.verifySHA256(fileURL: sampleFile, expectedHex: "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824") == true)
    #expect(AtomicAppBundleInstaller.verifySHA256(fileURL: sampleFile, expectedHex: "0000000000000000000000000000000000000000000000000000000000000000") == false)
    // Base64 SHA-512 of "hello"
    #expect(AtomicAppBundleInstaller.verifySHA512Base64(fileURL: sampleFile, expectedBase64: "m3HSJL1i83hdltRq0+o9czGb+8KJDKra4t/3JRlnPKcjI8PZm6XBHXx6zG4UuMXaDEZjR1wuXDre9G9zvN7AQw==") == true)
    #expect(AtomicAppBundleInstaller.verifySHA512Base64(fileURL: sampleFile, expectedBase64: "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000==") == false)

    func createDummyApp(at dir: URL, name: String, bundleID: String, version: String) throws -> URL {
        let appURL = dir.appendingPathComponent("\(name).app", isDirectory: true)
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleShortVersionString": version]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contents.appendingPathComponent("Info.plist"))
        return appURL
    }

    let appsDir = root.appendingPathComponent("Apps", isDirectory: true)
    let stageDir = root.appendingPathComponent("Stage", isDirectory: true)
    try fm.createDirectory(at: appsDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: stageDir, withIntermediateDirectories: true)

    let targetApp = try createDummyApp(at: appsDir, name: "ChatGPT", bundleID: "com.openai.codex", version: "1.0.0")
    let wrongBundleApp = try createDummyApp(at: stageDir, name: "Wrong", bundleID: "com.evil.spoof", version: "2.0.0")
    let validStagedApp = try createDummyApp(at: stageDir, name: "ChatGPT", bundleID: "com.openai.codex", version: "2.0.0")

    // Rejects mismatched Bundle ID
    let mismatchRes = AtomicAppBundleInstaller.atomicReplaceApp(
        stagedAppURL: wrongBundleApp,
        targetAppURL: targetApp,
        expectedBundleID: "com.openai.codex",
        verifyCodesign: false
    )
    if case .failed = mismatchRes {
        #expect(true)
    } else {
        Issue.record("Expected bundle ID mismatch failure, got \(mismatchRes)")
    }

    // Atomic replacement succeeds and updates Info.plist cleanly
    let okRes = AtomicAppBundleInstaller.atomicReplaceApp(
        stagedAppURL: validStagedApp,
        targetAppURL: targetApp,
        expectedBundleID: "com.openai.codex",
        verifyCodesign: false
    )
    #expect(okRes == .installed)
    let updatedData = try Data(contentsOf: targetApp.appendingPathComponent("Contents/Info.plist"))
    let updatedPlist = try #require(PropertyListSerialization.propertyList(from: updatedData, options: [], format: nil) as? [String: Any])
    #expect(updatedPlist["CFBundleShortVersionString"] as? String == "2.0.0")
}

struct MockEnvScanner: EnvironmentScanning {
    let items: [EnvironmentSoftwareItem]
    func scanEnvironment(onProgress: @escaping @Sendable (Double, String) -> Void) -> [EnvironmentSoftwareItem] {
        onProgress(0.5, "mock scanning")
        return items
    }
}

final class MockEnvItemUpdater: EnvironmentItemUpdating, @unchecked Sendable {
    private let lock = NSLock()
    var behavior: @Sendable (EnvironmentSoftwareItem, Bool) -> AtomicAppBundleInstaller.InstallResult
    var calls: [(id: String, silent: Bool)] = []

    init(behavior: @escaping @Sendable (EnvironmentSoftwareItem, Bool) -> AtomicAppBundleInstaller.InstallResult) {
        self.behavior = behavior
    }

    func update(item: EnvironmentSoftwareItem, silent: Bool) -> AtomicAppBundleInstaller.InstallResult {
        lock.withLock { calls.append((item.id, silent)) }
        return behavior(item, silent)
    }

    func verifyInstalledVersion(for item: EnvironmentSoftwareItem) -> String? { item.latestVersion }

    func recordedCalls() -> [(id: String, silent: Bool)] {
        lock.withLock { calls }
    }
}

@Test("EnvironmentUpdateCoordinator runs silent auto-update deferring running AI apps, supports one-click update & failed retry")
func environmentUpdateCoordinatorSilentAndManualFlows() throws {
    let root = try makeIsolatedTempDir("env-coord")
    defer { try? FileManager.default.removeItem(at: root) }

    let items = [
        EnvironmentSoftwareItem(
            id: "app-chatgpt",
            name: "ChatGPT",
            kind: .aiApp,
            sourceLabel: "AI 应用",
            installedVersion: "26.1123",
            latestVersion: "26.1201",
            bundleIdentifier: "com.openai.codex",
            installPath: "/Applications/ChatGPT.app",
            updateSource: .directArchive(url: "https://example.com/chatgpt.zip", sha256: nil, sha512Base64: nil),
            status: .updateAvailable,
            isRunning: true
        ),
        EnvironmentSoftwareItem(
            id: "cli-opencode",
            name: "opencode",
            kind: .cli,
            sourceLabel: "CLI",
            installedVersion: "2.4.3",
            latestVersion: "2.4.5",
            updateSource: .standaloneCLI(executablePath: "/usr/local/bin/opencode", upgradeArgs: ["upgrade"], extraPathDir: nil),
            status: .updateAvailable
        ),
        EnvironmentSoftwareItem(
            id: "cli-flaky",
            name: "flaky-cli",
            kind: .cli,
            sourceLabel: "npm",
            installedVersion: "1.0.0",
            latestVersion: "1.1.0",
            updateSource: .npmGlobal(package: "flaky-cli", npmExecutable: "/usr/local/bin/npm", binDir: "/usr/local/bin"),
            status: .updateAvailable
        ),
    ]

    let attemptLock = NSLock()
    final class FlakyCounter: @unchecked Sendable { var flakyAttempts = 0 }
    let counter = FlakyCounter()

    let itemUpdater = MockEnvItemUpdater { item, silent in
        if item.id == "app-chatgpt" {
            return silent ? .deferredRunning : .installed
        }
        if item.id == "cli-flaky" {
            let n = attemptLock.withLock { () -> Int in
                counter.flakyAttempts += 1
                return counter.flakyAttempts
            }
            return n == 1 ? .failed("network blip") : .installed
        }
        return .installed
    }

    let coordinator = EnvironmentUpdateCoordinator(
        scanner: MockEnvScanner(items: items),
        itemUpdater: itemUpdater,
        minStepDurationSeconds: 0
    )
    coordinator.configureDataDirectory(root.path)

    // 1. Scheduled check + silent auto-update -> updates opencode, defers running ChatGPT, fails flaky-cli once
    let silentDone = DispatchSemaphore(value: 0)
    final class SummaryBox: @unchecked Sendable { var summary: EnvironmentUpdateSummary? }
    let silentBox = SummaryBox()

    let started = coordinator.triggerCheck(
        now: .now,
        silentAutoUpdateAfterCheck: true,
        onStateChange: { _ in },
        onSilentCompleted: { summary in
            silentBox.summary = summary
            silentDone.signal()
        }
    )
    #expect(started == true)
    #expect(silentDone.wait(timeout: .now() + 5.0) == .success)

    let silentSummary = try #require(silentBox.summary)
    #expect(silentSummary.wasSilent == true)
    #expect(silentSummary.updatedCount == 1)
    #expect(silentSummary.deferredCount == 1)
    #expect(silentSummary.failedCount == 1)
    #expect(silentSummary.updatedNames == ["opencode"])

    let stateAfterSilent = coordinator.currentState(now: .now)
    #expect(stateAfterSilent.items.first { $0.id == "app-chatgpt" }?.status == .deferredRunning)
    #expect(stateAfterSilent.items.first { $0.id == "cli-opencode" }?.status == .updated)
    // Mole-style ordering: deferred/failed stay above completed items
    let idxDeferred = try #require(stateAfterSilent.items.firstIndex { $0.id == "app-chatgpt" })
    let idxCompleted = try #require(stateAfterSilent.items.firstIndex { $0.id == "cli-opencode" })
    #expect(idxDeferred < idxCompleted)

    // 2. Single-item retry on `.failed` item MUST succeed!
    let retryDone = DispatchSemaphore(value: 0)
    let retryBox = SummaryBox()
    let retried = coordinator.triggerUpdateItem(
        itemID: "cli-flaky",
        now: .now,
        onStateChange: { _ in },
        onCompleted: { summary in
            retryBox.summary = summary
            retryDone.signal()
        }
    )
    #expect(retried == true)
    #expect(retryDone.wait(timeout: .now() + 5.0) == .success)
    #expect(retryBox.summary?.updatedCount == 1)
    #expect(coordinator.currentState(now: .now).items.first { $0.id == "cli-flaky" }?.status == .updated)

    // 3. Manual one-click update-all updates the remaining deferred ChatGPT app
    let manualDone = DispatchSemaphore(value: 0)
    let manualBox = SummaryBox()
    let manualStarted = coordinator.triggerUpdateAll(
        now: .now,
        silent: false,
        onStateChange: { _ in },
        onCompleted: { summary in
            manualBox.summary = summary
            manualDone.signal()
        }
    )
    #expect(manualStarted == true)
    #expect(manualDone.wait(timeout: .now() + 5.0) == .success)
    #expect(manualBox.summary?.updatedCount == 1)
    #expect(coordinator.currentState(now: .now).pendingUpdateCount == 0)
}

// MARK: - Keep Screen Awake & External Display Off Tests

final class MockDisplayPowerController: DisplayPowerControlling, @unchecked Sendable {
    private let lock = NSLock()
    var state: DisplayPowerState
    var shutdownCalled = false
    var externalActionCalls = 0

    init(state: DisplayPowerState) {
        self.state = state
    }

    func currentState(now: Date) -> DisplayPowerState {
        lock.withLock { state }
    }

    func toggleKeepAwake(now: Date) -> DisplayPowerActionResult {
        lock.withLock {
            if state.keepAwakeEnabled {
                state.keepAwakeEnabled = false
                state.keepAwakeAssertionActive = false
                state.keepAwakeStartedAt = nil
                state.keepAwakePauseReason = nil
                return DisplayPowerActionResult(success: true, mode: "keep_awake_off", messageZh: "已关闭屏幕常亮", messageEn: "Keep Awake disabled")
            } else {
                state.keepAwakeEnabled = true
                state.keepAwakeAssertionActive = true
                state.keepAwakeStartedAt = now
                state.keepAwakePauseReason = nil
                return DisplayPowerActionResult(success: true, mode: "keep_awake_on", messageZh: "已开启屏幕常亮", messageEn: "Keep Awake enabled")
            }
        }
    }

    func evaluateSafetyGuards(power: PowerSnapshot, thermal: ThermalPressureLevel, now: Date) {
        lock.withLock {
            guard state.keepAwakeEnabled else { return }
            let lowBattery = power.hasBattery && !power.isPluggedIn && (power.batteryPercent ?? 100) <= 20
            if lowBattery {
                state.keepAwakeAssertionActive = false
                state.keepAwakePauseReason = .lowBattery
            } else if thermal == .critical {
                state.keepAwakeAssertionActive = false
                state.keepAwakePauseReason = .criticalThermal
            } else if state.keepAwakePauseReason != nil {
                state.keepAwakeAssertionActive = true
                state.keepAwakePauseReason = nil
            }
        }
    }

    func toggleOrSleepExternalDisplay(now: Date) -> DisplayPowerActionResult {
        lock.withLock {
            externalActionCalls += 1
            if state.supportsSessionExternalToggle {
                if state.externalDisplaySessionDisabled {
                    state.activeExternalDisplayCount = 1
                    state.disabledExternalDisplayCount = 0
                    return DisplayPowerActionResult(success: true, mode: "external_enabled", messageZh: "已开启外接显示器", messageEn: "External display enabled")
                } else {
                    state.activeExternalDisplayCount = 0
                    state.disabledExternalDisplayCount = 1
                    return DisplayPowerActionResult(success: true, mode: "external_disabled", messageZh: "已关闭外接显示器", messageEn: "External display disabled")
                }
            } else if state.hasAnyExternalDisplay {
                return DisplayPowerActionResult(success: true, mode: "display_sleep", messageZh: "已熄灭外接显示器", messageEn: "External display slept")
            }
            return DisplayPowerActionResult(success: false, mode: "no_external", messageZh: "未检测到外接显示器", messageEn: "No external display")
        }
    }

    func shutdown() {
        lock.withLock {
            shutdownCalled = true
            state.keepAwakeEnabled = false
            state.keepAwakeAssertionActive = false
        }
    }
}

@Test("Server toggles Keep Screen Awake, External Display Off, respects Mole safety guards, and releases assertion on shutdown")
func serverKeepAwakeAndExternalDisplayFlows() throws {
    let t0 = Date(timeIntervalSince1970: 5_000_000)
    let mockCollector = MockCollector(snapshot: makeFixtureSnapshot(now: t0))
    let mockDisplay = MockDisplayPowerController(
        state: DisplayPowerState(
            hasBuiltinDisplay: true,
            activeExternalDisplayCount: 1,
            disabledExternalDisplayCount: 0
        )
    )
    let captured = CapturedMessages()
    let server = MacMonitorServer(
        collector: mockCollector,
        displayPower: mockDisplay,
        writer: { captured.append($0) },
        enableTimer: false
    )

    server.handleMessageSync(["id": "h1", "method": "plugin.handshake", "params": ["hostVersion": "1.3.7", "locale": "zh-Hans"]], now: t0)

    // 1. Toggle Keep Awake ON -> page subtitle + anchored headerAction + popover filled icon (keeping Optimize primary) + menu bar tooltip
    server.handleMessageSync(["id": "ka1", "method": "page.action", "params": ["actionId": "toggle-keep-awake"]], now: t0)
    let pageAwake = try #require(captured.all().first { ($0["id"] as? String) == "ka1" }?["result"] as? [String: Any])
    #expect((pageAwake["subtitle"] as? String)?.contains("屏幕常亮中") == true)
    let blocksAwake = try #require(pageAwake["blocks"] as? [[String: Any]])
    #expect(blocksAwake.contains { ($0["type"] as? String) == "actions" } == false, "v2.8.1 Principle 4: zero floating actions blocks on main page")

    // Visual spec check: at most 1 primary button on entire main page, and Keep Awake is anchored in `headerActions`
    let headerActions = try #require(pageAwake["headerActions"] as? [[String: Any]])
    #expect(headerActions.count == 2)
    let kaBtn = try #require(headerActions.first { ($0["id"] as? String) == "toggle-keep-awake" })
    #expect(kaBtn["systemImage"] as? String == "cup.and.saucer.fill")
    #expect((kaBtn["title"] as? String)?.contains("常亮中") == true)
    #expect(kaBtn["style"] as? String == "secondary")
    let allPagePrimaryCount = headerActions.filter { ($0["style"] as? String) == "primary" }.count
    #expect(allPagePrimaryCount == 1)

    // Popover shows filled `cup.and.saucer.fill` Keep Awake keycap while Optimize remains permanently anchored as single `primary`
    server.handleMessageSync(["id": "pop1", "method": "popover.render", "params": [:]], now: t0.addingTimeInterval(0.05))
    let pop1 = try #require(captured.all().first { ($0["id"] as? String) == "pop1" }?["result"] as? [String: Any])
    let popBlocks = try #require(pop1["blocks"] as? [[String: Any]])
    let popActionBar = try #require(popBlocks.first { ($0["id"] as? String) == "pop-actions" })
    let popButtons = try #require(popActionBar["items"] as? [[String: Any]])
    let popAwake = try #require(popButtons.first { ($0["id"] as? String) == "toggle-keep-awake" })
    #expect(popAwake["style"] as? String == "secondary")
    #expect(popAwake["systemImage"] as? String == "cup.and.saucer.fill")
    #expect(popAwake["title"] as? String == "常亮中")
    let popOpt = try #require(popButtons.first { ($0["id"] as? String) == "optimize-now" })
    #expect(popOpt["style"] as? String == "primary")
    let popExtOff = try #require(popButtons.first { ($0["id"] as? String) == "toggle-external-display" })
    #expect(popExtOff["title"] as? String == "关外屏")

    // Menu bar tooltip reflects active Keep Awake
    server.handleMessageSync(["id": "mb1", "method": "menubar.render", "params": [:]], now: t0.addingTimeInterval(600))
    let mb1 = try #require(captured.all().first { ($0["id"] as? String) == "mb1" }?["result"] as? [String: Any])
    #expect((mb1["tooltip"] as? String)?.contains("屏幕常亮：已开启（持续 10m）") == true)

    // 2. Toggle External Display OFF -> shows restore callout & flips anchored peripherals row action to "开启外接屏"
    server.handleMessageSync(["id": "ext1", "method": "page.action", "params": ["actionId": "toggle-external-display"]], now: t0.addingTimeInterval(1))
    let pageExtOff = try #require(captured.all().first { ($0["id"] as? String) == "ext1" }?["result"] as? [String: Any])
    let extOffBlocks = try #require(pageExtOff["blocks"] as? [[String: Any]])
    #expect(extOffBlocks.contains { ($0["id"] as? String) == "page-ext-display-off" } == true)
    let extOffPeriphRows = try #require(extOffBlocks.first { ($0["id"] as? String) == "page-peripherals" }?["rows"] as? [[String: Any]])
    let extOffRow = try #require(extOffPeriphRows.first { ($0["id"] as? String) == "periph-external-display" })
    #expect((extOffRow["action"] as? [String: Any])?["title"] as? String == "开启外接屏")

    // 3. Toggle External Display back ON -> clears restore callout
    server.handleMessageSync(["id": "ext2", "method": "page.action", "params": ["actionId": "toggle-external-display"]], now: t0.addingTimeInterval(2))
    let pageExtOn = try #require(captured.all().first { ($0["id"] as? String) == "ext2" }?["result"] as? [String: Any])
    let extOnBlocks = try #require(pageExtOn["blocks"] as? [[String: Any]])
    #expect(extOnBlocks.contains { ($0["id"] as? String) == "page-ext-display-off" } == false)

    // 4. Mole battery safety guard pauses Keep Awake on <=20% unplugged battery
    let lowBatteryPower = PowerSnapshot(
        hasBattery: true,
        batteryPercent: 18,
        isCharging: false,
        isPluggedIn: false,
        timeRemainingMinutes: 30,
        cycleCount: 100,
        healthPercent: 90,
        condition: "正常",
        batteryTempCelsius: 30,
        adapterWatts: nil,
        systemPowerWatts: 12,
        batteryPowerWatts: 12
    )
    mockDisplay.evaluateSafetyGuards(power: lowBatteryPower, thermal: .nominal, now: t0.addingTimeInterval(3))
    #expect(mockDisplay.currentState(now: t0).keepAwakePauseReason == .lowBattery)
    #expect(mockDisplay.currentState(now: t0).keepAwakeAssertionActive == false)

    // 5. Plugin shutdown cleanly releases Keep Awake assertion
    server.handleMessageSync(["method": "plugin.shutdown", "params": [:]], now: t0.addingTimeInterval(4))
    #expect(mockDisplay.shutdownCalled == true)
    #expect(mockDisplay.currentState(now: t0).keepAwakeEnabled == false)
}

@Test("Physical external display filter strictly rejects built-in, mirror, virtual dummy, AirPlay, and Sidecar displays")
func physicalExternalDisplayStrictFilter() {
    let realMiMonitor = PhysicalExternalDisplaySignature(
        vendorID: 25_001,
        productID: 12_300,
        productName: "Mi Monitor",
        transport: "DP"
    )

    // Real physical DP external monitor -> accepted
    #expect(DisplayPowerControllerLogic.isRealPhysicalExternalDisplay(
        isBuiltin: false,
        isMirrorSlave: false,
        vendorID: 25_001,
        modelID: 12_300,
        physicalWidthMM: 598,
        physicalHeightMM: 340,
        hardwareSignaturesAvailable: true,
        hardwareSignatures: [realMiMonitor]
    ) == true)

    // Built-in MacBook display -> rejected
    #expect(DisplayPowerControllerLogic.isRealPhysicalExternalDisplay(
        isBuiltin: true,
        isMirrorSlave: false,
        vendorID: 1552,
        modelID: 41_000,
        physicalWidthMM: 302,
        physicalHeightMM: 196,
        hardwareSignaturesAvailable: false,
        hardwareSignatures: []
    ) == false)

    // Virtual / headless dummy vendor ('unkn' = 0x756e6b6e) -> rejected
    #expect(DisplayPowerControllerLogic.isRealPhysicalExternalDisplay(
        isBuiltin: false,
        isMirrorSlave: false,
        vendorID: DisplayPowerControllerLogic.virtualUnknownVendorID,
        modelID: 1,
        physicalWidthMM: 500,
        physicalHeightMM: 300,
        hardwareSignaturesAvailable: false,
        hardwareSignatures: []
    ) == false)

    // Zero physical panel size (virtual framebuffer) -> rejected
    #expect(DisplayPowerControllerLogic.isRealPhysicalExternalDisplay(
        isBuiltin: false,
        isMirrorSlave: false,
        vendorID: 25_001,
        modelID: 12_300,
        physicalWidthMM: 0,
        physicalHeightMM: 0,
        hardwareSignaturesAvailable: true,
        hardwareSignatures: [realMiMonitor]
    ) == false)

    // Sidecar / AirPlay display absent from physical DP/HDMI IOMobileFramebuffer table -> rejected
    #expect(DisplayPowerControllerLogic.isRealPhysicalExternalDisplay(
        isBuiltin: false,
        isMirrorSlave: false,
        vendorID: 1552,
        modelID: 99_999,
        physicalWidthMM: 250,
        physicalHeightMM: 180,
        hardwareSignaturesAvailable: true,
        hardwareSignatures: []
    ) == false)

    // Transport classifier accepts physical external wire transports and rejects virtual/embedded transports
    #expect(DisplayPowerControllerLogic.isPhysicalExternalTransport(upstream: "DP", downstream: "DP") == true)
    #expect(DisplayPowerControllerLogic.isPhysicalExternalTransport(upstream: "DP", downstream: "HDMI") == true)
    #expect(DisplayPowerControllerLogic.isPhysicalExternalTransport(upstream: "eDP", downstream: "eDP") == false)
    #expect(DisplayPowerControllerLogic.isPhysicalExternalTransport(upstream: "Virtual", downstream: "AirPlay") == false)
}

@Test("All popover and main-page states fit strictly single-line with zero button wrapping across zh-Hans and en, hide external display when absent, and keep telemetry above updates")
func exhaustiveLayoutMatrixAndAntiBloat() throws {
    let t0 = Date(timeIntervalSince1970: 6_000_000)
    let snap = makeFixtureSnapshot(now: t0)
    let opts = MonitorOptions()

    // Build a realistic 15-item environment (7 pending updates + 8 up-to-date)
    let manyItems: [EnvironmentSoftwareItem] = (1...7).map { idx in
        EnvironmentSoftwareItem(
            id: "pending-\(idx)",
            name: idx == 1 ? "ChatGPT" : "cli-tool-\(idx)",
            kind: idx <= 2 ? .aiApp : .cli,
            sourceLabel: idx <= 2 ? "AI 应用" : "npm",
            installedVersion: "1.0.\(idx)",
            latestVersion: "1.1.\(idx)",
            updateSource: .homebrewFormula(name: "tool-\(idx)"),
            status: .updateAvailable
        )
    } + (1...8).map { idx in
        EnvironmentSoftwareItem(
            id: "latest-\(idx)",
            name: "up-to-date-\(idx)",
            kind: idx <= 4 ? .aiApp : .cli,
            sourceLabel: idx <= 4 ? "AI 应用" : "npm",
            installedVersion: "2.0.\(idx)",
            latestVersion: "2.0.\(idx)",
            status: .upToDate
        )
    }
    let allUpToDateItems = manyItems.map { item -> EnvironmentSoftwareItem in
        var copy = item
        copy.status = .upToDate
        return copy
    }

    let displayCases: [DisplayPowerState] = [
        // MacBook without any external monitor
        DisplayPowerState(keepAwakeEnabled: false, hasBuiltinDisplay: true, activeExternalDisplayCount: 0),
        DisplayPowerState(keepAwakeEnabled: true, keepAwakeAssertionActive: true, keepAwakeStartedAt: t0.addingTimeInterval(-720), hasBuiltinDisplay: true, activeExternalDisplayCount: 0),
        // Mac mini with real physical external monitor
        DisplayPowerState(keepAwakeEnabled: false, hasBuiltinDisplay: false, activeExternalDisplayCount: 1, externalDisplayNames: ["Mi Monitor"]),
        DisplayPowerState(keepAwakeEnabled: true, keepAwakeAssertionActive: true, keepAwakeStartedAt: t0.addingTimeInterval(-720), hasBuiltinDisplay: false, activeExternalDisplayCount: 1, externalDisplayNames: ["Mi Monitor"]),
        DisplayPowerState(keepAwakeEnabled: true, keepAwakeAssertionActive: false, keepAwakePauseReason: .lowBattery, hasBuiltinDisplay: true, activeExternalDisplayCount: 1),
        // MacBook with session-disabled external monitor
        DisplayPowerState(keepAwakeEnabled: false, hasBuiltinDisplay: true, activeExternalDisplayCount: 0, disabledExternalDisplayCount: 1),
    ]
    let optCases: [OptimizationUIState] = [
        .idle,
        OptimizationUIState(phase: .running(stepIndex: 3, totalSteps: 6, currentStep: .browserAndElectronCaches, progressFraction: 0.5, reclaimedBytesSoFar: 5_000_000, removedItemsSoFar: 12, startedAt: t0), totalRuns: 1, lifetimeReclaimedBytes: 5_000_000),
    ]
    let updateCases: [EnvironmentUpdateUIState] = [
        .empty,
        EnvironmentUpdateUIState(phase: .idle, items: manyItems, lastCheckedAt: t0),
        EnvironmentUpdateUIState(phase: .idle, items: allUpToDateItems, lastCheckedAt: t0),
    ]

    for locale in [MonitorLocale.zhHans, MonitorLocale.en] {
        for disp in displayCases {
            for opt in optCases {
                for upd in updateCases {
                    // 1. Verify 380pt Popover (336pt safe inner width with scrollbar)
                    let pop = MacMonitorPresenter.popoverDocument(
                        snapshot: snap,
                        options: opts,
                        locale: locale,
                        optimization: opt,
                        updates: upd,
                        displayPower: disp,
                        now: t0
                    )
                    let popBlocks = try #require(pop["blocks"] as? [[String: Any]])
                    for block in popBlocks where (block["type"] as? String) == "actions" {
                        let items = try #require(block["items"] as? [[String: Any]])
                        #expect(items.count <= 3)
                        let estWidth = MacMonitorPresenter.estimatedActionBarWidth(items: items, compact: true)
                        #expect(estWidth <= 315.0, "Popover action bar overflowed (\(estWidth)pt) for locale=\(locale) items=\(items.map { $0["title"] ?? "" })")
                        let hasExtBtn = items.contains { ($0["id"] as? String) == "toggle-external-display" }
                        #expect(hasExtBtn == disp.hasAnyExternalDisplay)
                    }

                    // 2. Verify Main Page at min width 758pt (514pt safe inner width)
                    for expanded in [false, true] {
                        let page = MacMonitorPresenter.pageDocument(
                            snapshot: snap,
                            options: opts,
                            supportsBarsBlock: true,
                            locale: locale,
                            optimization: opt,
                            updates: upd,
                            displayPower: disp,
                            updatesExpanded: expanded,
                            now: t0
                        )
                        let headerActions = try #require(page["headerActions"] as? [[String: Any]])
                        #expect(headerActions.count <= 2)
                        let headerW = MacMonitorPresenter.estimatedActionBarWidth(items: headerActions, compact: false)
                        #expect(headerW <= 275.0, "Header actions too wide (\(headerW)pt) for locale=\(locale)")

                        let pageBlocks = try #require(page["blocks"] as? [[String: Any]])
                        // v2.8.1 Principle 4: zero floating `actions` blocks anywhere on the main page!
                        #expect(pageBlocks.contains { ($0["type"] as? String) == "actions" } == false)
                        let primaryCount = headerActions.filter { ($0["style"] as? String) == "primary" }.count
                        #expect(primaryCount <= 1)

                        let periphRows = (pageBlocks.first { ($0["id"] as? String) == "page-peripherals" }?["rows"] as? [[String: Any]]) ?? []
                        let hasExtRow = periphRows.contains { (($0["action"] as? [String: Any])?["id"] as? String) == "toggle-external-display" }
                        #expect(hasExtRow == disp.hasAnyExternalDisplay)

                        let hasKeepAwake = headerActions.contains { ($0["id"] as? String) == "toggle-keep-awake" }
                            || periphRows.contains { (($0["action"] as? [String: Any])?["id"] as? String) == "toggle-keep-awake" }
                        #expect(hasKeepAwake == true, "Keep Awake must stay accessible in headerActions or page-peripherals")
                    }
                }
            }
        }
    }

    // 3. Anti-bloat verification: collapsed page NEVER dumps 15-row update list above telemetry!
    let collapsedWithPending = MacMonitorPresenter.pageDocument(
        snapshot: snap,
        options: opts,
        supportsBarsBlock: true,
        locale: .zhHans,
        updates: EnvironmentUpdateUIState(phase: .idle, items: manyItems, lastCheckedAt: t0),
        updatesExpanded: false,
        now: t0
    )
    let blocksPendingCollapsed = try #require(collapsedWithPending["blocks"] as? [[String: Any]])
    #expect(blocksPendingCollapsed.contains { ($0["id"] as? String) == "page-updates-summary" } == true)
    #expect(blocksPendingCollapsed.contains { ($0["id"] as? String) == "page-updates" } == false)

    // Expanded shows tree-grouped list (2 group headers: AI Apps + CLIs, 15 indented item rows, plus 2 anchored footer rows = 19)
    let expandedWithPending = MacMonitorPresenter.pageDocument(
        snapshot: snap,
        options: opts,
        supportsBarsBlock: true,
        locale: .zhHans,
        updates: EnvironmentUpdateUIState(phase: .idle, items: manyItems, lastCheckedAt: t0),
        updatesExpanded: true,
        now: t0
    )
    let blocksPendingExpanded = try #require(expandedWithPending["blocks"] as? [[String: Any]])
    #expect(blocksPendingExpanded.contains { ($0["id"] as? String) == "page-updates-controls" } == false)
    let expandedList = try #require(blocksPendingExpanded.first { ($0["id"] as? String) == "page-updates" })
    let expandedRows = try #require(expandedList["rows"] as? [[String: Any]])
    #expect(expandedRows.count == 19)
    #expect(expandedRows.contains { ($0["id"] as? String) == "env-group-ai-apps" && ($0["indentLevel"] as? Int) == 0 })
    #expect(expandedRows.contains { ($0["id"] as? String) == "env-group-cli" && ($0["indentLevel"] as? Int) == 0 })
    #expect(expandedRows.filter { ($0["indentLevel"] as? Int) == 1 }.count == 15)
    #expect(expandedRows.contains { ($0["id"] as? String) == "env-recheck-row" })
    #expect(expandedRows.contains { ($0["id"] as? String) == "env-collapse-row" })

    // All up-to-date collapsed renders ONE quiet summary row at the very bottom (after page-processes)
    let collapsedAllLatest = MacMonitorPresenter.pageDocument(
        snapshot: snap,
        options: opts,
        supportsBarsBlock: true,
        locale: .zhHans,
        updates: EnvironmentUpdateUIState(phase: .idle, items: allUpToDateItems, lastCheckedAt: t0),
        updatesExpanded: false,
        now: t0
    )
    let blocksAllLatest = try #require(collapsedAllLatest["blocks"] as? [[String: Any]])
    let procIdx = try #require(blocksAllLatest.firstIndex { ($0["id"] as? String) == "page-processes" })
    let updIdx = try #require(blocksAllLatest.firstIndex { ($0["id"] as? String) == "page-updates" })
    #expect(updIdx > procIdx)
    #expect((blocksAllLatest[updIdx]["rows"] as? [[String: Any]])?.count == 1)
}

@Test("Only measured versions at or above the requested update count as installed")
func environmentUpdatesRequireReadback() throws {
    struct Fixture: EnvironmentItemUpdating {
        func update(item: EnvironmentSoftwareItem, silent: Bool) -> AtomicAppBundleInstaller.InstallResult { .installed }
        func verifyInstalledVersion(for item: EnvironmentSoftwareItem) -> String? {
            ["same": "1.0.0", "old": "0.8", "partial": "1.0.2", "beta": "1.3.0-beta",
             "bad": "unknown", "right": " v1.1.0,99 ", "newer": "1.1.1"][item.id]
        }
    }
    let items = ["missing", "same", "old", "partial", "beta", "bad", "right", "newer"].map {
        EnvironmentSoftwareItem(id: $0, name: $0, kind: .cli, sourceLabel: "npm",
            installedVersion: "1.0.0", latestVersion: "1.1.0", updateSource: .homebrewFormula(name: $0),
            status: .updateAvailable)
    }
    let coordinator = EnvironmentUpdateCoordinator(scanner: MockEnvScanner(items: items),
        itemUpdater: Fixture(), minStepDurationSeconds: 0)
    let done = DispatchSemaphore(value: 0)
    let started = coordinator.triggerCheck(now: .now, silentAutoUpdateAfterCheck: true, onStateChange: { _ in },
        onSilentCompleted: { summary in
            #expect(summary.updatedCount == 2)
            #expect(summary.failedCount == 6)
            #expect(Set(summary.updatedNames) == ["right", "newer"])
            done.signal()
        })
    try #require(started)
    try #require(done.wait(timeout: .now() + 5) == .success)
    let observed = coordinator.currentState(now: .now).items
    #expect(observed.first { $0.id == "right" }?.installedVersion == "1.1.0")
    #expect(observed.first { $0.id == "newer" }?.installedVersion == "1.1.1")
    for entry in observed where !["right", "newer"].contains(entry.id) {
        if case .failed = entry.status {} else { Issue.record("Unverified success: \(entry.id)") }
        #expect(entry.updatedAt == nil)
    }
    #expect(observed.first { $0.id == "missing" }?.installedVersion == "1.0.0")
}

@Test("App replacement rejects wrong, changed, redirected or non-upgrading targets")
func atomicReplaceProtectsChangedTargets() throws {
    let root = try makeIsolatedTempDir("identity")
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    let id = "com.example.sample"
    func fixture(_ name: String, _ version: String, _ identifier: String = "com.example.sample") throws -> URL {
        let url = root.appendingPathComponent("\(name).app", isDirectory: true)
        let contents = url.appendingPathComponent("Contents", isDirectory: true)
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(fromPropertyList:
            ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": version], format: .xml, options: 0)
        try info.write(to: contents.appendingPathComponent("Info.plist"))
        return url
    }
    let next = try fixture("Next", "2.0")
    let wrongID = try fixture("Other", "1.0", "com.example.other")
    let same = try fixture("Same", "2.0")
    let newer = try fixture("Newer", "3.0")
    let link = root.appendingPathComponent("Link.app")
    try fm.createSymbolicLink(at: link, withDestinationURL: try fixture("Real", "1.0"))
    for target in [wrongID, same, newer, link] {
        let info = target.appendingPathComponent("Contents/Info.plist")
        let before = try Data(contentsOf: info)
        let result = AtomicAppBundleInstaller.atomicReplaceApp(stagedAppURL: next,
            targetAppURL: target, expectedBundleID: id, verifyCodesign: false)
        #expect(result != .installed)
        #expect(try Data(contentsOf: info) == before)
    }
    let changing = try fixture("Changing", "1.0")
    let replacement = try fixture("Replacement", "4.0")
    let marker = replacement.appendingPathComponent("do-not-delete")
    try Data([1]).write(to: marker)
    let result = AtomicAppBundleInstaller.atomicReplaceApp(stagedAppURL: next,
        targetAppURL: changing, expectedBundleID: id, verifyCodesign: false,
        teamIdentifierProvider: { url in
            if url == changing, fm.fileExists(atPath: replacement.path) {
                try? fm.moveItem(at: changing, to: root.appendingPathComponent("before-change"))
                try? fm.moveItem(at: replacement, to: changing)
            }
            return "TEAM"
        })
    #expect(result != .installed)
    #expect(fm.fileExists(atPath: changing.appendingPathComponent("do-not-delete").path))
    let missingProbe = AtomicAppBundleInstaller.downloadAndInstall(downloadURL: "https://example.invalid/test.pkg",
        sha256: nil, sha512Base64: nil, targetAppURL: changing, expectedBundleID: id,
        appName: "Example", silent: true, runningBundleIDsProvider: MockRunningAppsProvider(ids: nil))
    #expect(missingProbe == .deferredRunning)
}

@Test("A shared binary name never authorizes a private package for automatic updates")
func updateEligibilityUsesExactPackage() {
    #expect(EnvironmentUpdateAlgorithms.isCuratedAICLI("@openai/codex"))
    #expect(!EnvironmentUpdateAlgorithms.isCuratedAICLI("@private/codex"))
    #expect(!EnvironmentUpdateAlgorithms.isCuratedAICLI("vendor/claude"))
}

@Test("A truncated process list or inherited pipe never counts as a complete result")
func boundedCommandPreservesCompleteness() throws {
    let truncated = BoundedCommandRunner.run(executable: "/usr/bin/head", arguments: ["-c", "2100000", "/dev/zero"])
    #expect(truncated == nil)
    let started = ProcessInfo.processInfo.systemUptime
    let status = BoundedCommandRunner.runWithResult(executable: "/bin/sh",
        arguments: ["-c", "sleep 2 & printf ok"], timeoutSeconds: 0.25, captureStderr: true)
    #expect(ProcessInfo.processInfo.systemUptime - started < 1.6)
    #expect(status?.timedOut == true || status == nil)
}

@Test("Read candidate versions only from official HTTPS hosts without local or numeric aliases")
func environmentRejectsAmbiguousSources() throws {
    for candidate in ["https://localhost./x", "https://127.1/x", "https://[::ffff:127.0.0.1]/x", "https://user@example.com/file"] {
        let url = try #require(URL(string: candidate))
        #expect(!BoundedHTTPSClient.isSafeExternalHTTPSURL(url))
    }
    #expect(BoundedHTTPSClient.isSafeExternalHTTPSURL(try #require(URL(string:"https://fc.example.com/x"))))
}

@Test("Read installed versions from local manager results, without contacting a registry")
func environmentLocalVersionProbes() throws {
    let home = try makeIsolatedTempDir("observed-versions")
    defer { try? FileManager.default.removeItem(at: home) }
    let probe = LiveEnvironmentItemUpdater(homeDirectory: home)
    let tool = home.appendingPathComponent("probe")
    func run(_ source: EnvironmentUpdateSource, _ output: String, exit: Int = 0) throws -> String? {
        let script = "#!/bin/sh\nprintf '%s\\n' '\(output)'\nexit \(exit)\n"
        try Data(script.utf8).write(to: tool, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let item = EnvironmentSoftwareItem(id: "a", name: "codex", kind: .cli,
            sourceLabel: "CLI", installedVersion: "1.0", latestVersion: "2.0", updateSource: source)
        return probe.verifyInstalledVersion(for: item)
    }
    let npm = EnvironmentUpdateSource.npmGlobal(package: "@openai/codex", npmExecutable: tool.path, binDir: home.path)
    let listing = #"{"dependencies":{"other":{"version":"10"},"@openai/codex":{"version":"1.5.1"}}}"#
    #expect(try run(npm, listing) == "1.5.1")
    #expect(try run(npm, listing, exit: 1) == nil)
    #expect(try run(.pnpmGlobal(package: "@openai/codex", pnpmExecutable: tool.path, binDir: home.path),
                    "[\(listing)]") == "1.5.1")
    #expect(try run(.uvTool(package: "aider", uvExecutable: tool.path), "aider v1.9.0") == "1.9.0")
    #expect(try run(.pipxTool(package: "aider", pipxExecutable: tool.path),
        #"{"venvs":{"aider":{"metadata":{"main_package":{"package_version":"1.2.5"}}}}}"#) == "1.2.5")
    #expect(try run(.cargoCrate(crate: "codex", cargoExecutable: tool.path), "codex v1.1.1:") == "1.1.1")
    let cli = EnvironmentUpdateSource.standaloneCLI(executablePath: tool.path, upgradeArgs: [], extraPathDir: nil)
    #expect(try run(cli, "codex 1.1.2", exit: 1) == nil)
    #expect(try run(cli, "codex 1.1.2") == "1.1.2")
    let url = home.appendingPathComponent(".bun/install/global/node_modules/@openai/codex/package.json")
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(#"{"name":"@openai/codex","version":"1.4.0"}"#.utf8).write(to: url)
    #expect(try run(.bunGlobal(package: "@openai/codex", bunExecutable: tool.path, binDir: home.path), "") == "1.4.0")
    #expect(EnvironmentUpdateAlgorithms.installedBunVersion(package: "../../other", home: home) == nil)
}
