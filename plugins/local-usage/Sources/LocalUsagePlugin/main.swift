import AIBroDomain
import Foundation
import UsageEngine

private let kPluginID = "com.aibro.plugin.local-usage"
private let kPluginVersion = "1.0.0"

private struct IncomingEnvelope: Decodable {
    let id: String?
    let method: String
}

private struct HandshakeParams: Decodable {
    let dataDirectory: String?
}

private struct HandshakeRequest: Decodable {
    let params: HandshakeParams?
}

private struct QueryRequest: Decodable {
    let params: UsageReadQuery
}

private struct CollectParams: Decodable {
    let scheduled: Bool?
}

private struct CollectRequest: Decodable {
    let params: CollectParams?
}

private struct SetEnabledParams: Decodable {
    let enabled: Bool
    let source: UsageSource
}

private struct SetEnabledRequest: Decodable {
    let params: SetEnabledParams
}

private struct AddRootParams: Decodable {
    let path: String
    let source: UsageSource
}

private struct AddRootRequest: Decodable {
    let params: AddRootParams
}

private struct RemoveRootParams: Decodable {
    let id: UUID
}

private struct RemoveRootRequest: Decodable {
    let params: RemoveRootParams
}

private struct SpeedSummariesParams: Decodable {
    let source: UsageSource?
    let since: Date
}

private struct SpeedSummariesRequest: Decodable {
    let params: SpeedSummariesParams
}

private struct LatestSpeedParams: Decodable {
    let source: UsageSource?
}

private struct LatestSpeedRequest: Decodable {
    let params: LatestSpeedParams?
}

private struct HandshakeResult: Encodable {
    let protocolVersion = 1
    let pluginID = kPluginID
    let pluginVersion = kPluginVersion
    let capabilities = ["local.usage"]
}

private struct RPCResponse<T: Encodable>: Encodable {
    let jsonrpc = "2.0"
    let id: String
    let result: T
}

private struct RPCErrorBody: Encodable {
    let code: Int
    let message: String
}

private struct RPCErrorResponse: Encodable {
    let jsonrpc = "2.0"
    let id: String
    let error: RPCErrorBody
}

private func makeDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return decoder
}

private func writeLine<T: Encodable>(_ payload: T) {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    guard var data = try? encoder.encode(payload) else { return }
    data.append(0x0A)
    FileHandle.standardOutput.write(data)
}

@main
struct LocalUsagePluginMain {
    static func main() async {
        var monitor: UsageMonitor?

        func ensureMonitor(dataDirectory: String?) async throws -> UsageMonitor {
            if let existing = monitor { return existing }
            let rawDir = dataDirectory
                ?? ProcessInfo.processInfo.environment["AIBRO_PLUGIN_DATA_DIR"]
                ?? FileManager.default.temporaryDirectory.appendingPathComponent("aibro-local-usage", isDirectory: true).path
            let dirURL = URL(fileURLWithPath: rawDir, isDirectory: true).resolvingSymlinksInPath()
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let dbURL = dirURL.appendingPathComponent("usage.sqlite3")
            let created = try UsageMonitor(
                storageURL: dbURL,
                toolHome: FileManager.default.homeDirectoryForCurrentUser
            )
            await created.useDemandDrivenQueries()
            monitor = created
            return created
        }

        let decoder = makeDecoder()
        while let line = readLine(strippingNewline: true) {
            guard !line.isEmpty,
                  let data = line.data(using: .utf8),
                  let envelope = try? decoder.decode(IncomingEnvelope.self, from: data) else {
                continue
            }
            if envelope.method == "plugin.shutdown" {
                await monitor?.stopDiscovery()
                exit(0)
            }
            if envelope.method == "plugin.cancel" {
                continue
            }
            guard let id = envelope.id else { continue }

            do {
                switch envelope.method {
                case "plugin.handshake":
                    let parsed = try? decoder.decode(HandshakeRequest.self, from: data)
                    _ = try await ensureMonitor(dataDirectory: parsed?.params?.dataDirectory)
                    writeLine(RPCResponse(id: id, result: HandshakeResult()))
                case "plugin.health":
                    writeLine(RPCResponse(id: id, result: ["ok": true]))
                case "usage.snapshot":
                    let owner = try await ensureMonitor(dataDirectory: nil)
                    let snap = try await owner.snapshot()
                    writeLine(RPCResponse(id: id, result: snap))
                case "usage.collect":
                    let owner = try await ensureMonitor(dataDirectory: nil)
                    let parsed = try? decoder.decode(CollectRequest.self, from: data)
                    let snap = try await owner.collect(scheduled: parsed?.params?.scheduled ?? false)
                    writeLine(RPCResponse(id: id, result: snap))
                case "usage.query":
                    let owner = try await ensureMonitor(dataDirectory: nil)
                    let parsed = try decoder.decode(QueryRequest.self, from: data)
                    let snap = try await owner.query(parsed.params)
                    writeLine(RPCResponse(id: id, result: snap))
                case "usage.setEnabled":
                    let owner = try await ensureMonitor(dataDirectory: nil)
                    let parsed = try decoder.decode(SetEnabledRequest.self, from: data)
                    let snap = try await owner.setEnabled(parsed.params.enabled, source: parsed.params.source)
                    writeLine(RPCResponse(id: id, result: snap))
                case "usage.addRoot":
                    let owner = try await ensureMonitor(dataDirectory: nil)
                    let parsed = try decoder.decode(AddRootRequest.self, from: data)
                    let snap = try await owner.addRoot(URL(fileURLWithPath: parsed.params.path, isDirectory: true), source: parsed.params.source)
                    writeLine(RPCResponse(id: id, result: snap))
                case "usage.removeRoot":
                    let owner = try await ensureMonitor(dataDirectory: nil)
                    let parsed = try decoder.decode(RemoveRootRequest.self, from: data)
                    let snap = try await owner.removeRoot(parsed.params.id)
                    writeLine(RPCResponse(id: id, result: snap))
                case "usage.reindex":
                    let owner = try await ensureMonitor(dataDirectory: nil)
                    let snap = try await owner.reindex()
                    writeLine(RPCResponse(id: id, result: snap))
                case "usage.speedSummaries":
                    let owner = try await ensureMonitor(dataDirectory: nil)
                    let parsed = try decoder.decode(SpeedSummariesRequest.self, from: data)
                    let rows = try await owner.speedSummaries(source: parsed.params.source, since: parsed.params.since)
                    writeLine(RPCResponse(id: id, result: rows))
                case "usage.latestSpeedSample":
                    let owner = try await ensureMonitor(dataDirectory: nil)
                    let parsed = try? decoder.decode(LatestSpeedRequest.self, from: data)
                    let row = try await owner.latestSpeedSample(source: parsed?.params?.source)
                    writeLine(RPCResponse(id: id, result: row))
                default:
                    writeLine(RPCErrorResponse(id: id, error: RPCErrorBody(code: -32601, message: "unsupported method: \(envelope.method)")))
                }
            } catch {
                writeLine(RPCErrorResponse(id: id, error: RPCErrorBody(code: -32000, message: error.localizedDescription)))
            }
        }
        await monitor?.stopDiscovery()
    }
}
