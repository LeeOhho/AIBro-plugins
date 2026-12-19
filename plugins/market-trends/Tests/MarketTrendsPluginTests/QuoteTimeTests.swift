import Foundation
import Testing
@testable import MarketTrendsCore

@Test func menuTimesFollowQuotesNotRenders() throws {
    let now = Date(timeIntervalSince1970: 1_797_100_000)
    let stamp = DateFormatter()
    stamp.locale = Locale(identifier: "en_US_POSIX")
    stamp.dateFormat = "MM-dd HH:mm"
    for locale in [MarketLocale.en, .zhHans] {
        var state = PersistedMarketState()
        let first = try #require(state.visibleCharts.first)
        let missed = Set(state.visibleCharts.map(\.id))
        func tip(_ dt: Double, missed: Set<String>) throws -> String {
            let payload = MarketPresenter.menuBarPayload(state: state, options: MarketOptions(), locale: locale,
                                                         now: now.addingTimeInterval(dt), missed: missed)
            return try #require(payload["tooltip"] as? String)
        }
        let empty = try tip(0, missed: missed)
        #expect(try tip(60, missed: missed) == empty)
        #expect(empty.split(separator: "\n").allSatisfy { $0.hasSuffix(" —") })
        let fetched = now.addingTimeInterval(-3600)
        state.cachedQuotes[first.id] = MarketQuote(instrumentID: first.id, price: 100, previousClose: 100,
            source: "Fixture", quoteTimeText: "15:59", fetchedAt: fetched)
        let cached = try tip(0, missed: missed)
        #expect(try tip(60, missed: missed) == cached)
        #expect(cached.contains(locale.t("缓存", "Cached") + " · " + stamp.string(from: fetched)))
        let fresh = try tip(0, missed: [])
        #expect(fresh.contains("15:59"))
        #expect(!fresh.contains(locale.t("缓存", "Cached")))
        state.cachedQuotes[first.id] = MarketQuote(instrumentID: first.id, price: 101, previousClose: 100,
            source: "Fixture", quoteTimeText: nil, fetchedAt: now)
        #expect(try tip(60, missed: []).contains(stamp.string(from: now)))
    }
}
