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
        isRunning: Bool = false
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
    }

    public var canOneClickUpdate: Bool {
        guard status.isPendingUpdate else { return false }
        if case .checkOnly = updateSource { return false }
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

    public static func isPrerelease(_ version: String) -> Bool {
        let lower = normalizeVersion(version).lowercased()
        guard lower.contains("-") || lower.contains("_") else { return false }
        return prereleaseMarkers.contains { marker in
            lower.contains("-\(marker)") || lower.contains("_\(marker)") || lower.contains(".\(marker)")
        }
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

    // MARK: Official Feed Parsers

    public struct CaskFeedRelease: Sendable, Equatable {
        public let version: String
        public let downloadURL: String
        public let sha256: String?
    }

    /// Parses Homebrew Cask JSON API (`https://formulae.brew.sh/api/cask/<token>.json`),
    /// honoring Apple Silicon (`arm64`) variations when present.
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
                .sorted(by: >)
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
              parsed.scheme?.lowercased() == "https",
              let host = parsed.host?.lowercased(),
              host != "localhost",
              host != "127.0.0.1" else {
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
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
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
            return candidate
        }
        guard let base = URL(string: baseURL),
              base.scheme?.lowercased() == "https" else {
            return nil
        }
        let encoded = candidate.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? candidate
        let resolved = base.deletingLastPathComponent().appendingPathComponent(encoded)
        return resolved.absoluteString.lowercased().hasPrefix("https://") ? resolved.absoluteString : nil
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
