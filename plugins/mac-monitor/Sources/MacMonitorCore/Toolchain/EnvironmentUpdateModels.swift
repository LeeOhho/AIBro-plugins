import Foundation

// MARK: - AI Software & CLI Update Models

public enum EnvironmentTargetKind: String, Codable, Sendable, Equatable {
    case aiApp
    case cli

    public func localizedLabel(_ locale: MonitorLocale) -> String {
        switch self {
        case .aiApp: locale.text("AI 应用", "AI App")
        case .cli: "CLI"
        }
    }
}

public enum EnvironmentUpdateSource: Codable, Sendable, Equatable {
    case homebrewCask(token: String)
    case directArchive(url: String, sha256: String?, sha512Base64: String?)
    case homebrewFormula(name: String)
    case npmGlobal(package: String, npmExecutable: String, binDir: String)
    case pnpmGlobal(package: String, pnpmExecutable: String, binDir: String)
    case bunGlobal(package: String, bunExecutable: String, binDir: String)
    case uvTool(package: String, uvExecutable: String)
    case pipxTool(package: String, pipxExecutable: String)
    case cargoCrate(crate: String, cargoExecutable: String)
    case standaloneCLI(executablePath: String, upgradeArgs: [String], extraPathDir: String?)
    case checkOnly
}

public enum EnvironmentItemStatus: Codable, Sendable, Equatable {
    case upToDate
    case updateAvailable
    case updating
    case updated
    case deferredRunning
    case failed(String)

    public var isPendingUpdate: Bool {
        switch self {
        case .updateAvailable, .deferredRunning: return true
        default: return false
        }
    }

    public var sortRank: Int {
        // Mole-style ordering: active/pending updates first, failed next, completed below pending, up-to-date last.
        switch self {
        case .updating: 0
        case .updateAvailable: 1
        case .deferredRunning: 2
        case .failed: 3
        case .updated: 4
        case .upToDate: 5
        }
    }
}

public struct EnvironmentSoftwareItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let kind: EnvironmentTargetKind
    public let sourceLabel: String
    public var installedVersion: String
    public var latestVersion: String?
    public let bundleIdentifier: String?
    public let installPath: String?
    public var updateSource: EnvironmentUpdateSource
    public var status: EnvironmentItemStatus
    public var updatedAt: Date?
    public var isRunning: Bool
    /// Whether this item is safe for unattended background silent auto-update (AI apps & curated AI CLIs only;
    /// general system infrastructure CLIs like `node`/`postgresql` require explicit user click).
    public var silentAutoUpdateEligible: Bool

    public init(
        id: String,
        name: String,
        kind: EnvironmentTargetKind,
        sourceLabel: String,
        installedVersion: String,
        latestVersion: String? = nil,
        bundleIdentifier: String? = nil,
        installPath: String? = nil,
        updateSource: EnvironmentUpdateSource = .checkOnly,
        status: EnvironmentItemStatus = .upToDate,
        updatedAt: Date? = nil,
        isRunning: Bool = false,
        silentAutoUpdateEligible: Bool = true
    ) {
        self.id = id
        self.name = name
        self.kind = kind
        self.sourceLabel = sourceLabel
        self.installedVersion = installedVersion
        self.latestVersion = latestVersion
        self.bundleIdentifier = bundleIdentifier
        self.installPath = installPath
        self.updateSource = updateSource
        self.status = status
        self.updatedAt = updatedAt
        self.isRunning = isRunning
        self.silentAutoUpdateEligible = silentAutoUpdateEligible
    }

    public var canOneClickUpdate: Bool {
        guard status.isPendingUpdate else { return false }
        if case .checkOnly = updateSource { return false }
        return true
    }

    public var canSilentAutoUpdate: Bool {
        guard canOneClickUpdate, silentAutoUpdateEligible else { return false }
        if kind == .cli, let latest = latestVersion,
           EnvironmentUpdateAlgorithms.isBreakingMajorSemVerUpgrade(installed: installedVersion, candidate: latest) {
            return false
        }
        return true
    }

    public var canRetryOrUpdate: Bool {
        if case .checkOnly = updateSource { return false }
        switch status {
        case .updateAvailable, .deferredRunning, .failed:
            return true
        default:
            return false
        }
    }
}

public struct EnvironmentUpdateSummary: Codable, Sendable, Equatable {
    public let completedAt: Date
    public let updatedCount: Int
    public let deferredCount: Int
    public let failedCount: Int
    public let totalAttempted: Int
    public let durationSeconds: Double
    public let wasSilent: Bool
    public let updatedNames: [String]

    public init(
        completedAt: Date,
        updatedCount: Int,
        deferredCount: Int,
        failedCount: Int,
        totalAttempted: Int,
        durationSeconds: Double,
        wasSilent: Bool,
        updatedNames: [String]
    ) {
        self.completedAt = completedAt
        self.updatedCount = updatedCount
        self.deferredCount = deferredCount
        self.failedCount = failedCount
        self.totalAttempted = totalAttempted
        self.durationSeconds = durationSeconds
        self.wasSilent = wasSilent
        self.updatedNames = updatedNames
    }
}

public enum EnvironmentUpdatePhase: Sendable, Equatable {
    case idle
    case checking(progressFraction: Double, detail: String)
    case updating(
        stepIndex: Int,
        totalSteps: Int,
        currentName: String,
        progressFraction: Double,
        updatedSoFar: Int,
        wasSilent: Bool
    )
    case finished(summary: EnvironmentUpdateSummary, dismissed: Bool)
}

public struct EnvironmentUpdateUIState: Sendable, Equatable {
    public let phase: EnvironmentUpdatePhase
    public let items: [EnvironmentSoftwareItem]
    public let lastCheckedAt: Date?
    public let lastSilentSummary: EnvironmentUpdateSummary?
    public let totalSilentUpdates: Int

    public static let empty = EnvironmentUpdateUIState(
        phase: .idle,
        items: [],
        lastCheckedAt: nil,
        lastSilentSummary: nil,
        totalSilentUpdates: 0
    )

    public init(
        phase: EnvironmentUpdatePhase,
        items: [EnvironmentSoftwareItem],
        lastCheckedAt: Date?,
        lastSilentSummary: EnvironmentUpdateSummary? = nil,
        totalSilentUpdates: Int = 0
    ) {
        self.phase = phase
        self.items = items
        self.lastCheckedAt = lastCheckedAt
        self.lastSilentSummary = lastSilentSummary
        self.totalSilentUpdates = totalSilentUpdates
    }

    public var isBusy: Bool {
        switch phase {
        case .checking, .updating: return true
        default: return false
        }
    }

    public var isUpdating: Bool {
        if case .updating = phase { return true }
        return false
    }

    public var pendingItems: [EnvironmentSoftwareItem] {
        items.filter { $0.status.isPendingUpdate }
    }

    public var pendingUpdateCount: Int {
        pendingItems.count
    }

    public var pendingAppCount: Int {
        pendingItems.filter { $0.kind == .aiApp }.count
    }

    public var pendingCLICount: Int {
        pendingItems.filter { $0.kind == .cli }.count
    }

    public var aiAppCount: Int {
        items.filter { $0.kind == .aiApp }.count
    }

    public var cliCount: Int {
        items.filter { $0.kind == .cli }.count
    }

    public func shouldShowBanner(now: Date, compact: Bool) -> Bool {
        switch phase {
        case .idle:
            return false
        case .checking:
            return !compact
        case let .updating(_, _, _, _, _, wasSilent):
            return !wasSilent
        case let .finished(summary, dismissed):
            guard !dismissed, !summary.wasSilent else { return false }
            let ttl: TimeInterval = compact ? 10.0 : 25.0
            let age = now.timeIntervalSince(summary.completedAt)
            return age >= -1.0 && age <= ttl
        }
    }

    public func shouldShowMenuBarPulse(now: Date) -> Bool {
        switch phase {
        case let .updating(_, _, _, _, _, wasSilent):
            return !wasSilent
        case let .finished(summary, dismissed):
            guard !dismissed, !summary.wasSilent, summary.updatedCount > 0 else { return false }
            let age = now.timeIntervalSince(summary.completedAt)
            return age >= -1.0 && age <= 3.0
        default:
            return false
        }
    }
}

// MARK: - Version Normalization, Stable-Channel Protection & Feed Parsers

public enum EnvironmentUpdateAlgorithms {
    private static let prereleaseMarkers = ["alpha", "beta", "rc", "canary", "nightly", "dev", "preview", "pre", "next"]

    /// Curated AI & agent CLI tools eligible for optional unattended silent background updates
    /// (backed by unified `AIEcosystemCatalog.curatedAICLIPackageNames`).
    public static var curatedAICLIPackageNames: Set<String> {
        AIEcosystemCatalog.curatedAICLIPackageNames
    }

    public static func isCuratedAICLI(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // Binary aliases are for grouping only. The entire package scope identifies its publisher.
        return curatedAICLIPackageNames.contains(lower)
    }

    /// Maps scoped/aliased package names (e.g. `@anthropic-ai/claude-code`, `opencode-ai`) to canonical binary names
    /// for cross-manager deduplication.
    public static func canonicalCLIName(fromPackage name: String) -> String {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "@anthropic-ai/claude-code", "claude-code": return "claude"
        case "@openai/codex": return "codex"
        case "opencode-ai": return "opencode"
        case "@google/gemini-cli", "gemini-cli": return "gemini"
        case "aider-chat": return "aider"
        case "goose-ai", "block-goose": return "goose"
        case "@qwen-code/qwen-code": return "qwen-code"
        case "@sourcegraph/amp": return "amp"
        case "@charmland/crush": return "crush"
        case "@musistudio/claude-code-router", "claude-code-router": return "ccr"
        case "huggingface-hub", "huggingface-cli": return "hf"
        case "fabric-ai": return "fabric"
        case "yetone/magpie": return "magpie"
        case "mo": return "mole"
        default:
            if let slash = lower.lastIndex(of: "/") {
                return String(lower[lower.index(after: slash)...])
            }
            return lower
        }
    }

    /// Strips leading `v`/`V`, Homebrew `,build` suffix, and whitespace for clean display & comparison.
    public static func normalizeVersion(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            let dropped = String(s.dropFirst())
            if dropped.first?.isNumber == true {
                s = dropped
            }
        }
        if let comma = s.firstIndex(of: ",") {
            s = String(s[..<comma]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return s
    }

    static func measuredVersion(_ raw: String?) -> String? {
        guard let raw, raw.utf8.count <= 128 else { return nil }
        let text = normalizeVersion(raw)
        guard text.range(of: #"^[0-9]+(?:\.[0-9]+)*(?:[a-zA-Z_+\-][0-9a-zA-Z_+.\-]*)?$"#,
                         options: .regularExpression) != nil,
              text.split(whereSeparator: { !$0.isNumber }).allSatisfy({ Int($0) != nil }) else { return nil }
        return text
    }

    static func verifiedUpgrade(from previous: String, target: String?, measured: String?) -> String? {
        guard let old = measuredVersion(previous), let target = measuredVersion(target),
              let actual = measuredVersion(measured), isUpdateAvailable(installed: old, candidate: actual),
              !isUpdateAvailable(installed: actual, candidate: target) else { return nil }
        return actual
    }

    public static func isPrerelease(_ version: String) -> Bool {
        let lower = normalizeVersion(version).lowercased()
        return prereleaseMarkers.contains { marker in
            lower.contains("-\(marker)") || lower.contains("_\(marker)") || lower.contains(".\(marker)")
        }
    }

    /// Returns `true` if `candidate` jumps across a SemVer major version (`>= 1` -> higher major)
    /// while ignoring CalVer (`>= 20` like `26.1123` or `2026.12`) and `0.x` pre-1.0 tools.
    public static func isBreakingMajorSemVerUpgrade(installed rawInstalled: String, candidate rawCandidate: String) -> Bool {
        let lhs = numericComponents(normalizeVersion(rawInstalled))
        let rhs = numericComponents(normalizeVersion(rawCandidate))
        guard let lMajor = lhs.first, let rMajor = rhs.first else { return false }
        guard lMajor >= 1, lMajor < 20, rMajor < 20 else { return false }
        return rMajor > lMajor
    }

    /// Compares two version strings (`SemVer`, `CalVer` like `26.1201.41126`, or dashed prereleases).
    /// Implements Mole's stable-channel protection: a stable installed release will NOT be prompted
    /// to upgrade to a prerelease/beta candidate.
    public static func isUpdateAvailable(installed rawInstalled: String, candidate rawCandidate: String) -> Bool {
        let installed = normalizeVersion(rawInstalled)
        let candidate = normalizeVersion(rawCandidate)
        guard !installed.isEmpty, !candidate.isEmpty, installed != candidate else { return false }

        // Stable release protection: ignore beta/alpha/rc/nightly candidates for stable installs.
        if !isPrerelease(installed) && isPrerelease(candidate) {
            return false
        }

        let lhsNums = numericComponents(installed)
        let rhsNums = numericComponents(candidate)
        if !lhsNums.isEmpty && !rhsNums.isEmpty {
            let maxCount = max(lhsNums.count, rhsNums.count)
            for idx in 0..<maxCount {
                let l = idx < lhsNums.count ? lhsNums[idx] : 0
                let r = idx < rhsNums.count ? rhsNums[idx] : 0
                if l != r {
                    return r > l
                }
            }
            // Same numeric core: stable release is newer than prerelease (e.g. 2.0.0 > 2.0.0-beta.1)
            if isPrerelease(installed) && !isPrerelease(candidate) {
                return true
            }
            if isPrerelease(installed) && isPrerelease(candidate) {
                return candidate.localizedStandardCompare(installed) == .orderedDescending
            }
            return false
        }

        return candidate.localizedStandardCompare(installed) == .orderedDescending
    }

    private static func numericComponents(_ version: String) -> [Int] {
        let core = version.split(separator: "-", maxSplits: 1).first.map(String.init) ?? version
        let coreNoPlus = core.split(separator: "+", maxSplits: 1).first.map(String.init) ?? core
        return coreNoPlus
            .split(separator: ".")
            .compactMap { part -> Int? in
                let digits = part.prefix(while: \.isNumber)
                return digits.isEmpty ? nil : Int(digits)
            }
    }

    /// Mole-style smart sorting: updating -> pending updates (AI Apps first) -> failed -> recently updated -> up-to-date.
    public static func sortItems(_ items: [EnvironmentSoftwareItem]) -> [EnvironmentSoftwareItem] {
        items.sorted { lhs, rhs in
            if lhs.status.sortRank != rhs.status.sortRank {
                return lhs.status.sortRank < rhs.status.sortRank
            }
            if lhs.kind != rhs.kind {
                return lhs.kind == .aiApp
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// Extracts Apple Developer `TeamIdentifier` from `codesign -dv --verbose=2` stderr output.
    /// Returns `nil` when absent or `"not set"` (ad-hoc signed).
    public static func parseCodesignTeamIdentifier(_ text: String) -> String? {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("TeamIdentifier=") else { continue }
            let value = String(line.dropFirst("TeamIdentifier=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if value.isEmpty || value.lowercased() == "not set" {
                return nil
            }
            return value
        }
        return nil
    }

    /// Localizes internal updater failure messages cleanly in both `zh-Hans` and `en`.
    public static func localizedFailureReason(_ raw: String, locale: MonitorLocale) -> String {
        guard locale.isEnglish else { return raw }
        if raw.hasPrefix("请先退出 ") && raw.hasSuffix(" 后重试") {
            let app = raw.dropFirst("请先退出 ".count).dropLast(" 后重试".count)
            return "Quit \(app) and retry"
        }
        if raw.hasSuffix(" 自更新失败") {
            let name = raw.dropLast(" 自更新失败".count)
            return "\(name) self-update failed"
        }
        switch raw {
        case "未能确认新版本": return "Could not verify the new version"
        case "软件已变化，请重新检查": return "Software changed. Check again."
        case "无法确认应用已退出": return "Could not confirm the app has quit"
        case "无法替换应用": return "Could not replace the app"
        case "目标应用路径不存在": return "Target app not found"
        case "应用目录无写入权限": return "No write permission to app folder"
        case "安装包 Bundle ID 不匹配，已中止替换": return "Bundle ID mismatch; aborted"
        case "代码签名校验失败，已中止替换": return "Code signature verification failed"
        case "开发者签名主体不匹配，已中止替换": return "Signing Team ID mismatch; aborted"
        case "无法备份现有应用，已取消替换": return "Could not back up existing app"
        case "无法准备临时应用副本，已取消替换": return "Could not stage new app bundle"
        case "写入新版本失败，已自动回滚": return "Install failed; rolled back"
        case "无法创建临时更新目录": return "Could not create temp update folder"
        case "该安装包为 .pkg，请在应用内更新": return ".pkg installer — update in-app"
        case "下载安装包失败": return "Download failed"
        case "SHA-256 校验失败，已中止安装": return "SHA-256 mismatch; aborted"
        case "SHA-512 校验失败，已中止安装": return "SHA-512 mismatch; aborted"
        case "挂载 DMG 映像失败": return "Failed to mount DMG"
        case "DMG 内未找到有效应用包": return "No app bundle found in DMG"
        case "解压 ZIP 更新包失败": return "Failed to unzip update"
        case "更新包内未找到有效应用包": return "No app bundle found in archive"
        case "缺少应用路径或 Bundle ID": return "Missing app path or Bundle ID"
        case "未找到 Homebrew": return "Homebrew not found"
        case "brew upgrade --cask 失败": return "brew upgrade --cask failed"
        case "brew upgrade 失败": return "brew upgrade failed"
        case "npm 更新失败": return "npm update failed"
        case "pnpm 更新失败": return "pnpm update failed"
        case "bun 更新失败": return "bun update failed"
        case "uv tool upgrade 失败": return "uv tool upgrade failed"
        case "pipx upgrade 失败": return "pipx upgrade failed"
        case "暂不支持自动覆盖，请在应用内更新": return "Update inside the app"
        default: return raw
        }
    }

    public static func localizedCheckDetail(_ raw: String, locale: MonitorLocale) -> String {
        guard locale.isEnglish else { return raw }
        switch raw {
        case "正在检查 AI 软件与 CLI 版本…": return "Checking AI apps & CLI versions…"
        case "扫描已安装 AI 应用…": return "Scanning installed AI apps…"
        case "扫描 Homebrew 与 npm CLI…": return "Scanning Homebrew & npm CLIs…"
        case "扫描 uv / pipx 与独立 CLI…": return "Scanning uv / pipx & standalone CLIs…"
        case "整理版本状态…": return "Organizing version status…"
        default: return raw
        }
    }

    // MARK: Official Feed Parsers

    public struct CaskFeedRelease: Sendable, Equatable {
        public let version: String
        public let downloadURL: String
        public let sha256: String?
    }

    /// Chronological rank for Homebrew Cask `arm64_<codename>` variation keys so newer macOS releases
    /// always beat older ones (avoiding alphabetical sort where `"arm64_ventura"` > `"arm64_sequoia"`).
    private static func arm64VariationRank(_ key: String) -> Int {
        let lower = key.lowercased()
        let codename = lower.hasPrefix("arm64_") ? String(lower.dropFirst("arm64_".count)) : lower
        switch codename {
        case "big_sur": return 11
        case "monterey": return 12
        case "ventura": return 13
        case "sonoma": return 14
        case "sequoia": return 15
        case "tahoe": return 26
        default:
            // Any newer unreleased/future macOS codename ranks above Tahoe.
            return 30
        }
    }

    /// Parses Homebrew Cask JSON API (`https://formulae.brew.sh/api/cask/<token>.json`),
    /// honoring Apple Silicon (`arm64`) variations in real macOS release chronological order.
    public static func parseHomebrewCaskJSON(_ data: Data, preferArm64: Bool = true) -> CaskFeedRelease? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        var versionRaw = root["version"] as? String
        var urlRaw = root["url"] as? String
        var shaRaw = root["sha256"] as? String

        if preferArm64, let variations = root["variations"] as? [String: Any] {
            let armKeys = variations.keys
                .filter { $0.lowercased().contains("arm64") }
                .sorted { lhs, rhs in
                    let lr = arm64VariationRank(lhs)
                    let rr = arm64VariationRank(rhs)
                    if lr != rr { return lr > rr }
                    return lhs > rhs
                }
            for key in armKeys {
                if let variant = variations[key] as? [String: Any] {
                    if let v = variant["version"] as? String, !v.isEmpty { versionRaw = v }
                    if let u = variant["url"] as? String, !u.isEmpty { urlRaw = u }
                    if let s = variant["sha256"] as? String, !s.isEmpty { shaRaw = s }
                    break
                }
            }
        }

        guard let versionRaw, !versionRaw.isEmpty,
              let urlRaw, urlRaw.lowercased().hasPrefix("https://") else {
            return nil
        }
        let version = normalizeVersion(versionRaw)
        let sha256: String? = {
            guard let s = shaRaw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                  s.count == 64,
                  s.allSatisfy({ $0.isHexDigit }) else {
                return nil
            }
            return s
        }()
        return CaskFeedRelease(version: version, downloadURL: urlRaw, sha256: sha256)
    }

    public struct ElectronYMLRelease: Sendable, Equatable {
        public let version: String
        public let downloadURL: String
        public let sha512Base64: String?
    }

    /// Parses Electron-builder `latest-mac.yml` / `<channel>-mac.yml`, preferring `arm64` `.zip` or `.dmg`.
    public static func parseElectronMacYML(_ text: String, baseURL: String) -> ElectronYMLRelease? {
        var version: String?
        var files: [(url: String, sha512: String?)] = []
        var fallbackPath: String?
        var fallbackSha512: String?
        var currentURL: String?
        var currentSha: String?

        func flushCurrent() {
            if let u = currentURL, !u.isEmpty {
                files.append((u, currentSha))
            }
            currentURL = nil
            currentSha = nil
        }

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }
            if trimmed.hasPrefix("version:") {
                version = stripQuotes(String(trimmed.dropFirst("version:".count)))
            } else if trimmed.hasPrefix("- url:") {
                flushCurrent()
                currentURL = stripQuotes(String(trimmed.dropFirst("- url:".count)))
            } else if trimmed.hasPrefix("url:") && currentURL == nil {
                currentURL = stripQuotes(String(trimmed.dropFirst("url:".count)))
            } else if trimmed.hasPrefix("sha512:") {
                let val = stripQuotes(String(trimmed.dropFirst("sha512:".count)))
                if currentURL != nil {
                    currentSha = val
                } else {
                    fallbackSha512 = val
                }
            } else if trimmed.hasPrefix("path:") {
                fallbackPath = stripQuotes(String(trimmed.dropFirst("path:".count)))
            }
        }
        flushCurrent()

        guard let ver = version, !ver.isEmpty else { return nil }
        if files.isEmpty, let path = fallbackPath, !path.isEmpty {
            files.append((path, fallbackSha512))
        }

        // Prefer arm64/universal .zip, then arm64/universal .dmg, then any .zip/.dmg (exclude .blockmap)
        let candidates = files.filter { !$0.url.lowercased().hasSuffix(".blockmap") }
        let chosen = candidates.first(where: { isArm64OrUniversal($0.url) && $0.url.lowercased().hasSuffix(".zip") })
            ?? candidates.first(where: { isArm64OrUniversal($0.url) && $0.url.lowercased().hasSuffix(".dmg") })
            ?? candidates.first(where: { !$0.url.lowercased().contains("x64") && $0.url.lowercased().hasSuffix(".zip") })
            ?? candidates.first(where: { $0.url.lowercased().hasSuffix(".zip") || $0.url.lowercased().hasSuffix(".dmg") })
            ?? candidates.first

        guard let chosen else { return nil }
        guard let resolvedURL = resolveHTTPSURL(chosen.url, baseURL: baseURL) else { return nil }
        return ElectronYMLRelease(
            version: normalizeVersion(ver),
            downloadURL: resolvedURL,
            sha512Base64: chosen.sha512
        )
    }

    /// Parses Electron `Contents/Resources/app-update.yml` and returns the HTTPS YAML feed URL (skips localhost).
    public static func parseElectronAppUpdateConfig(_ text: String) -> String? {
        var provider: String?
        var urlStr: String?
        var channel = "latest"
        var owner: String?
        var repo: String?

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("provider:") {
                provider = stripQuotes(String(trimmed.dropFirst("provider:".count))).lowercased()
            } else if trimmed.hasPrefix("url:") {
                urlStr = stripQuotes(String(trimmed.dropFirst("url:".count)))
            } else if trimmed.hasPrefix("channel:") {
                let c = stripQuotes(String(trimmed.dropFirst("channel:".count)))
                if !c.isEmpty { channel = c }
            } else if trimmed.hasPrefix("owner:") {
                owner = stripQuotes(String(trimmed.dropFirst("owner:".count)))
            } else if trimmed.hasPrefix("repo:") {
                repo = stripQuotes(String(trimmed.dropFirst("repo:".count)))
            }
        }

        if provider == "github", let owner, !owner.isEmpty, let repo, !repo.isEmpty {
            return "https://github.com/\(owner)/\(repo)/releases/latest/download/\(channel)-mac.yml"
        }
        guard let urlStr,
              let parsed = URL(string: urlStr),
              BoundedHTTPSClient.isSafeExternalHTTPSURL(parsed) else {
            return nil
        }
        let base = urlStr.hasSuffix("/") ? urlStr : urlStr + "/"
        return "\(base)\(channel)-mac.yml"
    }

    public struct SparkleRelease: Sendable, Equatable {
        public let version: String
        public let downloadURL: String
    }

    /// Lightweight regex-based Sparkle RSS appcast parser (extracts latest stable `<item>` with HTTPS enclosure).
    public static func parseSparkleAppcastXML(_ text: String) -> SparkleRelease? {
        let items = text.components(separatedBy: "<item>")
        guard items.count > 1 else { return nil }
        var best: SparkleRelease?

        for segment in items.dropFirst() {
            let block = segment.components(separatedBy: "</item>").first ?? segment
            let enclosureURL = firstRegexMatch(in: block, pattern: #"<enclosure[^>]*\burl="([^"]+)""#)
            guard let url = enclosureURL, url.lowercased().hasPrefix("https://") else { continue }

            let shortVer = firstRegexMatch(in: block, pattern: #"sparkle:shortVersionString="([^"]+)""#)
                ?? firstRegexMatch(in: block, pattern: #"<sparkle:shortVersionString>([^<]+)</sparkle:shortVersionString>"#)
                ?? firstRegexMatch(in: block, pattern: #"<title>([^<]+)</title>"#)
                ?? firstRegexMatch(in: block, pattern: #"sparkle:version="([^"]+)""#)

            guard let rawVer = shortVer else { continue }
            let ver = normalizeVersion(rawVer)
            guard !ver.isEmpty else { continue }
            if let existing = best {
                if isUpdateAvailable(installed: existing.version, candidate: ver) {
                    best = SparkleRelease(version: ver, downloadURL: url)
                }
            } else {
                best = SparkleRelease(version: ver, downloadURL: url)
            }
        }
        return best
    }

    /// Parses `brew outdated --formula --json=v2` into `(name, installedVersion, latestVersion)`.
    /// Resilient against leading Homebrew API progress banners before `{`.
    public static func parseHomebrewOutdatedFormulaeJSON(_ data: Data) -> [(name: String, installed: String, latest: String)] {
        let jsonSlice: Data = {
            if let openBrace = data.firstIndex(of: UInt8(ascii: "{")) {
                return Data(data[openBrace...])
            }
            return data
        }()
        guard let root = try? JSONSerialization.jsonObject(with: jsonSlice) as? [String: Any],
              let formulae = root["formulae"] as? [[String: Any]] else {
            return []
        }
        var results: [(String, String, String)] = []
        for entry in formulae {
            guard let name = entry["name"] as? String, !name.isEmpty,
                  let latest = entry["current_version"] as? String, !latest.isEmpty else {
                continue
            }
            if (entry["pinned"] as? Bool) == true { continue }
            let installedList = entry["installed_versions"] as? [String] ?? []
            let installed = installedList.last ?? ""
            results.append((name, normalizeVersion(installed), normalizeVersion(latest)))
        }
        return results
    }

    static func installedBunVersion(package: String, home: URL) -> String? {
        guard package.range(of: #"^(?:@[a-zA-Z0-9][\w.-]*/)?[a-zA-Z0-9][\w.-]*$"#,
                            options: .regularExpression) != nil else { return nil }
        let url = home.appendingPathComponent(".bun/install/global/node_modules")
            .appendingPathComponent(package).appendingPathComponent("package.json")
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 2 * 1_024 * 1_024,
              let data = try? Data(contentsOf: url),
              let metadata = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              metadata["name"] as? String == package else { return nil }
        return measuredVersion(metadata["version"] as? String)
    }

    /// Parses `~/.bun/install/global/package.json` `dependencies` into `[(package, version)]`.
    public static func parseBunGlobalPackageJSON(_ data: Data) -> [(package: String, version: String)] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let deps = root["dependencies"] as? [String: Any] else {
            return []
        }
        var out: [(String, String)] = []
        for (pkg, rawSpec) in deps {
            guard let spec = rawSpec as? String else { continue }
            let cleaned = spec.trimmingCharacters(in: CharacterSet(charactersIn: "^~>=< \t\n"))
            let ver = normalizeVersion(cleaned)
            guard !pkg.isEmpty, ver.first?.isNumber == true else { continue }
            out.append((pkg, ver))
        }
        return out.sorted { $0.0 < $1.0 }
    }

    /// Parses `brew list --formula --installed-on-request --versions` lines (`name 1.2.3`).
    public static func parseHomebrewFormulaVersions(_ text: String) -> [(name: String, version: String)] {
        var out: [(String, String)] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2 else { continue }
            out.append((String(parts[0]), normalizeVersion(String(parts.last!))))
        }
        return out
    }

    /// Parses `npm ls -g --depth=0 --json`, skipping core `npm` and `corepack` packages to protect Node runtime compatibility.
    public static func parseNpmGlobalListJSON(_ data: Data) -> [(package: String, version: String)] {
        guard let json = try? JSONSerialization.jsonObject(with: data),
              let root = (json as? [String: Any]) ?? (json as? [[String: Any]])?.first,
              let deps = root["dependencies"] as? [String: Any] else {
            return []
        }
        let excludedCore: Set<String> = ["npm", "corepack"]
        var out: [(String, String)] = []
        for (pkg, rawMeta) in deps {
            guard !excludedCore.contains(pkg),
                  let meta = rawMeta as? [String: Any],
                  let ver = meta["version"] as? String, !ver.isEmpty else {
                continue
            }
            out.append((pkg, normalizeVersion(ver)))
        }
        return out.sorted { $0.0 < $1.0 }
    }

    /// Parses `npm outdated -g --json` into `[package: (current, latest)]`.
    public static func parseNpmOutdatedJSON(_ data: Data) -> [String: (current: String, latest: String)] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        var out: [String: (String, String)] = [:]
        for (pkg, rawVal) in root {
            guard let info = rawVal as? [String: Any],
                  let latest = info["latest"] as? String, !latest.isEmpty else {
                continue
            }
            let current = (info["current"] as? String) ?? ""
            out[pkg] = (normalizeVersion(current), normalizeVersion(latest))
        }
        return out
    }

    /// Parses `uv tool list` output lines (`package-name v1.2.3`).
    public static func parseUvToolList(_ text: String) -> [(package: String, version: String)] {
        var out: [(String, String)] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("-"), !line.lowercased().hasPrefix("no tools") else { continue }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count >= 2 else { continue }
            let pkg = String(parts[0])
            let ver = normalizeVersion(String(parts[1]))
            guard !pkg.isEmpty, ver.first?.isNumber == true else { continue }
            out.append((pkg, ver))
        }
        return out
    }

    /// Parses `pipx list --json` output into `[(package, version)]`.
    public static func parsePipxListJSON(_ data: Data) -> [(package: String, version: String)] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let venvs = root["venvs"] as? [String: Any] else {
            return []
        }
        var out: [(String, String)] = []
        for (pkg, rawVenv) in venvs {
            guard let venv = rawVenv as? [String: Any],
                  let meta = venv["metadata"] as? [String: Any],
                  let mainPkg = meta["main_package"] as? [String: Any],
                  let ver = mainPkg["package_version"] as? String, !ver.isEmpty else {
                continue
            }
            out.append((pkg, normalizeVersion(ver)))
        }
        return out.sorted { $0.0 < $1.0 }
    }

    /// Parses `cargo install --list` header lines (`crate_name v1.2.3:`), skipping local path/git editable installs.
    public static func parseCargoInstallList(_ text: String) -> [(crate: String, version: String)] {
        var out: [(String, String)] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            // Indented lines are binary names under a crate header; skip them.
            if rawLine.first?.isWhitespace == true { continue }
            var line = String(rawLine).trimmingCharacters(in: .whitespaces)
            guard line.hasSuffix(":") else { continue }
            line.removeLast()
            // Skip local path or git installs like `my-tool v0.1.0 (/Users/me/proj)`
            if line.contains("(") { continue }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard parts.count == 2 else { continue }
            let crate = String(parts[0])
            let ver = normalizeVersion(String(parts[1]))
            guard !crate.isEmpty, ver.first?.isNumber == true else { continue }
            out.append((crate, ver))
        }
        return out.sorted { $0.0 < $1.0 }
    }

    /// Parses crates.io `/api/v1/crates/<crate>` JSON response, preferring `max_stable_version`.
    public static func parseCratesIOLatestVersion(_ data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let crateObj = root["crate"] as? [String: Any] else {
            return nil
        }
        if let stable = crateObj["max_stable_version"] as? String, !stable.isEmpty {
            return normalizeVersion(stable)
        }
        if let maxVer = crateObj["max_version"] as? String, !maxVer.isEmpty, !isPrerelease(maxVer) {
            return normalizeVersion(maxVer)
        }
        return nil
    }

    public static func parsePyPILatestVersion(_ data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let info = root["info"] as? [String: Any],
              let ver = info["version"] as? String, !ver.isEmpty else {
            return nil
        }
        return normalizeVersion(ver)
    }

    public static func parseGitHubReleaseTag(_ data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = root["tag_name"] as? String, !tag.isEmpty else {
            return nil
        }
        return normalizeVersion(tag)
    }

    /// Extracts release tag from a GitHub `/releases/latest` redirect Location URL (`.../releases/tag/v1.2.3`).
    public static func parseGitHubRedirectLocationTag(_ location: String) -> String? {
        guard let range = location.range(of: "/releases/tag/") else { return nil }
        let rawTag = String(location[range.upperBound...])
            .split(separator: "?", maxSplits: 1).first.map(String.init) ?? ""
        let decoded = rawTag.removingPercentEncoding ?? rawTag
        let normalized = normalizeVersion(decoded)
        return normalized.isEmpty ? nil : normalized
    }

    /// Extracts first version-like token from CLI `--version` output (e.g. `uv 0.13.10 (...)` -> `0.13.10`).
    public static func extractVersionToken(from text: String) -> String? {
        guard let token = firstRegexMatch(in: text, pattern: #"v?(\d+\.\d+(?:\.\d+)*(?:-[A-Za-z0-9.]+)?)"#) else {
            return nil
        }
        return normalizeVersion(token)
    }

    // MARK: Private Helpers

    private static func stripQuotes(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
            s = String(s.dropFirst().dropLast())
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isArm64OrUniversal(_ url: String) -> Bool {
        let lower = url.lowercased()
        return lower.contains("arm64") || lower.contains("aarch64") || lower.contains("universal")
    }

    private static func resolveHTTPSURL(_ candidate: String, baseURL: String) -> String? {
        if candidate.lowercased().hasPrefix("https://") {
            guard let u = URL(string: candidate), BoundedHTTPSClient.isSafeExternalHTTPSURL(u) else { return nil }
            return candidate
        }
        guard let base = URL(string: baseURL),
              BoundedHTTPSClient.isSafeExternalHTTPSURL(base) else {
            return nil
        }
        let encoded = candidate.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? candidate
        let resolved = base.deletingLastPathComponent().appendingPathComponent(encoded)
        return BoundedHTTPSClient.isSafeExternalHTTPSURL(resolved) ? resolved.absoluteString : nil
    }

    private static func firstRegexMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges >= 2,
              let swiftRange = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }
}
