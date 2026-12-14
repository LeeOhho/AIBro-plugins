import Foundation
import Testing
@testable import AttendanceCore

@Test func calendarIsSundayFirstAndKeysDoNotRecoverPausedCounts() throws {
    var cal = Calendar(identifier:.gregorian)
    cal.timeZone = TimeZone(secondsFromGMT:0)!
    let now = cal.date(from:DateComponents(year:2026,month:12,day:12,hour:17,minute:36))!
    let store = AttendanceStore(calendar:cal)
    for i in 0..<112 where i%7 != 6 && i%7 != 0 && i != 9 {
        let date = cal.date(byAdding:.day,value:-i,to:now)!
        _ = try store.editDay(dateRaw:AttendanceTime.dateKey(for:date,calendar:cal),
                              clockInRaw:"09:12",clockOutRaw:"\(17+i%3):\(10+i%46)",now:now).get()
    }
    _ = store.punch(now:now.addingTimeInterval(-504*60))
    func read(_ n: UInt32, _ delta: Double) -> Int {
        store.recordKeyboardSample(.init(totalKeyUpCount:n,bootTimeSeconds:1),at:now.addingTimeInterval(delta))
    }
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
    #expect(days[111].0.isToday)
    _ = try store.addWifiRule(nameRaw:"",offTimeRaw:"18:45",onTimeRaw:"",dayScopeRaw:"workdays",
                              customWeekdaysRaw:"",enabled:true,now:now).get()
    _ = store.toggleWifiGlobalPaused(now:now)
    let office = AttendanceWifiScopeState(companySSIDs:["Studio Wi-Fi"],hardware:.unavailable)
    let summary = store.monthlySummary(for:YearMonth(date:now,calendar:cal),now:now)
    for loc in [AttendanceLocale.zhHans,.en] {
        for (name, page) in [("work",WorkPage.attendance),("work-mini",.attendance),("work-keyboard",.keyboard),("work-wifi",.wifi)] {
            let doc = AttendancePresenter.workDocument(summary,store:store,wifi:office,page:page,banner:nil,
                                                        compact:name == "work-mini",locale:loc,now:now)
            try capture(name+(loc == .en ? "-en" : ""),doc)
            let blocks = try #require(doc["blocks"] as? [[String:Any]])
            if name == "work-mini" {
                let panel = try #require(blocks.first { $0["id"] as? String == "quick-work" }?["panel"] as? [String:Any])
                let rows = try #require(panel["items"] as? [[String:Any]])
                #expect(rows.last?["isOn"] as? Bool == false)
                #expect(rows.last?["subtitle"] as? String == loc.t("全部规则已暂停","All rules paused"))
                #expect(rows.first { $0["id"] as? String == "month" }?["value"] as? String == AttendanceTime.formatDuration(minutes:summary.totalWorkMinutes))
                #expect(rows.contains { $0["id"] as? String == "keys" } == (store.countsKeys && summary.today.keystrokes != nil))
                #expect(rows.contains { $0["id"] as? String == "screen" } == ((summary.today.screen?.totalSeconds ?? 0) > 0))
            }
            if name == "work-wifi" {
                let panel = try #require(blocks.first?["panel"] as? [String:Any])
                let rows = try #require(panel["items"] as? [[String:Any]])
                #expect(rows.count == 3)
                #expect(rows[0]["isOn"] as? Bool == false)
                #expect((rows[2]["value"] as? String)?.contains("18:45") == true)
            }
            if name == "work" {
                let panel = try #require(blocks[1]["panel"] as? [String:Any])
                let items = try #require(panel["items"] as? [[String:Any]])
                #expect(items.count == 112)
                #expect(items.last?["value"] as? String == "8h 24m")
            }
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
        #expect(readings.last?["value"] as? String == "9.0")
        #expect(readings.last?["subtitle"] as? String == "已结算 1 天")
        if mini {
            #expect(blocks.first?["id"] as? String == "work-pop-tabs")
        }
    }
    _ = store.punch(now:now)
    let later = now.addingTimeInterval(60)
    store.setKeyCounting(false)
    for l in [AttendanceLocale.zhHans,.en] {
        let suffix = l == .en ? "-en" : ""
        let latest = doc(later,mini:false,locale:l)
        let mini = doc(later,mini:true,locale:l)
        #expect(String(describing:mini).contains(l.t("末卡 10:00","Last 10:00")))
        #expect(String(describing:mini).contains(l.t("首卡 09:00","First 09:00")))
        #expect(String(describing:mini).contains(l.t("更新末卡","Update last punch")))
        #expect(!String(describing:mini).contains("Keystrokes today"))
        #expect(!String(describing:mini).contains("今日键盘敲击"))
        #expect(String(describing:mini).contains("last-punch"))
        #expect(String(describing:latest).contains(l.t("尚未到这一天","Upcoming day")))
        let paused = doc(later,mini:false,locale:l,page:.keyboard)
        #expect(!String(describing:paused).contains("histogram"))
        #expect(String(describing:paused).contains(l.t("计数已暂停","Counting paused")))
        try capture("work-recorded"+suffix,latest)
        try capture("work-recorded-mini"+suffix,mini)
        try capture("work-paused"+suffix,paused)
    }
    let late = calendar.date(from:DateComponents(year:2026,month:12,day:14,hour:21))!
    _ = store.punch(now:late)
    let overnight = doc(late.addingTimeInterval(14400),mini:false,locale:.zhHans)
    #expect(String(describing:overnight).contains("跨夜打卡"))
    #expect(String(describing:overnight).contains("05:00"))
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
