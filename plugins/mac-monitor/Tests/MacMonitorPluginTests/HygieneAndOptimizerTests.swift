import CoreGraphics
import Foundation
import Testing
@testable import MacMonitorCore

// MARK: - Silent One-Click Optimization, Safety Guardrails & Bilingual Tests

final class MockOptimizationRunner: OptimizationCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    var calls: [(executable: String, arguments: [String])] = []
    var receivedCancellation = false
    var shouldSucceed: @Sendable (String, [String]) -> Bool = { _, _ in true }

    func runCommand(
        executable: String,
        arguments: [String],
        timeoutSeconds: Double,
        cancellation: CommandCancellation?
    ) -> Bool {
        lock.withLock {
            calls.append((executable, arguments))
            if cancellation != nil {
                receivedCancellation = true
            }
        }
        return shouldSucceed(executable, arguments)
    }

    func recordedCalls() -> [(executable: String, arguments: [String])] {
        lock.withLock { calls }
    }
}

struct MockRunningAppsProvider: RunningAppBundleProviding {
    let ids: Set<String>?
    func activeBundleIdentifiers() -> Set<String>? { ids }
}

func makeIsolatedTempDir(_ name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("mac-monitor-tests-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Test("SafeDirectorySweeper respects age cutoffs, active apps, extension whitelist, and blocks symlink escapes")
func safeDirectorySweeperGuardrails() throws {
    let root = try makeIsolatedTempDir("sweeper")
    defer { try? FileManager.default.removeItem(at: root) }

    let savedDir = root.appendingPathComponent("Saved Application State", isDirectory: true)
    let diagDir = root.appendingPathComponent("DiagnosticReports", isDirectory: true)
    let outsideDir = root.appendingPathComponent("OutsideSecret", isDirectory: true)
    let fm = FileManager.default
    try fm.createDirectory(at: savedDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: diagDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: outsideDir, withIntermediateDirectories: true)

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let oldDate = now.addingTimeInterval(-45 * 86_400)
    let recentDate = now.addingTimeInterval(-5 * 86_400)

    // 1. Stale inactive .savedState -> MUST be planned & removed (all interior files old too)
    let staleApp = savedDir.appendingPathComponent("com.example.stale.savedState", isDirectory: true)
    try fm.createDirectory(at: staleApp, withIntermediateDirectories: true)
    let stalePlist = staleApp.appendingPathComponent("windows.plist")
    try Data(repeating: 0x41, count: 4096).write(to: stalePlist)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: stalePlist.path)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleApp.path)

    // 1b. .savedState whose folder mtime is old BUT interior windows.plist is recent -> MUST be preserved!
    let staleFolderFreshChild = savedDir.appendingPathComponent("com.example.freshchild.savedState", isDirectory: true)
    try fm.createDirectory(at: staleFolderFreshChild, withIntermediateDirectories: true)
    let freshChildPlist = staleFolderFreshChild.appendingPathComponent("windows.plist")
    try Data(repeating: 0x44, count: 4096).write(to: freshChildPlist)
    try fm.setAttributes([.modificationDate: recentDate], ofItemAtPath: freshChildPlist.path)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: staleFolderFreshChild.path)

    // 2. Old .savedState belonging to currently running app -> MUST be preserved
    let runningApp = savedDir.appendingPathComponent("com.example.active.savedState", isDirectory: true)
    try fm.createDirectory(at: runningApp, withIntermediateDirectories: true)
    let runningPlist = runningApp.appendingPathComponent("windows.plist")
    try Data(repeating: 0x42, count: 4096).write(to: runningPlist)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: runningPlist.path)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: runningApp.path)

    // 3. Recent inactive .savedState -> MUST be preserved
    let freshApp = savedDir.appendingPathComponent("com.example.recent.savedState", isDirectory: true)
    try fm.createDirectory(at: freshApp, withIntermediateDirectories: true)
    try fm.setAttributes([.modificationDate: recentDate], ofItemAtPath: freshApp.path)

    // 4. Symlink pointing outside base dir -> MUST NEVER be followed or removed
    let secretFile = outsideDir.appendingPathComponent("important.txt")
    try Data("keep".utf8).write(to: secretFile)
    let escapeLink = savedDir.appendingPathComponent("com.evil.escape.savedState")
    try fm.createSymbolicLink(at: escapeLink, withDestinationURL: outsideDir)

    let savedPlan = SafeDirectorySweeper.planSavedStateCleanup(
        baseDirectory: savedDir,
        now: now,
        minAgeDays: 30,
        runningBundleIDs: ["com.example.active"]
    )
    #expect(savedPlan.targets.count == 1)
    #expect(savedPlan.targets[0].url.lastPathComponent == "com.example.stale.savedState")
    #expect(savedPlan.totalBytes >= 4096)

    let savedResult = SafeDirectorySweeper.execute(plan: savedPlan, allowedBaseDirectory: savedDir)
    #expect(savedResult.removedCount == 1)
    #expect(savedResult.reclaimedBytes >= 4096)
    #expect(!fm.fileExists(atPath: staleApp.path))
    #expect(fm.fileExists(atPath: staleFolderFreshChild.path))
    #expect(fm.fileExists(atPath: runningApp.path))
    #expect(fm.fileExists(atPath: freshApp.path))
    #expect(fm.fileExists(atPath: secretFile.path))

    // Diagnostic reports tests
    let oldIPS = diagDir.appendingPathComponent("app-2026-01-01.ips")
    let recentCrash = diagDir.appendingPathComponent("app-recent.crash")
    let unrelatedTxt = diagDir.appendingPathComponent("notes.txt")
    try Data(repeating: 0x55, count: 4096).write(to: oldIPS)
    try Data(repeating: 0x56, count: 1024).write(to: recentCrash)
    try Data(repeating: 0x57, count: 1024).write(to: unrelatedTxt)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: oldIPS.path)
    try fm.setAttributes([.modificationDate: recentDate], ofItemAtPath: recentCrash.path)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: unrelatedTxt.path)

    let diagPlan = SafeDirectorySweeper.planDiagnosticReportsCleanup(baseDirectory: diagDir, now: now, minAgeDays: 14)
    #expect(diagPlan.targets.count == 1)
    #expect(diagPlan.targets[0].url.lastPathComponent == "app-2026-01-01.ips")

    let diagResult = SafeDirectorySweeper.execute(plan: diagPlan, allowedBaseDirectory: diagDir)
    #expect(diagResult.removedCount == 1)
    #expect(diagResult.reclaimedBytes >= 4096)
    #expect(!fm.fileExists(atPath: oldIPS.path))
    #expect(fm.fileExists(atPath: recentCrash.path))
    #expect(fm.fileExists(atPath: unrelatedTxt.path))

    // Rotated user logs (.log.1 & dated) should be matched while unrelated files stay untouched
    let logsDir = root.appendingPathComponent("Logs", isDirectory: true)
    let subLogDir = logsDir.appendingPathComponent("AppA/nested", isDirectory: true)
    try fm.createDirectory(at: subLogDir, withIntermediateDirectories: true)
    let rotatedLog = subLogDir.appendingPathComponent("worker.log.1")
    let datedLog = subLogDir.appendingPathComponent("worker.log.2026-01-01")
    let nonLog = subLogDir.appendingPathComponent("state.json")
    try Data(repeating: 0x61, count: 4096).write(to: rotatedLog)
    try Data(repeating: 0x62, count: 4096).write(to: datedLog)
    try Data("{}".utf8).write(to: nonLog)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: rotatedLog.path)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: datedLog.path)
    try fm.setAttributes([.modificationDate: oldDate], ofItemAtPath: nonLog.path)

    let logPlan = SafeDirectorySweeper.planGeneralUserLogsCleanup(logsDirectory: logsDir, now: now, minAgeDays: 7)
    let logRes = SafeDirectorySweeper.execute(plan: logPlan, allowedBaseDirectory: logsDir)
    #expect(logRes.removedCount == 2)
    #expect(!fm.fileExists(atPath: rotatedLog.path))
    #expect(!fm.fileExists(atPath: datedLog.path))
    #expect(fm.fileExists(atPath: nonLog.path))
}

@Test("Browser, Electron, dev, and AI artifact sweepers protect running apps, nested active caches, hardlinks, and completed models")
func deepCacheSweepersProtectUserData() throws {
    let fakeHome = try makeIsolatedTempDir("deep-caches")
    defer { try? FileManager.default.removeItem(at: fakeHome) }
    let fm = FileManager.default
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let oldTime = now.addingTimeInterval(-3600) // 1 hour ago (> 60s grace)
    let twoDaysAgo = now.addingTimeInterval(-2 * 86_400) // 2 days ago (< 7d build cache cutoff)
    let veryOldTime = now.addingTimeInterval(-25 * 86_400) // 25 days ago
    let recentWriteTime = now.addingTimeInterval(-10) // 10s ago (< 60s grace -> MUST skip)

    // 1. Running Chrome -> MUST be skipped completely and reported in skippedRunningAppNames
    let chromeCacheData = fakeHome.appendingPathComponent("Library/Caches/Google/Chrome/Default/Cache/Cache_Data", isDirectory: true)
    try fm.createDirectory(at: chromeCacheData, withIntermediateDirectories: true)
    let chromeBlob = chromeCacheData.appendingPathComponent("f_00001")
    try Data(repeating: 0xAA, count: 16_384).write(to: chromeBlob)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: chromeBlob.path)

    // 2. Inactive Electron app (Cherry Studio) with nested Code Cache/js (old dir mtime, one fresh + one old file)
    //    AND sensitive Cookies + Local Storage (MUST NEVER touch logins!)
    let cherryDir = fakeHome.appendingPathComponent("Library/Application Support/Cherry Studio", isDirectory: true)
    let cherryGPU = cherryDir.appendingPathComponent("GPUCache", isDirectory: true)
    let cherryCodeJS = cherryDir.appendingPathComponent("Code Cache/js", isDirectory: true)
    let cherryStorage = cherryDir.appendingPathComponent("Local Storage", isDirectory: true)
    try fm.createDirectory(at: cherryGPU, withIntermediateDirectories: true)
    try fm.createDirectory(at: cherryCodeJS, withIntermediateDirectories: true)
    try fm.createDirectory(at: cherryStorage, withIntermediateDirectories: true)
    let gpuEntry = cherryGPU.appendingPathComponent("data_0")
    let oldJS = cherryCodeJS.appendingPathComponent("old.bin")
    let freshJS = cherryCodeJS.appendingPathComponent("fresh.bin")
    let cookiesFile = cherryDir.appendingPathComponent("Cookies")
    let localStorageFile = cherryStorage.appendingPathComponent("auth.ldb")
    try Data(repeating: 0xCC, count: 8_192).write(to: gpuEntry)
    try Data(repeating: 0xCD, count: 4_096).write(to: oldJS)
    try Data(repeating: 0xCE, count: 4_096).write(to: freshJS)
    try Data("session-cookie".utf8).write(to: cookiesFile)
    try Data("auth-token".utf8).write(to: localStorageFile)
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: gpuEntry.path)
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: oldJS.path)
    try fm.setAttributes([.modificationDate: recentWriteTime], ofItemAtPath: freshJS.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: cherryCodeJS.path) // old parent dir mtime!
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: cookiesFile.path)
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: localStorageFile.path)

    // 3. Running Cursor -> MUST be skipped
    let cursorGPU = fakeHome.appendingPathComponent("Library/Application Support/Cursor/GPUCache", isDirectory: true)
    try fm.createDirectory(at: cursorGPU, withIntermediateDirectories: true)
    let cursorBlob = cursorGPU.appendingPathComponent("data_0")
    try Data(repeating: 0xC1, count: 8_192).write(to: cursorBlob)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: cursorBlob.path)

    let browserPlan = SafeDirectorySweeper.planBrowserAndElectronCacheCleanup(
        homeDirectory: fakeHome,
        now: now,
        runningBundleIDs: ["com.google.chrome", "com.todesktop.230313mzl4w4u92"]
    )
    #expect(browserPlan.skippedRunningAppNames == ["Chrome", "Cursor"])
    let browserRes = SafeDirectorySweeper.execute(plan: browserPlan)
    #expect(browserRes.removedCount == 2)
    #expect(browserRes.reclaimedBytes == 8_192 + 4_096)
    // Running apps untouched
    #expect(fm.fileExists(atPath: chromeBlob.path))
    #expect(fm.fileExists(atPath: cursorBlob.path))
    // Inactive Cherry Studio stale cache removed, fresh nested file & logins untouched!
    #expect(fm.fileExists(atPath: cherryGPU.path))
    #expect(!fm.fileExists(atPath: gpuEntry.path))
    #expect(!fm.fileExists(atPath: oldJS.path))
    #expect(fm.fileExists(atPath: freshJS.path))
    #expect(fm.fileExists(atPath: cookiesFile.path))
    #expect(fm.fileExists(atPath: localStorageFile.path))

    // 4. Developer caches:
    //    (a) Homebrew download archive (removed) vs Homebrew/api metadata (preserved)
    let brewDir = fakeHome.appendingPathComponent("Library/Caches/Homebrew", isDirectory: true)
    let brewAPIDir = brewDir.appendingPathComponent("api", isDirectory: true)
    try fm.createDirectory(at: brewAPIDir, withIntermediateDirectories: true)
    let bottle = brewDir.appendingPathComponent("foo.bottle.tar.gz")
    let brewAPI = brewAPIDir.appendingPathComponent("formula.jws.json")
    try Data(repeating: 0xDD, count: 32_768).write(to: bottle)
    try Data(repeating: 0xD1, count: 8_192).write(to: brewAPI)
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: bottle.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: brewAPI.path)

    //    (b) Xcode DerivedData:
    //        - OldApp: both dir and all interior files are 25d old -> REMOVED
    //        - ActiveOldRoot: top-level dir mtime is 25d old, BUT nested Build/Intermediates.noindex/unit.o is 2d old -> PRESERVED!
    let staleDD = fakeHome.appendingPathComponent("Library/Developer/Xcode/DerivedData/OldApp-abc", isDirectory: true)
    let activeOldRootDD = fakeHome.appendingPathComponent("Library/Developer/Xcode/DerivedData/ActiveApp-xyz", isDirectory: true)
    let activeNestedBuild = activeOldRootDD.appendingPathComponent("Build/Intermediates.noindex", isDirectory: true)
    try fm.createDirectory(at: staleDD, withIntermediateDirectories: true)
    try fm.createDirectory(at: activeNestedBuild, withIntermediateDirectories: true)
    let staleObj = staleDD.appendingPathComponent("Build.o")
    let activeObj = activeNestedBuild.appendingPathComponent("unit.o")
    try Data(repeating: 0xEE, count: 12_288).write(to: staleObj)
    try Data(repeating: 0xFF, count: 12_288).write(to: activeObj)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: staleObj.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: staleDD.path)
    try fm.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: activeObj.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: activeOldRootDD.path)

    //    (c) Nested `.npm/_cacache/content-v2`: old parent dir mtime, 1 fresh file (2d) + 1 stale file (25d)
    let npmContent = fakeHome.appendingPathComponent(".npm/_cacache/content-v2/sha512/aa", isDirectory: true)
    try fm.createDirectory(at: npmContent, withIntermediateDirectories: true)
    let npmFresh = npmContent.appendingPathComponent("fresh_pkg")
    let npmStale = npmContent.appendingPathComponent("stale_pkg")
    try Data(repeating: 0x12, count: 4_096).write(to: npmFresh)
    try Data(repeating: 0x13, count: 4_096).write(to: npmStale)
    try fm.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: npmFresh.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: npmStale.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: fakeHome.appendingPathComponent(".npm/_cacache/content-v2").path)

    //    (d) Active `go-build/0a` shard (recent dir mtime) containing stale file + fresh file
    let goShard = fakeHome.appendingPathComponent("Library/Caches/go-build/0a", isDirectory: true)
    try fm.createDirectory(at: goShard, withIntermediateDirectories: true)
    let goStale = goShard.appendingPathComponent("old-a")
    let goFresh = goShard.appendingPathComponent("new-a")
    try Data(repeating: 0x21, count: 4_096).write(to: goStale)
    try Data(repeating: 0x22, count: 4_096).write(to: goFresh)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: goStale.path)
    try fm.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: goFresh.path)

    //    (e) Hardlinked cache file (linkCount == 2): removed from cache without harming external link, reports 0 reclaimed bytes
    let externalProjectFile = fakeHome.appendingPathComponent("MyProject/node_modules/shared.bin")
    try fm.createDirectory(at: externalProjectFile.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 0x77, count: 16_384).write(to: externalProjectFile)
    let pnpmCache = fakeHome.appendingPathComponent("Library/Caches/pnpm/hardlinked.bin")
    try fm.createDirectory(at: pnpmCache.deletingLastPathComponent(), withIntermediateDirectories: true)
    try fm.linkItem(at: externalProjectFile, to: pnpmCache)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: pnpmCache.path)

    let devPlan = SafeDirectorySweeper.planDeveloperToolCacheCleanup(homeDirectory: fakeHome, now: now, derivedDataMinAgeDays: 14)
    let devRes = SafeDirectorySweeper.execute(plan: devPlan)
    #expect(devRes.removedCount == 5) // bottle + staleDD + npmStale + goStale + hardlinked pnpm file
    // Hardlinked file MUST contribute 0 bytes to reclaimedBytes!
    #expect(devRes.reclaimedBytes == 32_768 + 12_288 + 4_096 + 4_096)
    #expect(!fm.fileExists(atPath: bottle.path))
    #expect(fm.fileExists(atPath: brewAPI.path))
    #expect(!fm.fileExists(atPath: staleDD.path))
    #expect(fm.fileExists(atPath: activeOldRootDD.path))
    #expect(fm.fileExists(atPath: activeObj.path))
    #expect(!fm.fileExists(atPath: npmStale.path))
    #expect(fm.fileExists(atPath: npmFresh.path))
    #expect(!fm.fileExists(atPath: goStale.path))
    #expect(fm.fileExists(atPath: goFresh.path))
    #expect(!fm.fileExists(atPath: pnpmCache.path))
    #expect(fm.fileExists(atPath: externalProjectFile.path))

    // 5. AI model download partials: clean >24h `.incomplete` & `-partial`, NEVER touch active partials or completed weights
    let hfBlobs = fakeHome.appendingPathComponent(".cache/huggingface/hub/models--qwen--test/blobs", isDirectory: true)
    let ollamaBlobs = fakeHome.appendingPathComponent(".ollama/models/blobs", isDirectory: true)
    try fm.createDirectory(at: hfBlobs, withIntermediateDirectories: true)
    try fm.createDirectory(at: ollamaBlobs, withIntermediateDirectories: true)
    let staleHFPartial = hfBlobs.appendingPathComponent("abc123.incomplete")
    let activeHFPartial = hfBlobs.appendingPathComponent("def456.incomplete")
    let completedHFWeight = hfBlobs.appendingPathComponent("sha256-completed-model")
    let staleOllamaPartial = ollamaBlobs.appendingPathComponent("sha256-aaa-partial-0")
    let completedOllamaWeight = ollamaBlobs.appendingPathComponent("sha256-bbb")
    try Data(repeating: 0x91, count: 8_192).write(to: staleHFPartial)
    try Data(repeating: 0x92, count: 8_192).write(to: activeHFPartial)
    try Data(repeating: 0x93, count: 8_192).write(to: completedHFWeight)
    try Data(repeating: 0x94, count: 8_192).write(to: staleOllamaPartial)
    try Data(repeating: 0x95, count: 8_192).write(to: completedOllamaWeight)
    try fm.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: staleHFPartial.path)
    try fm.setAttributes([.modificationDate: oldTime], ofItemAtPath: activeHFPartial.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: completedHFWeight.path)
    try fm.setAttributes([.modificationDate: twoDaysAgo], ofItemAtPath: staleOllamaPartial.path)
    try fm.setAttributes([.modificationDate: veryOldTime], ofItemAtPath: completedOllamaWeight.path)

    let aiPlan = SafeDirectorySweeper.planAIToolArtifactsCleanup(homeDirectory: fakeHome, now: now, minAgeHours: 24)
    let aiRes = SafeDirectorySweeper.execute(plan: aiPlan)
    #expect(aiRes.removedCount == 2)
    #expect(aiRes.reclaimedBytes == 16_384)
    #expect(!fm.fileExists(atPath: staleHFPartial.path))
    #expect(!fm.fileExists(atPath: staleOllamaPartial.path))
    #expect(fm.fileExists(atPath: activeHFPartial.path))
    #expect(fm.fileExists(atPath: completedHFWeight.path))
    #expect(fm.fileExists(atPath: completedOllamaWeight.path))
}

@Test("SystemOptimizationCoordinator runs honest passwordless pipeline, throttles weekly lsregister, reports breakdowns, and persists history")
func optimizationCoordinatorPipelineAndPersistence() throws {
    let root = try makeIsolatedTempDir("coord")
    defer { try? FileManager.default.removeItem(at: root) }

    let fakeHome = root.appendingPathComponent("Home", isDirectory: true)
    let brewDir = fakeHome.appendingPathComponent("Library/Caches/Homebrew", isDirectory: true)
    let chromeCache = fakeHome.appendingPathComponent("Library/Caches/Google/Chrome/Default/Cache/Cache_Data", isDirectory: true)
    let savedDir = fakeHome.appendingPathComponent("Library/Saved Application State", isDirectory: true)
    let diagDir = fakeHome.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
    let logsDir = fakeHome.appendingPathComponent("Library/Logs", isDirectory: true)
    let dataDir = root.appendingPathComponent("PluginData", isDirectory: true)
    try FileManager.default.createDirectory(at: brewDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: chromeCache, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: savedDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: diagDir, withIntermediateDirectories: true)

    let oldBottle = brewDir.appendingPathComponent("demo.bottle.tar.gz")
    let oldIPS = diagDir.appendingPathComponent("stale.ips")
    let chromeFile = chromeCache.appendingPathComponent("f_001")
    try Data(repeating: 0x22, count: 65_536).write(to: oldBottle)
    try Data(repeating: 0x33, count: 8_192).write(to: oldIPS)
    try Data(repeating: 0x44, count: 16_384).write(to: chromeFile)
    try FileManager.default.setAttributes(
        [.modificationDate: Date.now.addingTimeInterval(-30 * 86_400)],
        ofItemAtPath: oldBottle.path
    )
    try FileManager.default.setAttributes(
        [.modificationDate: Date.now.addingTimeInterval(-30 * 86_400)],
        ofItemAtPath: oldIPS.path
    )
    try FileManager.default.setAttributes(
        [.modificationDate: Date.now.addingTimeInterval(-30 * 86_400)],
        ofItemAtPath: chromeFile.path
    )

    let runner = MockOptimizationRunner()
    let coordinator = SystemOptimizationCoordinator(
        commandRunner: runner,
        runningAppsProvider: MockRunningAppsProvider(ids: ["com.apple.finder", "com.google.chrome"]),
        homeDirectory: fakeHome,
        savedStateDirectory: savedDir,
        diagnosticReportsDirectory: diagDir,
        userLogsDirectory: logsDir,
        cooldownSeconds: 10.0,
        minStepDurationSeconds: 0
    )
    coordinator.configureDataDirectory(dataDir.path)

    let done = DispatchSemaphore(value: 0)
    final class SummaryBox: @unchecked Sendable {
        let lock = NSLock()
        var summary: OptimizationSummary?
        var observedFractions: [Double] = []
    }
    let box = SummaryBox()

    let tRun1 = Date.now
    let start = coordinator.startIfEligible(
        now: tRun1,
        locale: .zhHans,
        onStateChange: { state in
            box.lock.withLock {
                if case let .running(_, _, _, frac, _, _, _) = state.phase {
                    box.observedFractions.append(frac)
                }
            }
        },
        onCompleted: { summary in
            box.lock.withLock { box.summary = summary }
            done.signal()
        }
    )
    #expect(start == .started)
    #expect(done.wait(timeout: .now() + 5.0) == .success)

    let summary = try #require(box.lock.withLock { box.summary })
    #expect(summary.succeededSteps == 6)
    #expect(summary.totalSteps == 6)
    #expect(summary.reclaimedBytes == 65_536 + 8_192)
    #expect(summary.totalRuns == 1)
    #expect(summary.skippedRunningAppNames == ["Chrome"])
    #expect(summary.didCompactLaunchServices == true)
    #expect(summary.breakdowns.count == 6)
    #expect(summary.breakdowns.first { $0.kind == .developerToolCaches }?.reclaimedBytes == 65_536)
    #expect(summary.breakdowns.first { $0.kind == .staleLogsAndStates }?.reclaimedBytes == 8_192)
    // Chrome was running so its cache MUST remain untouched
    #expect(FileManager.default.fileExists(atPath: chromeFile.path))
    let fractions = box.lock.withLock { box.observedFractions }
    #expect(fractions.count >= 4)
    #expect((fractions.last ?? 0) > (fractions.first ?? 1))

    // Strictly passwordless & zero placebo commands: ONLY weekly lsregister -gc (with CommandCancellation!)
    let calls = runner.recordedCalls()
    #expect(calls.count == 1)
    #expect(calls[0].executable.hasSuffix("/lsregister") && calls[0].arguments == ["-gc"])
    #expect(runner.receivedCancellation == true)
    #expect(calls.allSatisfy {
        !$0.executable.contains("osascript") &&
        !$0.executable.contains("sudo") &&
        !$0.executable.contains("purge") &&
        !$0.executable.contains("killall") &&
        !$0.executable.contains("dscacheutil") &&
        !$0.executable.contains("qlmanage")
    })

    // Cooldown prevents immediate double-tap AND records visible cooldownNotice
    let second = coordinator.startIfEligible(now: Date.now, locale: .zhHans, onStateChange: { _ in }, onCompleted: { _ in })
    if case .coolingDown = second {
        #expect(coordinator.currentState(now: .now).activeCooldownNotice(now: .now) != nil)
    } else {
        Issue.record("Expected coolingDown, got \(second)")
    }

    // History persists across coordinator restart, and a second run within 7 days skips lsregister -gc (4 steps only!)
    let reloadedStore = OptimizationHistoryStore(dataDirectory: dataDir)
    #expect(reloadedStore.currentRecord().totalRuns == 1)
    #expect(reloadedStore.currentRecord().lifetimeReclaimedBytes == 65_536 + 8_192)
    #expect(reloadedStore.currentRecord().lastLaunchServicesGCAt != nil)

    let runner2 = MockOptimizationRunner()
    let coordinator2 = SystemOptimizationCoordinator(
        commandRunner: runner2,
        runningAppsProvider: MockRunningAppsProvider(ids: ["com.apple.finder"]),
        homeDirectory: fakeHome,
        savedStateDirectory: savedDir,
        diagnosticReportsDirectory: diagDir,
        userLogsDirectory: logsDir,
        cooldownSeconds: 10.0,
        minStepDurationSeconds: 0
    )
    coordinator2.configureDataDirectory(dataDir.path)
    // Persisted cooldown also applies right after restart
    let immediateAfterRestart = coordinator2.startIfEligible(now: Date.now, locale: .zhHans, onStateChange: { _ in }, onCompleted: { _ in })
    if case .coolingDown = immediateAfterRestart {
        #expect(true)
    } else {
        Issue.record("Expected persisted cooldown after restart, got \(immediateAfterRestart)")
    }

    // Running 1 hour later succeeds and skips weekly lsregister -gc (4 steps, 0 shell commands!)
    let done2 = DispatchSemaphore(value: 0)
    final class Box2: @unchecked Sendable { var summary: OptimizationSummary? }
    let box2 = Box2()
    let run2Outcome = coordinator2.startIfEligible(
        now: Date.now.addingTimeInterval(3600),
        locale: .en,
        onStateChange: { _ in },
        onCompleted: {
            box2.summary = $0
            done2.signal()
        }
    )
    #expect(run2Outcome == .started)
    #expect(done2.wait(timeout: .now() + 5.0) == .success)
    let summary2 = try #require(box2.summary)
    #expect(summary2.totalSteps == 5)
    #expect(summary2.succeededSteps == 5)
    #expect(summary2.didCompactLaunchServices == false)
    #expect(runner2.recordedCalls().isEmpty)
}

@Test("SystemOptimizationCoordinator fails closed on browser caches and saved states when running app inspection fails")
func optimizationCoordinatorFailsClosed() throws {
    let root = try makeIsolatedTempDir("failclosed")
    defer { try? FileManager.default.removeItem(at: root) }

    let fakeHome = root.appendingPathComponent("Home", isDirectory: true)
    let chromeCache = fakeHome.appendingPathComponent("Library/Caches/Google/Chrome/Default/Cache/Cache_Data", isDirectory: true)
    let savedDir = fakeHome.appendingPathComponent("Library/Saved Application State", isDirectory: true)
    let diagDir = fakeHome.appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true)
    let logsDir = fakeHome.appendingPathComponent("Library/Logs", isDirectory: true)
    try FileManager.default.createDirectory(at: chromeCache, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: savedDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: diagDir, withIntermediateDirectories: true)

    let chromeFile = chromeCache.appendingPathComponent("f_001")
    try Data(repeating: 0xAA, count: 4096).write(to: chromeFile)
    try FileManager.default.setAttributes(
        [.modificationDate: Date.now.addingTimeInterval(-60 * 86_400)],
        ofItemAtPath: chromeFile.path
    )

    let stale = savedDir.appendingPathComponent("com.example.old.savedState", isDirectory: true)
    try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
    try FileManager.default.setAttributes(
        [.modificationDate: Date.now.addingTimeInterval(-60 * 86_400)],
        ofItemAtPath: stale.path
    )

    let coordinator = SystemOptimizationCoordinator(
        commandRunner: MockOptimizationRunner(),
        runningAppsProvider: MockRunningAppsProvider(ids: nil),
        homeDirectory: fakeHome,
        savedStateDirectory: savedDir,
        diagnosticReportsDirectory: diagDir,
        userLogsDirectory: logsDir,
        cooldownSeconds: 0,
        minStepDurationSeconds: 0
    )

    let done = DispatchSemaphore(value: 0)
    final class Box: @unchecked Sendable { var summary: OptimizationSummary? }
    let box = Box()

    _ = coordinator.startIfEligible(
        now: .now,
        locale: .en,
        onStateChange: { _ in },
        onCompleted: {
            box.summary = $0
            done.signal()
        }
    )
    #expect(done.wait(timeout: .now() + 5.0) == .success)
    let summary = try #require(box.summary)
    // aiUpdaterResiduals, browserAndElectronCaches, aiToolArtifacts, and staleLogsAndStates fail closed when running app inspection returns nil
    #expect(summary.succeededSteps == 2)
    #expect(summary.totalSteps == 6)
    #expect(FileManager.default.fileExists(atPath: stale.path))
    #expect(FileManager.default.fileExists(atPath: chromeFile.path))
}

@Test("Server renders animated 16-segment LED hero sweep, green completion lock-in, menu bar pulse, and live bilingual switch")
func serverOneClickOptimizeAndBilingual() throws {
    let root = try makeIsolatedTempDir("server-opt")
    defer { try? FileManager.default.removeItem(at: root) }
    let fakeHome = root.appendingPathComponent("Home", isDirectory: true)
    let brewDir = fakeHome.appendingPathComponent("Library/Caches/Homebrew", isDirectory: true)
    let emptyDir = fakeHome.appendingPathComponent("Empty", isDirectory: true)
    try FileManager.default.createDirectory(at: brewDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)

    let cachedArchive = brewDir.appendingPathComponent("pkg.tar.gz")
    try Data(repeating: 0x11, count: 2_097_152).write(to: cachedArchive) // 2 MB
    try FileManager.default.setAttributes(
        [.modificationDate: Date.now.addingTimeInterval(-3600)],
        ofItemAtPath: cachedArchive.path
    )

    let t0 = Date.now
    let mockCollector = MockCollector(snapshot: makeFixtureSnapshot(now: t0))
    let coordinator = SystemOptimizationCoordinator(
        commandRunner: MockOptimizationRunner(),
        runningAppsProvider: MockRunningAppsProvider(ids: []),
        homeDirectory: fakeHome,
        savedStateDirectory: emptyDir,
        diagnosticReportsDirectory: emptyDir,
        userLogsDirectory: emptyDir,
        cooldownSeconds: 0,
        minStepDurationSeconds: 0
    )
    let captured = CapturedMessages()
    let server = MacMonitorServer(
        collector: mockCollector,
        optimizer: coordinator,
        writer: { captured.append($0) },
        enableTimer: false
    )

    // Handshake in zh-Hans
    server.handleMessageSync([
        "id": "h1",
        "method": "plugin.handshake",
        "params": ["hostVersion": "1.2.9", "locale": "zh-Hans", "dataDirectory": root.path],
    ], now: t0)

    // Idle page has single primary 1-click Optimize action (no form popup!)
    server.handleMessageSync(["id": "p0", "method": "page.render", "params": [:]], now: t0)
    let page0 = try #require(captured.all().first { ($0["id"] as? String) == "p0" }?["result"] as? [String: Any])
    let headerActions0 = try #require(page0["headerActions"] as? [[String: Any]])
    let optAction = try #require(headerActions0.first { ($0["id"] as? String) == "optimize-now" })
    #expect(optAction["title"] as? String == "一键优化")
    #expect(optAction["style"] as? String == "primary")
    #expect(optAction["form"] == nil)

    // Trigger optimize-now -> returns immediately with compact left-icon + right-operation row (ZERO long progress bar!)
    server.handleMessageSync([
        "id": "a1",
        "method": "page.action",
        "params": ["actionId": "optimize-now"],
    ], now: t0)
    let actionDoc = try #require(captured.all().first { ($0["id"] as? String) == "a1" }?["result"] as? [String: Any])
    let actionBlocks = try #require(actionDoc["blocks"] as? [[String: Any]])
    let runningBlock = try #require(actionBlocks.first { ($0["id"] as? String) == "opt-status" })
    #expect(runningBlock["type"] as? String == "list")
    #expect(runningBlock["layout"] as? String == "compact")
    #expect(runningBlock["progress"] == nil)
    let runningRows = try #require(runningBlock["rows"] as? [[String: Any]])
    let runningRow = try #require(runningRows.first)
    #expect(runningRow["symbol"] as? String == "arrow.triangle.2.circlepath")
    #expect(runningRow["badgeTone"] as? String == "accent")
    #expect(runningRow["progress"] == nil)

    // Wait briefly for async mock optimization to finish
    let deadline = Date.now.addingTimeInterval(3.0)
    while coordinator.currentState(now: .now).isRunning && Date.now < deadline {
        Thread.sleep(forTimeInterval: 0.02)
    }

    // Completed compact row shows checkmark + freed space readout (still zero long progress bar!)
    server.handleMessageSync(["id": "p1", "method": "page.render", "params": [:]], now: .now)
    let page1 = try #require(captured.all().first { ($0["id"] as? String) == "p1" }?["result"] as? [String: Any])
    let blocks1 = try #require(page1["blocks"] as? [[String: Any]])
    let doneBlock = try #require(blocks1.first { ($0["id"] as? String) == "opt-status" })
    #expect(doneBlock["type"] as? String == "list")
    #expect(doneBlock["progress"] == nil)
    let doneRow = try #require((doneBlock["rows"] as? [[String: Any]])?.first)
    #expect(doneRow["symbol"] as? String == "checkmark.circle")
    #expect(doneRow["badgeTone"] as? String == "success")
    #expect((doneRow["title"] as? String)?.contains("2 MB") == true)

    // Menu bar immediately shows the 3s green completion pulse
    server.handleMessageSync(["id": "mb1", "method": "menubar.render", "params": [:]], now: .now)
    let mb1 = try #require(captured.all().first { ($0["id"] as? String) == "mb1" }?["result"] as? [String: Any])
    #expect(mb1["symbol"] as? String == "checkmark.circle")
    #expect(mb1["gaugeFraction"] as? Double == 1.0)
    #expect((mb1["standardText"] as? String)?.contains("2 MB") == true)

    // Live switch to English via plugin.localeChanged -> compact status & actions switch immediately
    server.handleMessageSync([
        "method": "plugin.localeChanged",
        "params": ["locale": "en"],
    ], now: .now)
    server.handleMessageSync(["id": "p_en", "method": "page.render", "params": [:]], now: .now)
    let pageEN = try #require(captured.all().first { ($0["id"] as? String) == "p_en" }?["result"] as? [String: Any])
    #expect(pageEN["title"] as? String == "AI Environment")
    let enActions = try #require(pageEN["headerActions"] as? [[String: Any]])
    #expect(enActions.count <= 2)
    #expect(enActions.first { ($0["id"] as? String) == "optimize-now" }?["title"] as? String == "Optimize")
    let enBlocks = try #require(pageEN["blocks"] as? [[String: Any]])
    let enDoneBlock = try #require(enBlocks.first { ($0["id"] as? String) == "opt-status" })
    let enDoneRow = try #require((enDoneBlock["rows"] as? [[String: Any]])?.first)
    #expect((enDoneRow["title"] as? String)?.contains("Freed 2 MB") == true)

    // Dismiss hides status immediately
    server.handleMessageSync([
        "id": "a2",
        "method": "page.action",
        "params": ["actionId": "optimize-dismiss"],
    ], now: .now)
    let dismissedDoc = try #require(captured.all().first { ($0["id"] as? String) == "a2" }?["result"] as? [String: Any])
    let dismissedBlocks = try #require(dismissedDoc["blocks"] as? [[String: Any]])
    #expect(dismissedBlocks.contains { ($0["id"] as? String) == "opt-status" } == false)
}

@Test("Optimization UI shows transparent breakdown, honest clean status, running-app hint, and visible cooldown feedback")
func optimizationUIHonestAndTransparentPresentation() throws {
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    // 1. Breakdown + skipped running apps rendered clearly in zh-Hans and en (compact list, zero progress bar)
    let richSummary = OptimizationSummary(
        completedAt: t0,
        succeededSteps: 5,
        totalSteps: 5,
        reclaimedBytes: 524_288_000,
        removedItems: 42,
        durationSeconds: 1.3,
        totalRuns: 3,
        lifetimeReclaimedBytes: 1_610_612_736,
        breakdowns: [
            OptimizationCategoryBreakdown(kind: .aiUpdaterResiduals, reclaimedBytes: 419_430_400, removedItems: 30),
            OptimizationCategoryBreakdown(kind: .browserAndElectronCaches, reclaimedBytes: 104_857_600, removedItems: 12, skippedRunningApps: 2),
        ],
        skippedRunningAppNames: ["Chrome", "Cursor"],
        didCompactLaunchServices: false
    )
    let richState = OptimizationUIState(phase: .finished(summary: richSummary, dismissed: false), totalRuns: 3, lifetimeReclaimedBytes: 1_610_612_736)
    let zhBlock = try #require(MacMonitorPresenter.optimizationCalloutBlock(state: richState, now: t0, compact: false, locale: .zhHans))
    #expect(zhBlock["type"] as? String == "list")
    #expect(zhBlock["progress"] == nil)
    let zhRow = try #require((zhBlock["rows"] as? [[String: Any]])?.first)
    let zhSub = try #require(zhRow["subtitle"] as? String)
    #expect(zhSub.contains("更新残包"))
    #expect(zhSub.contains("应用缓存"))
    #expect(zhSub.contains("跳过 2 个运行中应用"))

    let enBlock = try #require(MacMonitorPresenter.optimizationCalloutBlock(state: richState, now: t0, compact: false, locale: .en))
    let enRow = try #require((enBlock["rows"] as? [[String: Any]])?.first)
    let enSub = try #require(enRow["subtitle"] as? String)
    #expect(enSub.contains("Updaters "))
    #expect(enSub.contains("Apps "))
    #expect(enSub.contains("2 running skipped"))

    // 2. Honest 0-byte completion with NO placebo DNS/QuickLook claim
    let cleanSummary = OptimizationSummary(
        completedAt: t0,
        succeededSteps: 5,
        totalSteps: 5,
        reclaimedBytes: 0,
        removedItems: 0,
        durationSeconds: 0.4,
        totalRuns: 2,
        lifetimeReclaimedBytes: 524_288_000,
        breakdowns: [],
        skippedRunningAppNames: [],
        didCompactLaunchServices: false
    )
    let cleanState = OptimizationUIState(phase: .finished(summary: cleanSummary, dismissed: false))
    let cleanBlockZH = try #require(MacMonitorPresenter.optimizationCalloutBlock(state: cleanState, now: t0, compact: false, locale: .zhHans))
    let cleanRowZH = try #require((cleanBlockZH["rows"] as? [[String: Any]])?.first)
    #expect(cleanRowZH["title"] as? String == "当前环境已很干净")
    #expect((cleanRowZH["subtitle"] as? String)?.contains("DNS") == false)

    // 3. 0-byte completion when running apps were skipped gives actionable quit hint
    let skippedOnlySummary = OptimizationSummary(
        completedAt: t0,
        succeededSteps: 5,
        totalSteps: 5,
        reclaimedBytes: 0,
        removedItems: 0,
        durationSeconds: 0.4,
        totalRuns: 2,
        lifetimeReclaimedBytes: 0,
        skippedRunningAppNames: ["Chrome", "Cursor"]
    )
    let skippedOnlyState = OptimizationUIState(phase: .finished(summary: skippedOnlySummary, dismissed: false))
    let skippedBlock = try #require(MacMonitorPresenter.optimizationCalloutBlock(state: skippedOnlyState, now: t0, compact: false, locale: .zhHans))
    let skippedRow = try #require((skippedBlock["rows"] as? [[String: Any]])?.first)
    #expect(skippedRow["title"] as? String == "暂无可安全清理项")
    #expect((skippedRow["subtitle"] as? String)?.contains("Chrome、Cursor") == true)

    // 4. Dismissed banner + active cooldown notice -> shows transient cooldown callout instead of dead silence
    let cooldownState = OptimizationUIState(
        phase: .finished(summary: cleanSummary, dismissed: true),
        cooldownNotice: OptimizationCooldownNotice(remainingSeconds: 6, expiresAt: t0.addingTimeInterval(3.5))
    )
    let cooldownBlock = try #require(MacMonitorPresenter.optimizationCalloutBlock(state: cooldownState, now: t0.addingTimeInterval(1.0), compact: false, locale: .zhHans))
    #expect(cooldownBlock["type"] as? String == "callout")
    #expect(cooldownBlock["title"] as? String == "刚刚已完成优化")
    #expect((cooldownBlock["message"] as? String)?.contains("6") == true)
    // Expires automatically after notice TTL
    #expect(MacMonitorPresenter.optimizationCalloutBlock(state: cooldownState, now: t0.addingTimeInterval(4.0), compact: false, locale: .zhHans) == nil)
}

@Test("Optimizer measures APFS allocated bytes on sparse files, treats uv/swiftpm units atomically, and cancels in-flight commands")
func optimizationSparseAtomicUnitsAndCancellation() throws {
    let fakeHome = try makeIsolatedTempDir("sparse-atomic-cancel")
    defer { try? FileManager.default.removeItem(at: fakeHome) }
    let fm = FileManager.default
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let veryOld = now.addingTimeInterval(-30 * 86_400)
    let recent = now.addingTimeInterval(-2 * 86_400)

    // 1. Sparse file (16 MB logical, 0 allocated blocks via ftruncate) MUST NOT report 16 MB freed
    let pipDir = fakeHome.appendingPathComponent("Library/Caches/pip/http-v2", isDirectory: true)
    try fm.createDirectory(at: pipDir, withIntermediateDirectories: true)
    let sparseFile = pipDir.appendingPathComponent("sparse.cache")
    let fd = open(sparseFile.path, O_CREAT | O_RDWR | O_TRUNC, 0o644)
    #expect(fd >= 0)
    if fd >= 0 {
        #expect(ftruncate(fd, 16 * 1_048_576) == 0)
        close(fd)
    }
    try fm.setAttributes([.modificationDate: veryOld], ofItemAtPath: sparseFile.path)

    // 2. uv/archive-v0 atomic units: active unit (old dir mtime, recent interior file) preserved; fully stale unit removed
    let uvActiveUnit = fakeHome.appendingPathComponent("Library/Caches/uv/archive-v0/active-hash", isDirectory: true)
    let uvStaleUnit = fakeHome.appendingPathComponent("Library/Caches/uv/archive-v0/stale-hash", isDirectory: true)
    let uvWheels = fakeHome.appendingPathComponent("Library/Caches/uv/wheels-v5/pypi/demo", isDirectory: true)
    try fm.createDirectory(at: uvActiveUnit, withIntermediateDirectories: true)
    try fm.createDirectory(at: uvStaleUnit, withIntermediateDirectories: true)
    try fm.createDirectory(at: uvWheels, withIntermediateDirectories: true)
    let uvActiveInner = uvActiveUnit.appendingPathComponent("pkg.py")
    let uvStaleInner = uvStaleUnit.appendingPathComponent("old.py")
    let uvStaleWheel = uvWheels.appendingPathComponent("old.rkyv")
    try Data(repeating: 0x11, count: 4096).write(to: uvActiveInner)
    try Data(repeating: 0x22, count: 4096).write(to: uvStaleInner)
    try Data(repeating: 0x33, count: 4096).write(to: uvStaleWheel)
    try fm.setAttributes([.modificationDate: recent], ofItemAtPath: uvActiveInner.path)
    try fm.setAttributes([.modificationDate: veryOld], ofItemAtPath: uvActiveUnit.path)
    try fm.setAttributes([.modificationDate: veryOld], ofItemAtPath: uvStaleInner.path)
    try fm.setAttributes([.modificationDate: veryOld], ofItemAtPath: uvStaleUnit.path)
    try fm.setAttributes([.modificationDate: veryOld], ofItemAtPath: uvStaleWheel.path)

    // 3. SwiftPM atomic git repo: old repo root with 1 fresh object -> preserved intact (never partially gutted)
    let swiftPMRepo = fakeHome.appendingPathComponent("Library/Caches/org.swift.swiftpm/repositories/repo-active/objects", isDirectory: true)
    try fm.createDirectory(at: swiftPMRepo, withIntermediateDirectories: true)
    let freshGitObj = swiftPMRepo.appendingPathComponent("pack-fresh")
    let staleGitObj = swiftPMRepo.appendingPathComponent("pack-old")
    try Data(repeating: 0x44, count: 4096).write(to: freshGitObj)
    try Data(repeating: 0x45, count: 4096).write(to: staleGitObj)
    try fm.setAttributes([.modificationDate: recent], ofItemAtPath: freshGitObj.path)
    try fm.setAttributes([.modificationDate: veryOld], ofItemAtPath: staleGitObj.path)
    try fm.setAttributes([.modificationDate: veryOld], ofItemAtPath: swiftPMRepo.deletingLastPathComponent().path)

    let devPlan = SafeDirectorySweeper.planDeveloperToolCacheCleanup(homeDirectory: fakeHome, now: now)
    let devRes = SafeDirectorySweeper.execute(plan: devPlan)
    #expect(devRes.removedCount == 3) // sparseFile + uvStaleUnit + uvStaleWheel
    #expect(devRes.reclaimedBytes < 1_048_576) // Sparse 16 MB file MUST report 0 allocated bytes!
    #expect(devRes.reclaimedBytes == 4096 + 4096)
    #expect(!fm.fileExists(atPath: sparseFile.path))
    #expect(!fm.fileExists(atPath: uvStaleUnit.path))
    #expect(!fm.fileExists(atPath: uvStaleWheel.path))
    #expect(fm.fileExists(atPath: uvActiveUnit.path))
    #expect(fm.fileExists(atPath: uvActiveInner.path))
    #expect(fm.fileExists(atPath: freshGitObj.path))
    #expect(fm.fileExists(atPath: staleGitObj.path))

    // 4. Cooperative cancellation propagates to CommandCancellation and aborts without firing onCompleted
    final class BlockingRunner: OptimizationCommandRunning, @unchecked Sendable {
        let entered = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var sawCancelledToken = false

        func runCommand(
            executable: String,
            arguments: [String],
            timeoutSeconds: Double,
            cancellation: CommandCancellation?
        ) -> Bool {
            entered.signal()
            let deadline = Date.now.addingTimeInterval(2.0)
            while Date.now < deadline {
                if cancellation?.isCancelled == true {
                    lock.withLock { sawCancelledToken = true }
                    return false
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            return true
        }
    }

    let emptyDir = fakeHome.appendingPathComponent("EmptyCancel", isDirectory: true)
    try fm.createDirectory(at: emptyDir, withIntermediateDirectories: true)
    let blockingRunner = BlockingRunner()
    let cancelCoord = SystemOptimizationCoordinator(
        commandRunner: blockingRunner,
        runningAppsProvider: MockRunningAppsProvider(ids: []),
        homeDirectory: emptyDir,
        savedStateDirectory: emptyDir,
        diagnosticReportsDirectory: emptyDir,
        userLogsDirectory: emptyDir,
        cooldownSeconds: 0,
        minStepDurationSeconds: 0
    )

    final class FlagBox: @unchecked Sendable {
        let lock = NSLock()
        var completed = false
    }
    let flag = FlagBox()
    let startOutcome = cancelCoord.startIfEligible(
        now: .now,
        locale: .zhHans,
        onStateChange: { _ in },
        onCompleted: { _ in flag.lock.withLock { flag.completed = true } }
    )
    #expect(startOutcome == .started)
    #expect(blockingRunner.entered.wait(timeout: .now() + 2.0) == .success)
    cancelCoord.cancel()

    let waitDeadline = Date.now.addingTimeInterval(2.0)
    while cancelCoord.currentState(now: .now).isRunning && Date.now < waitDeadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
    #expect(blockingRunner.lock.withLock { blockingRunner.sawCancelledToken } == true)
    #expect(cancelCoord.currentState(now: .now).phase == .idle)
    #expect(flag.lock.withLock { flag.completed } == false)
}

