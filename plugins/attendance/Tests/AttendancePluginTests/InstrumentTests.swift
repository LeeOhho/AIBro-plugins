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
        (stamp(12,10,23,50),stamp(12,11,0,30)),(stamp(12,15),stamp(12,15,19))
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
    _ = read(42,-30_000)
    for hour in (0..<8).reversed() {
        let start = Double(hour) * -3600
        _ = read(UInt32(500-hour*60),start-10)
        _ = read(UInt32(550-hour*61),start)
    }
    let count = store.dailyKeystrokes
    store.setKeyCounting(false)
    #expect(read(900,5) == 0)
    store.setKeyCounting(true)
    #expect(read(1100,10) == 0)
    #expect(store.dailyKeystrokes == count)
    #expect(read(1102,15) == 2)
    let days = store.workCalendar(now:now,compact:false)
    #expect(days.count == 112)
    #expect(cal.component(.weekday, from:days[0].0.date) == 1)
    #expect(days[109].0.isToday)
    #expect(days.filter { $0.1 }.count == 3)
    _ = try store.addWifiRule(nameRaw:"",offTimeRaw:"18:45",onTimeRaw:"",dayScopeRaw:"workdays",
                              customWeekdaysRaw:"",enabled:true,now:now).get()
    _ = store.toggleWifiGlobalPaused(now:now)
    let office = AttendanceWifiScopeState(companySSIDs:["Studio Wi-Fi"],hardware:.unavailable)
    let summary = store.monthlySummary(for:YearMonth(date:now,calendar:cal),now:now)
    #expect(summary.completedDays == 6)
    #expect(summary.totalWorkMinutes == 51 * 60 + 21)
    #expect(summary.fillableMissingDaysCount == 3)
    for month in [10,11] {
        let previous = store.monthlySummary(for:YearMonth(date:stamp(month,1),calendar:cal),now:now)
        #expect(previous.fillableMissingDaysCount == (month == 11 ? 1 : 0))
        let document = AttendancePresenter.workDocument(previous,store:store,wifi:office,page:.month,banner:nil,
                                                         compact:false,locale:.zhHans,now:now)
        #expect(String(describing:document).contains("auto-fill-missing") == (month == 11))
        try capture("work-month-\(month)",document)
    }
    for loc in [AttendanceLocale.zhHans,.en] {
        for (name, page) in [("work",WorkPage.attendance),("work-mini",.attendance),("work-month",.month),("work-keyboard",.keyboard),("work-wifi",.wifi)] {
            let doc = AttendancePresenter.workDocument(summary,store:store,wifi:office,page:page,banner:nil,
                                                        compact:name == "work-mini",locale:loc,now:now)
            try capture(name+(loc == .en ? "-en" : ""),doc)
            let blocks = try #require(doc["blocks"] as? [[String:Any]])
            if ["work","work-month","work-mini"].contains(name) {
                let actions = blocks.flatMap { ($0["panel"] as? [String:Any])?["actions"] as? [[String:Any]] ?? [] }
                let fill = try #require(actions.first { $0["id"] as? String == "auto-fill-missing" })
                #expect(fill["title"] as? String == loc.t("补卡 (3)","Fill (3)"))
                #expect(fill["form"] == nil)
            }
            if name == "work-mini" {
                let panel = try #require(blocks.first { $0["id"] as? String == "quick-work" }?["panel"] as? [String:Any])
                let rows = try #require(panel["items"] as? [[String:Any]])
                #expect(rows.count == 1)
                #expect(rows.first?["id"] as? String == "month")
                #expect((rows.first?["action"] as? [String:Any])?["openInWindow"] as? Bool == true)
                #expect(!String(describing: doc).contains("work-pop-tabs"))
                #expect(!String(describing: doc).contains("Wi-Fi"))
            }
            if name == "work-wifi" {
                let panel = try #require(blocks.first?["panel"] as? [String:Any])
                let rows = try #require(panel["items"] as? [[String:Any]])
                #expect(rows.count == 1)
                #expect(rows.first?["isOn"] as? Bool == false)
                #expect((rows.first?["title"] as? String)?.contains("18:45") == true)
                #expect(!String(describing:doc).contains("toggle-pause"))
            }
            if name == "work-month" {
                let panel = try #require(blocks.last?["panel"] as? [String:Any])
                #expect((panel["columnTitles"] as? [String])?.count == 4)
                #expect(!String(describing:doc).contains("work-tab-advanced"))
            }
            if name == "work" {
                let panel = try #require(blocks[1]["panel"] as? [String:Any])
                let items = try #require(panel["items"] as? [[String:Any]])
                #expect(items.count == 112)
                #expect(items[109]["value"] as? String == "8h 24m")
                #expect(items.filter { $0["status"] != nil }.count == 3)
            }
        }
    }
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
        #expect(readings.last?["value"] as? String == "9.0")
        #expect(readings.last?["subtitle"] as? String == "已结算 1 天")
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
        #expect(!String(describing:mini).contains("Keystrokes today"))
        #expect(!String(describing:mini).contains("今日键盘敲击"))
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
    let active = try selectedDay(overnight)
    #expect(active["id"] as? String == "2026-12-14")
    #expect((active["subtitle"] as? String)?.contains("跨夜计时中") == true)
    #expect(active["value"] as? String == AttendanceTime.formatDuration(minutes:240))
    let next = try selectedDay(doc(late.addingTimeInterval(8 * 3600),mini:false,locale:.en))
    #expect(next["id"] as? String == "2026-12-15")
    try capture("work-overnight",overnight)
}
