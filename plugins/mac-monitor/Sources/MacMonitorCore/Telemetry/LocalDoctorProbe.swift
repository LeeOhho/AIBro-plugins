import Darwin
import Foundation

// MARK: - 0.1ms Zero-External-Network Local AI Environment Doctor (Zero API Key / Secret Reading)
//
// Inspired by Magpie (`yetone/magpie`) `doctor` & multi-agent config awareness:
// 1. Probes ONLY local loopback `127.0.0.1:<port>` and `[::1]:<port>` via non-blocking POSIX TCP socket (<0.2ms on macOS).
// 2. Detects dead system proxy ports (e.g. Clash/Surge/Sing-box exited while macOS proxy stays enabled).
// 3. Cross-checks active AI agent configs (`~/.claude/settings.json`, `~/.codex/config.toml`, etc.)
//    against live loopback gateway ports (Magpie `:3425`, Ollama `:11434`, LM Studio `:1234`, LiteLLM `:4000`).
// 4. Detects corrupted JSON/JSONC/TOML syntax, broken enabled MCP Server `command` binary paths,
//    `NO_PROXY` loopback hijacks, and multi-version CLI PATH shadowing — WITHOUT ever reading,
//    storing, or logging any API key or secret, and with strict false-positive guards for disabled
//    MCP servers (`enabled = false` / `disabled = true` / `disabledMcpServers`), relative paths,
//    multi-line TOML arrays/strings, JSONC comments, and inactive provider profiles.

public enum LocalDoctorProbe {
    public typealias PortLivenessChecker = @Sendable (_ port: Int) -> Bool

    /// Non-blocking POSIX loopback TCP probe to `127.0.0.1:<port>` and `[::1]:<port>`.
    /// Never emits external network packets; returns `false` immediately when both IPv4 & IPv6 loopback refuse connection.
    public static func isLoopbackPortListening(_ port: Int, timeoutMs: Int32 = 30) -> Bool {
        guard port > 0 && port <= 65_535 else { return false }
        if isIPv4LoopbackListening(port, timeoutMs: timeoutMs) {
            return true
        }
        return isIPv6LoopbackListening(port, timeoutMs: timeoutMs)
    }

    private static func isIPv4LoopbackListening(_ port: Int, timeoutMs: Int32) -> Bool {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }

        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr = in_addr(s_addr: UInt32(0x7F00_0001).bigEndian) // Strictly 127.0.0.1 ONLY

        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        return finishNonBlockingConnect(fd: fd, connectRC: rc, timeoutMs: timeoutMs)
    }

    private static func isIPv6LoopbackListening(_ port: Int, timeoutMs: Int32) -> Bool {
        let fd = Darwin.socket(AF_INET6, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return false }
        defer { _ = Darwin.close(fd) }

        let flags = Darwin.fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var addr6 = sockaddr_in6()
        addr6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        addr6.sin6_family = sa_family_t(AF_INET6)
        addr6.sin6_port = in_port_t(UInt16(port).bigEndian)
        addr6.sin6_addr = in6addr_loopback // Strictly ::1 ONLY

        let rc = withUnsafePointer(to: &addr6) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        return finishNonBlockingConnect(fd: fd, connectRC: rc, timeoutMs: timeoutMs)
    }

    private static func finishNonBlockingConnect(fd: Int32, connectRC: Int32, timeoutMs: Int32) -> Bool {
        if connectRC == 0 {
            return true
        }
        guard errno == EINPROGRESS else {
            return false
        }
        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let pollRC = Darwin.poll(&pfd, 1, max(5, timeoutMs))
        guard pollRC > 0, (pfd.revents & Int16(POLLOUT | POLLERR | POLLHUP)) != 0 else {
            return false
        }
        var soError: Int32 = 0
        var optLen = socklen_t(MemoryLayout<Int32>.size)
        guard Darwin.getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &optLen) == 0 else {
            return false
        }
        return soError == 0
    }

    /// Extracts local loopback port if `hostPort` targets `127.0.0.1:<port>`, `localhost:<port>`, or `[::1]:<port>`.
    public static func extractLoopbackPort(fromHostPort raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return nil }
        for prefix in ["127.0.0.1:", "localhost:", "[::1]:", "0.0.0.0:"] {
            if trimmed.hasPrefix(prefix) {
                let tail = trimmed.dropFirst(prefix.count).prefix(while: \.isNumber)
                if let port = Int(tail), port > 0 && port <= 65_535 {
                    return port
                }
            }
        }
        return nil
    }

    /// Extracts local loopback port from a URL string (`http://127.0.0.1:3425/v1` -> `3425`), ignoring non-loopback URLs.
    public static func extractLoopbackPort(fromURLString raw: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let port = extractLoopbackPort(fromHostPort: trimmed) {
            return port
        }
        guard let comps = URLComponents(string: trimmed),
              let host = comps.host?.lowercased(),
              let port = comps.port,
              port > 0 && port <= 65_535 else {
            return nil
        }
        if host == "127.0.0.1" || host == "localhost" || host == "::1" {
            return port
        }
        return nil
    }

    public static func friendlyGatewayName(forPort port: Int) -> String {
        switch port {
        case 3425: "Magpie"
        case 3456: "Claude Router"
        case 4000: "LiteLLM"
        case 11434: "Ollama"
        case 1234: "LM Studio"
        case 1337: "Jan"
        case 7890, 7897, 17890, 6152, 6153, 1080, 1087: "Local Proxy"
        case 8000: "vLLM / Local Gateway"
        case 8080: "llama.cpp / MLX"
        default: "127.0.0.1:\(port)"
        }
    }

    /// Runs a complete, zero-secret, zero-external-network health inspection across system proxy,
    /// installed AI agent config files, MCP server commands, `NO_PROXY` environment, and CLI PATH shadowing.
    public static func inspect(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        proxy: ProxySnapshot,
        hasActiveLocalAIRuntime: Bool,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        searchDirectories: [String]? = nil,
        portChecker: PortLivenessChecker = { isLoopbackPortListening($0) }
    ) -> LocalDoctorSnapshot {
        let searchDirs = searchDirectories ?? CLIPathResolver.enrichedSearchDirectories(homeDirectory: homeDirectory)
        var portCache: [Int: Bool] = [:]
        func checkPort(_ port: Int) -> Bool {
            if let cached = portCache[port] { return cached }
            let alive = portChecker(port)
            portCache[port] = alive
            return alive
        }

        // 1. System Proxy loopback liveness
        var proxyDead = false
        var proxyPort: Int?
        if proxy.enabled && !proxy.isTunnel, let p = extractLoopbackPort(fromHostPort: proxy.host) {
            proxyPort = p
            proxyDead = !checkPort(p)
        }

        // 2. Inspect curated AI agent config files (JSON / JSONC & TOML)
        var deadGateways: [DeadLocalGatewayFinding] = []
        var corruptedConfigs: [CorruptedConfigFinding] = []
        var brokenMCPs: [BrokenMCPCommandFinding] = []
        var configuredAgents: Set<String> = []
        var totalMCPCount = 0

        let fm = FileManager.default
        for spec in AIEcosystemCatalog.agentConfigTargets {
            let fileURL = homeDirectory.appendingPathComponent(spec.relativePath, isDirectory: false)
            guard let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  vals.isSymbolicLink != true,
                  vals.isRegularFile == true,
                  let size = vals.fileSize, size > 0, size <= 4 * 1_048_576,
                  let data = try? Data(contentsOf: fileURL) else {
                continue
            }

            configuredAgents.insert(spec.agentName)
            let isGatewaySelfConfig = (spec.id == "magpie-toml")

            switch spec.format {
            case .json:
                let inspected = inspectJSONConfig(
                    data: data,
                    agentName: spec.agentName,
                    relativePath: spec.relativePath,
                    configFileURL: fileURL,
                    searchDirs: searchDirs,
                    homeDirectory: homeDirectory,
                    checkPort: checkPort
                )
                if let bad = inspected.corrupted {
                    corruptedConfigs.append(bad)
                }
                totalMCPCount += inspected.mcpCount
                deadGateways.append(contentsOf: inspected.deadGateways)
                brokenMCPs.append(contentsOf: inspected.brokenMCPs)

            case .toml:
                let inspected = inspectTOMLConfig(
                    data: data,
                    agentName: spec.agentName,
                    relativePath: spec.relativePath,
                    configFileURL: fileURL,
                    isGatewaySelfConfig: isGatewaySelfConfig,
                    searchDirs: searchDirs,
                    homeDirectory: homeDirectory,
                    checkPort: checkPort
                )
                if let bad = inspected.corrupted {
                    corruptedConfigs.append(bad)
                }
                totalMCPCount += inspected.mcpCount
                deadGateways.append(contentsOf: inspected.deadGateways)
                brokenMCPs.append(contentsOf: inspected.brokenMCPs)
            }
        }

        // Deduplicate dead gateways by `(agentName, port)`
        var seenGW: Set<String> = []
        deadGateways = deadGateways.filter { seenGW.insert("\($0.agentName):\($0.port)").inserted }

        // 3. Check `NO_PROXY` loopback hijack ONLY when a local AI HTTP runtime is actively running
        let hasEnvProxy = ["HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"].contains { key in
            guard let v = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
            return !v.isEmpty
        }
        let noProxyRaw = (environment["NO_PROXY"] ?? environment["no_proxy"] ?? "").lowercased()
        let coversLoopback = noProxyRaw.contains("127.0.0.1") || noProxyRaw.contains("localhost") || noProxyRaw == "*"
        let noProxyHijack = hasEnvProxy && !coversLoopback && hasActiveLocalAIRuntime

        // 4. Check core AI CLI multi-version PATH shadowing (ignoring inactive multi-Node `.nvm/versions/node/` siblings)
        var shadowed: [ShadowedCLIFinding] = []
        for bin in ["claude", "codex", "gemini", "opencode", "magpie", "uv"] {
            var resolvedHits: [(rawPath: String, canonicalPath: String)] = []
            var seenCanonical: Set<String> = []
            var seenNVMNodeBin = false
            for dir in searchDirs {
                let isNVMVersionDir = dir.contains("/.nvm/versions/node/")
                if isNVMVersionDir && seenNVMNodeBin {
                    continue
                }
                let candidate = (dir as NSString).appendingPathComponent(bin)
                guard fm.isExecutableFile(atPath: candidate) else { continue }
                if isNVMVersionDir {
                    seenNVMNodeBin = true
                }
                let canonical = URL(fileURLWithPath: candidate).resolvingSymlinksInPath().standardizedFileURL.path
                if seenCanonical.insert(canonical).inserted {
                    resolvedHits.append((candidate, canonical))
                }
            }
            if resolvedHits.count >= 2 {
                shadowed.append(ShadowedCLIFinding(
                    binary: bin,
                    primaryPath: resolvedHits[0].rawPath,
                    shadowedPath: resolvedHits[1].rawPath
                ))
            }
        }

        return LocalDoctorSnapshot(
            systemProxyPortDead: proxyDead,
            systemProxyPort: proxyPort,
            deadLocalGateways: Array(deadGateways.prefix(4)),
            corruptedConfigFiles: Array(corruptedConfigs.prefix(3)),
            brokenMCPCommands: Array(brokenMCPs.prefix(4)),
            noProxyLoopbackHijack: noProxyHijack,
            shadowedCLIs: Array(shadowed.prefix(4)),
            configuredAgentCount: configuredAgents.count,
            configuredMCPCount: totalMCPCount
        )
    }

    // MARK: - Private Zero-Secret JSON/JSONC & Stateful TOML Structural Inspectors

    private struct ConfigInspectionResult {
        var corrupted: CorruptedConfigFinding?
        var mcpCount: Int = 0
        var deadGateways: [DeadLocalGatewayFinding] = []
        var brokenMCPs: [BrokenMCPCommandFinding] = []
    }

    private static let endpointKeyTokens = ["base_url", "baseurl", "endpoint", "api_base", "proxy", "http_proxy", "https_proxy"]

    private static func isEndpointKey(_ key: String) -> Bool {
        let lower = key.lowercased()
        // Explicitly reject anything mentioning key, token, secret, password, auth, header
        if lower.contains("key") || lower.contains("token") || lower.contains("secret")
            || lower.contains("password") || lower.contains("auth") {
            return false
        }
        return endpointKeyTokens.contains { lower.contains($0) }
    }

    private static func expandHomePath(_ raw: String, homeDirectory: URL) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "~" || trimmed == "$HOME" || trimmed == "${HOME}" {
            return homeDirectory.path
        }
        for prefix in ["~/", "$HOME/", "${HOME}/"] where trimmed.hasPrefix(prefix) {
            return homeDirectory.appendingPathComponent(String(trimmed.dropFirst(prefix.count))).path
        }
        return trimmed
    }

    /// Validates an enabled MCP server `command` without false-flagging:
    /// - runtime template variables (`${CLAUDE_PLUGIN_ROOT}`, `${workspaceFolder}`, `$PROJECT_DIR`)
    /// - relative paths resolved against `cwd`, `configDir`, `configDir/<serverName>` (e.g. Codex `~/.codex/computer-use/`), or `$HOME`
    /// - workspace-relative paths (`./...`, `.venv/...`) when `cwd` is omitted (resolved dynamically at agent launch time)
    private static func isMCPCommandValid(
        rawCommand: String,
        explicitCwd: String?,
        serverName: String,
        configFileURL: URL,
        searchDirs: [String],
        homeDirectory: URL
    ) -> Bool {
        let cmd = expandHomePath(rawCommand, homeDirectory: homeDirectory)
        guard !cmd.isEmpty else { return false }

        // Runtime environment / IDE template variables are expanded by the host agent at launch
        if cmd.contains("$") {
            return true
        }

        // Shell builtins or `/usr/bin/env` wrappers
        let shellWrappers: Set<String> = ["sh", "bash", "zsh", "env", "/usr/bin/env", "/bin/sh", "/bin/bash", "/bin/zsh"]
        if shellWrappers.contains(cmd) {
            return true
        }

        let fm = FileManager.default

        // Case 1: Bare binary name in PATH (`npx`, `uvx`, `node`, `docker`, etc.)
        if !cmd.contains("/") {
            if CLIPathResolver.findExecutable(cmd, in: searchDirs) != nil {
                return true
            }
            // Fallback for single-string `"npx -y @pkg/mcp"` command specifications
            if cmd.contains(where: \.isWhitespace),
               let firstToken = cmd.split(whereSeparator: \.isWhitespace).first.map(String.init),
               !firstToken.isEmpty {
                if shellWrappers.contains(firstToken) || CLIPathResolver.findExecutable(firstToken, in: searchDirs) != nil {
                    return true
                }
            }
            return false
        }

        // Case 2: Absolute path (`/Users/...`, `/opt/homebrew/...`, or expanded `~/...`)
        if cmd.hasPrefix("/") {
            if fm.isExecutableFile(atPath: cmd) {
                return true
            }
            // Fallback for single-string `"/opt/homebrew/bin/npx -y @pkg/mcp"`
            if cmd.contains(where: \.isWhitespace),
               let firstToken = cmd.split(whereSeparator: \.isWhitespace).first.map(String.init),
               firstToken.hasPrefix("/"),
               fm.isExecutableFile(atPath: firstToken) {
                return true
            }
            return false
        }

        // Case 3: Relative path containing `/` (`./Codex Computer Use.app/...`, `.venv/bin/python`, `../bin/mcp`)
        let configDir = configFileURL.deletingLastPathComponent()
        let staticBaseDirs = [
            configDir,
            configDir.appendingPathComponent(serverName, isDirectory: true),
            homeDirectory,
        ]

        if let rawCwd = explicitCwd?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCwd.isEmpty {
            if rawCwd.contains("$") {
                return true
            }
            let expandedCwd = expandHomePath(rawCwd, homeDirectory: homeDirectory)
            let cwdURL = expandedCwd.hasPrefix("/")
                ? URL(fileURLWithPath: expandedCwd, isDirectory: true)
                : configDir.appendingPathComponent(expandedCwd, isDirectory: true).standardizedFileURL

            for base in ([cwdURL] + staticBaseDirs) {
                let candidate = base.appendingPathComponent(cmd).standardizedFileURL.path
                if fm.isExecutableFile(atPath: candidate) {
                    return true
                }
            }
            // Explicit `cwd` was configured, yet neither `cwd` nor known config directories contain the executable
            return false
        }

        // No explicit `cwd`: check `configDir`, `configDir/<serverName>` (e.g. `~/.codex/computer-use/`), and `$HOME`.
        for base in staticBaseDirs {
            let candidate = base.appendingPathComponent(cmd).standardizedFileURL.path
            if fm.isExecutableFile(atPath: candidate) {
                return true
            }
        }

        // Without an explicit `cwd`, relative commands (`./...`, `.venv/...`) resolve against the user's dynamic
        // project workspace or app-internal runtime CWD rather than this background plugin's `/` CWD.
        return true
    }

    // MARK: JSON / JSONC Inspector

    private static func inspectJSONConfig(
        data: Data,
        agentName: String,
        relativePath: String,
        configFileURL: URL,
        searchDirs: [String],
        homeDirectory: URL,
        checkPort: (Int) -> Bool
    ) -> ConfigInspectionResult {
        var res = ConfigInspectionResult()
        let rawText = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{FEFF}")))
        guard !rawText.isEmpty else { return res }

        let parsedObj: [String: Any]? = {
            if let strict = (try? JSONSerialization.jsonObject(with: Data(rawText.utf8), options: [.fragmentsAllowed])) as? [String: Any] {
                return strict
            }
            let sanitized = sanitizeJSONC(rawText)
            return (try? JSONSerialization.jsonObject(with: Data(sanitized.utf8), options: [.fragmentsAllowed])) as? [String: Any]
        }()

        guard let obj = parsedObj else {
            res.corrupted = CorruptedConfigFinding(agentName: agentName, relativePath: relativePath)
            return res
        }

        // 1. Check top-level and `env` dictionary for active loopback gateway/proxy URLs (never reading secret keys!)
        func scanEndpointDict(_ dict: [String: Any]) {
            for (k, v) in dict where isEndpointKey(k) {
                if let urlStr = v as? String, let port = extractLoopbackPort(fromURLString: urlStr), !checkPort(port) {
                    res.deadGateways.append(DeadLocalGatewayFinding(
                        agentName: agentName,
                        gatewayName: friendlyGatewayName(forPort: port),
                        port: port
                    ))
                }
            }
        }
        scanEndpointDict(obj)
        if let envDict = obj["env"] as? [String: Any] {
            scanEndpointDict(envDict)
        }

        // 2. Collect top-level disabled MCP server name lists (e.g. Claude Code `disabledMcpServers`)
        var disabledNames: Set<String> = []
        for listKey in ["disabledMcpServers", "disabled_mcp_servers"] {
            if let arr = obj[listKey] as? [String] {
                disabledNames.formUnion(arr)
            }
        }

        // 3. Inspect `mcpServers` / `context_servers` (Zed) / `mcp.servers` (VS Code) / `mcp` (OpenCode)
        let mcpMap: [String: Any]? = {
            if let m = obj["mcpServers"] as? [String: Any] { return m }
            if let m = obj["mcp_servers"] as? [String: Any] { return m }
            if let m = obj["context_servers"] as? [String: Any] { return m }
            if let mcpObj = obj["mcp"] as? [String: Any] {
                if let nested = mcpObj["servers"] as? [String: Any] {
                    return nested
                }
                // OpenCode `opencode.json` places server definitions directly under `"mcp": { "<name>": { ... } }`
                let looksLikeDirectServerMap = mcpObj.values.contains { val in
                    guard let d = val as? [String: Any] else { return false }
                    return d["command"] != nil || d["url"] != nil || d["type"] != nil || d["enabled"] != nil
                }
                if looksLikeDirectServerMap {
                    return mcpObj
                }
            }
            return nil
        }()

        if let mcpMap {
            for (serverName, rawSpec) in mcpMap.sorted(by: { $0.key < $1.key }) {
                guard let spec = rawSpec as? [String: Any] else { continue }
                if disabledNames.contains(serverName)
                    || (spec["disabled"] as? Bool) == true
                    || (spec["enabled"] as? Bool) == false {
                    continue
                }
                res.mcpCount += 1

                let explicitCwd = (spec["cwd"] as? String)
                    ?? (spec["working_directory"] as? String)
                    ?? (spec["workingDirectory"] as? String)

                let commandToValidate: String? = {
                    if let cmd = spec["command"] as? String {
                        return cmd
                    }
                    if let cmdArr = spec["command"] as? [String], let first = cmdArr.first {
                        return first
                    }
                    if let cmdObj = spec["command"] as? [String: Any], let path = cmdObj["path"] as? String {
                        return path
                    }
                    return nil
                }()

                if let cmd = commandToValidate,
                   !isMCPCommandValid(
                       rawCommand: cmd,
                       explicitCwd: explicitCwd,
                       serverName: serverName,
                       configFileURL: configFileURL,
                       searchDirs: searchDirs,
                       homeDirectory: homeDirectory
                   ) {
                    res.brokenMCPs.append(BrokenMCPCommandFinding(
                        agentName: agentName,
                        serverName: serverName,
                        missingCommand: cmd
                    ))
                }
            }
        }
        return res
    }

    /// Strips `//` line comments, `/* ... */` block comments, and trailing commas before `}` or `]` outside JSON strings.
    private static func sanitizeJSONC(_ text: String) -> String {
        let chars = Array(text)
        let n = chars.count
        var stripped: [Character] = []
        stripped.reserveCapacity(n)

        var i = 0
        var inString = false
        var escaped = false

        while i < n {
            let ch = chars[i]
            if inString {
                stripped.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
                i += 1
                continue
            }

            if ch == "\"" {
                inString = true
                stripped.append(ch)
                i += 1
                continue
            }

            // `//` line comment
            if ch == "/" && i + 1 < n && chars[i + 1] == "/" {
                i += 2
                while i < n && chars[i] != "\n" && chars[i] != "\r" {
                    i += 1
                }
                continue
            }

            // `/* ... */` block comment
            if ch == "/" && i + 1 < n && chars[i + 1] == "*" {
                i += 2
                while i + 1 < n && !(chars[i] == "*" && chars[i + 1] == "/") {
                    i += 1
                }
                i += 2
                continue
            }

            stripped.append(ch)
            i += 1
        }

        // Remove trailing commas immediately preceding `}` or `]` (ignoring intervening whitespace)
        var out: [Character] = []
        out.reserveCapacity(stripped.count)
        inString = false
        escaped = false

        for idx in 0..<stripped.count {
            let ch = stripped[idx]
            if inString {
                out.append(ch)
                if escaped {
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inString = false
                }
                continue
            }
            if ch == "\"" {
                inString = true
                out.append(ch)
                continue
            }
            if ch == "," {
                var lookahead = idx + 1
                while lookahead < stripped.count && stripped[lookahead].isWhitespace {
                    lookahead += 1
                }
                if lookahead < stripped.count && (stripped[lookahead] == "}" || stripped[lookahead] == "]") {
                    continue
                }
            }
            out.append(ch)
        }
        return String(out)
    }

    // MARK: Stateful TOML v1.0 Structural Inspector

    private enum TOMLMultilineStringState {
        case none
        case basicDouble
        case literalSingle
    }

    private struct TOMLMCPServerSpec {
        let name: String
        var command: String?
        var cwd: String?
        var enabled: Bool?
        var disabled: Bool?
    }

    private static func inspectTOMLConfig(
        data: Data,
        agentName: String,
        relativePath: String,
        configFileURL: URL,
        isGatewaySelfConfig: Bool,
        searchDirs: [String],
        homeDirectory: URL,
        checkPort: (Int) -> Bool
    ) -> ConfigInspectionResult {
        var res = ConfigInspectionResult()
        let text = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}"))
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return res
        }

        var currentSectionPath: [String] = []
        var multilineState: TOMLMultilineStringState = .none
        var bracketDepth = 0
        var braceDepth = 0

        var activeModelProvider: String?
        var topLevelEndpoints: [String] = []
        var providerEndpoints: [(provider: String, url: String)] = []

        var mcpOrder: [String] = []
        var mcpSpecs: [String: TOMLMCPServerSpec] = [:]

        func touchMCPSpec(_ name: String) {
            if mcpSpecs[name] == nil {
                mcpOrder.append(name)
                mcpSpecs[name] = TOMLMCPServerSpec(name: name)
            }
        }

        func applyMCPField(serverName: String, field: String, cleanValue: String) {
            touchMCPSpec(serverName)
            switch field {
            case "enabled":
                if let b = parseTOMLBoolScalar(cleanValue) {
                    mcpSpecs[serverName]?.enabled = b
                }
            case "disabled":
                if let b = parseTOMLBoolScalar(cleanValue) {
                    mcpSpecs[serverName]?.disabled = b
                }
            case "command":
                if let s = parseTOMLStringScalar(cleanValue) ?? parseTOMLFirstArrayString(cleanValue) {
                    mcpSpecs[serverName]?.command = s
                }
            case "cwd", "working_directory", "workingDirectory":
                if let s = parseTOMLStringScalar(cleanValue) {
                    mcpSpecs[serverName]?.cwd = s
                }
            default:
                break
            }
        }

        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = String(rawLine)

            // Continuation of an open multi-line string (`"""`/`'''`), multi-line array `[...]`, or inline table `{...}`
            if multilineState != .none || bracketDepth > 0 || braceDepth > 0 {
                guard advanceTOMLValueState(
                    line,
                    multiline: &multilineState,
                    brackets: &bracketDepth,
                    braces: &braceDepth
                ) else {
                    res.corrupted = CorruptedConfigFinding(agentName: agentName, relativePath: relativePath)
                    return res
                }
                continue
            }

            let trimmedLeading = line.drop(while: { $0 == " " || $0 == "\t" })
            if trimmedLeading.isEmpty || trimmedLeading.hasPrefix("#") {
                continue
            }

            // Section header `[table]` or `[[array_of_tables]]`
            if trimmedLeading.hasPrefix("[") {
                let headerNoComment = stripTOMLInlineComment(String(trimmedLeading)).trimmingCharacters(in: .whitespaces)
                let inner: String
                if headerNoComment.hasPrefix("[[") {
                    guard headerNoComment.hasSuffix("]]"), headerNoComment.count > 4 else {
                        res.corrupted = CorruptedConfigFinding(agentName: agentName, relativePath: relativePath)
                        return res
                    }
                    inner = String(headerNoComment.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
                } else {
                    guard headerNoComment.hasSuffix("]"), headerNoComment.count > 2 else {
                        res.corrupted = CorruptedConfigFinding(agentName: agentName, relativePath: relativePath)
                        return res
                    }
                    inner = String(headerNoComment.dropFirst(1).dropLast(1)).trimmingCharacters(in: .whitespaces)
                }
                guard let segments = parseTOMLDottedPath(inner), !segments.isEmpty else {
                    res.corrupted = CorruptedConfigFinding(agentName: agentName, relativePath: relativePath)
                    return res
                }
                currentSectionPath = segments
                if let mcpServer = matchMCPServerTableRoot(segments) {
                    touchMCPSpec(mcpServer)
                }
                continue
            }

            // Top-level `key = value` statement (find `=` outside quotes so quoted keys like `"/a=b/c" = ...` work)
            let stmtLine = String(trimmedLeading)
            guard let eqIdx = firstEqualsOutsideQuotes(in: stmtLine) else {
                res.corrupted = CorruptedConfigFinding(agentName: agentName, relativePath: relativePath)
                return res
            }

            let rawKeyPart = String(stmtLine[..<eqIdx]).trimmingCharacters(in: .whitespaces)
            let rawValPart = String(stmtLine[stmtLine.index(after: eqIdx)...]).trimmingCharacters(in: .whitespaces)

            guard let keySegments = parseTOMLDottedPath(rawKeyPart), !keySegments.isEmpty else {
                res.corrupted = CorruptedConfigFinding(agentName: agentName, relativePath: relativePath)
                return res
            }
            if rawValPart.isEmpty || rawValPart.hasPrefix("#") {
                res.corrupted = CorruptedConfigFinding(agentName: agentName, relativePath: relativePath)
                return res
            }

            guard advanceTOMLValueState(
                rawValPart,
                multiline: &multilineState,
                brackets: &bracketDepth,
                braces: &braceDepth
            ) else {
                res.corrupted = CorruptedConfigFinding(agentName: agentName, relativePath: relativePath)
                return res
            }

            let fullPath = currentSectionPath + keySegments
            let cleanScalar = (multilineState == .none && bracketDepth == 0 && braceDepth == 0)
                ? stripTOMLInlineComment(rawValPart).trimmingCharacters(in: .whitespaces)
                : rawValPart

            // Track active `model_provider` & active gateway endpoints (ignoring inactive `[model_providers.*]` profiles)
            if fullPath == ["model_provider"], let provider = parseTOMLStringScalar(cleanScalar) {
                activeModelProvider = provider
            } else if !isGatewaySelfConfig {
                if fullPath.count == 1, isEndpointKey(fullPath[0]), let urlStr = parseTOMLStringScalar(cleanScalar) {
                    topLevelEndpoints.append(urlStr)
                } else if fullPath.count == 3, fullPath[0] == "model_providers", isEndpointKey(fullPath[2]),
                          let urlStr = parseTOMLStringScalar(cleanScalar) {
                    providerEndpoints.append((provider: fullPath[1], url: urlStr))
                }
            }

            // Track MCP server fields (`[mcp_servers.<name>]` / dotted keys / inline table `{ command = "...", enabled = false }`)
            if let (serverName, field) = matchMCPServerFieldPath(fullPath) {
                applyMCPField(serverName: serverName, field: field, cleanValue: cleanScalar)
            } else if let inlineServerName = matchMCPServerTableRoot(fullPath),
                      cleanScalar.hasPrefix("{"), cleanScalar.hasSuffix("}") {
                touchMCPSpec(inlineServerName)
                let innerPairs = parseTOMLInlineTablePairs(String(cleanScalar.dropFirst().dropLast()))
                for (k, v) in innerPairs {
                    applyMCPField(serverName: inlineServerName, field: k, cleanValue: v)
                }
            }
        }

        // Unclosed multiline string, array, or inline table at EOF
        if multilineState != .none || bracketDepth != 0 || braceDepth != 0 {
            res.corrupted = CorruptedConfigFinding(agentName: agentName, relativePath: relativePath)
            return res
        }

        // Evaluate active gateway endpoints
        var activeURLs = topLevelEndpoints
        if let activeModelProvider {
            for item in providerEndpoints where item.provider == activeModelProvider {
                activeURLs.append(item.url)
            }
        }
        for urlStr in activeURLs {
            if let port = extractLoopbackPort(fromURLString: urlStr), !checkPort(port) {
                res.deadGateways.append(DeadLocalGatewayFinding(
                    agentName: agentName,
                    gatewayName: friendlyGatewayName(forPort: port),
                    port: port
                ))
            }
        }

        // Evaluate ONLY enabled MCP servers (skipping `enabled = false` or `disabled = true`)
        for name in mcpOrder {
            guard let spec = mcpSpecs[name] else { continue }
            if spec.enabled == false || spec.disabled == true {
                continue
            }
            res.mcpCount += 1
            if let cmd = spec.command,
               !isMCPCommandValid(
                   rawCommand: cmd,
                   explicitCwd: spec.cwd,
                   serverName: spec.name,
                   configFileURL: configFileURL,
                   searchDirs: searchDirs,
                   homeDirectory: homeDirectory
               ) {
                res.brokenMCPs.append(BrokenMCPCommandFinding(
                    agentName: agentName,
                    serverName: spec.name,
                    missingCommand: cmd
                ))
            }
        }

        return res
    }

    // MARK: TOML Lexical Helpers

    /// Matches exact root path of an MCP server table (`["mcp_servers", "<name>"]` or `["mcp", "servers", "<name>"]`),
    /// ignoring nested sub-tables like `["mcp_servers", "<name>", "env"]`.
    private static func matchMCPServerTableRoot(_ path: [String]) -> String? {
        if path.count == 2 && (path[0] == "mcp_servers" || path[0] == "mcpServers") && !path[1].isEmpty {
            return path[1]
        }
        if path.count == 3 && path[0] == "mcp" && path[1] == "servers" && !path[2].isEmpty {
            return path[2]
        }
        return nil
    }

    /// Matches direct field of an MCP server (`["mcp_servers", "<name>", "<field>"]`), ignoring nested `.env` sub-tables.
    private static func matchMCPServerFieldPath(_ path: [String]) -> (serverName: String, field: String)? {
        if path.count == 3 && (path[0] == "mcp_servers" || path[0] == "mcpServers") && !path[1].isEmpty {
            return (path[1], path[2])
        }
        if path.count == 4 && path[0] == "mcp" && path[1] == "servers" && !path[2].isEmpty {
            return (path[2], path[3])
        }
        return nil
    }

    /// Advances TOML string/comment/bracket/brace state across a single line.
    private static func advanceTOMLValueState(
        _ line: String,
        multiline: inout TOMLMultilineStringState,
        brackets: inout Int,
        braces: inout Int
    ) -> Bool {
        let chars = Array(line)
        let n = chars.count
        var i = 0
        var inSingleLineDouble = false
        var inSingleLineSingle = false

        while i < n {
            switch multiline {
            case .basicDouble:
                if chars[i] == "\\" {
                    i += 2
                    continue
                }
                if i + 2 < n && chars[i] == "\"" && chars[i + 1] == "\"" && chars[i + 2] == "\"" {
                    i += 3
                    // Up to 2 additional quotes are valid at end of `"""..."""""`
                    while i < n && chars[i] == "\"" {
                        i += 1
                    }
                    multiline = .none
                    continue
                }
                i += 1

            case .literalSingle:
                if i + 2 < n && chars[i] == "'" && chars[i + 1] == "'" && chars[i + 2] == "'" {
                    i += 3
                    while i < n && chars[i] == "'" {
                        i += 1
                    }
                    multiline = .none
                    continue
                }
                i += 1

            case .none:
                let ch = chars[i]
                if inSingleLineDouble {
                    if ch == "\\" {
                        i += 2
                        continue
                    }
                    if ch == "\"" {
                        inSingleLineDouble = false
                    }
                    i += 1
                    continue
                }
                if inSingleLineSingle {
                    if ch == "'" {
                        inSingleLineSingle = false
                    }
                    i += 1
                    continue
                }

                if i + 2 < n && ch == "\"" && chars[i + 1] == "\"" && chars[i + 2] == "\"" {
                    multiline = .basicDouble
                    i += 3
                    continue
                }
                if i + 2 < n && ch == "'" && chars[i + 1] == "'" && chars[i + 2] == "'" {
                    multiline = .literalSingle
                    i += 3
                    continue
                }
                if ch == "\"" {
                    inSingleLineDouble = true
                    i += 1
                    continue
                }
                if ch == "'" {
                    inSingleLineSingle = true
                    i += 1
                    continue
                }
                if ch == "#" {
                    break
                }
                if ch == "[" {
                    brackets += 1
                } else if ch == "]" {
                    brackets -= 1
                    if brackets < 0 { return false }
                } else if ch == "{" {
                    braces += 1
                } else if ch == "}" {
                    braces -= 1
                    if braces < 0 { return false }
                }
                i += 1
            }
        }

        // Single-line TOML strings cannot span across newlines
        if inSingleLineDouble || inSingleLineSingle {
            return false
        }
        return true
    }

    private static func firstEqualsOutsideQuotes(in line: String) -> String.Index? {
        var inDouble = false
        var inSingle = false
        var escaped = false
        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            if escaped {
                escaped = false
                idx = line.index(after: idx)
                continue
            }
            if ch == "\\" && inDouble {
                escaped = true
                idx = line.index(after: idx)
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
            } else if ch == "'" && !inDouble {
                inSingle.toggle()
            } else if ch == "#" && !inDouble && !inSingle {
                return nil
            } else if ch == "=" && !inDouble && !inSingle {
                return idx
            }
            idx = line.index(after: idx)
        }
        return nil
    }

    /// Parses a TOML dotted table or key path (e.g. `mcp_servers."my.server".env` or `"/Users/me/work"`) into segments.
    private static func parseTOMLDottedPath(_ raw: String) -> [String]? {
        let chars = Array(raw.trimmingCharacters(in: .whitespaces))
        guard !chars.isEmpty else { return nil }

        var segments: [String] = []
        var current = ""
        var inDouble = false
        var inSingle = false
        var wasQuotedSegment = false
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if inDouble {
                if ch == "\\" {
                    guard i + 1 < chars.count else { return nil }
                    current.append(unescapeTOMLBasicChar(chars[i + 1]))
                    i += 2
                    continue
                }
                if ch == "\"" {
                    inDouble = false
                    i += 1
                    continue
                }
                current.append(ch)
                i += 1
                continue
            }
            if inSingle {
                if ch == "'" {
                    inSingle = false
                    i += 1
                    continue
                }
                current.append(ch)
                i += 1
                continue
            }

            if ch == "\"" {
                inDouble = true
                wasQuotedSegment = true
                i += 1
                continue
            }
            if ch == "'" {
                inSingle = true
                wasQuotedSegment = true
                i += 1
                continue
            }
            if ch == "." {
                let seg = wasQuotedSegment ? current : current.trimmingCharacters(in: .whitespaces)
                if seg.isEmpty && !wasQuotedSegment { return nil }
                if !wasQuotedSegment && seg.contains(where: { $0.isWhitespace || $0 == "[" || $0 == "]" }) {
                    return nil
                }
                segments.append(seg)
                current = ""
                wasQuotedSegment = false
                i += 1
                continue
            }
            current.append(ch)
            i += 1
        }

        if inDouble || inSingle {
            return nil
        }
        let lastSeg = wasQuotedSegment ? current : current.trimmingCharacters(in: .whitespaces)
        if lastSeg.isEmpty && !wasQuotedSegment {
            return nil
        }
        // Bare TOML key segments cannot contain spaces or `[`/`]`
        if !wasQuotedSegment && lastSeg.contains(where: { $0.isWhitespace || $0 == "[" || $0 == "]" }) {
            return nil
        }
        segments.append(lastSeg)
        return segments
    }

    private static func parseTOMLInlineTablePairs(_ inner: String) -> [(String, String)] {
        let chars = Array(inner)
        var items: [String] = []
        var current = ""
        var inDouble = false
        var inSingle = false
        var bracketDepth = 0
        var braceDepth = 0
        var i = 0

        while i < chars.count {
            let ch = chars[i]
            if inDouble {
                current.append(ch)
                if ch == "\\" && i + 1 < chars.count {
                    current.append(chars[i + 1])
                    i += 2
                    continue
                }
                if ch == "\"" { inDouble = false }
                i += 1
                continue
            }
            if inSingle {
                current.append(ch)
                if ch == "'" { inSingle = false }
                i += 1
                continue
            }
            if ch == "\"" { inDouble = true; current.append(ch); i += 1; continue }
            if ch == "'" { inSingle = true; current.append(ch); i += 1; continue }
            if ch == "[" { bracketDepth += 1 }
            else if ch == "]" { bracketDepth = max(0, bracketDepth - 1) }
            else if ch == "{" { braceDepth += 1 }
            else if ch == "}" { braceDepth = max(0, braceDepth - 1) }
            else if ch == "," && bracketDepth == 0 && braceDepth == 0 {
                items.append(current)
                current = ""
                i += 1
                continue
            }
            current.append(ch)
            i += 1
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty {
            items.append(current)
        }

        var pairs: [(String, String)] = []
        for item in items {
            let trimmed = item.trimmingCharacters(in: .whitespaces)
            guard let eq = firstEqualsOutsideQuotes(in: trimmed) else { continue }
            let kRaw = String(trimmed[..<eq]).trimmingCharacters(in: .whitespaces)
            let vRaw = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if let kSegs = parseTOMLDottedPath(kRaw), kSegs.count == 1 {
                pairs.append((kSegs[0], vRaw))
            }
        }
        return pairs
    }

    private static func stripTOMLInlineComment(_ line: String) -> String {
        var inDouble = false
        var inSingle = false
        var escaped = false
        var out = ""
        for ch in line {
            if escaped {
                out.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inDouble {
                out.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" && !inSingle {
                inDouble.toggle()
                out.append(ch)
                continue
            }
            if ch == "'" && !inDouble {
                inSingle.toggle()
                out.append(ch)
                continue
            }
            if ch == "#" && !inDouble && !inSingle {
                break
            }
            out.append(ch)
        }
        return out
    }

    private static func parseTOMLBoolScalar(_ raw: String) -> Bool? {
        switch raw.trimmingCharacters(in: .whitespaces) {
        case "true": true
        case "false": false
        default: nil
        }
    }

    private static func parseTOMLStringScalar(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("\"\"\"") && s.hasSuffix("\"\"\"") && s.count >= 6 {
            return String(s.dropFirst(3).dropLast(3))
        }
        if s.hasPrefix("'''") && s.hasSuffix("'''") && s.count >= 6 {
            return String(s.dropFirst(3).dropLast(3))
        }
        if s.hasPrefix("'") && s.hasSuffix("'") && s.count >= 2 {
            return String(s.dropFirst().dropLast())
        }
        if s.hasPrefix("\"") && s.hasSuffix("\"") && s.count >= 2 {
            let inner = Array(s.dropFirst().dropLast())
            var out = ""
            var i = 0
            while i < inner.count {
                if inner[i] == "\\" && i + 1 < inner.count {
                    out.append(unescapeTOMLBasicChar(inner[i + 1]))
                    i += 2
                } else {
                    out.append(inner[i])
                    i += 1
                }
            }
            return out
        }
        return nil
    }

    private static func parseTOMLFirstArrayString(_ raw: String) -> String? {
        let s = raw.trimmingCharacters(in: .whitespaces)
        guard s.hasPrefix("[") && s.hasSuffix("]") && s.count >= 2 else { return nil }
        let inner = s.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
        guard !inner.isEmpty else { return nil }
        // Extract first element outside quotes
        var inDouble = false
        var inSingle = false
        var escaped = false
        var firstElem = ""
        for ch in inner {
            if escaped {
                firstElem.append(ch)
                escaped = false
                continue
            }
            if ch == "\\" && inDouble {
                firstElem.append(ch)
                escaped = true
                continue
            }
            if ch == "\"" && !inSingle { inDouble.toggle() }
            else if ch == "'" && !inDouble { inSingle.toggle() }
            else if ch == "," && !inDouble && !inSingle { break }
            firstElem.append(ch)
        }
        return parseTOMLStringScalar(firstElem)
    }

    private static func unescapeTOMLBasicChar(_ ch: Character) -> Character {
        switch ch {
        case "n": "\n"
        case "r": "\r"
        case "t": "\t"
        case "\"": "\""
        case "\\": "\\"
        case "/": "/"
        default: ch
        }
    }
}
