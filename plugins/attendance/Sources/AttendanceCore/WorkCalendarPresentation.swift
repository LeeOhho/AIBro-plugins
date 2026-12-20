import Foundation

extension AttendancePresenter {
    private static func countingButton(_ store:AttendanceStore, locale l:AttendanceLocale) -> Wire {
        let title = store.countsKeys ? l.t("停止计数","Stop counting") : l.t("开启计数","Start counting")
        var action:Wire = ["id":"work-count-keys","title":title,"style":"quiet","payload":["enabled":!store.countsKeys]]
        if !store.hasCounted {
            action["form"] = [
                "title":l.t("开启敲击计数？","Count keystrokes?"),
                "subtitle":l.t("只统计敲击次数，不记录按键内容。","Only counts are saved. What you type stays private."),
                "submitTitle":l.t("开启","Start counting"),"fields":[Wire]()
            ] as Wire
        }
        return action
    }

    private static func monthStats(_ month:MonthlyAttendanceSummary, locale l:AttendanceLocale) -> [Wire] {
        var result = [Wire]()
        if let average = month.averageWorkMinutes, month.completedDays > 0 {
            let count = month.completedDays
            result += [
                ["id":"settled","title":l.t("已结算","Settled"),"value":l.t("\(count) 天",count == 1 ? "1 day" : "\(count) days")],
                ["id":"total","title":l.t("总工时","Total hours"),"value":AttendanceTime.formatDuration(minutes:month.totalWorkMinutes)],
                ["id":"average","title":l.t("日均工时","Hours/day"),"value":String(format:"%.1f h",average/60)]
            ]
        }
        if month.chartDays.contains(where:{ $0.keystrokes != nil }) {
            let days = month.keystrokeDays
            result.append(["id":"keys","title":l.t("累计敲击","Keystrokes"),
                           "value":AttendanceTime.formatCount(month.totalKeystrokes)+l.t(" 次","")])
            if days > 0 {
                let average = Int((Double(month.totalKeystrokes) / Double(days)).rounded())
                result.append(["id":"daily-keys","title":l.t("日均敲击 · \(days) 天",days == 1 ? "Keys · 1 day" : "Avg · \(days) days"),
                               "value":AttendanceTime.formatCount(average)+l.t(" 次","")])
            }
        }
        return result
    }

    static func calendarDocument(_ summary:MonthlyAttendanceSummary,store:AttendanceStore,wifi:AttendanceWifiScopeState,
                                 banner:StatusBanner?,compact:Bool,locale l:AttendanceLocale,now:Date) -> Wire {
        let t = l.t, calendar = store.calendar
        let today = summary.today, night = summary.activeOvernight
        let record = night?.record ?? today.record
        let minutes = night?.liveWorkMinutes ?? today.effectiveWorkMinutes
        let working = today.isWorking || night != nil
        let fill = fillAction(month:summary.month,count:summary.fillableMissingDaysCount,locale:l)
        let toggle = countingButton(store,locale:l)
        var blocks = [Wire]()
        func add(_ layout:String,_ id:String,_ rows:[Wire],title:String? = nil,actions:[Wire] = [],extra:Wire = [:]) {
            var panel = extra
            panel["layout"] = layout
            panel["items"] = rows
            panel["title"] = title
            if !actions.isEmpty { panel["actions"] = actions }
            if blocks.isEmpty && !compact {
                panel["choices"] = [["id":"work-tab-attendance","title":t("考勤","Attendance"),"style":"primary"],
                                    ["id":"work-tab-wifi","title":"Wi-Fi","style":"quiet"]]
            }
            blocks.append(["type":"instrument","id":id,"panel":panel])
        }
        var live:Wire = ["id":"today","title":night == nil ? t("今日工时","Hours today") : t("本次工时","This shift"),
                         "value":minutes.map { AttendanceTime.formatDuration(minutes:$0) } ?? t("未打卡","Not clocked in"),
                         "subtitle":AttendanceTime.formatDayLabel(now,locale:l,calendar:calendar)]
        if let start = record?.clockInMinutes {
            let stamp = AttendanceTime.formatClockMinutes(start,locale:l)
            if let record, record.clockOutMinutes != nil {
                live["subtitle"] = punchRangeText(record,locale:l)
                if today.conflict != nil { live["value"] = t("时间冲突","Overlap") }
            } else {
                live["subtitle"] = (night == nil ? t("首卡 ","First ") : t("昨日 ","Yesterday ")) + stamp
                live["status"] = t("计时中","Live")
                live["tone"] = "success"
            }
        } else if let stop = record?.clockOutMinutes {
            live["value"] = t("缺上班","Missing start")
            live["subtitle"] = t("末卡 ","Out ") + AttendanceTime.formatClockMinutes(stop,locale:l)
        }
        var timeActions = [Wire]()
        if compact, let fill { timeActions.append(fill) }
        if record?.clockOutMinutes == nil {
            let title = working ? t("下班打卡","Clock out") : store.canFill(today,now:now) ? t("现在打卡","Clock in now") : t("上班打卡","Clock in")
            timeActions.append(["id":"punch","title":title,"style":"primary","systemImage":"clock","enabled":store.canPunch(at:now),
                                "payload":["date":night?.dateKey ?? today.dateKey,"clockOut":working]])
        }
        var daily = dailyActivity(summary,store:store,wifi:wifi,locale:l).items
        if let sample = today.screen, sample.totalSeconds > 0 {
            let first = AttendanceTime.formatClockDate(sample.firstOnDate,calendar:calendar)
            let last = AttendanceTime.formatClockDate(sample.lastOnDate,calendar:calendar)
            daily[1]["subtitle"] = (sample.hasFreshStartOnDay ? t("首亮 ","") : t("延续 ","Continued ")) + t("\(first) · 末 \(last)","\(first) – \(last)")
            if wifi.isRestricted, case .notMatched = wifi.matchStatus {
                daily[1]["title"] = t("公司 Wi-Fi 统计","Office Wi-Fi")
            }
        }
        if compact {
            let recent = store.workCalendar(now:now,compact:true).compactMap { $0.0.completedWorkMinutes }
            var readings = [live]
            if !recent.isEmpty {
                let average = Double(recent.reduce(0,+)) / Double(recent.count) / 60
                readings.append(["id":"avg","title":t("近 30 天 · 日均","30-day average"),"value":String(format:"%.1f",average),"unit":"h",
                                 "subtitle":t("已结算 \(recent.count) 天",recent.count == 1 ? "1 settled day" : "\(recent.count) settled days")])
            }
            add("readings","time",readings,actions:timeActions)
            add("readings","today-activity",daily,actions:store.countsKeys ? [] : [toggle])
        } else {
            daily[0]["action"] = toggle
            if store.countsKeys {
                daily[0]["subtitle"] = toggle["title"]
            } else {
                daily[0]["value"] = toggle["title"]
                daily[0]["subtitle"] = nil
            }
            add("readings","time",[live]+daily,actions:timeActions)
        }
        if var hourly = hourlyActivity(on:today.dateKey,store:store,locale:l) {
            let counts = store.hours(on:today.dateKey)
            if store.hasCompleteHours(on:today.dateKey), let peak = counts.compactMap({$0}).max(), let i = counts.firstIndex(of:peak) {
                let time = String(format:"%02d:00",i)
                hourly["subtitle"] = t("峰值 \(time) · \(AttendanceTime.formatCount(peak)) 次","Peak \(time) · \(AttendanceTime.formatCount(peak))")
            }
            blocks.append(hourly)
        }
        if compact {
            var links = [Wire]()
            if let plan = wifiOverview(store:store,wifi:wifi,locale:l,now:now) { links.append(plan) }
            let count = summary.completedDays
            if count > 0 {
                links.append(["id":"month","title":t("本月已结算","Settled this month"),"systemImage":"calendar",
                              "subtitle":t("\(count) 天",count == 1 ? "1 day" : "\(count) days"),
                              "value":AttendanceTime.formatDuration(minutes:summary.totalWorkMinutes),
                              "action":["id":"show-current-month","title":t("考勤","Attendance"),"style":"quiet","openInWindow":true]])
            }
            if !links.isEmpty { add("rows","quick-work",links) }
            if let recent = recentWork(summary,store:store,locale:l,now:now) { blocks.append(recent) }
        } else {
            let firstKey = store.firstCalendarKey ?? today.dateKey
            let month = summary.month
            var navigation = [Wire]()
            if String(firstKey.prefix(7)) < month.id {
                navigation.append(["id":"prev-month","title":t("上个月","Previous month"),"style":"quiet","systemImage":"chevron.left"])
            }
            if !summary.isCurrentMonth {
                navigation.append(["id":"next-month","title":t("下个月","Next month"),"style":"quiet","systemImage":"chevron.right"])
            }
            if let fill { navigation.append(fill) }
            let available = summary.chartDays.filter { $0.dateKey >= firstKey }
            var cells = [Wire]()
            if let start = available.first?.date {
                for i in 0..<(calendar.component(.weekday,from:start)-1) { cells.append(["id":"before-\(i)","title":""]) }
            }
            for day in available {
                cells.append(calendarCell(day,store:store,night:night,locale:l,now:now,small:false))
            }
            while cells.count % 7 != 0 { cells.append(["id":"after-\(cells.count)","title":""]) }
            if !cells.isEmpty {
                let title = t("\(month.year) 年 \(month.month) 月",month.displayTitle(locale:l))
                add("month","attendance-month",cells,title:title,actions:navigation,
                    extra:["summary":monthStats(summary,locale:l)])
            }
            if String(firstKey.prefix(7)) < String(today.dateKey.prefix(7)) {
                let weeks = store.workCalendar(now:now,compact:false)
                let history: [Wire] = weeks.map { day,_ in
                    let badge = String(day.dateKey.suffix(5)).replacingOccurrences(of:"-",with:"/")
                    if day.dateKey < firstKey || day.dateKey > today.dateKey { return ["id":day.dateKey,"title":"","badge":badge] }
                    var item = calendarCell(day,store:store,night:night,locale:l,now:now,small:true)
                    item["badge"] = badge
                    return item
                }
                if history.count == 112 {
                    let first = history.first { $0["action"] != nil }?["badge"] as? String ?? ""
                    let last = history.last { $0["action"] != nil }?["badge"] as? String ?? ""
                    add("calendar","attendance-grid",history,title:t("16 周出勤节律","16 weeks of attendance"),
                        extra:["subtitle":first+" – "+last,"columnTitles":["<4h","4h+","6h+","8h+","10h+"]])
                }
            }
        }
        if let banner, !compact || banner.actionID == "undo-auto-fill" || banner.actionID == "undo-record" || banner.tone == "warning" {
            blocks.append(["type":"callout","id":"notice","title":banner.title,"message":banner.message,"tone":banner.tone,
                           "action":["id":banner.actionID ?? "dismiss-banner","title":banner.actionTitle ?? t("知道了","Dismiss"),"style":"quiet"]])
        }
        var doc:Wire = ["title":pluginDisplayName(locale:l),"blocks":blocks,"refreshedAt":formatISO8601(now)]
        if compact { doc["alignPageOnOpen"] = true }
        return doc
    }

    private static func calendarCell(_ day:DayAttendanceSnapshot,store:AttendanceStore,night:OvernightShiftSnapshot?,
                                     locale l:AttendanceLocale,now:Date,small:Bool) -> Wire {
        let t = l.t, calendar = store.calendar
        let label = AttendanceTime.formatDayLabel(day.date,locale:l,calendar:calendar)
        var item:Wire = ["id":day.dateKey,"title":label,"badge":String(calendar.component(.day,from:day.date)),
                         "selected":day.isToday,"action":dayEditor(day,l)]
        if let count = day.keystrokes {
            item["detail"] = AttendanceTime.formatCount(count)
            item["systemImage"] = "keyboard"
        }
        if let record = day.record {
            if record.clockInMinutes != nil && record.clockOutMinutes != nil {
                item["subtitle"] = punchRangeText(record,locale:l)
            } else if let start = record.clockInMinutes {
                item["subtitle"] = t("上班 ","In ") + AttendanceTime.formatClockMinutes(start,locale:l)
            } else if let end = record.clockOutMinutes {
                item["subtitle"] = t("下班 ","Out ") + AttendanceTime.formatClockMinutes(end,locale:l)
            }
        }
        if day.conflict != nil {
            item["status"] = t("时间冲突","Overlap")
            item["tone"] = "warning"
        } else if let minutes = day.completedWorkMinutes {
            let index = [240,360,480,600].filter { minutes >= $0 }.count
            item["value"] = AttendanceTime.formatDuration(minutes:minutes)
            item["progress"] = Double(index+1)/5
        } else if day.isWorking || night?.dateKey == day.dateKey {
            let minutes = day.liveWorkMinutes ?? night?.liveWorkMinutes ?? 0
            item["status"] = t("计时中","Live")
            item["value"] = AttendanceTime.formatDuration(minutes:minutes)
        } else if store.canFill(day,now:now) {
            item["status"] = small ? "+" : t("可补卡","Can fill")
            item["tone"] = "warning"
        } else if day.record?.clockInMinutes != nil { item["status"] = t("缺下班","No out") }
        else if day.record?.clockOutMinutes != nil { item["status"] = t("缺上班","No in") }
        else if day.isToday { item["status"] = t("未打卡","No punch") }
        return item
    }
}
