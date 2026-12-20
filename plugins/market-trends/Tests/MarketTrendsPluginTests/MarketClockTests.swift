import Foundation
import Testing
@testable import MarketTrendsCore

private typealias Row = [String: Any]

private final class MarketFixture: @unchecked Sendable {
    let now = Date(timeIntervalSince1970: 1_797_100_000)
    private var result: Row = [:]
    private lazy var server = MarketTrendsServer(store: store, writer: { [weak self] value in
        if let reply = value["result"] as? Row { self?.result = reply }
    }, enableTimers: false)
    private let store: MarketStore
    private let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    init(_ state: PersistedMarketState) {
        store = MarketStore(initialState: state)
        _ = send("plugin.handshake", ["hostCapabilities":["ui.instrument","ui.instrument.timeAxis"],
                                   "locale":"zh-Hans", "dataDirectory":dir.path])
    }
    deinit { try? FileManager.default.removeItem(at: dir) }
    func send(_ method: String, _ params: Row = [:]) -> Row {
        result = [:]
        server.handleMessageSync(["method":method, "params":params, "id":7], now:now)
        return result
    }
    func blocks(_ method: String = "page.render") -> [Row] {
        send(method)["blocks"] as? [Row] ?? []
    }
    func action(_ key: String, _ id: String) {
        _ = send("page.action", ["actionId":key, "payload":["instrumentId":id]])
    }
    func panel(_ method: String = "page.render") throws -> Row {
        try #require(blocks(method).first { $0["id"] as? String == "market-series" }?["panel"] as? Row)
    }
    func rows(_ method: String = "page.render") throws -> [Row] {
        let all = try panel(method)
        return try #require(all["items"] as? [Row])
    }
}

private func series(_ id: String, _ prices: [Double], _ clocks: [String], _ previous: Double?,
                    _ range: MarketRange = .intraday) -> MarketTrendSeries {
    MarketTrendSeries(instrumentID:id, range:range, prices:prices, sampleLabels:clocks,
                      referencePrice:previous, source:"fixture", fetchedAt:Date(timeIntervalSince1970: 1_797_100_000))
}

@Test func timelineKeepsQuoteAndSampleIndependentAcrossSessions() throws {
    var state = PersistedMarketState(goldMode:.au9999)
    state.cachedQuotes["ndx"] = MarketQuote(instrumentID:"ndx", price:27_826.76, previousClose:27_406.29,
        source:"fixture", quoteTimeText:"2026-12-18 17:15:00")
    for data in [
        series("ndx",[27_601,27_829.20],["15:55","16:00"],27_406.29),
        series("hsi",[10,11,12,13,14,15],["1158","1159","1300","1558","1559","1831"],nil),
        series("au9999",[791,792,793,790],["23:58","23:59","00:00","00:02"],792.82)
    ] {
        state.cachedTrends[PersistedMarketState.trendKey(instrumentID:data.instrumentID,range:.intraday)] = data
    }
    let fixture = MarketFixture(state)
    for method in ["page.render","popover.render"] {
        #expect(try fixture.panel(method)["choices"] == nil)
        #expect(!fixture.blocks(method).contains { ["market-note","market-popover-range"].contains($0["id"] as? String ?? "") })
        let rows = try fixture.rows(method)
        let ndx = try #require(rows.first { $0["id"] as? String == "ndx" })
        #expect(ndx["value"] as? String == "27,826.76")
        #expect(ndx["badge"] as? String == "+1.53%")
        #expect((ndx["detail"] as? String)?.hasSuffix("17:15") == true)
        #expect(ndx["unit"] as? String == "点")
        #expect(ndx["actions"] == nil)
        let last = try #require((ndx["points"] as? [Row])?.last)
        #expect(last["label"] as? String == "16:00")
        #expect(last["text"] as? String == "27,829.20")
        #expect(last["change"] as? String == "+1.54%")
        let hsi = try #require(rows.first { $0["id"] as? String == "hsi" })
        #expect(hsi["value"] as? String == "—" && hsi["badge"] == nil)
        let points = try #require(hsi["points"] as? [Row])
        #expect(points.allSatisfy { $0["change"] == nil })
        #expect(points.compactMap { $0["breakBefore"] as? Bool == true ? $0["label"] as? String : nil }
                == ["13:00","15:58","18:31"])
        let au = try #require(rows.first)
        #expect(au["unit"] as? String == "元/克")
        let gold = try #require(au["points"] as? [Row])
        #expect(gold.compactMap { $0["position"] as? Double } == [0,0.25,0.5,1])
    }
}

@Test func chartRemovalUsesNeighbourAndUndoRestoresPositionAndSelection() throws {
    var state = PersistedMarketState()
    state.chartOrder = ["xau","ndx","hsi","spx"]
    for id in state.chartOrder ?? [] {
        state.cachedTrends[PersistedMarketState.trendKey(instrumentID:id,range:.intraday)] = series(id,[10,11],["10:00","10:01"],9)
    }
    let fixture = MarketFixture(state)
    fixture.action("inspect-series","ndx")
    fixture.action("chart-remove","ndx")
    func selected() throws -> String? {
        try fixture.rows("popover.render").first { $0["selected"] as? Bool == true }?["id"] as? String
    }
    #expect(try selected() == "hsi")
    let panel = try #require(fixture.blocks().first?["panel"] as? Row)
    let payload = try #require((panel["actions"] as? [Row])?.first?["payload"] as? Row)
    _ = fixture.send("page.action",["actionId":"chart-undo","payload":payload])
    #expect(try selected() == "ndx")
    #expect(try fixture.rows().compactMap { $0["id"] as? String } == state.chartOrder)
    fixture.action("inspect-series","spx")
    fixture.action("chart-remove","spx")
    #expect(try selected() == "hsi")
}

@Test func periodUsesObservedFirstPriceAndKeepsVisibleExtremes() throws {
    var state = PersistedMarketState(selectedRange:.fiveDay)
    state.chartOrder = ["ndx"]
    state.cachedQuotes["ndx"] = MarketQuote(instrumentID:"ndx",price:139, previousClose:125,source:"fixture",quoteTimeText:"16:10")
    var data = [Double](repeating:100,count:1000)
    data[7] = 300
    data[132] = 2
    data[999] = 140
    var times: [String] = []
    for i in 0..<1000 {
        let minute = i % 200
        times.append(String(format:"202612%02d %02d%02d", 14+i/200,9+minute/60,minute%60))
    }
    state.cachedTrends[PersistedMarketState.trendKey(instrumentID:"ndx", range:.fiveDay)] =
        series("ndx",data,times,75,.fiveDay)
    let fixture = MarketFixture(state)
    let choices = try #require(try fixture.panel()["choices"] as? [Row])
    #expect(choices.compactMap { $0["id"] as? String } == ["set-range-1d","set-range-5d"])
    for method in ["page.render","popover.render"] {
        let first = try #require(try fixture.rows(method).first)
        #expect(first["value"] as? String == "139.00")
        #expect(first["reference"] as? String == "期初 100.00")
        #expect(first["badge"] as? String == "+39.00%")
        let points = try #require(first["points"] as? [Row])
        #expect(points.count <= (method == "page.render" ? 256 : 96))
        #expect(points.filter { $0["breakBefore"] as? Bool == true }.count == 4)
        let values = points.compactMap { $0["amount"] as? Double }
        #expect(values.min() == 2 && values.max() == 300)
        #expect(points.first?["change"] as? String == "0.00%")
        #expect(points.last?["change"] as? String == "+40.00%")
    }
}

@Test func goldUsesOnlyExactInstrumentWithoutAnchoringBarsToLivePrice() throws {
    struct GoldFeed: MarketHTTPTransport {
        let returned: String
        func get(url: URL, headers: [String:String], timeout:TimeInterval) throws -> HTTPResponseData {
            if url.absoluteString.contains("symbol=AU0") {
                Issue.record("AU futures cannot represent an SGE spot observation")
                return HTTPResponseData(statusCode:503,data:Data())
            }
            if url.absoluteString.contains("symbol=XAU") {
                let sample = #"var t=([{"d":"2026-12-17","c":"3900"},{"d":"2026-12-18","c":"3920"}])"#
                return .init(statusCode:200,data:Data(sample.utf8))
            }
            #expect(url.query?.contains("secid=118.AU9999") == true)
            if url.path.hasSuffix("/kline/get") {
                let sample = #"{"data":{"code":"AU9999","market":118,"klines":["2026-12-17,787,784","2026-12-18,788,790"]}}"#
                return .init(statusCode:200,data:Data(sample.utf8))
            }
            let sample = #"{"data":{"code":"\#(returned)","market":118,"preClose":795,"trends":["2026-12-18 21:00,787,787","2026-12-18 21:01,788,788"]}}"#
            return .init(statusCode:200,data:Data(sample.utf8))
        }
    }
    let engine = MarketDataFetcher(transport:GoldFeed(returned:"AU9999"))
    let spot = MarketQuote(instrumentID:"au9999",price:792,previousClose:795,source:"fixture")
    let au = engine.fetchTrend(for:CoreInstruments.au9999,range:.intraday,currentQuote:spot)
    #expect(au?.prices == [787,788])
    let daily = engine.fetchTrend(for:CoreInstruments.au9999,range:.thirtyDay,currentQuote:spot)
    #expect(daily?.prices == [784,790])
    let wrong = MarketDataFetcher(transport:GoldFeed(returned:"XAU"))
    #expect(wrong.fetchTrend(for:CoreInstruments.au9999,range:.intraday,currentQuote:spot) == nil)
    let xau = MarketQuote(instrumentID:"xau",price:3924,previousClose:3900,source:"fixture")
    let global = engine.fetchTrend(for:CoreInstruments.xau,range:.fiveDay,currentQuote:xau)
    #expect(global?.prices == [3900,3920])

    var state = PersistedMarketState(goldMode:.au9999)
    state.cachedQuotes["au9999"] = spot
    state.cachedTrends["au9999|1d"] = MarketTrendSeries(instrumentID:"au9999",range:.intraday,prices:[790,792],
        sampleLabels:["21:00","21:01"], referencePrice:795, source:"sina")
    let fixture = MarketFixture(state)
    let rows = try fixture.rows()
    #expect(rows.first?["points"] == nil)
    #expect(rows.first?["value"] as? String == "¥792.00")
}

@Test func cachedQuoteKeepsItsAcquisitionTimeOnBothSurfaces() throws {
    let now = Date(timeIntervalSince1970: 1_797_100_000)
    let fetched = now.addingTimeInterval(-86_400)
    let stamp = DateFormatter()
    stamp.locale = Locale(identifier:"en_US_POSIX")
    stamp.dateFormat = "MM-dd HH:mm"
    var state = PersistedMarketState(selectedRange:.fiveDay)
    state.chartOrder = ["ndx"]
    state.cachedQuotes["ndx"] = MarketQuote(instrumentID:"ndx",price:98,previousClose:90,
        source:"fixture",quoteTimeText:"16:10",fetchedAt:fetched)
    state.cachedTrends[PersistedMarketState.trendKey(instrumentID:"ndx",range:.fiveDay)] =
        series("ndx",[100,102],["20261209 1600","20261210 1600"],90,.fiveDay)
    for locale in [MarketLocale.zhHans,.en] {
        for mini in [true,false] {
            func row(_ missed:Set<String>) throws -> Row {
                let doc = mini
                    ? MarketPresenter.popoverDocument(state:state,options:.init(),locale:locale,now:now,instruments:true,missed:missed,timeAxis:true)
                    : MarketPresenter.pageDocument(state:state,options:.init(),sourceLabel:"fixture",banner:nil,locale:locale,lastSyncAt:now,now:now,instruments:true,missed:missed,timeAxis:true)
                let blocks = try #require(doc["blocks"] as? [Row])
                let panel = try #require(blocks.first { $0["id"] as? String == "market-series" }?["panel"] as? Row)
                return try #require((panel["items"] as? [Row])?.first)
            }
            let stale = try row(["ndx"])
            let current = try row([])
            #expect(stale["detail"] as? String != current["detail"] as? String)
            #expect((stale["detail"] as? String)?.contains(stamp.string(from:fetched)) == true)
            #expect(current["detail"] as? String == "16:10")
            #expect(stale["badge"] as? String == "-2.00%")
            #expect(stale["tone"] as? String == current["tone"] as? String)
            let points = try #require(stale["points"] as? [Row])
            #expect(points.last?["change"] as? String == "+2.00%")
        }
    }
}
