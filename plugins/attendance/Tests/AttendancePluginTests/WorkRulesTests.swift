import Foundation
import Testing
@testable import AttendanceCore

private struct December {
    let calendar: Calendar
    let store: AttendanceStore
    init() {
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT:0)!
        self.calendar = calendar
        store = AttendanceStore(calendar:calendar)
        store.setInstalledDateKey("2026-12-07")
    }
    func at(_ day:Int, _ hour:Int = 9, _ minute:Int = 0) -> Date {
        calendar.date(from:DateComponents(year:2026,month:12,day:day,hour:hour,minute:minute))!
    }
    func on(_ day:Int, _ start:Int, _ end:Int) -> ScreenOnInterval {
        ScreenOnInterval(start:at(day,start).timeIntervalSince1970, end:at(day,end).timeIntervalSince1970)
    }
    func summary(_ now:Date) -> MonthlyAttendanceSummary {
        store.monthlySummary(for:YearMonth(date:now,calendar:calendar),now:now)
    }
}

@Test func adjacentShiftsNeverDoubleCountAcrossEditFillOrUndo() throws {
    let f = December(), now = f.at(19)
    let store = f.store
    _ = try store.editDay(dateRaw:"2026-12-14",clockInRaw:"22:00",clockOutRaw:"27:00",now:now).get()
    _ = store.mergeBackfillIntervals([f.on(15,2,12)],through:now)
    #expect(f.summary(now).fillableMissingDaysCount == 0)
    let result = store.autoFillMissingFromScreen(in:YearMonth(date:now,calendar:f.calendar),now:now)
    #expect(result.filledDays == 0)
    let blocked = store.editDay(dateRaw:"2026-12-15",clockInRaw:"02:59",clockOutRaw:"12:00",now:now)
    guard case .failure(let failure) = blocked else {
        Issue.record("Accepted an overlapping shift"); return
    }
    #expect(failure.localizedMessage(locale:.zhHans).contains("2026-12-14"))
    _ = try store.editDay(dateRaw:"2026-12-15",clockInRaw:"03:00",clockOutRaw:"12:00",now:now).get()
    let clear = store.changeRecords {
        store.editDay(dateRaw:"2026-12-14",clockInRaw:"",clockOutRaw:"",clearRecord:true,now:now)
    }
    let change = try #require(clear?.1)
    _ = try store.editDay(dateRaw:"2026-12-15",clockInRaw:"01:00",clockOutRaw:"11:00",now:now).get()
    #expect(!store.undo(change))
    #expect(store.records["2026-12-14"] == nil)
    #expect(f.summary(now).totalWorkMinutes == 600)
}

@Test func recordedFactsDoNotLeakFromTomorrowIntoAnEarlierReport() throws {
    let f = December(), now = f.at(19)
    _ = try f.store.editDay(dateRaw:"2026-12-18",clockInRaw:"09:50",clockOutRaw:"23:51",now:now).get()
    _ = f.store.setKeyCounting(true)
    _ = f.store.recordKeyboardSample(.init(totalKeyUpCount:10,bootTimeSeconds:1),at:f.at(18))
    _ = f.store.recordKeyboardSample(.init(totalKeyUpCount:80,bootTimeSeconds:1),at:f.at(18,9,1))
    #expect(f.summary(now).totalKeystrokes == 70)
    let past = f.summary(f.at(17))
    #expect(past.totalKeystrokes == 0 && past.keystrokeDays == 0)
    #expect(past.completedDays == 0 && past.totalWorkMinutes == 0)
}

@Test func officeNetworkNamesAreExactAndChangingTheScopePausesOnlyLinkedDisconnects() throws {
    let f = December(), now = f.at(19)
    let names = AttendanceWifiSSIDMatcher.distinctNames(["Studio","studio","Studio",""])
    #expect(names == ["Studio","studio"])
    #expect(!AttendanceWifiSSIDMatcher.contains(ssid:"STUDIO",in:names))
    #expect(f.store.saveOfficeNetworks(["Studio"],now:f.at(7)))
    var fixed = WifiScheduleRule(name:"",offTimeMinutes:885,onTimeMinutes:nil)
    fixed.networkName = "Remote"
    let rules = [WifiScheduleRule(name:"",offTimeMinutes:930,onTimeMinutes:nil),fixed,
                 WifiScheduleRule(name:"",offTimeMinutes:nil,onTimeMinutes:320)]
    #expect(f.store.updatePlans { $0 = rules; return true })
    #expect(f.store.saveOfficeNetworks(["Other"],now:now))
    #expect(f.store.wifiSchedule.rules.map(\.enabled) == [false,true,true])
    #expect(f.store.saveOfficeNetworks([],now:now))
    #expect(f.store.wifiSchedule.rules.map(\.enabled) == [false,true,true])
}


@Test func previouslyObservedDaysSurviveChangesOfOfficeScopeAcrossRestart() throws {
    let f = December(), store = f.store
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:directory) }
    try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
    _ = store.configure(dataDirectory:directory.path,now:f.at(7))
    _ = store.mergeBackfillIntervals([f.on(7,9,16),f.on(8,11,12)],through:f.at(8,14))
    #expect(store.saveOfficeNetworks(["Studio"],now:f.at(8,15)))
    #expect(store.dailyScreenSummary(for:"2026-12-08",now:f.at(8,16)) == nil)
    for i in 0...25 {
        _ = store.recordLiveScreenSample(isScreenOn:true,wifiSSID:"Studio",at:f.at(9,10,i))
    }
    _ = store.mergeBackfillIntervals([f.on(9,8,20)],through:f.at(9,21))
    #expect(store.saveOfficeNetworks(["Remote"],now:f.at(10)))
    #expect(store.saveOfficeNetworks([],now:f.at(11)))
    let loaded = AttendanceStore(calendar:f.calendar)
    _ = loaded.configure(dataDirectory:directory.path,now:f.at(11))
    #expect(loaded.dailyScreenSummary(for:"2026-12-07",now:f.at(11))?.totalMinutes == 420)
    #expect(loaded.dailyScreenSummary(for:"2026-12-08",now:f.at(11)) == nil)
    #expect(loaded.dailyScreenSummary(for:"2026-12-09",now:f.at(11))?.totalMinutes == 25)
    #expect(loaded.monthlySummary(for:YearMonth(date:f.at(11),calendar:f.calendar),now:f.at(11)).fillableMissingDaysCount == 2)
}

@Test func crossDayAtEightFortyFiveProtectsBothOrdersAndAllowsExactBoundary() throws {
    let f = December(), now = f.at(19,12)
    for reverse in [false,true] {
        let store = AttendanceStore(calendar:f.calendar)
        let first = { try store.editDay(dateRaw:"2026-12-18",clockInRaw:"22:00",clockOutRaw:"次日 08:45",now:now).get() }
        let second = { try store.editDay(dateRaw:"2026-12-19",clockInRaw:"08:00",clockOutRaw:"09:30",now:now).get() }
        _ = try reverse ? second() : first()
        #expect(throws:AttendanceEditError.self) { _ = try reverse ? first() : second() }
        _ = try store.editDay(dateRaw:"2026-12-19",clockInRaw:"08:45",clockOutRaw:"09:30",now:now).get()
        if reverse { _ = try first() }
        let summary = store.monthlySummary(for:YearMonth(date:now,calendar:f.calendar),now:now)
        #expect(summary.totalWorkMinutes == 690)
        #expect(!store.canPunch(at:now))
    }
    #expect(AttendanceTime.parseTimeMinutes("9223372036854775807:00",allowOvernight:true) == nil)
}


@Test func wifiConflictUsesActualWeekdaysNetworksRestoresAndWrapAround() {
    func rule(_ name:String?, _ off:Int?, _ back:Int?, _ days:[Int]) -> WifiScheduleRule {
        var v = WifiScheduleRule(name:"",offTimeMinutes:off,onTimeMinutes:back,dayScope:.custom,customWeekdays:days)
        v.networkName = name
        return v
    }
    let sun = rule("Studio",1_350,495,[7])
    let morning = rule("Studio",450,nil,[1])
    let others = [sun]
    func message(_ value:WifiScheduleRule) -> String? {
        value.issue(among:others,workdays:[1,2,3,4,5],office:["Studio"],locale:.zhHans)
    }
    #expect(message(morning) == "与已有的断网时段重叠")
    #expect(message(rule("studio",450,nil,[1])) == nil)
    #expect(message(rule("studio",495,nil,[1]))?.contains("相反") == true)
    #expect(message(rule(nil,nil,495,[1]))?.contains("相同") == true)
    #expect(message(rule(nil,nil,450,[1]))?.contains("重叠") == true)
    #expect(message(rule("Studio",450,nil,[2])) == nil)
    #expect(message(rule(nil,1_350,nil,[7]))?.contains("相同") == true)
    #expect(message(rule("Studio",1_350,nil,[1])) == nil)
    #expect(message(sun) == nil)
    var paused = morning
    paused.enabled = false
    #expect(message(paused) == nil)
    #expect(rule(nil,300,nil,[1]).issue(among:[],workdays:[1],office:[],locale:.en) != nil)
    #expect(rule(nil,nil,300,[1]).issue(among:[],workdays:[1],office:[],locale:.en) == nil)
}


@Test func shortMonthKeepsIndependentKeystrokeAndShiftDenominatorsAcrossFill() throws {
    let f = December(), now = f.at(19,23), store = f.store
    typealias Wire = [String:Any]
    // Anonymous arithmetic fixture. Nine positive shifts and thirteen active input days.
    _ = store.setKeyCounting(true)
    var count:UInt32 = 1
    _ = store.recordKeyboardSample(.init(totalKeyUpCount:count,bootTimeSeconds:1),at:f.at(7,7))
    for day in 7...19 {
        let key = AttendanceTime.dateKey(for:f.at(day),calendar:f.calendar)
        if day <= 15 {
            _ = try store.editDay(dateRaw:key,clockInRaw:"08:00",clockOutRaw:day == 15 ? "19:09" : "19:20",now:now).get()
        } else if day == 18 {
            _ = try store.editDay(dateRaw:key,clockInRaw:"09:50",clockOutRaw:"",now:now).get()
        }
        count += day == 19 ? 70 : day == 18 ? 101 : day == 17 ? 2013 : 1000
        _ = store.recordKeyboardSample(.init(totalKeyUpCount:count,bootTimeSeconds:1),at:f.at(day,12))
    }
    let span = ScreenOnInterval(start:f.at(18,9,20).timeIntervalSince1970,end:f.at(18,23,51).timeIntervalSince1970)
    _ = store.mergeBackfillIntervals([span, f.on(19,11,15)],through:now)
    func panels(_ compact:Bool, _ locale:AttendanceLocale = .zhHans) throws -> [Wire] {
        let doc = AttendancePresenter.workDocument(f.summary(now),store:store,wifi:.unrestricted,page:.attendance,
            banner:nil,compact:compact,locale:locale,now:now,monthlyGrid:true)
        guard let blocks = doc["blocks"] as? [Wire] else { throw AttendanceEditError.couldNotSave }
        return blocks.compactMap { $0["panel"] as? Wire }
    }
    let work = try panels(false)
    #expect(work.count == 2)
    let choices = try #require(work[0]["choices"] as? [Wire])
    #expect(choices.compactMap { $0["title"] as? String } == ["考勤","Wi-Fi"])
    let month = try #require(work.last)
    let rows = try #require(month["items"] as? [Wire])
    #expect(rows.count == 14 && rows.first?["action"] == nil)
    #expect(rows[12]["status"] as? String == "可补卡")
    #expect(rows[12]["detail"] as? String == "101")
    #expect(rows[12]["progress"] == nil)
    #expect(rows[13]["detail"] as? String == "70")
    #expect(rows[13]["selected"] as? Bool == true)
    let stats = try #require(month["summary"] as? [Wire])
    #expect(stats.compactMap { $0["value"] as? String } == ["9 天","101h 49m","11.3 h","12,184 次","937 次"])
    #expect(stats.last?["title"] as? String == "日均敲击 · 13 天")
    let actions = try #require(month["actions"] as? [Wire])
    #expect(actions.compactMap { $0["title"] as? String } == ["补卡 (1)"])
    let mini = try panels(true)
    let quick = try #require(mini.last?["items"] as? [Wire])
    #expect(quick.first?["value"] as? String == "101h 49m")
    #expect(!String(describing:mini).contains("plan-toggle"))
    let (_,saved) = try #require(store.changeRecords { store.autoFillMissingFromScreen(in:f.summary(now).month,now:now) })
    let done = try panels(false)
    let newStats = try #require(done.last?["summary"] as? [Wire])
    #expect(newStats.compactMap { $0["value"] as? String } == ["10 天","115h 50m","11.6 h","12,184 次","937 次"])
    #expect(done.last?["actions"] == nil)
    let newQuick = try #require(try panels(true,.en).last?["items"] as? [Wire])
    #expect(newQuick.first?["value"] as? String == "115h 50m")
    #expect(store.undo(try #require(saved)))
    #expect(f.summary(now).fillableMissingDaysCount == 1)
    _ = store.setKeyCounting(false)
    let paused = try panels(false)
    let savedStats = try #require(paused.last?["summary"] as? [Wire])
    #expect(savedStats.compactMap { $0["value"] as? String } == stats.compactMap { $0["value"] as? String })
    let history = try #require(paused.last?["items"] as? [Wire])
    #expect(history.compactMap { $0["detail"] as? String } == rows.compactMap { $0["detail"] as? String })
    #expect(f.summary(now).totalKeystrokes == 12_184)
}

@Test func reloadRestoresOnlyMeasuredHoursAndPreservesTheRealPeak() throws {
    typealias Row = [String:Any]
    let f = December()
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at:dir) }
    func reopen(_ now:Date) -> AttendanceStore {
        let store = AttendanceStore(calendar:f.calendar)
        store.configure(dataDirectory:dir.path,now:now)
        return store
    }
    let day = "2026-12-19"
    let a = reopen(f.at(19,11))
    _ = a.setKeyCounting(true)
    _ = a.recordKeyboardSample(.init(totalKeyUpCount:100,bootTimeSeconds:1),at:f.at(19,11))
    _ = a.recordKeyboardSample(.init(totalKeyUpCount:400,bootTimeSeconds:1),at:f.at(19,11,1))
    try #require(a.saveNow())
    let b = reopen(f.at(19,15))
    _ = b.recordKeyboardSample(.init(totalKeyUpCount:400,bootTimeSeconds:1),at:f.at(19,15))
    _ = b.recordKeyboardSample(.init(totalKeyUpCount:410,bootTimeSeconds:1),at:f.at(19,15,1))
    let now = f.at(19,15,2)
    func peak(_ store:AttendanceStore, mini:Bool) -> String? {
        let summary = store.monthlySummary(for:YearMonth(date:now,calendar:f.calendar),now:now)
        let doc = AttendancePresenter.workDocument(summary,store:store,wifi:.unrestricted,page:.attendance,
            banner:nil,compact:mini,locale:.zhHans,now:now,monthlyGrid:true)
        guard let blocks = doc["blocks"] as? [Row] else {
            Issue.record("Missing work document blocks")
            return nil
        }
        return blocks.first { $0["id"] as? String == "hourly-keys" }?["subtitle"] as? String
    }
    #expect(b.dailyKeystrokes[day] == 310)
    #expect(b.hours(on:day)[11] == 300)
    #expect(b.hours(on:day)[15] == 10)
    #expect(b.hours(on:day)[12] == nil)
    for mini in [true,false] { #expect(peak(b,mini:mini) == "峰值 11:00 · 300 次") }
    try #require(b.saveNow())
    let c = reopen(f.at(19,15,3))
    // An interval across launches cannot be assigned to the most recent hour.
    _ = c.recordKeyboardSample(.init(totalKeyUpCount:780,bootTimeSeconds:1),at:f.at(19,15,3))
    #expect(c.dailyKeystrokes[day] == 680)
    #expect(c.hours(on:day)[15] == 10)
    for mini in [true,false] { #expect(peak(c,mini:mini) == nil) }
    _ = c.recordKeyboardSample(.init(totalKeyUpCount:800,bootTimeSeconds:1),at:f.at(20,9))
    #expect(c.hours(on:"2026-12-20").allSatisfy { $0 == nil })
}
