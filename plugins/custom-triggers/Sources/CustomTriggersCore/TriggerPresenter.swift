import Foundation

public enum TriggerPresenter {
    public static let pluginID = "com.aibro.plugin.custom-triggers"
    public static let pluginVersion = "1.0.1"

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
            let shortName = truncateLabel(firstRunning.scriptName, maxChars: 12)
            let elapsed = TriggerTimeHelper.formatDuration(max(0, now.timeIntervalSince(firstRunning.startedAt)))
            if count == 1 {
                compact = locale.t("运行中", "Running")
                standard = locale.t("运行中 · \(shortName)", "Run · \(shortName)")
                detailed = locale.t("运行中：\(shortName)（\(elapsed)）", "Running: \(shortName) (\(elapsed))")
            } else {
                compact = locale.t("运行 \(count)", "Run \(count)")
                standard = locale.t("运行中 \(count) 个", "\(count) Running")
                detailed = locale.t("\(count) 个脚本运行中 · \(shortName)", "\(count) running · \(shortName)")
            }
            tone = "healthy"
            needsAttention = false
        } else if let recentFailure = latestRecentFailure(in: config.logs, now: now) {
            symbol = "bolt"
            let shortName = truncateLabel(recentFailure.scriptName, maxChars: 10)
            compact = locale.t("失败", "Failed")
            standard = locale.t("触发失败", "Run Failed")
            detailed = locale.t("\(shortName) · \(recentFailure.outcome.shortStatus(exitCode: recentFailure.exitCode, durationSeconds: recentFailure.durationSeconds, locale: locale))", "\(shortName) · \(recentFailure.outcome.shortStatus(exitCode: recentFailure.exitCode, durationSeconds: recentFailure.durationSeconds, locale: locale))")
            tone = "warning"
            needsAttention = true
        } else if config.scripts.isEmpty {
            symbol = "bolt"
            compact = "—"
            standard = locale.t("未收录", "Empty")
            detailed = locale.t("自定义触发 · 未收录脚本", "Custom Triggers · Empty")
            tone = "neutral"
            needsAttention = false
        } else if config.globalPaused && snapshot.armedScheduleCount > 0 {
            symbol = "bolt"
            compact = locale.t("暂停", "Paused")
            standard = locale.t("定时暂停", "Paused")
            detailed = locale.t("已收录 \(config.scripts.count) 个 · 定时已暂停", "\(config.scripts.count) scripts · Schedules paused")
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
                compact = locale.t("\(config.scripts.count) 个", "\(config.scripts.count)")
                standard = locale.t("\(rel) \(clock)", "\(rel) \(clock)")
                detailed = locale.t("下次 \(rel) \(clock) · \(shortName)", "Next \(rel) \(clock) · \(shortName)")
            }
            tone = "neutral"
            needsAttention = false
        } else {
            symbol = "bolt"
            let count = config.scripts.count
            compact = locale.t("\(count) 个", "\(count)")
            standard = locale.t("\(count) 个脚本", "\(count) Scripts")
            detailed = locale.t("已收录 \(count) 个脚本 · 一键触发", "\(count) scripts ready")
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

        return [
            "pluginID": pluginID,
            "pluginName": pluginName,
            "symbol": symbol,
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
            "自定义触发：已收录 \(config.scripts.count) 个脚本（定时 \(snapshot.armedScheduleCount) 个）",
            "Custom Triggers: \(config.scripts.count) scripts (\(snapshot.armedScheduleCount) scheduled)"
        ))
        if !activeRuns.isEmpty {
            let names = activeRuns.values.map(\.scriptName).sorted().joined(separator: "、")
            lines.append(locale.t("正在运行：\(names)", "Running: \(names)"))
        }
        if config.globalPaused && snapshot.armedScheduleCount > 0 {
            lines.append(locale.t("定时调度：已暂停（手动触发仍可用）", "Schedules: Paused (manual runs available)"))
        } else if let next = snapshot.nextEvent {
            let rel = TriggerTimeHelper.relativeDayLabel(for: next.scheduledAt, now: now, locale: locale, calendar: calendar)
            let clock = TriggerTimeHelper.formatClockDate(next.scheduledAt, calendar: calendar)
            lines.append(locale.t("下次定时：\(rel) \(clock)（\(next.scriptName)）", "Next Scheduled: \(rel) \(clock) (\(next.scriptName))"))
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
        calendar: Calendar = .current
    ) -> [String: Any] {
        var blocks: [[String: Any]] = []

        // Empty state: single empty block, zero dead "—" Bento cards.
        if config.scripts.isEmpty {
            var emptyBlock: [String: Any] = [
                "type": "empty",
                "id": "custom-triggers-popover-empty",
                "systemImage": "bolt",
                "title": locale.t("尚未收录脚本", "No Scripts Yet"),
                "message": locale.t(
                    "打开访达直接选中脚本并点「打开」，即可在菜单栏一键触发或定时执行。",
                    "Open Finder, pick a script, and click Open to trigger it in 1 click or on a schedule."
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

        // Module 1: 2-column Bento summary (Scripts / Next Scheduled)
        let runningCount = activeRuns.count
        var kpi1: [String: Any] = [
            "id": "popover-kpi-scripts",
            "label": runningCount > 0 ? locale.t("运行中", "Running") : locale.t("已收录", "Scripts"),
            "value": runningCount > 0
                ? locale.t("\(runningCount) 个", "\(runningCount)")
                : locale.t("\(config.scripts.count) 个", "\(config.scripts.count)"),
            "tone": runningCount > 0 ? "accent" : "neutral",
            "detail": snapshot.armedScheduleCount > 0
                ? locale.t("定时 \(snapshot.armedScheduleCount) 个 · 今日 \(snapshot.todayRunCount) 次", "\(snapshot.armedScheduleCount) scheduled · \(snapshot.todayRunCount) today")
                : locale.t("全部手动 · 今日 \(snapshot.todayRunCount) 次", "All manual · \(snapshot.todayRunCount) today"),
        ]
        if runningCount > 0 {
            kpi1["badge"] = locale.t("进行中", "Running")
            kpi1["badgeTone"] = "accent"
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

        // Module 2: One-click trigger list (pinned scripts first; fallback to all if none pinned)
        let pinnedScripts = config.scripts.filter(\.showInMenuBar)
        let displayPool = pinnedScripts.isEmpty ? config.scripts : pinnedScripts
        let maxPopoverRows = 8
        let visibleScripts = Array(displayPool.prefix(maxPopoverRows))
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
                    ? locale.t("恢复定时", "Resume")
                    : locale.t("暂停定时", "Pause"),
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
        calendar: Calendar = .current
    ) -> [String: Any] {
        let hasScripts = !config.scripts.isEmpty
        let subtitle = buildPageSubtitle(
            config: config,
            snapshot: snapshot,
            activeRuns: activeRuns,
            locale: locale,
            now: now,
            calendar: calendar
        )

        var headerActions: [[String: Any]] = []
        if hasScripts {
            if hostSupportsFilePicker {
                headerActions.append(importFilesAction(locale: locale, style: "primary"))
            } else {
                headerActions.append(manualAddScriptAction(hostSupportsFilePicker: false, locale: locale, style: "primary"))
            }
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
                "title": banner.actionTitle ?? locale.t("知道了", "Dismiss"),
                "style": "quiet",
            ]
            blocks.append(callout)
        }

        if !hasScripts {
            let emptyAction = hostSupportsFilePicker
                ? importFilesAction(locale: locale, style: "primary")
                : manualAddScriptAction(hostSupportsFilePicker: false, locale: locale, style: "primary")
            blocks.append([
                "type": "empty",
                "id": "custom-triggers-page-empty",
                "systemImage": "bolt",
                "title": locale.t("尚未收录任何脚本", "No Custom Scripts Enrolled"),
                "message": locale.t(
                    "点击下方按钮打开访达，直接选中散落在文稿、桌面或任意目录的脚本文件并点「打开」，即可收录并在菜单栏一键触发或定时执行。",
                    "Click below to open Finder, select scripts in Documents, Desktop, or any folder, and click Open to trigger them in 1 click or on custom schedules."
                ),
                "action": emptyAction,
            ])
        } else {
            // 1. 3-column Bento KPI strip
            let pinnedCount = config.scripts.filter(\.showInMenuBar).count
            let enrolledCard: [String: Any] = [
                "id": "page-kpi-enrolled",
                "label": locale.t("已收录脚本", "Enrolled Scripts"),
                "value": locale.t("\(config.scripts.count) 个", "\(config.scripts.count)"),
                "tone": "neutral",
                "detail": locale.t("菜单栏显示 \(pinnedCount) 个 · 不移动原文件", "\(pinnedCount) in menu bar · files stay in place"),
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

            // 2. Global toolbar (only shown when relevant)
            var toolbarItems: [[String: Any]] = []
            if snapshot.armedScheduleCount > 0 {
                toolbarItems.append([
                    "id": "toggle-pause",
                    "title": config.globalPaused
                        ? locale.t("恢复全部定时", "Resume Schedules")
                        : locale.t("暂停全部定时", "Pause Schedules"),
                    "systemImage": config.globalPaused ? "play.circle" : "pause.circle",
                    "style": "secondary",
                ])
            }
            if !activeRuns.isEmpty {
                toolbarItems.append([
                    "id": "stop-all",
                    "title": locale.t("停止全部运行", "Stop All Running"),
                    "systemImage": "stop.circle",
                    "style": "destructive",
                ])
            }
            if !toolbarItems.isEmpty {
                blocks.append([
                    "type": "actions",
                    "id": "custom-triggers-page-toolbar",
                    "items": toolbarItems,
                ])
            }

            // 3. Enrolled scripts hierarchical tree list
            var scriptRows: [[String: Any]] = []
            for script in config.scripts {
                scriptRows.append(contentsOf: pageScriptGroupRows(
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

            blocks.append([
                "type": "list",
                "id": "custom-triggers-scripts-list",
                "title": locale.t("脚本列表（\(config.scripts.count)）", "Scripts (\(config.scripts.count))"),
                "layout": "compact",
                "rows": scriptRows,
            ])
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
            return locale.t("统一管理散落在电脑各处的本地脚本，菜单栏一键触发或定时执行", "Organize local scripts from anywhere for 1-click or scheduled runs")
        }
        if !activeRuns.isEmpty {
            return locale.t("\(activeRuns.count) 个脚本正在运行 · 共收录 \(config.scripts.count) 个", "\(activeRuns.count) running · \(config.scripts.count) enrolled")
        }
        if config.globalPaused && snapshot.armedScheduleCount > 0 {
            return locale.t("定时触发已暂停 · 共收录 \(config.scripts.count) 个脚本", "Schedules paused · \(config.scripts.count) scripts enrolled")
        }
        if let next = snapshot.nextEvent {
            let rel = TriggerTimeHelper.relativeDayLabel(for: next.scheduledAt, now: now, locale: locale, calendar: calendar)
            let clock = TriggerTimeHelper.formatClockDate(next.scheduledAt, calendar: calendar)
            return locale.t("下次定时：\(rel) \(clock)（\(next.scriptName)）", "Next scheduled: \(rel) \(clock) (\(next.scriptName))")
        }
        return locale.t("已收录 \(config.scripts.count) 个脚本 · 可在菜单栏一键触发", "\(config.scripts.count) scripts ready in menu bar")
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
            "label": locale.t("下次定时", "Next Scheduled"),
        ]
        if snapshot.armedScheduleCount == 0 {
            card["value"] = "—"
            card["tone"] = "neutral"
            card["detail"] = locale.t("未设置定时 · 点击脚本可配置", "No schedules · configure per script")
            return card
        }
        if config.globalPaused {
            card["value"] = locale.t("已暂停", "Paused")
            card["tone"] = "neutral"
            card["badge"] = locale.t("暂停", "Paused")
            card["badgeTone"] = "neutral"
            card["detail"] = locale.t("\(snapshot.armedScheduleCount) 个定时任务已暂停", "\(snapshot.armedScheduleCount) schedules paused")
            return card
        }
        if let next = snapshot.nextEvent {
            let clock = TriggerTimeHelper.formatClockDate(next.scheduledAt, calendar: calendar)
            let rel = TriggerTimeHelper.relativeDayLabel(for: next.scheduledAt, now: now, locale: locale, calendar: calendar)
            let cd = TriggerTimeHelper.formatCountdown(seconds: next.scheduledAt.timeIntervalSince(now), locale: locale)
            card["value"] = clock
            card["tone"] = "neutral"
            card["badge"] = rel
            card["badgeTone"] = "neutral"
            card["detail"] = "\(truncateLabel(next.scriptName, maxChars: 14)) · \(cd)"
            return card
        }
        card["value"] = "—"
        card["tone"] = "neutral"
        card["detail"] = locale.t("\(snapshot.armedScheduleCount) 个定时任务", "\(snapshot.armedScheduleCount) scheduled")
        return card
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
            card["value"] = locale.t("\(activeRuns.count) 运行中", "\(activeRuns.count) Active")
            card["tone"] = "accent"
            card["badge"] = locale.t("进行中", "Running")
            card["badgeTone"] = "accent"
            card["detail"] = "\(truncateLabel(running.scriptName, maxChars: 14)) · \(elapsed)"
            return card
        }
        card["value"] = locale.t("今日 \(snapshot.todayRunCount) 次", "\(snapshot.todayRunCount) Today")
        if let latest = config.logs.first {
            let status = latest.outcome.shortStatus(exitCode: latest.exitCode, durationSeconds: latest.durationSeconds, locale: locale)
            card["tone"] = latest.outcome.isError ? "warning" : "neutral"
            if latest.outcome.isError {
                card["badge"] = locale.t("最近失败", "Failed")
                card["badgeTone"] = "critical"
            }
            card["detail"] = "\(truncateLabel(latest.scriptName, maxChars: 12)) · \(status)"
        } else {
            card["tone"] = "neutral"
            card["detail"] = locale.t("点击「触发」立即执行", "Click Run to trigger")
        }
        return card
    }

    // MARK: - Popover & Page Rows

    private static func popoverScriptRow(
        _ script: CustomScriptTrigger,
        activeRun: ActiveScriptRunInfo?,
        globalPaused: Bool,
        homeDirectory: String,
        locale: TriggerLocale,
        now: Date,
        calendar: Calendar
    ) -> [String: Any] {
        let isRunning = activeRun != nil
        var row: [String: Any] = [
            "id": "popover-script-\(script.id)",
            "symbol": script.symbolName,
            "title": script.displayName,
        ]

        if let activeRun {
            let elapsed = TriggerTimeHelper.formatDuration(max(0, now.timeIntervalSince(activeRun.startedAt)))
            row["subtitle"] = locale.t("\(activeRun.source.label(locale: locale))触发 · 已运行 \(elapsed)", "\(activeRun.source.label(locale: locale)) · \(elapsed)")
            row["badge"] = locale.t("进行中", "Running")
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
                parts.append(globalPaused ? locale.t("定时暂停", "Paused") : script.schedule.summary(locale: locale))
            } else {
                parts.append(TriggerPathHelper.parentFolderLabel(
                    for: script.scriptPath,
                    homeDirectory: homeDirectory,
                    locale: locale
                ))
            }
            if let lastAt = script.lastRunAt, let outcome = script.lastOutcome {
                let clock = TriggerTimeHelper.formatClockDate(lastAt, calendar: calendar)
                parts.append("\(clock) \(outcome.shortStatus(exitCode: script.lastExitCode, durationSeconds: script.lastDurationSeconds, locale: locale))")
            }
            row["subtitle"] = parts.joined(separator: " · ")

            if let outcome = script.lastOutcome, outcome.isError {
                row["badge"] = outcome == .missingFile ? locale.t("缺失", "Missing") : locale.t("失败", "Failed")
                row["badgeTone"] = "critical"
            } else {
                row["badgeTone"] = "neutral"
            }

            row["action"] = [
                "id": "run-\(script.id)",
                "title": locale.t("触发", "Run"),
                "systemImage": "play.fill",
                "style": "secondary",
                "payload": ["scriptId": script.id],
            ]
        }

        _ = isRunning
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
        let shortPath = TriggerPathHelper.abbreviateHome(script.scriptPath, homeDirectory: homeDirectory)

        // Parent row (indentLevel: 0): Identity + Path + 1-Click Trigger / Stop
        var parentRow: [String: Any] = [
            "id": "script-parent-\(script.id)",
            "indentLevel": 0,
            "symbol": script.symbolName,
            "title": script.displayName,
            "subtitle": shortPath,
        ]

        if let activeRun {
            let elapsed = TriggerTimeHelper.formatDuration(max(0, now.timeIntervalSince(activeRun.startedAt)))
            parentRow["badge"] = locale.t("进行中", "Running")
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
                parentRow["secondaryValue"] = TriggerTimeHelper.formatMonthDayClock(lastAt, calendar: calendar)
                parentRow["value"] = outcome.shortStatus(exitCode: script.lastExitCode, durationSeconds: script.lastDurationSeconds, locale: locale)
                if outcome.isError {
                    parentRow["badge"] = outcome == .missingFile ? locale.t("缺失", "Missing") : locale.t("失败", "Failed")
                    parentRow["badgeTone"] = "critical"
                } else {
                    parentRow["badgeTone"] = "neutral"
                }
            } else {
                parentRow["value"] = locale.t("未运行", "Idle")
                parentRow["badgeTone"] = "neutral"
            }

            if hostSupportsFilePicker && script.lastOutcome == .missingFile {
                parentRow["action"] = relinkFileAction(script, locale: locale)
            } else {
                parentRow["action"] = [
                    "id": "run-\(script.id)",
                    "title": locale.t("触发", "Run"),
                    "systemImage": "play.fill",
                    "style": "secondary",
                    "payload": ["scriptId": script.id],
                ]
            }
        }

        // Child row 1 (indentLevel: 1): Schedule configuration + next execution time
        let scheduleTitle: String = {
            let base = script.schedule.summary(locale: locale)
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

        var scheduleRow: [String: Any] = [
            "id": "script-schedule-\(script.id)",
            "indentLevel": 1,
            "symbol": "clock",
            "title": scheduleTitle,
            "badgeTone": script.schedule.isArmed && !globalPaused ? "accent" : "neutral",
            "action": editScheduleAction(script, locale: locale),
        ]
        if let output = script.lastOutputSummary, !output.isEmpty {
            scheduleRow["subtitle"] = locale.t("最近输出：\(output)", "Last output: \(output)")
        }

        // Child row 2 (indentLevel: 1): Execution details + Edit script / re-pick file / remove
        var metaParts: [String] = [
            script.runMode.shortLabel(locale: locale),
            script.showInMenuBar ? locale.t("菜单栏显示", "In menu bar") : locale.t("仅主窗口", "Main window only"),
        ]
        if !script.arguments.isEmpty {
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
        case .failed, .missingFile, .launchError:
            symbol = "xmark.circle"
            tone = "critical"
            badge = locale.t("失败", "Failed")
        case .timedOut:
            symbol = "clock.badge.exclamationmark"
            tone = "warning"
            badge = locale.t("超时", "Timeout")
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
        return row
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
                ? locale.t("添加脚本", "Add")
                : locale.t("打开访达选择脚本", "Choose in Finder…"),
            "systemImage": "folder.badge.plus",
            "style": style,
            "filePicker": [
                "title": locale.t("选择脚本文件（可多选）", "Choose Script Files"),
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
                "title": locale.t("重新定位脚本文件 · \(script.displayName)", "Relink Script · \(script.displayName)"),
                "prompt": locale.t("打开", "Open"),
                "allowsMultipleSelection": false,
                "canChooseDirectories": false,
            ],
        ]
    }

    private static func manualAddScriptAction(
        hostSupportsFilePicker: Bool,
        locale: TriggerLocale,
        style: String
    ) -> [String: Any] {
        [
            "id": "add-script",
            "title": hostSupportsFilePicker
                ? locale.t("手动录入", "New…")
                : locale.t("收录脚本", "Add Script"),
            "systemImage": "plus",
            "style": style,
            "form": scriptFormSpec(existing: nil, hostSupportsFilePicker: hostSupportsFilePicker, locale: locale),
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
            "form": scriptFormSpec(existing: script, hostSupportsFilePicker: hostSupportsFilePicker, locale: locale),
        ]
    }

    private static func editScheduleAction(
        _ script: CustomScriptTrigger,
        locale: TriggerLocale
    ) -> [String: Any] {
        let kindChoices: [[String: Any]] = TriggerScheduleKind.allCases.map { kind in
            [
                "value": kind.rawValue,
                "label": kind.title(locale: locale),
            ]
        }
        let defaultTime = script.schedule.timeMinutes.map(TriggerTimeHelper.formatClockMinutes) ?? "09:00"
        let defaultInterval = script.schedule.intervalMinutes.map { "\($0)m" } ?? "60m"
        let defaultWeekdays = script.schedule.weekdays.isEmpty
            ? "1,3,5"
            : script.schedule.weekdays.map(String.init).joined(separator: ",")

        let fields: [[String: Any]] = [
            [
                "key": "scheduleKind",
                "label": locale.t("定时模式", "Schedule Mode"),
                "kind": "choice",
                "defaultValue": script.schedule.kind.rawValue,
                "choices": kindChoices,
            ],
            [
                "key": "scheduleTime",
                "label": locale.t("触发时刻（每天 / 工作日 / 每周生效）", "Time of Day (Daily / Weekdays / Weekly)"),
                "kind": "text",
                "placeholder": "09:00",
                "defaultValue": defaultTime,
                "required": false,
            ],
            [
                "key": "scheduleInterval",
                "label": locale.t("触发间隔（固定间隔生效，如 30m 或 2h）", "Interval (Every Interval mode, e.g. 30m or 2h)"),
                "kind": "text",
                "placeholder": locale.t("例如：30m 或 2h", "e.g. 30m or 2h"),
                "defaultValue": defaultInterval,
                "required": false,
            ],
            [
                "key": "scheduleWeekdays",
                "label": locale.t("指定星期（每周模式生效）", "Weekdays (Selected Weekdays mode)"),
                "kind": "text",
                "placeholder": locale.t("例如：1,3,5 或 周一、三、五", "e.g. 1,3,5 or Mon,Wed,Fri"),
                "defaultValue": defaultWeekdays,
                "required": false,
            ],
            [
                "key": "scheduleEnabled",
                "label": locale.t("启用定时触发", "Enable Schedule"),
                "kind": "toggle",
                "defaultValue": script.schedule.enabled,
            ],
        ]

        return [
            "id": "edit-schedule-\(script.id)",
            "title": locale.t("定时", "Schedule"),
            "style": "quiet",
            "payload": ["scriptId": script.id],
            "form": [
                "title": locale.t("定时设置 · \(script.displayName)", "Schedule · \(script.displayName)"),
                "subtitle": locale.t(
                    "选择定时模式并填写对应时间或间隔；设为「仅手动触发」可关闭自动调度。",
                    "Pick a schedule mode and matching time or interval. Choose Manual Only to disable automatic runs."
                ),
                "submitTitle": locale.t("保存定时", "Save Schedule"),
                "fields": fields,
            ],
        ]
    }

    private static func scriptFormSpec(
        existing: CustomScriptTrigger?,
        hostSupportsFilePicker: Bool,
        locale: TriggerLocale
    ) -> [String: Any] {
        let runModeChoices: [[String: Any]] = ScriptRunMode.allCases.map { mode in
            ["value": mode.rawValue, "label": mode.title(locale: locale)]
        }
        let cwdChoices: [[String: Any]] = WorkingDirectoryMode.allCases.map { mode in
            ["value": mode.rawValue, "label": mode.title(locale: locale)]
        }

        var fields: [[String: Any]] = [
            [
                "key": "scriptPath",
                "label": hostSupportsFilePicker
                    ? locale.t("脚本文件", "Script File")
                    : locale.t("脚本文件路径", "Script File Path"),
                "kind": hostSupportsFilePicker ? "file" : "text",
                "placeholder": hostSupportsFilePicker
                    ? locale.t("点击在访达中挑选脚本文件", "Choose a script file in Finder")
                    : locale.t("~/Documents/backup.sh 或 ~/Desktop/sync.py", "~/Documents/backup.sh or ~/Desktop/sync.py"),
                "defaultValue": existing?.scriptPath ?? "",
                "required": true,
            ],
            [
                "key": "name",
                "label": locale.t("显示名称（留空则使用文件名）", "Display Name (optional)"),
                "kind": "text",
                "placeholder": locale.t("例如：同步文稿、清理桌面", "e.g. Sync Docs, Clean Desktop"),
                "defaultValue": existing?.name ?? "",
                "required": false,
            ],
            [
                "key": "runMode",
                "label": locale.t("执行方式", "Execution Mode"),
                "kind": "choice",
                "defaultValue": (existing?.runMode ?? .auto).rawValue,
                "choices": runModeChoices,
            ],
            [
                "key": "arguments",
                "label": locale.t("启动参数（选填）", "Arguments (optional)"),
                "kind": "text",
                "placeholder": locale.t("例如：--dry-run \"my folder\"", "e.g. --dry-run \"my folder\""),
                "defaultValue": existing?.arguments ?? "",
                "required": false,
            ],
            [
                "key": "workingDirectoryMode",
                "label": locale.t("工作目录", "Working Directory"),
                "kind": "choice",
                "defaultValue": (existing?.workingDirectoryMode ?? .scriptDir).rawValue,
                "choices": cwdChoices,
            ],
            [
                "key": "showInMenuBar",
                "label": locale.t("显示在菜单栏一键触发列表", "Show in Menu Bar Quick List"),
                "kind": "toggle",
                "defaultValue": existing?.showInMenuBar ?? true,
            ],
        ]

        if existing != nil {
            fields.append([
                "key": "removeScript",
                "label": locale.t("移出收录列表（不删除原文件）", "Remove from List (keeps file on disk)"),
                "kind": "toggle",
                "defaultValue": false,
            ])
        }

        let subtitle: String = {
            if hostSupportsFilePicker {
                return locale.t(
                    "支持从文稿、桌面或任意目录选取脚本；原文件留在原位置，仅在此统一触发管理。",
                    "Pick scripts from Documents, Desktop, or anywhere. Original files stay untouched in place."
                )
            }
            return locale.t(
                "粘贴脚本绝对路径（支持 ~ 简写）；升级 AI Bro 基座后支持直接打开访达选择文件。",
                "Paste the script path (~ supported). Update AI Bro Host to enable the native Finder picker."
            )
        }()

        return [
            "title": existing == nil
                ? locale.t("收录本地脚本", "Enroll Local Script")
                : locale.t("编辑脚本 · \(existing!.displayName)", "Edit · \(existing!.displayName)"),
            "subtitle": subtitle,
            "submitTitle": existing == nil ? locale.t("收录", "Enroll") : locale.t("保存", "Save"),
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
