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
