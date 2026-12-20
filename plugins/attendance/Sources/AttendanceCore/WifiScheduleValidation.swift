import Foundation

/// Weekly validation has no dependence on the Mac's current SSID or this week's date.
/// Keep a paired morning event attached to the previous evening, even across Sunday.
extension WifiScheduleRule {
    private struct Slot {
        let time: Int
        let powerOn: Bool
    }

    private func occurrences(workdays:[Int], weekOffsets: ClosedRange<Int>) -> [[Slot]] {
        effectiveWeekdays(workdays:workdays).sorted().flatMap { weekday in
            weekOffsets.map { offset in
                let base = (weekday - 1 + offset * 7) * 1440
                var pair = [Slot]()
                if let offTimeMinutes { pair.append(Slot(time:base + offTimeMinutes,powerOn:false)) }
                if let onTimeMinutes { pair.append(Slot(time:base + onTimeMinutes + (isOvernight ? 1440 : 0),powerOn:true)) }
                return pair
            }
        }
    }

    func scope(_ office:[String]) -> Set<String> {
        networkName.map { [$0] } ?? Set(office)
    }

    func issue(among rules:[WifiScheduleRule], workdays:[Int], office:[String], locale l:AttendanceLocale) -> String? {
        guard enabled else { return nil }
        if !isOnOnly && scope(office).isEmpty { return l.t("请先选择工作网络","Choose a work network first") }
        guard offTimeMinutes != onTimeMinutes, !effectiveWeekdays(workdays:workdays).isEmpty,
              [offTimeMinutes,onTimeMinutes].compactMap({$0}).allSatisfy({ (0..<1440).contains($0) }) else {
            return l.t("请检查计划时间和日期","Check the schedule times and days")
        }
        let mine = occurrences(workdays:workdays,weekOffsets:0...0)
        func overlaps(_ block:[Slot], _ item:Slot, sameNetwork: Bool) -> Bool {
            block.count == 2 && block[0].time < item.time && item.time < block[1].time && (item.powerOn || sameNetwork)
        }
        for rule in rules where rule.enabled && rule.id != id {
            let intersects = !scope(office).isDisjoint(with:rule.scope(office))
            let others = rule.occurrences(workdays:workdays,weekOffsets:-1...1)
            for a in mine {
                for b in others {
                    for x in a {
                        for y in b {
                            if x.time == y.time {
                                let clock = ScheduleTime.formatClockMinutes(x.time % 1440)
                                if x.powerOn != y.powerOn {
                                    return l.t("\(clock) 已有相反的 Wi-Fi 操作","Another action at \(clock) does the opposite")
                                }
                                if x.powerOn || intersects {
                                    return l.t("\(clock) 已有相同的 Wi-Fi 计划","A schedule already exists at \(clock)")
                                }
                            }
                            if overlaps(a,y,sameNetwork:intersects) || overlaps(b,x,sameNetwork:intersects) {
                                return l.t("与已有的断网时段重叠","Overlaps a scheduled offline period")
                            }
                        }
                    }
                }
            }
        }
        return nil
    }
}
