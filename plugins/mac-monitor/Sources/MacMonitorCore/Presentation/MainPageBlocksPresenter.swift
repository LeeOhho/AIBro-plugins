import Foundation

extension MacMonitorPresenter {
    // MARK: Optimization Live Compact Status Row (Left Icon + Right Active Operation — Zero Progress Bar Line)

    public static func optimizationCalloutBlock(
        state: OptimizationUIState,
        now: Date,
        compact: Bool,
        locale: MonitorLocale
    ) -> [String: Any]? {
        guard state.shouldShowBanner(now: now, compact: compact) else { return nil }
        let blockID = compact ? "pop-opt-status" : "opt-status"

        func cooldownNoticeBlock(_ notice: OptimizationCooldownNotice) -> [String: Any] {
            [
                "type": "callout",
                "id": blockID,
                "title": locale.text("刚刚已完成优化", "Recently Optimized"),
                "message": locale.text(
                    "请 \(notice.remainingSeconds) 秒后再试，避免重复扫盘。",
                    "Retry in \(notice.remainingSeconds)s to avoid redundant scans."
                ),
                "tone": "neutral",
            ]
        }

        switch state.phase {
        case .idle:
            if let notice = state.activeCooldownNotice(now: now) {
                return cooldownNoticeBlock(notice)
            }
            return nil

        case let .running(stepIndex, totalSteps, currentStep, _, reclaimedBytesSoFar, removedItemsSoFar, _):
            let opTitle = currentStep.localizedTitle(locale)
            let rightValue: String = if reclaimedBytesSoFar >= 1_024 {
                locale.text("已释放 \(formatBytes(reclaimedBytesSoFar))", "Freed \(formatBytes(reclaimedBytesSoFar))")
            } else {
                "\(stepIndex)/\(totalSteps)"
            }
            var row: [String: Any] = [
                "id": "\(blockID)-row",
                "symbol": "arrow.triangle.2.circlepath",
                "state": "running",
                "title": opTitle,
                "value": rightValue,
                "badge": locale.text("优化中", "Running"),
                "badgeTone": "accent",
            ]
            if !compact {
                let countPart = removedItemsSoFar > 0
                    ? locale.text(" · 已清理 \(removedItemsSoFar) 项", " · \(removedItemsSoFar) items")
                    : ""
                row["subtitle"] = locale.text(
                    "步骤 \(stepIndex)/\(totalSteps)\(countPart)",
                    "Step \(stepIndex)/\(totalSteps)\(countPart)"
                )
            }
            return [
                "type": "list",
                "id": blockID,
                "layout": "compact",
                "rows": [row],
            ]

        case let .finished(summary, dismissed):
            let ttl: TimeInterval = compact ? 10.0 : 25.0
            let age = now.timeIntervalSince(summary.completedAt)
            let finishedVisible = !dismissed && age >= -1.0 && age <= ttl
            guard finishedVisible else {
                if let notice = state.activeCooldownNotice(now: now) {
                    return cooldownNoticeBlock(notice)
                }
                return nil
            }

            let allOK = summary.totalSteps > 0 && summary.succeededSteps == summary.totalSteps
            let hasFreed = summary.reclaimedBytes >= 1_024
            let hasRemoved = summary.removedItems > 0

            let title: String = if !allOK {
                locale.text("清理完成 \(summary.succeededSteps)/\(summary.totalSteps) 项", "\(summary.succeededSteps)/\(summary.totalSteps) steps completed")
            } else if hasFreed {
                locale.text(
                    "优化完成 · 已释放 \(formatBytes(summary.reclaimedBytes))",
                    "Optimized · Freed \(formatBytes(summary.reclaimedBytes))"
                )
            } else if hasRemoved {
                locale.text(
                    "优化完成 · 清理 \(summary.removedItems) 项",
                    "Optimized · Cleaned \(summary.removedItems) items"
                )
            } else if summary.skippedRunningApps > 0 {
                locale.text("暂无可安全清理项", "Nothing Safe to Free")
            } else {
                locale.text("当前环境已很干净", "Already Clean")
            }

            let elapsed = String(format: "%.1fs", summary.durationSeconds)
            let categoryParts: [String] = summary.breakdowns
                .filter { $0.reclaimedBytes >= 1_024 }
                .sorted { $0.reclaimedBytes > $1.reclaimedBytes }
                .prefix(compact ? 2 : 3)
                .map { "\($0.kind.localizedShortCategory(locale)) \(formatBytes($0.reclaimedBytes))" }

            var subParts: [String] = []
            if !categoryParts.isEmpty {
                subParts.append(contentsOf: categoryParts)
                if summary.skippedRunningApps > 0 {
                    subParts.append(locale.text(
                        "跳过 \(summary.skippedRunningApps) 个运行中应用",
                        "\(summary.skippedRunningApps) running skipped"
                    ))
                }
            } else if hasRemoved {
                subParts.append(locale.text(
                    "清理 \(summary.removedItems) 项过期缓存与日志",
                    "Cleaned \(summary.removedItems) stale cache & log items"
                ))
                if summary.skippedRunningApps > 0 {
                    subParts.append(locale.text(
                        "跳过 \(summary.skippedRunningApps) 个运行中应用",
                        "\(summary.skippedRunningApps) running skipped"
                    ))
                }
            } else if summary.skippedRunningApps > 0 {
                if compact {
                    subParts.append(locale.text(
                        "已跳过 \(summary.skippedRunningApps) 个运行中应用，退出后再试",
                        "Skipped \(summary.skippedRunningApps) running apps"
                    ))
                } else {
                    let topNames = summary.skippedRunningAppNames.prefix(3).joined(separator: locale.text("、", ", "))
                    let more = summary.skippedRunningApps > 3 ? locale.text(" 等", "…") : ""
                    let namePart = topNames.isEmpty ? "" : locale.text("（\(topNames)\(more)）", " (\(topNames)\(more))")
                    subParts.append(locale.text(
                        "已保护 \(summary.skippedRunningApps) 个运行中应用\(namePart)，退出后再优化可释放更多",
                        "Protected \(summary.skippedRunningApps) running apps\(namePart) — quit them to free more"
                    ))
                }
            } else if !allOK {
                subParts.append(locale.text("有项目未完成，请查看清理结果", "Check the cleanup results for unfinished steps"))
            } else if summary.didCompactLaunchServices {
                subParts.append(locale.text(
                    "无过期缓存或残片 · 已整理关联库",
                    "No stale caches · Compacted LaunchServices"
                ))
            } else {
                subParts.append(locale.text(
                    "无过期缓存、AI 残片或陈旧日志",
                    "No stale caches, AI partials, or old logs"
                ))
            }
            subParts.append(elapsed)
            if !compact && hasFreed && summary.totalRuns > 1 && summary.lifetimeReclaimedBytes >= 1_048_576 {
                subParts.append(locale.text(
                    "累计 \(formatBytes(summary.lifetimeReclaimedBytes))",
                    "Total \(formatBytes(summary.lifetimeReclaimedBytes))"
                ))
            }

            var row: [String: Any] = [
                "id": "\(blockID)-row",
                "symbol": allOK ? "checkmark.circle" : "exclamationmark.triangle",
                "title": title,
                "subtitle": subParts.joined(separator: " · "),
                "badge": allOK ? locale.text("完成", "Done") : locale.text("未完成", "Incomplete"),
                "badgeTone": allOK ? "success" : "warning",
            ]
            if allOK {
                row["state"] = "done"
            }
            if !compact {
                row["action"] = [
                    "id": "optimize-dismiss",
                    "title": locale.text("完成", "Done"),
                    "style": "quiet",
                ]
            }
            return [
                "type": "list",
                "id": blockID,
                "layout": "compact",
                "rows": [row],
            ]
        }
    }

    // MARK: Tier-2 AI Storage Governance Section (User-Decided Cleanup with Trash Default + Finder Reveal)

    public static func aiStorageGovernanceBlocks(
        state: AIStorageGovernanceUIState,
        expanded: Bool,
        supportsFormAction: Bool,
        supportsWashRows: Bool = false,
        locale: MonitorLocale,
        now: Date
    ) -> [[String: Any]] {
        var blocks: [[String: Any]] = []

        if let notice = state.activeNotice(now: now) {
            blocks.append([
                "type": "callout",
                "id": "page-ai-storage-notice",
                "title": locale.text(notice.titleZh, notice.titleEn),
                "message": locale.text(notice.messageZh, notice.messageEn),
                "tone": notice.tone,
                "action": [
                    "id": "ai-storage-dismiss",
                    "title": locale.text("知道了", "Dismiss"),
                    "style": "quiet",
                ],
            ])
        }

        if state.items.isEmpty {
            if state.ignoredCount > 0 {
                blocks.append([
                    "type": "list",
                    "id": "page-ai-storage",
                    "title": locale.text("AI 空间治理", "AI Storage Governance"),
                    "layout": "compact",
                    "rows": [[
                        "id": "ai-storage-ignored-footer",
                        "symbol": "eye.slash",
                        "title": locale.text("已隐藏 \(state.ignoredCount) 项白名单条目", "\(state.ignoredCount) whitelisted items hidden"),
                        "visual": ["form": "readout"],
                        "action": [
                            "id": "ai-storage-reset-ignored",
                            "title": locale.text("恢复显示", "Restore"),
                            "style": "quiet",
                        ],
                    ]],
                ])
            }
            return blocks
        }

        let allCleanable = state.items.filter { $0.actionMode != .revealOnly }
        let allAdvisory = state.items.filter { $0.actionMode == .revealOnly }
        let useTreeGrouping = !allCleanable.isEmpty && !allAdvisory.isEmpty

        let visibleItems: [AIStorageGovernanceItem]
        if expanded {
            visibleItems = Array(state.items.prefix(20))
        } else if useTreeGrouping && state.items.count > 5 {
            var top = Array(state.items.prefix(5))
            // Guarantee both groups remain visible even when collapsed if top-5 happens to be single-category.
            if !top.contains(where: { $0.actionMode != .revealOnly }), let firstClean = allCleanable.first {
                top[top.count - 1] = firstClean
            } else if !top.contains(where: { $0.actionMode == .revealOnly }), let firstAdv = allAdvisory.first {
                top[top.count - 1] = firstAdv
            }
            visibleItems = top
        } else {
            visibleItems = Array(state.items.prefix(5))
        }
        let totalReferenceBytes = max(UInt64(1), state.totalBytes)

        func makeStorageRow(_ item: AIStorageGovernanceItem, indentLevel: Int) -> [String: Any] {
            let isCleaning = state.isCleaningItemID == item.id
            let share = min(1.0, max(0.04, Double(item.bytes) / Double(totalReferenceBytes)))
            var row: [String: Any] = [
                "id": "ai-storage-\(item.id)",
                "symbol": isCleaning ? "arrow.triangle.2.circlepath" : item.symbol,
                "title": item.localizedTitle(locale),
                "subtitle": item.localizedDetail(locale),
                "value": formatBytes(item.bytes),
                "progress": TelemetryAlgorithms.quantizeNumberForJSON(share, decimals: 3),
                "visual": ["form": supportsWashRows ? "wash" : "track"],
            ]
            if indentLevel > 0 {
                row["indentLevel"] = indentLevel
            }
            if isCleaning {
                row["state"] = "running"
                row["badge"] = locale.text("处理中", "Cleaning")
                row["badgeTone"] = "accent"
            } else if item.isDuplicateModel {
                row["badge"] = locale.text("跨库重复", "Duplicate")
                row["badgeTone"] = "warning"
            } else if item.bytes >= 1_073_741_824 {
                row["badge"] = locale.text("超大", "Large")
                row["badgeTone"] = "warning"
            }

            if !isCleaning {
                switch item.actionMode {
                case .revealOnly:
                    row["action"] = [
                        "id": "ai-storage-reveal::\(item.id)",
                        "title": locale.text("访达", "Reveal"),
                        "style": "quiet",
                    ]

                case .cleanableWithAgeFilter, .cleanableWhole:
                    var action: [String: Any] = [
                        "id": "ai-storage-clean::\(item.id)",
                        "title": locale.text("清理", "Clean"),
                        "style": "secondary",
                    ]
                    if supportsFormAction {
                        action["form"] = aiStorageCleanupFormSpec(for: item, locale: locale)
                    }
                    row["action"] = action
                }
            }
            return row
        }

        let cleanableItems = visibleItems.filter { $0.actionMode != .revealOnly }
        let advisoryItems = visibleItems.filter { $0.actionMode == .revealOnly }

        var rows: [[String: Any]] = []
        if useTreeGrouping {
            let allCleanableBytes = allCleanable.reduce(UInt64(0)) { $0 + $1.bytes }
            let cleanCountLabel = cleanableItems.count < allCleanable.count
                ? locale.text("显示 \(cleanableItems.count)/\(allCleanable.count) 项", "\(cleanableItems.count)/\(allCleanable.count) shown")
                : locale.text("\(allCleanable.count) 项", "\(allCleanable.count) items")
            rows.append([
                "id": "ai-storage-group-cleanable",
                "symbol": "trash",
                "title": locale.text("可安全清理（默认废纸篓）", "Safe to Clean (Trash Default)"),
                "secondaryValue": cleanCountLabel,
                "value": formatBytes(allCleanableBytes),
                "indentLevel": 0,
                "visual": ["form": "readout"],
            ])
            rows.append(contentsOf: cleanableItems.map { makeStorageRow($0, indentLevel: 1) })

            let allAdvisoryBytes = allAdvisory.reduce(UInt64(0)) { $0 + $1.bytes }
            let advisoryCountLabel = advisoryItems.count < allAdvisory.count
                ? locale.text("显示 \(advisoryItems.count)/\(allAdvisory.count) 项", "\(advisoryItems.count)/\(allAdvisory.count) shown")
                : locale.text("\(allAdvisory.count) 项", "\(allAdvisory.count) items")
            rows.append([
                "id": "ai-storage-group-advisory",
                "symbol": "exclamationmark.triangle",
                "title": locale.text("只读大库预警", "Read-Only Advisories"),
                "secondaryValue": advisoryCountLabel,
                "value": formatBytes(allAdvisoryBytes),
                "indentLevel": 0,
                "visual": ["form": "readout"],
            ])
            rows.append(contentsOf: advisoryItems.map { makeStorageRow($0, indentLevel: 1) })
        } else {
            rows = visibleItems.map { makeStorageRow($0, indentLevel: 0) }
        }

        if expanded {
            var rescanRow: [String: Any] = [
                "id": "ai-storage-rescan-row",
                "symbol": state.isScanning ? "arrow.triangle.2.circlepath" : "arrow.clockwise",
                "title": locale.text("重新扫描 AI 空间与冷置依赖", "Rescan AI Storage & Cold Artifacts"),
                "indentLevel": 0,
                "visual": ["form": "readout"],
            ]
            if state.isScanning {
                rescanRow["state"] = "running"
                rescanRow["badge"] = locale.text("扫描中", "Scanning")
                rescanRow["badgeTone"] = "accent"
            } else {
                rescanRow["action"] = [
                    "id": "rescan-ai-storage",
                    "title": locale.text("重新扫描", "Rescan"),
                    "style": "quiet",
                ]
            }
            rows.append(rescanRow)
        }

        let hasOverflow = state.items.count > 5
        if hasOverflow {
            let remaining = max(0, state.items.count - visibleItems.count)
            rows.append([
                "id": "ai-storage-toggle-expand",
                "symbol": expanded ? "chevron.up" : "chevron.down",
                "title": expanded
                    ? locale.text("已显示全部 \(visibleItems.count) 项占用", "Showing all \(visibleItems.count) items")
                    : locale.text("其余 \(remaining) 项 AI 空间占用（共 \(state.items.count) 项）", "\(remaining) more items (\(state.items.count) total)"),
                "indentLevel": 0,
                "visual": ["form": "readout"],
                "action": [
                    "id": "toggle-ai-storage-expand",
                    "title": expanded ? locale.text("收起", "Collapse") : locale.text("展开全部", "Show All"),
                    "style": "quiet",
                ],
            ])
        }

        if state.ignoredCount > 0 {
            rows.append([
                "id": "ai-storage-ignored-footer",
                "symbol": "eye.slash",
                "title": locale.text("已隐藏 \(state.ignoredCount) 项白名单条目", "\(state.ignoredCount) whitelisted items hidden"),
                "indentLevel": 0,
                "visual": ["form": "readout"],
                "action": [
                    "id": "ai-storage-reset-ignored",
                    "title": locale.text("恢复显示", "Restore"),
                    "style": "quiet",
                ],
            ])
        }

        let sectionTitle = locale.text(
            "AI 空间治理 · 共 \(formatBytes(state.totalBytes))（由你决定）",
            "AI Storage · \(formatBytes(state.totalBytes)) (Review)"
        )
        blocks.append([
            "type": "list",
            "id": "page-ai-storage",
            "title": sectionTitle,
            "layout": "compact",
            "rows": rows,
        ])

        return blocks
    }

    internal static func aiStorageCleanupFormSpec(
        for item: AIStorageGovernanceItem,
        locale: MonitorLocale,
        supportsVisibleWhen: Bool = false
    ) -> [String: Any] {
        var fields: [[String: Any]] = []

        // Place `deleteMode` FIRST so `retention` can declare `visibleWhen: {"deleteMode": ["trash", "permanent"]}`
        // on Host v3.0.1+ (`ui.instrument`), cleanly hiding retention choices when whitelisting/ignoring.
        if item.category == .ollamaModel {
            fields.append([
                "key": "deleteMode",
                "label": locale.text("处理方式", "Action"),
                "kind": "choice",
                "defaultValue": "permanent",
                "choices": [
                    [
                        "value": "permanent",
                        "label": locale.text("通过 Ollama 安全卸载该模型（推荐，自动回收无引用层）", "Remove via Ollama API (Safe blob reference cleanup)"),
                    ],
                    [
                        "value": "ignore",
                        "label": locale.text("加入白名单（保留并不再提示此模型）", "Whitelist / Ignore (Keep & Hide This Model)"),
                    ],
                ],
            ])
        } else {
            fields.append([
                "key": "deleteMode",
                "label": locale.text("处理方式", "Action"),
                "kind": "choice",
                "defaultValue": "trash",
                "choices": [
                    [
                        "value": "trash",
                        "label": locale.text("移至废纸篓（推荐，可随时撤销）", "Move to Trash (Recommended, Reversible)"),
                    ],
                    [
                        "value": "permanent",
                        "label": locale.text("永久删除（立即释放磁盘空间）", "Delete Permanently (Free Disk Immediately)"),
                    ],
                    [
                        "value": "ignore",
                        "label": locale.text("加入白名单（保留并不再提示此项）", "Whitelist / Ignore (Keep & Hide This Item)"),
                    ],
                ],
            ])
        }

        if item.actionMode == .cleanableWithAgeFilter {
            let label7d = item.bytesOlderThan7Days >= 1_024
                ? locale.text(
                    "保留近 7 天活跃（约释放 \(formatBytes(item.bytesOlderThan7Days))）",
                    "Keep active in last 7d (~\(formatBytes(item.bytesOlderThan7Days)))"
                )
                : locale.text("保留近 7 天活跃（当前无可删旧项）", "Keep active in last 7d (0 B stale)")
            let label30d = item.bytesOlderThan30Days >= 1_024
                ? locale.text(
                    "保留近 30 天活跃（约释放 \(formatBytes(item.bytesOlderThan30Days))）",
                    "Keep active in last 30d (~\(formatBytes(item.bytesOlderThan30Days)))"
                )
                : locale.text("保留近 30 天活跃（当前无可删旧项）", "Keep active in last 30d (0 B stale)")
            let labelAll = locale.text(
                "全部历史（保护近 1 小时活跃及置顶）",
                "All history (protects <1h active & pinned)"
            )
            // Safety invariant: NEVER default to `"all"` when recent sessions have 0 stale bytes —
            // prefer conservative `"30d"` when >30d history exists, otherwise `"7d"`.
            let safeDefaultRetention = item.bytesOlderThan30Days >= 1_024 ? "30d" : "7d"
            var retentionField: [String: Any] = [
                "key": "retention",
                "label": locale.text("清理范围（按最后活跃时间）", "Retention (by Last Activity)"),
                "kind": "choice",
                "defaultValue": safeDefaultRetention,
                "choices": [
                    ["value": "30d", "label": label30d],
                    ["value": "7d", "label": label7d],
                    ["value": "all", "label": labelAll],
                ],
            ]
            if supportsVisibleWhen {
                retentionField["visibleWhen"] = ["deleteMode": ["trash", "permanent"]]
            }
            fields.append(retentionField)
        }

        let ownerHint: String = if let owner = item.owningAppName, !item.blockingBundleIDs.isEmpty {
            locale.text(" · 若 \(owner) 正在运行将自动阻止以防冲突", " · Auto-blocked if \(owner) is running")
        } else {
            ""
        }

        return [
            "title": locale.text("清理 · \(item.titleZh)", "Clean · \(item.titleEn)"),
            "subtitle": locale.text(
                "当前占用 \(formatBytes(item.bytes))（\(item.detailZh)）\(ownerHint)",
                "Using \(formatBytes(item.bytes)) (\(item.detailEn))\(ownerHint)"
            ),
            "submitTitle": locale.text("确认清理", "Confirm Clean"),
            "fields": fields,
        ]
    }

    // MARK: AI Software & CLI Update Live Progress Hero & Mole-Style List Blocks

    public static func updateBannerBlock(
        state: EnvironmentUpdateUIState,
        now: Date,
        compact: Bool,
        locale: MonitorLocale
    ) -> [String: Any]? {
        guard state.shouldShowBanner(now: now, compact: compact) else { return nil }
        let blockID = compact ? "pop-update-status" : "update-status"

        switch state.phase {
        case .idle:
            return nil

        case let .checking(progressFraction, detail):
            let clamped = min(0.95, max(0.08, progressFraction))
            let pct = Int((clamped * 100).rounded())
            return [
                "type": "hero",
                "id": blockID,
                "title": locale.text("检查 AI 环境更新", "Checking AI Environment"),
                "value": "\(pct)%",
                "unit": "%",
                "subtitle": EnvironmentUpdateAlgorithms.localizedCheckDetail(detail, locale: locale),
                "progress": clamped,
                "visual": ["form": "track"],
                "state": "running",
                "tone": "accent",
            ]

        case let .updating(stepIndex, totalSteps, currentName, progressFraction, updatedSoFar, _):
            let clamped = min(0.96, max(0.06, progressFraction))
            let pct = Int((min(0.99, max(0.06, progressFraction)) * 100).rounded())
            let title = locale.text(
                "正在更新 · \(stepIndex)/\(totalSteps)（\(pct)%）",
                "Updating · \(stepIndex)/\(totalSteps) (\(pct)%)"
            )
            var block: [String: Any] = [
                "type": "hero",
                "id": blockID,
                "title": title,
                "subtitle": locale.text("正在更新 \(currentName)…", "Updating \(currentName)…"),
                "progress": clamped,
                "visual": ["form": "track"],
                "state": "running",
                "tone": "accent",
            ]
            if updatedSoFar > 0 {
                block["value"] = locale.text("已更新 \(updatedSoFar)/\(totalSteps)", "Updated \(updatedSoFar)/\(totalSteps)")
            } else {
                block["value"] = "\(pct)%"
                block["unit"] = "%"
            }
            return block

        case let .finished(summary, dismissed):
            guard !dismissed else { return nil }
            let allOK = summary.failedCount == 0 && summary.deferredCount == 0
            let title = allOK
                ? locale.text("更新完成 · \(summary.updatedCount)/\(summary.totalAttempted)", "Updated · \(summary.updatedCount)/\(summary.totalAttempted)")
                : locale.text("更新完成 · 部分待处理", "Update Finished · Partial")
            let value: String = if summary.updatedCount > 0 {
                locale.text("已更新 \(summary.updatedCount) 项", "Updated \(summary.updatedCount)")
            } else if summary.deferredCount > 0 {
                locale.text("\(summary.deferredCount) 项待退出应用", "\(summary.deferredCount) Awaiting Quit")
            } else {
                locale.text("未完成更新", "Update Failed")
            }
            var subParts: [String] = []
            if !summary.updatedNames.isEmpty {
                let preview = summary.updatedNames.prefix(3).joined(separator: locale.text("、", ", "))
                let suffix = summary.updatedNames.count > 3 ? locale.text(" 等", "…") : ""
                subParts.append("\(preview)\(suffix)")
            }
            if summary.deferredCount > 0 {
                subParts.append(locale.text("\(summary.deferredCount) 个运行中应用已跳过", "\(summary.deferredCount) running app skipped"))
            }
            if summary.failedCount > 0 {
                subParts.append(locale.text("\(summary.failedCount) 项失败", "\(summary.failedCount) failed"))
            }
            subParts.append(String(format: "%.1fs", summary.durationSeconds))
            var block: [String: Any] = [
                "type": "hero",
                "id": blockID,
                "title": title,
                "value": value,
                "subtitle": subParts.joined(separator: " · "),
                "visual": ["form": "readout"],
                "tone": allOK ? "success" : (summary.updatedCount > 0 ? "warning" : "critical"),
            ]
            if allOK {
                block["state"] = "done"
            }
            if !compact {
                block["actions"] = [
                    [
                        "id": "update-dismiss",
                        "title": locale.text("完成", "Done"),
                        "style": "quiet",
                    ],
                ]
            }
            return block
        }
    }

    /// Builds compact Main Page AI Software & CLI update blocks without burying hardware telemetry:
    /// - Collapsed + actionable updates exist: renders ONLY a single compact 1-row callout (~52pt) listing
    ///   pending item names with a "查看明细 / Details" button — NEVER dumps a 15-row list above telemetry!
    /// - Collapsed + all up to date: renders a single quiet 1-row summary card at the very bottom of the page.
    /// - Expanded (user clicked "查看明细 / 展开"): renders the full Mole-sorted list with per-item Update/Retry
    ///   buttons and a clean 2-button "收起列表 / 重新检查" control bar.
    public static func environmentUpdatesBlocks(
        state: EnvironmentUpdateUIState,
        options: MonitorOptions,
        doctor: LocalDoctorSnapshot = .healthy,
        autopilot: AutopilotUIState = .empty,
        expanded: Bool,
        locale: MonitorLocale
    ) -> (aboveFold: Bool, blocks: [[String: Any]]) {
        let autoTag = options.silentAutoUpdate
            ? locale.text("静默更新开", "Auto On")
            : locale.text("手动更新", "Manual")

        // Case 0: Inventory not yet checked (startup or offline) -> quiet 1-row card with direct Check entry
        // so manual re-checking always lives inside the AI Apps & CLIs section instead of cluttering headerActions.
        if state.items.isEmpty {
            var emptyRow: [String: Any] = [
                "id": "env-summary-unchecked",
                "symbol": state.isBusy ? "arrow.triangle.2.circlepath" : "arrow.down.circle",
                "title": locale.text("AI 软件与 CLI 更新", "AI Apps & CLI Updates"),
                "subtitle": state.isBusy
                    ? locale.text("正在检查已安装 AI 应用与 CLI…", "Checking installed AI apps & CLIs…")
                    : locale.text("后台定期自动检查 · \(autoTag)", "Periodic background checks · \(autoTag)"),
            ]
            if state.isBusy {
                emptyRow["state"] = "running"
            } else {
                emptyRow["action"] = [
                    "id": "check-updates",
                    "title": locale.text("检查更新", "Check"),
                    "style": "quiet",
                ]
            }
            return (false, [[
                "type": "list",
                "id": "page-updates",
                "layout": "compact",
                "rows": [emptyRow],
            ]])
        }

        let sorted = EnvironmentUpdateAlgorithms.sortItems(state.items)
        let actionable = sorted.filter { item in
            switch item.status {
            case .updating, .updateAvailable, .deferredRunning, .failed:
                return true
            case .updated, .upToDate:
                return false
            }
        }
        let hasActionable = !actionable.isEmpty

        // Case 1: Collapsed + actionable updates -> single compact callout (~52pt tall) in Layer 3 maintenance section
        if hasActionable && !expanded {
            let previewNames = actionable.prefix(4).map(\.name).joined(separator: locale.text("、", ", "))
            let more = actionable.count > 4 ? locale.text(" 等", "…") : ""
            let callout: [String: Any] = [
                "type": "callout",
                "id": "page-updates-summary",
                "title": locale.text(
                    "\(actionable.count) 项 AI 软件与 CLI 可更新（\(autoTag)）",
                    "\(actionable.count) AI App & CLI Updates (\(autoTag))"
                ),
                "message": "\(previewNames)\(more)",
                "tone": "accent",
                "action": [
                    "id": "toggle-updates-expand",
                    "title": locale.text("查看明细", "Details"),
                    "style": "quiet",
                ],
            ]
            return (true, [callout])
        }

        // Case 2: Collapsed + all up to date -> ultra-compact 1-row card in Layer 3 (~48pt tall)
        if !hasActionable && !expanded {
            var steadySubParts = [
                locale.text(
                    "\(state.aiAppCount) 个 AI 应用 · \(state.cliCount) 个 CLI",
                    "\(state.aiAppCount) AI apps · \(state.cliCount) CLIs"
                ),
            ]
            if doctor.configuredMCPCount > 0 && !doctor.hasAnomalies {
                steadySubParts.append(locale.text(
                    "\(doctor.configuredMCPCount) 个 MCP 配置正常",
                    "\(doctor.configuredMCPCount) MCP configs OK"
                ))
            }
            if autopilot.autoReclaimedBytes >= 1_048_576 {
                steadySubParts.append(locale.text(
                    "自动净舱 \(formatBytes(autopilot.autoReclaimedBytes))",
                    "Auto-cleaned \(formatBytes(autopilot.autoReclaimedBytes))"
                ))
            }
            steadySubParts.append(autoTag)
            var summaryRow: [String: Any] = [
                "id": "env-summary-all-latest",
                "symbol": state.isBusy ? "arrow.triangle.2.circlepath" : "checkmark.circle",
                "title": locale.text("AI 软件与 CLI · 全部最新", "AI Apps & CLIs · All Up to Date"),
                "subtitle": steadySubParts.joined(separator: " · "),
                "action": [
                    "id": "toggle-updates-expand",
                    "title": locale.text("展开", "Details"),
                    "style": "quiet",
                ],
            ]
            if state.isBusy {
                summaryRow["state"] = "running"
            }
            return (false, [[
                "type": "list",
                "id": "page-updates",
                "layout": "compact",
                "rows": [summaryRow],
            ]])
        }

        // Case 3: Expanded by explicit user click -> tree-grouped list (AI Apps / CLIs) + Collapse / Re-check strip
        let visible = Array(sorted.prefix(24))
        func makeUpdateRow(_ item: EnvironmentSoftwareItem, indentLevel: Int) -> [String: Any] {
            let symbol: String = switch item.status {
            case .updated: "checkmark.circle"
            case .updating: "arrow.triangle.2.circlepath"
            case .failed: "exclamationmark.triangle"
            default: item.kind == .aiApp ? "app.badge" : "terminal"
            }

            let sourceText = item.kind == .aiApp ? locale.text("AI 应用", "AI App") : item.sourceLabel
            var subtitleParts = [sourceText]
            if item.isRunning && item.status.isPendingUpdate {
                subtitleParts.append(locale.text("运行中", "Running"))
            }

            var row: [String: Any] = [
                "id": "env-\(item.id)",
                "symbol": symbol,
                "title": item.name,
                "subtitle": subtitleParts.joined(separator: " · "),
            ]
            if indentLevel > 0 {
                row["indentLevel"] = indentLevel
            }

            switch item.status {
            case .updating:
                row["state"] = "running"
                row["secondaryValue"] = item.installedVersion
                row["value"] = item.latestVersion.map { "→ \($0)" } ?? locale.text("更新中…", "Updating…")
                row["badge"] = locale.text("更新中", "Updating")
                row["badgeTone"] = "accent"

            case .updateAvailable:
                row["secondaryValue"] = item.installedVersion
                row["value"] = item.latestVersion.map { "→ \($0)" } ?? item.installedVersion
                if item.canOneClickUpdate && !state.isBusy {
                    row["action"] = [
                        "id": "update-item",
                        "title": locale.text("更新", "Update"),
                        "style": "quiet",
                        "payload": item.id,
                    ]
                }

            case .deferredRunning:
                row["secondaryValue"] = item.installedVersion
                row["value"] = item.latestVersion.map { "→ \($0)" } ?? item.installedVersion
                row["badge"] = locale.text("待退出", "In Use")
                row["badgeTone"] = "warning"
                if item.canOneClickUpdate && !state.isBusy {
                    row["action"] = [
                        "id": "update-item",
                        "title": locale.text("更新", "Update"),
                        "style": "quiet",
                        "payload": item.id,
                    ]
                }

            case let .failed(reason):
                let localizedReason = EnvironmentUpdateAlgorithms.localizedFailureReason(reason, locale: locale)
                row["subtitle"] = "\(sourceText) · \(localizedReason)"
                row["secondaryValue"] = item.installedVersion
                row["value"] = item.latestVersion.map { "→ \($0)" } ?? item.installedVersion
                row["badge"] = locale.text("失败", "Failed")
                row["badgeTone"] = "critical"
                if item.canRetryOrUpdate && !state.isBusy {
                    row["action"] = [
                        "id": "update-item",
                        "title": locale.text("重试", "Retry"),
                        "style": "quiet",
                        "payload": item.id,
                    ]
                }

            case .updated:
                row["state"] = "done"
                row["value"] = item.installedVersion
                row["badge"] = locale.text("已更新", "Updated")
                row["badgeTone"] = "success"

            case .upToDate:
                row["value"] = item.installedVersion
            }

            return row
        }

        let aiAppItems = visible.filter { $0.kind == .aiApp }
        let cliItems = visible.filter { $0.kind == .cli }
        let useUpdateTree = !aiAppItems.isEmpty && !cliItems.isEmpty

        var rows: [[String: Any]] = []
        if useUpdateTree {
            let pendingApps = aiAppItems.filter(\.status.isPendingUpdate).count
            var appGroup: [String: Any] = [
                "id": "env-group-ai-apps",
                "symbol": "app.badge",
                "title": locale.text("AI 桌面应用", "AI Desktop Apps"),
                "value": locale.text("\(aiAppItems.count) 项", "\(aiAppItems.count)"),
                "indentLevel": 0,
            ]
            if pendingApps > 0 {
                appGroup["badge"] = locale.text("\(pendingApps) 可更新", "\(pendingApps) due")
                appGroup["badgeTone"] = "accent"
            }
            rows.append(appGroup)
            rows.append(contentsOf: aiAppItems.map { makeUpdateRow($0, indentLevel: 1) })

            let pendingCLIs = cliItems.filter(\.status.isPendingUpdate).count
            var cliGroup: [String: Any] = [
                "id": "env-group-cli",
                "symbol": "terminal",
                "title": locale.text("AI 与开发 CLI", "AI & Dev CLIs"),
                "value": locale.text("\(cliItems.count) 项", "\(cliItems.count)"),
                "indentLevel": 0,
            ]
            if pendingCLIs > 0 {
                cliGroup["badge"] = locale.text("\(pendingCLIs) 可更新", "\(pendingCLIs) due")
                cliGroup["badgeTone"] = "accent"
            }
            rows.append(cliGroup)
            rows.append(contentsOf: cliItems.map { makeUpdateRow($0, indentLevel: 1) })
        } else {
            rows = visible.map { makeUpdateRow($0, indentLevel: 0) }
        }

        let pending = state.pendingUpdateCount
        let title: String = if pending > 0 {
            locale.text(
                "AI 软件与 CLI 更新 · \(pending) 项可更新（\(autoTag)）",
                "AI Apps & CLIs · \(pending) available (\(autoTag))"
            )
        } else {
            locale.text(
                "AI 软件与 CLI · \(state.aiAppCount) 应用 / \(state.cliCount) CLI（\(autoTag)）",
                "AI Apps & CLIs · \(state.aiAppCount) apps / \(state.cliCount) CLIs (\(autoTag))"
            )
        }

        // Anchor Re-check and Collapse cleanly inside `page-updates` (v2.8.1 Principle 4: zero floating action bars).
        var recheckRow: [String: Any] = [
            "id": "env-recheck-row",
            "symbol": state.isBusy ? "arrow.triangle.2.circlepath" : "arrow.clockwise",
            "title": locale.text("检查 AI 软件与 CLI 更新", "Check AI App & CLI Updates"),
            "indentLevel": 0,
            "visual": ["form": "readout"],
        ]
        if state.isBusy {
            recheckRow["state"] = "running"
            recheckRow["badge"] = locale.text("检查中", "Checking")
            recheckRow["badgeTone"] = "accent"
        } else {
            recheckRow["action"] = [
                "id": "check-updates",
                "title": locale.text("重新检查", "Re-check"),
                "style": "quiet",
            ]
        }
        rows.append(recheckRow)
        rows.append([
            "id": "env-collapse-row",
            "symbol": "chevron.up",
            "title": locale.text("已展开全部 \(visible.count) 项清单", "Showing \(visible.count) items"),
            "indentLevel": 0,
            "visual": ["form": "readout"],
            "action": [
                "id": "toggle-updates-expand",
                "title": locale.text("收起", "Collapse"),
                "style": "quiet",
            ],
        ])

        let resultBlocks: [[String: Any]] = [
            [
                "type": "list",
                "id": "page-updates",
                "title": title,
                "layout": "compact",
                "rows": rows,
            ],
        ]

        // Even when expanded, place below core telemetry when no pending items, or right below metrics when inspecting pending updates.
        return (hasActionable, resultBlocks)
    }

}
