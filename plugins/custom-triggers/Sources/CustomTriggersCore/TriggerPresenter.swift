import Foundation

public enum TriggerPresenter {
    public static let pluginID = "com.aibro.plugin.custom-triggers"
    public static let pluginVersion = "1.6.2"

    /// Maximum triggers per declarative `list` block (`33 × 3 = 99 <= 100` protocol row cap).
    public static let maxScriptsPerListBlock = 33

    // MARK: - Menu Bar Payload

    public static func menuBarPayload(
        config: CustomTriggersConfig,
        snapshot: TriggerScheduleSnapshot,
        activeRuns: [String: ActiveScriptRunInfo],
        locale: TriggerLocale,
        now: Date,
        calendar: Calendar = .current
    ) -> [String: Any] {
        let pluginName = locale.t("自定义触发", "Custom Triggers")
        let runningList = activeRuns.values.sorted { $0.startedAt < $1.startedAt }

        let symbol: String
        let compact: String
        let standard: String
        let detailed: String
        let tone: String
        let needsAttention: Bool

        if let firstRunning = runningList.first {
            symbol = "bolt.fill"
            let count = runningList.count
            let shortName = truncateLabel(firstRunning.scriptName, maxChars: 10)
            let elapsed = TriggerTimeHelper.formatDuration(max(0, now.timeIntervalSince(firstRunning.startedAt)))
            if count == 1 {
                compact = locale.t("运行中", "1 running")
                standard = locale.t("运行中 · \(shortName)", "Running · \(shortName)")
                detailed = locale.t("运行中：\(shortName)（\(elapsed)）", "Running: \(shortName) (\(elapsed))")
            } else {
                compact = locale.t("\(count) 项运行中", "\(count) running")
                standard = locale.t("\(count) 项运行中", "\(count) running")
                detailed = locale.t("\(count) 项运行中 · \(shortName)", "\(count) running · \(shortName)")
            }
            tone = "healthy"
            needsAttention = false
        } else if let recentFailure = latestRecentFailure(in: config.logs, now: now) {
            symbol = "bolt"
            let shortName = truncateLabel(recentFailure.scriptName, maxChars: 10)
            let status = recentFailure.outcome.shortStatus(
                exitCode: recentFailure.exitCode,
                durationSeconds: recentFailure.durationSeconds,
                locale: locale
            )
            compact = locale.t("失败", "Failed")
            standard = locale.t("触发失败", "Failed")
            detailed = "\(shortName) · \(status)"
            tone = "warning"
            needsAttention = true
        } else if config.scripts.isEmpty {
            symbol = "bolt"
            compact = "—"
            standard = locale.t("未添加", "Empty")
            detailed = locale.t("自定义触发 · 未添加项", "Custom Triggers · Empty")
            tone = "neutral"
            needsAttention = false
        } else if config.globalPaused && snapshot.armedScheduleCount > 0 {
            symbol = "bolt"
            compact = locale.t("暂停", "Paused")
            standard = locale.t("自动暂停", "Paused")
            detailed = locale.t("\(config.scripts.count) 项 · 自动触发已暂停", "\(config.scripts.count) triggers · Auto paused")
            tone = "neutral"
            needsAttention = false
        } else if let next = snapshot.nextEvent {
            symbol = "bolt"
            let clock = TriggerTimeHelper.formatClockDate(next.scheduledAt, calendar: calendar)
            let shortName = truncateLabel(next.scriptName, maxChars: 10)
            let lead = next.scheduledAt.timeIntervalSince(now)
            if lead <= 86_400 {
                compact = clock
                standard = locale.t("\(clock) 触发", "Next \(clock)")
                detailed = locale.t("下次 \(clock) · \(shortName)", "Next \(clock) · \(shortName)")
            } else {
                let rel = TriggerTimeHelper.relativeDayLabel(for: next.scheduledAt, now: now, locale: locale, calendar: calendar)
                compact = locale.t("\(config.scripts.count) 项", "\(config.scripts.count)")
                standard = "\(rel) \(clock)"
                detailed = locale.t("下次 \(rel) \(clock) · \(shortName)", "Next \(rel) \(clock) · \(shortName)")
            }
            tone = "neutral"
            needsAttention = false
        } else {
            symbol = "bolt"
            let count = config.scripts.count
            compact = locale.t("\(count) 项", "\(count)")
            standard = locale.t("\(count) 项就绪", "\(count) Ready")
            detailed = snapshot.eventArmedCount > 0
                ? locale.t("\(count) 项 · \(snapshot.eventArmedCount) 项事件监听", "\(count) triggers · \(snapshot.eventArmedCount) event listeners")
                : locale.t("\(count) 项 · 一键触发", "\(count) triggers ready")
            tone = "neutral"
            needsAttention = false
        }

        let tooltip = buildTooltip(
            config: config,
            snapshot: snapshot,
            activeRuns: activeRuns,
            locale: locale,
            now: now,
            calendar: calendar
        )

        let running = activeRuns.filter { run in config.scripts.contains { $0.id == run.key } }
        let failed = config.scripts.contains { $0.lastOutcome?.isError == true }
        let sidebar: String
        if !running.isEmpty { sidebar = locale.t("运行中","Running") }
        else if failed { sidebar = locale.t("未完成","Incomplete") }
        else if config.scripts.isEmpty { sidebar = "" }
        else { sidebar = locale.t("\(config.scripts.count) 项","\(config.scripts.count)") }
        return [
            "pluginID": pluginID,
            "pluginName": pluginName,
            "symbol": symbol,
            "sidebarText": sidebar,
            "sidebarAttention": running.isEmpty && failed,
            "compactText": compact,
            "standardText": standard,
            "detailedText": detailed,
            "tone": tone,
            "tooltip": tooltip,
            "needsAttention": needsAttention,
        ]
    }

    private static func buildTooltip(
        config: CustomTriggersConfig,
        snapshot: TriggerScheduleSnapshot,
        activeRuns: [String: ActiveScriptRunInfo],
        locale: TriggerLocale,
        now: Date,
        calendar: Calendar
    ) -> String {
        var lines: [String] = []
        lines.append(locale.t(
            "自定义触发：\(config.scripts.count) 项（自动 \(snapshot.armedScheduleCount) 项）",
            "Custom Triggers: \(config.scripts.count) items (\(snapshot.armedScheduleCount) auto)"
        ))
        if !activeRuns.isEmpty {
            let sep = locale.t("、", ", ")
            let names = activeRuns.values.map(\.scriptName).sorted().joined(separator: sep)
            lines.append(locale.t("正在运行：\(names)", "Running: \(names)"))
        }
        if config.globalPaused && snapshot.armedScheduleCount > 0 {
            lines.append(locale.t("自动触发：已暂停（手动仍可用）", "Automation: Paused (manual available)"))
        } else if let next = snapshot.nextEvent {
            let rel = TriggerTimeHelper.relativeDayLabel(for: next.scheduledAt, now: now, locale: locale, calendar: calendar)
            let clock = TriggerTimeHelper.formatClockDate(next.scheduledAt, calendar: calendar)
            lines.append(locale.t("下次定时：\(rel) \(clock)（\(next.scriptName)）", "Next Scheduled: \(rel) \(clock) (\(next.scriptName))"))
        } else if snapshot.eventArmedCount > 0 {
            lines.append(locale.t("事件监听：\(snapshot.eventArmedCount) 项生效中", "Event Listeners: \(snapshot.eventArmedCount) active"))
        }
        if let latest = config.logs.first {
            let clock = TriggerTimeHelper.formatMonthDayClock(latest.timestamp, calendar: calendar)
            let status = latest.outcome.shortStatus(exitCode: latest.exitCode, durationSeconds: latest.durationSeconds, locale: locale)
            lines.append(locale.t("最近执行：\(latest.scriptName) · \(status)（\(clock)）", "Last Run: \(latest.scriptName) · \(status) (\(clock))"))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 380pt Menu Bar Popover (Zero Forms, Direct 1-Click Actions)

    public static func popoverDocument(
        config: CustomTriggersConfig,
        snapshot: TriggerScheduleSnapshot,
        activeRuns: [String: ActiveScriptRunInfo],
        hostSupportsFilePicker: Bool,
        homeDirectory: String,
        locale: TriggerLocale,
        now: Date,
        calendar: Calendar = .current,
        instruments: Bool = false, commandIDs: [String:String]? = nil
    ) -> [String: Any] {
        if instruments {
            return taskDocument(config,active:activeRuns,banner:nil,locale:locale,calendar:calendar,now:now,mini:true,commandIDs:commandIDs)
        }
        var blocks: [[String: Any]] = []

        if config.scripts.isEmpty {
            var emptyBlock: [String: Any] = [
                "type": "empty",
                "id": "custom-triggers-popover-empty",
                "systemImage": "bolt",
                "title": locale.t("尚未添加触发项", "No Triggers Yet"),
                "message": locale.t(
                    "在访达挑选脚本或 .app 应用，或在主窗口新建命令、网址与快捷指令。",
                    "Pick scripts or .app apps in Finder, or add commands, URLs, and Shortcuts in the main window."
                ),
            ]
            if hostSupportsFilePicker {
                emptyBlock["action"] = importFilesAction(locale: locale, style: "primary")
            }
            blocks.append(emptyBlock)
            return [
                "title": locale.t("自定义触发", "Custom Triggers"),
                "blocks": blocks,
            ]
        }

        let pinnedScripts = config.scripts.filter(\.showInMenuBar)
        let displayPool = pinnedScripts.isEmpty ? config.scripts : pinnedScripts
        let maxPopoverRows = 8
        let visibleScripts = Array(displayPool.prefix(maxPopoverRows))

        // Module 1: 2-column Bento summary (zero duplicate label/badge wording)
        let runningCount = activeRuns.count
        let kpi1: [String: Any]
        if let firstRun = activeRuns.values.sorted(by: { $0.startedAt < $1.startedAt }).first {
            let elapsed = TriggerTimeHelper.formatDuration(max(0, now.timeIntervalSince(firstRun.startedAt)))
            kpi1 = [
                "id": "popover-kpi-scripts",
                "label": locale.t("运行中", "Running"),
                "value": locale.t("\(runningCount) 项", "\(runningCount)"),
                "tone": "accent",
                "detail": "\(truncateLabel(firstRun.scriptName, maxChars: 12)) · \(elapsed)",
            ]
        } else {
            kpi1 = [
                "id": "popover-kpi-scripts",
                "label": locale.t("触发项", "Triggers"),
                "value": locale.t("\(config.scripts.count) 项", "\(config.scripts.count)"),
                "tone": "neutral",
                "detail": snapshot.armedScheduleCount > 0
                    ? locale.t("自动 \(snapshot.armedScheduleCount) · 今日 \(snapshot.todayRunCount) 次", "\(snapshot.armedScheduleCount) auto · \(snapshot.todayRunCount) today")
                    : locale.t("手动 · 今日 \(snapshot.todayRunCount) 次", "Manual · \(snapshot.todayRunCount) today"),
            ]
        }

        let kpi2 = nextScheduleMetricCard(
            config: config,
            snapshot: snapshot,
            locale: locale,
            now: now,
            calendar: calendar,
            id: "popover-kpi-next"
        )

        blocks.append([
            "type": "metrics",
            "id": "custom-triggers-popover-kpis",
            "style": "bento",
            "items": [kpi1, kpi2],
        ])

        // Module 2: Quick triggers
        let listTitle: String = {
            if displayPool.count > maxPopoverRows {
                return locale.t("一键触发（前 \(maxPopoverRows)/\(displayPool.count)）", "Quick Triggers (\(maxPopoverRows) of \(displayPool.count))")
            }
            return locale.t("一键触发", "Quick Triggers")
        }()

        blocks.append([
            "type": "list",
            "id": "custom-triggers-popover-list",
            "title": listTitle,
            "layout": "compact",
            "rows": visibleScripts.map { script in
                popoverScriptRow(
                    script,
                    activeRun: activeRuns[script.id],
                    globalPaused: config.globalPaused,
                    hostSupportsFilePicker: hostSupportsFilePicker,
                    homeDirectory: homeDirectory,
                    locale: locale,
                    now: now,
                    calendar: calendar
                )
            },
        ])

        // Module 3: Compact footer controls (<= 3 short actions)
        var footerActions: [[String: Any]] = []
        if hostSupportsFilePicker {
            footerActions.append(importFilesAction(locale: locale, style: "quiet", shortTitle: true))
        }
        if snapshot.armedScheduleCount > 0 {
            footerActions.append([
                "id": "toggle-pause",
                "title": config.globalPaused
                    ? locale.t("恢复自动", "Resume")
                    : locale.t("暂停自动", "Pause"),
                "systemImage": config.globalPaused ? "play.fill" : "pause.fill",
                "style": "quiet",
            ])
        }
        if !activeRuns.isEmpty {
            footerActions.append([
                "id": "stop-all",
                "title": locale.t("停止全部", "Stop All"),
                "systemImage": "stop.fill",
                "style": "destructive",
            ])
        }
        if !footerActions.isEmpty {
            blocks.append([
                "type": "actions",
                "id": "custom-triggers-popover-actions",
                "items": Array(footerActions.prefix(3)),
            ])
        }

        return [
            "title": locale.t("自定义触发", "Custom Triggers"),
            "blocks": blocks,
        ]
    }

    // MARK: - Main Window Page Document

    public static func pageDocument(
        config: CustomTriggersConfig,
        snapshot: TriggerScheduleSnapshot,
        activeRuns: [String: ActiveScriptRunInfo],
        banner: TriggerStatusBanner?,
        hostSupportsFilePicker: Bool,
        homeDirectory: String,
        locale: TriggerLocale,
        now: Date,
        calendar: Calendar = .current,
        instruments: Bool = false, commandIDs: [String:String]? = nil
    ) -> [String: Any] {
        if instruments {
            return taskDocument(config,active:activeRuns,banner:banner,locale:locale,calendar:calendar,now:now,mini:false,commandIDs:commandIDs)
        }
        let hasScripts = !config.scripts.isEmpty
        let subtitle = instruments && hasScripts ? "" : buildPageSubtitle(
            config: config,
            snapshot: snapshot,
            activeRuns: activeRuns,
            locale: locale,
            now: now,
            calendar: calendar
        )

        // Header actions: strictly <= 2 buttons, <= 1 primary across the entire page.
        var headerActions: [[String: Any]] = []
        if hasScripts && !instruments {
            if hostSupportsFilePicker {
                headerActions.append(importFilesAction(locale: locale, style: "primary"))
                headerActions.append(newTriggerAction(hostSupportsFilePicker: true, locale: locale, style: "secondary", compactForm: instruments))
            } else {
                headerActions.append(newTriggerAction(hostSupportsFilePicker: false, locale: locale, style: "primary", compactForm: instruments))
            }
        } else if !hasScripts && hostSupportsFilePicker {
            // Empty state: primary action sits in the empty block (Finder picker); secondary opens form for Commands/URLs/Shortcuts.
            headerActions.append(newTriggerAction(hostSupportsFilePicker: true, locale: locale, style: "secondary", compactForm: instruments))
        }

        var blocks: [[String: Any]] = []

        if let banner {
            var callout: [String: Any] = [
                "type": "callout",
                "id": "custom-triggers-banner",
                "title": banner.title,
                "message": banner.message,
                "tone": banner.tone,
            ]
            callout["action"] = [
                "id": banner.actionID ?? "dismiss-banner",
                "title": banner.actionTitle ?? locale.t("关闭", "Dismiss"),
                "style": "quiet",
            ]
            blocks.append(callout)
        }

        if !hasScripts {
            let emptyAction = hostSupportsFilePicker
                ? importFilesAction(locale: locale, style: "primary")
                : newTriggerAction(hostSupportsFilePicker: false, locale: locale, style: "primary", compactForm: instruments)
            blocks.append([
                "type": "empty",
                "id": "custom-triggers-page-empty",
                "systemImage": "bolt",
                "title": locale.t("尚未添加触发项", "No Custom Triggers"),
                "message": locale.t(
                    "支持本地脚本、.app 应用、文件/文件夹、Shell 命令、网址与快捷指令，按定时、唤醒或文件变更自动执行。",
                    "Trigger local scripts, .app apps, files, shell commands, URLs, or Shortcuts in 1 click or on schedules, wake, and file changes."
                ),
                "action": emptyAction,
            ])
        } else {
            // Build actions once for either layout.
            var toolbarItems: [[String: Any]] = []
            if snapshot.armedScheduleCount > 0 || config.globalPaused {
                toolbarItems.append([
                    "id": "toggle-pause",
                    "title": config.globalPaused
                        ? locale.t("恢复自动触发", "Resume Automation")
                        : locale.t("暂停自动触发", "Pause Automation"),
                    "systemImage": config.globalPaused ? "play.circle" : "pause.circle",
                    "payload": ["paused": !config.globalPaused],
                    "style": "secondary",
                ])
            }
            if activeRuns.count > (instruments ? 1 : 0) {
                toolbarItems.append([
                    "id": "stop-all",
                    "title": locale.t("停止全部", "Stop All"),
                    "systemImage": "stop.circle",
                    "style": "destructive",
                ])
            }
            if !config.logs.isEmpty {
                toolbarItems.append([
                    "id": "clear-logs",
                    "title": locale.t("清空记录", "Clear Logs"),
                    "systemImage": "trash",
                    "style": "destructive",
                ])
            }
            // 1. 3-column Bento KPI strip
            let pinnedCount = config.scripts.filter(\.showInMenuBar).count
            let enrolledCard: [String: Any] = [
                "id": "page-kpi-enrolled",
                "label": locale.t("触发项", "Triggers"),
                "value": locale.t("\(config.scripts.count) 项", "\(config.scripts.count)"),
                "tone": "neutral",
                "detail": locale.t("菜单栏显示 \(pinnedCount) 项 · 原文件不动", "\(pinnedCount) in menu bar · files untouched"),
            ]
            let scheduleCard = nextScheduleMetricCard(
                config: config,
                snapshot: snapshot,
                locale: locale,
                now: now,
                calendar: calendar,
                id: "page-kpi-schedule"
            )
            let activityCard = activityMetricCard(
                config: config,
                snapshot: snapshot,
                activeRuns: activeRuns,
                locale: locale,
                now: now
            )

            blocks.append([
                "type": "metrics",
                "id": "custom-triggers-page-kpis",
                "style": "bento",
                "items": [enrolledCard, scheduleCard, activityCard],
            ])

            if !toolbarItems.isEmpty {
                blocks.append([
                    "type": "actions",
                    "id": "custom-triggers-page-toolbar",
                    "items": Array(toolbarItems.prefix(3)),
                ])
            }

            // 3. Enrolled triggers hierarchical tree list (chunked so every list strictly satisfies <= 100 rows)
            let chunkSize = maxScriptsPerListBlock
            let totalChunks = (config.scripts.count + chunkSize - 1) / chunkSize
            for chunkIndex in 0..<totalChunks {
                let start = chunkIndex * chunkSize
                let end = min(config.scripts.count, start + chunkSize)
                let slice = config.scripts[start..<end]
                var rows: [[String: Any]] = []
                for script in slice {
                    rows.append(contentsOf: pageScriptGroupRows(
                        script,
                        activeRun: activeRuns[script.id],
                        nextDate: snapshot.nextByScriptID[script.id],
                        globalPaused: config.globalPaused,
                        hostSupportsFilePicker: hostSupportsFilePicker,
                        homeDirectory: homeDirectory,
                        locale: locale,
                        now: now,
                        calendar: calendar
                    ))
                }
                let listID = chunkIndex == 0
                    ? "custom-triggers-scripts-list"
                    : "custom-triggers-scripts-list-\(chunkIndex + 1)"
                let listTitle: String = {
                    if totalChunks == 1 {
                        return locale.t("触发列表（\(config.scripts.count)）", "Triggers (\(config.scripts.count))")
                    }
                    return locale.t("触发列表 \(chunkIndex + 1)/\(totalChunks)", "Triggers \(chunkIndex + 1)/\(totalChunks)")
                }()
                blocks.append([
                    "type": "list",
                    "id": listID,
                    "title": listTitle,
                    "layout": "compact",
                    "rows": rows,
                ])
            }
        }

        // 4. Recent execution activity log
        let recentLogs = Array(config.logs.prefix(10))
        if !recentLogs.isEmpty {
            blocks.append([
                "type": "list",
                "id": "custom-triggers-activity-log",
                "title": locale.t("最近执行记录", "Recent Activity"),
                "layout": "compact",
                "rows": recentLogs.map { logRow($0, locale: locale, calendar: calendar) },
            ])
        }

        let formatter = ISO8601DateFormatter()
        return [
            "title": locale.t("自定义触发", "Custom Triggers"),
            "subtitle": subtitle,
            "headerActions": headerActions,
            "blocks": blocks,
            "refreshedAt": formatter.string(from: now),
        ]
    }

    // MARK: - Metric Cards & Subtitles

    private static func buildPageSubtitle(
        config: CustomTriggersConfig,
        snapshot: TriggerScheduleSnapshot,
        activeRuns: [String: ActiveScriptRunInfo],
        locale: TriggerLocale,
        now: Date,
        calendar: Calendar
    ) -> String {
        if config.scripts.isEmpty {
            return locale.t("一键或自动触发脚本、应用、命令、网址与快捷指令", "1-click or automated triggers for scripts, apps, commands, URLs, and Shortcuts")
        }
        if !activeRuns.isEmpty {
            return locale.t("\(activeRuns.count) 项运行中 · 共 \(config.scripts.count) 项", "\(activeRuns.count) running · \(config.scripts.count) total")
        }
        if config.globalPaused && snapshot.armedScheduleCount > 0 {
            return locale.t("自动触发已暂停 · 共 \(config.scripts.count) 项", "Automation paused · \(config.scripts.count) total")
        }
        if let next = snapshot.nextEvent {
            let rel = TriggerTimeHelper.relativeDayLabel(for: next.scheduledAt, now: now, locale: locale, calendar: calendar)
            let clock = TriggerTimeHelper.formatClockDate(next.scheduledAt, calendar: calendar)
            return locale.t("下次定时：\(rel) \(clock)（\(next.scriptName)）", "Next run: \(rel) \(clock) (\(next.scriptName))")
        }
        if snapshot.eventArmedCount > 0 {
            return locale.t("\(snapshot.eventArmedCount) 项事件监听生效中 · 共 \(config.scripts.count) 项", "\(snapshot.eventArmedCount) event listeners active · \(config.scripts.count) total")
        }
        return locale.t("共 \(config.scripts.count) 项 · 可在菜单栏一键触发", "\(config.scripts.count) triggers ready in menu bar")
    }

    private static func nextScheduleMetricCard(
        config: CustomTriggersConfig,
        snapshot: TriggerScheduleSnapshot,
        locale: TriggerLocale,
        now: Date,
        calendar: Calendar,
        id: String
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": id,
            "label": locale.t("自动触发", "Automation"),
        ]
        if snapshot.armedScheduleCount == 0 {
            card["value"] = "—"
            card["tone"] = "neutral"
            card["detail"] = locale.t("全部手动 · 点「条件」可配置", "Manual only · set per trigger")
            return card
        }
        if config.globalPaused {
            card["value"] = locale.t("已暂停", "Paused")
            card["tone"] = "neutral"
            card["detail"] = locale.t("\(snapshot.armedScheduleCount) 项自动规则已暂停", "\(snapshot.armedScheduleCount) rules paused")
            return card
        }
        if let next = snapshot.nextEvent {
            let clock = TriggerTimeHelper.formatClockDate(next.scheduledAt, calendar: calendar)
            let rel = TriggerTimeHelper.relativeDayLabel(for: next.scheduledAt, now: now, locale: locale, calendar: calendar)
            let cd = TriggerTimeHelper.formatCountdown(seconds: next.scheduledAt.timeIntervalSince(now), locale: locale)
            card["label"] = locale.t("下次定时", "Next Run")
            card["value"] = clock
            card["tone"] = "neutral"
            card["badge"] = rel
            card["badgeTone"] = "neutral"
            card["detail"] = "\(truncateLabel(next.scriptName, maxChars: 14)) · \(cd)"
            return card
        }
        if snapshot.eventArmedCount > 0 {
            let eventLabels = activeEventKindSummary(in: config.scripts, locale: locale)
            card["label"] = locale.t("事件监听", "Event Watch")
            card["value"] = locale.t("\(snapshot.eventArmedCount) 项", "\(snapshot.eventArmedCount) Active")
            card["tone"] = "neutral"
            card["detail"] = eventLabels
            return card
        }
        card["value"] = "—"
        card["tone"] = "neutral"
        card["detail"] = locale.t("\(snapshot.armedScheduleCount) 项规则", "\(snapshot.armedScheduleCount) rules")
        return card
    }

    private static func activeEventKindSummary(in scripts: [CustomScriptTrigger], locale: TriggerLocale) -> String {
        var labels: [String] = []
        let armed = scripts.filter { $0.schedule.isArmed }
        if armed.contains(where: { $0.schedule.kind == .onWake }) {
            labels.append(locale.t("唤醒", "Wake"))
        }
        if armed.contains(where: { $0.schedule.kind == .onLaunch }) {
            labels.append(locale.t("启动", "Launch"))
        }
        if armed.contains(where: { $0.schedule.kind == .fileWatch }) {
            labels.append(locale.t("文件变更", "File Watch"))
        }
        let sep = locale.t(" / ", " / ")
        return labels.isEmpty ? locale.t("就绪", "Ready") : labels.joined(separator: sep)
    }

    private static func activityMetricCard(
        config: CustomTriggersConfig,
        snapshot: TriggerScheduleSnapshot,
        activeRuns: [String: ActiveScriptRunInfo],
        locale: TriggerLocale,
        now: Date
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "page-kpi-activity",
            "label": locale.t("执行状态", "Activity"),
        ]
        if let running = activeRuns.values.sorted(by: { $0.startedAt < $1.startedAt }).first {
            let elapsed = TriggerTimeHelper.formatDuration(max(0, now.timeIntervalSince(running.startedAt)))
            card["value"] = locale.t("\(activeRuns.count) 项运行中", "\(activeRuns.count) Running")
            card["tone"] = "accent"
            card["detail"] = "\(truncateLabel(running.scriptName, maxChars: 14)) · \(elapsed)"
            return card
        }
        card["value"] = locale.t("今日 \(snapshot.todayRunCount) 次", "\(snapshot.todayRunCount) Today")
        card["tone"] = "neutral"
        if let latest = config.logs.first {
            let status = latest.outcome.shortStatus(exitCode: latest.exitCode, durationSeconds: latest.durationSeconds, locale: locale)
            if latest.outcome.isError {
                card["badge"] = locale.t("最近失败", "Failed")
                card["badgeTone"] = "critical"
            }
            card["detail"] = "\(truncateLabel(latest.scriptName, maxChars: 12)) · \(status)"
        } else {
            card["detail"] = locale.t("点击「触发」立即执行", "Click Run to trigger")
        }
        return card
    }

    // MARK: - Popover & Page Rows

    private static func popoverScriptRow(
        _ script: CustomScriptTrigger,
        activeRun: ActiveScriptRunInfo?,
        globalPaused: Bool,
        hostSupportsFilePicker: Bool,
        homeDirectory: String,
        locale: TriggerLocale,
        now: Date,
        calendar: Calendar
    ) -> [String: Any] {
        var row: [String: Any] = [
            "id": "popover-script-\(script.id)",
            "symbol": script.symbolName,
            "title": script.displayName,
        ]

        if let activeRun {
            let elapsed = TriggerTimeHelper.formatDuration(max(0, now.timeIntervalSince(activeRun.startedAt)))
            row["subtitle"] = locale.t("\(activeRun.source.label(locale: locale)) · \(elapsed)", "\(activeRun.source.label(locale: locale)) · \(elapsed)")
            row["badge"] = locale.t("运行中", "Running")
            row["badgeTone"] = "accent"
            row["action"] = [
                "id": "stop-\(script.id)",
                "title": locale.t("停止", "Stop"),
                "systemImage": "stop.fill",
                "style": "destructive",
                "payload": ["scriptId": script.id],
            ]
        } else {
            var parts: [String] = []
            if script.schedule.isArmed {
                parts.append(globalPaused
                    ? locale.t("自动暂停", "Paused")
                    : script.schedule.summary(locale: locale, homeDirectory: homeDirectory, calendar: calendar))
            } else if script.targetKind.isFileBased {
                parts.append(TriggerPathHelper.parentFolderLabel(
                    for: script.scriptPath,
                    homeDirectory: homeDirectory,
                    locale: locale
                ))
            } else {
                parts.append(script.targetKind.shortLabel(locale: locale))
            }
            if let outcome = script.lastOutcome, outcome.isError {
                switch outcome {
                case .missingFile:
                    row["badge"] = locale.t("缺失", "Missing")
                    row["badgeTone"] = "critical"
                case .timedOut:
                    row["badge"] = locale.t("超时", "Timeout")
                    row["badgeTone"] = "warning"
                case .failed, .launchError:
                    row["badge"] = locale.t("失败", "Failed")
                    row["badgeTone"] = "critical"
                default:
                    row["badgeTone"] = "neutral"
                }
                if let lastAt = script.lastRunAt, outcome == .failed, let exitCode = script.lastExitCode {
                    let clock = TriggerTimeHelper.formatClockDate(lastAt, calendar: calendar)
                    parts.append("\(clock) \(outcome.shortStatus(exitCode: exitCode, durationSeconds: nil, locale: locale))")
                } else if let lastAt = script.lastRunAt {
                    parts.append(TriggerTimeHelper.formatClockDate(lastAt, calendar: calendar))
                }
            } else {
                if let lastAt = script.lastRunAt, let outcome = script.lastOutcome {
                    let clock = TriggerTimeHelper.formatClockDate(lastAt, calendar: calendar)
                    parts.append("\(clock) \(outcome.shortStatus(exitCode: script.lastExitCode, durationSeconds: script.lastDurationSeconds, locale: locale))")
                }
                row["badgeTone"] = "neutral"
            }
            row["subtitle"] = parts.joined(separator: " · ")

            if hostSupportsFilePicker && script.targetKind.isFileBased && script.lastOutcome == .missingFile {
                row["action"] = relinkFileAction(script, locale: locale)
            } else {
                row["action"] = runTriggerAction(script, homeDirectory: homeDirectory, locale: locale, compact: true)
            }
        }

        return row
    }

    private static func pageScriptGroupRows(
        _ script: CustomScriptTrigger,
        activeRun: ActiveScriptRunInfo?,
        nextDate: Date?,
        globalPaused: Bool,
        hostSupportsFilePicker: Bool,
        homeDirectory: String,
        locale: TriggerLocale,
        now: Date,
        calendar: Calendar
    ) -> [[String: Any]] {
        // Parent row (indentLevel: 0): Identity + Target + 1-Click Trigger / Stop
        var parentRow: [String: Any] = [
            "id": "script-parent-\(script.id)",
            "indentLevel": 0,
            "symbol": script.symbolName,
            "title": script.displayName,
            "subtitle": script.targetDescription(homeDirectory: homeDirectory),
        ]

        if let activeRun {
            let elapsed = TriggerTimeHelper.formatDuration(max(0, now.timeIntervalSince(activeRun.startedAt)))
            parentRow["badge"] = locale.t("运行中", "Running")
            parentRow["badgeTone"] = "accent"
            parentRow["value"] = elapsed
            parentRow["action"] = [
                "id": "stop-\(script.id)",
                "title": locale.t("停止", "Stop"),
                "systemImage": "stop.fill",
                "style": "destructive",
                "payload": ["scriptId": script.id],
            ]
        } else {
            if let lastAt = script.lastRunAt, let outcome = script.lastOutcome {
                let statusText = outcome.shortStatus(
                    exitCode: script.lastExitCode,
                    durationSeconds: script.lastDurationSeconds,
                    locale: locale
                )
                parentRow["secondaryValue"] = TriggerTimeHelper.formatMonthDayClock(lastAt, calendar: calendar)
                parentRow["value"] = statusText
                switch outcome {
                case .failed:
                    parentRow["badgeTone"] = "critical"
                    if script.lastExitCode != nil {
                        parentRow["badge"] = locale.t("失败", "Failed")
                    }
                case .timedOut:
                    parentRow["badgeTone"] = "warning"
                case .missingFile, .launchError:
                    parentRow["badgeTone"] = "critical"
                case .succeeded, .stopped, .missedDuringSleep, .skippedOverlap:
                    parentRow["badgeTone"] = "neutral"
                }
            } else {
                parentRow["value"] = locale.t("未运行", "Idle")
                parentRow["badgeTone"] = "neutral"
            }

            if hostSupportsFilePicker && script.targetKind.isFileBased && script.lastOutcome == .missingFile {
                parentRow["action"] = relinkFileAction(script, locale: locale)
            } else {
                parentRow["action"] = runTriggerAction(script, homeDirectory: homeDirectory, locale: locale, compact: false)
            }
        }

        // Child row 1 (indentLevel: 1): Trigger condition / schedule + next execution time
        let scheduleTitle: String = {
            let base = script.schedule.summary(locale: locale, homeDirectory: homeDirectory, calendar: calendar)
            if script.schedule.isArmed {
                if globalPaused {
                    return locale.t("\(base) · 全局已暂停", "\(base) · Paused")
                }
                if let nextDate {
                    let rel = TriggerTimeHelper.relativeDayLabel(for: nextDate, now: now, locale: locale, calendar: calendar)
                    let clock = TriggerTimeHelper.formatClockDate(nextDate, calendar: calendar)
                    return locale.t("\(base) · 下次 \(rel) \(clock)", "\(base) · Next \(rel) \(clock)")
                }
            }
            return base
        }()

        let scheduleSymbol: String = switch script.schedule.kind {
        case .onWake: "sun.horizon"
        case .onLaunch: "power"
        case .fileWatch: "eye"
        default: "clock"
        }

        var scheduleRow: [String: Any] = [
            "id": "script-schedule-\(script.id)",
            "indentLevel": 1,
            "symbol": scheduleSymbol,
            "title": scheduleTitle,
            "badgeTone": script.schedule.isArmed && !globalPaused ? "accent" : "neutral",
            "action": editScheduleAction(script, locale: locale, calendar: calendar),
        ]
        if let output = script.lastOutputSummary, !output.isEmpty {
            scheduleRow["subtitle"] = locale.t("最近输出：\(output)", "Last output: \(output)")
        }

        // Child row 2 (indentLevel: 1): Execution metadata + Edit / Pin / Remove
        var metaParts: [String] = [script.targetKind.shortLabel(locale: locale)]
        switch script.targetKind {
        case .script:
            metaParts.append(script.runMode.shortLabel(locale: locale))
            if (script.runMode == .terminal || script.runMode == .systemOpen), !script.openWithApp.isEmpty {
                metaParts.append(shortAppLabel(script.openWithApp))
            }
            if !script.customWorkingDirectory.isEmpty {
                metaParts.append(locale.t("指定目录", "Custom dir"))
            }
            if !script.customEnvironment.isEmpty {
                metaParts.append(locale.t("环境变量", "Env"))
            }
            if script.runMode != .terminal && script.runMode != .systemOpen && script.timeoutSeconds != CustomScriptTrigger.defaultTimeoutSeconds {
                metaParts.append(locale.t("超时 \(TriggerTimeHelper.formatTimeout(seconds: script.timeoutSeconds, locale: locale))", "Timeout \(TriggerTimeHelper.formatTimeout(seconds: script.timeoutSeconds, locale: locale))"))
            }
        case .application:
            metaParts.append(script.appLaunchMode.shortLabel(locale: locale))
        case .shellCommand:
            metaParts.append(script.runMode == .auto ? "Zsh" : script.runMode.shortLabel(locale: locale))
            if script.runMode == .terminal, !script.openWithApp.isEmpty {
                metaParts.append(shortAppLabel(script.openWithApp))
            }
            if !script.customWorkingDirectory.isEmpty {
                metaParts.append(locale.t("指定目录", "Custom dir"))
            }
            if !script.customEnvironment.isEmpty {
                metaParts.append(locale.t("环境变量", "Env"))
            }
            if script.runMode != .terminal && script.timeoutSeconds != CustomScriptTrigger.defaultTimeoutSeconds {
                metaParts.append(locale.t("超时 \(TriggerTimeHelper.formatTimeout(seconds: script.timeoutSeconds, locale: locale))", "Timeout \(TriggerTimeHelper.formatTimeout(seconds: script.timeoutSeconds, locale: locale))"))
            }
        case .openItem:
            metaParts.append(script.openItemMode.shortLabel(locale: locale))
            if script.openItemMode == .openDefault, !script.openWithApp.isEmpty {
                metaParts.append(shortAppLabel(script.openWithApp))
            }
        case .url:
            if !script.openWithApp.isEmpty {
                metaParts.append(shortAppLabel(script.openWithApp))
            }
        case .shortcut:
            break
        }
        if script.confirmBeforeRun {
            metaParts.append(locale.t("需确认", "Confirm"))
        }
        metaParts.append(script.showInMenuBar ? locale.t("菜单栏", "Menu bar") : locale.t("仅主窗口", "Main only"))
        if !script.arguments.isEmpty && (script.targetKind == .script || script.targetKind == .application) {
            metaParts.append(locale.t("参数：\(truncateLabel(script.arguments, maxChars: 24))", "Args: \(truncateLabel(script.arguments, maxChars: 24))"))
        }

        let detailsRow: [String: Any] = [
            "id": "script-edit-\(script.id)",
            "indentLevel": 1,
            "symbol": "slider.horizontal.3",
            "title": metaParts.joined(separator: " · "),
            "badgeTone": "neutral",
            "action": editScriptAction(script, hostSupportsFilePicker: hostSupportsFilePicker, locale: locale),
        ]

        return [parentRow, scheduleRow, detailsRow]
    }

    private static func logRow(
        _ entry: TriggerExecutionLogEntry,
        locale: TriggerLocale,
        calendar: Calendar
    ) -> [String: Any] {
        let symbol: String
        let tone: String
        var badge: String?
        switch entry.outcome {
        case .succeeded:
            symbol = "checkmark.circle"
            tone = "neutral"
        case .failed:
            symbol = "xmark.circle"
            tone = "critical"
            if entry.exitCode != nil {
                badge = locale.t("失败", "Failed")
            }
        case .missingFile, .launchError:
            symbol = "xmark.circle"
            tone = "critical"
        case .timedOut:
            symbol = "clock.badge.exclamationmark"
            tone = "warning"
        case .stopped:
            symbol = "stop.circle"
            tone = "neutral"
        case .missedDuringSleep, .skippedOverlap:
            symbol = "forward.end"
            tone = "neutral"
        }

        var row: [String: Any] = [
            "id": "log-\(entry.id)",
            "symbol": symbol,
            "title": "\(entry.scriptName) · \(entry.source.label(locale: locale))",
            "secondaryValue": TriggerTimeHelper.formatMonthDayClock(entry.timestamp, calendar: calendar),
            "value": entry.outcome.shortStatus(exitCode: entry.exitCode, durationSeconds: entry.durationSeconds, locale: locale),
            "badgeTone": tone,
        ]
        if let badge {
            row["badge"] = badge
        }
        if let output = entry.outputSummary, !output.isEmpty {
            row["subtitle"] = output
        }
        if let detail = entry.outputDetail, !detail.isEmpty, (detail.contains("\n") || detail != entry.outputSummary || entry.outcome.isError) {
            row["action"] = [
                "id": "inspect-log-\(entry.id)",
                "title": locale.t("输出", "Output"),
                "style": "quiet",
                "payload": ["logId": entry.id],
            ]
        }
        return row
    }

    private static func runTriggerAction(
        _ script: CustomScriptTrigger,
        homeDirectory: String,
        locale: TriggerLocale,
        compact: Bool
    ) -> [String: Any] {
        var action: [String: Any] = [
            "id": "run-\(script.id)",
            "title": actionTitleForRun(script, locale: locale, compact: compact),
            "systemImage": "play.fill",
            "style": "secondary",
            "payload": ["scriptId": script.id],
        ]
        if script.confirmBeforeRun {
            action["form"] = [
                "title": locale.t("确认执行 · \(script.displayName)", "Confirm Run · \(script.displayName)"),
                "subtitle": script.targetDescription(homeDirectory: homeDirectory),
                "submitTitle": actionTitleForRun(script, locale: locale, compact: true),
                "fields": [
                    [
                        "key": "confirmed",
                        "label": locale.t("确认立即执行此触发项", "Confirm running this trigger now"),
                        "kind": "toggle",
                        "defaultValue": true,
                    ],
                ],
            ]
        }
        return action
    }

    private static func actionTitleForRun(_ script: CustomScriptTrigger, locale: TriggerLocale, compact: Bool) -> String {
        switch script.targetKind {
        case .application:
            return locale.t("启动", "Launch")
        case .openItem:
            return script.openItemMode == .revealInFinder ? locale.t("显示", "Reveal") : locale.t("打开", "Open")
        case .url:
            return locale.t("打开", "Open")
        case .script:
            if script.runMode == .systemOpen {
                return locale.t("打开", "Open")
            }
            if script.runMode == .terminal && !compact {
                return locale.t("终端运行", "Terminal")
            }
            return locale.t("运行", "Run")
        case .shellCommand:
            if script.runMode == .terminal && !compact {
                return locale.t("终端运行", "Terminal")
            }
            return locale.t("运行", "Run")
        case .shortcut:
            return locale.t("运行", "Run")
        }
    }

    private static func shortAppLabel(_ app: String) -> String {
        let last = URL(fileURLWithPath: app).lastPathComponent
        if last.lowercased().hasSuffix(".app") && last.count > 4 {
            return String(last.dropLast(4))
        }
        return last.isEmpty ? app : last
    }

    // MARK: - Declarative Actions & Forms

    private static func importFilesAction(
        locale: TriggerLocale,
        style: String,
        shortTitle: Bool = false
    ) -> [String: Any] {
        [
            "id": "import-files",
            "title": shortTitle
                ? locale.t("添加", "Add")
                : locale.t("选择文件 / 应用", "Pick Files / Apps…"),
            "systemImage": "folder.badge.plus",
            "style": style,
            "filePicker": [
                "title": locale.t("选择脚本、.app 应用或任意文件（可多选）", "Choose Scripts, .app Apps, or Files"),
                "prompt": locale.t("打开", "Open"),
                "allowsMultipleSelection": true,
                "canChooseDirectories": false,
            ],
        ]
    }

    private static func relinkFileAction(
        _ script: CustomScriptTrigger,
        locale: TriggerLocale
    ) -> [String: Any] {
        [
            "id": "relink-\(script.id)",
            "title": locale.t("重新选择", "Relink…"),
            "systemImage": "folder",
            "style": "secondary",
            "payload": ["scriptId": script.id],
            "filePicker": [
                "title": locale.t("重新定位 · \(script.displayName)", "Relink · \(script.displayName)"),
                "prompt": locale.t("打开", "Open"),
                "allowsMultipleSelection": false,
                "canChooseDirectories": script.targetKind == .openItem,
            ],
        ]
    }

    private static func newTriggerAction(
        hostSupportsFilePicker: Bool,
        locale: TriggerLocale,
        style: String,
        compactForm: Bool = false
    ) -> [String: Any] {
        [
            "id": "add-script",
            "title": locale.t("新建触发", "New Trigger"),
            "systemImage": "plus",
            "style": style,
            "form": newTriggerFormSpec(hostSupportsFilePicker: hostSupportsFilePicker, locale: locale, compactForm: compactForm),
        ]
    }

    private static func editScriptAction(
        _ script: CustomScriptTrigger,
        hostSupportsFilePicker: Bool,
        locale: TriggerLocale
    ) -> [String: Any] {
        [
            "id": "edit-script-\(script.id)",
            "title": locale.t("编辑", "Edit"),
            "style": "quiet",
            "payload": ["scriptId": script.id],
            "form": editTriggerFormSpec(existing: script, hostSupportsFilePicker: hostSupportsFilePicker, locale: locale),
        ]
    }

    private static func editScheduleAction(
        _ script: CustomScriptTrigger,
        locale: TriggerLocale,
        calendar: Calendar,
        conditional: Bool = false
    ) -> [String: Any] {
        let kindChoices: [[String: Any]] = TriggerScheduleKind.allCases.map { kind in
            [
                "value": kind.rawValue,
                "label": kind.title(locale: locale),
            ]
        }

        let defaultTime: String = {
            if script.schedule.kind == .once, let onceAt = script.schedule.onceAt {
                return TriggerTimeHelper.formatFullDateTime(onceAt, calendar: calendar)
            }
            return script.schedule.timeMinutes.map(TriggerTimeHelper.formatClockMinutes) ?? "09:00"
        }()

        let defaultRule: String = {
            switch script.schedule.kind {
            case .interval:
                return script.schedule.intervalMinutes.map { "\($0)m" } ?? "30m"
            case .weekly:
                return script.schedule.weekdays.isEmpty
                    ? "1,3,5"
                    : script.schedule.weekdays.map(String.init).joined(separator: ",")
            case .monthly:
                return TriggerMonthDays.formatInput(script.schedule.monthDays, locale: locale)
            case .cron:
                return script.schedule.cronExpression ?? "0 9 * * 1-5"
            default:
                return ""
            }
        }()

        var fields: [[String: Any]] = [
            [
                "key": "scheduleKind",
                "label": locale.t("触发条件", "Trigger Condition"),
                "kind": "choice",
                "defaultValue": script.schedule.kind.rawValue,
                "choices": kindChoices,
            ],
            [
                "key": "scheduleTime",
                "label": locale.t("触发时刻（每天 / 工作日 / 每周 / 每月 / 一次性）", "Time (Daily / Weekdays / Weekly / Monthly / One-Time)"),
                "kind": "text",
                "placeholder": locale.t("09:00 或 2026-12-09 18:30", "09:00 or 2026-12-09 18:30"),
                "defaultValue": defaultTime,
                "required": false,
            ],
            [
                "key": "scheduleRule",
                "label": locale.t("周期规则（间隔 / 星期 / 每月日期 / Cron）", "Rule (Interval / Weekdays / Month Days / Cron)"),
                "kind": "text",
                "placeholder": locale.t("30m、1,3,5、1,15,月末 或 */15 9-18 * * 1-5", "30m, 1,3,5, 1,15,last, or */15 9-18 * * 1-5"),
                "defaultValue": defaultRule,
                "required": false,
            ],
            [
                "key": "watchPath",
                "label": locale.t("监听路径（仅文件/目录变更生效）", "Watch Path (File / Folder Change only)"),
                "kind": "text",
                "placeholder": "~/Downloads",
                "defaultValue": script.schedule.watchPath ?? "",
                "required": false,
            ],
            [
                "key": "scheduleEnabled",
                "label": locale.t("启用自动触发", "Enable Automation"),
                "kind": "toggle",
                "defaultValue": script.schedule.enabled,
            ],
        ]

        if conditional {
            let conditions: [String: (String, [TriggerScheduleKind])] = [
                "scheduleTime": (locale.t("执行时间","Run at"), [.daily,.workdays,.weekly,.monthly,.once]),
                "scheduleRule": (locale.t("周期规则","Recurrence rule"), [.interval,.weekly,.monthly,.cron]),
                "watchPath": (locale.t("监听路径","Watch path"), [.fileWatch]),
                "scheduleEnabled": (locale.t("启用自动触发","Enable Automation"), TriggerScheduleKind.allCases.filter { $0 != .manual })
            ]
            for i in fields.indices {
                guard let key = fields[i]["key"] as? String, let (label,kinds) = conditions[key] else { continue }
                fields[i]["visibleWhen"] = ["scheduleKind": kinds.map(\.rawValue)]
                fields[i]["label"] = label
            }
        }

        return [
            "id": "edit-schedule-\(script.id)",
            "title": locale.t("条件", "Rule"),
            "style": "quiet",
            "payload": ["scriptId": script.id],
            "form": [
                "title": locale.t("触发条件 · \(script.displayName)", "Condition · \(script.displayName)"),
                "subtitle": locale.t("按定时、Cron、唤醒、启动或文件变更自动执行。", "Automate by schedule, cron, wake, launch, or file changes."),
                "submitTitle": locale.t("保存", "Save"),
                "fields": fields,
            ],
        ]
    }

    private static func newTriggerFormSpec(
        hostSupportsFilePicker: Bool,
        locale: TriggerLocale,
        compactForm: Bool
    ) -> [String: Any] {
        let kindChoices: [[String: Any]] = TriggerTargetKind.allCases.map { kind in
            ["value": kind.rawValue, "label": kind.title(locale: locale)]
        }
        let runModeChoices: [[String: Any]] = ScriptRunMode.allCases.map { mode in
            ["value": mode.rawValue, "label": mode.title(locale: locale)]
        }

        let defaultKind = hostSupportsFilePicker ? TriggerTargetKind.shellCommand.rawValue : TriggerTargetKind.script.rawValue

        let fields: [[String: Any]] = [
            [
                "key": "targetKind",
                "label": locale.t("触发类型", "Trigger Type"),
                "kind": "choice",
                "defaultValue": defaultKind,
                "choices": kindChoices,
            ],
            [
                "key": "name",
                "label": locale.t("显示名称（留空自动生成）", "Display Name (optional)"),
                "kind": "text",
                "placeholder": locale.t("例如：启动 Notion、同步代码", "e.g. Launch Notion, Sync Notes"),
                "defaultValue": "",
                "required": false,
            ],
            [
                "key": "commandOrURL",
                "label": locale.t("命令 / 网址 / 快捷指令名", "Command / URL / Shortcut Name"),
                "kind": "multiline",
                "placeholder": locale.t("Shell 命令、https://...、obsidian://... 或快捷指令名", "Shell command, https://..., obsidian://..., or Shortcut name"),
                "defaultValue": "",
                "required": false,
            ],
            [
                "key": "scriptPath",
                "label": locale.t("本地路径（脚本 / .app / 文件或文件夹）", "Local Path (Script / .app / File or Folder)"),
                "kind": hostSupportsFilePicker ? "file" : "text",
                "placeholder": locale.t("/Applications/App.app 或 ~/Documents/run.sh", "/Applications/App.app or ~/Documents/run.sh"),
                "defaultValue": "",
                "required": false,
            ],
            [
                "key": "runMode",
                "label": locale.t("执行方式（脚本 / Shell 命令生效）", "Execution Mode (Script / Shell Command)"),
                "kind": "choice",
                "defaultValue": ScriptRunMode.auto.rawValue,
                "choices": runModeChoices,
            ],
            [
                "key": "arguments",
                "label": locale.t("启动参数（选填，脚本 / .app 生效）", "Arguments (optional, Script / .app)"),
                "kind": "text",
                "placeholder": "--dry-run",
                "defaultValue": "",
                "required": false,
            ],
            [
                "key": "timeoutSeconds",
                "label": locale.t("超时时间（0 不限时，默认 300s）", "Timeout (0 = no limit, default 300s)"),
                "kind": "text",
                "placeholder": "300",
                "defaultValue": "",
                "required": false,
            ],
            [
                "key": "showInMenuBar",
                "label": locale.t("显示在菜单栏一键触发列表", "Show in Menu Bar Quick List"),
                "kind": "toggle",
                "defaultValue": true,
            ],
        ]

        if compactForm {
            let targets = ["commandOrURL": ["shellCommand", "url", "shortcut"], "scriptPath": ["script", "application", "openItem"],
                           "runMode": ["script", "shellCommand"], "arguments": ["script", "application"],
                           "timeoutSeconds": ["script", "shellCommand"]]
            var streamlined = [[String:Any]]()
            for var field in fields {
                guard let key = field["key"] as? String else { continue }
                if key == "runMode" {
                    streamlined.append(["key":"moreOptions", "label":locale.t("更多选项","More options"),
                                         "kind":"toggle", "defaultValue":false])
                }
                var conditions = [String:[String]]()
                if let kinds = targets[key] { conditions["targetKind"] = kinds }
                if ["runMode","arguments","timeoutSeconds","showInMenuBar"].contains(key) {
                    conditions["moreOptions"] = ["true"]
                }
                if !conditions.isEmpty { field["visibleWhen"] = conditions }
                switch key {
                case "name": field["label"] = locale.t("名称","Name")
                case "scriptPath": field["label"] = locale.t("本地路径","Local path")
                case "runMode": field["label"] = locale.t("执行方式","Execution mode")
                case "arguments": field["label"] = locale.t("启动参数","Arguments")
                default: break
                }
                streamlined.append(field)
            }
            return ["title":locale.t("新建触发","New trigger"), "submitTitle":locale.t("创建","Create"),
                    "fields":streamlined]
        }
        return [
            "title": locale.t("新建触发项", "New Trigger"),
            "subtitle": locale.t(
                "支持 .app 应用、本地脚本、文件/文件夹、Shell 命令、网址与 Apple 快捷指令。",
                "Supports .app bundles, scripts, files/folders, shell commands, URLs, and Apple Shortcuts."
            ),
            "submitTitle": locale.t("创建", "Create"),
            "fields": fields,
        ]
    }

    private static func editTriggerFormSpec(
        existing: CustomScriptTrigger,
        hostSupportsFilePicker: Bool,
        locale: TriggerLocale
    ) -> [String: Any] {
        var fields: [[String: Any]] = []

        switch existing.targetKind {
        case .application:
            let launchChoices: [[String: Any]] = AppLaunchMode.allCases.map {
                ["value": $0.rawValue, "label": $0.title(locale: locale)]
            }
            fields = [
                [
                    "key": "scriptPath",
                    "label": locale.t("应用包路径（.app）", "Application (.app)"),
                    "kind": hostSupportsFilePicker ? "file" : "text",
                    "placeholder": "/Applications/Notion.app",
                    "defaultValue": existing.scriptPath,
                    "required": true,
                ],
                [
                    "key": "name",
                    "label": locale.t("显示名称（留空用应用名）", "Display Name (optional)"),
                    "kind": "text",
                    "placeholder": existing.displayName,
                    "defaultValue": existing.name,
                    "required": false,
                ],
                [
                    "key": "appLaunchMode",
                    "label": locale.t("启动方式", "Launch Behavior"),
                    "kind": "choice",
                    "defaultValue": existing.appLaunchMode.rawValue,
                    "choices": launchChoices,
                ],
                [
                    "key": "arguments",
                    "label": locale.t("启动参数（--args，选填）", "Arguments (--args, optional)"),
                    "kind": "text",
                    "placeholder": "",
                    "defaultValue": existing.arguments,
                    "required": false,
                ],
            ]

        case .openItem:
            let openModeChoices: [[String: Any]] = OpenItemMode.allCases.map {
                ["value": $0.rawValue, "label": $0.title(locale: locale)]
            }
            fields = [
                [
                    "key": "scriptPath",
                    "label": locale.t("文件或文件夹路径", "File or Folder Path"),
                    "kind": "text",
                    "placeholder": "~/Documents",
                    "defaultValue": existing.scriptPath,
                    "required": true,
                ],
                [
                    "key": "name",
                    "label": locale.t("显示名称", "Display Name (optional)"),
                    "kind": "text",
                    "placeholder": existing.displayName,
                    "defaultValue": existing.name,
                    "required": false,
                ],
                [
                    "key": "openItemMode",
                    "label": locale.t("打开方式", "Open Action"),
                    "kind": "choice",
                    "defaultValue": existing.openItemMode.rawValue,
                    "choices": openModeChoices,
                ],
                [
                    "key": "openWithApp",
                    "label": locale.t("指定打开应用（选填，留空用系统默认）", "Open With App (optional, blank = default)"),
                    "kind": "text",
                    "placeholder": locale.t("如 Cursor、Visual Studio Code、Typora", "e.g. Cursor, Visual Studio Code, Typora"),
                    "defaultValue": existing.openWithApp,
                    "required": false,
                ],
            ]

        case .url:
            fields = [
                [
                    "key": "commandOrURL",
                    "label": locale.t("网址 / URL Scheme", "URL / Scheme"),
                    "kind": "text",
                    "placeholder": "https://example.com",
                    "defaultValue": existing.commandOrURL,
                    "required": true,
                ],
                [
                    "key": "name",
                    "label": locale.t("显示名称", "Display Name (optional)"),
                    "kind": "text",
                    "placeholder": existing.displayName,
                    "defaultValue": existing.name,
                    "required": false,
                ],
                [
                    "key": "openWithApp",
                    "label": locale.t("指定浏览器 / 应用（选填）", "Open With Browser / App (optional)"),
                    "kind": "text",
                    "placeholder": locale.t("如 Google Chrome、Safari、Arc", "e.g. Google Chrome, Safari, Arc"),
                    "defaultValue": existing.openWithApp,
                    "required": false,
                ],
            ]

        case .shortcut:
            fields = [
                [
                    "key": "commandOrURL",
                    "label": locale.t("Apple 快捷指令名称", "Apple Shortcut Name"),
                    "kind": "text",
                    "placeholder": locale.t("填写快捷指令精确名称", "Exact shortcut name"),
                    "defaultValue": existing.commandOrURL,
                    "required": true,
                ],
                [
                    "key": "name",
                    "label": locale.t("显示名称（选填）", "Display Name (optional)"),
                    "kind": "text",
                    "placeholder": existing.displayName,
                    "defaultValue": existing.name,
                    "required": false,
                ],
                [
                    "key": "timeoutSeconds",
                    "label": locale.t("超时时间（0 不限时）", "Timeout (0 = no limit)"),
                    "kind": "text",
                    "placeholder": "300",
                    "defaultValue": "\(existing.timeoutSeconds)",
                    "required": false,
                ],
            ]

        case .shellCommand:
            let shellChoices: [[String: Any]] = ScriptRunMode.shellCommandChoices.map {
                ["value": $0.rawValue, "label": $0.title(locale: locale)]
            }
            fields = [
                [
                    "key": "commandOrURL",
                    "label": locale.t("命令内容", "Command"),
                    "kind": "multiline",
                    "placeholder": "echo 'hello'",
                    "defaultValue": existing.commandOrURL,
                    "required": true,
                ],
                [
                    "key": "name",
                    "label": locale.t("显示名称", "Display Name (optional)"),
                    "kind": "text",
                    "placeholder": existing.displayName,
                    "defaultValue": existing.name,
                    "required": false,
                ],
                [
                    "key": "runMode",
                    "label": locale.t("执行方式", "Execution Mode"),
                    "kind": "choice",
                    "defaultValue": existing.runMode.rawValue,
                    "choices": shellChoices,
                ],
                [
                    "key": "customWorkingDirectory",
                    "label": locale.t("工作目录（留空为主目录 ~）", "Working Directory (blank = ~)"),
                    "kind": "text",
                    "placeholder": "~/Desktop/work",
                    "defaultValue": existing.customWorkingDirectory,
                    "required": false,
                ],
                [
                    "key": "customEnvironment",
                    "label": locale.t("附加环境变量（每行 KEY=VALUE，勿存密钥）", "Extra Env Vars (KEY=VALUE per line, non-secret)"),
                    "kind": "multiline",
                    "placeholder": "NODE_ENV=production",
                    "defaultValue": existing.customEnvironment,
                    "required": false,
                ],
                [
                    "key": "openWithApp",
                    "label": locale.t("指定终端应用（仅终端模式生效，留空用 Terminal）", "Terminal App (Terminal mode only, blank = Terminal)"),
                    "kind": "text",
                    "placeholder": "iTerm",
                    "defaultValue": existing.openWithApp,
                    "required": false,
                ],
                [
                    "key": "timeoutSeconds",
                    "label": locale.t("超时时间（0 不限时）", "Timeout (0 = no limit)"),
                    "kind": "text",
                    "placeholder": "300",
                    "defaultValue": "\(existing.timeoutSeconds)",
                    "required": false,
                ],
            ]

        case .script:
            let runModeChoices: [[String: Any]] = ScriptRunMode.allCases.map {
                ["value": $0.rawValue, "label": $0.title(locale: locale)]
            }
            let effectiveCwd = existing.customWorkingDirectory.isEmpty
                ? (existing.workingDirectoryMode == .home ? "~" : "")
                : existing.customWorkingDirectory
            fields = [
                [
                    "key": "scriptPath",
                    "label": locale.t("脚本文件", "Script File"),
                    "kind": hostSupportsFilePicker ? "file" : "text",
                    "placeholder": "~/Documents/backup.sh",
                    "defaultValue": existing.scriptPath,
                    "required": true,
                ],
                [
                    "key": "name",
                    "label": locale.t("显示名称（留空用文件名）", "Display Name (optional)"),
                    "kind": "text",
                    "placeholder": existing.displayName,
                    "defaultValue": existing.name,
                    "required": false,
                ],
                [
                    "key": "runMode",
                    "label": locale.t("执行方式", "Execution Mode"),
                    "kind": "choice",
                    "defaultValue": existing.runMode.rawValue,
                    "choices": runModeChoices,
                ],
                [
                    "key": "arguments",
                    "label": locale.t("启动参数（选填）", "Arguments (optional)"),
                    "kind": "text",
                    "placeholder": "--dry-run",
                    "defaultValue": existing.arguments,
                    "required": false,
                ],
                [
                    "key": "customWorkingDirectory",
                    "label": locale.t("工作目录（留空用脚本目录，支持 ~ 或路径）", "Working Directory (blank = script folder, ~ or path)"),
                    "kind": "text",
                    "placeholder": "~/Desktop/work",
                    "defaultValue": effectiveCwd,
                    "required": false,
                ],
                [
                    "key": "customEnvironment",
                    "label": locale.t("附加环境变量（每行 KEY=VALUE，勿存密钥）", "Extra Env Vars (KEY=VALUE per line, non-secret)"),
                    "kind": "multiline",
                    "placeholder": "NODE_ENV=production",
                    "defaultValue": existing.customEnvironment,
                    "required": false,
                ],
                [
                    "key": "openWithApp",
                    "label": locale.t("指定终端 / 应用（终端或打开模式生效，选填）", "Terminal / App (Terminal or Open mode, optional)"),
                    "kind": "text",
                    "placeholder": "iTerm",
                    "defaultValue": existing.openWithApp,
                    "required": false,
                ],
                [
                    "key": "timeoutSeconds",
                    "label": locale.t("超时时间（0 不限时）", "Timeout (0 = no limit)"),
                    "kind": "text",
                    "placeholder": "300",
                    "defaultValue": "\(existing.timeoutSeconds)",
                    "required": false,
                ],
            ]
        }

        // Common tail toggles (Confirm Before Run, Menu Bar pin, Move to Top, Safe Remove)
        fields.append([
            "key": "confirmBeforeRun",
            "label": locale.t("手动触发前二次确认（防误触）", "Confirm Before Manual Run"),
            "kind": "toggle",
            "defaultValue": existing.confirmBeforeRun,
        ])
        fields.append([
            "key": "showInMenuBar",
            "label": locale.t("显示在菜单栏一键触发列表", "Show in Menu Bar Quick List"),
            "kind": "toggle",
            "defaultValue": existing.showInMenuBar,
        ])
        fields.append([
            "key": "moveToTop",
            "label": locale.t("置顶到列表首位", "Move to Top of List"),
            "kind": "toggle",
            "defaultValue": false,
        ])
        fields.append([
            "key": "removeScript",
            "label": locale.t("移出触发列表（不删除原文件）", "Remove from List (keeps disk file)"),
            "kind": "toggle",
            "defaultValue": false,
        ])

        return [
            "title": locale.t("编辑 · \(existing.displayName)", "Edit · \(existing.displayName)"),
            "subtitle": locale.t("修改配置或移出列表，原文件保留在磁盘。", "Update settings or remove; original files remain on disk."),
            "submitTitle": locale.t("保存", "Save"),
            "fields": fields,
        ]
    }

    // MARK: - Helpers

    private static func latestRecentFailure(in logs: [TriggerExecutionLogEntry], now: Date) -> TriggerExecutionLogEntry? {
        guard let latest = logs.first,
              latest.outcome.isError,
              now.timeIntervalSince(latest.timestamp) <= 600 else {
            return nil
        }
        return latest
    }

    private static func truncateLabel(_ value: String, maxChars: Int) -> String {
        guard value.count > maxChars else { return value }
        return String(value.prefix(max(1, maxChars - 1))) + "…"
    }
}

extension TriggerPresenter {
    private typealias Wire = [String:Any]

    private static func impact(_ entry: CustomScriptTrigger, locale l:TriggerLocale) -> String {
        switch entry.targetKind {
        case .application: l.t("将打开这个应用。","Opens this app.")
        case .openItem: l.t("将打开所选项目。","Opens the selected item.")
        case .url: l.t("将打开已保存的链接。","Opens the saved link.")
        case .shellCommand: l.t("将执行命令，可能更改文件。","Runs a command that may change files.")
        case .shortcut: l.t("将运行快捷指令，可能更改文件。","Runs a shortcut that may change files.")
        case .script: l.t("将运行脚本，可能更改文件。","Runs a script that may change files.")
        }
    }

    private static func taskEditor(_ entry:CustomScriptTrigger?, locale l:TriggerLocale,
                                   paused: Bool, modern: Bool, command: String? = nil) -> Wire {
        let t = l.t
        let title = entry == nil ? t("新建触发","New trigger") : t("修改触发","Edit trigger")
        var choices = [
            ["value":"manual","label":t("仅手动触发","Manual only")],
            ["value":"daily","label":t("每天","Every day")],
            ["value":"workdays","label":t("周一至周五","Mon–Fri")],
        ]
        if let schedule = entry?.schedule, ![.manual,.daily,.workdays].contains(schedule.kind) {
            choices.append(["value":schedule.kind.rawValue,"label":t("保留原计划","Keep existing schedule")])
        }
        var fields = [Wire]()
        if entry == nil || entry?.scriptPath.isEmpty == false {
            fields.append(["key":"scriptPath","kind":"file","label":t("操作","Action"),
                           "defaultValue":entry?.scriptPath ?? "","required":true])
        }
        fields.append(["key":"frequency","kind":"choice","label":t("触发条件","When"),
                       "choices":choices,"defaultValue":entry?.schedule.kind.rawValue ?? "manual"])
        var clock: Wire = ["key":"time","kind":"text","label":t("执行时间","Time"),
                           "defaultValue":entry?.schedule.timeMinutes.map(TriggerTimeHelper.formatClockMinutes) ?? "09:15",
                           "required":true,"visibleWhen":["frequency":["daily","workdays"]]]
        if entry == nil || entry?.schedule.kind == .manual { clock["submitWhenVisible"] = t("保存并启用","Save and enable") }
        if paused {
            clock["notice"] = t("保存后仍暂停。","This schedule will stay paused.")
        } else if entry?.scriptPath.isEmpty == true, let entry {
            clock["notice"] = impact(entry,locale:l)
        } else {
            clock["notice"] = t("将按时打开所选项目，脚本可能更改文件。","Opens the selected item on schedule. Scripts may change files.")
            if modern {
                let script = t("将按时运行脚本，可能更改文件。","Runs the script on schedule. It may change files.")
                let file = t("将按时打开所选文件。","Opens the selected file on schedule.")
                var notices = ["app":t("将按时打开所选应用。","Opens the app on schedule.")]
                for ext in ["sh","zsh","bash","py","js","command","scpt","workflow","swift","applescript"] { notices[ext] = script }
                for ext in ["md","txt","pdf","rtf","docx","csv","png","jpg","pages","numbers","xlsx"] { notices[ext] = file }
                clock["fileNotices"] = notices
            }
        }
        fields.append(clock)
        var form: Wire = ["title":title,"fields":fields,"submitTitle":t("保存","Save")]
        var result: Wire = ["id":"save-task","title":entry == nil ? title : t("修改","Edit"),
                            "systemImage":entry == nil ? "plus" : "pencil","style":entry == nil ? "primary" : "quiet"]
        if let entry {
            form["removal"] = ["id":"remove-task","title":t("删除","Delete")]
            var payload = ["scriptId":entry.id]
            payload["revision"] = command
            result["payload"] = payload
            if entry.scriptPath.isEmpty { form["subtitle"] = entry.displayName }
        }
        result["form"] = form
        return result
    }

    private static func taskDocument(_ config:CustomTriggersConfig,active:[String:ActiveScriptRunInfo],
                                     banner:TriggerStatusBanner?,locale l:TriggerLocale,calendar:Calendar,now:Date,mini:Bool,
                                     commandIDs:[String:String]?) -> Wire {
        let t = l.t
        let modern = commandIDs != nil
        var create = taskEditor(nil,locale:l,paused:false,modern:modern)
        if mini && modern { create["openInWindow"] = true }
        var doc: Wire = ["title": t("自定义触发","Custom Triggers")]
        var blocks = [Wire]()
        if let banner {
            let action = ["id":banner.actionID ?? "dismiss-banner","title":banner.actionTitle ?? t("关闭","Close"),"style":"quiet"]
            blocks.append(["type":"callout","id":"task-notice","title":banner.title,"message":banner.message,"tone":banner.tone,"action":action])
        }
        let visible = config.scripts.filter { !mini || $0.showInMenuBar || active[$0.id] != nil }
        if visible.isEmpty {
            if config.scripts.isEmpty {
                blocks.append(["type":"empty","id":"empty","title":t("还没有触发任务","No triggers yet"),"message":"","systemImage":"bolt","action":create])
            } else {
                blocks.append(["type":"empty","id":"empty","title":t("没有菜单栏任务","No menu bar tasks"),"message":"","systemImage":"bolt"])
            }
        } else {
            var rows = [Wire]()
            for task in visible {
                let name = task.displayName
                var payload: Wire = ["scriptId":task.id]
                payload["revision"] = commandIDs?[task.id]
                let armed = !config.globalPaused && task.schedule.isArmed
                var item: Wire = ["id":task.id,"title":name,"systemImage":task.symbolName]
                var actions = [Wire]()
                let rule = task.schedule
                let clock = rule.timeMinutes.map(TriggerTimeHelper.formatClockMinutes) ?? "—"
                let when: String = switch rule.kind {
                case .manual: t("仅手动触发","Manual only")
                case .daily: t("每天 ","Every day ") + clock
                case .workdays: (modern ? t("周一至周五 ","Mon–Fri ") : t("工作日 ","Weekdays ")) + clock
                default: rule.summary(locale:l,calendar:calendar)
                }
                item["subtitle"] = (armed || rule.kind == .manual ? "" : t("已暂停 · ","Paused · ")) + when
                if let execution = active[task.id] {
                    item["detail"] = execution.stopping ? t("停止中","Stopping") : t("运行中","Running")
                    if !execution.stopping {
                        payload["runId"] = execution.runID
                        actions.append(["id":"stop-"+task.id,"title":t("停止","Stop"),"systemImage":"stop.fill",
                                        "style":"secondary","payload":payload])
                    }
                } else {
                    let failed = task.lastOutcome?.isError == true
                    let run = failed ? t("重试","Retry") : t("运行","Run")
                    var button: Wire = ["id":"run-"+task.id,"title":run,"systemImage":"play.fill","style":"secondary","payload":payload]
                    if task.needsRunConsent {
                        button["form"] = ["title":t("\(run)「\(name)」？","\(run) \(name)?"),
                            "subtitle":impact(task,locale:l),"submitTitle":run,"fields":[Wire]()] as Wire
                    }
                    actions.append(button)
                    if let outcome = task.lastOutcome {
                        let today = task.lastRunAt.map { calendar.isDate($0,inSameDayAs:now) } ?? false
                        let stamp = task.lastRunAt.map {
                            (today ? TriggerTimeHelper.formatClockDate($0,calendar:calendar)
                                   : TriggerTimeHelper.formatMonthDayClock($0,calendar:calendar)) + " "
                        } ?? ""
                        let message = failed ? t("未完成","Not completed") :
                            outcome == .succeeded ? t("已完成","Completed") : outcome.shortStatus(exitCode:task.lastExitCode,durationSeconds:task.lastDurationSeconds,locale:l)
                        if !mini || today || failed || task.lastRunAt == nil {
                            item["detail"] = stamp + message
                            if failed { item["tone"] = "warning" }
                            else if outcome == .succeeded { item["tone"] = "success" }
                        }
                    }
                    if !mini {
                        actions.append(taskEditor(task,locale:l,paused:rule.kind != .manual && !armed,
                                                  modern:modern,command:commandIDs?[task.id]))
                        if rule.kind != .manual {
                            item["isOn"] = armed
                            payload["enabled"] = !armed
                            var toggle: Wire = ["id":"set-schedule-enabled","title":t("定时","Schedule")+" "+name,
                                "payload":payload]
                            if !armed && task.needsRunConsent {
                                toggle["form"] = ["title":t("启用「\(name)」？","Enable \(name)?"),
                                                  "subtitle":when+" · "+impact(task,locale:l),
                                                  "submitTitle":t("启用","Enable"),"fields":[Wire]()] as Wire
                            }
                            item["toggle"] = toggle
                        }
                    }
                }
                item["actions"] = actions
                rows.append(item)
            }
            var panel: Wire = ["layout":"commands","items":rows]
            if config.scripts.count < TriggerStore.maxScripts {
                if !mini { doc["headerActions"] = [create] }
                else if !modern { panel["actions"] = [create] }
            }
            blocks.append(["type":"instrument","id":"commands","panel":panel])
        }
        doc["blocks"] = blocks
        return doc
    }
}
