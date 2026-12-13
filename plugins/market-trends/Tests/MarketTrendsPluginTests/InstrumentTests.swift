import Foundation
import Testing
@testable import MarketTrendsCore

@Test func cursorUsesObservedPairsAndCapsPoints() throws {
    let payload = Data(#"{"data":{"sh000001":{"data":{"data":["0930 1 1","0931 -- 1","0932 2 2"]}}}}"#.utf8)
    let trend = MarketFeedParsers.parseTencentMinuteTrend(payload, code: "sh000001", instrumentID: "demo", fallbackPrevClose: 1)
    #expect(trend?.prices == [1,2])
    #expect(trend?.sampleLabels == ["0930","0932"])
    var state = PersistedMarketState()
    let labels = (0..<390).map { String(format: "%02d%02d", ($0+570)/60, ($0+570)%60) }
    for (i, inst) in CoreInstruments.all.enumerated() {
        let start = 2300 + Double(i)*530
        let prices: [Double] = (0..<390).map { k -> Double in
            let x = Double(k)
            let offset = sin(x/14)*6 + sin(x/2)*2.2
            return start + x * 0.07 + offset
        }
        state.cachedQuotes[inst.id] = MarketQuote(instrumentID: inst.id, price: prices.last!, previousClose: start, source: "Fixture", quoteTimeText: "15:59")
        let key = PersistedMarketState.trendKey(instrumentID: inst.id, range: .intraday)
        state.cachedTrends[key] = MarketTrendSeries(instrumentID: inst.id, range: .intraday, prices: prices,
                                                    sampleLabels: labels, referencePrice: start, source: "Fixture")
    }
    for loc in [MarketLocale.zhHans, .en] {
        let options = MarketOptions()
        let suffix = loc == .en ? "-en" : ""
        let page = MarketPresenter.pageDocument(state: state, options: options, sourceLabel: "Fixture", banner: nil, locale: loc, lastSyncAt: .now, instruments: true)
        let mini = MarketPresenter.popoverDocument(state: state, options: options, locale: loc, instruments: true)
        for (name, doc, limit) in [("market", page, 256), ("market-mini", mini, 96)] {
            let blocks = try #require(doc["blocks"] as? [[String: Any]])
            let panel = try #require(blocks.first?["panel"] as? [String: Any])
            let rows = try #require(panel["items"] as? [[String: Any]])
            let points = try #require(rows.first?["points"] as? [[String: Any]])
            #expect(points.count == limit)
            #expect(points.first?["label"] as? String == "09:30")
            #expect(points.last?["label"] as? String == "15:59")
            try capture(name+suffix, doc)
        }
        let edit = MarketPresenter.pageDocument(state: state, options: options, sourceLabel: "Fixture", banner: nil, locale: loc, lastSyncAt: .now, instruments: true, editing: true)
        try capture("market-manage"+suffix, edit)
        let actions = try #require(page["headerActions"] as? [[String:Any]])
        let form = try #require(actions.first?["form"] as? [String:Any])
        let fields = try #require(form["fields"] as? [[String:Any]])
        #expect(fields.first?["kind"] as? String == "multiChoice")
        #expect(fields.first?["required"] as? Bool == true)
        try capture("market-edit"+suffix, form)
    }
}

private func capture(_ key: String, _ document: [String: Any]) throws {
    let bytes = try JSONSerialization.data(withJSONObject: document)
    #expect(bytes.count < 4_194_304)
    guard let path = ProcessInfo.processInfo.environment["AIBRO_REVIEW_DIR"] else { return }
    let root = URL(fileURLWithPath: path, isDirectory: true)
    try bytes.write(to: root.appendingPathComponent(key + ".json"), options: .atomic)
}

@Test func watchlistSelectionDoesNotDeleteOrUnpinSymbols() throws {
    let store = MarketStore()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    #expect(store.configure(dataDirectory: directory.path) == nil)
    store.setPinnedSymbolOverride("ndx")
    let offered = store.state.chartOptions.map(\.id)
    #expect(!store.setVisibleCharts([], offered: offered))
    #expect(!store.setVisibleCharts(["invalid"], offered: offered))
    #expect(!store.setVisibleCharts(["xau"], offered: ["xau"]))
    #expect(!store.setVisibleCharts(["xau", "xau"], offered: offered))
    #expect(store.setVisibleCharts(["spx"], offered: offered))
    #expect(store.state.visibleCharts.map(\.id) == ["spx"])
    #expect(store.state.pinnedSymbolOverride == "ndx")
    let restored = MarketStore()
    #expect(restored.configure(dataDirectory: directory.path) == nil)
    #expect(restored.state.visibleCharts.map(\.id) == ["spx"])
    #expect(restored.setVisibleCharts(offered, offered: offered))
    #expect(restored.state.hiddenChartIDs == nil)
    let legacy = try JSONDecoder().decode(PersistedMarketState.self, from: JSONEncoder().encode(restored.state))
    #expect(legacy.visibleCharts.map(\.id) == offered)
}
