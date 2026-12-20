import Darwin
import Foundation

/// Resident JSON-RPC 2.0 stdio server for `com.aibro.plugin.market-trends` (投资趋势).
///
/// Concurrency & Reliability:
/// - `plugin.handshake` returns immediately with local cached state; live network sync runs asynchronously on `fetchQueue`.
/// - Adaptive polling throttles to 15s while watched markets are open and automatically backs off to 5m during weekend closure.
/// - `plugin.shutdown` stops timers and flushes local state cleanly so host teardown never hangs.
public final class MarketTrendsServer: @unchecked Sendable {
    public typealias LineWriter = @Sendable ([String: Any]) -> Void

    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private let workQueue = DispatchQueue(label: "com.aibro.plugin.market-trends.work", qos: .userInitiated)
    private let fetchQueue = DispatchQueue(label: "com.aibro.plugin.market-trends.fetch", qos: .utility)

    private let store: MarketStore
    private let fetcher: MarketDataFetcher
    private let customWriter: LineWriter?
    private let enableTimers: Bool

    private var locale: MarketLocale = .zhHans
    private var instrumentsEnabled = false
    private var timeAxis = false
    private var visibleRange: MarketRange { timeAxis ? store.state.visibleRange : store.state.selectedRange }
    private struct ChartUndo {
        let id = UUID().uuidString
        let before: [String]
        let after: [String]
        let removed: MarketInstrument
    }
    private var chartUndo: ChartUndo?
    private var selectedMarketID: String?
    private var options: MarketOptions = MarketOptions()
    private var banner: MarketStatusBanner?
    private var sourceLabel: String = "sina+tencent"
    private var lastSnapshotSyncAt: Date?
    private var lastSnapshotAttemptAt: Date?
    private var missedQuotes = Set<String>()
    private var lastUIRequestAt: Date = .distantPast
    private var lastTrendSyncAtByRange: [MarketRange: Date] = [:]
    private var snapshotInFlight = false
    private var trendsInFlight: Set<MarketRange> = []
    private var useHostClock = false
    private var hostInterval: TimeInterval?
    private var pollTimer: DispatchSourceTimer?
    private var lastMenuBarSignature: String?
    private var isShuttingDown = false

    public init(
        store: MarketStore = MarketStore(),
        fetcher: MarketDataFetcher = MarketDataFetcher(),
        writer: LineWriter? = nil,
        enableTimers: Bool = true
    ) {
        self.store = store
        self.fetcher = fetcher
        self.customWriter = writer
        self.enableTimers = enableTimers
    }

    public func run() {
        while let line = readLine(strippingNewline: true) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            if (object["method"] as? String) == "plugin.shutdown" {
                beginShutdown()
                break
            }
            let box = UncheckedJSONObject(object)
            workQueue.async { [weak self] in
                self?.handleMessage(box.value)
            }
        }
        beginShutdown()
    }

    /// Synchronous message entrypoint for deterministic unit tests and protocol checks.
    public func handleMessageSync(_ message: [String: Any], now: Date = .now) {
        handleMessage(message, now: now)
    }

    /// Runs a synchronous snapshot + active-range trend refresh (used by tests and `forceRefresh`).
    public func refreshAllSync(now: Date = .now, includeTrends: Bool = true) {
        let (instruments, activeRange) = stateLock.withLock {
            (store.allTrackedInstruments, visibleRange)
        }
        let snapshot = fetcher.fetchBatchQuotes(instruments: instruments, now: now)
        stateLock.withLock {
            _ = recordQuotesLocked(snapshot, requested:instruments, now:now)
        }
        if includeTrends {
            refreshCoreTrendsSync(range: activeRange, now: now)
        }
    }

    // A successful quote for one symbol says nothing about any other cached quote.
    private func recordQuotesLocked(_ update: SnapshotFetchResult, requested: [MarketInstrument], now: Date) -> Bool {
        if let previous = lastSnapshotAttemptAt, now < previous { return false }
        lastSnapshotAttemptAt = now
        let previous = missedQuotes
        guard !isShuttingDown else { return false }
        let active = Set(store.allTrackedInstruments.map(\.id))
        let ids = Set(CoreInstruments.quoteBatch(requested.filter { active.contains($0.id) }).map(\.id))
        let accepted = store.updateQuotes(update.quotes.filter { ids.contains($0.key) }, now: now)
        missedQuotes = ids.subtracting(accepted)
        guard !accepted.isEmpty else { return previous != missedQuotes }
        sourceLabel = update.primarySourceLabel
        lastSnapshotSyncAt = now
        return true
    }

    private func refreshCoreTrendsSync(range: MarketRange, now: Date) {
        let (quotesSnapshot, tracked) = stateLock.withLock { (store.state.cachedQuotes,store.allTrackedInstruments) }
        let group = DispatchGroup()
        let collector = TrendCollectorBox()

        let concurrentQueue = DispatchQueue.global(qos: .userInitiated)
        for inst in tracked.filter(\.isCore) {
            if stateLock.withLock({ isShuttingDown }) { return }
            group.enter()
            concurrentQueue.async { [weak self] in
                defer { group.leave() }
                guard let self, !self.stateLock.withLock({ self.isShuttingDown }) else { return }
                if let series = self.fetcher.fetchTrend(
                    for: inst,
                    range: range,
                    currentQuote: quotesSnapshot[inst.id],
                    now: now
                ) {
                    collector.append(series)
                }
            }
        }
        _ = group.wait(timeout: .now() + 8.0)

        let collected = collector.snapshot()
        if !collected.isEmpty {
            stateLock.withLock {
                guard !isShuttingDown else { return }
                var updated = false
                for series in collected {
                    if store.updateTrend(series, now: now) { updated = true }
                }
                if updated { lastTrendSyncAtByRange[range] = now }
            }
        }
    }

    private func beginShutdown() {
        stopTimer()
        stateLock.withLock {
            isShuttingDown = true
            store.flushIfDirty(force: true)
        }
    }

    private func handleMessage(_ message: [String: Any], now: Date = .now) {
        guard !stateLock.withLock({ isShuttingDown }) else { return }
        guard let method = message["method"] as? String else { return }
        let requestID = message["id"]
        let params = message["params"] as? [String: Any] ?? [:]

        switch method {
        case "plugin.handshake":
            let incomingLocale = MarketLocale(raw: params["locale"] as? String)
            let dataDirectory = params["dataDirectory"] as? String
            let incomingOptions = params["options"] as? [String: Any] ?? [:]

            let loadWarning: String? = stateLock.withLock {
                let capabilities = params["hostCapabilities"] as? [String] ?? []
                instrumentsEnabled = capabilities.contains("ui.instrument")
                timeAxis = instrumentsEnabled && capabilities.contains("ui.instrument.timeAxis")
                useHostClock = capabilities.contains("host.schedule.live")
                locale = incomingLocale
                applyOptionsLocked(incomingOptions, clearPinOverride: false)
                let warning = store.configure(dataDirectory: dataDirectory)
                missedQuotes = Set(store.state.cachedQuotes.keys)
                return warning
            }

            sendResponse(id: requestID, result: [
                "protocolVersion": 1,
                "pluginID": MarketPresenter.pluginID,
                "pluginVersion": MarketPresenter.pluginVersion,
                "capabilities": ["companion", "ui.page", "ui.popover", "host.events"],
            ])

            if let loadWarning {
                sendLog(level: "warning", message: loadWarning)
            }
            sendLog(
                level: "info",
                message: incomingLocale.t(
                    "投资趋势 v\(MarketPresenter.pluginVersion) 已就绪（纳指 100 · 标普 500 · 金价 · 上证 · 恒生）",
                    "Market Trends v\(MarketPresenter.pluginVersion) ready"
                )
            )
            pushUpdates(now: now, target: "all", forceMenuBarPush: true)

            if enableTimers {
                triggerAsyncRefresh(includeTrends: true, forceTrends: true)
                if useHostClock { updateHostInterval(now: now) } else { startTimer() }
            }

        case "plugin.scheduleTick":
            guard useHostClock, let id = requestID as? String else { return }
            poll(now: now, tickID: id, retry: (params["attempt"] as? Int ?? 0) > 0)

        case "plugin.localeChanged":
            let incomingLocale = MarketLocale(raw: params["locale"] as? String)
            stateLock.withLock { locale = incomingLocale }
            pushUpdates(now: now, target: "all", forceMenuBarPush: true)

        case "plugin.optionsChanged":
            let optionMap = (params["options"] as? [String: Any]) ?? params
            stateLock.withLock {
                applyOptionsLocked(optionMap, clearPinOverride: optionMap["menuBarSymbol"] != nil)
            }
            pushUpdates(now: now, target: "all", forceMenuBarPush: true)

        case "menubar.render":
            let payload = stateLock.withLock {
                MarketPresenter.menuBarPayload(state: store.state, options: options, locale: locale, now: now, missed: missedQuotes, timeAxis: timeAxis)
            }
            sendResponse(id: requestID, result: payload)

        case "popover.render":
            defer { updateHostInterval(now: now) }
            let (doc, shouldRefresh) = stateLock.withLock { () -> ([String: Any], Bool) in
                lastUIRequestAt = now
                let rendered = MarketPresenter.popoverDocument(state: store.state, options: options, locale: locale, now: now, instruments: instrumentsEnabled, selected: selectedMarketID, missed: missedQuotes, timeAxis: timeAxis)
                let stale = lastSnapshotAttemptAt.map { now.timeIntervalSince($0) >= 4.0 } ?? true
                return (rendered, stale)
            }
            sendResponse(id: requestID, result: doc)
            if enableTimers && shouldRefresh {
                triggerAsyncRefresh(includeTrends: false, forceTrends: false)
            }

        case "page.render":
            defer { updateHostInterval(now: now) }
            let forceRefresh = (params["forceRefresh"] as? Bool) == true
            stateLock.withLock { lastUIRequestAt = now }
            if forceRefresh {
                if enableTimers && instrumentsEnabled {
                    triggerAsyncRefresh(includeTrends:true,forceTrends:true)
                    queueSelectedTrend(now:now)
                } else {
                    refreshAllSync(now: now, includeTrends: true)
                    pushUpdates(now: now, target: "popover")
                }
            } else if enableTimers {
                let (isEmpty, isStale) = stateLock.withLock { () -> (Bool, Bool) in
                    let empty = store.state.cachedQuotes.isEmpty
                    let stale = lastSnapshotAttemptAt.map { now.timeIntervalSince($0) >= 4.0 } ?? true
                    return (empty, stale)
                }
                if isEmpty || isStale {
                    triggerAsyncRefresh(includeTrends: isEmpty, forceTrends: false)
                }
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "page.action":
            guard requestID != nil else { return }
            handlePageAction(requestID: requestID, params: params, now: now)

        case "plugin.shutdown":
            beginShutdown()

        default:
            if let requestID {
                sendError(id: requestID, code: -32601, message: "Unsupported method: \(method)")
            }
        }
    }

    private func handlePageAction(requestID: Any?, params: [String: Any], now: Date) {
        var accepted = true
        defer {
            if accepted {
                stateLock.withLock { lastUIRequestAt = now }
                updateHostInterval(now: now)
            }
        }
        let actionID = params["actionId"] as? String ?? ""
        let payload = params["payload"] as? [String: Any] ?? [:]

        switch actionID {
        case "watchlist-visible":
            stateLock.withLock {
                guard let form = payload["values"] as? [String:Any],
                      let ids = form["visible"] as? [String], let offered = payload["offered"] as? [String],
                      store.setVisibleCharts(ids, offered: offered) else {
                    banner = MarketStatusBanner(title:locale.t("自选未更改", "Watchlist unchanged"),
                        message:locale.t("请重新打开列表，至少保留一个品种后重试。",
                                         "Reopen the list and choose at least one symbol before retrying."), tone:"warning")
                    return
                }
                if !ids.contains(selectedMarketID ?? "") { selectedMarketID = store.state.visibleCharts.first?.id }
                banner = nil
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
            pushUpdates(now: now, target: "popover")
            queueSelectedTrend(now: now)

        case "chart-add", "chart-remove", "chart-undo":
            let changed: Bool = stateLock.withLock {
                let current = store.state.visibleCharts
                let before = current.map(\.id)
                switch actionID {
                case "chart-add":
                    guard let id = (payload["values"] as? [String:Any])?["symbol"] as? String, !before.contains(id),
                          store.updateCharts(before + [id], replacing: before) else { return false }
                    selectedMarketID = id
                    chartUndo = nil
                case "chart-remove":
                    guard let id = payload["instrumentId"] as? String,
                          let removed = current.first(where: { $0.id == id }),
                          (selectedMarketID ?? current.first?.id) == id else { return false }
                    let after = before.filter { $0 != id }
                    guard store.updateCharts(after, replacing: before) else { return false }
                    selectedMarketID = after.isEmpty ? nil : after[min(before.firstIndex(of: id) ?? 0, after.count-1)]
                    chartUndo = ChartUndo(before: before, after: after, removed: removed)
                default:
                    guard let undo = chartUndo, undo.id == payload["undoId"] as? String,
                          store.updateCharts(undo.before, replacing: undo.after) else { return false }
                    selectedMarketID = undo.removed.id
                    chartUndo = nil
                }
                banner = nil
                return true
            }
            var doc = buildCurrentPageDocument(now: now)
            if !changed {
                let title = locale.t("自选未更改，请重试","Watchlist unchanged. Try again.")
                if actionID == "chart-add" { doc["formError"] = title }
                else {
                    var blocks = doc["blocks"] as? [[String:Any]] ?? []
                    blocks.insert(["type":"instrument","id":"watch-error","panel":["layout":"note","title":title,"tone":"warning"]],at:0)
                    doc["blocks"] = blocks
                }
            }
            sendResponse(id: requestID, result: doc)
            if changed {
                pushUpdates(now: now, target: "popover")
                if enableTimers {
                    triggerAsyncRefresh(includeTrends: false, forceTrends: false)
                    queueSelectedTrend(now: now)
                }
            }

        case "inspect-series":
            stateLock.withLock {
                if let id = payload["instrumentId"] as? String, store.state.visibleCharts.contains(where: { $0.id == id }) {
                    selectedMarketID = id
                }
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
            pushUpdates(now: now, target: "popover")
            queueSelectedTrend(now: now)

        case "set-range-1d", "set-range-5d", "set-range-30d":
            let targetRange: MarketRange
            switch actionID {
            case "set-range-5d": targetRange = .fiveDay
            case "set-range-30d": targetRange = .thirtyDay
            default: targetRange = .intraday
            }
            let needsTrendFetch: Bool? = stateLock.withLock {
                guard !timeAxis || store.state.availableRanges.contains(targetRange),
                      store.setRange(targetRange) else { return nil }
                banner = nil
                let hasAll = store.allTrackedInstruments.filter(\.isCore).allSatisfy {
                    store.trend(for: $0.id, range: targetRange) != nil
                }
                return !hasAll
            }
            guard let needsTrendFetch else { return rejectChange(requestID) }
            if needsTrendFetch && enableTimers {
                fetchQueue.async { [weak self] in
                    guard let self else { return }
                    self.refreshCoreTrendsSync(range: targetRange, now: now)
                    self.pushUpdates(now: .now, target: "all")
                }
            }
            queueSelectedTrend(now: now)
            pushUpdates(now: now, target: "popover")
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "set-gold-xau", "set-gold-au9999":
            let mode: GoldQuoteMode = actionID == "set-gold-xau" ? .xau : .au9999
            let changed = stateLock.withLock {
                guard store.setGoldMode(mode) else { return false }
                selectedMarketID = mode.instrumentID
                banner = nil
                return true
            }
            guard changed else { return rejectChange(requestID) }
            pushUpdates(now: now, target: "popover")
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "add-watchlist":
            let values = (payload["values"] as? [String: Any]) ?? payload
            let query = (values["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let marketFilter = (values["market"] as? String ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines)
            let loc = stateLock.withLock { locale }

            guard !query.isEmpty else {
                stateLock.withLock {
                    banner = MarketStatusBanner(
                        title: loc.t("请输入股票代码或名称", "Enter a ticker or name"),
                        message: loc.t("例如 AAPL、NVDA、00700 或 600519。", "Try AAPL, NVDA, 00700, or 600519."),
                        tone: "warning"
                    )
                }
                sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
                return
            }

            if let resolved = fetcher.resolveStock(query: query, marketFilter: marketFilter, now: now) {
                let added = stateLock.withLock { () -> Bool in
                    banner = nil
                    return store.addWatchlist(resolved.instrument, quote: resolved.quote)
                }
                guard added else { return rejectChange(requestID) }
                sendLog(
                    level: "info",
                    message: loc.t(
                        "已添加自选：\(resolved.instrument.displayName(locale: loc)) (\(resolved.instrument.symbol))",
                        "Added watchlist: \(resolved.instrument.displayName(locale: loc)) (\(resolved.instrument.symbol))"
                    )
                )
                pushUpdates(now: now, target: "popover")
            } else {
                stateLock.withLock {
                    banner = MarketStatusBanner(
                        title: loc.t("未找到「\(query)」", "Symbol Not Found: \(query)"),
                        message: loc.t(
                            "请检查代码是否正确（美股如 AAPL，港股如 00700，A 股如 600519），或稍后重试。",
                            "Check the ticker format (e.g. AAPL, 00700, 600519) or try again."
                        ),
                        tone: "warning"
                    )
                }
            }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        case "dismiss-banner":
            stateLock.withLock { banner = nil }
            sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))

        default:
            if actionID.hasPrefix("manage-watch-") {
                let instID = (payload["instrumentId"] as? String)
                    ?? String(actionID.dropFirst("manage-watch-".count))
                let values = (payload["values"] as? [String: Any]) ?? payload
                let shouldPin = boolValue(values["pinToMenuBar"])
                let shouldRemove = boolValue(values["remove"])
                let loc = stateLock.withLock { locale }

                let changed = stateLock.withLock {
                    banner = nil
                    if shouldRemove { return store.removeWatchlist(id: instID) }
                    if shouldPin { return store.setPinnedSymbolOverride(instID) }
                    if store.state.pinnedSymbolOverride == instID { return store.setPinnedSymbolOverride(nil) }
                    return true
                }
                guard changed else { return rejectChange(requestID) }
                if shouldRemove {
                    sendLog(level: "info", message: loc.t("已移除自选：\(instID)", "Removed watchlist: \(instID)"))
                }
                pushUpdates(now: now, target: "popover")
                sendResponse(id: requestID, result: buildCurrentPageDocument(now: now))
            } else if let requestID {
                accepted = false
                sendError(id: requestID, code: -32602, message: "Invalid action")
            }
        }
    }

    // MARK: - Adaptive Background Polling

    // Called on workQueue. Only send a notification when the cadence actually changes.
    private func updateHostInterval(now: Date) {
        guard useHostClock, enableTimers else { return }
        let interval = stateLock.withLock {
            MarketSchedule.nextPollInterval(for: store.allTrackedInstruments,
                isUIActive: now.timeIntervalSince(lastUIRequestAt) <= 90, at: now)
        }
        guard interval != hostInterval else { return }
        hostInterval = interval
        sendNotification(method: "host.schedule.live", params: ["seconds": interval, "retryable": true])
    }

    private func poll(now: Date, tickID: String? = nil, retry: Bool = false) {
        let (snap, trend) = stateLock.withLock { () -> (Bool, Bool) in
            guard !isShuttingDown else { return (false, false) }
            let instruments = store.allTrackedInstruments
            let range = visibleRange
            let active = now.timeIntervalSince(lastUIRequestAt) <= 90
            let cadence = MarketSchedule.recommendedSnapshotInterval(for: instruments, isUIActive: active, at: now)
            let trendCadence = MarketSchedule.recommendedTrendInterval(for: instruments, range: range, at: now)
            let snapDue = lastSnapshotAttemptAt.map { now.timeIntervalSince($0) >= cadence - 0.5 } ?? true
            let trendDue = lastTrendSyncAtByRange[range].map { now.timeIntervalSince($0) >= trendCadence - 0.5 } ?? true
            return (snapDue || (retry && !missedQuotes.isEmpty), trendDue)
        }
        updateHostInterval(now: now)
        if snap || trend {
            triggerAsyncRefresh(includeTrends: trend, forceTrends: trend, tickID: tickID)
        } else if let tickID {
            sendResponse(id: tickID, result: ["status": "ok"])
        }
    }

    private func startTimer() {
        stopTimer()
        let timer = DispatchSource.makeTimerSource(queue: workQueue)
        // 5s heartbeat aligns cleanly with active 5s live refresh & idle 15s cadence without skipped ticks.
        timer.schedule(deadline: .now() + 5, repeating: 5, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in self?.poll(now: Date()) }
        stateLock.withLock { pollTimer = timer }
        timer.resume()
    }

    private func stopTimer() {
        let existing = stateLock.withLock { () -> DispatchSourceTimer? in
            let current = pollTimer
            pollTimer = nil
            return current
        }
        existing?.cancel()
    }

    private func triggerAsyncRefresh(includeTrends: Bool, forceTrends: Bool, tickID: String? = nil) {
        let (runSnap, runTrend, instruments, activeRange) = stateLock.withLock { () -> (Bool, Bool, [MarketInstrument], MarketRange) in
            guard !isShuttingDown else { return (false, false, [], .intraday) }
            let range = visibleRange
            let canSnap = !snapshotInFlight
            if canSnap { snapshotInFlight = true }
            let canTrend = includeTrends
                && !trendsInFlight.contains(range)
                && (forceTrends || lastTrendSyncAtByRange[range] == nil)
            if canTrend { trendsInFlight.insert(range) }
            return (canSnap, canTrend, store.allTrackedInstruments, range)
        }

        guard runSnap || runTrend else {
            if let tickID { sendResponse(id: tickID, result: ["status": "ok"]) }
            return
        }

        fetchQueue.async { [weak self] in
            guard let self else { return }
            let now = Date()
            var changed = false
            var status = "ok"

            if runSnap {
                let snap = self.fetcher.fetchBatchQuotes(instruments: instruments, now: now)
                if !instruments.isEmpty && snap.quotes.isEmpty { status = "retry" }
                var snapUpdated = false
                self.stateLock.withLock {
                    self.snapshotInFlight = false
                    snapUpdated = self.recordQuotesLocked(snap,requested:instruments,now:now)
                }
                if snapUpdated && !self.stateLock.withLock({ self.isShuttingDown }) {
                    // Push fresh prices to menu bar and UI immediately without waiting for trend curves.
                    self.pushUpdates(now: .now, target: "all")
                }
                if !snap.warnings.isEmpty && snap.quotes.isEmpty {
                    self.sendLog(level: "warning", message: snap.warnings.joined(separator: "; "))
                }
            }

            if runTrend {
                let quotesSnapshot = self.stateLock.withLock { self.store.state.cachedQuotes }
                var fetchedAny = false
                for inst in instruments.filter(\.isCore) {
                    if self.stateLock.withLock({ self.isShuttingDown }) { break }
                    if let series = self.fetcher.fetchTrend(
                        for: inst,
                        range: activeRange,
                        currentQuote: quotesSnapshot[inst.id],
                        now: now
                    ) {
                        let saved = self.stateLock.withLock { !self.isShuttingDown && self.store.updateTrend(series, now: now) }
                        fetchedAny = fetchedAny || saved
                    }
                    // Gentle 100ms stagger between background trend calls to remain polite to public endpoints.
                    Thread.sleep(forTimeInterval: 0.10)
                }
                if !fetchedAny && !instruments.isEmpty { status = "retry" }
                self.stateLock.withLock {
                    self.trendsInFlight.remove(activeRange)
                    if fetchedAny {
                        self.lastTrendSyncAtByRange[activeRange] = now
                        changed = true
                    }
                }
            }

            if let tickID { self.sendResponse(id: tickID, result: ["status": status]) }
            if changed && !self.stateLock.withLock({ self.isShuttingDown }) {
                self.pushUpdates(now: .now, target: "all")
            }
        }
    }

    // MARK: - Helpers & JSON-RPC Transport

    private func applyOptionsLocked(_ map: [String: Any], clearPinOverride: Bool) {
        if let rawSymbol = map["menuBarSymbol"] as? String,
           !rawSymbol.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            options.menuBarSymbol = rawSymbol.trimmingCharacters(in: .whitespacesAndNewlines)
            if clearPinOverride {
                store.setPinnedSymbolOverride(nil)
            }
        }
        if let rawColor = map["colorConvention"] as? String {
            options.colorConvention = PriceColorConvention(raw: rawColor)
        }
    }

    // Fetch only the selected custom symbol. Pointer movement is entirely host-local.
    private func queueSelectedTrend(now: Date) {
        guard enableTimers else { return }
        fetchQueue.async { [weak self] in
            guard let self else { return }
            let work: (MarketInstrument, MarketRange, MarketQuote?)? = self.stateLock.withLock {
                guard !self.isShuttingDown,
                      let item = self.store.state.visibleCharts.first(where: { $0.id == (self.selectedMarketID ?? self.store.state.visibleCharts.first?.id) }) else { return nil }
                let range = self.visibleRange
                if let trend = self.store.trend(for: item.id, range: range), now.timeIntervalSince(trend.fetchedAt) < 60 { return nil }
                return (item, range, self.store.quote(for: item.id))
            }
            guard let (item, range, quote) = work, let series = self.fetcher.fetchTrend(
                for: item, range: range, currentQuote: quote, now: now) else { return }
            let show = self.stateLock.withLock {
                guard !self.isShuttingDown, self.store.state.visibleCharts.contains(where: { $0.id == item.id }) else { return false }
                guard self.store.updateTrend(series, now: now) else { return false }
                return (self.selectedMarketID ?? self.store.state.visibleCharts.first?.id) == item.id && self.visibleRange == range
            }
            if show { self.pushUpdates(now: .now, target: "all") }
        }
    }

    private func buildCurrentPageDocument(now: Date) -> [String: Any] {
        stateLock.withLock {
            MarketPresenter.pageDocument(
                state: store.state,
                options: options,
                sourceLabel: sourceLabel,
                banner: banner,
                locale: locale,
                lastSyncAt: lastSnapshotSyncAt,
                now: now, instruments: instrumentsEnabled,
                undoChart: chartUndo.map { ($0.id, MarketPresenter.chartName($0.removed, locale)) }, selected: selectedMarketID, missed: missedQuotes, timeAxis: timeAxis
            )
        }
    }

    private func pushUpdates(now: Date, target: String, forceMenuBarPush: Bool = false) {
        let (payload, isUIActive) = stateLock.withLock {
            (
                MarketPresenter.menuBarPayload(state: store.state, options: options, locale: locale, now: now, missed: missedQuotes, timeAxis: timeAxis),
                now.timeIntervalSince(lastUIRequestAt) <= 90
            )
        }
        let signature = "\(payload["compactText"] as? String ?? "")|\(payload["standardText"] as? String ?? "")|\(payload["tone"] as? String ?? "")|\(payload["needsAttention"] as? Bool ?? false)"
        let menuBarChanged: Bool = stateLock.withLock {
            if !forceMenuBarPush, lastMenuBarSignature == signature {
                return false
            }
            lastMenuBarSignature = signature
            return true
        }
        if menuBarChanged {
            sendNotification(method: "host.menubar.push", params: payload)
        }
        if forceMenuBarPush || isUIActive || menuBarChanged {
            sendNotification(method: "host.ui.invalidate", params: ["target": target])
        }
    }

    private func boolValue(_ raw: Any?) -> Bool {
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.boolValue }
        if let s = raw as? String {
            let lower = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lower == "true" || lower == "1" || lower == "yes"
        }
        return false
    }

    private func sendLog(level: String, message: String) {
        sendNotification(method: "host.log", params: ["level": level, "message": message])
    }

    private func sendNotification(method: String, params: [String: Any]) {
        writeLine(["jsonrpc": "2.0", "method": method, "params": params])
    }

    private func sendResponse(id: Any?, result: Any) {
        guard let id else { return }
        writeLine(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func rejectChange(_ id: Any?) {
        guard let id else { return }
        let message = stateLock.withLock { locale.t("更改未保存，请重试。", "Changes not saved. Try again.") }
        sendError(id: id, code: -32000, message: message)
    }

    private func sendError(id: Any, code: Int, message: String) {
        writeLine(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private func writeLine(_ object: [String: Any]) {
        if let customWriter {
            customWriter(object)
            return
        }
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return }
        var line = data
        line.append(0x0A)
        writeLock.withLock {
            FileHandle.standardOutput.write(line)
        }
    }
}

private struct UncheckedJSONObject: @unchecked Sendable {
    let value: [String: Any]
    init(_ value: [String: Any]) { self.value = value }
}

private final class TrendCollectorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [MarketTrendSeries] = []

    func append(_ series: MarketTrendSeries) {
        lock.withLock { items.append(series) }
    }

    func snapshot() -> [MarketTrendSeries] {
        lock.withLock { items }
    }
}
