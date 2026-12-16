import Foundation

public enum AttendancePresenter {
    public static let pluginID = "com.aibro.plugin.attendance"
    public static let pluginVersion = "2.4.0"

    public static func pluginDisplayName(locale: AttendanceLocale) -> String {
        locale.t("工作助手", "Work Assistant")
    }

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
                standard = locale.t("需启用特权助手", "Helper Needed")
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

    private static func sqlBlock(_ reading: SQLReading, locale: AttendanceLocale) -> [String: Any] {
        ["type": "list", "id": "attendance-today-sql", "layout": "compact",
         "rows": [sqlItem(reading, locale: locale, asReading: false)]]
    }

    private static func sqlItem(_ reading: SQLReading, locale: AttendanceLocale, asReading: Bool) -> [String: Any] {
        let t = locale.t
        var row: [String: Any] = [
            "id": "today-sql", "title": t("今日 SQL 查询", "SQL queries today"),
        ]
        if !asReading { row["symbol"] = "cylinder.split.1x2" }
        let action: String
        switch reading {
        case .idle:
            row["subtitle"] = asReading ? t("磐龙 · 成功次数", "Successful runs") : t("磐龙 · 仅统计成功执行", "Panlong · Successful runs only")
            action = t("读取", "Load")
        case .reading:
            if asReading {
                row["value"] = t("读取中", "Loading")
                row["subtitle"] = t("点击取消", "Click to cancel")
            } else {
                row["state"] = "running"
                row["subtitle"] = t("正在核对磐龙记录", "Checking Panlong history")
            }
            action = t("取消", "Cancel")
        case let .ready(count, time):
            let formatted = AttendanceTime.formatCount(count)
            if asReading {
                row["value"] = formatted
                if !locale.isEnglish { row["unit"] = "次" }
                row["subtitle"] = t("成功 · \(time) 更新", "Success · \(time)")
            } else {
                row["value"] = t("\(formatted) 次", formatted)
                row["subtitle"] = t("成功执行 · 截至 \(time)", "Successful · \(time) UTC+8")
            }
            action = t("刷新", "Refresh")
        case let .failed(problem):
            row["subtitle"] = switch problem {
            case .component: t("请检查磐龙组件", "Check Panlong")
            case .busy: t("磐龙正忙", "Panlong is busy")
            case .signIn: t("请先登录磐龙", "Sign in to Panlong")
            case .owner: t("请确认本人账号", "Verify account")
            case .access: t("无历史记录权限", "Access denied")
            case .project: t("请检查项目权限", "Check project")
            case .network: t("请检查公司网络", "Check network")
            case .incomplete: t("记录未核全", "Incomplete data")
            }
            action = t("重试", "Retry")
        }
        if asReading, row["value"] == nil { row["value"] = action }
        row["action"] = ["id": reading == .reading ? "sql-cancel" : "sql-read", "title": action, "style": "quiet"]
        return row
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
        sql: SQLReading? = nil,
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

        if let sql { blocks.append(sqlBlock(sql, locale: locale)) }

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
                authTitle = locale.t("已关闭 Wi-Fi 名称复用权", "Wi-Fi Access Disabled")
                authSubtitle = locale.t("请在「AI Bro 设置 → 权限管理」重新开启后刷新", "Re-enable in AI Bro Settings → Permissions, then refresh")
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
        sql: SQLReading? = nil,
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
        } else if let banner {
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

        if summary.isCurrentMonth, let sql { blocks.append(sqlBlock(sql, locale: locale)) }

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
                    "请在「AI Bro 设置 → 权限管理」重新开启 Wi-Fi 名称复用权",
                    "Re-enable Wi-Fi SSID reuse in AI Bro Settings → Permissions"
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
                    "当前连接：\(current)。锁定后在司亮屏与一键补考勤仅计入名单内 Wi-Fi，定时断网也可同步受此名单约束。",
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

    private static func dayRow(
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
                    "勾选需要作为工作日的星期；修改后将同步应用于「一键补考勤、工作日构成」与「定时断网工作日规则」。",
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

enum WorkPage: String, Sendable { case attendance, keyboard, wifi, advanced }

extension AttendancePresenter {
    private typealias Wire = [String: Any]

    /// All measurements are projections of the same store as the monthly detail,
    /// including the first/last-punch rule and the office Wi-Fi boundary.
    static func workDocument(_ summary: MonthlyAttendanceSummary, store: AttendanceStore, wifi: AttendanceWifiScopeState,
                             page: WorkPage, banner: StatusBanner?, compact: Bool, locale l: AttendanceLocale,
                             now: Date, sql: SQLReading? = nil) -> [String: Any] {
        let t = l.t
        let calendar = store.calendar, today = summary.today
        let schedule = store.wifiSchedule, rules = schedule.rules
        let effectivePage: WorkPage = (compact && page == .advanced) ? .attendance : page
        let tabs: [(WorkPage,String)] = [(.attendance,t("考勤","Attendance")),(.keyboard,t("键盘","Keystrokes")),(.wifi,"Wi-Fi")]
        let tabItems: [Wire] = tabs.map { ["id":"work-tab-"+$0.0.rawValue,"title":$0.1,"style":$0.0 == effectivePage ? "primary" : "quiet"] }
        let more: Wire = ["id":"work-tab-advanced","title":t("月报与管理","Reports & settings"),"style":"quiet","systemImage":"ellipsis.circle"]
        let addRule = addWifiRuleAction(workdays:store.workdays,locale:l)
        var blocks = [Wire]()
        if compact {
            blocks.append(["type":"actions","id":"work-pop-tabs","items":tabItems])
        }
        func add(_ layout: String, _ id: String, _ rows: [Wire], title: String? = nil, detail: String? = nil,
                 symbol: String? = nil, actions: [Wire] = []) {
            var panel: Wire = ["layout":layout,"items":rows]
            panel["title"] = title
            panel["subtitle"] = detail
            panel["systemImage"] = symbol
            if !actions.isEmpty { panel["actions"] = actions }
            if !compact && blocks.isEmpty {
                panel["tabs"] = true
                panel["choices"] = tabItems
            }
            blocks.append(["type":"instrument","id":id,"panel":panel])
        }
        func scheduleSwitch(_ title: String) -> Wire {
            var row: Wire = ["id":"schedule","title":title]
            if rules.isEmpty {
                row["action"] = addRule
                row["value"] = t("新建","Add")
            } else {
                row["isOn"] = !schedule.globalPaused
                row["toggle"] = ["id":"toggle-pause","title":title,"style":"quiet","payload":["paused":!schedule.globalPaused]] as Wire
                let snapshot = store.scheduleSnapshot(hardware:wifi.hardware, now:now, locale:l)
                if schedule.globalPaused { row["subtitle"] = t("全部规则已暂停","All rules paused") }
                else if !rules.contains(where:\.enabled) { row["subtitle"] = t("没有启用的规则","No enabled rules") }
                else if snapshot.isTodaySkipped { row["subtitle"] = t("今天已跳过","Skipped today") }
                else if snapshot.isManualOverride { row["subtitle"] = t("已手动接管","Manual override") }
                else if !snapshot.wifiMatchStatus.isAllowedForScheduledOff && snapshot.nextTurnOff != nil {
                    row["subtitle"] = t("未匹配工作网络，暂停定时断开","Disconnect on hold until the work network matches")
                } else if let next = snapshot.nextEvent {
                    let stamp = ScheduleTime.formatMonthDayTime(next.scheduledAt,calendar:calendar)
                    let off = next.scheduledAt == snapshot.nextTurnOff?.scheduledAt
                    row["subtitle"] = off ? t("\(stamp) 断开","Disconnect \(stamp)") : t("\(stamp) 开启","Turn on \(stamp)")
                } else { row["subtitle"] = t("暂无待执行计划","Nothing scheduled") }
            }
            return row
        }
        if effectivePage == .attendance {
            let days = store.workCalendar(now:now,compact:compact)
            let recent = days.filter { $0.0.date <= now }.suffix(30).compactMap { $0.0.completedWorkMinutes }
            let avg = recent.isEmpty ? "—" : String(format:"%.1f",Double(recent.reduce(0,+))/60/Double(recent.count))
            let overnight = summary.activeOvernight
            let active = today.isWorking || overnight != nil
            let duration = today.liveWorkMinutes ?? overnight?.liveWorkMinutes
            let record = overnight?.record ?? today.record
            let detail: String
            if let first = record?.clockInMinutes, let last = record?.clockOutMinutes {
                let start = AttendanceTime.formatCompactClockMinutes(first)
                let end = AttendanceTime.formatClockMinutes(last,locale:l)
                detail = sql == nil ? t("首卡 \(start) · 末卡 \(end)", "First \(start) · Last \(end)") : "\(start) – \(end)"
            } else if let first = record?.clockInMinutes {
                let time = AttendanceTime.formatClockMinutes(first,locale:l)
                detail = overnight == nil ? t("首卡 \(time)", "First punch \(time)") : t("昨日 \(time)", "Yesterday \(time)")
            } else { detail = t("尚未打卡","Not clocked in") }
            var live: Wire = ["id":"today","title":overnight == nil ? t("今日工时","Today") : t("跨夜工时","Overnight"),
                              "value":duration.map { AttendanceTime.formatDuration(minutes:$0) } ?? t("未开始",sql == nil ? "Not started" : "Not in"),
                              "tone":active ? "success" : "neutral"]
            if active {
                live["status"] = t("计时中","Live")
                if compact, let first = record?.clockInMinutes, record?.clockOutMinutes != nil {
                    let start = AttendanceTime.formatCompactClockMinutes(first)
                    live["subtitle"] = overnight == nil ? t("首卡 \(start)","First \(start)") : t("昨日 \(start)","Yesterday \(start)")
                } else { live["subtitle"] = detail }
            } else if record?.clockOutMinutes != nil {
                live["subtitle"] = t("缺少首卡","Missing clock-in")
            }
            var stats: [Wire] = [live,
                ["id":"avg","title":t("近 30 天 · 日均","30-day average"),"value":avg,"unit":recent.isEmpty ? "" : "h",
                 "subtitle":recent.isEmpty ? t("暂无已结算工时","No settled days") : t("已结算 \(recent.count) 天",recent.count == 1 ? "1 settled day" : "\(recent.count) settled days")]
            ]
            if !compact, let sql {
                if store.countsKeys, let keys = today.keystrokes {
                    let byHour = t("按小时查看", "View by hour")
                    stats.append(["id":"today-keys", "title":t("今日敲击", "Keystrokes today"),
                                  "value":AttendanceTime.formatCount(keys), "unit":t("次", ""), "subtitle":byHour,
                                  "action":["id":"work-tab-keyboard", "title":byHour, "style":"quiet"]])
                }
                stats.append(sqlItem(sql, locale: l, asReading: true))
            }
            let label = !active ? t("上班打卡","Clock in") : record?.clockOutMinutes != nil ?
                t("更新末卡","Update last punch") : overnight != nil ? t("跨夜打卡","Clock out overnight") : t("下班打卡","Clock out")
            let punch: Wire = ["id":"punch","title":label,"style":"primary","systemImage":"clock"]
            add("readings","time",stats,actions:[punch])
            if compact {
                var quick = [Wire]()
                if let last = record?.clockOutMinutes {
                    let end = AttendanceTime.formatClockMinutes(last,locale:l)
                    var punch: Wire = ["id":"last-punch","title":t("末卡 \(end)","Last \(end)"),"systemImage":"clock"]
                    if let minutes = record?.completedWorkMinutes {
                        punch["subtitle"] = t("首末卡间隔","Time between punches")
                        punch["value"] = AttendanceTime.formatDuration(minutes:minutes)
                    }
                    quick.append(punch)
                }
                if let screen = today.screen, screen.totalSeconds > 0 {
                    let title = summary.isOfficeWifiScoped ? t("今日在司亮屏","Office screen time") : t("今日亮屏","Screen time today")
                    quick.append(["id":"screen","title":title,"systemImage":"display",
                                  "value":AttendanceTime.formatDuration(minutes:screen.totalMinutes)])
                }
                if store.countsKeys, let count = today.keystrokes {
                    quick.append(["id":"keys","title":t("今日键盘敲击","Keystrokes today"),"systemImage":"keyboard",
                                  "value":AttendanceTime.formatCount(count)])
                }
                let settled = summary.completedDays
                let missing = summary.fillableMissingDaysCount
                if settled > 0 || missing > 0 {
                    var month: Wire = ["id":"month","title":t("本月已结算","Settled this month"),"systemImage":"calendar"]
                    if settled > 0 { month["value"] = AttendanceTime.formatDuration(minutes:summary.totalWorkMinutes) }
                    let days = t("\(settled) 天",settled == 1 ? "1 day" : "\(settled) days")
                    month["subtitle"] = missing == 0 ? days : days + t(" · 可补卡 \(missing) 天", " · \(missing) to fill")
                    quick.append(month)
                }
                quick.append(scheduleSwitch(t("Wi-Fi 定时","Wi-Fi schedules")))
                add("rows","quick-work",quick)
            } else {
                let autoCount = summary.fillableMissingDaysCount
                var actions = [Wire]()
                if autoCount > 0 {
                    let scope = summary.isOfficeWifiScoped ? t("在司亮屏","office screen activity") : t("有效亮屏","active screen time")
                    let confirm: Wire = ["title":t("为本月 \(autoCount) 天补卡？","Fill \(autoCount) days this month?"),
                        "subtitle":t("根据\(scope)推算首末打卡。仅补齐空缺，保留已有打卡，完成后可撤销。",
                                     "Use \(scope) to fill missing punches. Existing entries are preserved. You can undo this."),
                        "fields":[Wire](), "submitTitle":t("确认补卡","Fill missing punches")]
                    actions.append(["id":"auto-fill-missing","title":t("本月补卡 \(autoCount) 天…","Fill \(autoCount) days…"),
                                    "systemImage":"calendar","style":"quiet","payload":["month":summary.month.id],"form":confirm])
                }
                let cells = days.map { day, missing -> Wire in
                    let d = calendar.dateComponents([.year,.month,.day], from:day.date)
                    let short = String(format:"%02d/%02d",d.month ?? 0,d.day ?? 0)
                    let title = l == .en ? day.dateKey : "\(d.year ?? 0)年\(d.month ?? 0)月\(d.day ?? 0)日"
                    let activeNight = overnight?.dateKey == day.dateKey
                    let selected = overnight == nil ? day.isToday : activeNight
                    var row: Wire = ["id":day.dateKey,"title":title,"badge":short,"selected":selected]
                    guard day.date <= now else { row["subtitle"] = t("尚未到这一天","Upcoming day"); return row }
                    if activeNight {
                        row["subtitle"] = detail + t(" · 跨夜计时中"," · Overnight shift")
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
                    if let minutes = activeNight ? overnight?.liveWorkMinutes : day.effectiveWorkMinutes, minutes > 0 {
                        row["value"] = AttendanceTime.formatDuration(minutes:minutes)
                        row["progress"] = minutes < 460 ? 0.09 : minutes < 496 ? 0.39 : minutes < 536 ? 0.68 : 1
                    }
                    row["action"] = editActionForDay(day,isOfficeWifiScoped:summary.isOfficeWifiScoped,locale:l,calendar:calendar)
                    return row
                }
                if cells.count == 112 {
                    let first = cells[0]["badge"] as? String ?? "", last = cells[111]["badge"] as? String ?? ""
                    add("calendar","attendance-grid",cells,title:t("16 周出勤节律","16 weeks of attendance"),
                        detail:first+" – "+last,actions:actions)
                }
                let policy = overnight != nil ? t("05:00 前打卡记入昨日。","Punches before 05:00 count toward yesterday.") :
                    t("今天持续计时，次日按首末打卡结算。","Today stays live. The first and last punches settle tomorrow.")
                add("note","settlement",[],title:policy,symbol:"clock",actions:[more])
            }
        } else if effectivePage == .keyboard {
            let hours = store.hours(on:today.dateKey)
            let maxCount = max(1,hours.compactMap { $0 }.max() ?? 0)
            let current = calendar.component(.hour,from:now)
            let readings = hours.enumerated().map { hour, count -> Wire in
                let key = String(format:"%02d",hour)
                var item: Wire = ["id":key,"title":key,"selected":current == hour]
                if let count {
                    item["value"] = AttendanceTime.formatCount(count)
                    item["progress"] = Double(count)/Double(maxCount)
                }
                return item
            }
            let total = today.keystrokes.map(AttendanceTime.formatCount)
            if hours.contains(where: { $0 != nil }) {
                add("histogram","keystrokes",readings,
                    title:store.countsKeys ? t("今日键盘敲击","Keystrokes today") : t("今日键盘敲击 · 已暂停","Keystrokes today · Paused"),
                    detail:total ?? t("暂无记录","No records"))
            } else {
                let state = store.countsKeys ? t("等待首次采样","Waiting for a sample") : t("计数已暂停","Counting paused")
                add("note","keys-idle",[],title:total.map { t("今日 \($0) 次 · ","\($0) today · ") + state } ?? state)
            }
            let label = t("匿名计数","Anonymous count")
            let toggle: Wire = ["id":"work-count-keys","title":label,"payload":["enabled":!store.countsKeys]]
            let privacy: Wire = ["id":"privacy","title":label,"subtitle":t("只保留累计次数，不记录按键内容。","Only totals are stored. No key contents."),
                                 "toggle":toggle,"isOn":store.countsKeys]
            add("rows","key-privacy",[privacy],title:t("隐私","Privacy"))
            let info = store.countsKeys ? t("当天合计保留，分时图仅显示本次运行的记录。","The daily total is saved. The chart covers this session only.") :
                t("已保留历史次数，恢复后不会补计暂停时的按键。","Previous totals are kept. Paused keystrokes will stay excluded.")
            add("note","key-info",[],title:info,symbol:"shield",actions:compact ? [] : [more])
        } else {
            let networks = wifi.companySSIDs
            let work: Wire = ["id":"network","title":t("工作网络","Work network"),
                              "value":networks.isEmpty ? t("未配置","Not configured") : formatCompanySSIDSummary(networks,locale:l),
                              "action":editCompanyWifisAction(wifiScope:wifi,wifiSchedule:schedule,locale:l)]
            let offOnly = !rules.isEmpty && rules.allSatisfy(\.isOffOnly)
            let scheduleRow = scheduleSwitch(offOnly ? t("定时断开","Scheduled disconnect") : t("定时开关","Wi-Fi schedules"))
            var rows = [scheduleRow,work]
            for rule in rules.prefix(120) {
                var row = wifiPageRuleRow(rule,workdays:store.workdays,locale:l)
                if rule.name.isEmpty {
                    row["title"] = rule.isOffOnly ? t("断开时间","Disconnect at")
                        : rule.isOnOnly ? t("开启时间","Connect at") : t("断开与恢复","Disconnect & resume")
                    if rule.isOffOnly, let off = rule.offTimeMinutes { row["value"] = ScheduleTime.formatClockMinutes(off) }
                    if rule.isOnOnly, let on = rule.onTimeMinutes { row["value"] = ScheduleTime.formatClockMinutes(on) }
                }
                if schedule.globalPaused && rule.enabled {
                    row["subtitle"] = t("随全部规则暂停","Paused globally") + " · " + (row["subtitle"] as? String ?? "")
                }
                row["isOn"] = rule.enabled
                row["toggle"] = ["id":"toggle-rule-"+rule.id,"title":rule.displayName(locale:l),"payload":["ruleId":rule.id,"enabled":!rule.enabled]] as Wire
                rows.append(row)
            }
            let workdaysOnly = !rules.isEmpty && rules.allSatisfy { $0.dayScope == .workdays }
            let section = workdaysOnly ? t("工作日 Wi-Fi 定时","Workday Wi-Fi schedules") : t("Wi-Fi 定时","Wi-Fi schedules")
            add("rows","network-schedule",rows,title:section,
                actions:rules.isEmpty ? [] : [addRule, editWorkdaysAction(workdays:store.workdays,locale:l)])
            if let err = wifi.hardware.lastError {
                blocks.append([
                    "type": "callout",
                    "id": "wifi-error",
                    "title": err.localizedTitle(locale: l),
                    "message": err.localizedMessage(locale: l),
                    "tone": "warning",
                    "action": [
                        "id": "refresh-wifi",
                        "title": t("重新检测", "Retry"),
                        "style": "quiet",
                    ],
                ])
            } else if wifi.isRestricted, case let .unavailable(status) = wifi.matchStatus {
                let isRevoked = status == .permissionRevokedByHost
                let upgrade = status == .hostUpgradeRequired
                let action: Wire = [
                    "id": (upgrade || isRevoked) ? "refresh-wifi" : "request-wifi-auth",
                    "title": (upgrade || isRevoked)
                        ? t("刷新", "Refresh")
                        : status == .notDetermined ? t("授权读取", "Allow access") : t("打开设置", "Open Settings"),
                    "style": "secondary",
                ]
                let authTitle = isRevoked
                    ? t("已关闭工作网络名称复用权", "Work network access disabled")
                    : t("无法识别工作网络", "Work network unavailable")
                let authMessage = upgrade
                    ? t("请更新 AI Bro 后刷新。", "Update AI Bro, then refresh.")
                    : isRevoked
                        ? t("你在「AI Bro 设置 → 权限管理」关闭了本插件的 Wi-Fi 名称读取复用权。重新开启后点击刷新即可。",
                            "Wi-Fi SSID reuse is turned off in AI Bro Settings → Permissions. Re-enable it there, then refresh.")
                        : t("读取网络名称需要定位权限。无法匹配时不会自动断开 Wi-Fi。",
                            "Location access is needed to identify the network. No scheduled disconnection occurs without a match.")
                blocks.append(["type":"callout","id":"wifi-auth","title":authTitle,"message":authMessage,"tone":"warning","action":action])
            }
            let info = schedule.globalPaused ? t("总开关已关闭，单条规则保留原设置。","All schedules are paused. Individual settings are preserved.") :
                t("定时规则与 Wi-Fi 电源分开控制。","Schedules and Wi-Fi power are controlled separately.")
            add("note","wifi-info",[],title:info,symbol:"clock",actions:compact ? [] : [more])
        }
        if let banner {
            blocks.insert(["type":"callout","id":"notice","title":banner.title,"message":banner.message,"tone":banner.tone,
                           "action":["id":banner.actionID ?? "dismiss-banner","title":banner.actionTitle ?? t("知道了","Dismiss"),"style":"quiet"]],at:0)
        }
        return ["title":pluginDisplayName(locale:l),"blocks":blocks,"refreshedAt":formatISO8601(now)]
    }
}
