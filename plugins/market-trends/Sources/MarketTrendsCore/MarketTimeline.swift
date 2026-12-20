import Foundation

extension PersistedMarketState {
    func observations(_ id: String, _ range: MarketRange) -> MarketTrendSeries? {
        guard let series = cachedTrends[Self.trendKey(instrumentID: id, range: range)],
              series.instrumentID == id, series.range == range,
              !series.prices.isEmpty, series.prices.allSatisfy({ $0 > 0 && $0 < 1e24 }) else { return nil }
        // Version 1.4 shifted AU0 to match a spot quote and rewrote the last daily XAU close.
        // Keep old files intact. Only use those slots after an exact-symbol feed replaces them.
        if series.source == "sina" && (id == "au9999" || (id == "xau" && range != .intraday)) { return nil }
        return series
    }

    var availableRanges: [MarketRange] {
        let rows = visibleCharts
        return MarketRange.allCases.filter { range in
            range == .intraday || rows.contains { item in
                guard let series = observations(item.id, range), series.prices.count > 1,
                      let labels = series.sampleLabels, let first = labels.first, let last = labels.last,
                      let start = MarketClock(first)?.day, let end = MarketClock(last)?.day else { return false }
                return end > start
            }
        }
    }

    var visibleRange: MarketRange {
        selectedRange == .intraday || availableRanges.contains(selectedRange) ? selectedRange : .intraday
    }
}

/// Keep exchange wall-clock labels in their own frame. Rendering must never retime them to the Mac.
private struct MarketClock {
    let day: Int?
    let minute: Int?
    let dateText: String?
    let clockText: String?

    init?(_ label: String) {
        let parts = label.split(whereSeparator: { $0 == " " || $0 == "T" })
        guard (1...2).contains(parts.count), let part = parts.first else { return nil }
        var time = parts.last
        if parts.count == 2 || part.count >= 8 && !part.contains(":") {
            let date = part.filter { $0 != "-" && $0 != "/" }
            guard date.count == 8, let year = Int(date.prefix(4)), let month = Int(date.dropFirst(4).prefix(2)),
                  let number = Int(date.suffix(2)), (1900...2200).contains(year), (1...12).contains(month),
                  (1...31).contains(number) else { return nil }
            let components = DateComponents(calendar:Self.calendar,year:year,month:month,day:number)
            guard components.isValidDate, let value = components.date else { return nil }
            day = Int(value.timeIntervalSince1970/86400)
            dateText = String(format:"%02d/%02d",month,number)
            if parts.count == 1 { time = nil }
        } else {
            day = nil
            dateText = nil
        }
        if let time {
            let fields = time.split(separator:":",omittingEmptySubsequences:false)
            let hh: Int?, mm: Int?
            if fields.count == 1 && time.count == 4 {
                hh = Int(time.prefix(2))
                mm = Int(time.suffix(2))
            } else {
                guard fields.count == 2 || fields.count == 3, fields[1].count == 2,
                      fields.count != 3 || (0...59).contains(Int(fields[2]) ?? -1) else { return nil }
                hh = Int(fields[0])
                mm = Int(fields[1])
            }
            guard let hour = hh, let minutes = mm, (0..<24).contains(hour), (0..<60).contains(minutes) else { return nil }
            minute = hour*60+minutes
            clockText = String(format:"%02d:%02d",hour,minutes)
        } else {
            minute = nil
            clockText = nil
        }
    }

    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()
}

struct MarketTimeline {
    struct Point {
        let label: String
        let axis: String
        let amount: Double
        let position: Double
        let breakBefore: Bool
    }
    let points: [Point]
    let base: Double?

    init?(_ series: MarketTrendSeries, market: MarketKind, limit: Int) {
        guard let labels = series.sampleLabels, !labels.isEmpty, labels.count == series.prices.count else { return nil }
        let intraday = series.range == .intraday
        var clocks: [MarketClock] = []
        var times: [Int] = []
        var midnight = 0
        for label in labels {
            guard let clock = MarketClock(label), intraday ? clock.minute != nil : clock.day != nil else { return nil }
            if let previous = clocks.last {
                guard (previous.day == nil) == (clock.day == nil),
                      (previous.minute == nil) == (clock.minute == nil) else { return nil }
                if clock.day == nil, let before = previous.minute, let current = clock.minute, current < before {
                    guard midnight == 0, before - current > 720 else { return nil }
                    midnight = 1440
                }
            }
            let time = (clock.day ?? 0)*1440 + (clock.minute ?? 0) + midnight
            if let last = times.last, time <= last { return nil }
            times.append(time)
            clocks.append(clock)
        }
        let start = times[0], duration = times[times.count-1]-start
        if !intraday && clocks.first?.day == clocks.last?.day { return nil }
        var breaks = Set<Int>()
        if times.count > 1 {
            let steps = zip(times.dropFirst(),times).map(-).sorted()
            let step = steps[(steps.count-1)/2]
            for k in 1..<times.count {
                let afterLunch = (market == .cnIndex || market == .hkIndex || market == .cnStock || market == .hkStock)
                    && clocks[k].minute == 780 && (clocks[k-1].minute ?? 780) <= 720
                if afterLunch || times[k]-times[k-1] > max(step*2,step+1) { breaks.insert(k) }
            }
        }
        let prices = series.prices
        let indices = Self.reduce(prices, breaks:breaks, limit:limit)
        var samples: [Point] = []
        var last = 0
        for k in indices {
            let clock = clocks[k]
            guard let axis = intraday ? clock.clockText : clock.dateText else { return nil }
            let label = intraday ? axis : [clock.dateText,clock.clockText].compactMap { $0 }.joined(separator:" ")
            samples.append(Point(label:label,axis:axis,amount:prices[k],
                                 position:duration == 0 ? 0.5 : Double(times[k]-start)/Double(duration),
                                 breakBefore:((last+1)..<(k+1)).contains(where:breaks.contains)))
            last = k
        }
        points = samples
        base = (intraday ? series.referencePrice : prices.first).flatMap { $0 > 0 && $0 < 1e24 ? $0 : nil }
    }

    // Include global extremes and both sides of gaps before filling the remaining budget
    // with bucket extrema. Every output still indexes an actual (time, price) pair.
    private static func reduce(_ values: [Double], breaks: Set<Int>, limit: Int) -> [Int] {
        if values.count <= limit { return Array(values.indices) }
        var keep: Set<Int> = [0,values.count-1]
        func include(_ index: Int) { if keep.count < limit { keep.insert(index) } }
        func extremes(_ range: Range<Int>) {
            if let low = range.min(by:{ values[$0] < values[$1] }) { include(low) }
            if let high = range.max(by:{ values[$0] < values[$1] }) { include(high) }
        }
        extremes(values.indices)
        for k in breaks.sorted() {
            include(k-1)
            include(k)
        }
        let buckets = (limit-keep.count)/2
        for i in 0..<buckets {
            extremes(i*values.count/buckets..<(i+1)*values.count/buckets)
        }
        for i in 0..<limit { include(i*(values.count-1)/(limit-1)) }
        return keep.sorted()
    }
}
