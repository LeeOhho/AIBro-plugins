import AIBroDomain
import Foundation

extension UsageDeclarativePresenter {
    /// Coverage is a property of the collector. It does not identify a missing hour or a missing token.
    static func coverageCaption(_ summary: UsageDashboardSummary, locale: String) -> String {
        let en = locale.hasPrefix("en")
        let affected = summary.incompleteSources
        guard !affected.isEmpty else {
            return en ? "Local usage only · No message content" : "仅统计本机用量，不读取会话正文"
        }
        let names = affected.prefix(2).map { $0.source.title }.joined(separator: en ? ", " : "、")
        let other = affected.count - 2
        if en { return "Partial records · " + names + (other > 0 ? " +\(other)" : "") }
        return names + (other > 0 ? " 等 \(affected.count) 个来源" : "") + "的部分记录未核实"
    }

    public static func sourcePage(_ summary: UsageDashboardSummary, locale: String,
                                  expanded: Bool, confirming: Bool) -> [String: Any] {
        typealias Wire = [String: Any]
        let en = locale.hasPrefix("en")
        func text(_ zh: String, _ english: String) -> String { en ? english : zh }
        func action(_ id: String, _ label: String, _ style: String = "quiet") -> Wire {
            ["id": id, "title": label, "style": style]
        }
        func section(_ key: String, _ title: String, _ rows: [Wire]) -> Wire {
            ["type": "instrument", "id": key, "panel": ["layout": "rows", "title": title, "items": rows] as Wire]
        }
        let title = text("采集来源", "Usage Sources")
        let back = action("view.timeline", text("返回用量", "Back to Usage"), "secondary")
        if confirming {
            return ["title": title, "headerActions": [back], "blocks": [
                ["type": "callout", "id": "scope", "title": text("重新核对已启用的来源？", "Reindex enabled sources?"),
                 "message": text("重新扫描本机可读取的用量记录，可能需要几分钟。无法重新读取的历史汇总会保留。",
                                 "Rescan readable local usage records. This can take a few minutes. Historical totals from unavailable records are kept.")] as Wire,
                ["type": "actions", "id": "confirm", "items": [action("sources.cancel", text("取消", "Cancel"), "secondary"),
                    action("sources.reindex", text("重新索引", "Reindex"), "primary")]] as Wire
            ] as [Wire]]
        }
        let toolsBySource = Dictionary(uniqueKeysWithValues: summary.tools.map { ($0.source, $0) })
        func telemetryText(for row: UsageToolGroupRow) -> String {
            let tokStr = formatCompactTokens(row.tokens.total)
            let reqStr = en
                ? (row.requests == 1 ? "1 req" : "\(formatInteger(row.requests)) reqs")
                : "\(formatInteger(row.requests)) 请求"
            var parts = [tokStr, reqStr]
            if !row.models.isEmpty {
                let modelStr = en
                    ? (row.models.count == 1 ? "1 model" : "\(row.models.count) models")
                    : "\(row.models.count) 模型"
                parts.append(modelStr)
            }
            return parts.joined(separator: " · ")
        }
        var attention = [Wire]()
        var activeEntries: [(tokens: Int64, pending: Bool, row: Wire)] = []
        var more = [Wire]()
        for state in summary.sources {
            let source = state.source
            let name = source.title
            let verb = state.enabled ? "off" : "on"
            let toggle = action("sources.\(verb).\(source.rawValue)", text("采集 \(name) 的用量", "Collect usage for \(name)"))
            let recordedRow = toolsBySource[source].flatMap { $0.tokens.total > 0 ? $0 : nil }
            var row: Wire = ["id": source.rawValue, "title": name, "systemImage": toolSymbol(for: source),
                             "toggle": toggle, "isOn": state.enabled]
            if !state.enabled {
                row["subtitle"] = text("已关闭采集，历史按原规则保留", "Off · Existing history is retained")
                more.append(row)
            } else if state.incomplete == true || state.historyNotice != nil {
                let detail: String
                if state.message.contains("zstd") {
                    detail = text("压缩记录未读取。安装 zstd 后请重新索引。", "Compressed logs skipped. Install zstd, then reindex.")
                } else if state.message.contains("权限") || state.message.contains("访问受限") {
                    detail = text("无法访问部分记录，请检查目录权限。", "Check read access to the log folder.")
                } else if state.message.contains("时间异常") {
                    detail = text("时间异常的记录未计入，请检查系统时间。", "Check the clock. Invalid timestamps were skipped.")
                } else if state.message.contains("未能保存") {
                    detail = text("本机写入失败，请重试。", "Could not save usage locally. Try again.")
                } else if state.historyNotice != nil {
                    detail = text("历史核对未完成，已保留原汇总。可重新索引。", "History check incomplete. Totals kept. Try reindexing.")
                } else {
                    detail = text("部分记录未能核实，已保留可读用量。可重新索引。", "Some records could not be verified. Try reindexing.")
                }
                if let recordedRow {
                    let prefix = "\(formatCompactTokens(recordedRow.tokens.total)) · " + (en
                        ? (recordedRow.requests == 1 ? "1 req" : "\(formatInteger(recordedRow.requests)) reqs")
                        : "\(formatInteger(recordedRow.requests)) 请求")
                    row["subtitle"] = "\(prefix) · \(detail)"
                } else {
                    row["subtitle"] = detail
                }
                attention.append(row)
            } else if state.pending == true || state.rebuildingHistory == true {
                row["subtitle"] = text("正在补齐历史记录", "Reading earlier records")
                activeEntries.append((recordedRow?.tokens.total ?? 0, true, row))
            } else if let recordedRow {
                row["subtitle"] = telemetryText(for: recordedRow)
                activeEntries.append((recordedRow.tokens.total, false, row))
            } else {
                row["subtitle"] = state.lastCheckedAt == nil ? text("等待首次采集", "Waiting for first scan")
                    : text("所选时段内暂无记录", "No records in the selected period")
                more.append(row)
            }
        }
        let active = activeEntries.sorted { lhs, rhs in
            if lhs.tokens != rhs.tokens { return lhs.tokens > rhs.tokens }
            return lhs.pending && !rhs.pending
        }.map(\.row)
        var blocks = [Wire]()
        if !attention.isEmpty { blocks.append(section("issues", text("需要检查", "Needs attention"), attention)) }
        if !active.isEmpty { blocks.append(section("active", text("正在采集", "Active sources"), active)) }
        if !more.isEmpty {
            let visible = expanded || blocks.isEmpty
            if visible { blocks.append(section("others", text("其他来源", "Other sources"), more)) }
            if !attention.isEmpty || !active.isEmpty {
                let label = expanded ? text("收起其他来源", "Show fewer sources")
                    : text("其他 \(more.count) 个来源", "Show \(more.count) other sources")
                var toggle = action("sources.more", label)
                toggle["systemImage"] = expanded ? "chevron.up" : "chevron.down"
                blocks.append(["type": "actions", "id": "disclosure", "items": [toggle]])
            }
        }
        var actions = [back]
        if summary.sources.contains(where: \.enabled) && !summary.sources.contains(where: { $0.rebuildingHistory == true }) {
            actions.append(action("sources.confirm", text("重新索引…", "Reindex…")))
        }
        return ["title": title, "headerActions": actions, "blocks": blocks,
                "subtitle": text("开关控制后续采集。仅读取本机用量记录，关闭后保留已有统计。",
                                 "Switches control future collection. Turning one off keeps past usage.")]
    }
}
