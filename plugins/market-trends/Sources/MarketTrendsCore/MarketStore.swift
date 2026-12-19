import Foundation

/// Atomic JSON store living exclusively inside the host-assigned plugin `dataDirectory`.
public final class MarketStore: @unchecked Sendable {
    public private(set) var state: PersistedMarketState
    private var fileURL: URL?
    private var isDirty = false
    private var writeBlocked = false
    private var lastFlushAt: Date = .distantPast

    public init(initialState: PersistedMarketState = PersistedMarketState()) {
        self.state = initialState
    }

    @discardableResult
    public func configure(dataDirectory: String?) -> String? {
        fileURL = nil
        isDirty = false
        lastFlushAt = .distantPast
        writeBlocked = false
        guard let dataDirectory, !dataDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        let dirURL = URL(fileURLWithPath: dataDirectory, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        } catch {
            writeBlocked = true
            return "Could not create data directory: \(error.localizedDescription)"
        }
        let target = dirURL.appendingPathComponent("market-trends-state.v1.json")
        self.fileURL = target
        guard FileManager.default.fileExists(atPath: target.path) else {
            return nil
        }
        do {
            let data = try Data(contentsOf: target)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let loaded = try decoder.decode(PersistedMarketState.self, from: data)
            guard loaded.schemaVersion == 1 else {
                writeBlocked = true
                return "Unsupported market state version."
            }
            state = loaded
            return nil
        } catch {
            writeBlocked = true
            return "Could not read market state."
        }
    }

    public var allTrackedInstruments: [MarketInstrument] {
        if state.chartOrder != nil { return state.visibleCharts }
        return CoreInstruments.all + state.watchlist
    }

    /// Accept only IDs currently offered, and reject a stale undo or a failed atomic write.
    func updateCharts(_ ids: [String], replacing expected: [String]) -> Bool {
        let known = Set(state.candidates.map(\.id))
        guard state.visibleCharts.map(\.id) == expected, ids.count <= 36, ids.count == Set(ids).count,
              Set(ids).isSubset(of: known) else { return false }
        return commit { $0.chartOrder = ids }
    }

    // Only quote caches can be written later. User actions must survive a restart
    // before they are acknowledged, including changes that affect several fields.
    private func commit(_ mutate: (inout PersistedMarketState) -> Void) -> Bool {
        guard !writeBlocked else { return false }
        let before = state
        let wasDirty = isDirty
        mutate(&state)
        isDirty = true
        flushIfDirty(force: true)
        if fileURL != nil && isDirty {
            state = before
            isDirty = wasDirty
            return false
        }
        return true
    }

    @discardableResult
    public func setRange(_ range: MarketRange) -> Bool {
        state.selectedRange == range || commit { $0.selectedRange = range }
    }

    @discardableResult
    func setVisibleCharts(_ ids: [String], offered: [String]) -> Bool {
        let known = state.chartOptions.map(\.id)
        let visible = Set(ids)
        guard offered == known, !ids.isEmpty, visible.count == ids.count,
              visible.isSubset(of: known) else { return false }
        let hidden = known.filter { !visible.contains($0) }
        return commit { $0.hiddenChartIDs = hidden.isEmpty ? nil : hidden }
    }

    @discardableResult
    public func setGoldMode(_ mode: GoldQuoteMode) -> Bool {
        guard state.goldMode != mode else { return true }
        return commit { next in
            next.hiddenChartIDs?.removeAll { $0 == CoreInstruments.xau.id || $0 == CoreInstruments.au9999.id }
            next.goldMode = mode
        }
    }

    @discardableResult
    public func setPinnedSymbolOverride(_ id: String?) -> Bool {
        if let id, !state.candidates.contains(where: { $0.id == id }) { return false }
        return state.pinnedSymbolOverride == id || commit { $0.pinnedSymbolOverride = id }
    }

    @discardableResult
    public func addWatchlist(_ instrument: MarketInstrument, quote: MarketQuote?) -> Bool {
        guard CoreInstruments.byID(instrument.id) == nil else { return false }
        let index = state.watchlist.firstIndex { $0.id == instrument.id || $0.sinaCode == instrument.sinaCode }
        guard index != nil || state.watchlist.count < 30 else { return false }
        return commit { next in
            if let index { next.watchlist[index] = instrument }
            else { next.watchlist.insert(instrument, at: 0) }
            if let quote, quote.isUsable(for: instrument.id, after: next.cachedQuotes[instrument.id]) {
                next.cachedQuotes[instrument.id] = quote
            }
        }
    }

    @discardableResult
    public func removeWatchlist(id: String) -> Bool {
        guard state.watchlist.contains(where: { $0.id == id }) else { return false }
        return commit { next in
            next.watchlist.removeAll { $0.id == id }
            if next.pinnedSymbolOverride == id { next.pinnedSymbolOverride = nil }
            next.chartOrder?.removeAll { $0 == id }
            next.hiddenChartIDs?.removeAll { $0 == id }
            next.cachedQuotes.removeValue(forKey: id)
            for range in MarketRange.allCases {
                next.cachedTrends.removeValue(forKey: PersistedMarketState.trendKey(instrumentID: id, range: range))
            }
        }
    }

    @discardableResult
    public func updateQuotes(_ quotes: [String: MarketQuote], now: Date = .now) -> Set<String> {
        let tracked = Set(CoreInstruments.quoteBatch(allTrackedInstruments).map(\.id))
        var accepted = Set<String>()
        for (id, quote) in quotes where tracked.contains(id) && quote.isUsable(for: id, after: state.cachedQuotes[id]) {
            state.cachedQuotes[id] = quote
            accepted.insert(id)
        }
        guard !accepted.isEmpty else { return [] }
        isDirty = true
        flushIfDirty(now: now, minInterval: 60)
        return accepted
    }

    @discardableResult
    public func updateTrend(_ series: MarketTrendSeries, now: Date = .now) -> Bool {
        let key = PersistedMarketState.trendKey(instrumentID: series.instrumentID, range: series.range)
        guard allTrackedInstruments.contains(where: { $0.id == series.instrumentID }),
              !series.prices.isEmpty, series.prices.allSatisfy(\.isFinite),
              series.fetchedAt >= (state.cachedTrends[key]?.fetchedAt ?? .distantPast) else { return false }
        state.cachedTrends[key] = series
        isDirty = true
        flushIfDirty(now: now, minInterval: 60)
        return true
    }

    public func quote(for id: String) -> MarketQuote? {
        state.cachedQuotes[id]
    }

    public func trend(for id: String, range: MarketRange) -> MarketTrendSeries? {
        state.cachedTrends[PersistedMarketState.trendKey(instrumentID: id, range: range)]
    }

    public func flushIfDirty(now: Date = .now, minInterval: TimeInterval = 0, force: Bool = false) {
        guard !writeBlocked, isDirty, let fileURL else { return }
        if !force, minInterval > 0, now.timeIntervalSince(lastFlushAt) < minInterval {
            return
        }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(state)
            try data.write(to: fileURL, options: [.atomic])
            isDirty = false
            lastFlushAt = now
        } catch {
            // Leave dirty for cache retry. commit rolls user changes back.
        }
    }
}

private extension MarketQuote {
    func isUsable(for id: String, after previous: MarketQuote?) -> Bool {
        instrumentID == id && price.isFinite && price > 0 && fetchedAt >= (previous?.fetchedAt ?? .distantPast)
            && [previousClose, change, changePercent, dayHigh, dayLow].compactMap { $0 }.allSatisfy(\.isFinite)
    }
}
