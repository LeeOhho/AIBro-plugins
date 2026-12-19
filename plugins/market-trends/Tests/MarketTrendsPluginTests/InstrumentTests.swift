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
            if name == "market-mini" {
                let controls = try #require(blocks.first?["items"] as? [[String:Any]])
                #expect(controls.compactMap { $0["id"] as? String } == ["set-range-1d","set-range-5d","set-range-30d"])
                #expect(controls[0]["style"] as? String == "primary")
            }
            let panel = try #require(blocks.first { $0["id"] as? String == "market-series" }?["panel"] as? [String: Any])
            let rows = try #require(panel["items"] as? [[String: Any]])
            #expect(rows.count == state.visibleCharts.count)
            #expect(panel["title"] as? String == loc.t("自选行情", "Watchlist"))
            #expect(rows.first?["detail"] as? String == "15:59")
            #expect(rows.first?["tone"] as? String == "critical")
            let points = try #require(rows.first?["points"] as? [[String: Any]])
            #expect(points.count == limit)
            #expect(points.first?["label"] as? String == "09:30")
            #expect(points.last?["label"] as? String == "15:59")
            #expect(points.last?["tone"] as? String == "critical")
            try capture(name+suffix, doc)
        }
        let blocks = try #require(page["blocks"] as? [[String:Any]])
        let panel = try #require(blocks.first?["panel"] as? [String:Any])
        let actions = try #require(panel["actions"] as? [[String:Any]])
        #expect(actions.map { $0["id"] as? String } == ["chart-add"])
        let form = try #require(actions.first?["form"] as? [String:Any])
        #expect(form["submitOnChoice"] as? Bool == true)
        let fields = try #require(form["fields"] as? [[String:Any]])
        #expect(fields.first?["kind"] as? String == "choice")
        let choices = try #require(fields.first?["choices"] as? [[String:String]])
        #expect(choices.compactMap { $0["value"] } == ["au9999","us_aapl","us_nvda","us_msft"])
        #expect(page["headerActions"] == nil)
        try capture("market-add"+suffix, form)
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

@Test func missingQuotesStayDistinctFromEmptyChartsAndRealZeroChange() throws {
    var state = PersistedMarketState()
    let symbols = state.visibleCharts
    let first = symbols[0]
    let now = Date(timeIntervalSince1970:1_797_100_000)
    state.cachedQuotes[first.id] = MarketQuote(instrumentID:first.id,price:100,previousClose:100,source:"Fixture",quoteTimeText:"15:59",fetchedAt:now)
    let missed = Set(symbols.map(\.id))
    for l in [MarketLocale.en,.zhHans] {
        let suffix = l == .en ? "-en" : ""
        let page = MarketPresenter.pageDocument(state:state,options:MarketOptions(),sourceLabel:"Fixture",banner:nil,
            locale:l,lastSyncAt:now,now:now,instruments:true,missed:missed)
        let mini = MarketPresenter.popoverDocument(state:state,options:MarketOptions(),locale:l,now:now,instruments:true,missed:missed)
        for sample in [page,mini] {
            let blocks = try #require(sample["blocks"] as? [[String:Any]])
            let panel = try #require(blocks.first { $0["id"] as? String == "market-series" }?["panel"] as? [String:Any])
            #expect(blocks.contains { $0["id"] as? String == "market-note" })
            let groups = try #require(panel["items"] as? [[String:Any]])
            #expect((groups[0]["detail"] as? String)?.contains(l.t("缓存","Cached")) == true)
            #expect((groups[0]["detail"] as? String)?.contains("-") == true)
            #expect(groups[0]["subtitle"] as? String == first.symbol)
            #expect(groups[0]["points"] == nil && groups[0]["badge"] != nil)
            #expect(groups[1]["value"] as? String == "—" && groups[1]["badge"] == nil)
            #expect(groups[1]["detail"] as? String == l.t("暂无报价","No quote"))
            #expect(!String(describing:sample).contains("5 core trackers"))
        }
        try capture("market-offline"+suffix,page)
        try capture("market-offline-mini"+suffix,mini)
    }
}

@Test("A closed-market timer reaches the next opening minute without waiting five more minutes")
func closedMarketsDoNotOversleepOpening() throws {
    let sh = try #require(CoreInstruments.all.first { $0.market == .cnIndex })
    let now = try #require(ISO8601DateFormatter().date(from: "2026-12-07T09:24:25+08:00"))
    func next(_ offset: Double, active: Bool) -> Double {
        MarketSchedule.nextPollInterval(for: [sh], isUIActive: active, at: now.addingTimeInterval(offset))
    }
    #expect(next(-3600, active: true) == 300)
    #expect(next(0, active: true) == 35)
    #expect(next(35, active: true) == 5)
    #expect(next(35, active: false) == 15)
}

@Test func directWatchlistSelectionAllowsBothGoldSymbolsAndAnEmptyListAcrossRestart() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = MarketStore()
    #expect(store.configure(dataDirectory:dir.path) == nil)
    let first = store.state.visibleCharts.map(\.id)
    let next = first + ["au9999","us_nvda"]
    #expect(!store.updateCharts(["unknown"], replacing:first))
    #expect(!store.updateCharts(["spx","spx"], replacing:first))
    #expect(store.updateCharts(next, replacing:first))
    #expect(store.allTrackedInstruments.map(\.id) == next)
    #expect(!store.updateCharts([], replacing:first))
    #expect(store.updateCharts([], replacing:next))
    let restored = MarketStore()
    #expect(restored.configure(dataDirectory:dir.path) == nil)
    #expect(restored.state.visibleCharts.isEmpty)
    #expect(restored.allTrackedInstruments.isEmpty)
    let page = MarketPresenter.pageDocument(state:restored.state, options:MarketOptions(), sourceLabel:"", banner:nil,
                                           locale:.zhHans,lastSyncAt:nil,instruments:true)
    let blocks = try #require(page["blocks"] as? [[String:Any]])
    #expect(blocks.map { $0["id"] as? String } == ["chart-empty"])
    try capture("market-empty",page)
    #expect(restored.updateCharts(next, replacing:[]))
    #expect(restored.state.visibleCharts.map(\.id) == next)
}

@Test func priceDirectionNeverUsesTheInterfaceAccent() {
    for convention in [PriceColorConvention.redUp, .greenUp] {
        #expect(MarketPresenter.semanticTone(changePercent: nil, convention: convention) == "neutral")
        #expect(MarketPresenter.semanticTone(changePercent: 0, convention: convention) == "neutral")
        #expect(MarketPresenter.semanticTone(changePercent: 0.4, convention: convention) == (convention == .redUp ? "critical" : "success"))
        #expect(MarketPresenter.semanticTone(changePercent: -1, convention: convention) == (convention == .redUp ? "success" : "critical"))
    }
}
