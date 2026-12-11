import Foundation

public enum AttendancePresenter {
    public static let pluginID = "com.aibro.plugin.attendance"
    public static let pluginVersion = "1.4.0"

    private static let isoFormatterLock = NSLock()
    private nonisolated(unsafe) static let sharedISOFormatter = ISO8601DateFormatter()

    private static func formatISO8601(_ date: Date) -> String {
        isoFormatterLock.withLock {
            sharedISOFormatter.string(from: date)
        }
    }

    /// Truncates labels by visual column width (ASCII = 1 unit, CJK/wide = 2 units)
    /// so long Wi-Fi SSIDs never overflow 172pt Bento cards inside the 380pt popover.
    public static func truncateDisplayWidth(_ text: String, maxUnits: Int) -> String {
        guard maxUnits > 0 else { return "" }
        var totalUnits = 0
        for ch in text {
            totalUnits += ch.unicodeScalars.allSatisfy(\.isASCII) ? 1 : 2
        }
        guard totalUnits > maxUnits else { return text }
        var used = 0
        var out = ""
        for ch in text {
            let w = ch.unicodeScalars.allSatisfy(\.isASCII) ? 1 : 2
            if used + w > maxUnits { break }
            out.append(ch)
            used += w
        }
        return "\(out)…"
    }

    // MARK: - Menu Bar Payload

    public static func menuBarPayload(
        summary: MonthlyAttendanceSummary,
        wifiScope: AttendanceWifiScopeState = .unrestricted,
        locale: AttendanceLocale,
        calendar: Calendar = .current
    ) -> [String: Any] {
        menuBarPayload(
            summary: MenuBarSummary(from: summary),
            wifiScope: wifiScope,
            locale: locale,
            calendar: calendar
        )
    }

    public static func menuBarPayload(
        summary: MenuBarSummary,
        wifiScope: AttendanceWifiScopeState = .unrestricted,
        locale: AttendanceLocale,
        calendar: Calendar = .current
    ) -> [String: Any] {
        let today = summary.today
        let screen = today.screen
        let pluginName = locale.t("考勤助手", "Attendance")
        let screenTag = summary.isOfficeWifiScoped ? locale.t("在司", "Office") : locale.t("亮屏", "Screen")

        let compact: String
        let standard: String
        let detailed: String
        let tone: String
        let gaugeFraction: Double?
        var secondaryGaugeFraction: Double?

        if let screen, screen.totalMinutes > 0 {
            secondaryGaugeFraction = min(1.0, max(0.0, Double(screen.totalMinutes) / 480.0))
        }

        if today.isWorking, let elapsed = today.liveWorkMinutes {
            let durCompact = AttendanceTime.formatDuration(minutes: elapsed, compact: true)
            compact = durCompact
            standard = locale.t("在岗 \(durCompact)", "In \(durCompact)")
            if let outMins = today.record?.clockOutMinutes {
                let outText = AttendanceTime.formatCompactClockMinutes(outMins)
                detailed = locale.t("在岗 \(durCompact) · 末卡 \(outText)", "In \(durCompact) · Last \(outText)")
            } else if let screen, screen.totalMinutes > 0 {
                let scrDur = AttendanceTime.formatDuration(minutes: screen.totalMinutes, compact: true)
                detailed = locale.t("在岗 \(durCompact) · \(screenTag) \(scrDur)", "In \(durCompact) · \(screenTag) \(scrDur)")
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
                standard = locale.t("\(screenTag) \(scrDur)", "\(screenTag) \(scrDur)")
                detailed = locale.t("未打卡 · 首亮 \(firstOn) · \(screenTag) \(scrDur)", "Not in · First \(firstOn) · \(screenTag) \(scrDur)")
            } else {
                standard = locale.t("未打卡", "Not Clocked In")
                detailed = locale.t("今日未打卡", "Not clocked in today")
            }
            tone = "neutral"
            gaugeFraction = nil
        }

        let tooltip = buildTooltip(summary: summary, wifiScope: wifiScope, locale: locale, calendar: calendar)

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
        if let secondaryGaugeFraction {
            payload["secondaryGaugeFraction"] = secondaryGaugeFraction
        }
        return payload
    }

    private static func buildTooltip(
        summary: MenuBarSummary,
        wifiScope: AttendanceWifiScopeState,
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

        if let screen = today.screen, screen.totalSeconds > 0 {
            let dur = AttendanceTime.formatDuration(minutes: screen.totalMinutes)
            let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
            let last = AttendanceTime.formatClockDate(screen.lastOnDate, calendar: calendar)
            let label = summary.isOfficeWifiScoped ? locale.t("在司亮屏", "Office Screen") : locale.t("今日亮屏", "Screen On")
            lines.append(
                locale.t(
                    "\(label)：\(dur)（首 \(first) · 末 \(last)）",
                    "\(label): \(dur) (\(first) – \(last))"
                )
            )
        }

        if wifiScope.isRestricted {
            switch wifiScope.matchStatus {
            case let .matched(ssid):
                lines.append(locale.t("公司 Wi-Fi：已命中「\(ssid)」（记录中）", "Office Wi-Fi: Matched \"\(ssid)\" (Active)"))
            case let .notMatched(current):
                let name = current ?? locale.t("未连接", "Disconnected")
                lines.append(locale.t("公司 Wi-Fi：当前「\(name)」非公司网络（已暂停在司记录）", "Office Wi-Fi: \"\(name)\" outside office (Paused)"))
            case .unavailable:
                lines.append(locale.t("公司 Wi-Fi：需授权读取当前 Wi-Fi 名称", "Office Wi-Fi: Authorization needed to read SSID"))
            case .unrestricted:
                break
            }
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
        wifiScope: AttendanceWifiScopeState = .unrestricted,
        banner: StatusBanner? = nil,
        isBackfilling: Bool = false,
        backfillState: AttendanceActivityState? = nil,
        capabilities: AttendanceHostCapabilities = .v28,
        locale: AttendanceLocale,
        calendar: Calendar = .current
    ) -> [String: Any] {
        let today = summary.today
        let isWorking = today.isWorking
        let resolvedBackfillState: AttendanceActivityState? = backfillState ?? (isBackfilling ? .running : nil)

        let heroValue: String
        let heroSubtitle: String
        let heroTone: String
        var heroProgress: Double?

        if isWorking, let elapsed = today.liveWorkMinutes, let inMins = today.record?.clockInMinutes {
            let inText = AttendanceTime.formatClockMinutes(inMins, locale: locale)
            heroValue = AttendanceTime.formatDuration(minutes: elapsed)
            heroProgress = min(1.0, max(0.0, Double(elapsed) / 480.0))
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
            heroProgress = min(1.0, max(0.0, Double(overnight.liveWorkMinutes) / 480.0))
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
            if let screen = today.screen, screen.totalSeconds > 0 {
                let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
                heroSubtitle = summary.isOfficeWifiScoped
                    ? locale.t("在司首次亮屏 \(first)", "First office screen \(first)")
                    : locale.t("今日首次亮屏 \(first)", "First screen on \(first)")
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
        var heroActions: [[String: Any]] = [punchAction]
        if summary.fillableMissingDaysCount > 0 {
            let count = summary.fillableMissingDaysCount
            heroActions.append([
                "id": "auto-fill-missing",
                "title": locale.t("补卡 (\(count))", "Fill (\(count))"),
                "systemImage": "wand.and.stars",
                "style": "secondary",
                "payload": ["month": summary.month.id],
            ])
        }

        var heroBlock: [String: Any] = [
            "type": "hero",
            "id": "attendance-today-hero",
            "title": locale.t("今日考勤", "Today"),
            "value": heroValue,
            "subtitle": heroSubtitle,
            "tone": heroTone,
            "actions": heroActions,
        ]
        if let heroProgress {
            heroBlock["progress"] = heroProgress
            if capabilities.visual || capabilities.chartStyles {
                heroBlock["visual"] = ["form": "track"]
            }
        }

        let avgCard = monthlyAverageMetricCard(summary: summary, capabilities: capabilities, locale: locale, compact: true)
        let screenCard = todayScreenMetricCard(
            screen: today.screen,
            wifiScope: wifiScope,
            backfillState: resolvedBackfillState,
            capabilities: capabilities,
            locale: locale,
            calendar: calendar,
            compact: true
        )
        let todayKeysCard = todayKeystrokesMetricCard(summary: summary, locale: locale, compact: true)
        let avgKeysCard = averageKeystrokesMetricCard(summary: summary, capabilities: capabilities, locale: locale, compact: true)

        var blocks: [[String: Any]] = [
            heroBlock,
            [
                "type": "metrics",
                "id": "attendance-popover-kpis",
                "style": "bento",
                "items": [avgCard, screenCard, todayKeysCard, avgKeysCard],
            ],
        ]

        if wifiScope.isRestricted, case let .unavailable(authStatus) = wifiScope.matchStatus {
            let authAction: [String: Any]
            if authStatus == .hostUpgradeRequired {
                authAction = [
                    "id": "refresh-wifi",
                    "title": locale.t("刷新", "Refresh"),
                    "style": "quiet",
                ]
            } else {
                authAction = [
                    "id": "request-wifi-auth",
                    "title": authStatus == .notDetermined
                        ? locale.t("授权读取", "Authorize")
                        : locale.t("打开设置", "Settings"),
                    "systemImage": authStatus == .notDetermined ? "location" : "gear",
                    "style": "secondary",
                ]
            }
            blocks.append([
                "type": "list",
                "id": "attendance-popover-wifi-auth",
                "layout": "compact",
                "rows": [
                    [
                        "id": "popover-wifi-auth-row",
                        "symbol": "wifi.exclamationmark",
                        "title": locale.t("需授权读取公司 Wi-Fi", "Office Wi-Fi Auth Needed"),
                        "subtitle": authStatus == .hostUpgradeRequired
                            ? locale.t("请升级 AI Bro 基座以识别 Wi-Fi 名称", "Upgrade AI Bro Host to read Wi-Fi SSID")
                            : locale.t("授予定位权限后仅记录公司 Wi-Fi 在司亮屏", "Allow Location Services to match office Wi-Fi"),
                        "badge": locale.t("需授权", "Auth"),
                        "badgeTone": "warning",
                        "action": authAction,
                    ],
                ],
            ])
        }

        if let banner, banner.actionID == "undo-auto-fill" || banner.actionID == "undo-add-company-wifi" {
            blocks.append([
                "type": "callout",
                "id": "attendance-popover-banner",
                "title": banner.title,
                "message": banner.message,
                "tone": banner.tone,
                "action": [
                    "id": banner.actionID ?? "dismiss-banner",
                    "title": banner.actionTitle ?? locale.t("撤销", "Undo"),
                    "style": "quiet",
                ],
            ])
        }

        // Skip today (already covered by Hero + 4 KPI cards above) and adaptively cap recent rows
        // (3 normal, 2 with 1 extra strip, 1 with 2 extra strips) so the 380pt popover stays
        // strictly inside <=460pt normal / <=516pt worst-case zero-scroll budget.
        let extraStripCount = max(0, blocks.count - 2)
        let recentLimit = max(1, 3 - extraStripCount)
        let recentDays = Array(summary.listDays.filter { !$0.isToday }.prefix(recentLimit))
        if !recentDays.isEmpty {
            blocks.append([
                "type": "list",
                "id": "attendance-popover-recent",
                "title": locale.t("近期记录", "Recent"),
                "layout": "compact",
                "rows": recentDays.map {
                    dayRow(
                        $0,
                        isOfficeWifiScoped: summary.isOfficeWifiScoped,
                        maxDurationMinutes: 0,
                        isRecentlyFilled: false,
                        capabilities: capabilities,
                        locale: locale,
                        calendar: calendar,
                        includeEditAction: false,
                        allowWash: false
                    )
                },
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
        wifiScope: AttendanceWifiScopeState = .unrestricted,
        currentMonth: YearMonth,
        banner: StatusBanner?,
        isBackfilling: Bool = false,
        backfillState: AttendanceActivityState? = nil,
        capabilities: AttendanceHostCapabilities = .v28,
        chartMetric: AttendanceChartMetric = .workHours,
        chartRange: AttendanceChartRange = .month,
        trendDays: [TrendDayPoint] = [],
        heatmapDays: [HeatmapDayCell] = [],
        recentlyAutoFilledDates: Set<String> = [],
        locale: AttendanceLocale,
        now: Date,
        calendar: Calendar = .current
    ) -> [String: Any] {
        let today = summary.today
        let isWorking = today.isWorking
        let resolvedBackfillState: AttendanceActivityState? = backfillState ?? (isBackfilling ? .running : nil)
        let effectiveChartRange: AttendanceChartRange = capabilities.chartRawScale ? chartRange : .month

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
        } else if let screen = today.screen, screen.totalSeconds > 0 {
            let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
            let last = AttendanceTime.formatClockDate(screen.lastOnDate, calendar: calendar)
            let screenLabel = summary.isOfficeWifiScoped ? locale.t("在司亮屏", "Office screen") : locale.t("亮屏", "Screen")
            subtitle = locale.t("今日未打卡 · \(screenLabel) \(first) – \(last)", "Not clocked in · \(screenLabel) \(first) – \(last)")
        } else {
            subtitle = locale.t("点击打卡记录今日考勤（当日持续计时，次日按首末结算）", "Click Punch to log today (tracks live all day, settles next day)")
        }

        // Top-right headerActions: unified single Punch button (always sole primary CTA; repeated punches never stop live timing).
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

        let suggestedEntryDateKey = suggestedManualEntryDateKey(summary: summary, currentMonth: currentMonth, calendar: calendar)

        // Month navigation + one-click auto-fill + manual arbitrary-date entry + optional CSV export
        // (all secondary/quiet so the page strictly keeps <= 1 signal-orange primary button).
        blocks.append([
            "type": "actions",
            "id": "attendance-month-toolbar",
            "items": monthToolbarActions(
                selectedMonth: summary.month,
                currentMonth: currentMonth,
                defaultDateKey: suggestedEntryDateKey,
                fillableMissingDaysCount: summary.fillableMissingDaysCount,
                hasExportableRows: !summary.chartDays.isEmpty,
                capabilities: capabilities,
                locale: locale
            ),
        ])

        // Unified 3-column Bento KPI grid (uses v2.8 `span: 2` on Row 2 to fill all 3 columns seamlessly,
        // eliminating the legacy 3-col + 2-col split gap).
        var kpiItems: [[String: Any]]
        if summary.isCurrentMonth {
            kpiItems = [
                todayWorkMetricCard(today: today, activeOvernight: summary.activeOvernight, capabilities: capabilities, locale: locale),
                monthlyAverageMetricCard(summary: summary, capabilities: capabilities, locale: locale, compact: false),
                todayScreenMetricCard(
                    screen: today.screen,
                    wifiScope: wifiScope,
                    backfillState: resolvedBackfillState,
                    capabilities: capabilities,
                    locale: locale,
                    calendar: calendar,
                    compact: false
                ),
                todayKeystrokesMetricCard(summary: summary, locale: locale, compact: false),
                averageKeystrokesMetricCard(summary: summary, capabilities: capabilities, locale: locale, compact: false, span: capabilities.chartStyles ? 2 : nil),
            ]
        } else {
            kpiItems = [
                monthlyAverageMetricCard(summary: summary, capabilities: capabilities, locale: locale, compact: false),
                monthlyTotalMetricCard(summary: summary, locale: locale),
                monthlyScreenMetricCard(summary: summary, locale: locale),
            ]
            if summary.keystrokeDays > 0 {
                kpiItems.append(averageKeystrokesMetricCard(summary: summary, capabilities: capabilities, locale: locale, compact: false, span: capabilities.chartStyles ? 2 : nil))
                kpiItems.append(monthlyTotalKeystrokesMetricCard(summary: summary, locale: locale))
            }
        }
        blocks.append([
            "type": "metrics",
            "id": "attendance-kpis",
            "style": "bento",
            "items": kpiItems,
        ])

        // Daily / 90-day multi-metric bar chart + dimension/range controls (above Wi-Fi settings so primary telemetry sits above the fold)
        if let barsBlock = dailyBarsBlock(
            summary: summary,
            chartMetric: chartMetric,
            chartRange: effectiveChartRange,
            trendDays: trendDays,
            capabilities: capabilities,
            locale: locale,
            calendar: calendar
        ) {
            if let controls = chartControlsBlock(
                chartMetric: chartMetric,
                chartRange: effectiveChartRange,
                capabilities: capabilities,
                locale: locale
            ) {
                blocks.append(controls)
            }
            blocks.append(barsBlock)
        }

        // Host v2.8 monthly composition bar (office vs home screen split when Wi-Fi locked, otherwise workday status composition)
        if capabilities.composition, let compBlock = compositionBlock(summary: summary, locale: locale) {
            blocks.append(compBlock)
        }

        // Host v2.8 16-week attendance rhythm heatmap (unlocks 400-day ledger visibility)
        if capabilities.heatmap, let heatBlock = heatmapBlock(
            cells: heatmapDays,
            isOfficeWifiScoped: summary.isOfficeWifiScoped,
            locale: locale,
            calendar: calendar
        ) {
            blocks.append(heatBlock)
        }

        // Company Wi-Fi scope section (compacts to 1 row when matched & locked so daily log surfaces earlier)
        blocks.append(companyWifiSectionBlock(wifiScope: wifiScope, locale: locale))

        // Daily attendance + screen-on ledger (with Host v2.8 `wash` subtle duration bar per row)
        if summary.listDays.isEmpty {
            blocks.append([
                "type": "empty",
                "id": "attendance-month-empty",
                "systemImage": "clock.badge.checkmark",
                "title": locale.t("\(summary.month.displayTitle(locale: locale))暂无记录", "No Records for \(summary.month.displayTitle(locale: locale))"),
                "message": locale.t("点击「手动补录」添加该月考勤，或切换回本月打卡。", "Use Manual Entry to log past days, or switch back to this month."),
            ])
        } else {
            let maxListMinutes = summary.listDays.compactMap { $0.effectiveWorkMinutes ?? $0.screen?.totalMinutes }.max() ?? 0
            blocks.append([
                "type": "list",
                "id": "attendance-daily-list",
                "title": locale.t(
                    "\(summary.month.displayTitle(locale: locale))明细",
                    "\(summary.month.displayTitle(locale: locale)) Daily Log"
                ),
                "layout": "compact",
                "rows": summary.listDays.map {
                    dayRow(
                        $0,
                        isOfficeWifiScoped: summary.isOfficeWifiScoped,
                        maxDurationMinutes: maxListMinutes,
                        isRecentlyFilled: recentlyAutoFilledDates.contains($0.dateKey),
                        capabilities: capabilities,
                        locale: locale,
                        calendar: calendar,
                        includeEditAction: true,
                        allowWash: capabilities.chartStyles
                    )
                },
            ])
        }

        return [
            "title": locale.t("考勤助手", "Attendance"),
            "subtitle": subtitle,
            "headerActions": headerActions,
            "blocks": blocks,
            "refreshedAt": formatISO8601(now),
        ]
    }

    // MARK: - Month Toolbar & Forms

    /// Prefers the most recent missing workday in the viewed month for Manual Entry, falling back to today or day 1.
    private static func suggestedManualEntryDateKey(
        summary: MonthlyAttendanceSummary,
        currentMonth: YearMonth,
        calendar: Calendar
    ) -> String {
        if let missingWorkday = summary.listDays.first(where: { day in
            !day.isToday
                && !calendar.isDateInWeekend(day.date)
                && day.completedWorkMinutes == nil
                && ((day.screen?.totalSeconds ?? 0) > 0 || (day.fallbackScreen?.totalSeconds ?? 0) > 0)
        }) {
            return missingWorkday.dateKey
        }
        return summary.month == currentMonth
            ? summary.today.dateKey
            : AttendanceTime.dateKey(year: summary.month.year, month: summary.month.month, day: 1)
    }

    private static func monthToolbarActions(
        selectedMonth: YearMonth,
        currentMonth: YearMonth,
        defaultDateKey: String,
        fillableMissingDaysCount: Int,
        hasExportableRows: Bool,
        capabilities: AttendanceHostCapabilities,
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

        if capabilities.filePicker && hasExportableRows {
            items.append([
                "id": "export-csv",
                "title": locale.t("导出 CSV", "Export CSV"),
                "systemImage": "square.and.arrow.up",
                "style": "quiet",
                "payload": ["month": selectedMonth.id],
                "filePicker": [
                    "title": locale.t("选择导出目录（\(selectedMonth.id)）", "Choose Export Folder (\(selectedMonth.id))"),
                    "prompt": locale.t("导出到此目录", "Export Here"),
                    "allowsMultipleSelection": false,
                    "canChooseDirectories": true,
                ],
            ])
        }

        return items
    }

    private static func editActionForDay(
        _ day: DayAttendanceSnapshot,
        isOfficeWifiScoped: Bool,
        locale: AttendanceLocale,
        calendar: Calendar
    ) -> [String: Any] {
        let isBlankRecord = (day.record == nil || (day.record?.isEmpty ?? true))
        let existingIn = day.record?.clockInMinutes.map { AttendanceTime.formatFormMinutes($0) } ?? ""
        let existingOut = day.record?.clockOutMinutes.map { AttendanceTime.formatFormMinutes($0) } ?? ""
        let primaryScreen = (day.screen?.totalSeconds ?? 0) > 0 ? day.screen : nil
        let refScreen = primaryScreen ?? ((day.fallbackScreen?.totalSeconds ?? 0) > 0 ? day.fallbackScreen : nil)
        let isUsingFallback = (primaryScreen == nil && refScreen != nil)
        let inPlaceholder = refScreen.map { AttendanceTime.formatClockDate($0.firstOnDate, calendar: calendar) } ?? "09:00"
        let outPlaceholder = refScreen.map { AttendanceTime.formatClockDate($0.lastOnDate, calendar: calendar) } ?? "18:30"

        // Pre-fill blank days with screen-on reference so 1-day logging drops from 4 taps to 2 taps (Open -> Save).
        // Today only pre-fills clock-in so live work-hour tracking stays open.
        let defaultIn: String
        let defaultOut: String
        let didPrefillFromScreen: Bool
        if isBlankRecord, let screen = refScreen {
            let firstMins = AttendanceTime.minutesOfDay(for: screen.firstOnDate, calendar: calendar)
            let lastMins = AttendanceTime.minutesOfDay(for: screen.lastOnDate, calendar: calendar)
            defaultIn = AttendanceTime.formatFormMinutes(firstMins)
            if !day.isToday && lastMins > firstMins {
                defaultOut = AttendanceTime.formatFormMinutes(lastMins)
            } else {
                defaultOut = ""
            }
            didPrefillFromScreen = true
        } else {
            defaultIn = existingIn
            defaultOut = existingOut
            didPrefillFromScreen = false
        }

        let subtitle: String
        if let screen = refScreen {
            let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
            let last = AttendanceTime.formatClockDate(screen.lastOnDate, calendar: calendar)
            let dur = AttendanceTime.formatDuration(minutes: screen.totalMinutes)
            let refLabel: String
            if isUsingFallback {
                refLabel = locale.t("本机亮屏参考（非公司 Wi-Fi）", "Local screen ref (outside office)")
            } else if isOfficeWifiScoped {
                refLabel = locale.t("在司亮屏参考", "Office screen ref")
            } else {
                refLabel = locale.t("亮屏参考", "Screen ref")
            }
            if didPrefillFromScreen {
                subtitle = locale.t(
                    "已按\(refLabel)预填（\(first)–\(last) · \(dur)），核对后直接保存",
                    "Pre-filled from \(refLabel) (\(first)–\(last) · \(dur)); review & Save"
                )
            } else {
                subtitle = locale.t(
                    "\(refLabel)：首 \(first) · 末 \(last) · 共 \(dur)",
                    "\(refLabel): \(first) – \(last) · \(dur)"
                )
            }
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
                "defaultValue": defaultIn,
                "required": false,
            ],
            [
                "key": "clockOut",
                "label": locale.t("下班时间", "Clock Out"),
                "kind": "text",
                "placeholder": outPlaceholder,
                "defaultValue": defaultOut,
                "required": false,
            ],
        ]

        if refScreen != nil {
            fields.append([
                "key": "useScreenTimes",
                "label": isUsingFallback
                    ? locale.t("按本机首末亮屏填充", "Fill from Local Screen")
                    : (isOfficeWifiScoped
                        ? locale.t("按在司首末亮屏填充", "Fill from Office Screen")
                        : locale.t("按首末亮屏时间填充", "Fill from Screen On/Off")),
                "kind": "toggle",
                "defaultValue": false,
            ])
        }

        if !isBlankRecord {
            fields.append([
                "key": "clearRecord",
                "label": locale.t("清除当日打卡", "Clear Attendance"),
                "kind": "toggle",
                "defaultValue": false,
            ])
        }

        let buttonTitle = isBlankRecord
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

    // MARK: - Bento KPI Cards (Host v2.8 Instruments + Graceful Legacy Fallback)

    private static func todayWorkMetricCard(
        today: DayAttendanceSnapshot,
        activeOvernight: OvernightShiftSnapshot?,
        capabilities: AttendanceHostCapabilities,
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
            if capabilities.chartStyles {
                card["progress"] = min(1.0, max(0.0, Double(live) / 480.0))
                card["visual"] = [
                    "form": "ring",
                    "dialStyle": "arc270",
                    "cardLayout": "split",
                    "showTicks": true,
                ]
            }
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
            if capabilities.chartStyles {
                card["progress"] = min(1.0, max(0.0, Double(overnight.liveWorkMinutes) / 480.0))
                card["visual"] = [
                    "form": "ring",
                    "dialStyle": "arc270",
                    "cardLayout": "split",
                    "showTicks": true,
                ]
            }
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
        capabilities: AttendanceHostCapabilities,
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
            card["unit"] = "h"
            let totalDec = AttendanceTime.formatDecimalHours(minutes: Double(summary.totalWorkMinutes))
            if compact {
                card["detail"] = locale.t("\(summary.completedDays) 天 · 共 \(totalDec)", "\(summary.completedDays)d · \(totalDec) total")
            } else {
                let avgHM = AttendanceTime.formatDuration(minutes: Int(avg.rounded()))
                card["detail"] = locale.t(
                    "\(summary.completedDays) 天已结算 · 均 \(avgHM) · 共 \(totalDec)",
                    "\(summary.completedDays)d settled · Avg \(avgHM) · Total \(totalDec)"
                )
                // Main page Bento card: embed raw work-hours sparkline with 8h benchmark & 0-RPC probe on Host v2.8
                if capabilities.chartRawScale && summary.workHoursSparkline.count >= 2 {
                    card["sparkline"] = summary.workHoursSparkline
                    card["visual"] = [
                        "curveStyle": "smooth",
                        "series": "series1",
                        "showBenchmark": true,
                        "interactiveProbe": true,
                        "scale": [
                            "mode": "raw",
                            "unit": "h",
                            "min": 0.0,
                            "benchmark": 8.0,
                            "benchmarkLabel": "8h",
                            "labels": summary.workHoursSparklineLabels,
                        ] as [String: Any],
                    ] as [String: Any]
                }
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
            card["unit"] = "h"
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
        wifiScope: AttendanceWifiScopeState,
        backfillState: AttendanceActivityState?,
        capabilities: AttendanceHostCapabilities,
        locale: AttendanceLocale,
        calendar: Calendar,
        compact: Bool
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "kpi-today-screen",
            "label": wifiScope.isRestricted
                ? locale.t("在司亮屏", "Office Screen")
                : locale.t("今日亮屏", "Screen On"),
            "tone": "neutral",
        ]
        if wifiScope.isRestricted && wifiScope.matchStatus.isUnavailable {
            card["badge"] = locale.t("需授权", "Auth")
            card["badgeTone"] = "warning"
        }
        // Full `running -> done` declarative activityState lifecycle (covers initial scan & Cmd+R force refresh)
        if capabilities.activityState, let state = backfillState, state != .idle, !wifiScope.isRestricted {
            card["state"] = state.rawValue
        }
        if let screen, screen.totalSeconds > 0 {
            card["value"] = AttendanceTime.formatDuration(minutes: screen.totalMinutes)
            let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
            let last = AttendanceTime.formatClockDate(screen.lastOnDate, calendar: calendar)
            card["detail"] = compact
                ? locale.t("首 \(first) · 末 \(last)", "\(first) – \(last)")
                : locale.t("首次 \(first) · 最后 \(last)", "First \(first) · Last \(last)")
            if capabilities.chartStyles {
                card["progress"] = min(1.0, max(0.0, Double(screen.totalMinutes) / 480.0))
                card["visual"] = [
                    "form": "segments",
                    "segments": "auto",
                ]
            }
        } else {
            card["value"] = "—"
            if wifiScope.isRestricted {
                switch wifiScope.matchStatus {
                case let .matched(ssid):
                    let shortSSID = compact ? truncateDisplayWidth(ssid, maxUnits: 12) : truncateDisplayWidth(ssid, maxUnits: 20)
                    card["detail"] = compact
                        ? locale.t("已连 \(shortSSID)", "On \(shortSSID)")
                        : locale.t("已连 \(shortSSID) · 采集中", "On \(shortSSID) · Sampling")
                case .notMatched:
                    card["detail"] = compact
                        ? locale.t("未连公司 Wi-Fi", "Outside office")
                        : locale.t("非公司 Wi-Fi · 不计入", "Outside office Wi-Fi")
                case .unavailable:
                    card["detail"] = compact
                        ? locale.t("需授权读 Wi-Fi", "Wi-Fi auth needed")
                        : locale.t("需授予定位以识别 Wi-Fi", "Authorize Location for Wi-Fi")
                case .unrestricted:
                    card["detail"] = locale.t("正在采集亮屏记录", "Sampling display activity")
                }
            } else {
                card["detail"] = locale.t("正在采集亮屏记录", "Sampling display activity")
            }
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
            if !locale.isEnglish {
                card["unit"] = "次"
            }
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
        capabilities: AttendanceHostCapabilities,
        locale: AttendanceLocale,
        compact: Bool,
        span: Int? = nil
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "kpi-avg-keystrokes",
            "label": locale.t("日均敲击", "Avg Keys/Day"),
            "badge": summary.month.shortTitle(locale: locale),
            "badgeTone": "neutral",
            "tone": "neutral",
        ]
        if let span, !compact {
            card["span"] = span
        }
        if let avg = summary.averageDailyKeystrokes, summary.keystrokeDays > 0 {
            let avgFmt = AttendanceTime.formatCount(Int(avg.rounded()))
            card["value"] = locale.t("\(avgFmt) 次", avgFmt)
            if !locale.isEnglish {
                card["unit"] = "次"
            }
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
            if !compact && capabilities.chartRawScale && summary.keystrokesSparkline.count >= 2 {
                var scale: [String: Any] = [
                    "mode": "raw",
                    "min": 0.0,
                    "benchmark": avg.rounded(),
                    "benchmarkLabel": locale.t("日均 \(avgFmt)", "Avg \(avgFmt)"),
                    "labels": summary.keystrokesSparklineLabels,
                ]
                if !locale.isEnglish {
                    scale["unit"] = "次"
                }
                card["sparkline"] = summary.keystrokesSparkline
                card["visual"] = [
                    "curveStyle": "smooth",
                    "series": "series2",
                    "showBenchmark": true,
                    "interactiveProbe": true,
                    "scale": scale,
                ] as [String: Any]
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
            if !locale.isEnglish {
                card["unit"] = "次"
            }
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
            "label": summary.isOfficeWifiScoped
                ? locale.t("日均在司", "Avg Office")
                : locale.t("日均亮屏", "Avg Screen"),
            "tone": "neutral",
        ]
        if let avgSec = summary.averageScreenSeconds, avgSec > 0 {
            let avgMins = Int((avgSec / 60.0).rounded())
            card["value"] = AttendanceTime.formatDuration(minutes: avgMins)
            card["detail"] = summary.isOfficeWifiScoped
                ? locale.t("共 \(summary.screenDays) 天有在司亮屏", "\(summary.screenDays) days on office Wi-Fi")
                : locale.t("共 \(summary.screenDays) 天有亮屏记录", "\(summary.screenDays) days with screen logs")
        } else {
            card["value"] = "—"
            card["detail"] = summary.isOfficeWifiScoped
                ? locale.t("该月暂无在司亮屏", "No office screen logs")
                : locale.t("该月暂无亮屏记录", "No screen logs")
        }
        return card
    }

    // MARK: - Company Wi-Fi Scope Section & Form

    private static func companyWifiSectionBlock(
        wifiScope: AttendanceWifiScopeState,
        locale: AttendanceLocale
    ) -> [String: Any] {
        let hardware = wifiScope.hardware

        // Steady-state compaction: when office Wi-Fi lock is enabled AND currently matched,
        // collapse into a single compact row so the daily attendance log surfaces higher on screen.
        if wifiScope.isRestricted, case let .matched(ssid) = wifiScope.matchStatus {
            let listTitle = locale.t(
                "公司 Wi-Fi 名单（\(wifiScope.companySSIDs.count) 个）",
                "Office Wi-Fi List (\(wifiScope.companySSIDs.count))"
            )
            let listSubtitle = formatCompanySSIDSummary(wifiScope.companySSIDs, locale: locale)
            let matchedRow: [String: Any] = [
                "id": "company-wifi-list-row",
                "symbol": "wifi",
                "title": listTitle,
                "subtitle": listSubtitle,
                "secondaryValue": locale.t("当前 \(truncateDisplayWidth(ssid, maxUnits: 16))", "On \(truncateDisplayWidth(ssid, maxUnits: 16))"),
                "badge": locale.t("在公司", "Office"),
                "badgeTone": "accent",
                "action": editCompanyWifisAction(wifiScope: wifiScope, locale: locale),
            ]
            return [
                "type": "list",
                "id": "attendance-company-wifi",
                "title": locale.t("公司 Wi-Fi 范围", "Office Wi-Fi Scope"),
                "layout": "compact",
                "rows": [matchedRow],
            ]
        }

        let currentTitle: String
        let currentSubtitle: String
        let currentAction: [String: Any]
        var currentBadge: String?
        var currentBadgeTone = "neutral"

        if !hardware.hasWifiInterface {
            currentTitle = locale.t("当前 Wi-Fi：未检测到网卡", "Current Wi-Fi: Unavailable")
            currentSubtitle = locale.t("当前 Mac 未发现可用 Wi-Fi 接口，默认记录全部亮屏", "No Wi-Fi interface found; tracking all screen-on time")
            currentAction = [
                "id": "refresh-wifi",
                "title": locale.t("重新检测", "Refresh"),
                "style": "quiet",
            ]
        } else if !hardware.isPowerOn {
            currentTitle = locale.t("当前 Wi-Fi：已关闭", "Current Wi-Fi: Off")
            currentSubtitle = wifiScope.isRestricted
                ? locale.t("已暂停记录在司亮屏；开启并连接公司 Wi-Fi 后自动恢复", "Office screen tracking paused while Wi-Fi is off")
                : locale.t("开启并连接公司 Wi-Fi 后可一键设为公司网络", "Turn on and join office Wi-Fi to lock it in 1 click")
            currentAction = [
                "id": "refresh-wifi",
                "title": locale.t("重新检测", "Refresh"),
                "style": "quiet",
            ]
        } else if let ssid = hardware.currentSSID {
            currentTitle = locale.t("当前 Wi-Fi：\(ssid)", "Current Wi-Fi: \(ssid)")
            switch wifiScope.matchStatus {
            case .unrestricted:
                currentSubtitle = locale.t(
                    "未限定 · 锁定后仅记录在司亮屏与补卡",
                    "All screen time · Lock to track office only"
                )
                currentAction = [
                    "id": "add-current-wifi",
                    "title": locale.t("设为公司 Wi-Fi", "Lock as Office"),
                    "systemImage": "plus",
                    "style": "secondary",
                    "payload": ["ssid": ssid],
                ]
            case .matched:
                currentSubtitle = locale.t(
                    "已命中 · 正在记录在司首末亮屏",
                    "Matched · Tracking office screen hours"
                )
                currentBadge = locale.t("在公司", "Office")
                currentBadgeTone = "accent"
                currentAction = [
                    "id": "remove-current-wifi",
                    "title": locale.t("移出名单", "Remove"),
                    "style": "quiet",
                    "payload": ["ssid": ssid],
                ]
            case .notMatched:
                currentSubtitle = locale.t(
                    "非公司网络 · 回家亮屏不计入补卡",
                    "Outside office · Excluded from auto-fill"
                )
                currentBadge = locale.t("非公司", "Other")
                currentAction = [
                    "id": "add-current-wifi",
                    "title": locale.t("加入名单", "Add to List"),
                    "systemImage": "plus",
                    "style": "secondary",
                    "payload": ["ssid": ssid],
                ]
            case .unavailable:
                currentSubtitle = locale.t("需授权读取当前 Wi-Fi 名称", "Authorization needed for Wi-Fi SSID")
                currentAction = [
                    "id": "request-wifi-auth",
                    "title": locale.t("授权读取", "Authorize"),
                    "style": "secondary",
                ]
            }
        } else if hardware.locationAuthStatus == .authorized {
            currentTitle = locale.t("当前 Wi-Fi：未连接网络", "Current Wi-Fi: Not Connected")
            currentSubtitle = wifiScope.isRestricted
                ? locale.t("未连接公司 Wi-Fi · 暂不计入在司亮屏", "Not on office Wi-Fi · Tracking paused")
                : locale.t("连接公司 Wi-Fi 后可一键锁定", "Join office Wi-Fi to lock it in 1 click")
            currentAction = [
                "id": "refresh-wifi",
                "title": locale.t("重新检测", "Refresh"),
                "style": "quiet",
            ]
        } else {
            currentTitle = locale.t("当前 Wi-Fi：需授权读取名称", "Current Wi-Fi: Permission Needed")
            currentBadge = locale.t("需授权", "Auth")
            currentBadgeTone = wifiScope.isRestricted ? "warning" : "neutral"
            switch hardware.locationAuthStatus {
            case .notDetermined:
                currentSubtitle = locale.t(
                    "需授予定位服务以读取 Wi-Fi 名称（不上传位置）",
                    "Location Services needed to read Wi-Fi SSID"
                )
                currentAction = [
                    "id": "request-wifi-auth",
                    "title": locale.t("授权读取 Wi-Fi", "Authorize"),
                    "systemImage": "location",
                    "style": "secondary",
                ]
            case .denied, .restricted, .disabled:
                currentSubtitle = locale.t(
                    "请在「系统设置 → 定位服务」开启 AI Bro",
                    "Enable AI Bro in System Settings → Location Services"
                )
                currentAction = [
                    "id": "request-wifi-auth",
                    "title": locale.t("打开定位设置", "Open Settings"),
                    "systemImage": "gear",
                    "style": "secondary",
                ]
            case .hostUpgradeRequired:
                currentSubtitle = locale.t(
                    "升级 AI Bro 基座（v1.3.5+）以自动识别 Wi-Fi",
                    "Upgrade AI Bro Host (v1.3.5+) to detect SSID"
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
            "id": "company-wifi-current-row",
            "symbol": "wifi",
            "title": currentTitle,
            "subtitle": currentSubtitle,
            "badgeTone": currentBadgeTone,
            "action": currentAction,
        ]
        if let currentBadge {
            currentRow["badge"] = currentBadge
        }

        let listTitle = wifiScope.companySSIDs.isEmpty
            ? locale.t("公司 Wi-Fi 名单（未限定）", "Office Wi-Fi List (All)")
            : locale.t("公司 Wi-Fi 名单（\(wifiScope.companySSIDs.count) 个）", "Office Wi-Fi List (\(wifiScope.companySSIDs.count))")
        let listSubtitle = wifiScope.companySSIDs.isEmpty
            ? locale.t(
                "锁定后回家亮屏不再拉长至 23:59",
                "Lock office Wi-Fi so home usage won't skew auto-fill"
            )
            : formatCompanySSIDSummary(wifiScope.companySSIDs, locale: locale)

        var listRow: [String: Any] = [
            "id": "company-wifi-list-row",
            "symbol": "building.2",
            "title": listTitle,
            "subtitle": listSubtitle,
            "badgeTone": "neutral",
            "action": editCompanyWifisAction(wifiScope: wifiScope, locale: locale),
        ]
        if wifiScope.companySSIDs.isEmpty {
            listRow["value"] = locale.t("全部亮屏", "All")
        }

        return [
            "type": "list",
            "id": "attendance-company-wifi",
            "title": locale.t("公司 Wi-Fi 范围", "Office Wi-Fi Scope"),
            "layout": "compact",
            "rows": [currentRow, listRow],
        ]
    }

    private static func editCompanyWifisAction(
        wifiScope: AttendanceWifiScopeState,
        locale: AttendanceLocale
    ) -> [String: Any] {
        var fields: [[String: Any]] = [
            [
                "key": "companySSIDs",
                "label": locale.t("公司 Wi-Fi 名称（每行一个）", "Office Wi-Fi Names (one per line)"),
                "kind": "multiline",
                "placeholder": locale.t("例如：\nCorp-5G\nCorp-Office", "e.g.\nCorp-5G\nCorp-Office"),
                "defaultValue": wifiScope.companySSIDs.joined(separator: "\n"),
                "required": false,
            ],
        ]

        if let currentSSID = wifiScope.hardware.currentSSID,
           !AttendanceWifiSSIDMatcher.contains(ssid: currentSSID, in: wifiScope.companySSIDs) {
            fields.append([
                "key": "addCurrentWifi",
                "label": locale.t("加入当前 Wi-Fi（\(currentSSID)）", "Add Current Wi-Fi (\(currentSSID))"),
                "kind": "toggle",
                "defaultValue": false,
            ])
        }

        let pickableSaved = wifiScope.hardware.savedSSIDs.filter { saved in
            !AttendanceWifiSSIDMatcher.contains(ssid: saved, in: wifiScope.companySSIDs)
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

        if !wifiScope.companySSIDs.isEmpty {
            fields.append([
                "key": "clearCompanyWifis",
                "label": locale.t("清空名单（恢复记录全部亮屏）", "Clear List (Track All Screen Time)"),
                "kind": "toggle",
                "defaultValue": false,
            ])
        }

        let subtitle: String = {
            if let current = wifiScope.hardware.currentSSID {
                return locale.t(
                    "当前连接：\(current)。锁定后仅连接名单内 Wi-Fi 才计入在司亮屏与一键补考勤；留空则记录全部亮屏。",
                    "Connected to \(current). Only screen time on listed Wi-Fi counts toward office presence & auto-fill; leave blank for all."
                )
            }
            return locale.t(
                "每行填写一个公司 Wi-Fi 名称（支持含空格）；留空则恢复记录本机全部亮屏。",
                "Enter one office Wi-Fi name per line (spaces supported). Leave blank to track all screen time."
            )
        }()

        return [
            "id": "edit-company-wifis",
            "title": wifiScope.companySSIDs.isEmpty
                ? locale.t("配置名单", "Configure")
                : locale.t("管理名单", "Manage"),
            "style": "quiet",
            "form": [
                "title": locale.t("公司 Wi-Fi 名单", "Office Wi-Fi List"),
                "subtitle": subtitle,
                "submitTitle": locale.t("保存", "Save"),
                "fields": fields,
            ],
        ]
    }

    private static func formatCompanySSIDSummary(_ ssids: [String], locale: AttendanceLocale) -> String {
        guard !ssids.isEmpty else { return locale.t("未限定", "All") }
        let preview = ssids.prefix(3).joined(separator: " / ")
        if ssids.count > 3 {
            return locale.t("\(preview) 等 \(ssids.count) 个", "\(preview) +\(ssids.count - 3)")
        }
        return preview
    }

    // MARK: - Chart Controls, Daily / 90-Day Bars, Composition & Heatmap (Host v2.8)

    private static func chartControlsBlock(
        chartMetric: AttendanceChartMetric,
        chartRange: AttendanceChartRange,
        capabilities: AttendanceHostCapabilities,
        locale: AttendanceLocale
    ) -> [String: Any]? {
        // Keep all chart switcher buttons `secondary` (selected) or `quiet` (unselected) so top-right Punch remains the sole `primary` button.
        var items: [[String: Any]] = [
            [
                "id": "chart-metric-workHours",
                "title": locale.t("工时", "Hours"),
                "style": chartMetric == .workHours ? "secondary" : "quiet",
            ],
            [
                "id": "chart-metric-screenTime",
                "title": locale.t("亮屏", "Screen"),
                "style": chartMetric == .screenTime ? "secondary" : "quiet",
            ],
            [
                "id": "chart-metric-keystrokes",
                "title": locale.t("敲击", "Keys"),
                "style": chartMetric == .keystrokes ? "secondary" : "quiet",
            ],
        ]
        if capabilities.chartRawScale {
            items.append([
                "id": "chart-range-month",
                "title": locale.t("本月", "Month"),
                "style": chartRange == .month ? "secondary" : "quiet",
            ])
            items.append([
                "id": "chart-range-last90Days",
                "title": locale.t("近 90 天", "90 Days"),
                "style": chartRange == .last90Days ? "secondary" : "quiet",
            ])
        }
        return [
            "type": "actions",
            "id": "attendance-chart-controls",
            "items": items,
        ]
    }

    private static func dailyBarsBlock(
        summary: MonthlyAttendanceSummary,
        chartMetric: AttendanceChartMetric,
        chartRange: AttendanceChartRange,
        trendDays: [TrendDayPoint],
        capabilities: AttendanceHostCapabilities,
        locale: AttendanceLocale,
        calendar: Calendar
    ) -> [String: Any]? {
        let sourcePoints: [TrendDayPoint]
        if chartRange == .last90Days && capabilities.chartRawScale && !trendDays.isEmpty {
            sourcePoints = trendDays
        } else {
            sourcePoints = summary.chartDays.map { day in
                TrendDayPoint(
                    dateKey: day.dateKey,
                    date: day.date,
                    isToday: day.isToday,
                    isWorking: day.isWorking,
                    effectiveWorkMinutes: day.effectiveWorkMinutes,
                    clockOutMinutes: day.record?.clockOutMinutes,
                    screen: day.screen,
                    keystrokes: day.keystrokes
                )
            }
        }
        guard !sourcePoints.isEmpty else { return nil }

        let hasWorkHours = sourcePoints.contains { ($0.effectiveWorkMinutes ?? 0) > 0 }
        let hasScreenHours = sourcePoints.contains { ($0.screen?.totalMinutes ?? 0) > 0 }
        let hasKeystrokes = sourcePoints.contains { ($0.keystrokes ?? 0) > 0 }

        // Resolve effective metric (fallback gracefully to screen time when user hasn't punched yet on default workHours mode)
        let resolvedMetric: AttendanceChartMetric
        switch chartMetric {
        case .workHours:
            if hasWorkHours {
                resolvedMetric = .workHours
            } else if hasScreenHours {
                resolvedMetric = .screenTime
            } else if hasKeystrokes {
                resolvedMetric = .keystrokes
            } else {
                return nil
            }
        case .screenTime:
            guard hasScreenHours || hasWorkHours else { return nil }
            resolvedMetric = hasScreenHours ? .screenTime : .workHours
        case .keystrokes:
            guard hasKeystrokes || hasWorkHours || hasScreenHours else { return nil }
            resolvedMetric = hasKeystrokes ? .keystrokes : (hasWorkHours ? .workHours : .screenTime)
        }

        let is90d = (chartRange == .last90Days && capabilities.chartRawScale && !trendDays.isEmpty)
        let scrTag = summary.isOfficeWifiScoped ? locale.t("在司", "Office") : locale.t("亮屏", "Screen")

        switch resolvedMetric {
        case .workHours:
            let peakMins = sourcePoints.compactMap(\.effectiveWorkMinutes).max() ?? 0
            let maxMinutes = max(600.0, Double(peakMins))
            let nonZeroWork = sourcePoints.compactMap { pt -> Int? in
                guard !pt.isWorking, let m = pt.effectiveWorkMinutes, m > 0 else { return nil }
                return m
            }
            let benchmarkHours: Double
            let benchmarkLabel: String
            if !nonZeroWork.isEmpty {
                let avgMins = Double(nonZeroWork.reduce(0, +)) / Double(nonZeroWork.count)
                benchmarkHours = (avgMins / 60.0 * 100.0).rounded() / 100.0
                let avgText = AttendanceTime.formatDecimalHours(minutes: avgMins)
                benchmarkLabel = is90d ? locale.t("均 \(avgText)", "Avg \(avgText)") : locale.t("月均 \(avgText)", "Avg \(avgText)")
            } else {
                benchmarkHours = 8.0
                benchmarkLabel = "8h"
            }

            let items: [[String: Any]] = sourcePoints.map { pt in
                let label = barAxisLabel(for: pt.date, isMultiMonth: is90d, calendar: calendar)
                let minutes = pt.effectiveWorkMinutes ?? 0
                let hours = (Double(minutes) / 60.0 * 100.0).rounded() / 100.0
                let valueText: String
                let tone: String
                let isHighlight = pt.isToday || (peakMins > 0 && minutes == peakMins)

                if minutes > 0 {
                    let workText = AttendanceTime.formatDuration(minutes: minutes)
                    let workSegment: String
                    if pt.isWorking {
                        if let outMins = pt.clockOutMinutes {
                            let outText = AttendanceTime.formatCompactClockMinutes(outMins)
                            workSegment = locale.t("在岗 \(workText)（末卡 \(outText)）", "Live \(workText) (Last \(outText))")
                        } else {
                            workSegment = locale.t("在岗 \(workText)", "Live \(workText)")
                        }
                    } else {
                        workSegment = locale.t("工时 \(workText)", "Work \(workText)")
                    }
                    if let screen = pt.screen, screen.totalMinutes > 0 {
                        let scrText = AttendanceTime.formatDuration(minutes: screen.totalMinutes)
                        valueText = "\(pt.dateKey) · \(workSegment) · \(scrTag) \(scrText)"
                    } else {
                        valueText = "\(pt.dateKey) · \(workSegment)"
                    }
                    tone = pt.isToday ? "accent" : "neutral"
                } else {
                    valueText = locale.t("\(pt.dateKey) · 未打卡", "\(pt.dateKey) · No punch")
                    tone = "neutral"
                }

                var bar: [String: Any] = [
                    "id": "bar-\(pt.dateKey)",
                    "label": label,
                    "fraction": min(1.0, max(0.0, Double(minutes) / maxMinutes)),
                    "valueText": valueText,
                    "tone": tone,
                ]
                if capabilities.chartRawScale {
                    bar["value"] = hours
                    bar["highlight"] = isHighlight
                    if !pt.isToday && minutes > 0 {
                        bar["series"] = "series1"
                    }
                }
                return bar
            }

            let title = is90d ? locale.t("近 90 天工时", "90-Day Work Hours") : locale.t("每日工时", "Daily Work Hours")
            let subtitle: String
            if is90d {
                let daysCount = nonZeroWork.count
                subtitle = daysCount > 0
                    ? locale.t("\(benchmarkLabel) · 已结算 \(daysCount) 天", "\(benchmarkLabel) · \(daysCount)d settled")
                    : locale.t("近 90 天每日打卡趋势", "90-day punch trend")
            } else if let avg = summary.averageWorkMinutes {
                let avgText = AttendanceTime.formatDecimalHours(minutes: avg)
                subtitle = locale.t("月均 \(avgText) · \(summary.completedDays) 天", "Avg \(avgText) · \(summary.completedDays)d")
            } else {
                subtitle = summary.month.displayTitle(locale: locale)
            }

            return assembleBarsBlock(
                title: title,
                subtitle: subtitle,
                items: items,
                unit: "h",
                benchmark: benchmarkHours,
                benchmarkLabel: benchmarkLabel,
                capabilities: capabilities
            )

        case .screenTime:
            let peakMins = sourcePoints.compactMap { $0.screen?.totalMinutes }.max() ?? 0
            let maxMinutes = max(600.0, Double(peakMins))
            let activeScreenMins = sourcePoints.compactMap { $0.screen?.totalMinutes }.filter { $0 > 0 }
            let benchmarkHours: Double
            let benchmarkLabel: String
            if !activeScreenMins.isEmpty {
                let avgMins = Double(activeScreenMins.reduce(0, +)) / Double(activeScreenMins.count)
                benchmarkHours = (avgMins / 60.0 * 100.0).rounded() / 100.0
                let avgDur = AttendanceTime.formatDuration(minutes: Int(avgMins.rounded()))
                benchmarkLabel = locale.t("日均 \(avgDur)", "Avg \(avgDur)")
            } else {
                benchmarkHours = 8.0
                benchmarkLabel = "8h"
            }

            let items: [[String: Any]] = sourcePoints.map { pt in
                let label = barAxisLabel(for: pt.date, isMultiMonth: is90d, calendar: calendar)
                let minutes = pt.screen?.totalMinutes ?? 0
                let hours = (Double(minutes) / 60.0 * 100.0).rounded() / 100.0
                let valueText: String
                let tone: String
                let isHighlight = pt.isToday || (peakMins > 0 && minutes == peakMins)

                if let screen = pt.screen, minutes > 0 {
                    let scrText = AttendanceTime.formatDuration(minutes: minutes)
                    let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
                    let last = AttendanceTime.formatClockDate(screen.lastOnDate, calendar: calendar)
                    valueText = locale.t("\(pt.dateKey) · \(scrTag) \(scrText)（\(first)–\(last)）", "\(pt.dateKey) · \(scrTag) \(scrText) (\(first)–\(last))")
                    tone = pt.isToday ? "accent" : "neutral"
                } else {
                    valueText = locale.t("\(pt.dateKey) · 无记录", "\(pt.dateKey) · No data")
                    tone = "neutral"
                }

                var bar: [String: Any] = [
                    "id": "bar-\(pt.dateKey)",
                    "label": label,
                    "fraction": min(1.0, max(0.0, Double(minutes) / maxMinutes)),
                    "valueText": valueText,
                    "tone": tone,
                ]
                if capabilities.chartRawScale {
                    bar["value"] = hours
                    bar["highlight"] = isHighlight
                    if !pt.isToday && minutes > 0 {
                        bar["series"] = "series2"
                    }
                }
                return bar
            }

            let title: String
            if is90d {
                title = summary.isOfficeWifiScoped ? locale.t("近 90 天在司亮屏", "90-Day Office Screen") : locale.t("近 90 天亮屏", "90-Day Screen On")
            } else {
                title = summary.isOfficeWifiScoped ? locale.t("每日在司亮屏", "Daily Office Screen") : locale.t("每日亮屏时长", "Daily Screen On")
            }
            let subtitle: String
            if !hasWorkHours && chartMetric == .workHours, let avgSec = summary.averageScreenSeconds {
                let avgDur = AttendanceTime.formatDuration(minutes: Int((avgSec / 60.0).rounded()))
                subtitle = locale.t("日均 \(avgDur) · 打卡后切换为工时", "Avg \(avgDur) · Switches to work hours once punched")
            } else if !activeScreenMins.isEmpty {
                subtitle = locale.t("\(benchmarkLabel) · \(activeScreenMins.count) 天", "\(benchmarkLabel) · \(activeScreenMins.count)d")
            } else {
                subtitle = summary.month.displayTitle(locale: locale)
            }

            return assembleBarsBlock(
                title: title,
                subtitle: subtitle,
                items: items,
                unit: "h",
                benchmark: benchmarkHours,
                benchmarkLabel: benchmarkLabel,
                capabilities: capabilities
            )

        case .keystrokes:
            let peakKeys = sourcePoints.compactMap(\.keystrokes).max() ?? 0
            let maxKeys = max(1000.0, Double(peakKeys))
            let nonZeroKeys = sourcePoints.compactMap(\.keystrokes).filter { $0 > 0 }
            let avgKeys = nonZeroKeys.isEmpty ? 0.0 : Double(nonZeroKeys.reduce(0, +)) / Double(nonZeroKeys.count)
            let avgFmt = AttendanceTime.formatCount(Int(avgKeys.rounded()))
            let benchmarkLabel = locale.t("日均 \(avgFmt)", "Avg \(avgFmt)")

            let items: [[String: Any]] = sourcePoints.map { pt in
                let label = barAxisLabel(for: pt.date, isMultiMonth: is90d, calendar: calendar)
                let keys = pt.keystrokes ?? 0
                let isHighlight = pt.isToday || (peakKeys > 0 && keys == peakKeys)
                let valueText: String = keys > 0
                    ? locale.t("\(pt.dateKey) · 敲击 \(AttendanceTime.formatCount(keys)) 次", "\(pt.dateKey) · \(AttendanceTime.formatCount(keys)) keys")
                    : locale.t("\(pt.dateKey) · 无记录", "\(pt.dateKey) · No data")
                let tone = pt.isToday ? "accent" : "neutral"

                var bar: [String: Any] = [
                    "id": "bar-\(pt.dateKey)",
                    "label": label,
                    "fraction": min(1.0, max(0.0, Double(keys) / maxKeys)),
                    "valueText": valueText,
                    "tone": tone,
                ]
                if capabilities.chartRawScale {
                    bar["value"] = Double(keys)
                    bar["highlight"] = isHighlight
                    if !pt.isToday && keys > 0 {
                        bar["series"] = "series3"
                    }
                }
                return bar
            }

            let title = is90d ? locale.t("近 90 天敲击", "90-Day Keystrokes") : locale.t("每日敲击", "Daily Keystrokes")
            let subtitle = nonZeroKeys.isEmpty
                ? summary.month.displayTitle(locale: locale)
                : locale.t("\(benchmarkLabel) · 峰值 \(AttendanceTime.formatCount(peakKeys))", "\(benchmarkLabel) · Peak \(AttendanceTime.formatCount(peakKeys))")

            return assembleBarsBlock(
                title: title,
                subtitle: subtitle,
                items: items,
                unit: locale.isEnglish ? "" : "次",
                benchmark: avgKeys > 0 ? avgKeys.rounded() : nil,
                benchmarkLabel: avgKeys > 0 ? benchmarkLabel : nil,
                capabilities: capabilities
            )
        }
    }

    private static func barAxisLabel(for date: Date, isMultiMonth: Bool, calendar: Calendar) -> String {
        let comps = calendar.dateComponents([.month, .day], from: date)
        let d = comps.day ?? 1
        if isMultiMonth {
            let m = comps.month ?? 1
            return String(format: "%02d-%02d", m, d)
        }
        return String(format: "%02d", d)
    }

    private static func assembleBarsBlock(
        title: String,
        subtitle: String,
        items: [[String: Any]],
        unit: String,
        benchmark: Double?,
        benchmarkLabel: String?,
        capabilities: AttendanceHostCapabilities
    ) -> [String: Any] {
        var block: [String: Any] = [
            "type": "bars",
            "id": "attendance-daily-bars",
            "title": title,
            "subtitle": subtitle,
            "items": items,
        ]
        if capabilities.chartRawScale {
            var scale: [String: Any] = [
                "mode": "raw",
                "min": 0.0,
            ]
            if !unit.isEmpty {
                scale["unit"] = unit
            }
            if let benchmark, benchmark > 0 {
                scale["benchmark"] = benchmark
            }
            if let benchmarkLabel {
                scale["benchmarkLabel"] = benchmarkLabel
            }
            block["scale"] = scale
            block["visual"] = [
                "barStyle": "skyline",
                "showGrid": true,
                "showBenchmark": benchmark != nil,
                "interactiveProbe": true,
                "scale": scale,
            ] as [String: Any]
        }
        return block
    }

    // MARK: - Host v2.8 Composition Block

    private static func compositionBlock(
        summary: MonthlyAttendanceSummary,
        locale: AttendanceLocale
    ) -> [String: Any]? {
        let comp = summary.composition

        // Mode A: When company Wi-Fi lock is active and any screen time exists in this month,
        // visually prove how much office vs non-office (home/mobile) screen time was separated.
        let totalScopedScreen = comp.officeScreenMinutes + comp.nonOfficeScreenMinutes
        if summary.isOfficeWifiScoped && totalScopedScreen > 0 {
            var segments: [[String: Any]] = []
            if comp.officeScreenMinutes > 0 {
                let dur = AttendanceTime.formatDuration(minutes: comp.officeScreenMinutes)
                segments.append([
                    "id": "seg-office-screen",
                    "label": locale.t("在司亮屏", "Office Screen"),
                    "value": Double(comp.officeScreenMinutes) / 60.0,
                    "valueText": dur,
                    "detail": locale.t("计入在司首末与一键补卡", "Eligible for office auto-fill"),
                    "series": "series1",
                ])
            }
            if comp.nonOfficeScreenMinutes > 0 {
                let dur = AttendanceTime.formatDuration(minutes: comp.nonOfficeScreenMinutes)
                segments.append([
                    "id": "seg-nonoffice-screen",
                    "label": locale.t("非司 / 居家", "Outside Office"),
                    "value": Double(comp.nonOfficeScreenMinutes) / 60.0,
                    "valueText": dur,
                    "detail": locale.t("已自动剥离，不污染一键补卡", "Excluded from auto-fill"),
                    "series": "series4",
                ])
            }
            guard !segments.isEmpty else { return nil }
            let totalHours = AttendanceTime.formatDecimalHours(minutes: Double(totalScopedScreen))
            return [
                "type": "composition",
                "id": "attendance-month-composition",
                "title": locale.t("本月在司亮屏构成", "Office vs Outside Screen"),
                "subtitle": locale.t("按公司 Wi-Fi 范围自动隔离居家使用", "Office Wi-Fi lock isolates home usage"),
                "totalText": totalHours,
                "segments": segments,
            ]
        }

        // Mode B: Workday attendance status distribution for the viewed month.
        let totalWorkdays = comp.completedWorkdays + comp.activeOrPartialWorkdays + comp.fillableWorkdays + comp.otherWorkdays
        guard totalWorkdays > 0 else { return nil }

        var segments: [[String: Any]] = []
        if comp.completedWorkdays > 0 {
            segments.append([
                "id": "seg-completed",
                "label": locale.t("已结算", "Settled"),
                "value": Double(comp.completedWorkdays),
                "valueText": locale.t("\(comp.completedWorkdays) 天", "\(comp.completedWorkdays)d"),
                "series": "series1",
            ])
        }
        if comp.activeOrPartialWorkdays > 0 {
            segments.append([
                "id": "seg-active",
                "label": locale.t("在岗 / 单侧", "Live / Partial"),
                "value": Double(comp.activeOrPartialWorkdays),
                "valueText": locale.t("\(comp.activeOrPartialWorkdays) 天", "\(comp.activeOrPartialWorkdays)d"),
                "series": "series2",
            ])
        }
        if comp.fillableWorkdays > 0 {
            segments.append([
                "id": "seg-fillable",
                "label": locale.t("可一键补卡", "Fillable"),
                "value": Double(comp.fillableWorkdays),
                "valueText": locale.t("\(comp.fillableWorkdays) 天", "\(comp.fillableWorkdays)d"),
                "tone": "warning",
            ])
        }
        if comp.otherWorkdays > 0 {
            segments.append([
                "id": "seg-other",
                "label": locale.t("未打卡 / 休假", "Off / Blank"),
                "value": Double(comp.otherWorkdays),
                "valueText": locale.t("\(comp.otherWorkdays) 天", "\(comp.otherWorkdays)d"),
                "tone": "neutral",
            ])
        }
        guard segments.count >= 2 else { return nil }

        return [
            "type": "composition",
            "id": "attendance-month-composition",
            "title": locale.t("\(summary.month.shortTitle(locale: locale))工作日构成", "\(summary.month.shortTitle(locale: locale)) Workday Breakdown"),
            "subtitle": locale.t("周一至周五出勤覆盖概览", "Mon–Fri attendance coverage"),
            "totalText": locale.t("\(totalWorkdays) 个工作日", "\(totalWorkdays) workdays"),
            "segments": segments,
        ]
    }

    // MARK: - Host v2.8 Attendance Rhythm Heatmap (16 Weeks)

    private static func heatmapBlock(
        cells: [HeatmapDayCell],
        isOfficeWifiScoped: Bool,
        locale: AttendanceLocale,
        calendar: Calendar
    ) -> [String: Any]? {
        guard !cells.isEmpty else { return nil }
        let activeCells = cells.filter { $0.level > 0 }
        guard !activeCells.isEmpty else { return nil }

        let scrTag = isOfficeWifiScoped ? locale.t("在司", "Office") : locale.t("亮屏", "Screen")
        let columns = max(1, (cells.count + 6) / 7)
        let avgActiveHours = activeCells.reduce(0.0) { $0 + $1.hoursValue } / Double(activeCells.count)
        let avgText = String(format: "%.1fh", avgActiveHours)

        let payloadCells: [[String: Any]] = cells.map { cell in
            let dayLabel = AttendanceTime.formatDayLabel(cell.date, locale: locale, calendar: calendar)
            let valueText: String
            if let workMins = cell.workMinutes, workMins > 0 {
                let workDur = AttendanceTime.formatDuration(minutes: workMins)
                if let screen = cell.screen, screen.totalMinutes > 0 {
                    let scrDur = AttendanceTime.formatDuration(minutes: screen.totalMinutes)
                    valueText = locale.t("\(cell.dateKey) · 工时 \(workDur) · \(scrTag) \(scrDur)", "\(cell.dateKey) · Work \(workDur) · \(scrTag) \(scrDur)")
                } else {
                    valueText = locale.t("\(cell.dateKey) · 工时 \(workDur)", "\(cell.dateKey) · Work \(workDur)")
                }
            } else if let screen = cell.screen, screen.totalMinutes > 0 {
                let scrDur = AttendanceTime.formatDuration(minutes: screen.totalMinutes)
                let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
                let last = AttendanceTime.formatClockDate(screen.lastOnDate, calendar: calendar)
                valueText = locale.t("\(cell.dateKey) · \(scrTag) \(scrDur)（\(first)–\(last)）", "\(cell.dateKey) · \(scrTag) \(scrDur) (\(first)–\(last))")
            } else {
                valueText = locale.t("\(cell.dateKey) · 无记录", "\(cell.dateKey) · No record")
            }

            return [
                "id": "cell-\(cell.dateKey)",
                "date": cell.dateKey,
                "label": dayLabel,
                "value": cell.hoursValue,
                "valueText": valueText,
                "level": cell.level,
            ]
        }

        return [
            "type": "heatmap",
            "id": "attendance-rhythm-heatmap",
            "title": locale.t("出勤节律", "Attendance Rhythm"),
            "subtitle": locale.t("近 \(columns) 周工时与亮屏热力矩阵", "Past \(columns) weeks work & screen intensity"),
            "summary": locale.t("活跃 \(activeCells.count) 天 · 均 \(avgText)", "\(activeCells.count) active days · Avg \(avgText)"),
            "columns": columns,
            "rows": 7,
            "cells": payloadCells,
        ]
    }

    // MARK: - Daily Compact List Row

    private static func dayRow(
        _ day: DayAttendanceSnapshot,
        isOfficeWifiScoped: Bool,
        maxDurationMinutes: Int,
        isRecentlyFilled: Bool,
        capabilities: AttendanceHostCapabilities,
        locale: AttendanceLocale,
        calendar: Calendar,
        includeEditAction: Bool,
        allowWash: Bool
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
            let scrTag = isOfficeWifiScoped ? locale.t("在司", "Office") : locale.t("亮屏", "Screen")
            baseSubtitle = locale.t("\(scrTag) \(first)–\(last) · \(dur)", "\(scrTag) \(first)–\(last) · \(dur)")
        } else if day.record == nil || (day.record?.isEmpty ?? true) {
            baseSubtitle = isOfficeWifiScoped
                ? locale.t("未打卡 · 暂无在司亮屏", "No punch · No office screen")
                : locale.t("未打卡 · 暂无亮屏记录", "No punch · No screen log")
        } else {
            baseSubtitle = isOfficeWifiScoped
                ? locale.t("无在司亮屏记录", "No office screen log")
                : locale.t("无亮屏记录", "No screen log")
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
        if capabilities.activityState && isRecentlyFilled {
            row["state"] = AttendanceActivityState.done.rawValue
        }
        // Subtle Host v2.8 `wash` background duration fill (strictly gated on `ui.chartStyles` so legacy hosts
        // never degrade `progress` into an extra 2pt track that inflates row height).
        if allowWash && capabilities.chartStyles && maxDurationMinutes > 0,
           let durationMins = day.effectiveWorkMinutes ?? day.screen?.totalMinutes,
           durationMins > 0 {
            let denom = max(Double(maxDurationMinutes), 480.0)
            row["progress"] = min(1.0, max(0.05, Double(durationMins) / denom))
            row["visual"] = ["form": "wash"]
        }
        if includeEditAction {
            row["action"] = editActionForDay(
                day,
                isOfficeWifiScoped: isOfficeWifiScoped,
                locale: locale,
                calendar: calendar
            )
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
