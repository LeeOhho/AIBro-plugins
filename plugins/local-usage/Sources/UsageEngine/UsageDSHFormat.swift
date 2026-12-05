import AIBroDomain
import Foundation

enum UsageDSHFormat {
    static func version(_ file: URL) -> Int? {
        switch file.lastPathComponent {
        case "session.jsonl", "session.jsonl.zstd": return 0
        case "session.v4.jsonl", "session.v4.jsonl.zstd": return 4
        default: return nil
        }
    }

    static func replayHeader(_ header: [String: Any], file: URL, decoded: Data?) throws -> [String: Any] {
        guard version(file) == 4 else { return header }
        guard header["type"] as? String == "session", header["version"] as? Int == 4,
              UsageValue.string(header["id"]) != nil, let seeded = header["isSeeded"] as? Bool else {
            throw UsageReadError.incompatible
        }
        guard seeded else { return header }
        guard UsageValue.string(header["parentSession"]) != nil else { throw UsageReadError.incompatible }
        let data: Data
        if let decoded { data = decoded }
        else {
            let handle = try UsageDatabase.inputHandle(file)
            defer { try? handle.close() }
            data = try handle.read(upToCount: 32 * 1_024 * 1_024 + 1) ?? Data()
            guard data.count <= 32 * 1_024 * 1_024 else { throw UsageReadError.budget }
        }
        // V4 moved the inherited prefix length out of the header. An ancestor's
        // tagged marker can be copied too, so only the last tagged cut is current.
        var cut: Int?
        for range in UsageJSONLines.ranges(data) {
            try Task.checkCancellation()
            let line = data.subdata(in: range)
            if line.isEmpty { continue }
            var projection = UsageJSONProjection()
            projection.append(line)
            guard let object = try JSONSerialization.jsonObject(with: projection.finish()) as? [String: Any],
                  object["type"] as? String == "session/end-seed",
                  UsageValue.at(object, "data.inherited") as? Bool == true,
                  let sequence = object["seq"] as? Int, sequence >= 0 else { continue }
            cut = sequence
        }
        guard let cut else { throw UsageReadError.incompatible }
        var metadata = header
        metadata["seedLength"] = cut
        return metadata
    }
}

extension UsageDSHFormat {
    /// V4 内嵌流的首个真实 token 时刻（毫秒）。与 deepseek-harness
    /// `assistantStreamFirstTokenTime` 等价：块开始/结束标记与空的 text/reasoning
    /// 片段都不算 token；带名称的工具调用 run 的首成员时刻即为首个 token。
    /// 规则只能在同一记录内回答；缺字段或全部为空时返回 nil，不猜测。
    static func streamFirstTokenMilliseconds(_ stream: [[String: Any]]) -> Int64? {
        for record in stream {
            guard let kind = record["type"] as? String else { continue }
            switch kind {
            case "text-chunks", "reasoning-chunks":
                guard let time0 = millis(record["time0"]) else { continue }
                let deltas = millisList(record["dt"])
                let texts = (record["texts"] as? [String]) ?? []
                var elapsed: Int64 = 0
                for (index, text) in texts.enumerated() {
                    if !text.isEmpty { return time0 + elapsed }
                    if index < deltas.count { elapsed += deltas[index] }
                }
            case "tool-call-chunks":
                if let name = record["name"] as? String, !name.isEmpty, let time0 = millis(record["time0"]) {
                    return time0
                }
                guard let time0 = millis(record["time0"]) else { continue }
                let deltas = millisList(record["dt"])
                let texts = (record["args"] as? [String]) ?? []
                var elapsed: Int64 = 0
                for (index, text) in texts.enumerated() {
                    if !text.isEmpty { return time0 + elapsed }
                    if index < deltas.count { elapsed += deltas[index] }
                }
            case "chunk":
                guard let chunk = record["chunk"] as? [String: Any],
                      let text = chunk["text"] as? String, !text.isEmpty,
                      let time = millis(record["time"]) else { continue }
                return time
            default: continue
            }
        }
        return nil
    }

    private static func millis(_ value: Any?) -> Int64? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue > 0, number.doubleValue <= 4_102_444_800_000 else { return nil }
        return number.int64Value
    }
    private static func millisList(_ value: Any?) -> [Int64] {
        (value as? [Any])?.compactMap { millis($0) } ?? []
    }
}

extension UsageMonitor {
    func selectDSHGenerations(_ headers: [URL: [String: Any]]) throws {
        let groups = Dictionary(grouping: headers.keys) { UsageValue.string(headers[$0]?["id"]) ?? "" }
        var selection: [URL: Bool] = [:]
        for copies in groups.values {
            let version = copies.compactMap(UsageDSHFormat.version).max() ?? 0
            for file in copies { selection[file] = UsageDSHFormat.version(file) == version }
        }
        let changed = selection.filter { dshFileSelections[$0.key] != $0.value }
        if !changed.isEmpty {
            // Reuse persisted file membership so an already-counted legacy log
            // is removed from aggregates when its migrated generation appears.
            try database.execute("BEGIN IMMEDIATE")
            do {
                for (file, included) in changed {
                    try database.execute("""
                        INSERT INTO usage_file_selection VALUES(?,?)
                        ON CONFLICT(cursor) DO UPDATE SET included=excluded.included
                        WHERE included<>excluded.included
                        """, [usageCursorID(file, source: .dsh), included ? "1" : "0"])
                }
                try database.flushAggregates()
                try database.execute("COMMIT")
            } catch { try? database.execute("ROLLBACK"); throw error }
        }
        dshFileSelections = selection
        dshIgnored = Set(selection.filter { !$0.value }.keys)
    }
}
