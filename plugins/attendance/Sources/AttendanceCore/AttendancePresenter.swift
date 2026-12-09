import Foundation

public enum AttendancePresenter {
    public static let pluginID = "com.aibro.plugin.attendance"
    public static let pluginVersion = "1.1.0"

    // MARK: - Menu Bar Payload

    public static func menuBarPayload(
        summary: MonthlyAttendanceSummary,
        locale: AttendanceLocale,
        calendar: Calendar = .current
    ) -> [String: Any] {
        let today = summary.today
        let screen = today.screen
        let pluginName = locale.t("考勤助手", "Attendance")

        let compact: String
        let standard: String
        let detailed: String
        let tone: String
        let gaugeFraction: Double?

        if today.isWorking, let elapsed = today.liveWorkMinutes {
            let durCompact = AttendanceTime.formatDuration(minutes: elapsed, compact: true)
            compact = durCompact
            standard = locale.t("在岗 \(durCompact)", "In \(durCompact)")
            if let outMins = today.record?.clockOutMinutes {
                let outText = AttendanceTime.formatCompactClockMinutes(outMins)
                detailed = locale.t("在岗 \(durCompact) · 末卡 \(outText)", "In \(durCompact) · Last \(outText)")
            } else if let screen {
                let scrDur = AttendanceTime.formatDuration(minutes: screen.totalMinutes, compact: true)
                detailed = locale.t("在岗 \(durCompact) · 亮屏 \(scrDur)", "In \(durCompact) · Screen \(scrDur)")
            } else {
                detailed = standard
            }
            tone = "healthy"
            gaugeFraction = min(1.0, max(0.0, Double(elapsed) / 480.0))
        } else if let overnight = summary.activeOvernight {
            let durCompact = AttendanceTime.formatDuration(minutes: overnight.liveWorkMinutes, compact: true)
            compact = durCompact
            standard = locale.t("跨夜 \(durCompact)", "Late \(durCompact)")
            detailed = locale.t("昨日跨夜 \(durCompact)", "Overnight \(durCompact)")
            tone = "healthy"
            gaugeFraction = min(1.0, max(0.0, Double(overnight.liveWorkMinutes) / 480.0))
        } else {
            compact = locale.t("未打卡", "Off")
            if let screen, screen.totalMinutes > 0 {
                let scrDur = AttendanceTime.formatDuration(minutes: screen.totalMinutes, compact: true)
                let firstOn = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
                standard = locale.t("亮屏 \(scrDur)", "Screen \(scrDur)")
                detailed = locale.t("未打卡 · 首亮 \(firstOn) · 亮屏 \(scrDur)", "Not in · First \(firstOn) · Screen \(scrDur)")
            } else {
                standard = locale.t("未打卡", "Not Clocked In")
                detailed = locale.t("今日未打卡", "Not clocked in today")
            }
            tone = "neutral"
            gaugeFraction = nil
        }

        let tooltip = buildTooltip(summary: summary, locale: locale, calendar: calendar)

        var payload: [String: Any] = [
            "pluginID": pluginID,
            "pluginName": pluginName,
            "symbol": "clock.badge.checkmark",
            "compactText": compact,
            "standardText": standard,
            "detailedText": detailed,
            "tone": tone,
            "tooltip": tooltip,
            "needsAttention": false,
        ]
        if let gaugeFraction {
            payload["gaugeFraction"] = gaugeFraction
        }
        return payload
    }

    private static func buildTooltip(
        summary: MonthlyAttendanceSummary,
        locale: AttendanceLocale,
        calendar: Calendar
    ) -> String {
        var lines: [String] = []
        let today = summary.today

        if today.isWorking, let rec = today.record, let live = today.liveWorkMinutes {
            let range = punchRangeText(rec, locale: locale)
            let liveDur = AttendanceTime.formatDuration(minutes: live)
            if let recorded = today.recordedWorkMinutes {
                let recDur = AttendanceTime.formatDuration(minutes: recorded)
                lines.append(
                    locale.t(
                        "今日在岗：\(range)（已工作 \(liveDur)，已记 \(recDur)）",
                        "Working: \(range) (\(liveDur) live, \(recDur) logged)"
                    )
                )
            } else {
                lines.append(locale.t("今日在岗：\(range)（已工作 \(liveDur)）", "Working: \(range) (\(liveDur) live)"))
            }
        } else if let overnight = summary.activeOvernight {
            let range = punchRangeText(overnight.record, locale: locale)
            let dur = AttendanceTime.formatDuration(minutes: overnight.liveWorkMinutes)
            lines.append(
                locale.t(
                    "昨日跨夜（\(overnight.dateKey)）：\(range)（已工作 \(dur)）",
                    "Overnight (\(overnight.dateKey)): \(range) (\(dur) live)"
                )
            )
        } else if let rec = today.record, !rec.isEmpty {
            let range = punchRangeText(rec, locale: locale)
            lines.append(locale.t("今日打卡：\(range)", "Today: \(range)"))
        } else {
            lines.append(locale.t("今日打卡：未打卡", "Today: Not clocked in"))
        }

        if let avg = summary.averageWorkMinutes {
            let avgText = AttendanceTime.formatDecimalHours(minutes: avg)
            lines.append(
                locale.t(
                    "\(summary.month.shortTitle(locale: locale))月均工时：\(avgText)（\(summary.completedDays) 天）",
                    "\(summary.month.shortTitle(locale: locale)) Avg: \(avgText) (\(summary.completedDays)d)"
                )
            )
        }

        if let screen = today.screen {
            let dur = AttendanceTime.formatDuration(minutes: screen.totalMinutes)
            let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
            let last = AttendanceTime.formatClockDate(screen.lastOnDate, calendar: calendar)
            lines.append(
                locale.t(
                    "今日亮屏：\(dur)（首 \(first) · 末 \(last)）",
                    "Screen On: \(dur) (\(first) – \(last))"
                )
            )
        }

        if let keys = today.keystrokes {
            let formatted = AttendanceTime.formatCount(keys)
            lines.append(locale.t("今日敲击：\(formatted) 次", "Keystrokes: \(formatted)"))
        }

        return lines.joined(separator: "\n")
    }

    // MARK: - 380pt Menu Bar Popover Document (Zero Forms, Direct 1-Click Actions)

    public static func popoverDocument(
        summary: MonthlyAttendanceSummary,
        banner: StatusBanner? = nil,
        locale: AttendanceLocale,
        calendar: Calendar = .current
    ) -> [String: Any] {
        let today = summary.today
        let isWorking = today.isWorking

        let heroValue: String
        let heroSubtitle: String
        let heroTone: String

        if isWorking, let elapsed = today.liveWorkMinutes, let inMins = today.record?.clockInMinutes {
            let inText = AttendanceTime.formatClockMinutes(inMins, locale: locale)
            heroValue = AttendanceTime.formatDuration(minutes: elapsed)
            if let outMins = today.record?.clockOutMinutes, let recorded = today.recordedWorkMinutes {
                let outText = AttendanceTime.formatClockMinutes(outMins, locale: locale)
                let recDur = AttendanceTime.formatDuration(minutes: recorded)
                heroSubtitle = locale.t("首 \(inText) · 末 \(outText) · 已记 \(recDur)", "In \(inText) · Last \(outText) · \(recDur)")
            } else {
                heroSubtitle = locale.t("上班 \(inText) · 计时中", "In \(inText) · Live")
            }
            heroTone = "accent"
        } else if let overnight = summary.activeOvernight, let inMins = overnight.record.clockInMinutes {
            let inText = AttendanceTime.formatClockMinutes(inMins, locale: locale)
            heroValue = AttendanceTime.formatDuration(minutes: overnight.liveWorkMinutes)
            if let outMins = overnight.record.clockOutMinutes {
                let outText = AttendanceTime.formatClockMinutes(outMins, locale: locale)
                heroSubtitle = locale.t("昨日 \(inText)–\(outText) · 跨夜计时中", "Yesterday \(inText)–\(outText) · Overnight")
            } else {
                heroSubtitle = locale.t("昨日 \(inText) 上班 · 跨夜计时中", "Yesterday in \(inText) · Overnight")
            }
            heroTone = "accent"
        } else if let rec = today.record, let outMins = rec.clockOutMinutes {
            let outText = AttendanceTime.formatClockMinutes(outMins, locale: locale)
            heroValue = "—"
            heroSubtitle = locale.t("仅记录下班 \(outText) · 待补上班", "Out \(outText) · Missing clock-in")
            heroTone = "warning"
        } else {
            heroValue = locale.t("未打卡", "Not In")
            if let screen = today.screen {
                let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
                heroSubtitle = locale.t("今日首次亮屏 \(first)", "First screen on \(first)")
            } else {
                heroSubtitle = locale.t("点击打卡 · 当日持续计时次日按首末结算", "Tap Punch · live all day, settles next day")
            }
            heroTone = "neutral"
        }

        let punchAction: [String: Any] = [
            "id": "punch",
            "title": locale.t("打卡", "Punch"),
            "systemImage": "clock.badge.checkmark",
            "style": "primary",
        ]

        let heroBlock: [String: Any] = [
            "type": "hero",
            "id": "attendance-today-hero",
            "title": locale.t("今日考勤", "Today"),
            "value": heroValue,
            "subtitle": heroSubtitle,
            "tone": heroTone,
            "actions": [punchAction],
        ]

        let avgCard = monthlyAverageMetricCard(summary: summary, locale: locale, compact: true)
        let screenCard = todayScreenMetricCard(
            screen: today.screen,
            locale: locale,
            calendar: calendar,
            compact: true
        )
        let todayKeysCard = todayKeystrokesMetricCard(summary: summary, locale: locale, compact: true)
        let avgKeysCard = averageKeystrokesMetricCard(summary: summary, locale: locale, compact: true)

        var blocks: [[String: Any]] = [
            heroBlock,
            [
                "type": "metrics",
                "id": "attendance-popover-kpis",
                "style": "bento",
                "items": [avgCard, screenCard, todayKeysCard, avgKeysCard],
            ],
        ]

        if let banner, banner.actionID == "undo-auto-fill" {
            blocks.append([
                "type": "callout",
                "id": "attendance-popover-banner",
                "title": banner.title,
                "message": banner.message,
                "tone": banner.tone,
                "action": [
                    "id": "undo-auto-fill",
                    "title": banner.actionTitle ?? locale.t("撤销", "Undo"),
                    "style": "quiet",
                ],
            ])
        }

        if summary.fillableMissingDaysCount > 0 {
            let count = summary.fillableMissingDaysCount
            blocks.append([
                "type": "actions",
                "id": "attendance-popover-autofill",
                "items": [
                    [
                        "id": "auto-fill-missing",
                        "title": locale.t("一键补考勤 (\(count))", "Auto-Fill (\(count))"),
                        "systemImage": "wand.and.stars",
                        "style": "secondary",
                        "payload": ["month": summary.month.id],
                    ],
                ],
            ])
        }

        let recentDays = Array(summary.listDays.prefix(4))
        if !recentDays.isEmpty {
            blocks.append([
                "type": "list",
                "id": "attendance-popover-recent",
                "title": locale.t("近期记录", "Recent"),
                "layout": "compact",
                "rows": recentDays.map { dayRow($0, locale: locale, calendar: calendar, includeEditAction: false) },
            ])
        }

        return [
            "title": locale.t("考勤助手", "Attendance"),
            "blocks": blocks,
        ]
    }

    // MARK: - Main Page Document

    public static func pageDocument(
        summary: MonthlyAttendanceSummary,
        currentMonth: YearMonth,
        banner: StatusBanner?,
        locale: AttendanceLocale,
        now: Date,
        calendar: Calendar = .current
    ) -> [String: Any] {
        let today = summary.today
        let isWorking = today.isWorking

        let subtitle: String
        if isWorking, let elapsed = today.liveWorkMinutes, let inMins = today.record?.clockInMinutes {
            let dur = AttendanceTime.formatDuration(minutes: elapsed)
            if let rec = today.record, rec.clockOutMinutes != nil {
                let range = punchRangeText(rec, locale: locale)
                subtitle = locale.t("今日 \(range) · 在岗 \(dur)", "Today \(range) · \(dur) live")
            } else {
                let inText = AttendanceTime.formatClockMinutes(inMins, locale: locale)
                subtitle = locale.t("今日 \(inText) 上班 · 已工作 \(dur)", "In at \(inText) · \(dur) elapsed")
            }
        } else if let overnight = summary.activeOvernight, let inMins = overnight.record.clockInMinutes {
            let inText = AttendanceTime.formatClockMinutes(inMins, locale: locale)
            let dur = AttendanceTime.formatDuration(minutes: overnight.liveWorkMinutes)
            subtitle = locale.t("昨日 \(inText) 上班 · 跨夜在岗 \(dur)", "Yesterday in \(inText) · \(dur) overnight")
        } else if let screen = today.screen {
            let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
            let last = AttendanceTime.formatClockDate(screen.lastOnDate, calendar: calendar)
            subtitle = locale.t("今日未打卡 · 亮屏 \(first) – \(last)", "Not clocked in · Screen \(first) – \(last)")
        } else {
            subtitle = locale.t("点击打卡记录今日考勤（当日持续计时，次日按首末结算）", "Click Punch to log today (tracks live all day, settles next day)")
        }

        // Top-right headerActions: unified single Punch button (always primary CTA; repeated punches never stop live timing).
        let headerActions: [[String: Any]] = [
            [
                "id": "punch",
                "title": locale.t("打卡", "Punch"),
                "systemImage": "clock.badge.checkmark",
                "style": "primary",
            ],
        ]

        var blocks: [[String: Any]] = []

        if let banner {
            blocks.append([
                "type": "callout",
                "id": "attendance-status-banner",
                "title": banner.title,
                "message": banner.message,
                "tone": banner.tone,
                "action": [
                    "id": banner.actionID ?? "dismiss-banner",
                    "title": banner.actionTitle ?? locale.t("知道了", "Dismiss"),
                    "style": "quiet",
                ],
            ])
        }

        // Month navigation + one-click auto-fill + manual arbitrary-date entry toolbar
        // (all secondary/quiet so the page strictly keeps <= 1 signal-orange primary button).
        blocks.append([
            "type": "actions",
            "id": "attendance-month-toolbar",
            "items": monthToolbarActions(
                selectedMonth: summary.month,
                currentMonth: currentMonth,
                todayDateKey: today.dateKey,
                fillableMissingDaysCount: summary.fillableMissingDaysCount,
                locale: locale
            ),
        ])

        // 3-column Bento KPI row
        let kpiItems: [[String: Any]]
        if summary.isCurrentMonth {
            kpiItems = [
                todayWorkMetricCard(today: today, activeOvernight: summary.activeOvernight, locale: locale),
                monthlyAverageMetricCard(summary: summary, locale: locale, compact: false),
                todayScreenMetricCard(screen: today.screen, locale: locale, calendar: calendar, compact: false),
            ]
        } else {
            kpiItems = [
                monthlyAverageMetricCard(summary: summary, locale: locale, compact: false),
                monthlyTotalMetricCard(summary: summary, locale: locale),
                monthlyScreenMetricCard(summary: summary, locale: locale),
            ]
        }
        blocks.append([
            "type": "metrics",
            "id": "attendance-kpis",
            "style": "bento",
            "items": kpiItems,
        ])

        // 2-column Bento keystroke row (always visible for current month; shown for past months when records exist)
        if summary.isCurrentMonth {
            blocks.append([
                "type": "metrics",
                "id": "attendance-input-kpis",
                "style": "bento",
                "items": [
                    todayKeystrokesMetricCard(summary: summary, locale: locale, compact: false),
                    averageKeystrokesMetricCard(summary: summary, locale: locale, compact: false),
                ],
            ])
        } else if summary.keystrokeDays > 0 {
            blocks.append([
                "type": "metrics",
                "id": "attendance-input-kpis",
                "style": "bento",
                "items": [
                    averageKeystrokesMetricCard(summary: summary, locale: locale, compact: false),
                    monthlyTotalKeystrokesMetricCard(summary: summary, locale: locale),
                ],
            ])
        }

        // Daily bar chart for the selected month (work hours when punched, else screen-on hours)
        if let barsBlock = dailyBarsBlock(summary: summary, locale: locale, calendar: calendar) {
            blocks.append(barsBlock)
        }

        // Daily attendance + screen-on ledger
        if summary.listDays.isEmpty {
            blocks.append([
                "type": "empty",
                "id": "attendance-month-empty",
                "systemImage": "clock.badge.checkmark",
                "title": locale.t("\(summary.month.displayTitle(locale: locale))暂无记录", "No Records for \(summary.month.displayTitle(locale: locale))"),
                "message": locale.t("点击「手动补录」添加该月考勤，或切换回本月打卡。", "Use Manual Entry to log past days, or switch back to this month."),
            ])
        } else {
            blocks.append([
                "type": "list",
                "id": "attendance-daily-list",
                "title": locale.t(
                    "\(summary.month.displayTitle(locale: locale))明细",
                    "\(summary.month.displayTitle(locale: locale)) Daily Log"
                ),
                "layout": "compact",
                "rows": summary.listDays.map { dayRow($0, locale: locale, calendar: calendar, includeEditAction: true) },
            ])
        }

        let formatter = ISO8601DateFormatter()
        return [
            "title": locale.t("考勤助手", "Attendance"),
            "subtitle": subtitle,
            "headerActions": headerActions,
            "blocks": blocks,
            "refreshedAt": formatter.string(from: now),
        ]
    }

    // MARK: - Month Toolbar & Forms

    private static func monthToolbarActions(
        selectedMonth: YearMonth,
        currentMonth: YearMonth,
        todayDateKey: String,
        fillableMissingDaysCount: Int,
        locale: AttendanceLocale
    ) -> [[String: Any]] {
        var items: [[String: Any]] = [
            [
                "id": "prev-month",
                "title": locale.t("上月", "Prev"),
                "systemImage": "chevron.left",
                "style": "secondary",
            ],
        ]

        if selectedMonth == currentMonth {
            items.append([
                "id": "current-month",
                "title": selectedMonth.displayTitle(locale: locale),
                "style": "quiet",
            ])
        } else {
            items.append([
                "id": "current-month",
                "title": locale.t("\(selectedMonth.displayTitle(locale: locale)) · 回本月", "\(selectedMonth.displayTitle(locale: locale)) · Today"),
                "style": "secondary",
            ])
            if selectedMonth < currentMonth {
                items.append([
                    "id": "next-month",
                    "title": locale.t("下月", "Next"),
                    "systemImage": "chevron.right",
                    "style": "secondary",
                ])
            }
        }

        let autoFillTitle: String = fillableMissingDaysCount > 0
            ? locale.t("一键补考勤 (\(fillableMissingDaysCount))", "Auto-Fill (\(fillableMissingDaysCount))")
            : locale.t("一键补考勤", "Auto-Fill")
        items.append([
            "id": "auto-fill-missing",
            "title": autoFillTitle,
            "systemImage": "wand.and.stars",
            "style": fillableMissingDaysCount > 0 ? "secondary" : "quiet",
        ])

        let defaultDateKey = selectedMonth == currentMonth
            ? todayDateKey
            : AttendanceTime.dateKey(year: selectedMonth.year, month: selectedMonth.month, day: 1)

        items.append([
            "id": "edit-any-day",
            "title": locale.t("手动补录", "Manual Entry"),
            "systemImage": "pencil",
            "style": "secondary",
            "form": [
                "title": locale.t("手动修改 / 补录考勤", "Add or Edit Attendance"),
                "subtitle": locale.t("输入日期与上下班时间（HH:mm），跨夜可填 24:30。", "Enter date and times (HH:mm). Use 24:30 for overnight."),
                "submitTitle": locale.t("保存", "Save"),
                "fields": [
                    [
                        "key": "date",
                        "label": locale.t("日期", "Date"),
                        "kind": "text",
                        "placeholder": "2026-12-07",
                        "defaultValue": defaultDateKey,
                        "required": true,
                    ],
                    [
                        "key": "clockIn",
                        "label": locale.t("上班时间", "Clock In"),
                        "kind": "text",
                        "placeholder": "09:00",
                        "defaultValue": "",
                        "required": false,
                    ],
                    [
                        "key": "clockOut",
                        "label": locale.t("下班时间", "Clock Out"),
                        "kind": "text",
                        "placeholder": "18:30",
                        "defaultValue": "",
                        "required": false,
                    ],
                    [
                        "key": "clearRecord",
                        "label": locale.t("清除当日打卡", "Clear Attendance"),
                        "kind": "toggle",
                        "defaultValue": false,
                    ],
                ],
            ],
        ])

        return items
    }

    private static func editActionForDay(
        _ day: DayAttendanceSnapshot,
        locale: AttendanceLocale,
        calendar: Calendar
    ) -> [String: Any] {
        let existingIn = day.record?.clockInMinutes.map { AttendanceTime.formatFormMinutes($0) } ?? ""
        let existingOut = day.record?.clockOutMinutes.map { AttendanceTime.formatFormMinutes($0) } ?? ""
        let inPlaceholder = day.screen.map { AttendanceTime.formatClockDate($0.firstOnDate, calendar: calendar) } ?? "09:00"
        let outPlaceholder = day.screen.map { AttendanceTime.formatClockDate($0.lastOnDate, calendar: calendar) } ?? "18:30"

        let subtitle: String
        if let screen = day.screen {
            let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
            let last = AttendanceTime.formatClockDate(screen.lastOnDate, calendar: calendar)
            let dur = AttendanceTime.formatDuration(minutes: screen.totalMinutes)
            subtitle = locale.t(
                "亮屏参考：首 \(first) · 末 \(last) · 共 \(dur)",
                "Screen ref: \(first) – \(last) · \(dur)"
            )
        } else {
            subtitle = locale.t(
                "格式 HH:mm（跨夜可填 24:30），留空可清除单侧时间",
                "Use HH:mm (24:30 for overnight). Leave blank to clear."
            )
        }

        var fields: [[String: Any]] = [
            [
                "key": "clockIn",
                "label": locale.t("上班时间", "Clock In"),
                "kind": "text",
                "placeholder": inPlaceholder,
                "defaultValue": existingIn,
                "required": false,
            ],
            [
                "key": "clockOut",
                "label": locale.t("下班时间", "Clock Out"),
                "kind": "text",
                "placeholder": outPlaceholder,
                "defaultValue": existingOut,
                "required": false,
            ],
        ]

        if day.screen != nil {
            fields.append([
                "key": "useScreenTimes",
                "label": locale.t("按首末亮屏时间填充", "Fill from Screen On/Off"),
                "kind": "toggle",
                "defaultValue": false,
            ])
        }

        if day.record != nil && !(day.record?.isEmpty ?? true) {
            fields.append([
                "key": "clearRecord",
                "label": locale.t("清除当日打卡", "Clear Attendance"),
                "kind": "toggle",
                "defaultValue": false,
            ])
        }

        let buttonTitle = (day.record == nil || (day.record?.isEmpty ?? true))
            ? locale.t("补卡", "Log")
            : locale.t("修改", "Edit")

        return [
            "id": "edit-day-\(day.dateKey)",
            "title": buttonTitle,
            "style": "quiet",
            "payload": ["date": day.dateKey],
            "form": [
                "title": locale.t("修改考勤 · \(day.dateKey)", "Edit · \(day.dateKey)"),
                "subtitle": subtitle,
                "submitTitle": locale.t("保存", "Save"),
                "fields": fields,
            ],
        ]
    }

    // MARK: - Bento KPI Cards (Pure Readout Auto-Centered, Neutral Majority)

    private static func todayWorkMetricCard(
        today: DayAttendanceSnapshot,
        activeOvernight: OvernightShiftSnapshot?,
        locale: AttendanceLocale
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "kpi-today-work",
            "label": locale.t("今日工时", "Today"),
            "tone": "neutral",
        ]

        if today.isWorking, let live = today.liveWorkMinutes, let inMins = today.record?.clockInMinutes {
            card["value"] = AttendanceTime.formatDuration(minutes: live)
            card["badge"] = locale.t("在岗", "Working")
            card["badgeTone"] = "accent"
            card["tone"] = "accent"
            if let rec = today.record, let recorded = today.recordedWorkMinutes {
                let recDur = AttendanceTime.formatDuration(minutes: recorded)
                card["detail"] = locale.t("\(punchRangeText(rec, locale: locale)) · 已记 \(recDur)", "\(punchRangeText(rec, locale: locale)) · \(recDur) logged")
            } else {
                let inText = AttendanceTime.formatClockMinutes(inMins, locale: locale)
                card["detail"] = locale.t("\(inText) 上班 · 计时中", "In \(inText) · Live")
            }
        } else if let overnight = activeOvernight, let inMins = overnight.record.clockInMinutes {
            card["value"] = AttendanceTime.formatDuration(minutes: overnight.liveWorkMinutes)
            card["badge"] = locale.t("跨夜", "Overnight")
            card["badgeTone"] = "accent"
            card["tone"] = "accent"
            let inText = AttendanceTime.formatClockMinutes(inMins, locale: locale)
            if let outMins = overnight.record.clockOutMinutes {
                let outText = AttendanceTime.formatClockMinutes(outMins, locale: locale)
                card["detail"] = locale.t("昨日 \(inText)–\(outText) · 计时中", "Yesterday \(inText)–\(outText) · Live")
            } else {
                card["detail"] = locale.t("昨日 \(inText) 上班 · 计时中", "Yesterday \(inText) · Live")
            }
        } else if let rec = today.record, let outMins = rec.clockOutMinutes {
            card["value"] = "—"
            card["badge"] = locale.t("缺上班", "No In")
            card["badgeTone"] = "warning"
            let outText = AttendanceTime.formatClockMinutes(outMins, locale: locale)
            card["detail"] = locale.t("已下班 \(outText)", "Out \(outText)")
        } else {
            card["value"] = "—"
            card["detail"] = locale.t("今日未打卡", "Not clocked in")
        }

        return card
    }

    private static func monthlyAverageMetricCard(
        summary: MonthlyAttendanceSummary,
        locale: AttendanceLocale,
        compact: Bool
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "kpi-monthly-avg",
            "label": locale.t("月均工时", "Monthly Avg"),
            "badge": summary.month.shortTitle(locale: locale),
            "badgeTone": "neutral",
            "tone": "neutral",
        ]

        if let avg = summary.averageWorkMinutes {
            card["value"] = AttendanceTime.formatDecimalHours(minutes: avg)
            let totalDec = AttendanceTime.formatDecimalHours(minutes: Double(summary.totalWorkMinutes))
            if compact {
                card["detail"] = locale.t("\(summary.completedDays) 天 · 共 \(totalDec)", "\(summary.completedDays)d · \(totalDec) total")
            } else {
                let avgHM = AttendanceTime.formatDuration(minutes: Int(avg.rounded()))
                card["detail"] = locale.t(
                    "\(summary.completedDays) 天已结算 · 均 \(avgHM) · 共 \(totalDec)",
                    "\(summary.completedDays)d settled · Avg \(avgHM) · Total \(totalDec)"
                )
            }
        } else {
            card["value"] = "—"
            if summary.isCurrentMonth && summary.today.isWorking {
                card["detail"] = compact
                    ? locale.t("次日结算今日", "Settles tomorrow")
                    : locale.t("今日将于次日按首末结算", "Today settles tomorrow")
            } else {
                card["detail"] = locale.t("暂无已结算打卡日", "No settled days")
            }
        }

        return card
    }

    private static func monthlyTotalMetricCard(summary: MonthlyAttendanceSummary, locale: AttendanceLocale) -> [String: Any] {
        var card: [String: Any] = [
            "id": "kpi-monthly-total",
            "label": locale.t("月总工时", "Monthly Total"),
            "tone": "neutral",
        ]
        if summary.completedDays > 0 {
            card["value"] = AttendanceTime.formatDecimalHours(minutes: Double(summary.totalWorkMinutes))
            card["detail"] = locale.t(
                "完整打卡 \(summary.completedDays) 天",
                "\(summary.completedDays) completed days"
            )
        } else {
            card["value"] = "—"
            card["detail"] = locale.t("暂无完整打卡日", "No completed days")
        }
        return card
    }

    private static func todayScreenMetricCard(
        screen: DailyScreenSummary?,
        locale: AttendanceLocale,
        calendar: Calendar,
        compact: Bool
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "kpi-today-screen",
            "label": locale.t("今日亮屏", "Screen On"),
            "tone": "neutral",
        ]
        if let screen, screen.totalSeconds > 0 {
            card["value"] = AttendanceTime.formatDuration(minutes: screen.totalMinutes)
            let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
            let last = AttendanceTime.formatClockDate(screen.lastOnDate, calendar: calendar)
            card["detail"] = compact
                ? locale.t("首 \(first) · 末 \(last)", "\(first) – \(last)")
                : locale.t("首次 \(first) · 最后 \(last)", "First \(first) · Last \(last)")
        } else {
            card["value"] = "—"
            card["detail"] = locale.t("正在采集亮屏记录", "Sampling display activity")
        }
        return card
    }

    private static func todayKeystrokesMetricCard(
        summary: MonthlyAttendanceSummary,
        locale: AttendanceLocale,
        compact: Bool
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "kpi-today-keystrokes",
            "label": locale.t("今日敲击", "Keystrokes"),
            "tone": "neutral",
        ]
        if let keys = summary.today.keystrokes {
            let formatted = AttendanceTime.formatCount(keys)
            card["value"] = locale.t("\(formatted) 次", formatted)
            if summary.totalKeystrokes > 0 {
                let totalFmt = AttendanceTime.formatCount(summary.totalKeystrokes)
                card["detail"] = compact
                    ? locale.t("本月 \(totalFmt) 次", "\(totalFmt) this month")
                    : locale.t("本月累计 \(totalFmt) 次", "\(totalFmt) this month")
            } else {
                card["detail"] = compact
                    ? locale.t("零权限匿名计数", "Zero-permission")
                    : locale.t("匿名计数 · 不读取按键内容", "Anonymous count · Zero input reading")
            }
        } else {
            card["value"] = "—"
            card["detail"] = compact
                ? locale.t("初始化计数中", "Initializing")
                : locale.t("正在初始化键盘计数", "Initializing keystroke counter")
        }
        return card
    }

    private static func averageKeystrokesMetricCard(
        summary: MonthlyAttendanceSummary,
        locale: AttendanceLocale,
        compact: Bool
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "kpi-avg-keystrokes",
            "label": locale.t("日均敲击", "Avg Keys/Day"),
            "badge": summary.month.shortTitle(locale: locale),
            "badgeTone": "neutral",
            "tone": "neutral",
        ]
        if let avg = summary.averageDailyKeystrokes, summary.keystrokeDays > 0 {
            let avgFmt = AttendanceTime.formatCount(Int(avg.rounded()))
            card["value"] = locale.t("\(avgFmt) 次", avgFmt)
            if let peak = summary.peakDailyKeystrokes {
                let peakFmt = AttendanceTime.formatCount(peak)
                card["detail"] = compact
                    ? locale.t("\(summary.keystrokeDays) 天 · 峰 \(peakFmt)", "\(summary.keystrokeDays)d · Peak \(peakFmt)")
                    : locale.t("\(summary.keystrokeDays) 天 · 峰值 \(peakFmt) 次", "\(summary.keystrokeDays)d · Peak \(peakFmt)")
            } else {
                card["detail"] = compact
                    ? locale.t("共 \(summary.keystrokeDays) 天", "\(summary.keystrokeDays)d recorded")
                    : locale.t("共 \(summary.keystrokeDays) 天有记录", "\(summary.keystrokeDays) recorded days")
            }
        } else {
            card["value"] = "—"
            card["detail"] = compact
                ? locale.t("暂无敲击记录", "No keystroke data")
                : locale.t("暂无按键统计", "No keystroke data yet")
        }
        return card
    }

    private static func monthlyTotalKeystrokesMetricCard(
        summary: MonthlyAttendanceSummary,
        locale: AttendanceLocale
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "kpi-monthly-keystrokes",
            "label": locale.t("月总敲击", "Monthly Keys"),
            "tone": "neutral",
        ]
        if summary.totalKeystrokes > 0 {
            let totalFmt = AttendanceTime.formatCount(summary.totalKeystrokes)
            card["value"] = locale.t("\(totalFmt) 次", totalFmt)
            card["detail"] = locale.t("共 \(summary.keystrokeDays) 天有记录", "\(summary.keystrokeDays) recorded days")
        } else {
            card["value"] = "—"
            card["detail"] = locale.t("该月暂无按键统计", "No keystroke data")
        }
        return card
    }

    private static func monthlyScreenMetricCard(summary: MonthlyAttendanceSummary, locale: AttendanceLocale) -> [String: Any] {
        var card: [String: Any] = [
            "id": "kpi-monthly-screen",
            "label": locale.t("日均亮屏", "Avg Screen"),
            "tone": "neutral",
        ]
        if let avgSec = summary.averageScreenSeconds, avgSec > 0 {
            let avgMins = Int((avgSec / 60.0).rounded())
            card["value"] = AttendanceTime.formatDuration(minutes: avgMins)
            card["detail"] = locale.t(
                "共 \(summary.screenDays) 天有亮屏记录",
                "\(summary.screenDays) days with screen logs"
            )
        } else {
            card["value"] = "—"
            card["detail"] = locale.t("该月暂无亮屏记录", "No screen logs")
        }
        return card
    }

    // MARK: - Daily Bars Chart

    private static func dailyBarsBlock(
        summary: MonthlyAttendanceSummary,
        locale: AttendanceLocale,
        calendar: Calendar
    ) -> [String: Any]? {
        guard !summary.chartDays.isEmpty else { return nil }
        let hasWorkHours = summary.chartDays.contains { ($0.effectiveWorkMinutes ?? 0) > 0 }
        let hasScreenHours = summary.chartDays.contains { ($0.screen?.totalMinutes ?? 0) > 0 }
        guard hasWorkHours || hasScreenHours else { return nil }

        let maxMinutes: Double
        if hasWorkHours {
            let peak = summary.chartDays.compactMap(\.effectiveWorkMinutes).max() ?? 0
            maxMinutes = max(600.0, Double(peak)) // At least 10h scale for clean visual proportion
        } else {
            let peak = summary.chartDays.compactMap { $0.screen?.totalMinutes }.max() ?? 0
            maxMinutes = max(600.0, Double(peak))
        }

        let items: [[String: Any]] = summary.chartDays.map { day in
            let dayNum = calendar.component(.day, from: day.date)
            let label = String(format: "%02d", dayNum)
            let minutes: Int
            let valueText: String
            let tone: String

            if hasWorkHours {
                minutes = day.effectiveWorkMinutes ?? 0
                if minutes > 0 {
                    let workText = AttendanceTime.formatDuration(minutes: minutes)
                    let workSegment: String
                    if day.isWorking {
                        if let outMins = day.record?.clockOutMinutes {
                            let outText = AttendanceTime.formatCompactClockMinutes(outMins)
                            workSegment = locale.t("在岗 \(workText)（末卡 \(outText)）", "Live \(workText) (Last \(outText))")
                        } else {
                            workSegment = locale.t("在岗 \(workText)", "Live \(workText)")
                        }
                    } else {
                        workSegment = locale.t("工时 \(workText)", "Work \(workText)")
                    }
                    if let screen = day.screen, screen.totalMinutes > 0 {
                        let scrText = AttendanceTime.formatDuration(minutes: screen.totalMinutes)
                        valueText = locale.t("\(day.dateKey) · \(workSegment) · 亮屏 \(scrText)", "\(day.dateKey) · \(workSegment) · Screen \(scrText)")
                    } else {
                        valueText = "\(day.dateKey) · \(workSegment)"
                    }
                    tone = day.isToday ? "accent" : "neutral"
                } else {
                    valueText = locale.t("\(day.dateKey) · 未打卡", "\(day.dateKey) · No punch")
                    tone = "neutral"
                }
            } else {
                minutes = day.screen?.totalMinutes ?? 0
                if let screen = day.screen, minutes > 0 {
                    let scrText = AttendanceTime.formatDuration(minutes: minutes)
                    let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
                    let last = AttendanceTime.formatClockDate(screen.lastOnDate, calendar: calendar)
                    valueText = locale.t("\(day.dateKey) · 亮屏 \(scrText)（\(first)–\(last)）", "\(day.dateKey) · Screen \(scrText) (\(first)–\(last))")
                    tone = day.isToday ? "accent" : "neutral"
                } else {
                    valueText = locale.t("\(day.dateKey) · 无记录", "\(day.dateKey) · No data")
                    tone = "neutral"
                }
            }

            return [
                "id": "bar-\(day.dateKey)",
                "label": label,
                "fraction": min(1.0, max(0.0, Double(minutes) / maxMinutes)),
                "valueText": valueText,
                "tone": tone,
            ]
        }

        let title: String
        let subtitle: String
        if hasWorkHours {
            title = locale.t("每日工时", "Daily Work Hours")
            if let avg = summary.averageWorkMinutes {
                let avgText = AttendanceTime.formatDecimalHours(minutes: avg)
                subtitle = locale.t("月均 \(avgText) · \(summary.completedDays) 天", "Avg \(avgText) · \(summary.completedDays)d")
            } else {
                subtitle = summary.month.displayTitle(locale: locale)
            }
        } else {
            title = locale.t("每日亮屏时长", "Daily Screen On")
            if let avgSec = summary.averageScreenSeconds {
                let avgDur = AttendanceTime.formatDuration(minutes: Int((avgSec / 60.0).rounded()))
                subtitle = locale.t("日均 \(avgDur) · 打卡后切换为工时", "Avg \(avgDur) · Switches to work hours once punched")
            } else {
                subtitle = summary.month.displayTitle(locale: locale)
            }
        }

        return [
            "type": "bars",
            "id": "attendance-daily-bars",
            "title": title,
            "subtitle": subtitle,
            "items": items,
        ]
    }

    // MARK: - Daily Compact List Row

    private static func dayRow(
        _ day: DayAttendanceSnapshot,
        locale: AttendanceLocale,
        calendar: Calendar,
        includeEditAction: Bool
    ) -> [String: Any] {
        let dayLabel = AttendanceTime.formatDayLabel(day.date, locale: locale, calendar: calendar)
        let title = day.isToday ? locale.t("\(dayLabel) · 今日", "\(dayLabel) · Today") : dayLabel

        let symbol: String
        let badge: String?
        let badgeTone: String

        if day.isWorking {
            symbol = "clock"
            badge = locale.t("在岗", "Working")
            badgeTone = "accent"
        } else if day.completedWorkMinutes != nil {
            symbol = "checkmark.circle"
            badge = nil // Quiet completed state per Direction A spec
            badgeTone = "neutral"
        } else if let rec = day.record, !rec.isEmpty {
            symbol = "exclamationmark.circle"
            badge = rec.clockInMinutes == nil ? locale.t("缺上班", "No In") : locale.t("缺下班", "No Out")
            badgeTone = "warning"
        } else {
            symbol = "display"
            badge = nil
            badgeTone = "neutral"
        }

        let baseSubtitle: String
        if let screen = day.screen, screen.totalSeconds > 0 {
            let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
            let last = AttendanceTime.formatClockDate(screen.lastOnDate, calendar: calendar)
            let dur = AttendanceTime.formatDuration(minutes: screen.totalMinutes)
            baseSubtitle = locale.t("亮屏 \(first)–\(last) · \(dur)", "Screen \(first)–\(last) · \(dur)")
        } else if day.record == nil || (day.record?.isEmpty ?? true) {
            baseSubtitle = locale.t("未打卡 · 暂无亮屏记录", "No punch · No screen log")
        } else {
            baseSubtitle = locale.t("无亮屏记录", "No screen log")
        }
        let subtitle: String
        if let keys = day.keystrokes, keys > 0 {
            let keysFmt = AttendanceTime.formatCount(keys)
            subtitle = locale.t("\(baseSubtitle) · \(keysFmt) 击", "\(baseSubtitle) · \(keysFmt) keys")
        } else {
            subtitle = baseSubtitle
        }

        let secondaryValue: String
        if let rec = day.record, !rec.isEmpty {
            secondaryValue = punchRangeText(rec, locale: locale)
        } else {
            secondaryValue = "—"
        }

        let value: String
        if let mins = day.effectiveWorkMinutes {
            value = AttendanceTime.formatDuration(minutes: mins)
        } else {
            value = "—"
        }

        var row: [String: Any] = [
            "id": "day-\(day.dateKey)",
            "title": title,
            "symbol": symbol,
            "subtitle": subtitle,
            "secondaryValue": secondaryValue,
            "value": value,
            "badgeTone": badgeTone,
        ]
        if let badge {
            row["badge"] = badge
        }
        if includeEditAction {
            row["action"] = editActionForDay(day, locale: locale, calendar: calendar)
        }
        return row
    }

    private static func punchRangeText(_ record: DailyAttendanceRecord, locale: AttendanceLocale) -> String {
        let inStr = record.clockInMinutes.map { AttendanceTime.formatCompactClockMinutes($0) } ?? "—"
        let outStr = record.clockOutMinutes.map {
            $0 >= 24 * 60 ? AttendanceTime.formatClockMinutes($0, locale: locale) : AttendanceTime.formatCompactClockMinutes($0)
        } ?? "—"
        return "\(inStr)–\(outStr)"
    }
}
