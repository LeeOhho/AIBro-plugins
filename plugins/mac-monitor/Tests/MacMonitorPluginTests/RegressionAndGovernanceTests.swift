import CoreGraphics
import Foundation
import Testing
@testable import MacMonitorCore

// MARK: - Regression Tests for v2.1.0 Fixes (External Display Recovery, Updater Security, Direction A, Persistence)

final class MockDisplayHardwareBackend: DisplayHardwareBackend, @unchecked Sendable {
    private let lock = NSLock()
    var topology: DisplayTopologySnapshot
    var bootTimeSeconds: Int64
    var onSetEnabled: (@Sendable ([CGDirectDisplayID], Bool) -> [CGDirectDisplayID])?
    var setEnabledCalls: [(ids: [CGDirectDisplayID], enabled: Bool)] = []
    var sleepCalls = 0

    init(topology: DisplayTopologySnapshot, bootTimeSeconds: Int64 = 1_700_000_000) {
        self.topology = topology
        self.bootTimeSeconds = bootTimeSeconds
    }

    func inspectTopology(trackedDisabledIDs: Set<CGDirectDisplayID>) -> DisplayTopologySnapshot {
        lock.withLock { topology }
    }

    func setDisplaysEnabled(_ displayIDs: [CGDirectDisplayID], enabled: Bool) -> [CGDirectDisplayID] {
        let handler: (@Sendable ([CGDirectDisplayID], Bool) -> [CGDirectDisplayID])? = lock.withLock {
            setEnabledCalls.append((displayIDs, enabled))
            return onSetEnabled
        }
        return handler?(displayIDs, enabled) ?? displayIDs
    }

    func sleepDisplaysNow() -> Bool {
        lock.withLock { sleepCalls += 1 }
        return true
    }

    func currentBootTimeSeconds() -> Int64 {
        lock.withLock { bootTimeSeconds }
    }
}

@Test("LiveDisplayPowerController keeps re-enable option after fast offline teardown, async teardown, plugin restart, and partial unplug")
func liveDisplayPowerControllerExternalRecoveryRegression() throws {
    let dataDir = try makeIsolatedTempDir("display-recovery")
    defer { try? FileManager.default.removeItem(at: dataDir) }

    let builtinID: CGDirectDisplayID = 1
    let extID: CGDirectDisplayID = 2
    let t0 = Date(timeIntervalSince1970: 7_000_000)

    // Case 1: Fast offline teardown — `CGSConfigureDisplayEnabled(..., false)` immediately drops extID from CGGetOnlineDisplayList!
    let fastBackend = MockDisplayHardwareBackend(
        topology: DisplayTopologySnapshot(
            allOnlineIDs: [builtinID, extID],
            hasBuiltinActive: true,
            activeExternalIDs: [extID],
            inactiveExternalIDs: [],
            externalNames: ["Studio Display"],
            mainDisplayID: builtinID
        ),
        bootTimeSeconds: 1_700_000_100
    )
    fastBackend.onSetEnabled = { [weak fastBackend] ids, enabled in
        if !enabled {
            // Simulate real Apple Silicon WindowServer: disabled display disappears from CGGetOnlineDisplayList immediately!
            fastBackend?.topology = DisplayTopologySnapshot(
                allOnlineIDs: [builtinID],
                hasBuiltinActive: true,
                activeExternalIDs: [],
                inactiveExternalIDs: [],
                externalNames: [],
                mainDisplayID: builtinID
            )
        } else {
            fastBackend?.topology = DisplayTopologySnapshot(
                allOnlineIDs: [builtinID, extID],
                hasBuiltinActive: true,
                activeExternalIDs: [extID],
                inactiveExternalIDs: [],
                externalNames: ["Studio Display"],
                mainDisplayID: builtinID
            )
        }
        return ids
    }

    let controller = LiveDisplayPowerController(backend: fastBackend, disableGraceSeconds: 2.5)
    controller.configureDataDirectory(dataDir.path)

    let offRes = controller.toggleOrSleepExternalDisplay(now: t0)
    #expect(offRes.success == true)
    #expect(offRes.mode == "external_disabled")

    // Immediately after turning off (even though extID vanished from CGGetOnlineDisplayList), UI MUST still show restore option!
    let stateAfterOff = controller.currentState(now: t0.addingTimeInterval(0.01))
    #expect(stateAfterOff.hasAnyExternalDisplay == true)
    #expect(stateAfterOff.externalDisplaySessionDisabled == true)
    #expect(stateAfterOff.disabledExternalDisplayCount == 1)
    #expect(stateAfterOff.externalDisplayNames == ["Studio Display"])

    // Also stays intact well past the grace window while still offline!
    let stateLater = controller.currentState(now: t0.addingTimeInterval(60.0))
    #expect(stateLater.hasAnyExternalDisplay == true)
    #expect(stateLater.externalDisplaySessionDisabled == true)

    // Case 2: Plugin restarts on the SAME boot -> persisted state restores the "Enable External Display" control!
    let restartedController = LiveDisplayPowerController(backend: fastBackend, disableGraceSeconds: 2.5)
    restartedController.configureDataDirectory(dataDir.path)
    let stateAfterRestart = restartedController.currentState(now: t0.addingTimeInterval(65.0))
    #expect(stateAfterRestart.hasAnyExternalDisplay == true)
    #expect(stateAfterRestart.externalDisplaySessionDisabled == true)
    #expect(stateAfterRestart.externalDisplayNames == ["Studio Display"])

    // Clicking toggle re-enables the offline display ID without filtering it out via allOnlineIDs!
    let onRes = restartedController.toggleOrSleepExternalDisplay(now: t0.addingTimeInterval(70.0))
    #expect(onRes.success == true)
    #expect(onRes.mode == "external_enabled")
    let stateAfterOn = restartedController.currentState(now: t0.addingTimeInterval(71.0))
    #expect(stateAfterOn.externalDisplaySessionDisabled == false)
    #expect(stateAfterOn.activeExternalDisplayCount == 1)

    // Case 3: Async teardown — WindowServer still reports extID active for 200ms after disable returns.
    let asyncBackend = MockDisplayHardwareBackend(
        topology: DisplayTopologySnapshot(
            allOnlineIDs: [builtinID, extID],
            hasBuiltinActive: true,
            activeExternalIDs: [extID],
            inactiveExternalIDs: [],
            externalNames: ["Mi Monitor"],
            mainDisplayID: builtinID
        ),
        bootTimeSeconds: 1_700_000_100
    )
    let asyncController = LiveDisplayPowerController(backend: asyncBackend, disableGraceSeconds: 2.5)
    #expect(asyncController.toggleOrSleepExternalDisplay(now: t0).mode == "external_disabled")
    // 100ms later, backend still reports activeExternalIDs=[extID] -> grace window prevents wiping tracked ID!
    let stateDuringAsync = asyncController.currentState(now: t0.addingTimeInterval(0.1))
    #expect(stateDuringAsync.externalDisplaySessionDisabled == true)
    #expect(stateDuringAsync.activeExternalDisplayCount == 0)
    // If monitor genuinely stays active AFTER grace window (e.g. user re-enabled in System Settings), state auto-clears.
    let stateAfterExternalWake = asyncController.currentState(now: t0.addingTimeInterval(5.0))
    #expect(stateAfterExternalWake.externalDisplaySessionDisabled == false)
    #expect(stateAfterExternalWake.activeExternalDisplayCount == 1)

    // Case 4: After system reboot (bootTime changes), stale persisted disabled state is discarded cleanly.
    let rebootDir = try makeIsolatedTempDir("display-reboot")
    defer { try? FileManager.default.removeItem(at: rebootDir) }
    let preRebootController = LiveDisplayPowerController(backend: fastBackend, disableGraceSeconds: 2.5)
    preRebootController.configureDataDirectory(rebootDir.path)
    _ = preRebootController.toggleOrSleepExternalDisplay(now: t0)

    let postRebootBackend = MockDisplayHardwareBackend(
        topology: DisplayTopologySnapshot(
            allOnlineIDs: [builtinID],
            hasBuiltinActive: true,
            activeExternalIDs: [],
            inactiveExternalIDs: [],
            externalNames: [],
            mainDisplayID: builtinID
        ),
        bootTimeSeconds: 1_700_099_999 // Different boot!
    )
    let postRebootController = LiveDisplayPowerController(backend: postRebootBackend, disableGraceSeconds: 2.5)
    postRebootController.configureDataDirectory(rebootDir.path)
    #expect(postRebootController.currentState(now: t0.addingTimeInterval(100)).hasAnyExternalDisplay == false)

    // Case 5: If user physically unplugged the disabled display and clicks restore -> clears zombie state cleanly.
    let unpluggedBackend = MockDisplayHardwareBackend(
        topology: DisplayTopologySnapshot(
            allOnlineIDs: [builtinID, extID],
            hasBuiltinActive: true,
            activeExternalIDs: [extID],
            inactiveExternalIDs: [],
            externalNames: ["Dell"],
            mainDisplayID: builtinID
        )
    )
    unpluggedBackend.onSetEnabled = { [weak unpluggedBackend] ids, enabled in
        if !enabled {
            unpluggedBackend?.topology = DisplayTopologySnapshot(
                allOnlineIDs: [builtinID],
                hasBuiltinActive: true,
                activeExternalIDs: [],
                inactiveExternalIDs: [],
                externalNames: [],
                mainDisplayID: builtinID
            )
            return ids
        }
        return [] // Simulate unplugged monitor refusing re-enable
    }
    let unpluggedController = LiveDisplayPowerController(backend: unpluggedBackend, disableGraceSeconds: 2.5)
    #expect(unpluggedController.toggleOrSleepExternalDisplay(now: t0).mode == "external_disabled")
    let failedRestore = unpluggedController.toggleOrSleepExternalDisplay(now: t0.addingTimeInterval(10))
    #expect(failedRestore.success == false)
    #expect(failedRestore.mode == "restore_failed")
    #expect(unpluggedController.currentState(now: t0.addingTimeInterval(11)).hasAnyExternalDisplay == false)
}

@Test("Updater enforces AI-only silent auto-update scope, TeamID signing check, chronological Cask arm64 ranking, and HTTPS SSRF guard")
func updaterSecurityScopeAndParserHardening() throws {
    // 1. Silent auto-update guardrail: general system formulae & breaking major SemVer upgrades are excluded
    let postgres = EnvironmentSoftwareItem(
        id: "brew-postgresql",
        name: "postgresql",
        kind: .cli,
        sourceLabel: "Homebrew",
        installedVersion: "16.1",
        latestVersion: "17.0",
        updateSource: .homebrewFormula(name: "postgresql"),
        status: .updateAvailable,
        silentAutoUpdateEligible: EnvironmentUpdateAlgorithms.isCuratedAICLI("postgresql")
    )
    #expect(postgres.silentAutoUpdateEligible == false)
    #expect(postgres.canOneClickUpdate == true)
    #expect(postgres.canSilentAutoUpdate == false)

    let claudePatch = EnvironmentSoftwareItem(
        id: "npm-@anthropic-ai/claude-code",
        name: "@anthropic-ai/claude-code",
        kind: .cli,
        sourceLabel: "npm",
        installedVersion: "2.1.10",
        latestVersion: "2.1.12",
        updateSource: .npmGlobal(package: "@anthropic-ai/claude-code", npmExecutable: "/opt/homebrew/bin/npm", binDir: "/opt/homebrew/bin"),
        status: .updateAvailable,
        silentAutoUpdateEligible: EnvironmentUpdateAlgorithms.isCuratedAICLI("@anthropic-ai/claude-code")
    )
    #expect(claudePatch.canSilentAutoUpdate == true)

    let claudeMajorJump = EnvironmentSoftwareItem(
        id: "npm-claude-major",
        name: "@anthropic-ai/claude-code",
        kind: .cli,
        sourceLabel: "npm",
        installedVersion: "2.9.0",
        latestVersion: "3.0.0",
        updateSource: .npmGlobal(package: "@anthropic-ai/claude-code", npmExecutable: "/opt/homebrew/bin/npm", binDir: "/opt/homebrew/bin"),
        status: .updateAvailable,
        silentAutoUpdateEligible: true
    )
    #expect(claudeMajorJump.canOneClickUpdate == true)
    #expect(claudeMajorJump.canSilentAutoUpdate == false)

    // 2. Homebrew Cask JSON arm64 variation chooses newer macOS codename (tahoe > sequoia > sonoma > ventura), NOT alphabetical
    let caskJSON = """
    {
      "version": "1.0.0",
      "url": "https://cdn.example.com/x64.zip",
      "variations": {
        "arm64_ventura": { "version": "1.0.0", "url": "https://cdn.example.com/ventura.zip" },
        "arm64_sonoma": { "version": "1.1.0", "url": "https://cdn.example.com/sonoma.zip" },
        "arm64_sequoia": { "version": "1.2.0", "url": "https://cdn.example.com/sequoia.zip" },
        "arm64_tahoe": { "version": "1.3.0", "url": "https://cdn.example.com/tahoe.zip" }
      }
    }
    """.data(using: .utf8)!
    let parsedCask = try #require(EnvironmentUpdateAlgorithms.parseHomebrewCaskJSON(caskJSON, preferArm64: true))
    #expect(parsedCask.version == "1.3.0")
    #expect(parsedCask.downloadURL == "https://cdn.example.com/tahoe.zip")

    // 3. ChatGPT / ChatGPT Classic / Codex descriptors stay cleanly separated
    #expect(AIDesktopAppCatalog.match(bundleID: "com.openai.codex", appFileName: "ChatGPT.app")?.homebrewCaskToken == "chatgpt")
    #expect(AIDesktopAppCatalog.match(bundleID: "com.openai.chat", appFileName: "ChatGPT.app")?.homebrewCaskToken == "chatgpt-classic")
    #expect(AIDesktopAppCatalog.match(bundleID: "com.openai.codex.desktop", appFileName: "Codex.app")?.homebrewCaskToken == "codex-app")

    // 4. Codesign TeamIdentifier parser + atomicReplaceApp TeamID mismatch rejection
    let sampleCodesign = "Executable=/Applications/App.app/Contents/MacOS/App\nTeamIdentifier=ABCDE12345\n"
    #expect(EnvironmentUpdateAlgorithms.parseCodesignTeamIdentifier(sampleCodesign) == "ABCDE12345")
    #expect(EnvironmentUpdateAlgorithms.parseCodesignTeamIdentifier("TeamIdentifier=not set\n") == nil)

    let root = try makeIsolatedTempDir("teamid")
    defer { try? FileManager.default.removeItem(at: root) }
    let fm = FileManager.default
    func makeApp(_ name: String) throws -> URL {
        let app = root.appendingPathComponent("\(name).app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        try fm.createDirectory(at: contents, withIntermediateDirectories: true)
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleIdentifier": "com.example.ai",
                               "CFBundleShortVersionString": name.hasSuffix("Installed") ? "1.0.0" : "2.0.0"],
            format: .xml,
            options: 0
        )
        try data.write(to: contents.appendingPathComponent("Info.plist"))
        return app
    }
    let installedApp = try makeApp("Installed")
    let spoofedApp = try makeApp("Spoofed")
    let teamMismatch = AtomicAppBundleInstaller.atomicReplaceApp(
        stagedAppURL: spoofedApp,
        targetAppURL: installedApp,
        expectedBundleID: "com.example.ai",
        verifyCodesign: false,
        teamIdentifierProvider: { url in url == installedApp ? "LEGITTEAM1" : "EVILTEAM99" }
    )
    if case let .failed(reason) = teamMismatch {
        #expect(reason.contains("签名主体"))
        #expect(EnvironmentUpdateAlgorithms.localizedFailureReason(reason, locale: .en).contains("Team ID"))
    } else {
        Issue.record("Expected TeamIdentifier mismatch failure, got \(teamMismatch)")
    }

    // 4b. An unsigned / ad-hoc installed app has no publisher identity to pin, and
    // `codesign --verify` alone is satisfied by any self-signed bundle — so the swap
    // must require either a verified checksum or a Gatekeeper-approved bundle.
    let unsignedInstalled = try makeApp("UnsignedInstalled")
    let unsignedStaged = try makeApp("UnsignedStaged")
    let unsignedRefusal = AtomicAppBundleInstaller.atomicReplaceApp(
        stagedAppURL: unsignedStaged,
        targetAppURL: unsignedInstalled,
        expectedBundleID: "com.example.ai",
        verifyCodesign: false,
        teamIdentifierProvider: { _ in nil },
        digestVerified: false
    )
    if case let .failed(reason) = unsignedRefusal {
        #expect(reason.contains("发布方"))
    } else {
        Issue.record("Expected refusal for an unsigned app without a verified digest, got \(unsignedRefusal)")
    }
    // A pinned checksum that already verified is a valid substitute for a Team ID.
    let digestAllowed = AtomicAppBundleInstaller.atomicReplaceApp(
        stagedAppURL: unsignedStaged,
        targetAppURL: unsignedInstalled,
        expectedBundleID: "com.example.ai",
        verifyCodesign: false,
        teamIdentifierProvider: { _ in nil },
        digestVerified: true
    )
    #expect(digestAllowed == .installed)

    // 5. HTTPS SSRF / downgrade URL validator & GitHub redirect tag parser
    #expect(BoundedHTTPSClient.isSafeExternalHTTPSURL(URL(string: "https://formulae.brew.sh/api/cask/chatgpt.json")!) == true)
    #expect(BoundedHTTPSClient.isSafeExternalHTTPSURL(URL(string: "http://formulae.brew.sh/api/cask/chatgpt.json")!) == false)
    #expect(BoundedHTTPSClient.isSafeExternalHTTPSURL(URL(string: "https://127.0.0.1/evil")!) == false)
    #expect(BoundedHTTPSClient.isSafeExternalHTTPSURL(URL(string: "https://[::1]/evil")!) == false)
    #expect(BoundedHTTPSClient.isSafeExternalHTTPSURL(URL(string: "https://192.168.1.5/evil")!) == false)
    #expect(BoundedHTTPSClient.isSafeExternalHTTPSURL(URL(string: "https://169.254.169.254/latest")!) == false)
    #expect(EnvironmentUpdateAlgorithms.parseGitHubRedirectLocationTag("https://github.com/astral-sh/uv/releases/tag/v0.14.2") == "0.14.2")
}

@Test("Protocol, Direction A tone/hero discipline, hostCapabilities gating, processSort persistence, and 7-day build cache protection")
func protocolVisualSpecPersistenceAndBuildCacheSafety() throws {
    let t0 = Date(timeIntervalSince1970: 8_000_000)
    let snap = makeFixtureSnapshot(now: t0)
    let opts = MonitorOptions()
    let allowedMenuBarTones: Set<String> = ["neutral", "healthy", "warning", "critical"]

    // 1. Menu bar tones strictly match PluginMenuBarTone across idle, updating, and optimizing phases
    let runningUpdate = EnvironmentUpdateUIState(
        phase: .updating(stepIndex: 1, totalSteps: 2, currentName: "ChatGPT", progressFraction: 0.4, updatedSoFar: 0, wasSilent: false),
        items: [],
        lastCheckedAt: t0
    )
    let runningOpt = OptimizationUIState(
        phase: .running(stepIndex: 2, totalSteps: 6, currentStep: .browserAndElectronCaches, progressFraction: 0.35, reclaimedBytesSoFar: 0, removedItemsSoFar: 0, startedAt: t0)
    )
    for (optState, updState) in [(OptimizationUIState.idle, EnvironmentUpdateUIState.empty), (.idle, runningUpdate), (runningOpt, .empty)] {
        let mb = MacMonitorPresenter.menuBarPayload(snapshot: snap, options: opts, locale: .en, optimization: optState, updates: updState, now: t0)
        let tone = try #require(mb["tone"] as? String)
        #expect(allowedMenuBarTones.contains(tone), "Invalid menuBar tone: \(tone)")
    }

    // 2. Main page NEVER emits more than 1 hero block even when both update & optimization finished recently
    let doneUpd = EnvironmentUpdateUIState(
        phase: .finished(
            summary: EnvironmentUpdateSummary(completedAt: t0, updatedCount: 1, deferredCount: 0, failedCount: 0, totalAttempted: 1, durationSeconds: 2.0, wasSilent: false, updatedNames: ["ChatGPT", "uv"]),
            dismissed: false
        ),
        items: [],
        lastCheckedAt: t0
    )
    let doneOpt = OptimizationUIState(
        phase: .finished(
            summary: OptimizationSummary(completedAt: t0, succeededSteps: 6, totalSteps: 6, reclaimedBytes: 2_000_000, removedItems: 5, durationSeconds: 1.2, totalRuns: 1, lifetimeReclaimedBytes: 2_000_000),
            dismissed: false
        )
    )
    let pageEN = MacMonitorPresenter.pageDocument(
        snapshot: snap,
        options: opts,
        supportsBarsBlock: true,
        locale: .en,
        optimization: doneOpt,
        updates: doneUpd,
        now: t0
    )
    let pageBlocks = try #require(pageEN["blocks"] as? [[String: Any]])
    let heroBlocks = pageBlocks.filter { ($0["type"] as? String) == "hero" }
    #expect(heroBlocks.count == 1)
    // English list joiner uses ", " instead of Chinese "、"
    let heroSub = try #require(heroBlocks[0]["subtitle"] as? String)
    #expect(heroSub.contains("ChatGPT, uv"))
    #expect(!heroSub.contains("、"))

    // 3. Server respects `hostCapabilities` (`ui.bars`) and persists `processSort` across restarts
    let dataDir = try makeIsolatedTempDir("server-prefs")
    defer { try? FileManager.default.removeItem(at: dataDir) }

    let captured1 = CapturedMessages()
    let server1 = MacMonitorServer(collector: MockCollector(snapshot: snap), writer: { captured1.append($0) }, enableTimer: false)
    server1.handleMessageSync([
        "id": "h1",
        "method": "plugin.handshake",
        "params": [
            "hostVersion": "1.1.0",
            "hostCapabilities": ["ui.bars", "ui.bentoMetrics"],
            "dataDirectory": dataDir.path,
        ],
    ], now: t0)
    server1.handleMessageSync(["id": "p1", "method": "page.render", "params": [:]], now: t0.addingTimeInterval(0.05))
    let p1 = try #require(captured1.all().first { ($0["id"] as? String) == "p1" }?["result"] as? [String: Any])
    let p1Blocks = try #require(p1["blocks"] as? [[String: Any]])
    #expect(p1Blocks.contains { ($0["type"] as? String) == "bars" } == true)

    // Toggle sort to memory -> persisted in dataDirectory/ui-prefs.json
    server1.handleMessageSync(["id": "s1", "method": "page.action", "params": ["actionId": "toggle-sort"]], now: t0.addingTimeInterval(0.1))

    let captured2 = CapturedMessages()
    let server2 = MacMonitorServer(collector: MockCollector(snapshot: snap), writer: { captured2.append($0) }, enableTimer: false)
    server2.handleMessageSync([
        "id": "h2",
        "method": "plugin.handshake",
        "params": [
            "hostVersion": "1.4.0",
            "hostCapabilities": ["ui.bentoMetrics"], // explicitly without ui.bars
            "dataDirectory": dataDir.path,
        ],
    ], now: t0.addingTimeInterval(1.0))
    server2.handleMessageSync(["id": "p2", "method": "page.render", "params": [:]], now: t0.addingTimeInterval(1.05))
    let p2 = try #require(captured2.all().first { ($0["id"] as? String) == "p2" }?["result"] as? [String: Any])
    let p2Blocks = try #require(p2["blocks"] as? [[String: Any]])
    #expect(p2Blocks.contains { ($0["type"] as? String) == "bars" } == false)
    let procsBlock = try #require(p2Blocks.first { ($0["id"] as? String) == "page-processes" })
    #expect((procsBlock["title"] as? String)?.contains("内存") == true)

    // 4. Build cache 7-day protection: hot go-build cache (2h old) stays warm; stale cache (10d old) is reclaimed
    let fakeHome = try makeIsolatedTempDir("dev-cache-age")
    defer { try? FileManager.default.removeItem(at: fakeHome) }
    let fm = FileManager.default
    let goCache = fakeHome.appendingPathComponent("Library/Caches/go-build", isDirectory: true)
    try fm.createDirectory(at: goCache, withIntermediateDirectories: true)
    let hotObj = goCache.appendingPathComponent("hot.a")
    let staleObj = goCache.appendingPathComponent("stale.a")
    try Data(repeating: 0x01, count: 4096).write(to: hotObj)
    try Data(repeating: 0x02, count: 8192).write(to: staleObj)
    try fm.setAttributes([.modificationDate: t0.addingTimeInterval(-7200)], ofItemAtPath: hotObj.path)
    try fm.setAttributes([.modificationDate: t0.addingTimeInterval(-10 * 86_400)], ofItemAtPath: staleObj.path)

    let devPlan = SafeDirectorySweeper.planDeveloperToolCacheCleanup(homeDirectory: fakeHome, now: t0)
    let devRes = SafeDirectorySweeper.execute(plan: devPlan)
    #expect(devRes.removedCount == 1)
    #expect(devRes.reclaimedBytes == 8192)
    #expect(fm.fileExists(atPath: hotObj.path))
    #expect(!fm.fileExists(atPath: staleObj.path))
}

@Test("Zero-state display discovery finds external monitors disabled before plugin upgrade with zero false positives on unused pipes")
func zeroStateDisabledExternalDisplayDiscovery() {
    let builtin = RawDisplayDescriptor(
        id: 1,
        isBuiltin: true,
        isActive: true,
        isOnline: true,
        isMain: true,
        vendorID: 1552,
        modelID: 41_000,
        physicalWidthMM: 302,
        physicalHeightMM: 196,
        hasNonZeroUUID: true,
        ioLocation: "IOService:/AppleARMPE/disp0/IOMobileFramebufferShim",
        productName: "Color LCD"
    )
    let studioSig = PhysicalExternalDisplaySignature(
        vendorID: 1552,
        productID: 44_001,
        productName: "Studio Display",
        transport: "DP"
    )

    // Case 1: Disabled on v2.0.1 (no persisted trackedDisabledIDs!), left CGGetOnlineDisplayList,
    // physicalSize dropped to (0, 0), but CoreDisplay still has VendorID/UUID + IOMobileFramebuffer signature.
    let disabledWithInfo = RawDisplayDescriptor(
        id: 2,
        isBuiltin: false,
        isActive: false,
        isOnline: false,
        vendorID: 1552,
        modelID: 44_001,
        physicalWidthMM: 0,
        physicalHeightMM: 0,
        hasNonZeroUUID: true,
        transportType: 1,
        ioLocation: "IOService:/AppleARMPE/dispext0/IOMobileFramebufferShim",
        productName: "Studio Display"
    )
    let topo1 = DisplayPowerControllerLogic.classifyDisplays(
        rawDisplays: [builtin, disabledWithInfo],
        onlineIDs: [1],
        trackedDisabledIDs: [],
        hardwareSignaturesAvailable: true,
        hardwareSignatures: [studioSig]
    )
    #expect(topo1.activeExternalIDs.isEmpty)
    #expect(topo1.inactiveExternalIDs == [2])
    #expect(topo1.externalNames == ["Studio Display"])

    // Case 2: WindowServer zeroed out VendorID & UUID on the disabled CGS slot (id=2) and there is another
    // empty dispext pipe (id=3), while IOMobileFramebuffer still reports 1 physically wired DP monitor!
    let zeroedExtPipe1 = RawDisplayDescriptor(
        id: 2,
        isBuiltin: false,
        isActive: false,
        isOnline: false,
        vendorID: 0,
        modelID: 0,
        physicalWidthMM: 0,
        physicalHeightMM: 0,
        hasNonZeroUUID: false,
        transportType: 0,
        ioLocation: "IOService:/AppleARMPE/dispext0@28000000/IOMobileFramebufferShim"
    )
    let zeroedExtPipe2 = RawDisplayDescriptor(
        id: 3,
        isBuiltin: false,
        isActive: false,
        isOnline: false,
        vendorID: 0,
        modelID: 0,
        physicalWidthMM: 0,
        physicalHeightMM: 0,
        hasNonZeroUUID: false,
        transportType: 0,
        ioLocation: "IOService:/AppleARMPE/dispext1@0/IOMobileFramebufferShim"
    )
    let topo2 = DisplayPowerControllerLogic.classifyDisplays(
        rawDisplays: [builtin, zeroedExtPipe1, zeroedExtPipe2],
        onlineIDs: [1],
        trackedDisabledIDs: [],
        hardwareSignaturesAvailable: true,
        hardwareSignatures: [studioSig]
    )
    #expect(topo2.activeExternalIDs.isEmpty)
    #expect(topo2.inactiveExternalIDs == [2, 3])
    #expect(topo2.disabledExternalDisplayCountOverride == 1)
    #expect(topo2.externalNames == ["Studio Display"])

    // Verify LiveDisplayPowerController exposes exact count=1, shows "Enable External Display", and restores via candidates!
    let zeroStateBackend = MockDisplayHardwareBackend(topology: topo2)
    zeroStateBackend.onSetEnabled = { [weak zeroStateBackend] ids, enabled in
        guard enabled else { return ids }
        // Only pipe 2 actually wakes; pipe 3 is empty and returns failure.
        let woke = ids.filter { $0 == 2 }
        if !woke.isEmpty {
            zeroStateBackend?.topology = DisplayTopologySnapshot(
                allOnlineIDs: [1, 2],
                hasBuiltinActive: true,
                activeExternalIDs: [2],
                inactiveExternalIDs: [],
                externalNames: ["Studio Display"],
                mainDisplayID: 1
            )
        }
        return woke
    }
    let ctrl = LiveDisplayPowerController(backend: zeroStateBackend)
    let stBefore = ctrl.currentState(now: .now)
    #expect(stBefore.hasAnyExternalDisplay == true)
    #expect(stBefore.externalDisplaySessionDisabled == true)
    #expect(stBefore.disabledExternalDisplayCount == 1)
    let wakeRes = ctrl.toggleOrSleepExternalDisplay(now: .now)
    #expect(wakeRes.success == true)
    #expect(wakeRes.mode == "external_enabled")
    let stAfter = ctrl.currentState(now: .now)
    #expect(stAfter.externalDisplaySessionDisabled == false)
    #expect(stAfter.activeExternalDisplayCount == 1)

    // Case 3: MacBook with NO external monitor plugged in + 2 unused dispext pipes -> ZERO false positives!
    let topoUnplugged = DisplayPowerControllerLogic.classifyDisplays(
        rawDisplays: [builtin, zeroedExtPipe1, zeroedExtPipe2],
        onlineIDs: [1],
        trackedDisabledIDs: [],
        hardwareSignaturesAvailable: true,
        hardwareSignatures: []
    )
    #expect(topoUnplugged.activeExternalIDs.isEmpty)
    #expect(topoUnplugged.inactiveExternalIDs.isEmpty)
    #expect(topoUnplugged.disabledExternalDisplayCountOverride == nil)

    // Case 4: Virtual dummy & AirPlay inactive entries are strictly rejected even with non-zero UUID!
    let virtualInactive = RawDisplayDescriptor(
        id: 9,
        isBuiltin: false,
        isActive: false,
        isOnline: true,
        vendorID: 1234,
        modelID: 5678,
        physicalWidthMM: 500,
        physicalHeightMM: 300,
        isVirtualDevice: true,
        hasNonZeroUUID: true,
        ioLocation: "IOService:/virtual/dispext9"
    )
    let airplayInactive = RawDisplayDescriptor(
        id: 10,
        isBuiltin: false,
        isActive: false,
        isOnline: true,
        vendorID: 1552,
        modelID: 9999,
        physicalWidthMM: 500,
        physicalHeightMM: 300,
        isAirPlay: true,
        hasNonZeroUUID: true,
        ioLocation: "IOService:/airplay/dispext10"
    )
    let topoVirtual = DisplayPowerControllerLogic.classifyDisplays(
        rawDisplays: [builtin, virtualInactive, airplayInactive],
        onlineIDs: [1, 9, 10],
        trackedDisabledIDs: [],
        hardwareSignaturesAvailable: true,
        hardwareSignatures: []
    )
    #expect(topoVirtual.activeExternalIDs.isEmpty)
    #expect(topoVirtual.inactiveExternalIDs.isEmpty)
}

@Test("DisplayPower never falsely reports external display disabled when active, mirrored, re-ID'd, or alongside ghost CGS slots")
func displayPowerRejectsFalseDisabledStatesWhenExternalIsActive() throws {
    let extIOPath = "IOService:/AppleARMPE/arm-io/dispext0@28000000/IOMobileFramebufferShim"
    let ghostIOPath = "IOService:/AppleARMPE/arm-io/dispext1@0/IOMobileFramebufferShim"

    let builtin = RawDisplayDescriptor(
        id: 1, isBuiltin: true, isActive: true, isOnline: true, isMain: true,
        vendorID: 0x0610, modelID: 0xA050, physicalWidthMM: 345, physicalHeightMM: 223,
        hasNonZeroUUID: true
    )

    // Case 1: Active external monitor + stale cached CGS ghost slot with same vendor/model & non-zero UUID
    //         -> MUST report 1 active, 0 disabled (NEVER stuck on "开启外接屏"!)
    let activeExt = RawDisplayDescriptor(
        id: 3, isBuiltin: false, isActive: true, isOnline: true,
        vendorID: 25001, modelID: 12300, physicalWidthMM: 598, physicalHeightMM: 340,
        hasNonZeroUUID: true, transportType: 1, ioLocation: extIOPath, productName: "Mi Monitor"
    )
    let staleGhostSlot = RawDisplayDescriptor(
        id: 2, isBuiltin: false, isActive: false, isOnline: false,
        vendorID: 25001, modelID: 12300, physicalWidthMM: 0, physicalHeightMM: 0,
        hasNonZeroUUID: true, transportType: 1, ioLocation: ghostIOPath, productName: "Old Cached"
    )
    let sig1 = PhysicalExternalDisplaySignature(vendorID: 25001, productID: 12300, productName: "Mi Monitor", transport: "DP", ioPath: extIOPath)
    let topoGhost = DisplayPowerControllerLogic.classifyDisplays(
        rawDisplays: [builtin, activeExt, staleGhostSlot],
        onlineIDs: [1, 3],
        trackedDisabledIDs: [],
        hardwareSignaturesAvailable: true,
        hardwareSignatures: [sig1]
    )
    #expect(topoGhost.activeExternalIDs == [3])
    #expect(topoGhost.inactiveExternalIDs.isEmpty)
    #expect(topoGhost.disabledExternalDisplayCountOverride == nil)
    #expect(topoGhost.unmatchedHardwareExternalCount == 0)

    // Case 2: Mirror Mode (active external monitor has isMirrorSlave == true) -> MUST consume signature & report 0 disabled!
    let mirroredExt = RawDisplayDescriptor(
        id: 3, isBuiltin: false, isActive: true, isOnline: true, isMirrorSlave: true,
        vendorID: 25001, modelID: 12300, physicalWidthMM: 598, physicalHeightMM: 340,
        hasNonZeroUUID: true, transportType: 1, ioLocation: extIOPath, productName: "Mi Monitor"
    )
    let topoMirror = DisplayPowerControllerLogic.classifyDisplays(
        rawDisplays: [builtin, mirroredExt],
        onlineIDs: [1, 3],
        trackedDisabledIDs: [],
        hardwareSignaturesAvailable: true,
        hardwareSignatures: [sig1]
    )
    #expect(topoMirror.activeExternalIDs == [3])
    #expect(topoMirror.inactiveExternalIDs.isEmpty)
    #expect(topoMirror.disabledExternalDisplayCountOverride == nil)

    // Case 3: EDID LegacyManufacturerID differs from CGDisplayVendorNumber, matched by exact ioPath -> 1 active, 0 disabled!
    let mismatchedSig = PhysicalExternalDisplaySignature(vendorID: 99999, productID: 88888, productName: "LG HDR", transport: "HDMI", ioPath: extIOPath)
    let topoIOPath = DisplayPowerControllerLogic.classifyDisplays(
        rawDisplays: [builtin, activeExt],
        onlineIDs: [1, 3],
        trackedDisabledIDs: [],
        hardwareSignaturesAvailable: true,
        hardwareSignatures: [mismatchedSig]
    )
    #expect(topoIOPath.activeExternalIDs == [3])
    #expect(topoIOPath.inactiveExternalIDs.isEmpty)
    #expect(topoIOPath.disabledExternalDisplayCountOverride == nil)

    // Case 4: Persisted stale displayID=2 when monitor woke/replugged under NEW displayID=4 -> auto-prunes stale ID & flips back to "关闭外接屏"!
    let dataDir = try makeIsolatedTempDir("display-reid")
    defer { try? FileManager.default.removeItem(at: dataDir) }

    final class ReIDBackend: DisplayHardwareBackend, @unchecked Sendable {
        let lock = NSLock()
        var currentPhase = 0 // 0=active id 2, 1=disabled id 2, 2=woke on new id 4
        func currentBootTimeSeconds() -> Int64 { 1_750_000_000 }
        func sleepDisplaysNow() -> Bool { true }
        func inspectTopology(trackedDisabledIDs: Set<CGDirectDisplayID>) -> DisplayTopologySnapshot {
            let phase = lock.withLock { currentPhase }
            switch phase {
            case 0:
                return DisplayTopologySnapshot(allOnlineIDs: [1, 2], hasBuiltinActive: true, activeExternalIDs: [2], inactiveExternalIDs: [], externalNames: ["Dell"], hardwareSignaturesAvailable: true, unmatchedHardwareExternalCount: 0)
            case 1:
                return DisplayTopologySnapshot(allOnlineIDs: [1], hasBuiltinActive: true, activeExternalIDs: [], inactiveExternalIDs: Array(trackedDisabledIDs), externalNames: ["Dell"], hardwareSignaturesAvailable: true, unmatchedHardwareExternalCount: 1)
            default:
                return DisplayTopologySnapshot(allOnlineIDs: [1, 4], hasBuiltinActive: true, activeExternalIDs: [4], inactiveExternalIDs: Array(trackedDisabledIDs), externalNames: ["Dell"], hardwareSignaturesAvailable: true, unmatchedHardwareExternalCount: 0)
            }
        }
        func setDisplaysEnabled(_ displayIDs: [CGDirectDisplayID], enabled: Bool) -> [CGDirectDisplayID] {
            lock.withLock { currentPhase = enabled ? 2 : 1 }
            return displayIDs
        }
    }

    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let reIDBackend = ReIDBackend()
    let ctrl = LiveDisplayPowerController(backend: reIDBackend, disableGraceSeconds: 2.0, enableGraceSeconds: 2.0)
    ctrl.configureDataDirectory(dataDir.path)
    let offRes = ctrl.toggleOrSleepExternalDisplay(now: t0)
    #expect(offRes.mode == "external_disabled")
    #expect(ctrl.currentState(now: t0.addingTimeInterval(0.5)).externalDisplaySessionDisabled == true)

    // User replugs monitor -> macOS assigns NEW CGDirectDisplayID=4 while persisted tracked ID was 2
    reIDBackend.lock.withLock { reIDBackend.currentPhase = 2 }
    let healed = ctrl.currentState(now: t0.addingTimeInterval(3.0))
    #expect(healed.externalDisplaySessionDisabled == false)
    #expect(healed.disabledExternalDisplayCount == 0)
    #expect(healed.activeExternalDisplayCount == 1)

    // Case 5: Post-enable grace window prevents immediate snap-back to "开启外接屏" while WindowServer wakes monitor asynchronously
    final class SlowWakeBackend: DisplayHardwareBackend, @unchecked Sendable {
        let lock = NSLock()
        var awake = false
        func currentBootTimeSeconds() -> Int64 { 1_750_000_000 }
        func sleepDisplaysNow() -> Bool { true }
        func inspectTopology(trackedDisabledIDs: Set<CGDirectDisplayID>) -> DisplayTopologySnapshot {
            let isAwake = lock.withLock { awake }
            if isAwake {
                return DisplayTopologySnapshot(allOnlineIDs: [1, 2], hasBuiltinActive: true, activeExternalIDs: [2], inactiveExternalIDs: [], externalNames: ["Dell"], hardwareSignaturesAvailable: true, unmatchedHardwareExternalCount: 0)
            }
            return DisplayTopologySnapshot(allOnlineIDs: [1], hasBuiltinActive: true, activeExternalIDs: [], inactiveExternalIDs: [2], externalNames: ["Dell"], disabledExternalDisplayCountOverride: 1, hardwareSignaturesAvailable: true, unmatchedHardwareExternalCount: 1)
        }
        func setDisplaysEnabled(_ displayIDs: [CGDirectDisplayID], enabled: Bool) -> [CGDirectDisplayID] {
            // Simulate WindowServer returning .success before isActive flips to 1!
            return displayIDs
        }
    }
    let slowWake = SlowWakeBackend()
    let ctrl2 = LiveDisplayPowerController(backend: slowWake, disableGraceSeconds: 2.0, enableGraceSeconds: 2.0)
    #expect(ctrl2.currentState(now: t0).externalDisplaySessionDisabled == true)
    let wakeRes = ctrl2.toggleOrSleepExternalDisplay(now: t0)
    #expect(wakeRes.mode == "external_enabled")
    // 0.1s later (WindowServer still waking!) -> grace window prevents snap-back to disabled!
    let immediatelyAfterEnable = ctrl2.currentState(now: t0.addingTimeInterval(0.1))
    #expect(immediatelyAfterEnable.externalDisplaySessionDisabled == false)
    #expect(immediatelyAfterEnable.hasAnyExternalDisplay == true)
}

@Test("Tier-1 AI junk cleaner reclaims updater zips, new-arch AI caches, MCP _npx, and old browser/CLI versions while protecting runtimes and live DBs")
func tier1AIUpdaterAndMultiVersionCleanupAndRuntimeProtection() throws {
    let fakeHome = try makeIsolatedTempDir("tier1-ai-junk")
    defer { try? FileManager.default.removeItem(at: fakeHome) }
    let fm = FileManager.default
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let tenDaysAgo = now.addingTimeInterval(-10 * 86_400)
    let sixHoursAgo = now.addingTimeInterval(-6 * 3_600)

    // 1. Updater residuals: generic *-updater (>48h cleaned, <48h preserved!), *.ShipIt, BundleMigration, electron
    let dsUpdater = fakeHome.appendingPathComponent("Library/Caches/@deepseek-aidsh-desktop-updater", isDirectory: true)
    let dsPending = dsUpdater.appendingPathComponent("pending", isDirectory: true)
    let shipItFresh = fakeHome.appendingPathComponent("Library/Caches/com.anysphere.sand.ShipIt/update.today", isDirectory: true)
    let shipItStale = fakeHome.appendingPathComponent("Library/Caches/com.anysphere.sand.ShipIt/update.old", isDirectory: true)
    let workbuddyMig = fakeHome.appendingPathComponent("Library/Caches/com.tencent.workbuddy.mac.BundleMigration/backups/v1", isDirectory: true)
    let electronCache = fakeHome.appendingPathComponent("Library/Caches/electron/abc", isDirectory: true)
    for d in [dsPending, shipItFresh, shipItStale, workbuddyMig, electronCache] {
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
    }
    let dsZip1 = dsUpdater.appendingPathComponent("update.zip")
    let dsZip2 = dsPending.appendingPathComponent("update.zip")
    let freshShipFile = shipItFresh.appendingPathComponent("App.app")
    let staleShipFile = shipItStale.appendingPathComponent("App.app")
    let migFile = workbuddyMig.appendingPathComponent("backup.bin")
    let electronZip = electronCache.appendingPathComponent("electron-v30.zip")
    for f in [dsZip1, dsZip2, freshShipFile, staleShipFile, migFile, electronZip] {
        try Data(repeating: 0xAA, count: 8192).write(to: f)
    }
    for f in [dsZip1, dsZip2, staleShipFile, shipItStale, migFile, workbuddyMig, electronZip] {
        try fm.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: f.path)
    }
    try fm.setAttributes([.modificationDate: sixHoursAgo], ofItemAtPath: freshShipFile.path)
    try fm.setAttributes([.modificationDate: sixHoursAgo], ofItemAtPath: shipItFresh.path)

    let updaterPlan = SafeDirectorySweeper.planAIUpdaterResidualsCleanup(homeDirectory: fakeHome, now: now, runningBundleIDs: [])
    let updaterRes = SafeDirectorySweeper.execute(plan: updaterPlan)
    #expect(updaterRes.removedCount == 5) // dsZip1, dsZip2, shipItStale, workbuddyMig, electronZip
    #expect(!fm.fileExists(atPath: dsZip1.path))
    #expect(!fm.fileExists(atPath: dsZip2.path))
    #expect(!fm.fileExists(atPath: shipItStale.path))
    #expect(fm.fileExists(atPath: freshShipFile.path)) // Today's pending ShipIt update MUST stay!
    #expect(!fm.fileExists(atPath: workbuddyMig.path))
    #expect(!fm.fileExists(atPath: electronZip.path))

    // 2. New-arch AI caches: ego lite, Codex Partitions, GraphiteDawnCache, Antigravity Partitions (preserving Cookies!)
    let egoCache = fakeHome.appendingPathComponent("Library/Caches/Citro Labs/ego lite/Profile 1/Cache/Cache_Data", isDirectory: true)
    let codexPartCache = fakeHome.appendingPathComponent("Library/Caches/Codex/Default/Partitions/p1/Cache/Cache_Data", isDirectory: true)
    let agPartCache = fakeHome.appendingPathComponent("Library/Application Support/Antigravity/Partitions/p1/Cache/Cache_Data", isDirectory: true)
    let agPartCookies = fakeHome.appendingPathComponent("Library/Application Support/Antigravity/Partitions/p1/Cookies")
    let agGraphite = fakeHome.appendingPathComponent("Library/Application Support/Antigravity/GraphiteDawnCache", isDirectory: true)
    for d in [egoCache, codexPartCache, agPartCache, agGraphite] {
        try fm.createDirectory(at: d, withIntermediateDirectories: true)
    }
    let egoBlob = egoCache.appendingPathComponent("f1")
    let codexPartBlob = codexPartCache.appendingPathComponent("f2")
    let agPartBlob = agPartCache.appendingPathComponent("f3")
    let agGraphiteBlob = agGraphite.appendingPathComponent("shader.bin")
    for f in [egoBlob, codexPartBlob, agPartBlob, agGraphiteBlob, agPartCookies] {
        try Data(repeating: 0xBB, count: 4096).write(to: f)
        try fm.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: f.path)
    }
    let browserRes = SafeDirectorySweeper.execute(
        plan: SafeDirectorySweeper.planBrowserAndElectronCacheCleanup(homeDirectory: fakeHome, now: now, runningBundleIDs: [])
    )
    #expect(browserRes.removedCount == 4)
    #expect(!fm.fileExists(atPath: egoBlob.path))
    #expect(!fm.fileExists(atPath: codexPartBlob.path))
    #expect(!fm.fileExists(atPath: agPartBlob.path))
    #expect(!fm.fileExists(atPath: agGraphiteBlob.path))
    #expect(fm.fileExists(atPath: agPartCookies.path)) // Partition Cookies NEVER touched!

    // 3. Agent temps, MCP _npx, Playwright multi-version dedup, Claude old binaries + STRICT runtime/DB protection!
    let codexTmp = fakeHome.appendingPathComponent(".codex/.tmp/stale.tmp")
    let codexRuntime = fakeHome.appendingPathComponent(".cache/codex-runtimes/codex-primary-runtime/bin")
    let zcodeTools = fakeHome.appendingPathComponent(".zcode/preinstalled-tools/node")
    let zcodePatcher = fakeHome.appendingPathComponent(".zcode/patcher-backups/app.asar.4.1.2.clean")
    let codexDB = fakeHome.appendingPathComponent(".codex/logs_2.sqlite")
    let npxOld = fakeHome.appendingPathComponent(".npm/_npx/deadbeef/pkg.js")
    let pwOld = fakeHome.appendingPathComponent("Library/Caches/ms-playwright/chromium-1148/chrome")
    let pwNew = fakeHome.appendingPathComponent("Library/Caches/ms-playwright/chromium-1161/chrome")
    let claudeOld = fakeHome.appendingPathComponent(".local/share/claude/versions/1.0.10")
    let claudeNew = fakeHome.appendingPathComponent(".local/share/claude/versions/1.0.20")
    for f in [codexTmp, codexRuntime, zcodeTools, zcodePatcher, codexDB, npxOld, pwOld, pwNew, claudeOld, claudeNew] {
        try fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0xCC, count: 4096).write(to: f)
        try fm.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: f.path)
    }
    try fm.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: npxOld.deletingLastPathComponent().path)
    try fm.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: pwOld.deletingLastPathComponent().path)
    try fm.setAttributes([.modificationDate: tenDaysAgo], ofItemAtPath: pwNew.deletingLastPathComponent().path)

    let aiRes = SafeDirectorySweeper.execute(
        plan: SafeDirectorySweeper.planAIToolArtifactsCleanup(homeDirectory: fakeHome, now: now, runningBundleIDs: [])
    )
    #expect(aiRes.removedCount == 4) // codexTmp, npxOld dir, pwOld dir, claudeOld binary
    #expect(!fm.fileExists(atPath: codexTmp.path))
    #expect(!fm.fileExists(atPath: npxOld.path))
    #expect(!fm.fileExists(atPath: pwOld.path))
    #expect(fm.fileExists(atPath: pwNew.path)) // Newest Playwright MUST stay!
    #expect(!fm.fileExists(atPath: claudeOld.path))
    #expect(fm.fileExists(atPath: claudeNew.path)) // Newest Claude binary MUST stay!
    // Protected runtimes, patcher backups & SQLite DB MUST NEVER be touched by Tier-1!
    #expect(fm.fileExists(atPath: codexRuntime.path))
    #expect(fm.fileExists(atPath: zcodeTools.path))
    #expect(fm.fileExists(atPath: zcodePatcher.path))
    #expect(fm.fileExists(atPath: codexDB.path))
}

@Test("Tier-2 AIStorageGovernance scans bloat accurately, protects active sessions/running apps, defaults to Trash, and wires native form actions")
func tier2AIStorageGovernanceScanTrashRevealAndServerFlow() throws {
    let fakeHome = try makeIsolatedTempDir("tier2-ai-storage")
    defer { try? FileManager.default.removeItem(at: fakeHome) }
    let fm = FileManager.default
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let fortyDaysAgo = now.addingTimeInterval(-40 * 86_400)
    let twoDaysAgo = now.addingTimeInterval(-2 * 86_400)
    let tenMinsAgo = now.addingTimeInterval(-600)

    // 1. Codex sessions: 1 old rollout (40d) + 1 fresh rollout (2d)
    let codexSessionDir = fakeHome.appendingPathComponent(".codex/sessions/2026/10", isDirectory: true)
    try fm.createDirectory(at: codexSessionDir, withIntermediateDirectories: true)
    let oldRollout = codexSessionDir.appendingPathComponent("old.jsonl")
    let freshRollout = codexSessionDir.appendingPathComponent("fresh.jsonl")
    try Data(repeating: 0x11, count: 16_384).write(to: oldRollout)
    try Data(repeating: 0x22, count: 8_192).write(to: freshRollout)
    try fm.setAttributes([.modificationDate: fortyDaysAgo], ofItemAtPath: oldRollout.path)
    try fm.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: freshRollout.path)

    // 2. Antigravity brain: 1 old conversation .system_generated (40d) + 1 active conversation (<1h -> MUST NEVER be cleaned!)
    let agOldSysGen = fakeHome.appendingPathComponent(".gemini/antigravity/brain/conv-old/.system_generated", isDirectory: true)
    let agLiveSysGen = fakeHome.appendingPathComponent(".gemini/antigravity/brain/conv-live/.system_generated", isDirectory: true)
    try fm.createDirectory(at: agOldSysGen, withIntermediateDirectories: true)
    try fm.createDirectory(at: agLiveSysGen, withIntermediateDirectories: true)
    let agOldPng = agOldSysGen.appendingPathComponent("shot.png")
    let agLivePng = agLiveSysGen.appendingPathComponent("live.png")
    try Data(repeating: 0x33, count: 12_288).write(to: agOldPng)
    try Data(repeating: 0x44, count: 12_288).write(to: agLivePng)
    try fm.setAttributes([.modificationDate: fortyDaysAgo], ofItemAtPath: agOldPng.path)
    try fm.setAttributes([.modificationDate: fortyDaysAgo], ofItemAtPath: agOldSysGen.deletingLastPathComponent().path)
    try fm.setAttributes([.modificationDate: tenMinsAgo], ofItemAtPath: agLivePng.path)
    try fm.setAttributes([.modificationDate: tenMinsAgo], ofItemAtPath: agLiveSysGen.deletingLastPathComponent().path)

    // 3. Orphan Cursor workspace vs alive Cursor workspace
    let aliveProject = fakeHome.appendingPathComponent("Projects/AliveApp", isDirectory: true)
    try fm.createDirectory(at: aliveProject, withIntermediateDirectories: true)
    let wsRoot = fakeHome.appendingPathComponent("Library/Application Support/Cursor/User/workspaceStorage", isDirectory: true)
    let orphanWS = wsRoot.appendingPathComponent("deadhash", isDirectory: true)
    let aliveWS = wsRoot.appendingPathComponent("alivehash", isDirectory: true)
    try fm.createDirectory(at: orphanWS, withIntermediateDirectories: true)
    try fm.createDirectory(at: aliveWS, withIntermediateDirectories: true)
    try Data("{\"folder\": \"file://\(fakeHome.path)/Projects/DeletedApp\"}".utf8).write(to: orphanWS.appendingPathComponent("workspace.json"))
    try Data(repeating: 0x55, count: 16_384).write(to: orphanWS.appendingPathComponent("state.vscdb"))
    try Data("{\"folder\": \"file://\(aliveProject.path)\"}".utf8).write(to: aliveWS.appendingPathComponent("workspace.json"))
    try Data(repeating: 0x66, count: 16_384).write(to: aliveWS.appendingPathComponent("state.vscdb"))

    // 4. Read-only SQLite DB advisory (never cleanable, revealOnly)
    let threadDB = fakeHome.appendingPathComponent(".codex/thread_history_1.sqlite")
    try Data(repeating: 0x77, count: 120 * 1_024).write(to: threadDB) // tested with small threshold below? Note DB min is 100MB in scan; check HF model instead!
    let hfModel = fakeHome.appendingPathComponent(".cache/huggingface/hub/models--qwen--demo/blobs/w.bin")
    try fm.createDirectory(at: hfModel.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 0x88, count: 32_768).write(to: hfModel)
    try fm.setAttributes([.modificationDate: fortyDaysAgo], ofItemAtPath: hfModel.path)

    let scanned = AIStorageScanner.scan(homeDirectory: fakeHome, now: now, minItemBytes: 4096, minModelBytes: 16_384)
    let codexItem = try #require(scanned.first { $0.id == "codex-sessions" })
    #expect(codexItem.bytesOlderThan7Days == 16_384)
    #expect(codexItem.bytesOlderThan30Days == 16_384)
    #expect(codexItem.bytes == 16_384 + 8_192)
    #expect(scanned.contains { $0.id == "antigravity-generated" })
    #expect(scanned.contains { $0.id == "orphan-workspaces-cursor" })
    #expect(scanned.contains { $0.id == "hf-model-models--qwen--demo" })

    // Running Codex blocks Codex session cleanup safely!
    let blockedOutcome = AIStorageScanner.executeClean(
        item: codexItem,
        homeDirectory: fakeHome,
        retention: .keep7Days,
        deleteMode: .trash,
        now: now,
        runningBundleIDs: ["com.openai.codex"]
    )
    #expect(blockedOutcome.succeeded == false)
    #expect(blockedOutcome.blockedByRunningApp == "Codex")
    #expect(fm.fileExists(atPath: oldRollout.path))

    // When Codex is closed, retention=.keep7Days + deleteMode=.trash moves ONLY oldRollout to Trash (via injectable handler) and preserves freshRollout!
    final class TrashBox: @unchecked Sendable {
        let lock = NSLock()
        var trashedPaths: [String] = []
    }
    let trashBox = TrashBox()
    let trashHandler: @Sendable (URL) throws -> Void = { url in
        trashBox.lock.withLock { trashBox.trashedPaths.append(url.path) }
        try FileManager.default.removeItem(at: url)
    }
    let cleanOutcome = AIStorageScanner.executeClean(
        item: codexItem,
        homeDirectory: fakeHome,
        retention: .keep7Days,
        deleteMode: .trash,
        now: now,
        runningBundleIDs: [],
        trashHandler: trashHandler
    )
    #expect(cleanOutcome.succeeded == true)
    #expect(cleanOutcome.removedItems == 1)
    #expect(cleanOutcome.reclaimedBytes == 16_384)
    #expect(!fm.fileExists(atPath: oldRollout.path))
    #expect(fm.fileExists(atPath: freshRollout.path))
    #expect(trashBox.lock.withLock { trashBox.trashedPaths.count } == 1)

    // Antigravity cleanup removes old .system_generated and NEVER touches <1h live conversation!
    let agItem = try #require(scanned.first { $0.id == "antigravity-generated" })
    let agOutcome = AIStorageScanner.executeClean(
        item: agItem,
        homeDirectory: fakeHome,
        retention: .all,
        deleteMode: .trash,
        now: now,
        runningBundleIDs: [],
        trashHandler: trashHandler
    )
    #expect(agOutcome.removedItems == 1)
    #expect(!fm.fileExists(atPath: agOldSysGen.path))
    #expect(fm.fileExists(atPath: agLivePng.path))

    // Orphan workspace cleanup removes deadhash and preserves alivehash!
    let orphanItem = try #require(scanned.first { $0.id == "orphan-workspaces-cursor" })
    let orphanOutcome = AIStorageScanner.executeClean(
        item: orphanItem,
        homeDirectory: fakeHome,
        retention: .all,
        deleteMode: .permanent,
        now: now,
        runningBundleIDs: []
    )
    #expect(orphanOutcome.removedItems == 1)
    #expect(!fm.fileExists(atPath: orphanWS.path))
    #expect(fm.fileExists(atPath: aliveWS.path))

    // Presenter emits native confirmation form defaulting to Trash (`"trash"`) for cleanable items
    let uiBlocks = MacMonitorPresenter.aiStorageGovernanceBlocks(
        state: AIStorageGovernanceUIState(items: [codexItem]),
        expanded: false,
        supportsFormAction: true,
        locale: .zhHans,
        now: now
    )
    let listBlock = try #require(uiBlocks.first { ($0["id"] as? String) == "page-ai-storage" })
    let row0 = try #require((listBlock["rows"] as? [[String: Any]])?.first)
    let action0 = try #require(row0["action"] as? [String: Any])
    #expect(action0["id"] as? String == "ai-storage-clean::codex-sessions")
    let form = try #require(action0["form"] as? [String: Any])
    let fields = try #require(form["fields"] as? [[String: Any]])
    let deleteField = try #require(fields.first { ($0["key"] as? String) == "deleteMode" })
    #expect(deleteField["defaultValue"] as? String == "trash")

}

@Test("Popover honours the one-screen rules: three-row cards, one primary action, proportional bars read in the same direction")
func popoverOneScreenRules() throws {
    let t0 = Date(timeIntervalSince1970: 9_000_000)
    let snapshot = makeFixtureSnapshot(now: t0)
    let popover = MacMonitorPresenter.popoverDocument(
        snapshot: snapshot, options: MonitorOptions(), locale: .zhHans,
        optimization: .idle, updates: .empty, displayPower: .initial, now: t0
    )
    let blocks = try #require(popover["blocks"] as? [[String: Any]])
    let metrics = try #require(blocks.first { ($0["id"] as? String) == "pop-metrics" })
    let items = try #require(metrics["items"] as? [[String: Any]])

    // 每张卡只允许「标签行 / 大号读数 / 一条比例图形」三段；细节文本留在主页面。
    for item in items {
        #expect(item["detail"] == nil, "\(item["id"] as? String ?? "?") 又多出一行 detail，弹层会重新长高")
    }

    // 两条比例轨道必须同向：都表示"已用"。之前磁盘按可用量填充，
    // 同一页一个读"用了多少"一个读"还剩多少"，没有任何标注能区分。
    let mem = try #require(items.first { ($0["id"] as? String) == "pm-mem" })
    let disk = try #require(items.first { ($0["id"] as? String) == "pm-disk" })
    #expect(mem["progress"] as? Double == snapshot.memory.usedFraction)
    #expect(disk["progress"] as? Double == snapshot.disks.first?.usedFraction)

    // 全页恰好一个 primary，且始终固定在「一键优化」上；常亮开启通过实心图标 + 文案表达，不抢主按钮位导致橙色跳位。
    let actions = try #require(blocks.first { ($0["id"] as? String) == "pop-actions" })
    let actionItems = try #require(actions["items"] as? [[String: Any]])
    #expect(actionItems.filter { ($0["style"] as? String) == "primary" }.count == 1)
    #expect(actionItems.first { ($0["id"] as? String) == "optimize-now" }?["style"] as? String == "primary")

    let awakeOn = DisplayPowerState(keepAwakeEnabled: true, keepAwakeAssertionActive: true)
    let awakePopover = MacMonitorPresenter.popoverDocument(
        snapshot: snapshot, options: MonitorOptions(), locale: .zhHans,
        optimization: .idle, updates: .empty, displayPower: awakeOn, now: t0
    )
    let awakeActions = try #require((awakePopover["blocks"] as? [[String: Any]])?
        .first { ($0["id"] as? String) == "pop-actions" }?["items"] as? [[String: Any]])
    #expect(awakeActions.filter { ($0["style"] as? String) == "primary" }.count == 1)
    #expect(awakeActions.first { ($0["id"] as? String) == "optimize-now" }?["style"] as? String == "primary")
    #expect(awakeActions.first { ($0["id"] as? String) == "toggle-keep-awake" }?["style"] as? String == "secondary")

    // 示波线必须归一化到 0...1 且保留共享对数刻度（不再把 0.4 的闲时曲线强拉到 1.0 满格）。
    let hero = try #require(blocks.first { $0["id"] as? String == "pop-hero" })
    if let trace = hero["sparkline"] as? [Double] {
        #expect(trace.allSatisfy { $0 >= 0 && $0 <= 1 })
        #expect(trace == snapshot.history.netRx)
    }
}

@Test("Display recovery tracks failed outputs across shutdown and refuses unrecorded disconnection")
func externalDisplayPartialRecovery() throws {
    let root = try makeIsolatedTempDir("partial-display")
    defer { try? FileManager.default.removeItem(at: root) }
    let topology = DisplayTopologySnapshot(allOnlineIDs: [1, 2, 3], hasBuiltinActive: true,
        activeExternalIDs: [2, 3], inactiveExternalIDs: [], externalNames: ["A", "B"], mainDisplayID: 1)
    let backend = MockDisplayHardwareBackend(topology: topology)
    let blocked = root.appendingPathComponent("not-a-directory")
    try Data([0]).write(to: blocked)
    let invalid = LiveDisplayPowerController(backend: backend)
    invalid.configureDataDirectory(blocked.path)
    #expect(!invalid.toggleOrSleepExternalDisplay().success)
    #expect(backend.setEnabledCalls.isEmpty)
    let controller = LiveDisplayPowerController(backend: backend)
    controller.configureDataDirectory(root.path)
    #expect(controller.toggleOrSleepExternalDisplay().success)
    backend.topology = DisplayTopologySnapshot(allOnlineIDs: [1, 2, 3], hasBuiltinActive: true,
        activeExternalIDs: [], inactiveExternalIDs: [2, 3], externalNames: ["A", "B"], mainDisplayID: 1)
    backend.onSetEnabled = { _, _ in [2] }
    #expect(!controller.toggleOrSleepExternalDisplay().success)
    backend.topology = DisplayTopologySnapshot(allOnlineIDs: [1, 2, 3], hasBuiltinActive: true,
        activeExternalIDs: [2], inactiveExternalIDs: [3], externalNames: ["A", "B"], mainDisplayID: 1)
    backend.onSetEnabled = { _, _ in [] }
    controller.shutdown()
    #expect(backend.setEnabledCalls.last?.ids == [3])
    let state = root.appendingPathComponent("display-power-state.json")
    let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any]
    #expect(saved?["displayIDs"] as? [Int] == [3])
}

@Test("Ignore list does not leak across profiles or silently accept failed persistence")
func ignoredStorageIsTransactional() throws {
    let root = try makeIsolatedTempDir("ignore-io")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = IgnoredItemsStore()
    store.configureDataDirectory(root.path)
    store.ignore("one")
    let target = root.appendingPathComponent("ignored-storage-items.json")
    try FileManager.default.removeItem(at: target)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
    store.ignore("two")
    #expect(store.ignoredIDs() == ["one"])
    store.configureDataDirectory(root.appendingPathComponent("next").path)
    #expect(store.ignoredIDs().isEmpty)
    let other = root.appendingPathComponent("bad")
    let original = Data("[{".utf8)
    try original.write(to: other)
    let invalid = IgnoredItemsStore(fileURL: other)
    invalid.ignore("no")
    #expect(invalid.ignoredIDs().isEmpty)
    #expect(try Data(contentsOf: other) == original)
}
