import Foundation

public enum WifiSchedulePresenter {
    public static let pluginID = "com.aibro.plugin.wifi-schedule"
    public static let pluginVersion = "1.0.0"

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
            standard = hardware.isPowerOn
                ? locale.t("Wi-Fi 开 · 暂停", "Wi-Fi On · Paused")
                : locale.t("Wi-Fi 关 · 暂停", "Wi-Fi Off · Paused")
            detailed = hardware.isPowerOn
                ? locale.t("Wi-Fi 已开启 · 定时已暂停", "Wi-Fi On · Schedule paused")
                : locale.t("Wi-Fi 已关闭 · 定时已暂停", "Wi-Fi Off · Schedule paused")
            tone = "neutral"
            needsAttention = false
        } else if snapshot.isTodaySkipped {
            symbol = hardware.isPowerOn ? "wifi" : "wifi.slash"
            compact = locale.t("已跳过", "Skip")
            standard = hardware.isPowerOn
                ? locale.t("Wi-Fi 开 · 今日跳过", "Wi-Fi On · Skipped")
                : locale.t("Wi-Fi 关 · 今日跳过", "Wi-Fi Off · Skipped")
            detailed = locale.t("今日已跳过定时断网，明日 00:00 自动恢复", "Schedules skipped today; resumes tomorrow at 00:00")
            tone = "neutral"
            needsAttention = false
        } else if hardware.isPowerOn {
            symbol = "wifi"
            if let nextOff = snapshot.nextTurnOff {
                let lead = nextOff.scheduledAt.timeIntervalSince(now)
                let clock = ScheduleTime.formatClockDate(nextOff.scheduledAt, calendar: calendar)
                if lead > 0 && lead <= 300 {
                    let cd = ScheduleTime.formatCompactCountdown(seconds: lead)
                    compact = locale.t("\(cd) 断", "Off \(cd)")
                    standard = locale.t("\(cd) 后断网", "Off in \(cd)")
                    detailed = locale.t("Wi-Fi 将于 \(clock)（\(cd) 后）自动关闭", "Wi-Fi turning off at \(clock) (in \(cd))")
                    tone = "warning"
                } else {
                    compact = locale.t("\(clock) 断", "Off \(clock)")
                    standard = locale.t("Wi-Fi 开 · \(clock) 断", "Wi-Fi On · Off \(clock)")
                    let rel = ScheduleTime.relativeDayLabel(for: nextOff.scheduledAt, now: now, locale: locale, calendar: calendar)
                    detailed = locale.t("Wi-Fi 已开启 · 下次 \(rel) \(clock) 关闭", "Wi-Fi On · Next off \(rel) \(clock)")
                    tone = "neutral"
                }
            } else {
                compact = locale.t("已开", "On")
                standard = locale.t("Wi-Fi 已开", "Wi-Fi On")
                detailed = locale.t("Wi-Fi 已开启 · 暂无断网计划", "Wi-Fi On · No disconnect scheduled")
                tone = "neutral"
            }
            needsAttention = false
        } else {
            symbol = "wifi.slash"
            if let nextOn = snapshot.nextTurnOn {
                let clock = ScheduleTime.formatClockDate(nextOn.scheduledAt, calendar: calendar)
                let rel = ScheduleTime.relativeDayLabel(for: nextOn.scheduledAt, now: now, locale: locale, calendar: calendar)
                compact = locale.t("\(clock) 开", "On \(clock)")
                standard = locale.t("Wi-Fi 关 · \(clock) 开", "Wi-Fi Off · On \(clock)")
                detailed = locale.t("Wi-Fi 已关闭 · 下次 \(rel) \(clock) 开启", "Wi-Fi Off · Next on \(rel) \(clock)")
            } else {
                compact = locale.t("已关", "Off")
                standard = locale.t("Wi-Fi 已关", "Wi-Fi Off")
                detailed = locale.t("Wi-Fi 已关闭 · 暂无自动开启计划", "Wi-Fi Off · No auto-on scheduled")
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
            let stateStr = hardware.isPowerOn
                ? locale.t("已开启", "On")
                : locale.t("已关闭", "Off")
            lines.append(locale.t("本机 Wi-Fi\(ifaceTag)：\(stateStr)", "Local Wi-Fi\(ifaceTag): \(stateStr)"))
        }

        if config.globalPaused {
            lines.append(locale.t("调度状态：已暂停", "Schedule: Paused"))
        } else if snapshot.isTodaySkipped {
            lines.append(locale.t("调度状态：今日已跳过", "Schedule: Skipped today"))
        } else if snapshot.isManualOverride {
            lines.append(locale.t("调度状态：手动接管中（不重复强制断网）", "Schedule: Manual override (won't re-disconnect)"))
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

        // 1. Hero block with direct 1-click Wi-Fi power toggle
        let heroTitle: String = {
            if let iface = hardware.interfaceName {
                return locale.t("本机 Wi-Fi · \(iface)", "Local Wi-Fi · \(iface)")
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
                guard hardware.isPowerOn, let nextOff = snapshot.nextTurnOff else { return false }
                let lead = nextOff.scheduledAt.timeIntervalSince(now)
                return lead > 0 && lead <= 300
            }()

            heroValue = hardware.isPowerOn
                ? locale.t("已开启", "Wi-Fi On")
                : locale.t("已关闭", "Wi-Fi Off")
            heroTone = hardware.lastError != nil ? "critical" : (isCountdownWarning ? "warning" : "neutral")
            heroSubtitle = buildHeroSubtitle(
                config: config,
                hardware: hardware,
                snapshot: snapshot,
                locale: locale,
                now: now,
                calendar: calendar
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

        // 2. 2-column Bento KPI strip (Next Off / Next On)
        blocks.append([
            "type": "metrics",
            "id": "wifi-schedule-popover-kpis",
            "style": "bento",
            "items": [
                nextOffMetricCard(config: config, snapshot: snapshot, locale: locale, now: now, calendar: calendar),
                nextOnMetricCard(config: config, snapshot: snapshot, locale: locale, now: now, calendar: calendar),
            ],
        ])

        // 3. 1-click quick override bar
        if !config.rules.isEmpty {
            var quickItems: [[String: Any]] = []
            if !config.globalPaused && snapshot.nextTurnOff != nil {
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
                        ? locale.t("恢复今日", "Resume Today")
                        : locale.t("跳过今日", "Skip Today"),
                    "systemImage": "forward.end",
                    "style": "secondary",
                ])
            }
            quickItems.append([
                "id": "toggle-pause",
                "title": config.globalPaused
                    ? locale.t("恢复定时", "Resume")
                    : locale.t("暂停定时", "Pause"),
                "systemImage": config.globalPaused ? "play.fill" : "pause.fill",
                "style": "quiet",
            ])
            blocks.append([
                "type": "actions",
                "id": "wifi-schedule-popover-controls",
                "items": quickItems,
            ])
        }

        // 4. Compact rules summary (up to 3 rows, 1-click enable/disable) or 1-click preset
        if config.rules.isEmpty {
            blocks.append([
                "type": "empty",
                "id": "wifi-schedule-popover-empty",
                "systemImage": "calendar.badge.clock",
                "title": locale.t("尚未配置断网计划", "No Schedules Yet"),
                "message": locale.t(
                    "可一键启用工作日 22:30 断网、08:30 恢复，或在主窗口自定义时间与工作日。",
                    "Start with the default workday 22:30–08:30 schedule, or customize in the main window."
                ),
                "action": [
                    "id": "apply-preset",
                    "title": locale.t("启用推荐计划", "Add Workday Plan"),
                    "systemImage": "plus",
                    "style": hardware.isPowerOn ? "primary" : "secondary",
                ],
            ])
        } else {
            let previewRules = Array(config.rules.prefix(3))
            blocks.append([
                "type": "list",
                "id": "wifi-schedule-popover-rules",
                "title": locale.t("定时规则", "Schedules"),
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
        // Keep <= 1 primary button across the entire page (when empty, the empty-state CTA owns primary).
        let headerActions: [[String: Any]] = [
            addRuleAction(workdays: config.workdays, locale: locale, style: hasRules ? "primary" : "secondary"),
            editWorkdaysAction(workdays: config.workdays, locale: locale),
        ]

        var blocks: [[String: Any]] = []

        // Hardware/permission error callout takes priority; otherwise show transient feedback banner.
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

        // 2. Manual & temporary override toolbar (all secondary/quiet so page keeps <= 1 primary button)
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
        if hasRules && !config.globalPaused && snapshot.nextTurnOff != nil {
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

        // 3. Weekly 7-day coverage bars (when rules exist)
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

        // 4. Rules list or empty state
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

        // 5. Recent execution logs (up to 10 entries)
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

    // MARK: - Forms (<= 7 Fields Each, Fits Comfortably in 460pt Native Sheet)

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
            "form": ruleFormSpec(
                existing: nil,
                workdays: workdays,
                locale: locale
            ),
        ]
    }

    private static func editRuleAction(_ rule: WifiScheduleRule, workdays: [Int], locale: ScheduleLocale) -> [String: Any] {
        [
            "id": "edit-rule-\(rule.id)",
            "title": locale.t("编辑", "Edit"),
            "style": "quiet",
            "payload": ["ruleId": rule.id],
            "form": ruleFormSpec(
                existing: rule,
                workdays: workdays,
                locale: locale
            ),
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
        } else if hardware.hasActiveEthernet {
            card["detail"] = locale.t("仅控制 Wi-Fi（有线网保持连接）", "Wi-Fi only (Ethernet untouched)")
        } else if config.globalPaused {
            card["detail"] = locale.t("自动定时已暂停", "Auto-schedule paused")
        } else {
            card["detail"] = locale.t("实时监测中 · 零定位权限", "Live monitor · zero location access")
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
        if lead <= 300 {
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
            "badgeTone": rule.enabled ? "neutral" : "neutral",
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
        var row: [String: Any] = [
            "id": "popover-rule-\(rule.id)",
            "symbol": rule.symbolName,
            "title": rule.displayName(locale: locale),
            "subtitle": rule.dayScope.shortLabel(
                workdays: workdays,
                customWeekdays: rule.customWeekdays,
                locale: locale
            ),
            "value": rule.timeRangeText(locale: locale),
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
            let parts = [entry.ruleName, entry.detail].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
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
