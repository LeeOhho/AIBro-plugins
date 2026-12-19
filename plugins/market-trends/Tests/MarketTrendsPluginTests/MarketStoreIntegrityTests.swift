import Foundation
import Testing
@testable import MarketTrendsCore

private func storeFixture(_ run: (MarketStore, URL) throws -> Void) throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = MarketStore()
    #expect(store.configure(dataDirectory: dir.path) == nil)
    try run(store, dir.appendingPathComponent("market-trends-state.v1.json"))
}

@Test func failedMarketWritesRollbackEveryUserChoiceAndAllowRetry() throws {
    try storeFixture { store, file in
        let item = try #require(PersistedMarketState.suggested.first)
        #expect(store.addWatchlist(item, quote: nil))
        store.setPinnedSymbolOverride(item.id)
        let before = store.state
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        store.setRange(.fiveDay)
        store.setGoldMode(.au9999)
        store.setPinnedSymbolOverride(nil)
        #expect(!store.addWatchlist(PersistedMarketState.suggested[1], quote: nil))
        #expect(!store.removeWatchlist(id: item.id))
        #expect(store.state == before)
        try FileManager.default.removeItem(at: file)
        #expect(store.removeWatchlist(id: item.id))
        let next = MarketStore()
        #expect(next.configure(dataDirectory: file.deletingLastPathComponent().path) == nil)
        #expect(next.state == store.state)
        #expect(next.state.watchlist.isEmpty)
        #expect(next.state.pinnedSymbolOverride == nil)
    }
}

@Test func malformedAndFutureMarketStateSurviveRefreshAndShutdown() throws {
    try storeFixture { store, file in
        let future = try JSONEncoder().encode(PersistedMarketState(schemaVersion: 8))
        for bytes in [Data("partial".utf8), future] {
            try bytes.write(to: file)
            #expect(store.configure(dataDirectory: file.deletingLastPathComponent().path) != nil)
            #expect(!store.updateCharts([], replacing: store.state.visibleCharts.map(\.id)))
            store.updateQuotes(["xau": MarketQuote(instrumentID: "xau", price: 9, source: "Fixture")])
            store.flushIfDirty(force: true)
            #expect(try Data(contentsOf: file) == bytes)
        }
    }
}

@Test func cachedMarketDataRejectsLateMislabeledAndRemovedSamples() throws {
    let store = MarketStore()
    let id = CoreInstruments.xau.id
    func sample(_ name: String, _ t: Double) -> MarketQuote {
        MarketQuote(instrumentID: name, price: t, source: "Fixture", fetchedAt: Date(timeIntervalSince1970: t))
    }
    func series(_ name: String, _ t: Double) -> MarketTrendSeries {
        MarketTrendSeries(instrumentID: name, range: .intraday, prices: [t, t], referencePrice: nil,
                          source: "Fixture", fetchedAt: Date(timeIntervalSince1970: t))
    }
    store.updateQuotes([id: sample(id, 20)])
    store.updateTrend(series(id, 20))
    store.updateQuotes([id: sample(id, 10)])
    store.updateTrend(series(id, 10))
    #expect(store.quote(for: id)?.price == 20)
    #expect(store.trend(for: id, range: .intraday)?.prices == [20, 20])
    store.updateQuotes([id: sample("spx", 30)])
    #expect(store.quote(for: id)?.price == 20)
    let item = try #require(PersistedMarketState.suggested.first)
    #expect(store.addWatchlist(item, quote: sample(item.id, 20)))
    #expect(store.removeWatchlist(id: item.id))
    store.updateQuotes([item.id: sample(item.id, 40)])
    store.updateTrend(series(item.id, 40))
    #expect(store.quote(for: item.id) == nil)
    #expect(store.trend(for: item.id, range: .intraday) == nil)
}
