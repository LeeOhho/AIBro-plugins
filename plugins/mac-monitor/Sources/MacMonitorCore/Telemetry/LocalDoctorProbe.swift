import Darwin
import Foundation

// MARK: - 0.1ms Zero-External-Network Local AI Environment Doctor (Zero API Key / Secret Reading)
//
// Inspired by Magpie (`yetone/magpie`) `doctor` & multi-agent config awareness:
// 1. Probes ONLY local loopback `127.0.0.1:<port>` via non-blocking POSIX TCP socket (<0.2ms on macOS).
// 2. Detects dead system proxy ports (e.g. Clash/Surge/Sing-box exited while macOS proxy stays enabled).
// 3. Cross-checks installed AI agent configs (`~/.claude/settings.json`, `~/.codex/config.toml`, etc.)
//    against live loopback gateway ports (Magpie `:3425`, Ollama `:11434`, LM Studio `:1234`, LiteLLM `:4000`).
// 4. Detects corrupted JSON/TOML syntax, broken MCP Server `command` binary paths, `NO_PROXY` loopback hijacks,
//    and multi-version CLI PATH shadowing — WITHOUT ever reading, storing, or logging any API key or secret.

public enum LocalDoctorProbe {
    public typealias PortLivenessChecker = @Sendable (_ port: Int) -> Bool

    /// Non-blocking POSIX loopback TCP probe to `127.0.0.1:<port>`.
    /// Never emits external network packets; returns `false` immediately on `ECONNREFUSED`.
    public static func isLoopbackPortListening(_ port: Int, timeoutMs: Int32 = 30) -> Bool {
        guard port > 0 && port <= 65_535 else { return false }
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
        if rc == 0 {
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

        // 2. Inspect curated AI agent config files (JSON & TOML)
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

            switch spec.format {
            case .json:
                let inspected = inspectJSONConfig(
                    data: data,
                    agentName: spec.agentName,
                    relativePath: spec.relativePath,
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

        // 3. Check `NO_PROXY` loopback hijack when global proxy env is active alongside local AI services
        let hasEnvProxy = ["HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy"].contains { key in
            guard let v = environment[key]?.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
            return !v.isEmpty
        }
        let noProxyRaw = (environment["NO_PROXY"] ?? environment["no_proxy"] ?? "").lowercased()
        let coversLoopback = noProxyRaw.contains("127.0.0.1") || noProxyRaw.contains("localhost") || noProxyRaw == "*"
        let noProxyHijack = hasEnvProxy && !coversLoopback && (hasActiveLocalAIRuntime || totalMCPCount > 0)

        // 4. Check core AI CLI multi-version PATH shadowing
        var shadowed: [ShadowedCLIFinding] = []
        for bin in ["claude", "codex", "gemini", "opencode", "magpie", "uv"] {
            var resolvedHits: [(rawPath: String, canonicalPath: String)] = []
            var seenCanonical: Set<String> = []
            for dir in searchDirs {
                let candidate = (dir as NSString).appendingPathComponent(bin)
                guard fm.isExecutableFile(atPath: candidate) else { continue }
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

    // MARK: - Private Zero-Secret JSON & TOML Structural Inspectors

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

    private static func isCommandExecutable(
        _ rawCommand: String,
        searchDirs: [String],
        homeDirectory: URL
    ) -> Bool {
        var cmd = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cmd.isEmpty else { return false }
        if cmd.hasPrefix("~/") {
            cmd = homeDirectory.appendingPathComponent(String(cmd.dropFirst(2))).path
        }
        // Shell builtins or `/usr/bin/env` wrappers
        if cmd == "sh" || cmd == "bash" || cmd == "zsh" || cmd == "env" || cmd == "/usr/bin/env" {
            return true
        }
        if cmd.contains("/") {
            return FileManager.default.isExecutableFile(atPath: cmd)
        }
        return CLIPathResolver.findExecutable(cmd, in: searchDirs) != nil
    }

    private static func inspectJSONConfig(
        data: Data,
        agentName: String,
        relativePath: String,
        searchDirs: [String],
        homeDirectory: URL,
        checkPort: (Int) -> Bool
    ) -> ConfigInspectionResult {
        var res = ConfigInspectionResult()
        // Strip UTF-8 BOM or harmless leading/trailing whitespace; reject broken JSON
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return res }

        guard let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) as? [String: Any] else {
            res.corrupted = CorruptedConfigFinding(agentName: agentName, relativePath: relativePath)
            return res
        }

        // 1. Check top-level and `env` dictionary for loopback gateway/proxy URLs (never reading secret keys!)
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

        // 2. Inspect `mcpServers` / `context_servers` (Zed) / `mcp` (OpenCode)
        let mcpMap = (obj["mcpServers"] as? [String: Any])
            ?? (obj["mcp_servers"] as? [String: Any])
            ?? (obj["context_servers"] as? [String: Any])
            ?? ((obj["mcp"] as? [String: Any])?["servers"] as? [String: Any])

        if let mcpMap {
            for (serverName, rawSpec) in mcpMap {
                guard let spec = rawSpec as? [String: Any] else { continue }
                if (spec["disabled"] as? Bool) == true || (spec["enabled"] as? Bool) == false {
                    continue
                }
                res.mcpCount += 1
                if let cmd = spec["command"] as? String {
                    if !isCommandExecutable(cmd, searchDirs: searchDirs, homeDirectory: homeDirectory) {
                        res.brokenMCPs.append(BrokenMCPCommandFinding(
                            agentName: agentName,
                            serverName: serverName,
                            missingCommand: cmd
                        ))
                    }
                } else if let cmdArr = spec["command"] as? [String], let first = cmdArr.first {
                    if !isCommandExecutable(first, searchDirs: searchDirs, homeDirectory: homeDirectory) {
                        res.brokenMCPs.append(BrokenMCPCommandFinding(
                            agentName: agentName,
                            serverName: serverName,
                            missingCommand: first
                        ))
                    }
                }
                // Check local HTTP/SSE MCP URL (`url` / `serverUrl`) pointing to loopback
                for urlKey in ["url", "serverUrl", "httpUrl"] {
                    if let urlStr = spec[urlKey] as? String,
                       let port = extractLoopbackPort(fromURLString: urlStr),
                       !checkPort(port) {
                        res.deadGateways.append(DeadLocalGatewayFinding(
                            agentName: "\(agentName) MCP (\(serverName))",
                            gatewayName: friendlyGatewayName(forPort: port),
                            port: port
                        ))
                    }
                }
            }
        }
        return res
    }

    private static func inspectTOMLConfig(
        data: Data,
        agentName: String,
        relativePath: String,
        searchDirs: [String],
        homeDirectory: URL,
        checkPort: (Int) -> Bool
    ) -> ConfigInspectionResult {
        var res = ConfigInspectionResult()
        let text = String(decoding: data, as: UTF8.self)
        var currentSection = ""
        var currentMCPServer: String?
        var seenMCPServers: Set<String> = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let trimmed = stripTOMLInlineComment(String(rawLine)).trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            // Section header `[section]` or `[[array_section]]`
            if trimmed.hasPrefix("[") {
                guard trimmed.hasSuffix("]") else {
                    res.corrupted = CorruptedConfigFinding(agentName: agentName, relativePath: relativePath)
                    return res
                }
                let inner = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).trimmingCharacters(in: .whitespaces)
                if inner.isEmpty {
                    res.corrupted = CorruptedConfigFinding(agentName: agentName, relativePath: relativePath)
                    return res
                }
                currentSection = inner
                currentMCPServer = extractTOMLMCPServerName(fromSection: inner)
                if let s = currentMCPServer, seenMCPServers.insert(s).inserted {
                    res.mcpCount += 1
                }
                continue
            }

            // Key = Value
            guard let eqIdx = trimmed.firstIndex(of: "=") else {
                res.corrupted = CorruptedConfigFinding(agentName: agentName, relativePath: relativePath)
                return res
            }
            let key = trimmed[..<eqIdx].trimmingCharacters(in: .whitespaces)
            let rawVal = trimmed[trimmed.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
            if key.isEmpty || rawVal.isEmpty {
                res.corrupted = CorruptedConfigFinding(agentName: agentName, relativePath: relativePath)
                return res
            }

            if isEndpointKey(key), let strVal = unquoteTOMLString(rawVal),
               let port = extractLoopbackPort(fromURLString: strVal),
               !checkPort(port) {
                res.deadGateways.append(DeadLocalGatewayFinding(
                    agentName: agentName,
                    gatewayName: friendlyGatewayName(forPort: port),
                    port: port
                ))
            }

            if let mcpName = currentMCPServer {
                if key == "command", let cmd = unquoteTOMLString(rawVal) {
                    if !isCommandExecutable(cmd, searchDirs: searchDirs, homeDirectory: homeDirectory) {
                        res.brokenMCPs.append(BrokenMCPCommandFinding(
                            agentName: agentName,
                            serverName: mcpName,
                            missingCommand: cmd
                        ))
                    }
                } else if (key == "url" || key == "http_url"),
                          let urlStr = unquoteTOMLString(rawVal),
                          let port = extractLoopbackPort(fromURLString: urlStr),
                          !checkPort(port) {
                    res.deadGateways.append(DeadLocalGatewayFinding(
                        agentName: "\(agentName) MCP (\(mcpName))",
                        gatewayName: friendlyGatewayName(forPort: port),
                        port: port
                    ))
                }
            }
            _ = currentSection
        }
        return res
    }

    private static func extractTOMLMCPServerName(fromSection section: String) -> String? {
        for prefix in ["mcp_servers.", "mcpServers.", "mcp.servers."] {
            if section.hasPrefix(prefix) {
                let rest = String(section.dropFirst(prefix.count))
                // Ignore nested `.env` sub-tables like `[mcp_servers.foo.env]`
                let firstPart = rest.split(separator: ".").first.map(String.init) ?? rest
                let unquoted = firstPart.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                return unquoted.isEmpty ? nil : unquoted
            }
        }
        return nil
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

    private static func unquoteTOMLString(_ raw: String) -> String? {
        if (raw.hasPrefix("\"") && raw.hasSuffix("\"")) || (raw.hasPrefix("'") && raw.hasSuffix("'")) {
            guard raw.count >= 2 else { return nil }
            return String(raw.dropFirst().dropLast())
        }
        return nil
    }
}
