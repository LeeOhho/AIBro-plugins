import Foundation

public enum WifiSchedulePresenter {
    public static let pluginID = "com.aibro.plugin.wifi-schedule"
    public static let pluginVersion = "1.1.2"

    // MARK: - Menu Bar Payload

    public static func menuBarPayload(
        config: WifiScheduleConfig,
        hardware: WifiHardwareStatus,
        snapshot: ScheduleSnapshot,
        locale: ScheduleLocale,
        now: Date,
        calendar: Calendar = .current
    ) -> [String: Any] {
        let pluginName = locale.t("定时断网", "Wi-Fi Schedule")

        let symbol: String
        let compact: String
        let standard: String
        let detailed: String
        let tone: String
        let needsAttention: Bool

        if let error = hardware.lastError {
            symbol = "wifi.exclamationmark"
            compact = locale.t("受限", "Err")
            standard = error == .noInterface
                ? locale.t("无 Wi-Fi", "No Wi-Fi")
                : locale.t("Wi-Fi 受限", "Wi-Fi Error")
            detailed = error.localizedTitle(locale: locale)
            tone = "critical"
            needsAttention = true
        } else if !hardware.hasWifiInterface {
            symbol = "wifi.exclamationmark"
            compact = "—"
            standard = locale.t("无 Wi-Fi", "No Wi-Fi")
            detailed = locale.t("未检测到本机 Wi-Fi 网卡", "No local Wi-Fi interface")
            tone = "warning"
            needsAttention = false
        } else if config.globalPaused {
            symbol = hardware.isPowerOn ? "wifi" : "wifi.slash"
            compact = locale.t("暂停", "Paused")
            standard = locale.t("定时暂停", "Paused")
            detailed = hardware.isPowerOn
                ? locale.t("Wi-Fi 已开 · 定时暂停", "Wi-Fi On · Paused")
                : locale.t("Wi-Fi 已关 · 定时暂停", "Wi-Fi Off · Paused")
            tone = "neutral"
            needsAttention = false
        } else if snapshot.isTodaySkipped {
            symbol = hardware.isPowerOn ? "wifi" : "wifi.slash"
            compact = locale.t("跳过", "Skip")
            standard = locale.t("今日跳过", "Skipped")
            detailed = locale.t("今日跳过 · 明日 00:00 恢复", "Skipped today · Resumes 00:00")
            tone = "neutral"
            needsAttention = false
        } else if hardware.isPowerOn {
            symbol = "wifi"
            if snapshot.isManualOverride {
                compact = locale.t("接管", "Hold")
                standard = locale.t("手动接管", "Override")
                if let nextOn = snapshot.nextTurnOn {
                    let clock = ScheduleTime.formatClockDate(nextOn.scheduledAt, calendar: calendar)
                    detailed = locale.t("手动接管 · \(clock) 结束", "Manual override · Ends \(clock)")
                } else {
                    detailed = locale.t("手动接管 · 不自动断网", "Manual override active")
                }
                tone = "neutral"
                needsAttention = false
            } else {
                switch snapshot.wifiMatchStatus {
                case let .notMatched(currentSSID):
                    let nameHint = currentSSID ?? locale.t("未连接", "Disconnected")
                    compact = locale.t("非名单", "Other")
                    standard = locale.t("非名单", "Unlisted")
                    detailed = locale.t("非名单（\(nameHint)）· 不生效", "Unlisted (\(nameHint)) · Inactive")
                    tone = "neutral"
                    needsAttention = false

                case .unavailable:
                    compact = locale.t("需授权", "Auth")
                    standard = locale.t("需授权", "Auth")
                    detailed = locale.t("需授权读取 Wi-Fi 名称", "Authorize Wi-Fi SSID read")
                    tone = "warning"
                    needsAttention = false

                case .unrestricted, .matched:
                    if let nextOff = snapshot.nextTurnOff {
                        let lead = nextOff.scheduledAt.timeIntervalSince(now)
                        let clock = ScheduleTime.formatClockDate(nextOff.scheduledAt, calendar: calendar)
                        if lead > 0 && lead <= 300 {
                            let cd = ScheduleTime.formatCompactCountdown(seconds: lead)
                            compact = locale.t("\(cd) 断", "\(cd)")
                            standard = locale.t("\(cd) 后断网", "Off in \(cd)")
                            detailed = locale.t("\(clock) 自动关闭（\(cd) 后）", "Auto-off \(clock) (in \(cd))")
                            tone = "warning"
                        } else {
                            let rel = ScheduleTime.relativeDayLabel(for: nextOff.scheduledAt, now: now, locale: locale, calendar: calendar)
                            compact = locale.t("\(clock) 断", "Off \(clock)")
                            standard = locale.t("\(clock) 断网", "Off \(clock)")
                            if case let .matched(ssid) = snapshot.wifiMatchStatus, ssid.count <= 14 {
                                detailed = locale.t("\(rel) \(clock) 断 · \(ssid)", "\(rel) \(clock) Off · \(ssid)")
                            } else {
                                detailed = locale.t("\(rel) \(clock) 自动断网", "Auto-off \(rel) \(clock)")
                            }
                            tone = "neutral"
                        }
                    } else {
                        compact = locale.t("已开", "On")
                        standard = locale.t("Wi-Fi 已开", "Wi-Fi On")
                        if let ssid = hardware.currentSSID, ssid.count <= 16 {
                            detailed = locale.t("已连 \(ssid)", "Connected · \(ssid)")
                        } else {
                            detailed = locale.t("Wi-Fi 已开 · 暂无计划", "Wi-Fi On · No schedule")
                        }
                        tone = "neutral"
                    }
                    needsAttention = false
                }
            }
        } else {
            symbol = "wifi.slash"
            if let nextOn = snapshot.nextTurnOn,
               snapshot.wifiMatchStatus.isAllowedForScheduledOff || snapshot.isPendingWifiRecovery {
                let clock = ScheduleTime.formatClockDate(nextOn.scheduledAt, calendar: calendar)
                let rel = ScheduleTime.relativeDayLabel(for: nextOn.scheduledAt, now: now, locale: locale, calendar: calendar)
                compact = locale.t("\(clock) 开", "On \(clock)")
                standard = locale.t("\(clock) 恢复", "On \(clock)")
                detailed = locale.t("\(rel) \(clock) 自动开启", "Auto-on \(rel) \(clock)")
            } else {
                compact = locale.t("已关", "Off")
                standard = locale.t("Wi-Fi 已关", "Wi-Fi Off")
                detailed = locale.t("Wi-Fi 已关 · 暂无开启计划", "Wi-Fi Off · No auto-on")
            }
            tone = "neutral"
            needsAttention = false
        }

        let tooltip = buildTooltip(
            config: config,
            hardware: hardware,
            snapshot: snapshot,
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
        config: WifiScheduleConfig,
        hardware: WifiHardwareStatus,
        snapshot: ScheduleSnapshot,
        locale: ScheduleLocale,
        now: Date,
        calendar: Calendar
    ) -> String {
        var lines: [String] = []
        let ifaceTag = hardware.interfaceName.map { " (\($0))" } ?? ""
        if !hardware.hasWifiInterface {
            lines.append(locale.t("本机 Wi-Fi：未检测到网卡", "Local Wi-Fi: No interface detected"))
        } else {
            let stateStr = hardware.isPowerOn ? locale.t("已开启", "On") : locale.t("已关闭", "Off")
            let ssidSuffix = hardware.currentSSID.map { " · \($0)" } ?? ""
            lines.append(locale.t("本机 Wi-Fi\(ifaceTag)：\(stateStr)\(ssidSuffix)", "Local Wi-Fi\(ifaceTag): \(stateStr)\(ssidSuffix)"))
        }

        if config.globalPaused {
            lines.append(locale.t("调度状态：已暂停", "Schedule: Paused"))
        } else if snapshot.isTodaySkipped {
            lines.append(locale.t("调度状态：今日已跳过", "Schedule: Skipped today"))
        } else if snapshot.isManualOverride {
            lines.append(locale.t("调度状态：手动接管中（不重复强制断网）", "Schedule: Manual override (won't re-disconnect)"))
        }

        switch snapshot.wifiMatchStatus {
        case .unrestricted:
            lines.append(locale.t("Wi-Fi 限定：未限定（任意 Wi-Fi 均生效）", "Wi-Fi Filter: All networks"))
        case let .matched(ssid):
            lines.append(locale.t("Wi-Fi 限定：已命中「\(ssid)」（定时生效）", "Wi-Fi Filter: Matched \"\(ssid)\" (Active)"))
        case let .notMatched(current):
            if snapshot.isPendingWifiRecovery {
                lines.append(locale.t("Wi-Fi 限定：已按名单计划断网，等待定时恢复", "Wi-Fi Filter: Disconnected per allowlist, awaiting auto-on"))
            } else {
                let label = current ?? locale.t("未连接", "Disconnected")
                lines.append(locale.t("Wi-Fi 限定：当前「\(label)」不在名单内，定时不生效", "Wi-Fi Filter: \"\(label)\" not in list (Inactive)"))
            }
        case .unavailable:
            lines.append(locale.t("Wi-Fi 限定：需授予定位服务读取当前 Wi-Fi 名称", "Wi-Fi Filter: Location permission required to read SSID"))
        }

        if let nextOff = snapshot.nextTurnOff {
            let rel = ScheduleTime.relativeDayLabel(for: nextOff.scheduledAt, now: now, locale: locale, calendar: calendar)
            let clock = ScheduleTime.formatClockDate(nextOff.scheduledAt, calendar: calendar)
            lines.append(locale.t("下次关闭：\(rel) \(clock)（\(nextOff.ruleName)）", "Next Off: \(rel) \(clock) (\(nextOff.ruleName))"))
        }
        if let nextOn = snapshot.nextTurnOn {
            let rel = ScheduleTime.relativeDayLabel(for: nextOn.scheduledAt, now: now, locale: locale, calendar: calendar)
            let clock = ScheduleTime.formatClockDate(nextOn.scheduledAt, calendar: calendar)
            lines.append(locale.t("下次开启：\(rel) \(clock)（\(nextOn.ruleName)）", "Next On: \(rel) \(clock) (\(nextOn.ruleName))"))
        }

        let workSummary = ScheduleWeekdays.summary(config.workdays, locale: locale)
        lines.append(locale.t("自定义工作日：\(workSummary)", "Workdays: \(workSummary)"))

        if let err = hardware.lastError {
            lines.append(err.localizedTitle(locale: locale))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - 380pt Menu Bar Popover Document (Zero Forms, Direct 1-Click Actions)

    public static func popoverDocument(
        config: WifiScheduleConfig,
        hardware: WifiHardwareStatus,
        snapshot: ScheduleSnapshot,
        locale: ScheduleLocale,
        now: Date,
        calendar: Calendar = .current
    ) -> [String: Any] {
        var blocks: [[String: Any]] = []

        // Module 1: Hardware Switch Hero — single-line silk-screen label + direct SSID optical readout.
        let heroTitle: String = {
            if hardware.hasWifiInterface && hardware.isPowerOn && hardware.currentSSID != nil {
                return locale.t("本机 Wi-Fi · 已开启", "Local Wi-Fi · On")
            }
            return locale.t("本机 Wi-Fi", "Local Wi-Fi")
        }()

        let heroValue: String
        let heroTone: String
        let heroSubtitle: String
        var heroActions: [[String: Any]] = []

        if !hardware.hasWifiInterface {
            heroValue = locale.t("未检测", "Unavailable")
            heroTone = "warning"
            heroSubtitle = locale.t("未发现可用 Wi-Fi 硬件接口", "No Wi-Fi hardware interface detected")
        } else {
            let isCountdownWarning: Bool = {
                guard hardware.isPowerOn,
                      snapshot.wifiMatchStatus.isAllowedForScheduledOff,
                      let nextOff = snapshot.nextTurnOff else { return false }
                let lead = nextOff.scheduledAt.timeIntervalSince(now)
                return lead > 0 && lead <= 300
            }()
            let isAuthWarning: Bool = {
                if case .unavailable = snapshot.wifiMatchStatus { return true }
                return false
            }()

            if hardware.isPowerOn {
                heroValue = hardware.currentSSID ?? locale.t("已开启", "Wi-Fi On")
            } else {
                heroValue = locale.t("已关闭", "Wi-Fi Off")
            }
            heroTone = hardware.lastError != nil
                ? "critical"
                : ((isCountdownWarning || isAuthWarning) ? "warning" : "neutral")
            heroSubtitle = buildPopoverHeroSubtitle(
                config: config,
                hardware: hardware,
                snapshot: snapshot,
                locale: locale
            )

            heroActions = [
                [
                    "id": hardware.isPowerOn ? "wifi-off" : "wifi-on",
                    "title": hardware.isPowerOn ? locale.t("立即关闭", "Turn Off") : locale.t("立即开启", "Turn On"),
                    "systemImage": hardware.isPowerOn ? "wifi.slash" : "wifi",
                    "style": hardware.isPowerOn ? "secondary" : "primary",
                ],
            ]
        }

        blocks.append([
            "type": "hero",
            "id": "wifi-schedule-popover-hero",
            "title": heroTitle,
            "value": heroValue,
            "subtitle": heroSubtitle,
            "tone": heroTone,
            "actions": heroActions,
        ])

        if let err = hardware.lastError, hardware.hasWifiInterface {
            blocks.append([
                "type": "callout",
                "id": "wifi-schedule-popover-error",
                "title": err.localizedTitle(locale: locale),
                "message": err.localizedMessage(locale: locale),
                "tone": "warning",
            ])
        }

        // Module 2: Dedicated 1-row closed Wi-Fi scope strip (replaces orphan floating enrollment/auth button).
        if let scopeRow = popoverWifiScopeRow(config: config, hardware: hardware, snapshot: snapshot, locale: locale) {
            blocks.append([
                "type": "list",
                "id": "wifi-schedule-popover-wifi-scope",
                "layout": "compact",
                "rows": [scopeRow],
            ])
        }

        // Empty state: strictly omit dead "—" Bento KPI cards per plugin-visual-spec.md §4.2.
        if config.rules.isEmpty {
            blocks.append([
                "type": "empty",
                "id": "wifi-schedule-popover-empty",
                "systemImage": "calendar.badge.clock",
                "title": locale.t("尚未配置断网计划", "No Schedules Yet"),
                "message": locale.t(
                    "可一键启用工作日 22:30 断网、08:30 恢复，或在主窗口自定义时间与工作日。",
                    "Start with the default workday 22:30–08:30 plan, or customize in the main window."
                ),
                "action": [
                    "id": "apply-preset",
                    "title": locale.t("启用推荐计划", "Add Workday Plan"),
                    "systemImage": "plus",
                    "style": hardware.isPowerOn ? "primary" : "secondary",
                ],
            ])
        } else {
            // Module 3: 2-column Bento next schedule readout (active state only).
            blocks.append([
                "type": "metrics",
                "id": "wifi-schedule-popover-kpis",
                "style": "bento",
                "items": [
                    nextOffMetricCard(config: config, snapshot: snapshot, locale: locale, now: now, calendar: calendar),
                    nextOnMetricCard(config: config, snapshot: snapshot, locale: locale, now: now, calendar: calendar),
                ],
            ])

            // Module 4: Single-row compact override bar — strictly <= 3 short buttons (<= 250pt inside 352pt).
            var quickItems: [[String: Any]] = []
            if !config.globalPaused && snapshot.nextTurnOff != nil && snapshot.wifiMatchStatus.isAllowedForScheduledOff {
                quickItems.append([
                    "id": "snooze-30",
                    "title": locale.t("延后 30 分", "+30m"),
                    "systemImage": "clock.arrow.circlepath",
                    "style": "secondary",
                ])
            }
            if !config.globalPaused {
                quickItems.append([
                    "id": "toggle-skip-today",
                    "title": snapshot.isTodaySkipped
                        ? locale.t("恢复今日", "Resume Day")
                        : locale.t("跳过今日", "Skip Today"),
                    "systemImage": "forward.end",
                    "style": "secondary",
                ])
            }
            quickItems.append([
                "id": "toggle-pause",
                "title": config.globalPaused
                    ? locale.t("恢复", "Resume")
                    : locale.t("暂停", "Pause"),
                "systemImage": config.globalPaused ? "play.fill" : "pause.fill",
                "style": "quiet",
            ])
            blocks.append([
                "type": "actions",
                "id": "wifi-schedule-popover-controls",
                "items": Array(quickItems.prefix(3)),
            ])

            // Module 5: Compact schedule preview rows (max 3; indicate total count when truncated).
            let previewRules = Array(config.rules.prefix(3))
            let rulesTitle = config.rules.count > 3
                ? locale.t("定时规则（前 3/\(config.rules.count)）", "Schedules (3 of \(config.rules.count))")
                : locale.t("定时规则", "Schedules")
            blocks.append([
                "type": "list",
                "id": "wifi-schedule-popover-rules",
                "title": rulesTitle,
                "layout": "compact",
                "rows": previewRules.map { popoverRuleRow($0, workdays: config.workdays, locale: locale) },
            ])
        }

        return [
            "title": locale.t("定时断网", "Wi-Fi Schedule"),
            "blocks": blocks,
        ]
    }

    // MARK: - Main Page Document

    public static func pageDocument(
        config: WifiScheduleConfig,
        hardware: WifiHardwareStatus,
        snapshot: ScheduleSnapshot,
        banner: StatusBanner?,
        locale: ScheduleLocale,
        now: Date,
        calendar: Calendar = .current
    ) -> [String: Any] {
        let subtitle = buildPageSubtitle(
            config: config,
            hardware: hardware,
            snapshot: snapshot,
            locale: locale,
            now: now,
            calendar: calendar
        )

        let hasRules = !config.rules.isEmpty
        let headerActions: [[String: Any]] = [
            addRuleAction(workdays: config.workdays, locale: locale, style: hasRules ? "primary" : "secondary"),
            editWorkdaysAction(workdays: config.workdays, locale: locale),
        ]

        var blocks: [[String: Any]] = []

        if let error = hardware.lastError {
            blocks.append([
                "type": "callout",
                "id": "wifi-schedule-hardware-error",
                "title": error.localizedTitle(locale: locale),
                "message": error.localizedMessage(locale: locale),
                "tone": error == .noInterface ? "warning" : "critical",
            ])
        } else if let banner {
            var callout: [String: Any] = [
                "type": "callout",
                "id": "wifi-schedule-status-banner",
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

        // 1. 3-column Bento KPIs
        blocks.append([
            "type": "metrics",
            "id": "wifi-schedule-kpis",
            "style": "bento",
            "items": [
                wifiStatusMetricCard(config: config, hardware: hardware, snapshot: snapshot, locale: locale),
                nextActionMetricCard(config: config, hardware: hardware, snapshot: snapshot, locale: locale, now: now, calendar: calendar),
                workdaysMetricCard(config: config, snapshot: snapshot, locale: locale),
            ],
        ])

        // 2. Manual & temporary override toolbar
        var toolbarItems: [[String: Any]] = []
        if hardware.hasWifiInterface {
            toolbarItems.append([
                "id": hardware.isPowerOn ? "wifi-off" : "wifi-on",
                "title": hardware.isPowerOn
                    ? locale.t("立即关闭 Wi-Fi", "Turn Wi-Fi Off")
                    : locale.t("立即开启 Wi-Fi", "Turn Wi-Fi On"),
                "systemImage": hardware.isPowerOn ? "wifi.slash" : "wifi",
                "style": "secondary",
            ])
        }
        if hasRules && !config.globalPaused && snapshot.nextTurnOff != nil && snapshot.wifiMatchStatus.isAllowedForScheduledOff {
            toolbarItems.append([
                "id": "snooze-30",
                "title": locale.t("延后 30 分钟", "Snooze 30m"),
                "systemImage": "clock.arrow.circlepath",
                "style": "secondary",
            ])
        }
        if config.snooze != nil {
            toolbarItems.append([
                "id": "cancel-snooze",
                "title": locale.t("取消延后", "Cancel Snooze"),
                "systemImage": "arrow.uturn.backward",
                "style": "quiet",
            ])
        }
        if hasRules && !config.globalPaused {
            toolbarItems.append([
                "id": "toggle-skip-today",
                "title": snapshot.isTodaySkipped
                    ? locale.t("恢复今日计划", "Resume Today")
                    : locale.t("跳过今日", "Skip Today"),
                "systemImage": "forward.end",
                "style": "secondary",
            ])
        }
        if hasRules {
            toolbarItems.append([
                "id": "toggle-pause",
                "title": config.globalPaused
                    ? locale.t("恢复全部定时", "Resume All")
                    : locale.t("暂停全部定时", "Pause All"),
                "systemImage": config.globalPaused ? "play.circle" : "pause.circle",
                "style": "quiet",
            ])
        }
        if !toolbarItems.isEmpty {
            blocks.append([
                "type": "actions",
                "id": "wifi-schedule-toolbar",
                "items": toolbarItems,
            ])
        }

        // 3. Allowed Wi-Fi SSID allowlist section (live current Wi-Fi + 1-click add + list manager)
        blocks.append(
            allowedWifiSectionBlock(
                config: config,
                hardware: hardware,
                snapshot: snapshot,
                locale: locale
            )
        )

        // 4. Weekly 7-day coverage bars (when rules exist)
        if hasRules {
            let workSummary = ScheduleWeekdays.summary(config.workdays, locale: locale)
            let barItems: [[String: Any]] = snapshot.weeklyCoverage.map { day in
                [
                    "id": "weekday-\(day.isoWeekday)",
                    "label": ScheduleWeekdays.shortBarLabel(day.isoWeekday, locale: locale),
                    "fraction": day.fraction,
                    "valueText": ScheduleTime.formatDurationHours(minutes: day.offlineMinutes),
                    "tone": day.isToday ? "accent" : "neutral",
                ]
            }
            blocks.append([
                "type": "bars",
                "id": "wifi-schedule-weekly-bars",
                "title": locale.t("本周断网覆盖", "Weekly Offline Coverage"),
                "subtitle": locale.t("工作日：\(workSummary)", "Workdays: \(workSummary)"),
                "items": barItems,
            ])
        }

        // 5. Rules list or empty state
        if !hasRules {
            blocks.append([
                "type": "empty",
                "id": "wifi-schedule-rules-empty",
                "systemImage": "wifi.slash",
                "title": locale.t("尚未添加定时断网规则", "No Wi-Fi Schedules Configured"),
                "message": locale.t(
                    "可一键启用推荐工作日计划（22:30 自动关闭、次日 08:30 自动开启），或点击右上角「新增规则」自定义时间与工作日。",
                    "Apply the default workday plan (22:30 off, 08:30 next-day recovery) or click Add Rule to customize."
                ),
                "action": [
                    "id": "apply-preset",
                    "title": locale.t("一键启用工作日计划（22:30–08:30）", "Add Workday Plan (22:30–08:30)"),
                    "systemImage": "plus",
                    "style": "primary",
                ],
            ])
        } else {
            blocks.append([
                "type": "list",
                "id": "wifi-schedule-rules-list",
                "title": locale.t("定时规则", "Schedules"),
                "layout": "compact",
                "rows": config.rules.map { pageRuleRow($0, workdays: config.workdays, locale: locale) },
            ])
        }

        // 6. Recent execution logs
        let recentLogs = Array(config.logs.prefix(10))
        if !recentLogs.isEmpty {
            blocks.append([
                "type": "list",
                "id": "wifi-schedule-activity-log",
                "title": locale.t("最近执行记录", "Recent Activity"),
                "layout": "compact",
                "rows": recentLogs.map { logRow($0, locale: locale, calendar: calendar) },
            ])
        }

        let formatter = ISO8601DateFormatter()
        return [
            "title": locale.t("定时断网", "Wi-Fi Schedule"),
            "subtitle": subtitle,
            "headerActions": headerActions,
            "blocks": blocks,
            "refreshedAt": formatter.string(from: now),
        ]
    }

    // MARK: - Allowed Wi-Fi Section & Forms

    private static func allowedWifiSectionBlock(
        config: WifiScheduleConfig,
        hardware: WifiHardwareStatus,
        snapshot: ScheduleSnapshot,
        locale: ScheduleLocale
    ) -> [String: Any] {
        // Row 1: Current Wi-Fi + direct 1-click "一键加入名单" or Location authorization
        let currentTitle: String
        let currentSubtitle: String
        let currentAction: [String: Any]
        var currentBadge: String?
        var currentBadgeTone = "neutral"

        if !hardware.hasWifiInterface {
            currentTitle = locale.t("当前 Wi-Fi：未检测到网卡", "Current Wi-Fi: Unavailable")
            currentSubtitle = locale.t("当前 Mac 未发现可用 Wi-Fi 硬件接口", "No Wi-Fi hardware interface detected")
            currentAction = [
                "id": "refresh-wifi",
                "title": locale.t("重新检测", "Refresh"),
                "style": "quiet",
            ]
        } else if !hardware.isPowerOn {
            currentTitle = locale.t("当前 Wi-Fi：已关闭", "Current Wi-Fi: Off")
            if snapshot.isPendingWifiRecovery {
                currentSubtitle = locale.t("已按限定名单断网，到达开启时间将自动恢复", "Disconnected per allowlist; will auto-restore on schedule")
                currentBadge = locale.t("待恢复", "Pending On")
            } else {
                currentSubtitle = locale.t("开启并连接目标 Wi-Fi 后可一键加入名单", "Turn on and join your target Wi-Fi to add it in 1 click")
            }
            currentAction = [
                "id": "wifi-on",
                "title": locale.t("开启 Wi-Fi", "Turn On"),
                "systemImage": "wifi",
                "style": "quiet",
            ]
        } else if let ssid = hardware.currentSSID {
            currentTitle = locale.t("当前 Wi-Fi：\(ssid)", "Current Wi-Fi: \(ssid)")
            switch snapshot.wifiMatchStatus {
            case .unrestricted:
                currentSubtitle = locale.t("未限定名单（任意 Wi-Fi 均生效）· 点击右侧可一键设为限定 Wi-Fi", "No allowlist set (active on all Wi-Fi) · Tap to restrict to this Wi-Fi")
                currentAction = [
                    "id": "add-current-wifi",
                    "title": locale.t("一键加入名单", "Add to List"),
                    "systemImage": "plus",
                    "style": "secondary",
                    "payload": ["ssid": ssid],
                ]
            case .matched:
                currentSubtitle = locale.t("已命中生效名单 · 定时开关正常生效", "Matched allowlist · Schedules active")
                currentBadge = locale.t("已命中", "Matched")
                currentBadgeTone = "accent"
                currentAction = [
                    "id": "remove-current-wifi",
                    "title": locale.t("移出名单", "Remove"),
                    "style": "quiet",
                    "payload": ["ssid": ssid],
                ]
            case .notMatched:
                currentSubtitle = locale.t("不在生效名单内 · 定时开关不生效", "Not in allowlist · Schedules inactive")
                currentBadge = locale.t("非名单", "Other")
                currentAction = [
                    "id": "add-current-wifi",
                    "title": locale.t("一键加入名单", "Add to List"),
                    "systemImage": "plus",
                    "style": "secondary",
                    "payload": ["ssid": ssid],
                ]
            case .unavailable:
                currentSubtitle = locale.t("需要授权读取 Wi-Fi 名称", "Authorization needed to read Wi-Fi name")
                currentAction = [
                    "id": "request-wifi-auth",
                    "title": locale.t("授权读取", "Authorize"),
                    "style": "secondary",
                ]
            }
        } else if hardware.locationAuthStatus == .authorized {
            currentTitle = locale.t("当前 Wi-Fi：未连接网络", "Current Wi-Fi: Not Connected")
            currentSubtitle = config.hasWifiRestriction
                ? locale.t("尚未连接任何 Wi-Fi · 定时开关暂不生效", "Not connected to any Wi-Fi · Schedules inactive")
                : locale.t("连接 Wi-Fi 后将自动显示名称并支持一键加入名单", "Connect to a Wi-Fi network to add it in 1 click")
            currentAction = [
                "id": "refresh-wifi",
                "title": locale.t("重新检测", "Refresh"),
                "style": "quiet",
            ]
        } else {
            currentTitle = locale.t("当前 Wi-Fi：需授权读取名称", "Current Wi-Fi: Permission Needed")
            currentBadge = locale.t("需授权", "Auth")
            currentBadgeTone = config.hasWifiRestriction ? "warning" : "neutral"
            switch hardware.locationAuthStatus {
            case .notDetermined:
                currentSubtitle = locale.t(
                    "macOS 14+ 读取当前 Wi-Fi 名称需授予定位服务（仅识别 Wi-Fi，不上传位置）",
                    "macOS 14+ requires Location Services to read Wi-Fi SSID (never uploads location)"
                )
                currentAction = [
                    "id": "request-wifi-auth",
                    "title": locale.t("授权读取 Wi-Fi", "Authorize"),
                    "systemImage": "location",
                    "style": "secondary",
                ]
            case .denied, .restricted, .disabled:
                currentSubtitle = locale.t(
                    "请在「系统设置 → 隐私与安全性 → 定位服务」中开启 AI Bro 后重试",
                    "Enable AI Bro in System Settings → Privacy & Security → Location Services"
                )
                currentAction = [
                    "id": "request-wifi-auth",
                    "title": locale.t("打开定位设置", "Open Settings"),
                    "systemImage": "gear",
                    "style": "secondary",
                ]
            case .hostUpgradeRequired:
                currentSubtitle = locale.t(
                    "需升级 AI Bro 基座以授权自动读取当前 Wi-Fi；下方可先从本机已保存 Wi-Fi 挑选或手动录入",
                    "Upgrade AI Bro Host to auto-detect current SSID; you can still pick saved Wi-Fi below"
                )
                currentAction = [
                    "id": "refresh-wifi",
                    "title": locale.t("重新检测", "Refresh"),
                    "style": "quiet",
                ]
            case .authorized:
                currentSubtitle = locale.t("未连接到 Wi-Fi 网络", "Not connected to Wi-Fi")
                currentAction = [
                    "id": "refresh-wifi",
                    "title": locale.t("重新检测", "Refresh"),
                    "style": "quiet",
                ]
            }
        }

        var currentRow: [String: Any] = [
            "id": "allowed-wifi-current-row",
            "symbol": "wifi",
            "title": currentTitle,
            "subtitle": currentSubtitle,
            "badgeTone": currentBadgeTone,
            "action": currentAction,
        ]
        if let currentBadge {
            currentRow["badge"] = currentBadge
        }

        // Row 2: Allowed Wi-Fi list + form editor
        let listSummary = formatAllowedSSIDSummary(config.allowedSSIDs, locale: locale)
        let listTitle = config.allowedSSIDs.isEmpty
            ? locale.t("限定 Wi-Fi 名单（未限定）", "Allowed Wi-Fi List (All)")
            : locale.t("限定 Wi-Fi 名单（\(config.allowedSSIDs.count) 个）", "Allowed Wi-Fi List (\(config.allowedSSIDs.count))")
        let listSubtitle = config.allowedSSIDs.isEmpty
            ? locale.t("未限定时在任意 Wi-Fi 均生效；录入后仅连接名单内 Wi-Fi 才触发定时开关", "Active on all Wi-Fi when empty; add Wi-Fi names to restrict schedules")
            : listSummary

        var listRow: [String: Any] = [
            "id": "allowed-wifi-list-row",
            "symbol": "checklist",
            "title": listTitle,
            "subtitle": listSubtitle,
            "badgeTone": "neutral",
            "action": editAllowedWifisAction(config: config, hardware: hardware, locale: locale),
        ]
        if config.allowedSSIDs.isEmpty {
            listRow["value"] = locale.t("全部 Wi-Fi", "All")
        }

        return [
            "type": "list",
            "id": "wifi-schedule-allowed-wifi",
            "title": locale.t("限定 Wi-Fi 名单", "Allowed Wi-Fi Networks"),
            "layout": "compact",
            "rows": [currentRow, listRow],
        ]
    }

    private static func editAllowedWifisAction(
        config: WifiScheduleConfig,
        hardware: WifiHardwareStatus,
        locale: ScheduleLocale
    ) -> [String: Any] {
        var fields: [[String: Any]] = [
            [
                "key": "allowedSSIDs",
                "label": locale.t("限定 Wi-Fi 名称（每行一个）", "Allowed Wi-Fi Names (one per line)"),
                "kind": "multiline",
                "placeholder": locale.t("例如：\nCompany-5G\nOffice Wi-Fi", "e.g.\nCompany-5G\nOffice Wi-Fi"),
                "defaultValue": config.allowedSSIDs.joined(separator: "\n"),
                "required": false,
            ],
        ]

        if let currentSSID = hardware.currentSSID,
           !WifiSSIDMatcher.contains(ssid: currentSSID, in: config.allowedSSIDs) {
            fields.append([
                "key": "addCurrentWifi",
                "label": locale.t("加入当前 Wi-Fi（\(currentSSID)）", "Add Current Wi-Fi (\(currentSSID))"),
                "kind": "toggle",
                "defaultValue": false,
            ])
        }

        let pickableSaved = hardware.savedSSIDs.filter { saved in
            !WifiSSIDMatcher.contains(ssid: saved, in: config.allowedSSIDs)
        }
        if !pickableSaved.isEmpty {
            var choices: [[String: Any]] = [
                ["value": "__none__", "label": locale.t("不添加", "None")],
            ]
            for ssid in pickableSaved.prefix(15) {
                choices.append(["value": ssid, "label": ssid])
            }
            fields.append([
                "key": "pickSavedWifi",
                "label": locale.t("从本机已保存 Wi-Fi 快速添加", "Quick-Add Saved Wi-Fi"),
                "kind": "choice",
                "defaultValue": "__none__",
                "choices": choices,
            ])
        }

        if !config.allowedSSIDs.isEmpty {
            fields.append([
                "key": "clearAllowedWifis",
                "label": locale.t("清空名单（恢复在全部 Wi-Fi 生效）", "Clear List (Run on All Wi-Fi)"),
                "kind": "toggle",
                "defaultValue": false,
            ])
        }

        let subtitle: String = {
            if let current = hardware.currentSSID {
                return locale.t(
                    "当前连接：\(current)。到预定时间时，仅当本机连接名单内 Wi-Fi 才自动开关；留空则在全部 Wi-Fi 生效。",
                    "Connected to \(current). Schedules only activate on listed Wi-Fi networks; leave blank for all."
                )
            }
            return locale.t(
                "每行填写一个 Wi-Fi 名称（支持含空格名称）；到预定时间仅连接名单内 Wi-Fi 才生效，留空则在全部 Wi-Fi 生效。",
                "Enter one Wi-Fi name per line (spaces supported). Schedules only run on listed Wi-Fi; leave blank for all."
            )
        }()

        return [
            "id": "edit-allowed-wifis",
            "title": config.allowedSSIDs.isEmpty
                ? locale.t("编辑名单", "Edit List")
                : locale.t("管理名单", "Manage"),
            "style": "quiet",
            "form": [
                "title": locale.t("限定 Wi-Fi 名单", "Allowed Wi-Fi List"),
                "subtitle": subtitle,
                "submitTitle": locale.t("保存", "Save"),
                "fields": fields,
            ],
        ]
    }

    private static func formatAllowedSSIDSummary(_ ssids: [String], locale: ScheduleLocale) -> String {
        guard !ssids.isEmpty else { return locale.t("无", "None") }
        let shown = Array(ssids.prefix(3))
        let joined = locale.t(shown.joined(separator: "、"), shown.joined(separator: ", "))
        if ssids.count > 3 {
            return locale.t("\(joined) 等 \(ssids.count) 个", "\(joined) +\(ssids.count - 3)")
        }
        return joined
    }

    private static func editWorkdaysAction(workdays: [Int], locale: ScheduleLocale) -> [String: Any] {
        let daySet = Set(workdays)
        let keys = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
        let fields: [[String: Any]] = (1...7).map { iso in
            [
                "key": keys[iso - 1],
                "label": ScheduleWeekdays.fullName(iso, locale: locale),
                "kind": "toggle",
                "defaultValue": daySet.contains(iso),
            ]
        }

        return [
            "id": "edit-workdays",
            "title": locale.t("自定义工作日", "Workdays"),
            "systemImage": "calendar",
            "style": "secondary",
            "form": [
                "title": locale.t("自定义工作日", "Custom Workdays"),
                "subtitle": locale.t(
                    "勾选需要按工作日执行的星期；修改后将同步应用到所有「自定义工作日」与「非工作日」规则。",
                    "Select which days count as workdays. Rules using Workdays or Non-Workdays update automatically."
                ),
                "submitTitle": locale.t("保存工作日", "Save Workdays"),
                "fields": fields,
            ],
        ]
    }

    private static func addRuleAction(workdays: [Int], locale: ScheduleLocale, style: String) -> [String: Any] {
        [
            "id": "add-rule",
            "title": locale.t("新增规则", "Add Rule"),
            "systemImage": "plus",
            "style": style,
            "form": ruleFormSpec(existing: nil, workdays: workdays, locale: locale),
        ]
    }

    private static func editRuleAction(_ rule: WifiScheduleRule, workdays: [Int], locale: ScheduleLocale) -> [String: Any] {
        [
            "id": "edit-rule-\(rule.id)",
            "title": locale.t("编辑", "Edit"),
            "style": "quiet",
            "payload": ["ruleId": rule.id],
            "form": ruleFormSpec(existing: rule, workdays: workdays, locale: locale),
        ]
    }

    private static func ruleFormSpec(
        existing: WifiScheduleRule?,
        workdays: [Int],
        locale: ScheduleLocale
    ) -> [String: Any] {
        let offDefault = existing?.offTimeMinutes.map(ScheduleTime.formatClockMinutes) ?? (existing == nil ? "22:30" : "")
        let onDefault = existing?.onTimeMinutes.map(ScheduleTime.formatClockMinutes) ?? (existing == nil ? "08:30" : "")
        let scopeDefault = (existing?.dayScope ?? .workdays).rawValue
        let customDaysDefault = existing.map { $0.customWeekdays.map(String.init).joined(separator: ",") } ?? ""

        let scopeChoices: [[String: Any]] = RuleDayScope.allCases.map { scope in
            [
                "value": scope.rawValue,
                "label": scope.title(workdays: workdays, locale: locale),
            ]
        }

        var fields: [[String: Any]] = [
            [
                "key": "name",
                "label": locale.t("规则名称（选填）", "Rule Name (Optional)"),
                "kind": "text",
                "placeholder": locale.t("例如：下班断网、午休专注", "e.g. After-Hours Offline"),
                "defaultValue": existing?.name ?? "",
                "required": false,
            ],
            [
                "key": "offTime",
                "label": locale.t("自动关闭 Wi-Fi（HH:mm）", "Auto-Off Time (HH:mm)"),
                "kind": "text",
                "placeholder": "22:30",
                "defaultValue": offDefault,
                "required": false,
            ],
            [
                "key": "onTime",
                "label": locale.t("自动开启 Wi-Fi（HH:mm，早于关闭则次日恢复）", "Auto-On Time (HH:mm; earlier = next day)"),
                "kind": "text",
                "placeholder": "08:30",
                "defaultValue": onDefault,
                "required": false,
            ],
            [
                "key": "dayScope",
                "label": locale.t("生效日期", "Active Days"),
                "kind": "choice",
                "defaultValue": scopeDefault,
                "choices": scopeChoices,
            ],
            [
                "key": "customWeekdays",
                "label": locale.t("指定星期（仅选「指定星期」时生效）", "Custom Weekdays (for Custom days scope)"),
                "kind": "text",
                "placeholder": locale.t("例如：1,3,5 或 1-5 或 周一、三、五", "e.g. 1,3,5 or 1-5 or Mon,Wed,Fri"),
                "defaultValue": customDaysDefault,
                "required": false,
            ],
            [
                "key": "enabled",
                "label": locale.t("启用该规则", "Enable Rule"),
                "kind": "toggle",
                "defaultValue": existing?.enabled ?? true,
            ],
        ]

        if existing != nil {
            fields.append([
                "key": "deleteRule",
                "label": locale.t("删除该规则", "Delete Rule"),
                "kind": "toggle",
                "defaultValue": false,
            ])
        }

        return [
            "title": existing == nil
                ? locale.t("新增定时断网规则", "New Wi-Fi Schedule")
                : locale.t("编辑定时规则", "Edit Wi-Fi Schedule"),
            "subtitle": locale.t(
                "关闭与开启时间至少填一项；若开启时间早于关闭时间（如 22:30 → 08:30），将在次日自动恢复开启。",
                "Enter at least one time. If Auto-On is earlier than Auto-Off (e.g. 22:30 → 08:30), Wi-Fi restores the next morning."
            ),
            "submitTitle": locale.t("保存", "Save"),
            "fields": fields,
        ]
    }

    // MARK: - Subtitles & Metric Cards

    /// Concise single-line Hero subtitle for the 380pt popover — never repeats next-event clock times
    /// already displayed in the Bento KPI cards below.
    private static func buildPopoverHeroSubtitle(
        config: WifiScheduleConfig,
        hardware: WifiHardwareStatus,
        snapshot: ScheduleSnapshot,
        locale: ScheduleLocale
    ) -> String {
        if config.globalPaused {
            return locale.t("自动定时已暂停 · 仅保留手动控制", "Schedules paused · Manual control only")
        }
        if snapshot.isTodaySkipped {
            return locale.t("今日已跳过全部定时 · 明日 00:00 恢复", "Skipped today · Resumes 00:00")
        }
        if snapshot.isManualOverride {
            return locale.t("手动接管中 · 本时段不再自动断网", "Manual override · Won't re-disconnect")
        }
        switch snapshot.wifiMatchStatus {
        case .unavailable:
            return locale.t("已限定名单 · 需授权读取当前 Wi-Fi", "Allowlist active · Authorize Wi-Fi read")
        case .notMatched:
            if snapshot.isPendingWifiRecovery {
                return locale.t("已按限定名单断网 · 等待定时恢复开启", "Offline per allowlist · Awaiting auto-on")
            }
            if hardware.isPowerOn {
                return locale.t("不在限定名单内 · 定时开关暂不生效", "Not in allowlist · Schedules inactive")
            }
        case .matched:
            if config.rules.isEmpty {
                return locale.t("已命中限定名单 · 启用计划后即生效", "In allowlist · Ready once a plan is added")
            }
            let workdays = ScheduleWeekdays.summary(config.workdays, locale: locale)
            return locale.t("工作日 \(workdays) · 定时生效中", "Workdays \(workdays) · Schedules active")
        case .unrestricted:
            break
        }
        if !hardware.isPowerOn, snapshot.activeOfflineInterval != nil {
            return locale.t("按计划断网中 · 将按时自动恢复开启", "Scheduled offline · Auto-on armed")
        }
        if config.rules.isEmpty {
            if hardware.hasActiveEthernet {
                return locale.t("仅控制本机 Wi-Fi · 有线网络不受影响", "Controls Wi-Fi only · Ethernet untouched")
            }
            return locale.t("尚未配置定时 · 默认对全部 Wi-Fi 生效", "No schedule yet · Applies to all Wi-Fi")
        }
        let workdays = ScheduleWeekdays.summary(config.workdays, locale: locale)
        return locale.t("全部 Wi-Fi 生效 · 工作日 \(workdays)", "All Wi-Fi · Workdays \(workdays)")
    }

    private static func popoverWifiScopeRow(
        config: WifiScheduleConfig,
        hardware: WifiHardwareStatus,
        snapshot: ScheduleSnapshot,
        locale: ScheduleLocale
    ) -> [String: Any]? {
        guard hardware.hasWifiInterface else { return nil }

        // 1. Power ON + known current SSID
        if hardware.isPowerOn, let ssid = hardware.currentSSID {
            if config.hasWifiRestriction {
                let count = config.allowedSSIDs.count
                let listPreview = config.allowedSSIDs.prefix(2).joined(separator: "、")
                let moreSuffix = count > 2 ? locale.t(" 等", "…") : ""
                if snapshot.wifiMatchStatus.isMatched {
                    return [
                        "id": "popover-wifi-scope-row",
                        "symbol": "checkmark.shield",
                        "title": locale.t("限定名单（\(count) 个）", "Allowlist (\(count))"),
                        "subtitle": "\(listPreview)\(moreSuffix)",
                        "badge": locale.t("已命中", "Matched"),
                        "badgeTone": "success",
                        "action": [
                            "id": "remove-current-wifi",
                            "title": locale.t("移出", "Remove"),
                            "style": "quiet",
                            "payload": ["ssid": ssid],
                        ],
                    ]
                }
                return [
                    "id": "popover-wifi-scope-row",
                    "symbol": "shield.slash",
                    "title": locale.t("限定名单（\(count) 个）", "Allowlist (\(count))"),
                    "subtitle": locale.t("仅限：\(listPreview)\(moreSuffix)", "Only: \(listPreview)\(moreSuffix)"),
                    "badgeTone": "neutral",
                    "action": [
                        "id": "add-current-wifi",
                        "title": locale.t("加入名单", "Add"),
                        "systemImage": "plus",
                        "style": "secondary",
                        "payload": ["ssid": ssid],
                    ],
                ]
            }

            // Unrestricted (empty allowlist) -> explicit "仅限此网" avoids silent scope-flip surprise.
            return [
                "id": "popover-wifi-scope-row",
                "symbol": "wifi",
                "title": locale.t("生效范围：全部 Wi-Fi", "Scope: All Wi-Fi"),
                "subtitle": locale.t("点击可将定时限定在当前 Wi-Fi", "Restrict schedules to this Wi-Fi"),
                "badgeTone": "neutral",
                "action": [
                    "id": "add-current-wifi",
                    "title": locale.t("仅限此网", "Limit Here"),
                    "systemImage": "plus",
                    "style": "secondary",
                    "payload": ["ssid": ssid],
                ],
            ]
        }

        // 2. Power ON + SSID unread because Location permission not granted yet
        if hardware.isPowerOn,
           hardware.locationAuthStatus != .authorized,
           hardware.locationAuthStatus != .hostUpgradeRequired {
            let needsAllow = hardware.locationAuthStatus == .notDetermined
            var row: [String: Any] = [
                "id": "popover-wifi-scope-row",
                "symbol": "location",
                "title": config.hasWifiRestriction
                    ? locale.t("限定名单（\(config.allowedSSIDs.count) 个）", "Allowlist (\(config.allowedSSIDs.count))")
                    : locale.t("识别当前 Wi-Fi", "Detect Current Wi-Fi"),
                "subtitle": needsAllow
                    ? locale.t("授权后可按 Wi-Fi 名称一键限定", "Authorize to detect and allowlist Wi-Fi")
                    : locale.t("请在定位服务中开启 AI Bro", "Enable AI Bro in Location Services"),
                "badgeTone": config.hasWifiRestriction ? "warning" : "neutral",
                "action": [
                    "id": "request-wifi-auth",
                    "title": needsAllow ? locale.t("授权读取", "Allow") : locale.t("定位设置", "Settings"),
                    "style": "secondary",
                ],
            ]
            if config.hasWifiRestriction {
                row["badge"] = locale.t("需授权", "Auth")
            }
            return row
        }

        // 3. Power OFF or disconnected — only surface row when allowlist is active.
        guard config.hasWifiRestriction else { return nil }
        let preview = config.allowedSSIDs.prefix(2).joined(separator: "、")
        let more = config.allowedSSIDs.count > 2 ? locale.t(" 等", "…") : ""
        var row: [String: Any] = [
            "id": "popover-wifi-scope-row",
            "symbol": "checkmark.shield",
            "title": locale.t("限定名单（\(config.allowedSSIDs.count) 个）", "Allowlist (\(config.allowedSSIDs.count))"),
            "subtitle": snapshot.isPendingWifiRecovery
                ? locale.t("已按名单断网，等待次日定时开启", "Offline per list · Awaiting auto-on")
                : "\(preview)\(more)",
            "badgeTone": "neutral",
        ]
        if snapshot.isPendingWifiRecovery {
            row["value"] = locale.t("待恢复", "Pending")
        }
        return row
    }

    private static func buildHeroSubtitle(
        config: WifiScheduleConfig,
        hardware: WifiHardwareStatus,
        snapshot: ScheduleSnapshot,
        locale: ScheduleLocale,
        now: Date,
        calendar: Calendar
    ) -> String {
        if config.globalPaused {
            return locale.t("自动调度已暂停，仅保留手动控制", "Schedules paused; manual control only")
        }
        if snapshot.isTodaySkipped {
            return locale.t("今日已跳过全部定时，明日 00:00 恢复", "Skipped today; resumes tomorrow 00:00")
        }
        switch snapshot.wifiMatchStatus {
        case .unavailable:
            return locale.t("已限定 Wi-Fi 名单，需授权读取当前 Wi-Fi 名称", "Authorize Location Services to match Wi-Fi name")
        case let .notMatched(current):
            if snapshot.isPendingWifiRecovery, let nextOn = snapshot.nextTurnOn {
                let rel = ScheduleTime.relativeDayLabel(for: nextOn.scheduledAt, now: now, locale: locale, calendar: calendar)
                let clock = ScheduleTime.formatClockDate(nextOn.scheduledAt, calendar: calendar)
                return locale.t("已按名单计划断网 · \(rel) \(clock) 自动开启", "Disconnected per allowlist · Auto-on \(rel) \(clock)")
            }
            if hardware.isPowerOn {
                let nameHint = current ?? locale.t("未连接", "Disconnected")
                return locale.t("「\(nameHint)」不在生效名单内 · 定时不生效", "\"\(nameHint)\" not in list · Schedules inactive")
            }
        case .unrestricted, .matched:
            break
        }
        if snapshot.isManualOverride {
            if let nextOn = snapshot.nextTurnOn {
                let clock = ScheduleTime.formatClockDate(nextOn.scheduledAt, calendar: calendar)
                return locale.t("手动接管中 · 不重复断网（计划 \(clock) 结束）", "Manual override · won't re-disconnect (ends \(clock))")
            }
            return locale.t("手动接管中 · 定时不干扰当前连接", "Manual override · won't force disconnect")
        }
        if let next = snapshot.nextEvent {
            let rel = ScheduleTime.relativeDayLabel(for: next.scheduledAt, now: now, locale: locale, calendar: calendar)
            let clock = ScheduleTime.formatClockDate(next.scheduledAt, calendar: calendar)
            let verb = next.action == .turnOff ? locale.t("自动关闭", "Auto-Off") : locale.t("自动开启", "Auto-On")
            let snoozeTag = next.isSnoozed ? locale.t("（已延后）", " (snoozed)") : ""
            if case let .matched(ssid) = snapshot.wifiMatchStatus {
                return locale.t(
                    "命中「\(ssid)」· \(rel) \(clock) \(verb)\(snoozeTag)",
                    "Matched \(ssid) · \(rel) \(clock) \(verb)\(snoozeTag)"
                )
            }
            return "\(rel) \(clock) \(verb)\(snoozeTag) · \(next.ruleName)"
        }
        if hardware.hasActiveEthernet {
            return locale.t("仅控制本机 Wi-Fi，有线网络不受影响", "Controls Wi-Fi only; wired Ethernet stays on")
        }
        return locale.t("暂无生效中的定时计划", "No active schedule")
    }

    private static func buildPageSubtitle(
        config: WifiScheduleConfig,
        hardware: WifiHardwareStatus,
        snapshot: ScheduleSnapshot,
        locale: ScheduleLocale,
        now: Date,
        calendar: Calendar
    ) -> String {
        let iface = hardware.interfaceName.map { "（\($0)）" } ?? ""
        let ifaceEn = hardware.interfaceName.map { " (\($0))" } ?? ""
        let base: String
        if !hardware.hasWifiInterface {
            base = locale.t("未检测到本机 Wi-Fi 网卡", "No local Wi-Fi interface detected")
        } else {
            let state = hardware.isPowerOn
                ? locale.t("Wi-Fi 已开启\(iface)", "Wi-Fi On\(ifaceEn)")
                : locale.t("Wi-Fi 已关闭\(iface)", "Wi-Fi Off\(ifaceEn)")
            let tail = buildHeroSubtitle(
                config: config,
                hardware: hardware,
                snapshot: snapshot,
                locale: locale,
                now: now,
                calendar: calendar
            )
            base = "\(state) · \(tail)"
        }
        if hardware.hasActiveEthernet {
            return locale.t("\(base) · 仅控制 Wi-Fi", "\(base) · Wi-Fi only")
        }
        return base
    }

    private static func wifiStatusMetricCard(
        config: WifiScheduleConfig,
        hardware: WifiHardwareStatus,
        snapshot: ScheduleSnapshot,
        locale: ScheduleLocale
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "kpi-wifi-status",
            "label": locale.t("本机 Wi-Fi", "Local Wi-Fi"),
            "tone": "neutral",
        ]

        if !hardware.hasWifiInterface {
            card["value"] = "—"
            card["badge"] = locale.t("无网卡", "Missing")
            card["badgeTone"] = "warning"
            card["detail"] = locale.t("未发现 Wi-Fi 接口", "No Wi-Fi hardware")
            return card
        }

        card["value"] = hardware.isPowerOn ? locale.t("已开启", "On") : locale.t("已关闭", "Off")
        if let err = hardware.lastError {
            card["badge"] = err == .noInterface ? locale.t("无网卡", "Missing") : locale.t("受限", "Blocked")
            card["badgeTone"] = "critical"
        } else if let iface = hardware.interfaceName {
            card["badge"] = iface
            card["badgeTone"] = "neutral"
        }

        if snapshot.isManualOverride {
            card["detail"] = locale.t("手动接管中 · 不重复强制断网", "Manual override · stays connected")
        } else if !hardware.isPowerOn, let active = snapshot.activeOfflineInterval {
            card["detail"] = locale.t("按计划断网中 · \(active.startRuleName)", "Scheduled offline · \(active.startRuleName)")
        } else if let ssid = hardware.currentSSID, hardware.isPowerOn {
            card["detail"] = locale.t("当前连接：\(ssid)", "Connected: \(ssid)")
        } else if hardware.hasActiveEthernet {
            card["detail"] = locale.t("仅控制 Wi-Fi（有线网保持连接）", "Wi-Fi only (Ethernet untouched)")
        } else if config.globalPaused {
            card["detail"] = locale.t("自动定时已暂停", "Auto-schedule paused")
        } else {
            card["detail"] = locale.t("实时监测中", "Live monitor")
        }

        return card
    }

    private static func nextActionMetricCard(
        config: WifiScheduleConfig,
        hardware: WifiHardwareStatus,
        snapshot: ScheduleSnapshot,
        locale: ScheduleLocale,
        now: Date,
        calendar: Calendar
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "kpi-next-action",
            "label": locale.t("下次执行", "Next Action"),
            "tone": "neutral",
        ]

        if config.globalPaused {
            card["value"] = "—"
            card["badge"] = locale.t("已暂停", "Paused")
            card["badgeTone"] = "warning"
            card["detail"] = locale.t("手动恢复后重新计时", "Resume to re-arm schedule")
            return card
        }

        guard let next = snapshot.nextEvent else {
            card["value"] = "—"
            card["detail"] = snapshot.isTodaySkipped
                ? locale.t("今日已跳过，暂无后续计划", "Skipped today; none upcoming")
                : locale.t("添加并启用规则后自动计时", "Enable a rule to schedule")
            return card
        }

        let clock = ScheduleTime.formatClockDate(next.scheduledAt, calendar: calendar)
        let rel = ScheduleTime.relativeDayLabel(for: next.scheduledAt, now: now, locale: locale, calendar: calendar)
        let lead = next.scheduledAt.timeIntervalSince(now)
        let countdown = ScheduleTime.formatCountdown(seconds: lead, locale: locale)

        card["value"] = clock
        if !snapshot.wifiMatchStatus.isAllowedForScheduledOff && !snapshot.isPendingWifiRecovery {
            if case .unavailable = snapshot.wifiMatchStatus {
                card["badge"] = locale.t("需授权", "Auth")
                card["badgeTone"] = "warning"
                card["detail"] = locale.t("授权读取 Wi-Fi 后按名单生效", "Authorize Wi-Fi read to activate")
            } else {
                card["badge"] = locale.t("非名单", "Other")
                card["badgeTone"] = "neutral"
                card["detail"] = locale.t("\(rel) · 当前 Wi-Fi 不在名单，不触发", "\(rel) · Wi-Fi not in list, inactive")
            }
            return card
        }

        if next.action == .turnOff {
            card["badge"] = locale.t("关闭", "Off")
            card["badgeTone"] = (lead <= 900 && hardware.isPowerOn) ? "warning" : "neutral"
        } else {
            card["badge"] = locale.t("开启", "On")
            card["badgeTone"] = !hardware.isPowerOn ? "accent" : "neutral"
        }

        let snoozeSuffix = next.isSnoozed ? locale.t(" · 已延后", " · snoozed") : ""
        card["detail"] = locale.t(
            "\(rel) · \(countdown)后 · \(next.ruleName)\(snoozeSuffix)",
            "\(rel) · in \(countdown) · \(next.ruleName)\(snoozeSuffix)"
        )
        return card
    }

    private static func workdaysMetricCard(
        config: WifiScheduleConfig,
        snapshot: ScheduleSnapshot,
        locale: ScheduleLocale
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "kpi-workdays",
            "label": locale.t("自定义工作日", "Workdays"),
            "value": ScheduleWeekdays.summary(config.workdays, locale: locale),
            "tone": "neutral",
        ]

        if config.globalPaused {
            card["badge"] = locale.t("已暂停", "Paused")
            card["badgeTone"] = "warning"
        } else if snapshot.isTodaySkipped {
            card["badge"] = locale.t("今日跳过", "Skipped")
            card["badgeTone"] = "warning"
        }

        let dayKind = snapshot.isTodayWorkday
            ? locale.t("今日为工作日", "Workday today")
            : locale.t("今日非工作日", "Off-day today")
        if snapshot.totalRuleCount == 0 {
            card["detail"] = dayKind
        } else {
            card["detail"] = locale.t(
                "\(snapshot.enabledRuleCount)/\(snapshot.totalRuleCount) 规则启用 · \(dayKind)",
                "\(snapshot.enabledRuleCount)/\(snapshot.totalRuleCount) active · \(dayKind)"
            )
        }
        return card
    }

    private static func nextOffMetricCard(
        config: WifiScheduleConfig,
        snapshot: ScheduleSnapshot,
        locale: ScheduleLocale,
        now: Date,
        calendar: Calendar
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "popover-kpi-next-off",
            "label": locale.t("下次关闭", "Next Off"),
            "tone": "neutral",
        ]
        if config.globalPaused {
            card["value"] = "—"
            card["detail"] = locale.t("定时已暂停", "Paused")
            return card
        }
        guard let nextOff = snapshot.nextTurnOff else {
            card["value"] = "—"
            card["detail"] = locale.t("无待执行关闭", "None scheduled")
            return card
        }
        let clock = ScheduleTime.formatClockDate(nextOff.scheduledAt, calendar: calendar)
        let rel = ScheduleTime.relativeDayLabel(for: nextOff.scheduledAt, now: now, locale: locale, calendar: calendar)
        let lead = nextOff.scheduledAt.timeIntervalSince(now)
        card["value"] = clock
        if !snapshot.wifiMatchStatus.isAllowedForScheduledOff {
            card["badge"] = locale.t("不生效", "Off")
            card["badgeTone"] = "neutral"
        } else if lead <= 300 {
            card["badge"] = ScheduleTime.formatCompactCountdown(seconds: lead)
            card["badgeTone"] = "warning"
        } else if nextOff.isSnoozed {
            card["badge"] = locale.t("已延后", "Snoozed")
            card["badgeTone"] = "accent"
        }
        card["detail"] = "\(rel) · \(nextOff.ruleName)"
        return card
    }

    private static func nextOnMetricCard(
        config: WifiScheduleConfig,
        snapshot: ScheduleSnapshot,
        locale: ScheduleLocale,
        now: Date,
        calendar: Calendar
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "popover-kpi-next-on",
            "label": locale.t("下次开启", "Next On"),
            "tone": "neutral",
        ]
        if config.globalPaused {
            card["value"] = "—"
            card["detail"] = locale.t("定时已暂停", "Paused")
            return card
        }
        guard let nextOn = snapshot.nextTurnOn else {
            card["value"] = "—"
            card["detail"] = locale.t("无待执行开启", "None scheduled")
            return card
        }
        let clock = ScheduleTime.formatClockDate(nextOn.scheduledAt, calendar: calendar)
        let rel = ScheduleTime.relativeDayLabel(for: nextOn.scheduledAt, now: now, locale: locale, calendar: calendar)
        card["value"] = clock
        card["detail"] = nextOn.isOvernightRecovery
            ? locale.t("\(rel) · 跨夜恢复", "\(rel) · Overnight")
            : "\(rel) · \(nextOn.ruleName)"
        return card
    }

    // MARK: - List Rows

    private static func pageRuleRow(
        _ rule: WifiScheduleRule,
        workdays: [Int],
        locale: ScheduleLocale
    ) -> [String: Any] {
        let scopeText = rule.dayScope.shortLabel(
            workdays: workdays,
            customWeekdays: rule.customWeekdays,
            locale: locale
        )
        let subtitle: String
        if rule.isOvernight {
            subtitle = locale.t("\(scopeText) · 次日恢复", "\(scopeText) · Next-day recovery")
        } else if rule.isOffOnly {
            subtitle = locale.t("\(scopeText) · 仅自动关闭", "\(scopeText) · Auto-off only")
        } else if rule.isOnOnly {
            subtitle = locale.t("\(scopeText) · 仅自动开启", "\(scopeText) · Auto-on only")
        } else {
            subtitle = scopeText
        }

        var row: [String: Any] = [
            "id": "rule-\(rule.id)",
            "symbol": rule.symbolName,
            "title": rule.displayName(locale: locale),
            "subtitle": subtitle,
            "value": rule.timeRangeText(locale: locale),
            "badgeTone": "neutral",
            "action": editRuleAction(rule, workdays: workdays, locale: locale),
        ]
        if !rule.enabled {
            row["badge"] = locale.t("已停用", "Off")
        }
        return row
    }

    private static func popoverRuleRow(
        _ rule: WifiScheduleRule,
        workdays: [Int],
        locale: ScheduleLocale
    ) -> [String: Any] {
        let scope = rule.dayScope.compactPopoverLabel(
            workdays: workdays,
            customWeekdays: rule.customWeekdays,
            locale: locale
        )
        let subtitle = rule.isOvernight
            ? locale.t("\(scope) · 次日恢复", "\(scope) · Overnight")
            : scope
        var row: [String: Any] = [
            "id": "popover-rule-\(rule.id)",
            "symbol": rule.symbolName,
            "title": rule.displayName(locale: locale),
            "subtitle": subtitle,
            "value": rule.popoverTimeRangeText(locale: locale),
            "badgeTone": "neutral",
            "action": [
                "id": "toggle-rule-\(rule.id)",
                "title": rule.enabled ? locale.t("停用", "Disable") : locale.t("启用", "Enable"),
                "style": "quiet",
                "payload": ["ruleId": rule.id],
            ],
        ]
        if !rule.enabled {
            row["badge"] = locale.t("已停用", "Off")
        }
        return row
    }

    private static func logRow(
        _ entry: WifiExecutionLogEntry,
        locale: ScheduleLocale,
        calendar: Calendar
    ) -> [String: Any] {
        let title: String
        let symbol: String
        var badge: String?
        var badgeTone = "neutral"

        switch entry.outcome {
        case .succeeded:
            switch (entry.source, entry.action) {
            case (.scheduled, .turnOff):
                title = locale.t("自动关闭 Wi-Fi", "Auto Turned Off Wi-Fi")
                symbol = "wifi.slash"
            case (.scheduled, .turnOn):
                title = locale.t("自动开启 Wi-Fi", "Auto Turned On Wi-Fi")
                symbol = "wifi"
            case (.wakeRecovery, .turnOn):
                title = locale.t("唤醒补开 Wi-Fi", "Wake Recovery: Wi-Fi On")
                symbol = "wifi"
            case (.wakeRecovery, .turnOff):
                title = locale.t("补执行关闭 Wi-Fi", "Delayed Auto-Off")
                symbol = "wifi.slash"
            case (.manual, .turnOff):
                title = locale.t("手动关闭 Wi-Fi", "Manually Turned Off")
                symbol = "wifi.slash"
            case (.manual, .turnOn):
                title = locale.t("手动开启 Wi-Fi", "Manually Turned On")
                symbol = "wifi"
            }
        case .alreadyInState:
            title = entry.action == .turnOff
                ? locale.t("计划关闭（已是关闭态）", "Scheduled Off (Already Off)")
                : locale.t("计划开启（已是开启态）", "Scheduled On (Already On)")
            symbol = entry.action == .turnOff ? "wifi.slash" : "wifi"
        case .skippedSleep:
            title = locale.t("休眠已跳过自动断网", "Skipped Disconnect During Sleep")
            symbol = "forward.end"
        case .skippedOutsideAllowedWifi:
            title = entry.action == .turnOff
                ? locale.t("非名单 Wi-Fi，已跳过断网", "Skipped Auto-Off (Unlisted Wi-Fi)")
                : locale.t("非名单 Wi-Fi，已跳过开启", "Skipped Auto-On (Unlisted Wi-Fi)")
            symbol = "wifi"
        case .skippedWifiUnreadable:
            title = locale.t("未授权读取 Wi-Fi 名称，已跳过", "Skipped (Wi-Fi SSID Unreadable)")
            symbol = "location.slash"
            badge = locale.t("需授权", "Auth")
            badgeTone = "warning"
        case .failedPermission:
            title = entry.action == .turnOff
                ? locale.t("关闭 Wi-Fi 权限受限", "Wi-Fi Off Blocked")
                : locale.t("开启 Wi-Fi 权限受限", "Wi-Fi On Blocked")
            symbol = "exclamationmark.triangle"
            badge = locale.t("受限", "Blocked")
            badgeTone = "warning"
        case .failedError:
            title = entry.action == .turnOff
                ? locale.t("关闭 Wi-Fi 失败", "Wi-Fi Off Failed")
                : locale.t("开启 Wi-Fi 失败", "Wi-Fi On Failed")
            symbol = "exclamationmark.triangle"
            badge = locale.t("失败", "Failed")
            badgeTone = "critical"
        }

        let subtitle: String? = {
            let parts = [entry.ruleName, entry.detail]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }()

        var row: [String: Any] = [
            "id": "log-\(entry.id)",
            "symbol": symbol,
            "title": title,
            "value": ScheduleTime.formatMonthDayTime(entry.timestamp, calendar: calendar),
            "badgeTone": badgeTone,
        ]
        if let subtitle {
            row["subtitle"] = subtitle
        }
        if let badge {
            row["badge"] = badge
        }
        return row
    }
}
