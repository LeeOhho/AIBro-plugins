import CoreFoundation
import Foundation

public struct StockSearchCandidate: Sendable, Equatable {
    public let symbol: String
    public let nameZh: String
    public let nameEn: String
    public let market: MarketKind
    public let sinaCode: String
    public let tencentCode: String
    public let eastmoneySecID: String?

    public func toInstrument() -> MarketInstrument {
        let prefix: String
        switch market {
        case .usStock, .usIndex: prefix = "us"
        case .hkStock, .hkIndex: prefix = "hk"
        case .cnStock, .cnIndex: prefix = "cn"
        case .goldGlobal: prefix = "xau"
        case .goldCN: prefix = "sge"
        }
        let cleanSym = symbol.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }
        let id = "\(prefix)_\(cleanSym)"
        return MarketInstrument(
            id: id,
            symbol: symbol.uppercased(),
            nameZh: nameZh,
            nameEn: nameEn.isEmpty ? symbol.uppercased() : nameEn,
            shortZh: String(nameZh.prefix(6)),
            shortEn: symbol.uppercased(),
            market: market,
            sinaCode: sinaCode,
            tencentCode: tencentCode,
            eastmoneySecID: eastmoneySecID,
            isCore: false
        )
    }
}

public enum MarketFeedParsers {
    /// Decodes UTF-8 first, falling back to GB18030 (used by Sina `hq.sinajs.cn` and Tencent `qt.gtimg.cn`).
    public static func decodeText(_ data: Data) -> String {
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        let cfEnc = CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)
        let nsEnc = CFStringConvertEncodingToNSStringEncoding(cfEnc)
        if let gbk = String(data: data, encoding: String.Encoding(rawValue: nsEnc)) {
            return gbk
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// Strips JSONP wrappers and leading Sina `<script>` comments to extract the outermost JSON object or array.
    public static func stripJSONP(_ raw: String) -> Data? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return nil }
        // Remove leading block comments such as /*<script>location.href='//sina.com';</script>*/
        while text.hasPrefix("/*"), let endRange = text.range(of: "*/") {
            text = String(text[endRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let firstObj = text.firstIndex(of: "{")
        let firstArr = text.firstIndex(of: "[")
        let startIndex: String.Index
        let closeChar: Character
        switch (firstObj, firstArr) {
        case let (o?, a?):
            if o < a {
                startIndex = o
                closeChar = "}"
            } else {
                startIndex = a
                closeChar = "]"
            }
        case let (o?, nil):
            startIndex = o
            closeChar = "}"
        case let (nil, a?):
            startIndex = a
            closeChar = "]"
        case (nil, nil):
            return nil
        }
        guard let endIndex = text.lastIndex(of: closeChar), endIndex >= startIndex else {
            return nil
        }
        return String(text[startIndex...endIndex]).data(using: .utf8)
    }

    // MARK: - Sina Batch Realtime (`hq.sinajs.cn/list=...`)

    public static func parseSinaQuotes(
        _ text: String,
        instruments: [MarketInstrument],
        now: Date = .now
    ) -> [String: MarketQuote] {
        var bySinaCode: [String: MarketInstrument] = [:]
        for inst in instruments {
            bySinaCode[inst.sinaCode] = inst
        }

        var results: [String: MarketQuote] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eqRange = line.range(of: "=\""),
                  let prefixRange = line.range(of: "hq_str_") else {
                continue
            }
            let code = String(line[prefixRange.upperBound..<eqRange.lowerBound])
            guard let inst = bySinaCode[code] else { continue }
            var body = String(line[eqRange.upperBound...])
            if let quoteEnd = body.lastIndex(of: "\"") {
                body = String(body[..<quoteEnd])
            }
            guard !body.isEmpty else { continue }
            let fields = body.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            if let quote = parseSinaFields(code: code, fields: fields, instrument: inst, now: now) {
                results[inst.id] = quote
            }
        }
        return results
    }

    private static func parseSinaFields(
        code: String,
        fields: [String],
        instrument: MarketInstrument,
        now: Date
    ) -> MarketQuote? {
        if code.hasPrefix("hf_") || code.hasPrefix("gds_") {
            // hf_XAU / gds_AU9999: [0]=price, [4]=high, [5]=low, [6]=time, [7]=prevClose, [12]=date
            guard fields.count >= 8, let price = positiveDouble(fields[0]) else { return nil }
            let high = positiveDouble(fields[4])
            let low = positiveDouble(fields[5])
            let timePart = fields[6].trimmingCharacters(in: .whitespacesAndNewlines)
            let datePart = fields.count > 12 ? fields[12].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let timeText: String? = {
                if !datePart.isEmpty && !timePart.isEmpty { return "\(datePart) \(timePart)" }
                if !timePart.isEmpty { return timePart }
                return nil
            }()
            let prev = positiveDouble(fields[7])
            return MarketQuote(
                instrumentID: instrument.id,
                price: price,
                previousClose: prev,
                dayHigh: high,
                dayLow: low,
                source: "sina",
                quoteTimeText: timeText,
                fetchedAt: now
            )
        }

        if code.hasPrefix("gb_") {
            // gb_ndx / gb_inx / gb_aapl: [1]=price, [2]=chg%, [3]=time, [4]=chg, [6]=high, [7]=low, [26]=prevClose
            guard fields.count >= 8, let price = positiveDouble(fields[1]) else { return nil }
            let chgPct = finiteDouble(fields[2])
            let timeText = fields[3].isEmpty ? nil : fields[3]
            let chg = finiteDouble(fields[4])
            let high = positiveDouble(fields[6])
            let low = positiveDouble(fields[7])
            let prev = (fields.count > 26 ? positiveDouble(fields[26]) : nil)
                ?? chg.flatMap { (price - $0) > 0 ? (price - $0) : nil }
            return MarketQuote(
                instrumentID: instrument.id,
                price: price,
                previousClose: prev,
                change: chg,
                changePercent: chgPct,
                dayHigh: high,
                dayLow: low,
                source: "sina",
                quoteTimeText: timeText,
                fetchedAt: now
            )
        }

        if code.hasPrefix("s_sh") || code.hasPrefix("s_sz") {
            // s_sh000001: [0]=name, [1]=price, [2]=chg, [3]=chg%
            guard fields.count >= 4, let price = positiveDouble(fields[1]) else { return nil }
            let chg = finiteDouble(fields[2])
            let chgPct = finiteDouble(fields[3])
            let prev = chg.flatMap { (price - $0) > 0 ? (price - $0) : nil }
            return MarketQuote(
                instrumentID: instrument.id,
                price: price,
                previousClose: prev,
                change: chg,
                changePercent: chgPct,
                source: "sina",
                fetchedAt: now
            )
        }

        if code.hasPrefix("sh") || code.hasPrefix("sz") {
            // sh600519: [1]=open, [2]=prevClose, [3]=price, [4]=high, [5]=low, [30]=date, [31]=time
            guard fields.count >= 6 else { return nil }
            let prev = positiveDouble(fields[2])
            guard let price = positiveDouble(fields[3]) ?? prev else { return nil }
            let high = positiveDouble(fields[4])
            let low = positiveDouble(fields[5])
            let datePart = fields.count > 30 ? fields[30].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let timePart = fields.count > 31 ? fields[31].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let timeText: String? = {
                if !datePart.isEmpty && !timePart.isEmpty { return "\(datePart) \(timePart)" }
                if !timePart.isEmpty { return timePart }
                return nil
            }()
            return MarketQuote(
                instrumentID: instrument.id,
                price: price,
                previousClose: prev,
                dayHigh: high,
                dayLow: low,
                source: "sina",
                quoteTimeText: timeText,
                fetchedAt: now
            )
        }

        if code.hasPrefix("hk") {
            // hkHSI / hk00700: [3]=prevClose, [4]=high, [5]=low, [6]=price, [7]=chg, [8]=chg%, [17]=date, [18]=time
            guard fields.count >= 9, let price = positiveDouble(fields[6]) else { return nil }
            let prev = positiveDouble(fields[3])
            let high = positiveDouble(fields[4])
            let low = positiveDouble(fields[5])
            let chg = finiteDouble(fields[7])
            let chgPct = finiteDouble(fields[8])
            let datePart = fields.count > 17 ? fields[17].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let timePart = fields.count > 18 ? fields[18].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            let timeText: String? = {
                if !datePart.isEmpty && !timePart.isEmpty { return "\(datePart) \(timePart)" }
                if !timePart.isEmpty { return timePart }
                return nil
            }()
            return MarketQuote(
                instrumentID: instrument.id,
                price: price,
                previousClose: prev,
                change: chg,
                changePercent: chgPct,
                dayHigh: high,
                dayLow: low,
                source: "sina",
                quoteTimeText: timeText,
                fetchedAt: now
            )
        }

        return nil
    }

    // MARK: - Tencent Batch Realtime (`qt.gtimg.cn/q=...`)

    public static func parseTencentQuotes(
        _ text: String,
        instruments: [MarketInstrument],
        now: Date = .now
    ) -> [String: MarketQuote] {
        var byTencentCode: [String: MarketInstrument] = [:]
        for inst in instruments {
            if let tc = inst.tencentCode {
                byTencentCode[tc] = inst
                byTencentCode[tc.lowercased()] = inst
            }
        }

        var results: [String: MarketQuote] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eqRange = line.range(of: "=\""),
                  line.hasPrefix("v_") else {
                continue
            }
            let code = String(line[line.index(line.startIndex, offsetBy: 2)..<eqRange.lowerBound])
            guard let inst = byTencentCode[code] ?? byTencentCode[code.lowercased()] else { continue }
            var body = String(line[eqRange.upperBound...])
            if let quoteEnd = body.lastIndex(of: "\"") {
                body = String(body[..<quoteEnd])
            }
            let parts = body.split(separator: "~", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 35, let price = positiveDouble(parts[3]) else { continue }
            let prev = positiveDouble(parts[4])
            let timeText = parts[30].isEmpty ? nil : parts[30]
            let chg = finiteDouble(parts[31])
            let chgPct = finiteDouble(parts[32])
            let high = positiveDouble(parts[33])
            let low = positiveDouble(parts[34])

            results[inst.id] = MarketQuote(
                instrumentID: inst.id,
                price: price,
                previousClose: prev,
                change: chg,
                changePercent: chgPct,
                dayHigh: high,
                dayLow: low,
                source: "tencent",
                quoteTimeText: timeText,
                fetchedAt: now
            )
        }
        return results
    }

    // MARK: - Eastmoney Batch Realtime (`push2.eastmoney.com/api/qt/ulist.np/get`)

    public static func parseEastmoneyBatchQuotes(
        _ data: Data,
        instruments: [MarketInstrument],
        now: Date = .now
    ) -> [String: MarketQuote] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let diff = payload["diff"] as? [[String: Any]] else {
            return [:]
        }
        var bySecID: [String: MarketInstrument] = [:]
        for inst in instruments {
            if let sec = inst.eastmoneySecID {
                bySecID[sec] = inst
            }
        }
        var results: [String: MarketQuote] = [:]
        for row in diff {
            guard let code = row["f12"] as? String else { continue }
            let mktNum: String
            if let n = row["f13"] as? Int {
                mktNum = String(n)
            } else if let s = row["f13"] as? String {
                mktNum = s
            } else {
                continue
            }
            let secID = "\(mktNum).\(code)"
            guard let inst = bySecID[secID],
                  let price = jsonDouble(row["f2"]), price > 0 else {
                continue
            }
            let chgPct = jsonDouble(row["f3"])
            let chg = jsonDouble(row["f4"])
            let high = jsonDouble(row["f15"]).flatMap { $0 > 0 ? $0 : nil }
            let low = jsonDouble(row["f16"]).flatMap { $0 > 0 ? $0 : nil }
            let prev = jsonDouble(row["f18"]).flatMap { $0 > 0 ? $0 : nil }
            results[inst.id] = MarketQuote(
                instrumentID: inst.id,
                price: price,
                previousClose: prev,
                change: chg,
                changePercent: chgPct,
                dayHigh: high,
                dayLow: low,
                source: "eastmoney",
                fetchedAt: now
            )
        }
        return results
    }

    // MARK: - Trend Series Parsers

    /// Parses Tencent `minute/query` (intraday 1m) for CN/HK stocks & indices.
    public static func parseTencentMinuteTrend(
        _ data: Data,
        code: String,
        instrumentID: String,
        fallbackPrevClose: Double?,
        now: Date = .now
    ) -> MarketTrendSeries? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let container = root["data"] as? [String: Any],
              let node = container[code] as? [String: Any],
              let dataNode = node["data"] as? [String: Any],
              let rows = dataNode["data"] as? [String] else {
            return nil
        }
        var labels: [String] = []
        let prices = rows.compactMap { line -> Double? in
            let cols = line.split(separator: " ")
            guard cols.count >= 2 else { return nil }
            guard let price = positiveDouble(String(cols[1])) else { return nil }
            labels.append(String(cols[0]))
            return price
        }
        guard prices.count >= 2 else { return nil }
        var ref = fallbackPrevClose
        if ref == nil,
           let qt = node["qt"] as? [String: Any],
           let qtArr = qt[code] as? [Any],
           qtArr.count > 4 {
            ref = jsonDouble(qtArr[4]).flatMap { $0 > 0 ? $0 : nil }
        }
        return MarketTrendSeries(
            instrumentID: instrumentID,
            range: .intraday,
            prices: prices, sampleLabels: labels,
            referencePrice: ref ?? prices.first,
            source: "tencent",
            fetchedAt: now
        )
    }

    /// Parses Tencent `day/query` (5-day intraday) for CN/HK stocks & indices.
    public static func parseTencentFiveDayTrend(
        _ data: Data,
        code: String,
        instrumentID: String,
        now: Date = .now
    ) -> MarketTrendSeries? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let container = root["data"] as? [String: Any],
              let node = container[code] as? [String: Any],
              let dayBuckets = node["data"] as? [[String: Any]] else {
            return nil
        }
        let sorted = dayBuckets.sorted {
            ($0["date"] as? String ?? "") < ($1["date"] as? String ?? "")
        }
        var prices: [Double] = []
        var labels: [String] = []
        var firstPrec: Double?
        for bucket in sorted {
            if firstPrec == nil {
                firstPrec = jsonDouble(bucket["prec"]).flatMap { $0 > 0 ? $0 : nil }
            }
            guard let rows = bucket["data"] as? [String] else { continue }
            for line in rows {
                let cols = line.split(separator: " ")
                if cols.count >= 2, let p = positiveDouble(String(cols[1])) {
                    prices.append(p)
                    labels.append((bucket["date"] as? String ?? "") + " " + String(cols[0]))
                }
            }
        }
        guard prices.count >= 2 else { return nil }
        return MarketTrendSeries(
            instrumentID: instrumentID,
            range: .fiveDay,
            prices: prices, sampleLabels: labels,
            referencePrice: firstPrec ?? prices.first,
            source: "tencent",
            fetchedAt: now
        )
    }

    /// Parses Tencent `fqkline/get` or `newfqkline/get` (daily bars) for CN/HK/US.
    public static func parseTencentDailyKline(
        _ data: Data,
        code: String,
        instrumentID: String,
        range: MarketRange,
        barsCount: Int,
        now: Date = .now
    ) -> MarketTrendSeries? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let container = root["data"] as? [String: Any],
              let node = (container[code] as? [String: Any]) ?? (container.values.first as? [String: Any]) else {
            return nil
        }
        let rawBars = (node["qfqday"] as? [[Any]]) ?? (node["day"] as? [[Any]]) ?? []
        guard !rawBars.isEmpty else { return nil }
        let slice = Array(rawBars.suffix(max(2, barsCount)))
        var closes: [Double] = []
        var labels: [String] = []
        var highs: [Double] = []
        var lows: [Double] = []
        var firstOpen: Double?
        for bar in slice {
            guard bar.count >= 5 else { continue }
            if firstOpen == nil {
                firstOpen = jsonDouble(bar[1]).flatMap { $0 > 0 ? $0 : nil }
            }
            if let close = jsonDouble(bar[2]), close > 0 {
                closes.append(close)
                labels.append(bar[0] as? String ?? "")
            }
            if let high = jsonDouble(bar[3]), high > 0 {
                highs.append(high)
            }
            if let low = jsonDouble(bar[4]), low > 0 {
                lows.append(low)
            }
        }
        guard closes.count >= 2 else { return nil }
        return MarketTrendSeries(
            instrumentID: instrumentID,
            range: range,
            prices: closes, sampleLabels: labels,
            referencePrice: firstOpen ?? closes.first,
            periodHigh: highs.max(),
            periodLow: lows.min(),
            source: "tencent",
            fetchedAt: now
        )
    }

    /// Parses Sina US 5-minute bars (`US_MinKService.getMinK`) into either latest trading day (intraday) or last 5 sessions.
    public static func parseSinaUSMinK(
        _ text: String,
        instrumentID: String,
        range: MarketRange,
        fallbackPrevClose: Double?,
        now: Date = .now
    ) -> MarketTrendSeries? {
        guard let jsonData = stripJSONP(text),
              let items = try? JSONSerialization.jsonObject(with: jsonData) as? [[String: Any]],
              !items.isEmpty else {
            return nil
        }
        struct Bar {
            let day: String
            let label: String
            let open: Double?
            let close: Double
            let high: Double?
            let low: Double?
        }
        var bars: [Bar] = []
        bars.reserveCapacity(items.count)
        for item in items {
            guard let d = item["d"] as? String, d.count >= 10,
                  let close = jsonDouble(item["c"]), close > 0 else {
                continue
            }
            let day = String(d.prefix(10))
            bars.append(Bar(
                day: day, label: d,
                open: jsonDouble(item["o"]).flatMap { $0 > 0 ? $0 : nil },
                close: close,
                high: jsonDouble(item["h"]).flatMap { $0 > 0 ? $0 : nil },
                low: jsonDouble(item["l"]).flatMap { $0 > 0 ? $0 : nil }
            ))
        }
        guard !bars.isEmpty else { return nil }

        var distinctDays: [String] = []
        for bar in bars {
            if distinctDays.last != bar.day {
                distinctDays.append(bar.day)
            }
        }
        let targetDaysCount = range == .intraday ? 1 : 5
        let keptDays = Set(distinctDays.suffix(targetDaysCount))
        let filtered = bars.filter { keptDays.contains($0.day) }
        guard filtered.count >= 2 else { return nil }

        let labels = filtered.map(\.label)
        let prices = filtered.map(\.close)
        let ref: Double?
        if range == .intraday {
            ref = fallbackPrevClose ?? filtered.first?.open ?? prices.first
        } else {
            ref = filtered.first?.open ?? prices.first
        }
        return MarketTrendSeries(
            instrumentID: instrumentID,
            range: range,
            prices: prices, sampleLabels: labels,
            referencePrice: ref,
            periodHigh: filtered.compactMap(\.high).max(),
            periodLow: filtered.compactMap(\.low).min(),
            source: "sina",
            fetchedAt: now
        )
    }

    /// Parses Sina Global Futures intraday (`GlobalFuturesService.getGlobalFuturesMinLine?symbol=XAU`).
    public static func parseSinaGlobalGoldMinLine(
        _ text: String,
        instrumentID: String,
        fallbackPrevClose: Double?,
        now: Date = .now
    ) -> MarketTrendSeries? {
        guard let jsonData = stripJSONP(text),
              let root = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let rows = root["minLine_1d"] as? [[Any]],
              rows.count >= 2 else {
            return nil
        }
        var prices: [Double] = []
        var labels: [String] = []
        var prevClose = fallbackPrevClose
        for (idx, row) in rows.enumerated() {
            if idx == 0 && row.count >= 6 {
                if prevClose == nil {
                    prevClose = jsonDouble(row[1]).flatMap { $0 > 0 ? $0 : nil }
                }
                if let p = jsonDouble(row[5]), p > 0 {
                    prices.append(p)
                    labels.append(row[4] as? String ?? "")
                }
            } else if row.count >= 2, let p = jsonDouble(row[1]), p > 0 {
                prices.append(p)
                labels.append(row[0] as? String ?? "")
            }
        }
        guard prices.count >= 2 else { return nil }
        return MarketTrendSeries(
            instrumentID: instrumentID,
            range: .intraday,
            prices: prices, sampleLabels: labels,
            referencePrice: prevClose ?? prices.first,
            source: "sina",
            fetchedAt: now
        )
    }

    /// Parses Sina Inner Futures intraday (`InnerFuturesNewService.getMinLine?symbol=AU0`).
    /// When `anchorLivePrice` is supplied (e.g., SGE AU9999 live quote), aligns the last point cleanly
    /// while preserving intraday shape.
    public static func parseSinaInnerGoldMinLine(
        _ text: String,
        instrumentID: String,
        anchorLivePrice: Double?,
        fallbackPrevClose: Double?,
        now: Date = .now
    ) -> MarketTrendSeries? {
        guard let jsonData = stripJSONP(text),
              let rows = try? JSONSerialization.jsonObject(with: jsonData) as? [[Any]],
              rows.count >= 2 else {
            return nil
        }
        var prices: [Double] = []
        var labels: [String] = []
        var prevFromFeed: Double?
        for (idx, row) in rows.enumerated() {
            guard row.count >= 2, let p = jsonDouble(row[1]), p > 0 else { continue }
            prices.append(p)
            labels.append(row[0] as? String ?? "")
            if idx == 0 && row.count >= 6 {
                prevFromFeed = jsonDouble(row[5]).flatMap { $0 > 0 ? $0 : nil }
            }
        }
        guard prices.count >= 2 else { return nil }
        // Shift basis gently if AU0 futures vs AU9999 spot differ slightly so curve matches live readout scale.
        if let anchorLivePrice, anchorLivePrice > 0, let last = prices.last {
            let delta = anchorLivePrice - last
            if abs(delta) / anchorLivePrice < 0.05 {
                prices = prices.map { max(0.01, $0 + delta) }
            }
        }
        return MarketTrendSeries(
            instrumentID: instrumentID,
            range: .intraday,
            prices: prices, sampleLabels: labels,
            referencePrice: fallbackPrevClose ?? prevFromFeed ?? prices.first,
            source: "sina",
            fetchedAt: now
        )
    }

    /// Parses Sina Global/Inner futures daily K-lines (`close`/`c`, `high`/`h`, `low`/`l`).
    public static func parseSinaFuturesDailyKline(
        _ text: String,
        instrumentID: String,
        range: MarketRange,
        barsCount: Int,
        anchorLivePrice: Double? = nil,
        now: Date = .now
    ) -> MarketTrendSeries? {
        guard let jsonData = stripJSONP(text),
              let rows = try? JSONSerialization.jsonObject(with: jsonData) as? [[String: Any]],
              !rows.isEmpty else {
            return nil
        }
        let slice = Array(rows.suffix(max(2, barsCount)))
        var closes: [Double] = []
        var labels: [String] = []
        var highs: [Double] = []
        var lows: [Double] = []
        var firstOpen: Double?
        for row in slice {
            let openVal = jsonDouble(row["open"] ?? row["o"]).flatMap { $0 > 0 ? $0 : nil }
            let closeVal = jsonDouble(row["close"] ?? row["c"]).flatMap { $0 > 0 ? $0 : nil }
            let highVal = jsonDouble(row["high"] ?? row["h"]).flatMap { $0 > 0 ? $0 : nil }
            let lowVal = jsonDouble(row["low"] ?? row["l"]).flatMap { $0 > 0 ? $0 : nil }
            if firstOpen == nil { firstOpen = openVal }
            if let c = closeVal {
                closes.append(c)
                labels.append(row["date"] as? String ?? row["d"] as? String ?? row["day"] as? String ?? "")
            }
            if let h = highVal { highs.append(h) }
            if let l = lowVal { lows.append(l) }
        }
        guard closes.count >= 2 else { return nil }
        if let anchorLivePrice, anchorLivePrice > 0, let last = closes.last {
            let delta = anchorLivePrice - last
            if abs(delta) / anchorLivePrice < 0.05 {
                closes[closes.count - 1] = anchorLivePrice
            }
        }
        return MarketTrendSeries(
            instrumentID: instrumentID,
            range: range,
            prices: closes, sampleLabels: labels,
            referencePrice: firstOpen ?? closes.first,
            periodHigh: highs.max(),
            periodLow: lows.min(),
            source: "sina",
            fetchedAt: now
        )
    }

    /// Parses Eastmoney `trends2/get` (backup intraday / 5-day trends).
    public static func parseEastmoneyTrends(
        _ data: Data,
        instrumentID: String,
        range: MarketRange,
        now: Date = .now
    ) -> MarketTrendSeries? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = root["data"] as? [String: Any],
              let rows = payload["trends"] as? [String],
              rows.count >= 2 else {
            return nil
        }
        var labels: [String] = []
        let prices = rows.compactMap { row -> Double? in
            let parts = row.split(separator: ",")
            guard parts.count >= 3 else { return nil }
            guard let price = positiveDouble(String(parts[2])) else { return nil }
            labels.append(String(parts[0]))
            return price
        }
        guard prices.count >= 2 else { return nil }
        let preClose = jsonDouble(payload["preClose"]).flatMap { $0 > 0 ? $0 : nil }
        return MarketTrendSeries(
            instrumentID: instrumentID,
            range: range,
            prices: prices, sampleLabels: labels,
            referencePrice: preClose ?? prices.first,
            source: "eastmoney",
            fetchedAt: now
        )
    }

    // MARK: - Search Parsers

    /// Parses Tencent `smartbox.gtimg.cn/s3/?v=2&q=...&t=all` (`v_hint="market~code~name~pinyin~type^..."`).
    public static func parseTencentSmartbox(
        _ text: String,
        marketFilter: String = "auto"
    ) -> [StockSearchCandidate] {
        guard let start = text.range(of: "v_hint=\""),
              let end = text.lastIndex(of: "\""),
              end > start.upperBound else {
            return []
        }
        let inner = unescapeUnicode(String(text[start.upperBound..<end]))
        guard !inner.isEmpty, inner != "N" else { return [] }

        var candidates: [StockSearchCandidate] = []
        for entry in inner.split(separator: "^") {
            let parts = entry.split(separator: "~", omittingEmptySubsequences: false).map(String.init)
            guard parts.count >= 4 else { continue }
            let mkt = parts[0].lowercased()
            let rawCode = parts[1]
            let name = parts[2].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawCode.isEmpty, !name.isEmpty else { continue }

            if let candidate = buildCandidate(tencentMarket: mkt, rawCode: rawCode, name: name) {
                if matchesFilter(candidate.market, filter: marketFilter) {
                    candidates.append(candidate)
                }
            }
        }
        return candidates
    }

    /// Parses Eastmoney `searchapi.eastmoney.com/api/suggest/get`.
    public static func parseEastmoneySearch(
        _ data: Data,
        marketFilter: String = "auto"
    ) -> [StockSearchCandidate] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let table = root["QuotationCodeTable"] as? [String: Any],
              let rows = table["Data"] as? [[String: Any]] else {
            return []
        }
        var candidates: [StockSearchCandidate] = []
        for row in rows {
            guard let code = row["Code"] as? String,
                  let name = row["Name"] as? String,
                  let mktNum = row["MktNum"] as? String else {
                continue
            }
            let quoteID = row["QuoteID"] as? String ?? "\(mktNum).\(code)"
            let candidate: StockSearchCandidate?
            switch mktNum {
            case "1":
                candidate = StockSearchCandidate(
                    symbol: code,
                    nameZh: name,
                    nameEn: code,
                    market: .cnStock,
                    sinaCode: "sh\(code)",
                    tencentCode: "sh\(code)",
                    eastmoneySecID: quoteID
                )
            case "0":
                candidate = StockSearchCandidate(
                    symbol: code,
                    nameZh: name,
                    nameEn: code,
                    market: .cnStock,
                    sinaCode: "sz\(code)",
                    tencentCode: "sz\(code)",
                    eastmoneySecID: quoteID
                )
            case "116":
                let padded = code.count < 5 ? String(repeating: "0", count: 5 - code.count) + code : code
                candidate = StockSearchCandidate(
                    symbol: padded,
                    nameZh: name,
                    nameEn: padded,
                    market: .hkStock,
                    sinaCode: "hk\(padded)",
                    tencentCode: "hk\(padded)",
                    eastmoneySecID: quoteID
                )
            case "105", "106", "107":
                let clean = code.uppercased()
                candidate = StockSearchCandidate(
                    symbol: clean,
                    nameZh: name,
                    nameEn: clean,
                    market: .usStock,
                    sinaCode: "gb_\(clean.lowercased())",
                    tencentCode: "us\(clean)",
                    eastmoneySecID: quoteID
                )
            default:
                candidate = nil
            }
            if let candidate, matchesFilter(candidate.market, filter: marketFilter) {
                candidates.append(candidate)
            }
        }
        return candidates
    }

    /// Deterministic local ticker inference when user enters a direct code (e.g., `AAPL`, `00700`, `600519`, `sh600519`).
    public static func inferDirectCandidate(
        query rawQuery: String,
        marketFilter: String = "auto"
    ) -> StockSearchCandidate? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        let upper = trimmed.uppercased()

        if (lower.hasPrefix("sh") || lower.hasPrefix("sz")), lower.count == 8 {
            let digits = String(lower.dropFirst(2))
            if digits.allSatisfy(\.isNumber) {
                let secPrefix = lower.hasPrefix("sh") ? "1" : "0"
                return StockSearchCandidate(
                    symbol: digits,
                    nameZh: digits,
                    nameEn: digits,
                    market: .cnStock,
                    sinaCode: lower,
                    tencentCode: lower,
                    eastmoneySecID: "\(secPrefix).\(digits)"
                )
            }
        }

        if lower.hasPrefix("hk"), lower.count >= 3 {
            let digits = String(lower.dropFirst(2))
            if digits.allSatisfy(\.isNumber), digits.count <= 5 {
                let padded = String(repeating: "0", count: 5 - digits.count) + digits
                return StockSearchCandidate(
                    symbol: padded,
                    nameZh: padded,
                    nameEn: padded,
                    market: .hkStock,
                    sinaCode: "hk\(padded)",
                    tencentCode: "hk\(padded)",
                    eastmoneySecID: "116.\(padded)"
                )
            }
        }

        if trimmed.allSatisfy(\.isNumber) {
            if trimmed.count == 6 && (marketFilter == "auto" || marketFilter == "cn") {
                let isSH = trimmed.hasPrefix("6") || trimmed.hasPrefix("5") || trimmed.hasPrefix("9")
                let prefix = isSH ? "sh" : "sz"
                let secPrefix = isSH ? "1" : "0"
                return StockSearchCandidate(
                    symbol: trimmed,
                    nameZh: trimmed,
                    nameEn: trimmed,
                    market: .cnStock,
                    sinaCode: "\(prefix)\(trimmed)",
                    tencentCode: "\(prefix)\(trimmed)",
                    eastmoneySecID: "\(secPrefix).\(trimmed)"
                )
            }
            if (1...5).contains(trimmed.count) && (marketFilter == "auto" || marketFilter == "hk") {
                let padded = String(repeating: "0", count: 5 - trimmed.count) + trimmed
                return StockSearchCandidate(
                    symbol: padded,
                    nameZh: padded,
                    nameEn: padded,
                    market: .hkStock,
                    sinaCode: "hk\(padded)",
                    tencentCode: "hk\(padded)",
                    eastmoneySecID: "116.\(padded)"
                )
            }
        }

        let isUSCode = upper.allSatisfy { ($0 >= "A" && $0 <= "Z") || $0 == "." || $0 == "-" }
            && upper.contains(where: { $0 >= "A" && $0 <= "Z" })
            && (1...8).contains(upper.count)
        if isUSCode && (marketFilter == "auto" || marketFilter == "us") {
            let sinaSym = lower.replacingOccurrences(of: ".", with: "")
            return StockSearchCandidate(
                symbol: upper,
                nameZh: upper,
                nameEn: upper,
                market: .usStock,
                sinaCode: "gb_\(sinaSym)",
                tencentCode: "us\(upper)",
                eastmoneySecID: "105.\(upper)"
            )
        }

        return nil
    }

    private static func buildCandidate(
        tencentMarket mkt: String,
        rawCode: String,
        name: String
    ) -> StockSearchCandidate? {
        switch mkt {
        case "sh":
            return StockSearchCandidate(
                symbol: rawCode,
                nameZh: name,
                nameEn: rawCode,
                market: .cnStock,
                sinaCode: "sh\(rawCode)",
                tencentCode: "sh\(rawCode)",
                eastmoneySecID: "1.\(rawCode)"
            )
        case "sz":
            return StockSearchCandidate(
                symbol: rawCode,
                nameZh: name,
                nameEn: rawCode,
                market: .cnStock,
                sinaCode: "sz\(rawCode)",
                tencentCode: "sz\(rawCode)",
                eastmoneySecID: "0.\(rawCode)"
            )
        case "hk":
            let padded = rawCode.count < 5 ? String(repeating: "0", count: 5 - rawCode.count) + rawCode : rawCode
            return StockSearchCandidate(
                symbol: padded,
                nameZh: name,
                nameEn: padded,
                market: .hkStock,
                sinaCode: "hk\(padded)",
                tencentCode: "hk\(padded)",
                eastmoneySecID: "116.\(padded)"
            )
        case "us":
            // Tencent smartbox returns `aapl.oq` or `baba.n` -> strip exchange suffix for display & Sina.
            let base = rawCode.split(separator: ".").first.map(String.init) ?? rawCode
            let cleanUpper = base.uppercased()
            let cleanLower = base.lowercased()
            return StockSearchCandidate(
                symbol: cleanUpper,
                nameZh: name,
                nameEn: cleanUpper,
                market: .usStock,
                sinaCode: "gb_\(cleanLower)",
                tencentCode: "us\(cleanUpper)",
                eastmoneySecID: "105.\(cleanUpper)"
            )
        default:
            return nil
        }
    }

    private static func matchesFilter(_ market: MarketKind, filter: String) -> Bool {
        switch filter.lowercased() {
        case "us": return market == .usStock || market == .usIndex
        case "hk": return market == .hkStock || market == .hkIndex
        case "cn": return market == .cnStock || market == .cnIndex
        default: return true
        }
    }

    public static func unescapeUnicode(_ input: String) -> String {
        guard input.contains("\\u") else { return input }
        var output = ""
        output.reserveCapacity(input.count)
        var i = input.startIndex
        while i < input.endIndex {
            if input[i] == "\\",
               let next = input.index(i, offsetBy: 1, limitedBy: input.endIndex),
               next < input.endIndex,
               input[next] == "u",
               let hexStart = input.index(i, offsetBy: 2, limitedBy: input.endIndex),
               let hexEnd = input.index(i, offsetBy: 6, limitedBy: input.endIndex) {
                let hex = String(input[hexStart..<hexEnd])
                if let scalarVal = UInt32(hex, radix: 16), let scalar = UnicodeScalar(scalarVal) {
                    output.append(Character(scalar))
                    i = hexEnd
                    continue
                }
            }
            output.append(input[i])
            i = input.index(after: i)
        }
        return output
    }

    private static func positiveDouble(_ raw: String) -> Double? {
        guard let v = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)), v.isFinite, v > 0 else {
            return nil
        }
        return v
    }

    private static func finiteDouble(_ raw: String) -> Double? {
        guard let v = Double(raw.trimmingCharacters(in: .whitespacesAndNewlines)), v.isFinite else {
            return nil
        }
        return v
    }

    private static func jsonDouble(_ raw: Any?) -> Double? {
        if let d = raw as? Double { return d.isFinite ? d : nil }
        if let i = raw as? Int { return Double(i) }
        if let n = raw as? NSNumber {
            let v = n.doubleValue
            return v.isFinite ? v : nil
        }
        if let s = raw as? String {
            return finiteDouble(s)
        }
        return nil
    }
}
