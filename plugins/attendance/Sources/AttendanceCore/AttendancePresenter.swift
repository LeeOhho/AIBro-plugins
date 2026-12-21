import Foundation

public enum AttendancePresenter {
    public static let pluginID = "com.aibro.plugin.attendance"
    public static let pluginVersion = "2.9.2"

    public static func pluginDisplayName(locale: AttendanceLocale) -> String {
        locale.t("工作助手", "Work Assistant")
    }

    private static let isoFormatterLock = NSLock()
    private nonisolated(unsafe) static let sharedISOFormatter = ISO8601DateFormatter()

    static func formatISO8601(_ date: Date) -> String {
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
        workdays: [Int] = ScheduleWeekdays.defaultWorkdays,
        wifiSchedule: WifiScheduleState = WifiScheduleState(),
        scheduleSnapshot: WifiScheduleSnapshot? = nil,
        countsKeys: Bool = true,
        locale: AttendanceLocale,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> [String: Any] {
        menuBarPayload(
            summary: MenuBarSummary(from: summary),
            wifiScope: wifiScope,
            workdays: workdays,
            wifiSchedule: wifiSchedule,
            scheduleSnapshot: scheduleSnapshot,
            countsKeys: countsKeys,
            locale: locale,
            now: now,
            calendar: calendar
        )
    }

    public static func menuBarPayload(
        summary: MenuBarSummary,
        wifiScope: AttendanceWifiScopeState = .unrestricted,
        workdays: [Int] = ScheduleWeekdays.defaultWorkdays,
        wifiSchedule: WifiScheduleState = WifiScheduleState(),
        scheduleSnapshot: WifiScheduleSnapshot? = nil,
        countsKeys: Bool = true,
        locale: AttendanceLocale,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> [String: Any] {
        let today = summary.today
        let screen = today.screen
        let pluginName = pluginDisplayName(locale: locale)
        let screenTag = summary.isOfficeWifiScoped ? locale.t("在司", "Office") : locale.t("亮屏", "Screen")

        var symbol = "briefcase"
        let compact: String
        let standard: String
        let detailed: String
        let tone: String
        var needsAttention = false
        let gaugeFraction: Double?
        var secondaryGaugeFraction: Double?

        if let screen, screen.totalMinutes > 0 {
            secondaryGaugeFraction = min(1.0, max(0.0, Double(screen.totalMinutes) / 480.0))
        }

        if today.isWorking, let elapsed = today.liveWorkMinutes {
            gaugeFraction = min(1.0, max(0.0, Double(elapsed) / 480.0))
        } else if let overnight = summary.activeOvernight {
            gaugeFraction = min(1.0, max(0.0, Double(overnight.liveWorkMinutes) / 480.0))
        } else {
            gaugeFraction = nil
        }

        let imminentTurnOff: (event: ScheduledWifiEvent, lead: TimeInterval)? = {
            guard !wifiSchedule.globalPaused,
                  wifiScope.hardware.hasWifiInterface,
                  wifiScope.hardware.isPowerOn,
                  let snap = scheduleSnapshot,
                  snap.wifiMatchStatus.isAllowedForScheduledOff,
                  let nextOff = snap.nextTurnOff else {
                return nil
            }
            let lead = nextOff.scheduledAt.timeIntervalSince(now)
            return (lead > 0 && lead <= 300) ? (nextOff, lead) : nil
        }()

        if let err = wifiScope.hardware.lastError {
            symbol = "wifi.exclamationmark"
            compact = locale.t("受限", "Err")
            switch err {
            case .noInterface:
                standard = locale.t("无 Wi-Fi", "No Wi-Fi")
            case .privilegedHelperNotInstalled, .privilegedHelperRequiresApproval, .privilegedHelperPermissionRevoked:
                standard = locale.t("Wi-Fi 受限", "Wi-Fi restricted")
            case .authorizationRequired, .commandFailed:
                standard = locale.t("Wi-Fi 受限", "Wi-Fi Error")
            }
            detailed = err.localizedTitle(locale: locale)
            tone = "critical"
            needsAttention = true
        } else if let imminent = imminentTurnOff {
            let cd = ScheduleTime.formatCompactCountdown(seconds: imminent.lead)
            let clock = AttendanceTime.formatClockDate(imminent.event.scheduledAt, calendar: calendar)
            symbol = "wifi.slash"
            compact = locale.t("\(cd) 断", "\(cd)")
            standard = locale.t("\(cd) 后断网", "Off in \(cd)")
            detailed = locale.t("\(clock) 自动断网（\(cd) 后）", "Auto-off \(clock) (in \(cd))")
            tone = "warning"
        } else if today.isWorking, let elapsed = today.liveWorkMinutes {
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
        } else if let overnight = summary.activeOvernight {
            let durCompact = AttendanceTime.formatDuration(minutes: overnight.liveWorkMinutes, compact: true)
            compact = durCompact
            standard = locale.t("跨夜 \(durCompact)", "Late \(durCompact)")
            detailed = locale.t("昨日跨夜 \(durCompact)", "Overnight \(durCompact)")
            tone = "healthy"
        } else if let minutes = today.completedWorkMinutes, let record = today.record {
            compact = AttendanceTime.formatDuration(minutes:minutes,compact:true)
            standard = locale.t("已结算 \(compact)", "Settled \(compact)")
            detailed = "\(standard) · \(punchRangeText(record,locale:locale))"
            tone = "neutral"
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
        }

        let tooltip = buildTooltip(
            summary: summary,
            wifiScope: wifiScope,
            workdays: workdays,
            wifiSchedule: wifiSchedule,
            scheduleSnapshot: scheduleSnapshot,
            countsKeys: countsKeys,
            locale: locale,
            now: now,
            calendar: calendar
        )

        var payload: [String: Any] = [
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
        // Sidebar describes this shift. Network errors and wellness thresholds cannot stand in for attendance.
        payload["sidebarAttention"] = false
        if today.isWorking || summary.activeOvernight != nil {
            payload["sidebarText"] = locale.t("计时中","Working")
        } else if let work = today.completedWorkMinutes {
            payload["sidebarText"] = AttendanceTime.formatDuration(minutes:work,compact:true)
        } else if today.record?.clockOutMinutes != nil {
            payload["sidebarText"] = today.record?.clockInMinutes == nil ? locale.t("缺上班","Missing in") : locale.t("时间冲突","Conflict")
        } else { payload["sidebarText"] = locale.t("未打卡","Not clocked in") }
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
        workdays: [Int],
        wifiSchedule: WifiScheduleState,
        scheduleSnapshot: WifiScheduleSnapshot?,
        countsKeys: Bool,
        locale: AttendanceLocale,
        now: Date,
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

        if let snap = scheduleSnapshot, (!wifiSchedule.rules.isEmpty || !wifiScope.hardware.isPowerOn || wifiScope.hardware.lastError != nil) {
            let hw = wifiScope.hardware
            if hw.hasWifiInterface {
                let stateStr = hw.isPowerOn ? locale.t("已开启", "On") : locale.t("已关闭", "Off")
                let ssidSuffix = hw.currentSSID.map { " · \($0)" } ?? ""
                lines.append(locale.t("本机 Wi-Fi：\(stateStr)\(ssidSuffix)", "Local Wi-Fi: \(stateStr)\(ssidSuffix)"))
            }
            if wifiSchedule.globalPaused {
                lines.append(locale.t("定时断网：已暂停", "Wi-Fi Schedule: Paused"))
            } else if snap.isTodaySkipped {
                lines.append(locale.t("定时断网：今日已跳过", "Wi-Fi Schedule: Skipped today"))
            } else if snap.isManualOverride {
                lines.append(locale.t("定时断网：手动接管中", "Wi-Fi Schedule: Manual override"))
            } else if let next = snap.nextEvent {
                let rel = ScheduleTime.relativeDayLabel(for: next.scheduledAt, now: now, locale: locale, calendar: calendar)
                let clock = AttendanceTime.formatClockDate(next.scheduledAt, calendar: calendar)
                let verb = next.action == .turnOff ? locale.t("自动关闭", "Auto-Off") : locale.t("自动开启", "Auto-On")
                lines.append(locale.t("定时断网：\(rel) \(clock) \(verb)（\(next.ruleName)）", "Wi-Fi Schedule: \(rel) \(clock) \(verb) (\(next.ruleName))"))
            }
            if let err = hw.lastError {
                lines.append(err.localizedTitle(locale: locale))
            }
        }

        if workdays != ScheduleWeekdays.defaultWorkdays || !wifiSchedule.rules.isEmpty {
            let workSummary = ScheduleWeekdays.summary(workdays, locale: locale)
            lines.append(locale.t("自定义工作日：\(workSummary)", "Workdays: \(workSummary)"))
        }

        if countsKeys, let keys = today.keystrokes {
            let formatted = AttendanceTime.formatCount(keys)
            lines.append(locale.t("今日敲击：\(formatted) 次", "Keystrokes: \(formatted)"))
        }

        return lines.joined(separator: "\n")
    }

    /// Use the displayed month even when a different surface is browsing another month.
    static func fillAction(month: YearMonth, count: Int, locale: AttendanceLocale) -> [String: Any]? {
        guard count > 0 else { return nil }
        return [
            "id": "auto-fill-missing",
            "title": locale.t("补卡 (\(count))", "Fill (\(count))"),
            "systemImage": "wand.and.stars",
            "style": "secondary",
            "payload": ["month": month.id],
        ]
    }

    // MARK: - 380pt Menu Bar Popover Document (Zero Forms, Direct 1-Click Actions)

    public static func popoverDocument(
        summary: MonthlyAttendanceSummary,
        wifiScope: AttendanceWifiScopeState = .unrestricted,
        workdays: [Int] = ScheduleWeekdays.defaultWorkdays,
        wifiSchedule: WifiScheduleState = WifiScheduleState(),
        scheduleSnapshot: WifiScheduleSnapshot? = nil,
        banner: StatusBanner? = nil,
        isBackfilling: Bool = false,
        backfillState: AttendanceActivityState? = nil,
        countsKeys: Bool = true,
        capabilities: AttendanceHostCapabilities = .v28,
        locale: AttendanceLocale,
        now: Date = .now,
        calendar: Calendar = .current
    ) -> [String: Any] {
        let today = summary.today
        let isWorking = today.isWorking
        let resolvedBackfillState: AttendanceActivityState? = backfillState ?? (isBackfilling ? .running : nil)
        let resolvedScheduleSnap = scheduleSnapshot ?? WifiScheduleEngine.buildSnapshot(
            state: wifiSchedule,
            workdays: workdays,
            companySSIDs: wifiScope.companySSIDs,
            hardware: wifiScope.hardware,
            now: now,
            locale: locale,
            calendar: calendar
        )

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
        } else if let rec = today.record, let minutes = rec.completedWorkMinutes {
            heroValue = AttendanceTime.formatDuration(minutes:minutes)
            heroSubtitle = punchRangeText(rec,locale:locale)
            heroTone = "neutral"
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
                heroSubtitle = locale.t("点击打卡 · 次日按首末自动结算", "Tap Punch · Auto-settles next day")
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
        if let fill = fillAction(month: summary.month, count: summary.fillableMissingDaysCount, locale: locale) {
            heroActions.append(fill)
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

        // Strict Row Weight Parity in 380pt Popover: all 4 Bento KPI cards are equal-height (76pt)
        // centered optical readouts (Hero already carries the live progress track above).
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
        let thirdCard: [String: Any] = countsKeys
            ? todayKeystrokesMetricCard(summary: summary, locale: locale, compact: true)
            : monthlyTotalMetricCard(summary: summary, locale: locale)
        let fourthCard: [String: Any]
        if !wifiSchedule.rules.isEmpty {
            fourthCard = popoverWifiNextMetricCard(
                wifiSchedule: wifiSchedule,
                hardware: wifiScope.hardware,
                snapshot: resolvedScheduleSnap,
                locale: locale,
                now: now,
                calendar: calendar
            )
        } else if countsKeys {
            fourthCard = averageKeystrokesMetricCard(summary: summary, capabilities: capabilities, locale: locale, compact: true)
        } else {
            fourthCard = workdaysMetricCard(
                workdays: workdays,
                wifiSchedule: wifiSchedule,
                snapshot: resolvedScheduleSnap,
                locale: locale
            )
        }

        var blocks: [[String: Any]] = [
            heroBlock,
            [
                "type": "metrics",
                "id": "attendance-popover-kpis",
                "style": "bento",
                "items": [avgCard, screenCard, thirdCard, fourthCard],
            ],
        ]

        // Surface a compact warning/auth strip ONLY when user intervention is actually needed.
        var abnormalStripCount = 0
        if let err = wifiScope.hardware.lastError {
            abnormalStripCount += 1
            blocks.append([
                "type": "list",
                "id": "attendance-popover-wifi-error",
                "layout": "compact",
                "rows": [
                    [
                        "id": "popover-wifi-error-row",
                        "symbol": "wifi.exclamationmark",
                        "title": err.localizedTitle(locale: locale),
                        "subtitle": err.localizedMessage(locale: locale),
                        "badge": locale.t("受限", "Error"),
                        "badgeTone": "critical",
                        "action": [
                            "id": "refresh-wifi",
                            "title": locale.t("重试", "Retry"),
                            "style": "quiet",
                        ],
                    ],
                ],
            ])
        } else if let unavailableStatus = popoverUnavailableWifiAuthStatus(wifiScope: wifiScope, scheduleSnapshot: resolvedScheduleSnap) {
            abnormalStripCount += 1
            let authAction: [String: Any]
            let authTitle: String
            let authSubtitle: String
            switch unavailableStatus {
            case .hostUpgradeRequired:
                authTitle = locale.t("需升级基座以识别 Wi-Fi", "Upgrade Host for Wi-Fi")
                authSubtitle = locale.t("请升级 AI Bro 基座以识别 Wi-Fi 名称", "Upgrade AI Bro Host to read Wi-Fi SSID")
                authAction = [
                    "id": "refresh-wifi",
                    "title": locale.t("刷新", "Refresh"),
                    "style": "quiet",
                ]
            case .permissionRevokedByHost:
                authTitle = locale.t("未允许读取 Wi-Fi 名称", "Wi-Fi name access disabled")
                authSubtitle = locale.t("无法自动识别公司网络", "Office networks cannot be detected automatically")
                authAction = [
                    "id": "refresh-wifi",
                    "title": locale.t("刷新", "Refresh"),
                    "style": "quiet",
                ]
            case .notDetermined, .denied, .restricted, .disabled, .authorized:
                authTitle = locale.t("需授权读取公司 Wi-Fi", "Office Wi-Fi Auth Needed")
                authSubtitle = locale.t("授予定位权限后同步生效于在司亮屏与定时断网", "Allow Location Services for office tracking & Wi-Fi rules")
                authAction = [
                    "id": "request-wifi-auth",
                    "title": unavailableStatus == .notDetermined
                        ? locale.t("授权读取", "Authorize")
                        : locale.t("打开设置", "Settings"),
                    "systemImage": unavailableStatus == .notDetermined ? "location" : "gear",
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
                        "title": authTitle,
                        "subtitle": authSubtitle,
                        "badge": locale.t("需授权", "Auth"),
                        "badgeTone": "warning",
                        "action": authAction,
                    ],
                ],
            ])
        }

        if let banner,
           banner.actionID == "undo-auto-fill"
            || banner.actionID == "undo-add-company-wifi"
            || banner.actionID == "cancel-snooze" {
            abnormalStripCount += 1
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

        let footerWifiActions = popoverBottomWifiActions(
            wifiSchedule: wifiSchedule,
            hardware: wifiScope.hardware,
            snapshot: resolvedScheduleSnap,
            locale: locale
        )
        let hasFooterActions = !footerWifiActions.isEmpty

        // Adaptive recent attendance rows keeping 380pt Popover strictly inside <=460pt comfort
        // (and <=516pt worst-case zero-scroll limit) while leaving room for the 28pt bottom Wi-Fi bar.
        let recentLimit: Int
        if abnormalStripCount >= 2 {
            recentLimit = 0
        } else if abnormalStripCount == 1 {
            recentLimit = 1
        } else if hasFooterActions {
            recentLimit = 2
        } else {
            recentLimit = 3
        }
        let recentDays = recentLimit > 0 ? Array(summary.listDays.filter { !$0.isToday }.prefix(recentLimit)) : []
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
                        allowWash: false,
                        compactPopover: true,
                        showKeystrokes: countsKeys
                    )
                },
            ])
        }

        // Host v2.8.1 Principle 4 Slot 4: symmetrical 2–3 button equal-width bottom bar for 1-click Wi-Fi controls.
        if hasFooterActions {
            blocks.append([
                "type": "actions",
                "id": "attendance-popover-wifi-actions",
                "items": footerWifiActions,
            ])
        }

        return [
            "title": pluginDisplayName(locale: locale),
            "blocks": blocks,
            "refreshedAt": formatISO8601(now),
        ]
    }

    // MARK: - Main Page Document (Host v2.8.1 3-Stage Rhythm: KPIs -> Analytics -> Network/Schedule -> Daily Log)

    public static func pageDocument(
        summary: MonthlyAttendanceSummary,
        wifiScope: AttendanceWifiScopeState = .unrestricted,
        workdays: [Int] = ScheduleWeekdays.defaultWorkdays,
        wifiSchedule: WifiScheduleState = WifiScheduleState(),
        scheduleSnapshot: WifiScheduleSnapshot? = nil,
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
        // Automatically render selected historical month's daily bars when browsing past months.
        let effectiveChartRange: AttendanceChartRange = (summary.isCurrentMonth && capabilities.chartRawScale) ? chartRange : .month
        let resolvedScheduleSnap = scheduleSnapshot ?? WifiScheduleEngine.buildSnapshot(
            state: wifiSchedule,
            workdays: workdays,
            companySSIDs: wifiScope.companySSIDs,
            hardware: wifiScope.hardware,
            now: now,
            locale: locale,
            calendar: calendar
        )

        let attendanceSubtitle: String
        if isWorking, let elapsed = today.liveWorkMinutes, let inMins = today.record?.clockInMinutes {
            let dur = AttendanceTime.formatDuration(minutes: elapsed)
            if let rec = today.record, rec.clockOutMinutes != nil {
                let range = punchRangeText(rec, locale: locale)
                attendanceSubtitle = locale.t("今日 \(range) · 在岗 \(dur)", "Today \(range) · \(dur) live")
            } else {
                let inText = AttendanceTime.formatClockMinutes(inMins, locale: locale)
                attendanceSubtitle = locale.t("今日 \(inText) 上班 · 已工作 \(dur)", "In at \(inText) · \(dur) elapsed")
            }
        } else if let overnight = summary.activeOvernight, let inMins = overnight.record.clockInMinutes {
            let inText = AttendanceTime.formatClockMinutes(inMins, locale: locale)
            let dur = AttendanceTime.formatDuration(minutes: overnight.liveWorkMinutes)
            attendanceSubtitle = locale.t("昨日 \(inText) 上班 · 跨夜在岗 \(dur)", "Yesterday in \(inText) · \(dur) overnight")
        } else if let rec = today.record, let minutes = rec.completedWorkMinutes {
            let hours = AttendanceTime.formatDuration(minutes: minutes)
            attendanceSubtitle = punchRangeText(rec,locale:locale) + locale.t(" · 已结算 \(hours)"," · Settled \(hours)")
        } else if let screen = today.screen, screen.totalSeconds > 0 {
            let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
            let last = AttendanceTime.formatClockDate(screen.lastOnDate, calendar: calendar)
            let screenLabel = summary.isOfficeWifiScoped ? locale.t("在司亮屏", "Office screen") : locale.t("亮屏", "Screen")
            attendanceSubtitle = locale.t("今日未打卡 · \(screenLabel) \(first) – \(last)", "Not clocked in · \(screenLabel) \(first) – \(last)")
        } else {
            attendanceSubtitle = locale.t("考勤追踪与定时断网一体工作台", "Unified attendance & Wi-Fi schedule workspace")
        }

        let subtitle: String = {
            if let wifiTag = concisePageWifiSubtitleTag(
                wifiSchedule: wifiSchedule,
                hardware: wifiScope.hardware,
                snapshot: resolvedScheduleSnap,
                locale: locale,
                calendar: calendar
            ) {
                return "\(attendanceSubtitle) · \(wifiTag)"
            }
            return attendanceSubtitle
        }()

        // Top-right headerActions: unified Punch (sole `primary` CTA on page) + shared Custom Workdays (`secondary`).
        let headerActions: [[String: Any]] = [
            [
                "id": "punch",
                "title": locale.t("打卡", "Punch"),
                "systemImage": "clock.badge.checkmark",
                "style": "primary",
            ],
            editWorkdaysAction(workdays: workdays, locale: locale),
        ]

        var blocks: [[String: Any]] = []

        if let hardwareErr = wifiScope.hardware.lastError {
            blocks.append([
                "type": "callout",
                "id": "wifi-schedule-hardware-error",
                "title": hardwareErr.localizedTitle(locale: locale),
                "message": hardwareErr.localizedMessage(locale: locale),
                "tone": (hardwareErr == .noInterface || hardwareErr.isPrivilegedHelperError) ? "warning" : "critical",
                "action": [
                    "id": "refresh-wifi",
                    "title": locale.t("重新检测", "Retry"),
                    "style": "quiet",
                ],
            ])
        }
        // A network warning must not hide the immediate Undo for a completed fill.
        if let banner, wifiScope.hardware.lastError == nil || banner.actionID == "undo-auto-fill" {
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

        let suggestedEntryDateKey = suggestedManualEntryDateKey(
            summary: summary,
            currentMonth: currentMonth,
            workdays: workdays,
            calendar: calendar
        )

        // Stage 1: Month navigation + Single Focal Anchor symmetric 3-column Bento KPIs (strict Row Weight Parity).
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

        let hasRules = !wifiSchedule.rules.isEmpty
        let sixthSlotCard: [String: Any] = hasRules
            ? wifiNextActionMetricCard(
                wifiSchedule: wifiSchedule,
                hardware: wifiScope.hardware,
                snapshot: resolvedScheduleSnap,
                locale: locale,
                now: now,
                calendar: calendar
            )
            : workdaysMetricCard(
                workdays: workdays,
                wifiSchedule: wifiSchedule,
                snapshot: resolvedScheduleSnap,
                locale: locale
            )

        var kpiItems: [[String: Any]]
        if summary.isCurrentMonth {
            // Row 1: 3 equal-height compact instrument cards (~84–88pt, zero tall sparkline mismatch).
            // Row 2: 3 equal-height pure optical readout cards (76pt each, zero `span: 2` stretch).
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
                averageKeystrokesMetricCard(summary: summary, capabilities: capabilities, locale: locale, compact: false),
                sixthSlotCard,
            ]
        } else {
            // Historical month: 3-column pure-readout symmetric rows (zero height disparity).
            kpiItems = [
                monthlyAverageMetricCard(summary: summary, capabilities: capabilities, locale: locale, compact: true),
                monthlyTotalMetricCard(summary: summary, locale: locale),
                monthlyScreenMetricCard(summary: summary, locale: locale),
            ]
            if summary.keystrokeDays > 0 {
                kpiItems.append(averageKeystrokesMetricCard(summary: summary, capabilities: capabilities, locale: locale, compact: false))
                kpiItems.append(monthlyTotalKeystrokesMetricCard(summary: summary, locale: locale))
                kpiItems.append(sixthSlotCard)
            }
        }
        blocks.append([
            "type": "metrics",
            "id": "attendance-kpis",
            "style": "bento",
            "items": kpiItems,
        ])

        // Stage 2: Visual Analytics — Multi-metric daily/90d bars, composition breakdown, 16-week rhythm heatmap.
        if let barsOutput = dailyBarsBlock(
            summary: summary,
            chartMetric: chartMetric,
            chartRange: effectiveChartRange,
            trendDays: trendDays,
            capabilities: capabilities,
            locale: locale,
            calendar: calendar
        ) {
            if let controls = chartControlsBlock(
                resolvedMetric: barsOutput.resolvedMetric,
                chartRange: effectiveChartRange,
                allowRangeSwitch: summary.isCurrentMonth && capabilities.chartRawScale,
                locale: locale
            ) {
                blocks.append(controls)
            }
            blocks.append(barsOutput.block)
        }

        if capabilities.composition, let compBlock = compositionBlock(summary: summary, workdays: workdays, locale: locale) {
            blocks.append(compBlock)
        }

        if capabilities.heatmap, let heatBlock = heatmapBlock(
            cells: heatmapDays,
            isOfficeWifiScoped: summary.isOfficeWifiScoped,
            locale: locale,
            calendar: calendar
        ) {
            blocks.append(heatBlock)
        }

        // Stage 3: Anchored Network & Wi-Fi Schedule Controls (placed ABOVE the 31-row daily log so controls stay easy to reach;
        // zero orphan floating toolbar, zero dead "—" Bento in empty state).
        blocks.append(
            companyWifiSectionBlock(
                wifiScope: wifiScope,
                workdays: workdays,
                wifiSchedule: wifiSchedule,
                scheduleSnapshot: resolvedScheduleSnap,
                locale: locale
            )
        )

        if hasRules {
            blocks.append(
                wifiWeeklyCoverageBarsBlock(
                    workdays: workdays,
                    snapshot: resolvedScheduleSnap,
                    capabilities: capabilities,
                    locale: locale
                )
            )
            blocks.append([
                "type": "list",
                "id": "wifi-schedule-rules-list",
                "title": locale.t("定时断网规则", "Wi-Fi Schedules"),
                "layout": "compact",
                "rows": wifiSchedule.rules.map { wifiPageRuleRow($0, workdays: workdays, locale: locale) },
            ])
            blocks.append([
                "type": "actions",
                "id": "wifi-schedule-toolbar",
                "items": wifiScheduleFooterActions(
                    workdays: workdays,
                    wifiSchedule: wifiSchedule,
                    snapshot: resolvedScheduleSnap,
                    locale: locale
                ),
            ])
        } else {
            blocks.append([
                "type": "empty",
                "id": "wifi-schedule-rules-empty",
                "systemImage": "wifi.slash",
                "title": locale.t("尚未配置定时断网规则", "No Wi-Fi Schedules Yet"),
                "message": locale.t(
                    "一键启用工作日 22:30 自动断网、次日 08:30 自动开启，共享上方工作日与公司 Wi-Fi 设置。",
                    "Enable the recommended workday plan (22:30 off, 08:30 next-day recovery) using your shared workdays and office Wi-Fi."
                ),
                "action": [
                    "id": "apply-preset",
                    "title": locale.t("一键启用工作日计划（22:30–08:30）", "Add Workday Plan (22:30–08:30)"),
                    "systemImage": "plus",
                    "style": "secondary",
                ],
            ])
        }

        let recentLogs = Array(wifiSchedule.logs.prefix(5))
        if !recentLogs.isEmpty {
            blocks.append([
                "type": "list",
                "id": "wifi-schedule-activity-log",
                "title": locale.t("最近断网执行记录", "Recent Wi-Fi Activity"),
                "layout": "compact",
                "rows": recentLogs.map { wifiLogRow($0, locale: locale, calendar: calendar) },
            ])
        }

        // Stage 4: Bottom Daily Attendance Ledger (20–31 rows sit cleanly at bottom per v2.8.1 Principle 5).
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
            "title": pluginDisplayName(locale: locale),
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
        workdays: [Int],
        calendar: Calendar
    ) -> String {
        if let missingWorkday = summary.listDays.first(where: { day in
            !day.isToday
                && ScheduleWeekdays.isWorkday(day.date, workdays: workdays, calendar: calendar)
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

        if selectedMonth != currentMonth {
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

        if let fill = fillAction(month: selectedMonth, count: fillableMissingDaysCount, locale: locale) {
            items.append(fill)
        }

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

        if !isBlankRecord && refScreen != nil {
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
        } else if let rec = today.record, let minutes = rec.completedWorkMinutes {
            card["value"] = AttendanceTime.formatDuration(minutes:minutes)
            card["detail"] = punchRangeText(rec,locale:locale)
            card["badge"] = locale.t("已结算","Settled")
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
                // Row Weight Parity (Host v2.8.1 Principle 2): use a compact 4pt track instead of a tall 118pt
                // sparkline so Row 1 aligns tightly (~84–88pt) with Today Work ring & Office Screen segments.
                if capabilities.chartStyles {
                    card["progress"] = min(1.0, max(0.0, avg / 600.0))
                    card["visual"] = ["form": "track"]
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
            if !compact && capabilities.chartStyles {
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
            if summary.chartDays.contains(where:{ $0.keystrokes != nil }) {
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
        compact: Bool
    ) -> [String: Any] {
        _ = capabilities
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

    // MARK: - Shared Company Wi-Fi & Scope Hub

    private static func companyWifiSectionBlock(
        wifiScope: AttendanceWifiScopeState,
        workdays: [Int],
        wifiSchedule: WifiScheduleState,
        scheduleSnapshot: WifiScheduleSnapshot,
        locale: AttendanceLocale
    ) -> [String: Any] {
        let hardware = wifiScope.hardware
        let scheduleSyncedText = wifiSchedule.respectCompanySSIDs
            ? locale.t("考勤 + 断网同步生效", "Attendance + Wi-Fi rules")
            : locale.t("仅考勤生效 · 断网全网生效", "Attendance only · Schedule all Wi-Fi")

        func wifiPowerOffRow() -> [String: Any] {
            let powerSubtitle: String
            if scheduleSnapshot.isManualOverride {
                powerSubtitle = locale.t("手动接管中 · 不重复强制断网", "Manual override · stays connected")
            } else if hardware.hasActiveEthernet {
                powerSubtitle = locale.t("仅控制 Wi-Fi · 有线网保持连接", "Wi-Fi only · Ethernet untouched")
            } else if wifiSchedule.globalPaused {
                powerSubtitle = locale.t("自动断网已暂停 · 仍可手动切换", "Auto-schedule paused · Manual toggle available")
            } else if !wifiSchedule.rules.isEmpty {
                powerSubtitle = locale.t("实时监测中 · 可随时一键手动关闭", "Live monitoring · 1-click manual disconnect")
            } else {
                powerSubtitle = locale.t("可随时一键手动开关本机 Wi-Fi", "Toggle local Wi-Fi anytime in 1 click")
            }

            var row: [String: Any] = [
                "id": "company-wifi-power-row",
                "symbol": "wifi",
                "title": locale.t("本机 Wi-Fi：已开启", "Local Wi-Fi: On"),
                "subtitle": powerSubtitle,
                "badgeTone": "neutral",
                "action": [
                    "id": "wifi-off",
                    "title": locale.t("立即关闭 Wi-Fi", "Turn Wi-Fi Off"),
                    "systemImage": "wifi.slash",
                    "style": "quiet",
                ],
            ]
            if scheduleSnapshot.isManualOverride {
                row["badge"] = locale.t("手动接管", "Override")
            }
            return row
        }

        func customScheduleRuleRow() -> [String: Any] {
            var addAction = addWifiRuleAction(workdays: workdays, locale: locale)
            addAction["title"] = locale.t("自定义规则", "Custom Rule")
            addAction["style"] = "quiet"
            return [
                "id": "wifi-schedule-custom-rule-row",
                "symbol": "clock.badge.plus",
                "title": locale.t("自定义定时断网规则", "Custom Wi-Fi Schedule"),
                "subtitle": locale.t("按需设置关闭/开启时间与指定星期", "Customize off/on times & weekdays"),
                "badgeTone": "neutral",
                "action": addAction,
            ]
        }

        // Steady-state compaction: when office Wi-Fi lock is enabled AND currently matched,
        // anchor office allowlist + manual Wi-Fi power control directly inside the closed list card.
        if wifiScope.isRestricted, case let .matched(ssid) = wifiScope.matchStatus {
            let listTitle = locale.t(
                "公司 Wi-Fi 名单（\(wifiScope.companySSIDs.count) 个）",
                "Office Wi-Fi List (\(wifiScope.companySSIDs.count))"
            )
            let shortSSID = truncateDisplayWidth(ssid, maxUnits: 16)
            let listSubtitle = wifiScope.companySSIDs.count > 1
                ? locale.t(
                    "\(formatCompanySSIDSummary(wifiScope.companySSIDs, locale: locale)) · 当前 \(shortSSID) · \(scheduleSyncedText)",
                    "\(formatCompanySSIDSummary(wifiScope.companySSIDs, locale: locale)) · On \(shortSSID) · \(scheduleSyncedText)"
                )
                : "\(formatCompanySSIDSummary(wifiScope.companySSIDs, locale: locale)) · \(scheduleSyncedText)"
            let matchedRow: [String: Any] = [
                "id": "company-wifi-list-row",
                "symbol": "building.2",
                "title": listTitle,
                "subtitle": listSubtitle,
                "badge": locale.t("在公司", "Office"),
                "badgeTone": "accent",
                "action": editCompanyWifisAction(wifiScope: wifiScope, wifiSchedule: wifiSchedule, locale: locale),
            ]
            var rows: [[String: Any]] = [matchedRow]
            if hardware.hasWifiInterface && hardware.isPowerOn {
                rows.append(wifiPowerOffRow())
            }
            if wifiSchedule.rules.isEmpty {
                rows.append(customScheduleRuleRow())
            }
            return [
                "type": "list",
                "id": "attendance-company-wifi",
                "title": locale.t("公司 Wi-Fi 与开关控制", "Office Wi-Fi & Controls"),
                "layout": "compact",
                "rows": rows,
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
            if scheduleSnapshot.isPendingWifiRecovery {
                currentSubtitle = locale.t("已按公司 Wi-Fi 计划断网 · 到达开启时间将自动恢复", "Offline per office schedule · Will auto-restore on time")
                currentBadge = locale.t("待恢复", "Pending On")
            } else {
                currentSubtitle = wifiScope.isRestricted
                    ? locale.t("已暂停记录在司亮屏；开启并连接公司 Wi-Fi 后自动恢复", "Office screen tracking paused while Wi-Fi is off")
                    : locale.t("开启并连接公司 Wi-Fi 后可一键设为公司网络", "Turn on and join office Wi-Fi to lock it in 1 click")
            }
            currentAction = [
                "id": "wifi-on",
                "title": locale.t("立即开启 Wi-Fi", "Turn Wi-Fi On"),
                "systemImage": "wifi",
                "style": "secondary",
            ]
        } else if let ssid = hardware.currentSSID {
            currentTitle = locale.t("当前 Wi-Fi：\(ssid)", "Current Wi-Fi: \(ssid)")
            switch wifiScope.matchStatus {
            case .unrestricted:
                currentSubtitle = locale.t(
                    "未限定 · 锁定后同步约束在司亮屏、补卡与定时断网",
                    "All networks · Lock to scope office screen, auto-fill & Wi-Fi rules"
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
                    "已命中 · \(scheduleSyncedText)",
                    "Matched · \(scheduleSyncedText)"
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
                currentSubtitle = wifiSchedule.respectCompanySSIDs
                    ? locale.t("非公司网络 · 不计入补卡且定时断网不触发", "Outside office · Excluded from auto-fill & Wi-Fi rules")
                    : locale.t("非公司网络 · 回家亮屏不计入补卡", "Outside office · Excluded from auto-fill")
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
            case .permissionRevokedByHost:
                currentSubtitle = locale.t(
                    "未允许读取 Wi-Fi 名称，无法自动识别公司网络。",
                    "Wi-Fi name access is disabled. Office networks cannot be detected automatically."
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
            "symbol": hardware.isPowerOn ? "wifi" : "wifi.slash",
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
                "锁定后回家亮屏不再拉长至 23:59，定时断网也可同步限定在公司生效",
                "Lock office Wi-Fi to isolate home screen time & optionally scope Wi-Fi schedules"
            )
            : "\(formatCompanySSIDSummary(wifiScope.companySSIDs, locale: locale)) · \(scheduleSyncedText)"

        let listRow: [String: Any] = [
            "id": "company-wifi-list-row",
            "symbol": "building.2",
            "title": listTitle,
            "subtitle": listSubtitle,
            "badgeTone": "neutral",
            "action": editCompanyWifisAction(wifiScope: wifiScope, wifiSchedule: wifiSchedule, locale: locale),
        ]

        var rows: [[String: Any]] = [currentRow, listRow]
        if hardware.hasWifiInterface && hardware.isPowerOn {
            rows.append(wifiPowerOffRow())
        }
        if wifiSchedule.rules.isEmpty {
            rows.append(customScheduleRuleRow())
        }

        return [
            "type": "list",
            "id": "attendance-company-wifi",
            "title": locale.t("公司 Wi-Fi 与开关控制", "Office Wi-Fi & Controls"),
            "layout": "compact",
            "rows": rows,
        ]
    }

    private static func editCompanyWifisAction(
        wifiScope: AttendanceWifiScopeState,
        wifiSchedule: WifiScheduleState,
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

        fields.append([
            "key": "respectCompanySSIDsForSchedule",
            "label": locale.t("定时断网仅在公司 Wi-Fi 生效", "Limit Wi-Fi Schedule to Office Wi-Fi"),
            "kind": "toggle",
            "defaultValue": wifiSchedule.respectCompanySSIDs,
        ])

        if !wifiScope.companySSIDs.isEmpty {
            fields.append([
                "key": "clearCompanyWifis",
                "label": locale.t("清空名单（恢复全网生效）", "Clear List (All Networks)"),
                "kind": "toggle",
                "defaultValue": false,
            ])
        }

        let subtitle: String = {
            if let current = wifiScope.hardware.currentSSID {
                return locale.t(
                    "当前连接：\(current)。锁定后在司亮屏与补卡仅计入名单内 Wi-Fi，定时断网也可同步受此名单约束。",
                    "Connected to \(current). Office screen & auto-fill track listed Wi-Fi only; Wi-Fi schedules can share the same allowlist."
                )
            }
            return locale.t(
                "每行填写一个公司 Wi-Fi 名称（支持含空格）；留空则恢复全网记录全部亮屏与断网。",
                "Enter one office Wi-Fi name per line (spaces supported). Leave blank to apply across all networks."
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

    static func formatCompanySSIDSummary(_ ssids: [String], locale: AttendanceLocale) -> String {
        guard !ssids.isEmpty else { return locale.t("未限定", "All") }
        let preview = ssids.prefix(3).joined(separator: " / ")
        if ssids.count > 3 {
            return locale.t("\(preview) 等 \(ssids.count) 个", "\(preview) +\(ssids.count - 3)")
        }
        return preview
    }

    // MARK: - Chart Controls, Daily / 90-Day Bars, Composition & Heatmap (Host v2.8)

    private static func chartControlsBlock(
        resolvedMetric: AttendanceChartMetric,
        chartRange: AttendanceChartRange,
        allowRangeSwitch: Bool,
        locale: AttendanceLocale
    ) -> [String: Any]? {
        // Keep all chart switcher buttons `secondary` (selected) or `quiet` (unselected) so top-right Punch remains the sole `primary` button.
        var items: [[String: Any]] = [
            [
                "id": "chart-metric-workHours",
                "title": locale.t("工时", "Hours"),
                "style": resolvedMetric == .workHours ? "secondary" : "quiet",
            ],
            [
                "id": "chart-metric-screenTime",
                "title": locale.t("亮屏", "Screen"),
                "style": resolvedMetric == .screenTime ? "secondary" : "quiet",
            ],
            [
                "id": "chart-metric-keystrokes",
                "title": locale.t("敲击", "Keys"),
                "style": resolvedMetric == .keystrokes ? "secondary" : "quiet",
            ],
        ]
        if allowRangeSwitch {
            items.append([
                "id": "toggle-chart-range",
                "title": chartRange == .last90Days
                    ? locale.t("切换本月", "This Month")
                    : locale.t("近 90 天", "90 Days"),
                "systemImage": "calendar.badge.clock",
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
    ) -> (resolvedMetric: AttendanceChartMetric, block: [String: Any])? {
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

            return (
                resolvedMetric,
                assembleBarsBlock(
                    title: title,
                    subtitle: subtitle,
                    items: items,
                    unit: "h",
                    benchmark: benchmarkHours,
                    benchmarkLabel: benchmarkLabel,
                    capabilities: capabilities
                )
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

            return (
                resolvedMetric,
                assembleBarsBlock(
                    title: title,
                    subtitle: subtitle,
                    items: items,
                    unit: "h",
                    benchmark: benchmarkHours,
                    benchmarkLabel: benchmarkLabel,
                    capabilities: capabilities
                )
            )

        case .keystrokes:
            let peakKeys = sourcePoints.compactMap(\.keystrokes).max() ?? 0
            let maxKeys = max(1000.0, Double(peakKeys))
            let nonZeroKeys = sourcePoints.compactMap(\.keystrokes).filter { $0 > 0 }
            let avgKeys = nonZeroKeys.isEmpty ? 0.0 : Double(nonZeroKeys.reduce(0, +)) / Double(nonZeroKeys.count)
            let avgFmt = AttendanceTime.formatCount(Int(avgKeys.rounded()))
            let benchmarkLabel = locale.t("日均 \(avgFmt)", "Avg \(avgFmt)")

            // Auto K-scale raw Y-axis ticks when peak >= 1,000 so ticks display compact "18.5k" instead of "18520次".
            let useKScale = peakKeys >= 1_000
            let scaleDivisor: Double = useKScale ? 1_000.0 : 1.0
            let scaleUnit: String = useKScale
                ? (locale.isEnglish ? "k" : "k次")
                : (locale.isEnglish ? "" : "次")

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
                    let scaledVal = useKScale
                        ? ((Double(keys) / scaleDivisor) * 100.0).rounded() / 100.0
                        : Double(keys)
                    bar["value"] = scaledVal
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

            let scaledBenchmark: Double?
            if avgKeys > 0 {
                scaledBenchmark = useKScale
                    ? ((avgKeys / scaleDivisor) * 100.0).rounded() / 100.0
                    : avgKeys.rounded()
            } else {
                scaledBenchmark = nil
            }

            return (
                resolvedMetric,
                assembleBarsBlock(
                    title: title,
                    subtitle: subtitle,
                    items: items,
                    unit: scaleUnit,
                    benchmark: scaledBenchmark,
                    benchmarkLabel: scaledBenchmark != nil ? benchmarkLabel : nil,
                    capabilities: capabilities
                )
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
        workdays: [Int],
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
                    "detail": locale.t("计入在司首末与补卡", "Eligible for office auto-fill"),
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
                    "detail": locale.t("不计入补卡", "Excluded from auto-fill"),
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
                "label": locale.t("可补卡", "Fillable"),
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

        let workdaysText = ScheduleWeekdays.summary(workdays, locale: locale)
        return [
            "type": "composition",
            "id": "attendance-month-composition",
            "title": locale.t("\(summary.month.shortTitle(locale: locale))工作日构成", "\(summary.month.shortTitle(locale: locale)) Workday Breakdown"),
            "subtitle": locale.t("\(workdaysText)出勤覆盖概览", "\(workdaysText) attendance coverage"),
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

    static func dayRow(
        _ day: DayAttendanceSnapshot,
        isOfficeWifiScoped: Bool,
        maxDurationMinutes: Int,
        isRecentlyFilled: Bool,
        capabilities: AttendanceHostCapabilities,
        locale: AttendanceLocale,
        calendar: Calendar,
        includeEditAction: Bool,
        allowWash: Bool,
        compactPopover: Bool = false,
        showKeystrokes: Bool = true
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
            badge = nil
            badgeTone = compactPopover ? "success" : "neutral"
        } else if let rec = day.record, !rec.isEmpty {
            symbol = "exclamationmark.circle"
            badge = rec.clockInMinutes == nil ? locale.t("缺上班", "No In") : locale.t("缺下班", "No Out")
            badgeTone = "warning"
        } else {
            symbol = "display"
            badge = nil
            badgeTone = "neutral"
        }

        let hasPunchRecord = (day.record != nil && !(day.record?.isEmpty ?? true))
        let baseSubtitle: String
        if let screen = day.screen, screen.totalSeconds > 0 {
            let dur = AttendanceTime.formatDuration(minutes: screen.totalMinutes)
            let scrTag = isOfficeWifiScoped ? locale.t("在司", "Office") : locale.t("亮屏", "Screen")
            if compactPopover {
                if hasPunchRecord {
                    // Punch range already shown in secondaryValue; omit screen range to prevent 380pt truncation.
                    baseSubtitle = "\(scrTag) \(dur)"
                } else {
                    let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
                    let last = AttendanceTime.formatClockDate(screen.lastOnDate, calendar: calendar)
                    baseSubtitle = "\(scrTag) \(first)–\(last)"
                }
            } else {
                let first = AttendanceTime.formatClockDate(screen.firstOnDate, calendar: calendar)
                let last = AttendanceTime.formatClockDate(screen.lastOnDate, calendar: calendar)
                baseSubtitle = locale.t("\(scrTag) \(first)–\(last) · \(dur)", "\(scrTag) \(first)–\(last) · \(dur)")
            }
        } else if !hasPunchRecord {
            if compactPopover {
                baseSubtitle = isOfficeWifiScoped
                    ? locale.t("无在司亮屏", "No office screen")
                    : locale.t("无亮屏记录", "No screen log")
            } else {
                baseSubtitle = isOfficeWifiScoped
                    ? locale.t("未打卡 · 暂无在司亮屏", "No punch · No office screen")
                    : locale.t("未打卡 · 暂无亮屏记录", "No punch · No screen log")
            }
        } else {
            baseSubtitle = isOfficeWifiScoped
                ? locale.t("无在司亮屏记录", "No office screen log")
                : locale.t("无亮屏记录", "No screen log")
        }
        let subtitle: String
        if showKeystrokes, let keys = day.keystrokes, keys > 0 {
            let keysFmt = AttendanceTime.formatCount(keys)
            subtitle = compactPopover
                ? locale.t("\(baseSubtitle) · \(keysFmt) 击", "\(baseSubtitle) · \(keysFmt)")
                : locale.t("\(baseSubtitle) · \(keysFmt) 击", "\(baseSubtitle) · \(keysFmt) keys")
        } else {
            subtitle = baseSubtitle
        }

        let secondaryValue: String
        if let rec = day.record, !rec.isEmpty {
            if compactPopover, rec.clockInMinutes == nil, let end = rec.clockOutMinutes {
                secondaryValue = locale.t("末卡 ","Out ") + AttendanceTime.formatClockMinutes(end,locale:locale)
            } else if compactPopover, rec.clockOutMinutes == nil, let first = rec.clockInMinutes {
                secondaryValue = locale.t("首卡 ","In ") + AttendanceTime.formatClockMinutes(first,locale:locale)
            } else {
                secondaryValue = punchRangeText(rec, locale: locale)
            }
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

    static func punchRangeText(_ record: DailyAttendanceRecord, locale: AttendanceLocale) -> String {
        let inStr = record.clockInMinutes.map { AttendanceTime.formatCompactClockMinutes($0) } ?? "—"
        let outStr = record.clockOutMinutes.map {
            $0 >= 24 * 60 ? AttendanceTime.formatClockMinutes($0, locale: locale) : AttendanceTime.formatCompactClockMinutes($0)
        } ?? "—"
        return "\(inStr)–\(outStr)"
    }

    // MARK: - Wi-Fi Schedule UI Helpers (Shared Workdays & Company Wi-Fi Scope)

    private static func popoverUnavailableWifiAuthStatus(
        wifiScope: AttendanceWifiScopeState,
        scheduleSnapshot: WifiScheduleSnapshot
    ) -> AttendanceWifiAuthStatus? {
        if wifiScope.isRestricted, case let .unavailable(status) = wifiScope.matchStatus {
            return status
        }
        if case let .unavailable(status) = scheduleSnapshot.wifiMatchStatus {
            return status
        }
        return nil
    }

    private static func popoverWifiNextMetricCard(
        wifiSchedule: WifiScheduleState,
        hardware: AttendanceWifiStatus,
        snapshot: WifiScheduleSnapshot,
        locale: AttendanceLocale,
        now: Date,
        calendar: Calendar
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "kpi-wifi-next",
            "label": locale.t("定时断网", "Wi-Fi Plan"),
            "tone": "neutral",
        ]
        if wifiSchedule.globalPaused {
            card["value"] = "—"
            card["badge"] = locale.t("已暂停", "Paused")
            card["badgeTone"] = "warning"
            card["detail"] = locale.t("仅保留手动控制", "Manual control only")
            return card
        }
        if snapshot.isTodaySkipped {
            card["value"] = "—"
            card["badge"] = locale.t("今日跳过", "Skipped")
            card["badgeTone"] = "neutral"
            card["detail"] = locale.t("明日 00:00 恢复", "Resumes 00:00")
            return card
        }
        guard let next = snapshot.nextEvent else {
            card["value"] = "—"
            card["detail"] = locale.t("暂无待执行计划", "None scheduled")
            return card
        }

        let clock = AttendanceTime.formatClockDate(next.scheduledAt, calendar: calendar)
        let rel = ScheduleTime.relativeDayLabel(for: next.scheduledAt, now: now, locale: locale, calendar: calendar)
        let lead = next.scheduledAt.timeIntervalSince(now)
        card["value"] = clock

        if !snapshot.wifiMatchStatus.isAllowedForScheduledOff && !snapshot.isPendingWifiRecovery {
            if case .unavailable = snapshot.wifiMatchStatus {
                card["badge"] = locale.t("需授权", "Auth")
                card["badgeTone"] = "warning"
                card["detail"] = locale.t("授权读 Wi-Fi 后生效", "Auth Wi-Fi to arm")
            } else {
                card["badge"] = locale.t("非公司", "Other")
                card["badgeTone"] = "neutral"
                card["detail"] = locale.t("不在公司名单，不触发", "Outside office Wi-Fi")
            }
            return card
        }

        if next.action == .turnOff {
            if lead > 0 && lead <= 300 && hardware.isPowerOn {
                card["badge"] = ScheduleTime.formatCompactCountdown(seconds: lead)
                card["badgeTone"] = "warning"
            } else if next.isSnoozed {
                card["badge"] = locale.t("已延后", "Snoozed")
                card["badgeTone"] = "accent"
            } else {
                card["badge"] = locale.t("关闭", "Off")
                card["badgeTone"] = "neutral"
            }
        } else {
            card["badge"] = locale.t("开启", "On")
            card["badgeTone"] = !hardware.isPowerOn ? "accent" : "neutral"
        }

        card["detail"] = "\(rel) · \(truncateDisplayWidth(next.ruleName, maxUnits: 14))"
        return card
    }

    private static func popoverBottomWifiActions(
        wifiSchedule: WifiScheduleState,
        hardware: AttendanceWifiStatus,
        snapshot: WifiScheduleSnapshot,
        locale: AttendanceLocale
    ) -> [[String: Any]] {
        guard hardware.hasWifiInterface else { return [] }
        let hasRules = !wifiSchedule.rules.isEmpty
        guard hasRules || !hardware.isPowerOn else { return [] }

        var items: [[String: Any]] = [
            hardware.isPowerOn
                ? [
                    "id": "wifi-off",
                    "title": locale.t("关闭 Wi-Fi", "Wi-Fi Off"),
                    "systemImage": "wifi.slash",
                    "style": "secondary",
                ]
                : [
                    "id": "wifi-on",
                    "title": locale.t("开启 Wi-Fi", "Wi-Fi On"),
                    "systemImage": "wifi",
                    "style": "secondary",
                ],
        ]

        if !hasRules {
            items.append([
                "id": "refresh-wifi",
                "title": locale.t("检测状态", "Check Status"),
                "systemImage": "arrow.clockwise",
                "style": "quiet",
            ])
            return items
        }

        if wifiSchedule.snooze != nil {
            items.append([
                "id": "cancel-snooze",
                "title": locale.t("取消延后", "Unsnooze"),
                "systemImage": "arrow.uturn.backward",
                "style": "secondary",
            ])
        } else if !wifiSchedule.globalPaused
                    && hardware.isPowerOn
                    && snapshot.nextTurnOff != nil
                    && snapshot.wifiMatchStatus.isAllowedForScheduledOff {
            items.append([
                "id": "snooze-30",
                "title": locale.t("延后 30 分", "+30m"),
                "systemImage": "clock.arrow.circlepath",
                "style": "quiet",
            ])
        }

        if wifiSchedule.globalPaused {
            items.append([
                "id": "toggle-pause",
                "title": locale.t("恢复定时", "Resume"),
                "systemImage": "play.circle",
                "style": "secondary",
            ])
        } else {
            items.append([
                "id": "toggle-skip-today",
                "title": snapshot.isTodaySkipped
                    ? locale.t("恢复今日", "Unskip")
                    : locale.t("跳过今日", "Skip Day"),
                "systemImage": "forward.end",
                "style": "quiet",
            ])
        }

        return items
    }

    private static func concisePageWifiSubtitleTag(
        wifiSchedule: WifiScheduleState,
        hardware: AttendanceWifiStatus,
        snapshot: WifiScheduleSnapshot,
        locale: AttendanceLocale,
        calendar: Calendar
    ) -> String? {
        guard hardware.hasWifiInterface else { return nil }
        if !hardware.isPowerOn {
            if let nextOn = snapshot.nextTurnOn,
               !wifiSchedule.globalPaused,
               snapshot.wifiMatchStatus.isAllowedForScheduledOff || snapshot.isPendingWifiRecovery {
                let clock = AttendanceTime.formatClockDate(nextOn.scheduledAt, calendar: calendar)
                return locale.t("Wi-Fi 已关（\(clock) 开）", "Wi-Fi Off (\(clock) on)")
            }
            return locale.t("Wi-Fi 已关", "Wi-Fi Off")
        }
        guard !wifiSchedule.rules.isEmpty else { return nil }
        if wifiSchedule.globalPaused {
            return locale.t("断网已暂停", "Wi-Fi paused")
        }
        if snapshot.isTodaySkipped {
            return locale.t("今日跳过断网", "Wi-Fi skipped")
        }
        if snapshot.isManualOverride {
            return locale.t("Wi-Fi 手动接管", "Wi-Fi override")
        }
        if let nextOff = snapshot.nextTurnOff, snapshot.wifiMatchStatus.isAllowedForScheduledOff {
            let clock = AttendanceTime.formatClockDate(nextOff.scheduledAt, calendar: calendar)
            return locale.t("Wi-Fi \(clock) 断", "Wi-Fi off \(clock)")
        }
        return nil
    }

    private static func editWorkdaysAction(workdays: [Int], locale: AttendanceLocale) -> [String: Any] {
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
                    "用于补卡、工作日统计和定时断网。",
                    "Select which days count as workdays. Syncs automatically across attendance auto-fill, breakdown, and Wi-Fi schedule rules."
                ),
                "submitTitle": locale.t("保存工作日", "Save Workdays"),
                "fields": fields,
            ],
        ]
    }

    private static func wifiNextActionMetricCard(
        wifiSchedule: WifiScheduleState,
        hardware: AttendanceWifiStatus,
        snapshot: WifiScheduleSnapshot,
        locale: AttendanceLocale,
        now: Date,
        calendar: Calendar
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "kpi-next-action",
            "label": locale.t("下次断网调度", "Next Wi-Fi Action"),
            "tone": "neutral",
        ]

        if wifiSchedule.globalPaused {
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

        let clock = AttendanceTime.formatClockDate(next.scheduledAt, calendar: calendar)
        let rel = ScheduleTime.relativeDayLabel(for: next.scheduledAt, now: now, locale: locale, calendar: calendar)
        let lead = next.scheduledAt.timeIntervalSince(now)
        let countdown = ScheduleTime.formatCountdown(seconds: lead, locale: locale)

        card["value"] = clock
        if !snapshot.wifiMatchStatus.isAllowedForScheduledOff && !snapshot.isPendingWifiRecovery {
            if case .unavailable = snapshot.wifiMatchStatus {
                card["badge"] = locale.t("需授权", "Auth")
                card["badgeTone"] = "warning"
                card["detail"] = locale.t("授权读取 Wi-Fi 后按公司名单生效", "Authorize Wi-Fi read to activate")
            } else {
                card["badge"] = locale.t("非公司", "Other")
                card["badgeTone"] = "neutral"
                card["detail"] = locale.t("\(rel) · 非公司 Wi-Fi，不触发", "\(rel) · Outside office Wi-Fi, inactive")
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
        workdays: [Int],
        wifiSchedule: WifiScheduleState,
        snapshot: WifiScheduleSnapshot,
        locale: AttendanceLocale
    ) -> [String: Any] {
        var card: [String: Any] = [
            "id": "kpi-workdays",
            "label": locale.t("共享工作日", "Shared Workdays"),
            "value": locale.t("\(workdays.count) 天", "\(workdays.count)d"),
            "unit": locale.t("天", "d"),
            "tone": "neutral",
        ]

        if wifiSchedule.globalPaused {
            card["badge"] = locale.t("断网暂停", "Paused")
            card["badgeTone"] = "warning"
        } else if snapshot.isTodaySkipped {
            card["badge"] = locale.t("今日跳过", "Skipped")
            card["badgeTone"] = "warning"
        }

        let daysSummary = ScheduleWeekdays.summary(workdays, locale: locale)
        let dayKind = snapshot.isTodayWorkday
            ? locale.t("今日工作日", "Workday today")
            : locale.t("今日非工作日", "Off-day today")
        if snapshot.totalRuleCount == 0 {
            card["detail"] = "\(daysSummary) · \(dayKind)"
        } else {
            card["detail"] = locale.t(
                "\(daysSummary) · \(snapshot.enabledRuleCount)/\(snapshot.totalRuleCount) 规则",
                "\(daysSummary) · \(snapshot.enabledRuleCount)/\(snapshot.totalRuleCount) rules"
            )
        }
        return card
    }

    private static func wifiScheduleFooterActions(
        workdays: [Int],
        wifiSchedule: WifiScheduleState,
        snapshot: WifiScheduleSnapshot,
        locale: AttendanceLocale
    ) -> [[String: Any]] {
        var items: [[String: Any]] = [
            addWifiRuleAction(workdays: workdays, locale: locale),
        ]
        if !wifiSchedule.globalPaused && snapshot.nextTurnOff != nil && snapshot.wifiMatchStatus.isAllowedForScheduledOff {
            items.append([
                "id": "snooze-30",
                "title": locale.t("延后 30 分钟", "Snooze 30m"),
                "systemImage": "clock.arrow.circlepath",
                "style": "secondary",
            ])
        }
        if wifiSchedule.snooze != nil {
            items.append([
                "id": "cancel-snooze",
                "title": locale.t("取消延后", "Cancel Snooze"),
                "systemImage": "arrow.uturn.backward",
                "style": "quiet",
            ])
        }
        if !wifiSchedule.globalPaused {
            items.append([
                "id": "toggle-skip-today",
                "title": snapshot.isTodaySkipped
                    ? locale.t("恢复今日计划", "Resume Today")
                    : locale.t("跳过今日", "Skip Today"),
                "systemImage": "forward.end",
                "style": "secondary",
            ])
        }
        items.append([
            "id": "toggle-pause",
            "title": wifiSchedule.globalPaused
                ? locale.t("恢复全部定时", "Resume All")
                : locale.t("暂停全部定时", "Pause All"),
            "systemImage": wifiSchedule.globalPaused ? "play.circle" : "pause.circle",
            "style": "quiet",
        ])
        return items
    }

    private static func addWifiRuleAction(workdays: [Int], locale: AttendanceLocale) -> [String: Any] {
        [
            "id": "add-rule",
            "title": locale.t("新增断网规则", "Add Wi-Fi Rule"),
            "systemImage": "plus",
            "style": "secondary",
            "form": wifiRuleFormSpec(existing: nil, workdays: workdays, locale: locale),
        ]
    }

    private static func editWifiRuleAction(_ rule: WifiScheduleRule, workdays: [Int], locale: AttendanceLocale) -> [String: Any] {
        [
            "id": "edit-rule-\(rule.id)",
            "title": locale.t("编辑", "Edit"),
            "style": "quiet",
            "payload": ["ruleId": rule.id],
            "form": wifiRuleFormSpec(existing: rule, workdays: workdays, locale: locale),
        ]
    }

    private static func wifiRuleFormSpec(
        existing: WifiScheduleRule?,
        workdays: [Int],
        locale: AttendanceLocale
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
                "defaultValue": existing.map { $0.name.isEmpty ? "" : $0.displayName(locale: locale) } ?? "",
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
                "visibleWhen": ["dayScope": ["custom"]],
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

    private static func wifiWeeklyCoverageBarsBlock(
        workdays: [Int],
        snapshot: WifiScheduleSnapshot,
        capabilities: AttendanceHostCapabilities,
        locale: AttendanceLocale
    ) -> [String: Any] {
        let workSummary = ScheduleWeekdays.summary(workdays, locale: locale)
        let barItems: [[String: Any]] = snapshot.weeklyCoverage.map { day in
            let hours = (Double(day.offlineMinutes) / 60.0 * 100.0).rounded() / 100.0
            var item: [String: Any] = [
                "id": "weekday-\(day.isoWeekday)",
                "label": ScheduleWeekdays.shortBarLabel(day.isoWeekday, locale: locale),
                "fraction": day.fraction,
                "valueText": ScheduleTime.formatDurationHours(minutes: day.offlineMinutes),
                "tone": day.isToday ? "accent" : "neutral",
            ]
            if capabilities.chartRawScale {
                item["value"] = hours
                item["highlight"] = day.isToday
                if !day.isToday && day.offlineMinutes > 0 {
                    item["series"] = "series2"
                }
            }
            return item
        }
        var block: [String: Any] = [
            "type": "bars",
            "id": "wifi-schedule-weekly-bars",
            "title": locale.t("本周断网覆盖", "Weekly Offline Coverage"),
            "subtitle": locale.t("共享工作日：\(workSummary)", "Shared workdays: \(workSummary)"),
            "items": barItems,
        ]
        if capabilities.chartRawScale {
            let scale: [String: Any] = [
                "mode": "raw",
                "unit": "h",
                "min": 0.0,
            ]
            block["scale"] = scale
            block["visual"] = [
                "barStyle": "skyline",
                "showGrid": true,
                "interactiveProbe": true,
                "scale": scale,
            ] as [String: Any]
        }
        return block
    }

    private static func wifiPageRuleRow(
        _ rule: WifiScheduleRule,
        workdays: [Int],
        locale: AttendanceLocale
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
            "action": editWifiRuleAction(rule, workdays: workdays, locale: locale),
        ]
        if !rule.enabled {
            row["badge"] = locale.t("已停用", "Off")
        }
        return row
    }

    private static func wifiLogRow(
        _ entry: WifiExecutionLogEntry,
        locale: AttendanceLocale,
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
                ? locale.t("非公司 Wi-Fi，已跳过断网", "Skipped Auto-Off (Outside Office)")
                : locale.t("非公司 Wi-Fi，已跳过开启", "Skipped Auto-On (Outside Office)")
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

enum WorkPage: String, Sendable { case attendance, month, keyboard, wifi }

extension AttendancePresenter {
    typealias Wire = [String: Any]

    private static func officeWifiRow(_ wifi: AttendanceWifiScopeState, store:AttendanceStore, review:Bool, locale l: AttendanceLocale) -> Wire {
        let t = l.t
        let names = wifi.companySSIDs
        let value = names.joined(separator:"\n")
        let field: Wire = ["kind":"multiline","key":"companySSIDs","required":true,
                           "label":t("Wi-Fi 名称（每行一个）","Wi-Fi names (one per line)"),"defaultValue":value]
        var form: Wire = ["title":t("公司 Wi-Fi","Office Wi-Fi"),
            "subtitle":t("仅在这些网络下统计在司亮屏和补卡。","Only screen time on these networks counts toward office time and missed punches."),
            "fields":[field],"submitTitle":t("保存","Save")]
        if review {
            if wifi.hardware.locationAuthStatus != .authorized {
                form["reviewTitle"] = t("允许识别这些 Wi-Fi 网络？","Allow Wi-Fi identification for these networks?")
            }
            let schedule = store.wifiSchedule
            let linked = schedule.respectCompanySSIDs && !schedule.globalPaused ? schedule.rules.filter {
                $0.enabled && !$0.isOnOnly && $0.networkName == nil
            }.count : 0
            if linked > 0 {
                form["subtitle"] = t("仅在这些网络下统计在司亮屏和补卡。更换或解除锁定会暂停 \(linked) 条关联的断网计划。",
                    "Only these networks count toward office hours. Changing or clearing this list pauses \(linked) linked schedules.")
            }
        }
        if !names.isEmpty {
            form["removal"] = ["id":"unlock-office-wifi","title":t("解除锁定","Unlock")]
        }
        let edit: Wire = ["id":"lock-office-wifi","style":"secondary","form":form,
                          "title":names.isEmpty ? t("锁定","Lock") : t("修改","Edit")]
        return ["id":"office","title":t("公司 Wi-Fi","Office Wi-Fi"),"systemImage":"wifi",
                "subtitle":names.isEmpty ? t("未锁定","Unlocked") : formatCompanySSIDSummary(names,locale:l),"actions":[edit]]
    }

    private static func wifiPlanAction(_ rule: WifiScheduleRule?, store: AttendanceStore,
                                       wifi: AttendanceWifiScopeState, review: Bool, locale l: AttendanceLocale) -> Wire {
        let t = l.t
        let title = rule == nil ? t("添加计划","Add schedule") : t("修改计划","Edit schedule")
        let needsNetwork = rule?.isOnOnly != true
        var fields = [Wire]()
        if needsNetwork {
            var seen = Set<String>()
            let networks = ([rule?.networkName, wifi.hardware.currentSSID].compactMap { $0 } + wifi.hardware.savedSSIDs +
                            store.effectiveScheduleAllowedSSIDs).compactMap(AttendanceWifiSSIDMatcher.normalize).filter { seen.insert($0).inserted }
            if networks.isEmpty {
                fields.append(["key":"networkName","kind":"text","label":t("工作网络","Work network"),"required":true])
            } else {
                fields.append(["key":"networkName","kind":"choice","label":t("工作网络","Work network"),"required":true,
                    "choices":networks.prefix(60).map { ["value":$0,"label":$0] }, "defaultValue":networks[0]])
            }
        }
        var scopes = [["label": t("工作日","Workdays"), "value":"workdays"],["label":t("每天","Every day"),"value":"everyDay"]]
        if let old = rule?.dayScope, old == .nonWorkdays || old == .custom {
            scopes.append(["label":old.title(workdays:store.workdays,locale:l),"value":old.rawValue])
        }
        fields.append(["key":"dayScope","kind":"choice","label":t("重复","Repeat"),"choices":scopes,
                       "defaultValue":rule?.dayScope.rawValue ?? "workdays"])
        if needsNetwork {
            fields.append(["key":"offTime","kind":"text","label":t("断开时间","Turn off at"),"required":true,
                           "defaultValue":rule?.offTimeMinutes.map(ScheduleTime.formatClockMinutes) ?? "22:30"])
        }
        if let on = rule?.onTimeMinutes {
            fields.append(["key":"onTime","kind":"text","label":t("开启时间","Turn on at"),"required":true,
                           "defaultValue":ScheduleTime.formatClockMinutes(on)])
        }
        var form: Wire = ["title":title,"fields":fields,"submitTitle":rule == nil ? t("保存并启用","Save and enable") : t("保存","Save")]
        if review && !store.hasScheduled {
            form["reviewTitle"] = t("允许按计划控制 Wi-Fi？","Allow scheduled Wi-Fi control?")
        }
        if needsNetwork { form["subtitle"] = t("只在所选网络下关闭这台 Mac 的 Wi-Fi。","Turns off Wi-Fi on this Mac only on the selected network.") }
        var button: Wire = ["title":rule == nil ? title : t("修改","Edit"),"style":rule == nil ? "primary" : "secondary",
                            "id":"save-plan"]
        if let rule {
            button["payload"] = ["ruleId":rule.id,"revision":rule.updatedAt.timeIntervalSince1970] as Wire
            form["removal"] = ["id":"remove-plan","title":t("删除计划","Delete schedule")]
        } else { button["systemImage"] = "plus" }
        button["form"] = form
        return button
    }

    static func dayEditor(_ day: DayAttendanceSnapshot, _ locale: AttendanceLocale) -> Wire {
        let inValue = day.record?.clockInMinutes.map(AttendanceTime.formatFormMinutes) ?? ""
        let outValue = day.record?.clockOutMinutes.map { AttendanceTime.formatFormMinutes($0 % 1440) } ?? ""
        let t = locale.t
        var form: Wire = ["title": day.dateKey, "submitTitle": t("保存","Save"), "fields": [
            ["kind": "text", "key":"clockIn", "label":t("上班时间","Clock in"), "placeholder":"09:00", "defaultValue":inValue],
            ["kind": "text", "key":"clockOut", "overnightStartKey":"clockIn", "label":t("下班时间","Clock out"), "placeholder":"18:00", "defaultValue":outValue]
        ]]
        if day.record?.isEmpty == false {
            form["removal"] = ["id":"clear-day", "title":t("清除记录","Clear record")]
        }
        var payload: Wire = ["date":day.dateKey]
        if let stamp = day.record?.updatedAt { payload["revision"] = stamp }
        let title = day.record?.isEmpty == false ? t("修改","Edit") : t("填写","Add")
        return ["id":"edit-day-" + day.dateKey, "title":title,
                "style":"quiet", "form":form, "payload":payload]
    }

    static func dailyActivity(_ summary: MonthlyAttendanceSummary, store: AttendanceStore,
                                      wifi: AttendanceWifiScopeState, locale l: AttendanceLocale) -> (items: [Wire], actions: [Wire]) {
        let t = l.t
        let today = summary.today
        let calendar = store.calendar
        var screen: Wire = ["id":"screen", "title":wifi.isRestricted ? t("在司亮屏","Office screen") : t("今日亮屏","Screen time"),
                            "value":"—"]
        if let sample = today.screen, sample.totalSeconds > 0 {
            let first = AttendanceTime.formatClockDate(sample.firstOnDate, calendar:calendar)
            let last = AttendanceTime.formatClockDate(sample.lastOnDate, calendar:calendar)
            screen["value"] = AttendanceTime.formatDuration(minutes:sample.totalMinutes)
            screen["subtitle"] = t("首 \(first) · 末 \(last)", "\(first) – \(last)")
        } else if wifi.isRestricted, case .notMatched = wifi.matchStatus {
            screen["subtitle"] = t("未连公司 Wi-Fi", "Outside office")
        }
        var keys: Wire = ["id":"keys","title":t("今日敲击","Keystrokes today"),"value":"—"]
        var actions = [Wire]()
        if store.countsKeys {
            if let count = today.keystrokes {
                keys["value"] = AttendanceTime.formatCount(count)
                if !l.isEnglish { keys["unit"] = "次" }
            }
            if summary.chartDays.contains(where:{ $0.keystrokes != nil }) {
                let total = AttendanceTime.formatCount(summary.totalKeystrokes)
                keys["subtitle"] = t("本月 \(total) 次", "\(total) this month")
            }
        } else {
            keys["value"] = t("未开启","Off")
            actions = [["id":"work-count-keys", "title":t("开启敲击计数","Start counting keystrokes"),
                                 "style":"secondary", "payload":["enabled":true]]]
        }
        return ([keys, screen], actions)
    }

    static func wifiOverview(store: AttendanceStore, wifi: AttendanceWifiScopeState,
                                     locale l: AttendanceLocale, now: Date) -> Wire? {
        let t = l.t
        let schedule = store.wifiSchedule
        guard !schedule.rules.isEmpty || wifi.isRestricted else { return nil }
        var row: Wire = ["id":"wifi","systemImage":"wifi",
            "action":["id":"work-tab-wifi","title":"Wi-Fi","style":"quiet","openInWindow":true]]
        if schedule.rules.isEmpty {
            row["title"] = t("公司 Wi-Fi", "Office Wi-Fi")
            row["subtitle"] = formatCompanySSIDSummary(wifi.companySSIDs,locale:l)
            if case .matched = wifi.matchStatus { row["value"] = t("已连接","Connected") }
            if case .notMatched = wifi.matchStatus { row["value"] = t("未连接","Disconnected") }
            return row
        }
        let snapshot = store.scheduleSnapshot(hardware:wifi.hardware,now:now,locale:l)
        row["title"] = t("Wi-Fi 定时","Wi-Fi schedule")
        if schedule.globalPaused || snapshot.enabledRuleCount == 0 {
            row["value"] = schedule.globalPaused ? t("已暂停","Paused") : t("已关闭","Off")
        } else if snapshot.isTodaySkipped {
            row["value"] = t("今日跳过","Skipped today")
        } else if let next = snapshot.nextEvent {
            let day = ScheduleTime.relativeDayLabel(for:next.scheduledAt,now:now,locale:l,calendar:store.calendar)
            let off = next.action == .turnOff
            row["title"] = off ? t("定时断开 Wi-Fi","Turn off Wi-Fi") : t("定时开启 Wi-Fi","Turn on Wi-Fi")
            let network = schedule.rules.first { $0.id == next.ruleID }?.networkName
            let scope = network ?? (snapshot.effectiveAllowedSSIDs.isEmpty ? nil : formatCompanySSIDSummary(snapshot.effectiveAllowedSSIDs,locale:l))
            row["subtitle"] = off ? [day,scope].compactMap { $0 }.joined(separator:" · ") : day
            row["value"] = AttendanceTime.formatClockDate(next.scheduledAt, calendar:store.calendar)
        } else {
            row["value"] = t("今日无计划","None today")
        }
        return row
    }

    static func hourlyActivity(on date: String, store: AttendanceStore, locale l: AttendanceLocale) -> Wire? {
        guard store.countsKeys else { return nil }
        let hours = store.hours(on: date)
        guard let peak = hours.compactMap({ $0 }).max(), peak > 0 else { return nil }
        // Daily counts can include unknown hours across an observation gap.
        // Preserve the time axis without inventing zero readings for unknown slots.
        let peakHour = store.hasCompleteHours(on:date) ? hours.firstIndex(of:peak) : nil
        let items = hours.enumerated().map { index, count -> Wire in
            let slot = String(format: "%02d", index)
            var bar: Wire = ["id":slot, "label":slot, "tone":"neutral", "fraction":0.0, "valueText":"—"]
            if let count {
                bar["value"] = count
                bar["valueText"] = AttendanceTime.formatCount(count) + l.t(" 次", "")
                bar["fraction"] = Double(count) / Double(peak)
                if index == peakHour { bar["tone"] = "accent" }
            }
            return bar
        }
        let visual: Wire = ["barStyle":"skyline", "showGrid":false, "showBenchmark":false, "interactiveProbe":true]
        return ["type":"bars", "id":"hourly-keys", "title":l.t("分时敲击", "Keystrokes by hour"),
                "visual":visual, "items":items]
    }

    static func recentWork(_ summary: MonthlyAttendanceSummary, store: AttendanceStore,
                                   locale l: AttendanceLocale, now: Date) -> Wire? {
        let overnight = summary.activeOvernight?.dateKey
        func isRecent(_ day: DayAttendanceSnapshot) -> Bool {
            day.date < now && !day.isToday && day.dateKey != overnight &&
                (day.record?.isEmpty == false || day.screen != nil || (store.countsKeys && (day.keystrokes ?? 0) > 0))
        }
        var recent = Array(summary.listDays.lazy.filter(isRecent).prefix(2))
        let calendar = store.calendar
        // At the month boundary use the preceding days without loading another monthly report.
        if recent.count < 2 {
            let earliest = store.firstCalendarKey ?? summary.today.dateKey
            for n in 1...AttendanceStore.retentionDays {
                guard recent.count < 2 else { break }
                if let candidate = calendar.date(byAdding:.day,value:-n,to:now),
                   AttendanceTime.dateKey(for:candidate,calendar:calendar) < earliest { break }
                guard let date = calendar.date(byAdding:.day,value:-n,to:now),
                      YearMonth(date:date,calendar:calendar) != summary.month,
                      let day = store.daySnapshot(for:AttendanceTime.dateKey(for:date,calendar:calendar),now:now),
                      isRecent(day) else { continue }
                recent.append(day)
            }
        }
        guard !recent.isEmpty else { return nil }
        let rows = recent.map { dayRow($0,isOfficeWifiScoped:store.isOfficeDay($0.dateKey),maxDurationMinutes:0,
            isRecentlyFilled:false,capabilities:.v28,locale:l,calendar:calendar,includeEditAction:false,
            allowWash:false,compactPopover:true,showKeystrokes:store.countsKeys) }
        return ["type":"list","id":"attendance-popover-recent","title":l.t("近期记录","Recent"),
                "layout":"compact","rows":rows]
    }

    /// All measurements are projections of the same store as the monthly detail,
    /// including the first/last-punch rule and the office Wi-Fi boundary.
    static func workDocument(_ summary: MonthlyAttendanceSummary, store: AttendanceStore, wifi: AttendanceWifiScopeState,
                             page: WorkPage, banner: StatusBanner?, compact: Bool, locale l: AttendanceLocale,
                             now: Date, monthlyGrid: Bool = false) -> [String: Any] {
        if monthlyGrid && (compact || page != .wifi) {
            return calendarDocument(summary,store:store,wifi:wifi,banner:banner,compact:compact,locale:l,now:now)
        }
        let t = l.t
        let calendar = store.calendar, today = summary.today
        let schedule = store.wifiSchedule, rules = schedule.rules
        let effectivePage: WorkPage = compact ? .attendance : page
        let tabs: [(WorkPage,String)] = monthlyGrid ? [(.attendance,t("考勤","Attendance")), (.wifi,"Wi-Fi")] : [(.attendance,t("考勤","Attendance")), (.month,t("月报","Monthly")),
                                         (.keyboard,t("键盘","Keyboard")), (.wifi,"Wi-Fi")]
        let tabItems: [Wire] = tabs.map { ["id":"work-tab-"+$0.0.rawValue,"title":$0.1,"style":$0.0 == effectivePage ? "primary" : "quiet"] }
        let fill = fillAction(month: summary.month, count: summary.fillableMissingDaysCount, locale: l)
        var blocks = [Wire]()
        func add(_ layout: String, _ id: String, _ rows: [Wire], title: String? = nil, detail: String? = nil,
                 symbol: String? = nil, actions: [Wire] = [], columns: [String]? = nil) {
            var panel: Wire = ["layout":layout,"items":rows]
            panel["columnTitles"] = columns
            panel["title"] = title
            panel["subtitle"] = detail
            panel["systemImage"] = symbol
            if !actions.isEmpty { panel["actions"] = actions }
            if !compact && blocks.isEmpty {
                panel["choices"] = tabItems
            }
            blocks.append(["type":"instrument","id":id,"panel":panel])
        }
        if effectivePage == .attendance {
            let days = store.workCalendar(now:now,compact:compact)
            let recent = days.filter { $0.0.date <= now }.suffix(30).compactMap { $0.0.completedWorkMinutes }
            let avg = recent.isEmpty ? "—" : String(format:"%.1f",Double(recent.reduce(0,+))/60/Double(recent.count))
            let overnight = summary.activeOvernight
            let active = today.isWorking || overnight != nil
            let record = overnight?.record ?? today.record
            let duration = overnight?.liveWorkMinutes ?? today.effectiveWorkMinutes
            let first = record?.clockInMinutes.map { AttendanceTime.formatClockMinutes($0,locale:l) }
            let end = record?.clockOutMinutes.map { AttendanceTime.formatClockMinutes($0,locale:l) }
            let stamp: String
            if let end { stamp = (first.map { $0 + " – " } ?? t("末卡 ","Out ")) + end }
            else if let first { stamp = (overnight == nil ? t("首卡 ","First ") : t("昨日 ","Yesterday ")) + first }
            else { stamp = t("未打卡","Not clocked in") }
            var live: Wire = ["id":"today","title":overnight == nil ? t("今日工时","Today") : t("本次工时","This shift"),
                              "value":duration.map { AttendanceTime.formatDuration(minutes:$0) } ?? "—", "subtitle":stamp]
            if active { live["status"] = t("计时中","Live"); live["tone"] = "success" }
            let stats: [Wire] = [live,
                ["id":"avg","title":t("近 30 天 · 日均","30-day average"),"value":avg,"unit":recent.isEmpty ? "" : "h",
                 "subtitle":t("已结算 \(recent.count) 天",recent.count == 1 ? "1 settled day" : "\(recent.count) settled days")]
            ]
            var actions = [Wire]()
            if compact, let fill { actions.append(fill) }
            if end == nil {
                let label = active ? t("下班打卡","Clock out") : t("上班打卡","Clock in")
                actions.append(["id":"punch","title":label,"style":"primary","systemImage":"clock",
                                "payload":["date":overnight?.dateKey ?? today.dateKey, "clockOut":active]])
            }
            let activity = dailyActivity(summary, store: store, wifi: wifi, locale: l)
            add("readings","time",compact ? stats : stats + activity.items,actions:actions)
            if compact {
                let count = summary.completedDays
                let month: Wire = ["id":"month","title":t("本月已结算","Settled this month"),"systemImage":"calendar",
                    "subtitle":t("\(count) 天",count == 1 ? "1 day" : "\(count) days"),
                    "value":AttendanceTime.formatDuration(minutes:summary.totalWorkMinutes),
                    "action":["id":"show-current-month","title":t("月报","Monthly"),"style":"quiet","openInWindow":true]]
                add("readings", "today-activity", activity.items, actions: activity.actions)
                if let hourly = hourlyActivity(on:today.dateKey,store:store,locale:l) { blocks.append(hourly) }
                var links = [Wire]()
                if let wifiRow = wifiOverview(store:store,wifi:wifi,locale:l,now:now) { links.append(wifiRow) }
                links.append(month)
                add("rows","quick-work",links)
                if let recent = recentWork(summary,store:store,locale:l,now:now) { blocks.append(recent) }
            } else {
                let cells = days.map { day, missing -> Wire in
                    let d = calendar.dateComponents([.year,.month,.day], from:day.date)
                    let short = String(format:"%02d/%02d",d.month ?? 0,d.day ?? 0)
                    let weekday = calendar.component(.weekday, from:day.date) - 1
                    let title = l == .en ? day.dateKey + " " + ["Sun","Mon","Tue","Wed","Thu","Fri","Sat"][weekday]
                        : "\(d.year ?? 0)年\(d.month ?? 0)月\(d.day ?? 0)日 " + ["周日","周一","周二","周三","周四","周五","周六"][weekday]
                    let activeNight = overnight?.dateKey == day.dateKey
                    let selected = overnight == nil ? day.isToday : activeNight
                    var row: Wire = ["id":day.dateKey,"title":title,"badge":short,"selected":selected]
                    guard day.date <= now else { row["subtitle"] = t("尚未到这一天","Upcoming day"); return row }
                    if activeNight {
                        row["subtitle"] = stamp + t(" · 跨夜计时中"," · Overnight shift")
                    } else if let record = day.record, !record.isEmpty {
                        row["subtitle"] = punchRangeText(record, locale:l)
                        if day.isWorking && record.clockOutMinutes == nil, let start = record.clockInMinutes {
                            row["subtitle"] = AttendanceTime.formatClockMinutes(start,locale:l)+t(" – 计时中"," – In progress")
                        }
                    } else { row["subtitle"] = t("无记录","No record") }
                    if missing {
                        row["status"] = t("可补卡","Can fill")
                        row["subtitle"] = (row["subtitle"] as? String ?? "") + t(" · 可补卡"," · Can fill")
                    }
                    if !missing, let minutes = activeNight ? overnight?.liveWorkMinutes : day.effectiveWorkMinutes, minutes >= 0 {
                        row["value"] = AttendanceTime.formatDuration(minutes: minutes)
                        // Five intensity levels use the same measured work time as the day detail.
                        row["progress"] = Double(min(5, max(0, minutes - 280) / 68 + 1)) / 5
                    }
                    row["action"] = dayEditor(day,l)
                    return row
                }
                if cells.count == 112 {
                    let first = cells[0]["badge"] as? String ?? "", last = cells.last(where:{ $0["action"] != nil })?["badge"] as? String ?? ""
                    add("calendar","attendance-grid",cells,title:t("16 周出勤节律","16 weeks of attendance"),
                        detail:first+" – "+last,actions:fill.map { [$0] } ?? [])
                }
            }
        } else if effectivePage == .month {
            var actions: [Wire] = [["id":"prev-month", "title":t("上个月","Previous month"),"style":"quiet","systemImage":"chevron.left"]]
            if !summary.isCurrentMonth {
                actions.append(["id":"next-month", "title":t("下个月","Next month"),"style":"quiet","systemImage":"chevron.right"])
            }
            if let fill { actions.append(fill) }
            add("note","month-heading",[],title:l == .en ? summary.month.displayTitle(locale:l) : summary.month.displayTitle(locale:l).replacingOccurrences(of:" ",with:""),actions:actions)
            let average = summary.averageWorkMinutes.map { String(format:"%.1f h",$0/60) } ?? "—"
            add("readings","settled",[
                ["id":"days","title":t("已结算","Settled"),"value":t("\(summary.completedDays) 天","\(summary.completedDays) days")],
                ["id":"hours","title":t("总工时","Total"),"value":AttendanceTime.formatDuration(minutes:summary.totalWorkMinutes)],
                ["id":"average","title":t("日均工时","Daily average"),"value":average]
            ])
            let dates: [Wire] = summary.chartDays.reversed().compactMap { day in
                guard day.date <= now, store.isWorkday(day.date) || day.record?.isEmpty == false else { return nil }
                let weekday = calendar.component(.weekday,from:day.date)-1
                let n = calendar.component(.day, from:day.date)
                let name = t("\(n) 日  周"+["日","一","二","三","四","五","六"][weekday],"\(n)  "+["Sun","Mon","Tue","Wed","Thu","Fri","Sat"][weekday])
                let start = day.record?.clockInMinutes.map { AttendanceTime.formatClockMinutes($0,locale:l) } ?? "—"
                let night = summary.activeOvernight?.dateKey == day.dateKey
                let stop = day.record?.clockOutMinutes.map { AttendanceTime.formatClockMinutes($0,locale:l) }
                    ?? (day.isWorking || night ? t("计时中","Live") : "—")
                let minutes = night ? summary.activeOvernight?.liveWorkMinutes : day.effectiveWorkMinutes
                let eligible = store.canFill(day,now:now)
                let duration = minutes.map { AttendanceTime.formatDuration(minutes:$0) } ?? "—"
                return ["id":day.dateKey,"title":name,"subtitle":start,"status":stop,
                        "value":eligible ? t("可补卡","Can fill") : duration,
                        "tone":eligible ? "accent" : (day.isWorking || night ? "success" : "neutral"),
                        "action":dayEditor(day,l)]
            }
            if dates.isEmpty {
                add("note","no-dates",[],title:t("本月暂无记录","No records for this month"))
            } else {
                add("rows","month-days",dates,columns:[t("日期","Date"),t("上班","In"),t("下班","Out"),t("工时","Hours")])
            }
        } else if effectivePage == .keyboard {
            let hours = store.hours(on:today.dateKey)
            let maxCount = hours.compactMap { $0 }.max() ?? 0
            let peakHour = store.hasCompleteHours(on:today.dateKey) ? hours.firstIndex(of: maxCount) : nil
            let readings = hours.enumerated().map { hour, count -> Wire in
                let key = String(format:"%02d",hour)
                var item: Wire = ["id":key,"title":key,"selected":peakHour == hour]
                if let count {
                    item["value"] = AttendanceTime.formatCount(count)
                    item["progress"] = Double(count)/Double(max(1,maxCount))
                }
                return item
            }
            let total = today.keystrokes.map(AttendanceTime.formatCount)
            let label = store.countsKeys ? t("停止计数","Stop counting") : t("开启计数","Start counting")
            let toggle: Wire = ["id":"work-count-keys","title":label,"style":store.countsKeys ? "secondary" : "primary",
                                "payload":["enabled":!store.countsKeys]]
            if store.countsKeys {
                func statistic(_ id: String, title: String, value: String?) -> Wire {
                    var row: Wire = ["id":id, "title":title, "value":value ?? "—"]
                    if value != nil && l != .en { row["unit"] = "次" }
                    return row
                }
                var stats = [statistic("today",title:t("今日键盘敲击","Keystrokes today"),value:total)]
                // A stored day total alone cannot tell us at which hour it peaked.
                if let peakHour {
                    let stamp = String(format:"%02d",peakHour)
                    stats.append(statistic("peak",title:t("峰值 · \(stamp) 时","Peak · \(stamp):00"),
                                           value:AttendanceTime.formatCount(maxCount)))
                }
                if summary.keystrokeDays > 0 {
                    stats.append(statistic("month",title:t("本月累计","This month"),value:AttendanceTime.formatCount(summary.totalKeystrokes)))
                }
                add("readings","key-summary",stats,actions:[toggle])
                if maxCount > 0 { add("histogram","keystrokes",readings) }
            } else {
                add("rows","keys-idle",[["id":"keys","title":t("键盘计数未开启","Keyboard count is off"),"systemImage":"keyboard",
                    "subtitle":t("只统计次数，不记录按键内容。","Only counts are saved, never keystrokes."),"actions":[toggle]]])
            }
        } else {
            let create = wifiPlanAction(nil, store:store, wifi:wifi, review:monthlyGrid, locale:l)
            let rows: [Wire] = rules.prefix(128).map { rule in
                let on = rule.enabled && !schedule.globalPaused
                let steps = [
                    rule.offTimeMinutes.map { ScheduleTime.formatClockMinutes($0) + t(" 断开 Wi-Fi"," Turn off Wi-Fi") },
                    rule.onTimeMinutes.map { (monthlyGrid && rule.isOvernight ? t("次日 ","Next day ") : "") + ScheduleTime.formatClockMinutes($0) + t(" 开启 Wi-Fi"," Turn on Wi-Fi") }
                ].compactMap { $0 }
                let label = steps.joined(separator: " · ")
                let scope = rule.dayScope == .workdays ? t("工作日","Workdays") :
                    rule.dayScope == .everyDay ? t("每天","Daily") : rule.dayScope.title(workdays:store.workdays,locale:l)
                let network = rule.networkName ?? (store.effectiveScheduleAllowedSSIDs.isEmpty ?
                    (monthlyGrid ? t("需指定网络","Select a network") : t("所有网络","All networks")) : formatCompanySSIDSummary(store.effectiveScheduleAllowedSSIDs,locale:l))
                let title = monthlyGrid || steps.count == 1 ? label : rule.timeRangeText(locale:l)
                return ["id":rule.id,"title":title,"subtitle":rule.isOnOnly ? scope : scope+" · "+network,
                    "systemImage":"wifi","isOn":on, "actions":[wifiPlanAction(rule,store:store,wifi:wifi,review:monthlyGrid,locale:l)],
                    "toggle":["id":"plan-toggle","title":label,
                              "payload":["ruleId":rule.id,"enabled":!on,"revision":rule.updatedAt.timeIntervalSince1970] as Wire]]
            }
            if rows.isEmpty {
                add("rows","wifi-empty",[["id":"empty","title":t("没有定时断开计划","No scheduled disconnects"),"systemImage":"wifi","actions":[create]]])
            } else {
                add("rows","wifi-plans",rows,actions:[create])
            }
            add("rows","wifi-office",[officeWifiRow(wifi,store:store,review:monthlyGrid,locale:l)])
        }
        if let banner, !compact || banner.actionID == "undo-auto-fill" || banner.actionID == "undo-record" || banner.tone == "warning" {
            blocks.insert(["type":"callout","id":"notice","title":banner.title,"message":banner.message,"tone":banner.tone,
                           "action":["id":banner.actionID ?? "dismiss-banner","title":banner.actionTitle ?? t("知道了","Dismiss"),"style":"quiet"]],at:0)
        }
        return ["title":pluginDisplayName(locale:l),"blocks":blocks,"refreshedAt":formatISO8601(now)]
    }
}
