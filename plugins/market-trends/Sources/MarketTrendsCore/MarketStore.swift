import Foundation

/// Atomic JSON store living exclusively inside the host-assigned plugin `dataDirectory`.
public final class MarketStore: @unchecked Sendable {
    public private(set) var state: PersistedMarketState
    private var fileURL: URL?
    private var isDirty = false
    private var lastFlushAt: Date = .distantPast

    public init(initialState: PersistedMarketState = PersistedMarketState()) {
        self.state = initialState
    }

    @discardableResult
    public func configure(dataDirectory: String?) -> String? {
        guard let dataDirectory, !dataDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            fileURL = nil
            return nil
        }
        let dirURL = URL(fileURLWithPath: dataDirectory, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
        } catch {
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
            self.state = try decoder.decode(PersistedMarketState.self, from: data)
            return nil
        } catch {
            return "Could not decode cached state; starting fresh."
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
        let previous = state.chartOrder
        let wasDirty = isDirty
        state.chartOrder = ids
        isDirty = true
        flushIfDirty(force: true)
        if fileURL != nil && isDirty {
            state.chartOrder = previous
            isDirty = wasDirty
            return false
        }
        return true
    }

    public func setRange(_ range: MarketRange) {
        guard state.selectedRange != range else { return }
        state.selectedRange = range
        isDirty = true
        flushIfDirty(force: true)
    }

    @discardableResult
    func setVisibleCharts(_ ids: [String], offered: [String]) -> Bool {
        let known = state.chartOptions.map(\.id)
        let visible = Set(ids)
        guard offered == known, !ids.isEmpty, visible.count == ids.count,
              visible.isSubset(of: known) else { return false }
        let hidden = known.filter { !visible.contains($0) }
        let old = state.hiddenChartIDs
        state.hiddenChartIDs = hidden.isEmpty ? nil : hidden
        isDirty = true
        flushIfDirty(force: true)
        if fileURL != nil && isDirty {
            state.hiddenChartIDs = old
            return false
        }
        return true
    }

    public func setGoldMode(_ mode: GoldQuoteMode) {
        guard state.goldMode != mode else { return }
        state.hiddenChartIDs?.removeAll { $0 == CoreInstruments.xau.id || $0 == CoreInstruments.au9999.id }
        state.goldMode = mode
        isDirty = true
        flushIfDirty(force: true)
    }

    public func setPinnedSymbolOverride(_ id: String?) {
        guard state.pinnedSymbolOverride != id else { return }
        state.pinnedSymbolOverride = id
        isDirty = true
        flushIfDirty(force: true)
    }

    @discardableResult
    public func addWatchlist(_ instrument: MarketInstrument, quote: MarketQuote?) -> Bool {
        if CoreInstruments.byID(instrument.id) != nil {
            return false
        }
        if let idx = state.watchlist.firstIndex(where: { $0.id == instrument.id || $0.sinaCode == instrument.sinaCode }) {
            state.watchlist[idx] = instrument
        } else {
            guard state.watchlist.count < 30 else { return false }
            state.watchlist.insert(instrument, at: 0)
        }
        if let quote {
            state.cachedQuotes[instrument.id] = quote
        }
        isDirty = true
        flushIfDirty(force: true)
        return true
    }

    @discardableResult
    public func removeWatchlist(id: String) -> Bool {
        let before = state.watchlist.count
        state.watchlist.removeAll { $0.id == id }
        guard state.watchlist.count != before else { return false }
        if state.pinnedSymbolOverride == id {
            state.pinnedSymbolOverride = nil
        }
        state.hiddenChartIDs?.removeAll { $0 == id }
        state.cachedQuotes.removeValue(forKey: id)
        for range in MarketRange.allCases {
            state.cachedTrends.removeValue(forKey: PersistedMarketState.trendKey(instrumentID: id, range: range))
        }
        isDirty = true
        flushIfDirty(force: true)
        return true
    }

    public func updateQuotes(_ quotes: [String: MarketQuote], now: Date = .now) {
        guard !quotes.isEmpty else { return }
        for (id, quote) in quotes {
            state.cachedQuotes[id] = quote
        }
        isDirty = true
        flushIfDirty(now: now, minInterval: 60)
    }

    public func updateTrend(_ series: MarketTrendSeries, now: Date = .now) {
        let key = PersistedMarketState.trendKey(instrumentID: series.instrumentID, range: series.range)
        state.cachedTrends[key] = series
        isDirty = true
        flushIfDirty(now: now, minInterval: 60)
    }

    public func quote(for id: String) -> MarketQuote? {
        state.cachedQuotes[id]
    }

    public func trend(for id: String, range: MarketRange) -> MarketTrendSeries? {
        state.cachedTrends[PersistedMarketState.trendKey(instrumentID: id, range: range)]
    }

    public func flushIfDirty(now: Date = .now, minInterval: TimeInterval = 0, force: Bool = false) {
        guard isDirty, let fileURL else { return }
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
            // Best-effort local persistence; keep in-memory state intact.
        }
    }
}
