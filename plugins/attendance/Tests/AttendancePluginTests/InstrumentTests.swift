import Foundation
import Testing
@testable import AttendanceCore

@Test func calendarIsSundayFirstAndKeysDoNotRecoverPausedCounts() throws {
    var cal = Calendar(identifier:.gregorian)
    cal.timeZone = TimeZone(secondsFromGMT:0)!
    func stamp(_ month:Int, _ day:Int, _ h:Int = 9, _ m:Int = 0) -> Date {
        cal.date(from:DateComponents(year:2026,month:month,day:day,hour:h,minute:m))!
    }
    let now = stamp(12,17,17,36)
    let store = AttendanceStore(calendar:cal)
    store.setInstalledDateKey("2026-08-01")
    func time(_ minutes: Int) -> String { String(format:"%02d:%02d", minutes / 60, minutes % 60) }
    // Same calendar as the approved local prototype, with real persisted partial punches.
    for i in 0..<109 {
        let date = cal.date(byAdding:.day,value:i-109,to:now)!
        let key = AttendanceTime.dateKey(for:date,calendar:cal)
        if cal.isDateInWeekend(date) || ["2026-11-19","2026-12-03","2026-12-08","2026-12-11"].contains(key) { continue }
        let start = 516 + (i * 17) % 61
        let stop = start + 401 + (i * 49) % 268
        _ = try store.editDay(dateRaw:key,clockInRaw:key == "2026-12-15" ? "" : time(start),
                              clockOutRaw:key == "2026-12-09" ? "" : time(stop),now:now).get()
    }
    _ = try store.editDay(dateRaw:"2026-12-07",clockInRaw:"",clockOutRaw:"",clearRecord:true,now:now).get()
    let spans: [(Date,Date)] = [
        (stamp(11,19),stamp(11,19,17)),(stamp(12,3),stamp(12,3,18)),
        (stamp(12,7),stamp(12,7,18)),(stamp(12,8),stamp(12,8,9,12)),(stamp(12,9),stamp(12,9,17,44)),
        (stamp(12,10,23,50),stamp(12,11,0,30)),(stamp(12,15),stamp(12,15,19)),
        (stamp(12,16,9,15),stamp(12,16,16,20)),(stamp(12,17,9,12),stamp(12,17,12,12)),
        (stamp(12,17,13,15),stamp(12,17,16,57))
    ]
    _ = store.mergeBackfillIntervals(spans.map { ScreenOnInterval(start:$0.timeIntervalSince1970,end:$1.timeIntervalSince1970) },through:now)
    _ = store.punch(now:now.addingTimeInterval(-504*60))
    func read(_ n: UInt32, _ delta: Double) -> Int {
        store.recordKeyboardSample(.init(totalKeyUpCount:n,bootTimeSeconds:1),at:now.addingTimeInterval(delta))
    }
    #expect(!store.countsKeys)
    #expect(read(40,-30_001) == 0)
    #expect(store.dailyKeystrokes.isEmpty)
    store.setKeyCounting(true)
    _ = read(0,-300_000)
    _ = read(17_001,-259_200)
    _ = read(21_287,-172_800)
    _ = read(30_405,-86_400)
    store.setKeyCounting(false)
    store.setKeyCounting(true)
    var counter: UInt32 = 31_000
    _ = read(counter,-30_000)
    for (index, delta) in [324,1_240,1_540,98,1_235,892,1_539,1_166].enumerated() {
        let start = Double(index-7) * 3600
        _ = read(counter,start-10)
        counter += UInt32(delta)
        _ = read(counter,start)
    }
    let count = store.dailyKeystrokes
    store.setKeyCounting(false)
    #expect(read(counter+100,5) == 0)
    store.setKeyCounting(true)
    #expect(read(counter+200,10) == 0)
    #expect(store.dailyKeystrokes == count)
    #expect(read(counter+202,15) == 2)
    let days = store.workCalendar(now:now,compact:false)
    #expect(days.count == 112)
    #expect(cal.component(.weekday, from:days[0].0.date) == 1)
    #expect(days[109].0.isToday)
    #expect(days.filter { $0.1 }.count == 3)
    _ = try store.addWifiRule(nameRaw:"",offTimeRaw:"18:45",onTimeRaw:"",dayScopeRaw:"workdays",
                              customWeekdaysRaw:"",enabled:true,now:now).get()
    _ = store.toggleWifiGlobalPaused(now:now)
    let office = AttendanceWifiScopeState(companySSIDs:[],hardware:.init(
        interfaceName:"en0", isPowerOn:true, currentSSID:"Studio Wi-Fi", savedSSIDs:["Studio Wi-Fi","Home"],
        locationAuthStatus:.authorized))
    let summary = store.monthlySummary(for:YearMonth(date:now,calendar:cal),now:now)
    #expect(summary.today.keystrokes == 8_036)
    #expect(summary.totalKeystrokes == 38_441)
    #expect(summary.completedDays == 6)
    #expect(summary.totalWorkMinutes == 51 * 60 + 21)
    #expect(summary.fillableMissingDaysCount == 3)
    for month in [10,11] {
        let previous = store.monthlySummary(for:YearMonth(date:stamp(month,1),calendar:cal),now:now)
        #expect(previous.fillableMissingDaysCount == (month == 11 ? 1 : 0))
        let document = AttendancePresenter.workDocument(previous,store:store,wifi:office,page:.month,banner:nil,
                                                         compact:false,locale:.zhHans,now:now)
        #expect(String(describing:document).contains("auto-fill-missing") == (month == 11))
        try capture("work-month-\(month)",AttendancePresenter.workDocument(previous,store:store,wifi:office,
            page:.attendance,banner:nil,compact:false,locale:.zhHans,now:now,monthlyGrid:true))
    }
    for loc in [AttendanceLocale.zhHans,.en] {
        for (name, page) in [("work",WorkPage.attendance),("work-mini",.attendance),("work-month",.month),("work-keyboard",.keyboard),("work-wifi",.wifi)] {
            let doc = AttendancePresenter.workDocument(summary,store:store,wifi:office,page:page,banner:nil,
                                                        compact:name == "work-mini",locale:loc,now:now)
            let updated = AttendancePresenter.workDocument(summary,store:store,wifi:office,page:page,banner:nil,
                                                         compact:name == "work-mini",locale:loc,now:now,monthlyGrid:true)
            if name == "work" {
                let next = try #require(updated["blocks"] as? [[String:Any]])
                let panels = next.compactMap { $0["panel"] as? [String:Any] }
                #expect(panels.compactMap { $0["layout"] as? String } == ["readings","month","calendar"])
                let weeks = try #require(panels.last?["items"] as? [[String:Any]])
                #expect(weeks.count == 112 && weeks[109]["detail"] as? String == "8,036")
                #expect(weeks[109]["progress"] == nil && weeks[109]["value"] as? String == "8h 24m")
                #expect(weeks[109]["action"] != nil)
                #expect(weeks.suffix(2).allSatisfy { ($0["title"] as? String) == "" && $0["action"] == nil })
                #expect(String(describing:next).contains("12:00"))
                #expect(!String(describing:updated).contains("work-tab-month"))
            }
            try capture(name+(loc == .en ? "-en" : ""),updated)
            let blocks = try #require(doc["blocks"] as? [[String:Any]])
            if ["work","work-month","work-mini"].contains(name) {
                let actions = blocks.flatMap { ($0["panel"] as? [String:Any])?["actions"] as? [[String:Any]] ?? [] }
                let fill = try #require(actions.first { $0["id"] as? String == "auto-fill-missing" })
                #expect(fill["title"] as? String == loc.t("补卡 (3)","Fill (3)"))
                #expect(fill["form"] == nil)
            }
            if name == "work-keyboard" {
                #expect(blocks.compactMap { $0["id"] as? String } == ["key-summary","keystrokes"])
                let summaryPanel = try #require(blocks.first?["panel"] as? [String:Any])
                let values = try #require(summaryPanel["items"] as? [[String:Any]])
                #expect(values.compactMap { $0["value"] as? String } == ["8,036","1,540",AttendanceTime.formatCount(summary.totalKeystrokes)])
                #expect(values.compactMap { $0["title"] as? String }.contains(loc.t("峰值 · 12 时","Peak · 12:00")))
                let bars = try #require((blocks.last?["panel"] as? [String:Any])?["items"] as? [[String:Any]])
                #expect(bars.count == 24)
                #expect(bars[0]["value"] == nil)
                #expect(bars[10]["value"] as? String == "324")
                #expect(bars[12]["selected"] as? Bool == true)
                #expect(bars[17]["selected"] as? Bool == false)
                #expect(bars[23]["value"] == nil)
                #expect((summaryPanel["actions"] as? [[String:Any]])?.first?["id"] as? String == "work-count-keys")
            }
            if name == "work-mini" {
                let panel = try #require(blocks.first { $0["id"] as? String == "quick-work" }?["panel"] as? [String:Any])
                let rows = try #require(panel["items"] as? [[String:Any]])
                #expect(rows.compactMap { $0["id"] as? String } == ["wifi","month"])
                #expect(rows.first?["value"] as? String == loc.t("已暂停","Paused"))
                #expect(rows.allSatisfy { ($0["action"] as? [String:Any])?["openInWindow"] as? Bool == true })
                #expect(!String(describing: doc).contains("work-pop-tabs"))
                #expect(!String(describing: doc).contains("save-plan"))
                #expect(!String(describing: doc).contains("lock-office-wifi"))
                #expect(!String(describing: doc).contains("plan-toggle"))
                let daily = try #require(blocks[1]["panel"] as? [String:Any])
                let stats = try #require(daily["items"] as? [[String:Any]])
                #expect(stats.compactMap { $0["id"] as? String } == ["keys","screen"])
                #expect(stats[0]["value"] as? String == AttendanceTime.formatCount(try #require(summary.today.keystrokes)))
                #expect(stats[1]["value"] as? String == "6h 42m")
                #expect(stats[1]["subtitle"] as? String == loc.t("首 09:12 · 末 16:57","09:12 – 16:57"))
                let recorded = try #require(blocks.last)
                #expect(recorded["id"] as? String == "attendance-popover-recent")
                let previous = try #require(recorded["rows"] as? [[String:Any]])
                #expect(previous.count == 2)
                #expect(previous.compactMap { $0["symbol"] as? String } == ["checkmark.circle","exclamationmark.circle"])
                #expect(previous.compactMap { $0["badgeTone"] as? String } == ["success","warning"])
                #expect((previous[0]["subtitle"] as? String)?.contains("9,118") == true)
                #expect((previous[1]["subtitle"] as? String)?.contains("4,286") == true)
                #expect(previous.first?["id"] as? String == "day-2026-12-16")
                #expect(previous[1]["secondaryValue"] as? String == loc.t("末卡 18:38","Out 18:38"))
                #expect(previous.allSatisfy { $0["action"] == nil })
                #expect(blocks.compactMap { $0["id"] as? String } == ["time","today-activity","hourly-keys","quick-work","attendance-popover-recent"])
                let chart = try #require(blocks.first { $0["id"] as? String == "hourly-keys" })
                #expect(chart["id"] as? String == "hourly-keys")
                #expect(chart["type"] as? String == "bars")
                let bars = try #require(chart["items"] as? [[String:Any]])
                #expect(bars.count == 24)
                #expect(bars.compactMap { $0["value"] as? Int }.reduce(0,+) == 8_036)
                #expect(bars[12]["fraction"] as? Double == 1)
                #expect(bars[12]["valueText"] as? String == loc.t("1,540 次","1,540"))
                #expect(bars[17]["value"] as? Int == 1_168)
                #expect(bars[18]["value"] == nil)
                #expect(bars[18]["valueText"] as? String == "—")
                #expect((chart["visual"] as? [String:Any])?["showBenchmark"] as? Bool == false)
            }
            if name == "work-wifi" {
                let panel = try #require(blocks.first?["panel"] as? [String:Any])
                let rows = try #require(panel["items"] as? [[String:Any]])
                #expect(rows.count == 1)
                #expect(rows.first?["isOn"] as? Bool == false)
                #expect((rows.first?["title"] as? String)?.contains("18:45") == true)
                #expect(!String(describing:doc).contains("toggle-pause"))
                #expect(String(describing:doc).contains("lock-office-wifi"))
                #expect(String(describing:doc).contains("Studio Wi-Fi"))
                #expect(blocks.last?["id"] as? String == "wifi-office")
            }
            if name == "work-month" {
                let panel = try #require(blocks.last?["panel"] as? [String:Any])
                #expect((panel["columnTitles"] as? [String])?.count == 4)
                #expect(!String(describing:doc).contains("work-tab-advanced"))
            }
            if name == "work" {
                let heading = try #require(blocks.first?["panel"] as? [String:Any])
                let readings = try #require(heading["items"] as? [[String:Any]])
                #expect(readings.compactMap { $0["id"] as? String } == ["today","avg","keys","screen"])
                #expect(readings.last?["value"] as? String == "6h 42m")
                let panel = try #require(blocks[1]["panel"] as? [String:Any])
                let items = try #require(panel["items"] as? [[String:Any]])
                #expect(items.count == 112)
                #expect(items[109]["value"] as? String == "8h 24m")
                #expect(items[109]["value"] as? String == readings.first?["value"] as? String)
                #expect(items[109]["progress"] as? Double == 0.8)
                #expect(items.suffix(2).allSatisfy { $0["value"] == nil && $0["action"] == nil })
                #expect(items.filter { $0["status"] != nil }.allSatisfy { $0["value"] == nil })
                #expect(items.filter { $0["status"] != nil }.count == 3)
            }
        }
    }
    _ = store.toggleWifiGlobalPaused(now:now)
    let armed = AttendancePresenter.workDocument(summary,store:store,wifi:office,page:.attendance,banner:nil,
                                                  compact:true,locale:.zhHans,now:now)
    #expect(String(describing:armed).contains("18:45"))
    #expect(String(describing:armed).contains("定时断开 Wi-Fi"))
    #expect(!String(describing:armed).contains("plan-toggle"))
    try capture("work-armed-mini",armed)
    try capture("work-armed", AttendancePresenter.workDocument(summary,store:store,wifi:office,page:.attendance,
        banner:nil,compact:false,locale:.zhHans,now:now))
    let initial = store.records
    let (_, change) = try #require(store.changeRecords { store.autoFillMissingFromScreen(in:summary.month,now:now) })
    #expect(store.monthlySummary(for:summary.month,now:now).completedDays == 9)
    #expect(store.records["2026-12-09"]?.clockInMinutes == 525)
    #expect(store.records["2026-12-15"]?.clockOutMinutes == 1118)
    #expect(store.records["2026-12-07"] == nil)
    #expect(store.records["2026-12-08"] == nil)
    #expect(store.records["2026-12-11"] == nil)
    #expect(store.records["2026-11-19"] == nil)
    #expect(store.undo(try #require(change)))
    #expect(store.records == initial)
    #expect(store.monthlySummary(for:summary.month,now:now).completedDays == 6)
}

@Test func switchDescribesActualWiFiPlan() throws {
    typealias Row = [String: Any]
    let now = Date(timeIntervalSince1970: 1_797_100_000)
    let store = AttendanceStore(calendar: .current)
    for (off, on) in [("", "08:15"), ("22:30", ""), ("22:30", "08:15")] {
        _ = try store.addWifiRule(nameRaw: "", offTimeRaw: off, onTimeRaw: on, dayScopeRaw: "workdays",
                                 customWeekdaysRaw: "", enabled: !on.isEmpty, now: now).get()
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(store.wifiSchedule).write(to: root.appendingPathComponent("schedule.json"))
    let migrated = AttendanceStore(calendar: store.calendar)
    _ = migrated.configure(dataDirectory: root.path, now: now)
    #expect(migrated.wifiSchedule.rules == store.wifiSchedule.rules)
    for locale in [AttendanceLocale.en, .zhHans] {
        let off = locale.t("22:30 断开 Wi-Fi", "22:30 Turn off Wi-Fi")
        let on = locale.t("08:15 开启 Wi-Fi", "08:15 Turn on Wi-Fi")
        let expected = [off: false, on: true, off + " · " + on: true]
        for source in [store, migrated] {
            let month = YearMonth(date: now, calendar: source.calendar)
            let summary = source.monthlySummary(for: month, now: now)
            let doc = AttendancePresenter.workDocument(summary, store: source, wifi: .unrestricted, page: .wifi,
                banner: nil, compact: false, locale: locale, now: now)
            let block = try #require((doc["blocks"] as? [Row])?.first { $0["id"] as? String == "wifi-plans" })
            let panel = try #require(block["panel"] as? Row)
            let rows = try #require(panel["items"] as? [Row])
            var labels = [String: Bool]()
            for row in rows {
                let toggle = try #require(row["toggle"] as? Row)
                let label = try #require(toggle["title"] as? String)
                labels[label] = try #require(row["isOn"] as? Bool)
                if label == off || label == on { #expect(label == row["title"] as? String) }
                #expect(toggle["id"] as? String == "plan-toggle")
            }
            #expect(rows.count == expected.count)
            #expect(labels == expected)
            if source === migrated { try capture("work-wifi-mixed" + (locale == .en ? "-en" : ""), doc) }
        }
    }
}

private func capture(_ key: String, _ document: [String: Any]) throws {
    let bytes = try JSONSerialization.data(withJSONObject: document)
    #expect(bytes.count < 4_194_304)
    guard let path = ProcessInfo.processInfo.environment["AIBRO_REVIEW_DIR"] else { return }
    let root = URL(fileURLWithPath: path, isDirectory: true)
    try bytes.write(to: root.appendingPathComponent(key + ".json"), options: .atomic)
}

@Test func liveHoursNeverDiluteSettledAverageAndLatestPunchRemainsVisible() throws {
    var calendar = Calendar(identifier:.gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT:0)!
    let store = AttendanceStore(calendar:calendar)
    let now = calendar.date(from:DateComponents(year:2026,month:12,day:13,hour:10))!
    _ = try store.editDay(dateRaw:"2026-12-12",clockInRaw:"09:00",clockOutRaw:"18:00",now:now).get()
    _ = store.punch(now:now.addingTimeInterval(-3600))
    func doc(_ instant:Date, mini:Bool, locale:AttendanceLocale, page:WorkPage = .attendance) -> [String:Any] {
        let summary = store.monthlySummary(for:YearMonth(date:instant, calendar:calendar),now:instant)
        return AttendancePresenter.workDocument(summary,store:store,wifi:.init(companySSIDs:[],hardware:.unavailable),
            page:page,banner:nil,compact:mini,locale:locale,now:instant)
    }
    for mini in [false,true] {
        let document = doc(now,mini:mini,locale:.zhHans)
        let blocks = try #require(document["blocks"] as? [[String:Any]])
        let panel = try #require(blocks.first { $0["id"] as? String == "time" }?["panel"] as? [String:Any])
        let readings = try #require(panel["items"] as? [[String:Any]])
        let average = try #require(readings.first { $0["id"] as? String == "avg" })
        #expect(average["value"] as? String == "9.0")
        #expect(average["subtitle"] as? String == "已结算 1 天")
        if mini {
            #expect(blocks.first?["id"] as? String == "time")
        }
    }
    _ = store.punch(now:now)
    let later = now.addingTimeInterval(60)
    store.setKeyCounting(false)
    for l in [AttendanceLocale.zhHans,.en] {
        let suffix = l == .en ? "-en" : ""
        let latest = doc(later,mini:false,locale:l)
        let mini = doc(later,mini:true,locale:l)
        #expect(String(describing:mini).contains("09:00 – 10:00"))
        #expect(!String(describing:mini).contains("punch"))
        #expect(!String(describing:latest).contains(l.t("更新末卡","Update last punch")))
        #expect(String(describing:mini).contains(l.t("已结算 2 天","2 settled days")))
        #expect(String(describing:mini).contains("5.0"))
        #expect(String(describing:mini).contains(l.t("开启敲击计数","Start counting keystrokes")))
        #expect(String(describing:mini).contains("work-count-keys"))
        #expect(!String(describing:mini).contains("work-tab-wifi"))
        #expect(!String(describing:mini).contains("last-punch"))
        #expect(String(describing:latest).contains(l.t("尚未到这一天","Upcoming day")))
        let paused = doc(later,mini:false,locale:l,page:.keyboard)
        #expect(!String(describing:paused).contains("histogram"))
        #expect(String(describing:paused).contains(l.t("键盘计数未开启","Keyboard count is off")))
        try capture("work-recorded"+suffix,latest)
        try capture("work-recorded-mini"+suffix,mini)
        try capture("work-paused"+suffix,paused)
    }
    let late = calendar.date(from:DateComponents(year:2026,month:12,day:14,hour:21))!
    _ = store.punch(now:late)
    let overnight = doc(late.addingTimeInterval(14400),mini:false,locale:.zhHans)
    #expect(String(describing:overnight).contains("下班打卡"))
    #expect(String(describing:overnight).contains("本次工时"))
    func selectedDay(_ page: [String:Any]) throws -> [String:Any] {
        let blocks = try #require(page["blocks"] as? [[String:Any]])
        let grid = try #require(blocks.compactMap { $0["panel"] as? [String:Any] }.first { $0["layout"] as? String == "calendar" })
        let days = try #require(grid["items"] as? [[String:Any]])
        let selected = days.filter { $0["selected"] as? Bool == true }
        #expect(selected.count == 1)
        return try #require(selected.first)
    }
    let nightPopup = doc(late.addingTimeInterval(14400),mini:true,locale:.zhHans)
    #expect(String(describing:nightPopup).contains("下班打卡"))
    #expect(String(describing:nightPopup).contains("昨日 21:00"))
    #expect(!String(describing:nightPopup).contains("day-2026-12-14"))
    let active = try selectedDay(overnight)
    #expect(active["id"] as? String == "2026-12-14")
    #expect((active["subtitle"] as? String)?.contains("跨夜计时中") == true)
    #expect(active["value"] as? String == AttendanceTime.formatDuration(minutes:240))
    let next = try selectedDay(doc(late.addingTimeInterval(8 * 3600),mini:false,locale:.en))
    #expect(next["id"] as? String == "2026-12-15")
    try capture("work-overnight",overnight)
}

@Test func menuHourlyKeysShowOnlyMeasuredSlotsAndNeverInventAStartupOrNextDaySample() throws {
    var cal = Calendar(identifier:.gregorian)
    cal.timeZone = TimeZone(secondsFromGMT:0)!
    let day = cal.date(from:DateComponents(year:2026,month:12,day:17,hour:10,minute:30))!
    let store = AttendanceStore(calendar:cal)
    func bars(_ date:Date) -> [[String:Any]]? {
        let summary = store.monthlySummary(for:YearMonth(date:date,calendar:cal),now:date)
        let doc = AttendancePresenter.workDocument(summary,store:store,wifi:.unrestricted,
                                                     page:.month,banner:nil,compact:true,locale:.zhHans,now:date)
        let blocks = doc["blocks"] as? [[String:Any]]
        return blocks?.first { $0["id"] as? String == "hourly-keys" }?["items"] as? [[String:Any]]
    }
    store.setKeyCounting(true)
    _ = store.recordKeyboardSample(.init(totalKeyUpCount:5_000,bootTimeSeconds:1),at:day)
    _ = store.recordKeyboardSample(.init(totalKeyUpCount:5_000,bootTimeSeconds:1),at:day.addingTimeInterval(5))
    #expect(bars(day.addingTimeInterval(5)) == nil)
    func keyboard(_ date:Date) -> [[String:Any]] {
        let summary = store.monthlySummary(for:YearMonth(date:date,calendar:cal),now:date)
        let doc = AttendancePresenter.workDocument(summary,store:store,wifi:.unrestricted,
                                                     page:.keyboard,banner:nil,compact:false,locale:.zhHans,now:date)
        return (doc["blocks"] as? [[String:Any]])?.compactMap { $0["panel"] as? [String:Any] } ?? []
    }
    #expect(!keyboard(day.addingTimeInterval(5)).contains { $0["layout"] as? String == "histogram" })
    let later = day.addingTimeInterval(3600)
    _ = store.recordKeyboardSample(.init(totalKeyUpCount:5_540,bootTimeSeconds:1),at:later)
    _ = store.recordKeyboardSample(.init(totalKeyUpCount:5_560,bootTimeSeconds:1),at:later.addingTimeInterval(5))
    let values = try #require(bars(later.addingTimeInterval(5)))
    #expect(values[9]["value"] == nil)
    #expect(values[10]["valueText"] as? String == "0 次")
    #expect(values[11]["valueText"] as? String == "20 次")
    #expect(values[12]["value"] == nil)
    let histogram = try #require(keyboard(later.addingTimeInterval(5)).last?["items"] as? [[String:Any]])
    #expect(histogram[9]["value"] == nil)
    #expect(histogram[10]["value"] as? String == "0")
    #expect(histogram[11]["value"] as? String == "20")
    #expect(bars(day.addingTimeInterval(86400)) == nil)
    #expect(!keyboard(day.addingTimeInterval(86400)).contains { $0["layout"] as? String == "histogram" })
    store.setKeyCounting(false)
    #expect(bars(later.addingTimeInterval(10)) == nil)
}

@Test func firstUseReviewsOnlyTheOperationBeingEnabled() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    let now = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 19, hour: 23)))
    let store = AttendanceStore(calendar: calendar)
    let wifi = AttendanceWifiScopeState(companySSIDs: [], hardware: .unavailable)
    func document(_ page: WorkPage, _ locale: AttendanceLocale) -> [String: Any] {
        let summary = store.monthlySummary(for: YearMonth(date: now, calendar: calendar), now: now)
        return AttendancePresenter.workDocument(summary, store: store, wifi: wifi, page: page,
            banner: nil, compact: false, locale: locale, now: now, monthlyGrid: true)
    }
    func forms(_ id: String, _ value: Any) -> [[String: Any]] {
        if let values = value as? [Any] { return values.flatMap { forms(id, $0) } }
        guard let object = value as? [String: Any] else { return [] }
        if object["id"] as? String == id, let result = object["form"] as? [String: Any] { return [result] }
        return object.values.flatMap { forms(id, $0) }
    }
    for locale in [AttendanceLocale.zhHans, .en] {
        let suffix = locale == .en ? "-en" : ""
        let hours = document(.attendance, locale)
        let plans = document(.wifi, locale)
        let consent = try #require(forms("work-count-keys", hours).first)
        #expect(consent["title"] as? String == locale.t("开启敲击计数？","Count keystrokes?"))
        #expect((consent["fields"] as? [Any])?.isEmpty == true)
        #expect(forms("save-plan", plans).first?["reviewTitle"] as? String ==
                locale.t("允许按计划控制 Wi-Fi？","Allow scheduled Wi-Fi control?"))
        #expect(forms("lock-office-wifi", plans).first?["reviewTitle"] as? String ==
                locale.t("允许识别这些 Wi-Fi 网络？","Allow Wi-Fi identification for these networks?"))
        #expect(!store.hasScheduled && !store.hasCounted)
        try capture("work-first" + suffix, hours)
        try capture("work-first-wifi" + suffix, plans)
    }
    store.setKeyCounting(true)
    store.setKeyCounting(false)
    #expect(forms("work-count-keys", document(.attendance, .zhHans)).isEmpty)
    _ = try store.addWifiRule(nameRaw:"",offTimeRaw:"18:45",onTimeRaw:"",dayScopeRaw:"workdays",
                              customWeekdaysRaw:"",enabled:true,now:now).get()
    let saved = document(.wifi, .zhHans)
    #expect(!forms("save-plan", saved).isEmpty)
    #expect(forms("save-plan", saved).allSatisfy { $0["reviewTitle"] == nil })
    #expect(forms("lock-office-wifi", saved).first?["reviewTitle"] != nil)
}
