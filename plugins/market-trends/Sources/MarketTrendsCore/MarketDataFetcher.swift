import Foundation

public struct HTTPResponseData: Sendable {
    public let statusCode: Int
    public let data: Data

    public init(statusCode: Int, data: Data) {
        self.statusCode = statusCode
        self.data = data
    }
}

public protocol MarketHTTPTransport: Sendable {
    func get(url: URL, headers: [String: String], timeout: TimeInterval) throws -> HTTPResponseData
}

public final class URLSessionMarketTransport: MarketHTTPTransport, @unchecked Sendable {
    private let session: URLSession

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 12
        self.session = URLSession(configuration: config)
    }

    public func get(url: URL, headers: [String: String], timeout: TimeInterval) throws -> HTTPResponseData {
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = "GET"
        req.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue("no-cache", forHTTPHeaderField: "Pragma")
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }

        let box = SyncResultBox()
        let sem = DispatchSemaphore(value: 0)
        let task = session.dataTask(with: req) { data, response, error in
            if let error {
                box.set(.failure(error))
            } else if let http = response as? HTTPURLResponse, let data {
                box.set(.success(HTTPResponseData(statusCode: http.statusCode, data: data)))
            } else {
                box.set(.failure(MarketFetchError.emptyResponse))
            }
            sem.signal()
        }
        task.resume()
        let waitResult = sem.wait(timeout: .now() + timeout + 1.0)
        if waitResult == .timedOut {
            task.cancel()
            throw MarketFetchError.timeout
        }
        return try box.get()
    }
}

private final class SyncResultBox: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<HTTPResponseData, Error> = .failure(MarketFetchError.emptyResponse)

    func set(_ value: Result<HTTPResponseData, Error>) {
        lock.withLock { result = value }
    }

    func get() throws -> HTTPResponseData {
        try lock.withLock { result }.get()
    }
}

public enum MarketFetchError: Error, Sendable {
    case emptyResponse
    case timeout
    case badStatus(Int)
}

public struct SnapshotFetchResult: Sendable {
    public let quotes: [String: MarketQuote]
    public let primarySourceLabel: String
    public let warnings: [String]
}

/// Multi-source, keyless market data fetcher with automatic fallback:
/// - Realtime quotes: Sina batch + Tencent batch (merged), Eastmoney fallback for any missing symbols.
/// - Trends (Intraday / 5D / 30D): Sina (Gold + US 5m) + Tencent (CN/HK 1m/5D/30D + US 30D), Eastmoney backup.
/// - Ticker search: Tencent smartbox -> Eastmoney suggest -> deterministic direct ticker validation.
public final class MarketDataFetcher: @unchecked Sendable {
    private let transport: any MarketHTTPTransport
    private let sinaHeaders = ["Referer": "https://finance.sina.com.cn"]
    private let eastmoneyHeaders = ["Referer": "https://quote.eastmoney.com/"]

    public init(transport: any MarketHTTPTransport = URLSessionMarketTransport()) {
        self.transport = transport
    }

    // MARK: - Batch Realtime Snapshot

    public func fetchBatchQuotes(
        instruments: [MarketInstrument],
        now: Date = .now
    ) -> SnapshotFetchResult {
        guard !instruments.isEmpty else {
            return SnapshotFetchResult(quotes: [:], primarySourceLabel: "sina+tencent", warnings: [])
        }

        var merged: [String: MarketQuote] = [:]
        var warnings: [String] = []
        var usedSources: [String] = []

        let cacheBust = Int64(now.timeIntervalSince1970 * 1000)

        // 1. Sina batch (covers Gold XAU/AU9999 + US/CN/HK indices & stocks + auxiliary 23x5 US futures in 1 request).
        let sinaInstruments: [MarketInstrument] = {
            let needsUSFutures = instruments.contains { $0.id == "ndx" || $0.id == "spx" }
            guard needsUSFutures else { return instruments }
            let existing = Set(instruments.map(\.id))
            return instruments + CoreInstruments.auxiliaryFutures.filter { !existing.contains($0.id) }
        }()
        let sinaCodes = sinaInstruments.map(\.sinaCode).joined(separator: ",")
        if let sinaURL = URL(string: "https://hq.sinajs.cn/rn=\(cacheBust)&list=\(sinaCodes)") {
            do {
                let res = try transport.get(url: sinaURL, headers: sinaHeaders, timeout: 6)
                if res.statusCode == 200 {
                    let text = MarketFeedParsers.decodeText(res.data)
                    let parsed = MarketFeedParsers.parseSinaQuotes(text, instruments: sinaInstruments, now: now)
                    if !parsed.isEmpty {
                        merged.merge(parsed) { _, new in new }
                        usedSources.append("sina")
                    }
                } else {
                    warnings.append("Sina HTTP \(res.statusCode)")
                }
            } catch {
                warnings.append("Sina: \(error.localizedDescription)")
            }
        }

        // 2. Tencent batch (rock-solid for CN/HK/US indices & stocks; enriches day high/low & fills any Sina misses).
        let tencentInstruments = instruments.filter { $0.tencentCode != nil }
        if !tencentInstruments.isEmpty {
            let qqCodes = tencentInstruments.compactMap(\.tencentCode).joined(separator: ",")
            if let qqURL = URL(string: "https://qt.gtimg.cn/q=\(qqCodes)&_=\(cacheBust)") {
                do {
                    let res = try transport.get(url: qqURL, headers: [:], timeout: 6)
                    if res.statusCode == 200 {
                        let text = MarketFeedParsers.decodeText(res.data)
                        let parsed = MarketFeedParsers.parseTencentQuotes(text, instruments: tencentInstruments, now: now)
                        if !parsed.isEmpty {
                            usedSources.append("tencent")
                            for (id, qqQuote) in parsed {
                                if let existing = merged[id] {
                                    // Prefer Tencent when Sina concise format lacks high/low (s_sh000001), or for US quotes
                                    // where Tencent carries the true exchange close timestamp instead of next-day CST sync time.
                                    let isUS = tencentInstruments.first(where: { $0.id == id }).map {
                                        $0.market == .usIndex || $0.market == .usStock
                                    } ?? false
                                    if (existing.dayHigh == nil && qqQuote.dayHigh != nil)
                                        || (isUS && qqQuote.quoteTimeText != nil) {
                                        merged[id] = qqQuote
                                    }
                                } else {
                                    merged[id] = qqQuote
                                }
                            }
                        }
                    } else {
                        warnings.append("Tencent HTTP \(res.statusCode)")
                    }
                } catch {
                    warnings.append("Tencent: \(error.localizedDescription)")
                }
            }
        }

        // 3. Eastmoney fallback ONLY for instruments still missing after Sina + Tencent (avoids rate limits).
        let missing = instruments.filter { merged[$0.id] == nil && $0.eastmoneySecID != nil }
        if !missing.isEmpty {
            let secids = missing.compactMap(\.eastmoneySecID).joined(separator: ",")
            let urlStr = "https://push2.eastmoney.com/api/qt/ulist.np/get?fltt=2&invt=2&fields=f12,f13,f14,f2,f3,f4,f15,f16,f18&secids=\(secids)"
            if let emURL = URL(string: urlStr) {
                do {
                    let res = try transport.get(url: emURL, headers: eastmoneyHeaders, timeout: 6)
                    if res.statusCode == 200 {
                        let parsed = MarketFeedParsers.parseEastmoneyBatchQuotes(res.data, instruments: missing, now: now)
                        if !parsed.isEmpty {
                            usedSources.append("eastmoney")
                            merged.merge(parsed) { current, _ in current }
                        }
                    }
                } catch {
                    warnings.append("Eastmoney fallback: \(error.localizedDescription)")
                }
            }
        }

        let sourceLabel = usedSources.isEmpty ? "offline" : usedSources.joined(separator: "+")
        return SnapshotFetchResult(quotes: merged, primarySourceLabel: sourceLabel, warnings: warnings)
    }

    // MARK: - Core Trend Series (Intraday / 5D / 30D)

    public func fetchTrend(
        for instrument: MarketInstrument,
        range: MarketRange,
        currentQuote: MarketQuote?,
        now: Date = .now
    ) -> MarketTrendSeries? {
        switch instrument.market {
        case .goldGlobal:
            return fetchGlobalGoldTrend(instrument: instrument, range: range, quote: currentQuote, now: now)
        case .goldCN:
            return fetchDomesticGoldTrend(instrument: instrument, range: range, quote: currentQuote, now: now)
        case .usIndex, .usStock:
            return fetchUSTrend(instrument: instrument, range: range, quote: currentQuote, now: now)
        case .cnIndex, .cnStock, .hkIndex, .hkStock:
            return fetchCNOrHKTrend(instrument: instrument, range: range, quote: currentQuote, now: now)
        }
    }

    private func fetchGlobalGoldTrend(
        instrument: MarketInstrument,
        range: MarketRange,
        quote: MarketQuote?,
        now: Date
    ) -> MarketTrendSeries? {
        switch range {
        case .intraday:
            if let url = URL(string: "https://stock2.finance.sina.com.cn/futures/api/jsonp.php/var%20t=/GlobalFuturesService.getGlobalFuturesMinLine?symbol=XAU"),
               let res = try? transport.get(url: url, headers: sinaHeaders, timeout: 7),
               res.statusCode == 200 {
                let text = MarketFeedParsers.decodeText(res.data)
                if let parsed = MarketFeedParsers.parseSinaGlobalGoldMinLine(
                    text,
                    instrumentID: instrument.id,
                    fallbackPrevClose: quote?.previousClose,
                    now: now
                ) {
                    return parsed
                }
            }
            return fetchEastmoneyTrendFallback(instrument: instrument, range: .intraday, now: now)

        case .fiveDay, .thirtyDay:
            let bars = range == .fiveDay ? 5 : 30
            if let url = URL(string: "https://stock2.finance.sina.com.cn/futures/api/jsonp.php/var%20t=/GlobalFuturesService.getGlobalFuturesDailyKLine?symbol=XAU"),
               let res = try? transport.get(url: url, headers: sinaHeaders, timeout: 8),
               res.statusCode == 200 {
                let text = MarketFeedParsers.decodeText(res.data)
                if let parsed = MarketFeedParsers.parseSinaFuturesDailyKline(
                    text,
                    instrumentID: instrument.id,
                    range: range,
                    barsCount: bars,
                    anchorLivePrice: quote?.price,
                    now: now
                ) {
                    return parsed
                }
            }
            return nil
        }
    }

    private func fetchDomesticGoldTrend(
        instrument: MarketInstrument,
        range: MarketRange,
        quote: MarketQuote?,
        now: Date
    ) -> MarketTrendSeries? {
        switch range {
        case .intraday:
            if let url = URL(string: "https://stock2.finance.sina.com.cn/futures/api/jsonp.php/var%20t=/InnerFuturesNewService.getMinLine?symbol=AU0"),
               let res = try? transport.get(url: url, headers: sinaHeaders, timeout: 7),
               res.statusCode == 200 {
                let text = MarketFeedParsers.decodeText(res.data)
                if let parsed = MarketFeedParsers.parseSinaInnerGoldMinLine(
                    text,
                    instrumentID: instrument.id,
                    anchorLivePrice: quote?.price,
                    fallbackPrevClose: quote?.previousClose,
                    now: now
                ) {
                    return parsed
                }
            }
            return fetchEastmoneyTrendFallback(instrument: instrument, range: .intraday, now: now)

        case .fiveDay, .thirtyDay:
            let bars = range == .fiveDay ? 5 : 30
            if let url = URL(string: "https://stock2.finance.sina.com.cn/futures/api/jsonp.php/var%20t=/InnerFuturesNewService.getDailyKLine?symbol=AU0"),
               let res = try? transport.get(url: url, headers: sinaHeaders, timeout: 8),
               res.statusCode == 200 {
                let text = MarketFeedParsers.decodeText(res.data)
                if let parsed = MarketFeedParsers.parseSinaFuturesDailyKline(
                    text,
                    instrumentID: instrument.id,
                    range: range,
                    barsCount: bars,
                    anchorLivePrice: quote?.price,
                    now: now
                ) {
                    return parsed
                }
            }
            return nil
        }
    }

    private func fetchUSTrend(
        instrument: MarketInstrument,
        range: MarketRange,
        quote: MarketQuote?,
        now: Date
    ) -> MarketTrendSeries? {
        let sinaUSParam: String
        switch instrument.id {
        case "ndx": sinaUSParam = ".ndx"
        case "spx": sinaUSParam = ".inx"
        default: sinaUSParam = instrument.symbol.lowercased()
        }

        let qqDailyParam: String
        switch instrument.id {
        case "ndx": qqDailyParam = "us.NDX"
        case "spx": qqDailyParam = "us.INX"
        default: qqDailyParam = "us\(instrument.symbol.uppercased()).OQ"
        }

        switch range {
        case .intraday, .fiveDay:
            if let url = URL(string: "https://stock.finance.sina.com.cn/usstock/api/jsonp_v2.php/var%20t=/US_MinKService.getMinK?symbol=\(sinaUSParam)&type=5"),
               let res = try? transport.get(url: url, headers: sinaHeaders, timeout: 7),
               res.statusCode == 200 {
                let text = MarketFeedParsers.decodeText(res.data)
                if let parsed = MarketFeedParsers.parseSinaUSMinK(
                    text,
                    instrumentID: instrument.id,
                    range: range,
                    fallbackPrevClose: quote?.previousClose,
                    now: now
                ) {
                    return parsed
                }
            }
            return fetchEastmoneyTrendFallback(instrument: instrument, range: range, now: now)

        case .thirtyDay:
            if let url = URL(string: "https://proxy.finance.qq.com/ifzqgtimg/appstock/app/newfqkline/get?param=\(qqDailyParam),day,,,30,qfq"),
               let res = try? transport.get(url: url, headers: [:], timeout: 7),
               res.statusCode == 200,
               let parsed = MarketFeedParsers.parseTencentDailyKline(
                res.data,
                code: qqDailyParam,
                instrumentID: instrument.id,
                range: .thirtyDay,
                barsCount: 30,
                now: now
               ) {
                return parsed
            }
            if let url = URL(string: "https://stock.finance.sina.com.cn/usstock/api/jsonp_v2.php/var%20t=/US_MinKService.getDailyK?symbol=\(sinaUSParam)"),
               let res = try? transport.get(url: url, headers: sinaHeaders, timeout: 8),
               res.statusCode == 200 {
                let text = MarketFeedParsers.decodeText(res.data)
                return MarketFeedParsers.parseSinaFuturesDailyKline(
                    text,
                    instrumentID: instrument.id,
                    range: .thirtyDay,
                    barsCount: 30,
                    now: now
                )
            }
            return nil
        }
    }

    private func fetchCNOrHKTrend(
        instrument: MarketInstrument,
        range: MarketRange,
        quote: MarketQuote?,
        now: Date
    ) -> MarketTrendSeries? {
        guard let code = instrument.tencentCode else { return nil }
        switch range {
        case .intraday:
            if let url = URL(string: "https://web.ifzq.gtimg.cn/appstock/app/minute/query?code=\(code)"),
               let res = try? transport.get(url: url, headers: [:], timeout: 7),
               res.statusCode == 200,
               let parsed = MarketFeedParsers.parseTencentMinuteTrend(
                res.data,
                code: code,
                instrumentID: instrument.id,
                fallbackPrevClose: quote?.previousClose,
                now: now
               ) {
                return parsed
            }
            return fetchEastmoneyTrendFallback(instrument: instrument, range: .intraday, now: now)

        case .fiveDay:
            if let url = URL(string: "https://web.ifzq.gtimg.cn/appstock/app/day/query?code=\(code)"),
               let res = try? transport.get(url: url, headers: [:], timeout: 7),
               res.statusCode == 200,
               let parsed = MarketFeedParsers.parseTencentFiveDayTrend(
                res.data,
                code: code,
                instrumentID: instrument.id,
                now: now
               ) {
                return parsed
            }
            return fetchEastmoneyTrendFallback(instrument: instrument, range: .fiveDay, now: now)

        case .thirtyDay:
            if let url = URL(string: "https://web.ifzq.gtimg.cn/appstock/app/fqkline/get?param=\(code),day,,,30,qfq"),
               let res = try? transport.get(url: url, headers: [:], timeout: 7),
               res.statusCode == 200,
               let parsed = MarketFeedParsers.parseTencentDailyKline(
                res.data,
                code: code,
                instrumentID: instrument.id,
                range: .thirtyDay,
                barsCount: 30,
                now: now
               ) {
                return parsed
            }
            return nil
        }
    }

    private func fetchEastmoneyTrendFallback(
        instrument: MarketInstrument,
        range: MarketRange,
        now: Date
    ) -> MarketTrendSeries? {
        guard let secID = instrument.eastmoneySecID else { return nil }
        let ndays = range == .fiveDay ? 5 : 1
        let urlStr = "https://push2his.eastmoney.com/api/qt/stock/trends2/get?fields1=f1,f2,f3,f5,f6,f8&fields2=f51,f52,f53&ut=fa5fd1943c7b386f172d6893dbfba10b&ndays=\(ndays)&iscr=0&secid=\(secID)"
        guard let url = URL(string: urlStr),
              let res = try? transport.get(url: url, headers: eastmoneyHeaders, timeout: 6),
              res.statusCode == 200 else {
            return nil
        }
        return MarketFeedParsers.parseEastmoneyTrends(res.data, instrumentID: instrument.id, range: range, now: now)
    }

    // MARK: - Search & Resolve Custom Watchlist Stock

    public func resolveStock(
        query rawQuery: String,
        marketFilter: String = "auto",
        now: Date = .now
    ) -> (instrument: MarketInstrument, quote: MarketQuote)? {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var candidates: [StockSearchCandidate] = []
        let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? trimmed

        // 1. Tencent smartbox (fast, reliable, zero IP throttling)
        if let qqURL = URL(string: "https://smartbox.gtimg.cn/s3/?v=2&q=\(encoded)&t=all"),
           let res = try? transport.get(url: qqURL, headers: [:], timeout: 5),
           res.statusCode == 200 {
            let text = MarketFeedParsers.decodeText(res.data)
            candidates.append(contentsOf: MarketFeedParsers.parseTencentSmartbox(text, marketFilter: marketFilter))
        }

        // 2. Eastmoney suggest fallback when smartbox returned nothing
        if candidates.isEmpty,
           let emURL = URL(string: "https://searchapi.eastmoney.com/api/suggest/get?input=\(encoded)&type=14&token=D43BF722C8E33BDC906FB84D85E326E8&count=5"),
           let res = try? transport.get(url: emURL, headers: eastmoneyHeaders, timeout: 5),
           res.statusCode == 200 {
            candidates.append(contentsOf: MarketFeedParsers.parseEastmoneySearch(res.data, marketFilter: marketFilter))
        }

        // 3. Deterministic direct code fallback
        if let direct = MarketFeedParsers.inferDirectCandidate(query: trimmed, marketFilter: marketFilter) {
            if !candidates.contains(where: { $0.sinaCode == direct.sinaCode }) {
                candidates.append(direct)
            }
        }

        // Validate candidates against live feeds so invalid symbols never enter the watchlist.
        for candidate in candidates.prefix(4) {
            let instrument = candidate.toInstrument()
            let fetched = fetchBatchQuotes(instruments: [instrument], now: now)
            if let quote = fetched.quotes[instrument.id] {
                return (instrument, quote)
            }
        }
        return nil
    }
}
