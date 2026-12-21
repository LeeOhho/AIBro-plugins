import Foundation

public enum MarketPresenter {
    public static let pluginID = "com.aibro.plugin.market-trends"
    public static let pluginVersion = "1.5.2"

    // MARK: - Menu Bar Payload

    public static func menuBarPayload(
        state: PersistedMarketState,
        options: MarketOptions,
        locale: MarketLocale,
        now: Date = .now, missed: Set<String> = [], timeAxis: Bool = false
    ) -> [String: Any] {
        let pluginName = locale.t("投资趋势", "Market Trends")
        if state.visibleCharts.isEmpty {
            return ["pluginID":pluginID, "pluginName":pluginName,"symbol":"chart.line.uptrend.xyaxis",
                    "sidebarText":"","compactText":"—","standardText":"—","detailedText":"—","tone":"neutral","tooltip":pluginName]
        }
        let pinned = resolvePinnedInstrument(state: state, options: options)
        let target = state.visibleCharts.first { $0.id == pinned.id } ?? state.visibleCharts[0]
        let quote = state.cachedQuotes[target.id].flatMap { $0.price.isFinite && $0.price > 0 ? $0 : nil }
        let shortName = target.shortName(locale: locale)

        let compact: String
        let standard: String
        let detailed: String
        let tone: String

        if let quote {
            let priceText = formatPrice(quote.price, market: target.market, compact: true)
            let pctText = quote.changePercent.map { formatPercent($0, compact: true) } ?? ""
            compact = pctText.isEmpty ? priceText : "\(shortName) \(pctText)"
            standard = pctText.isEmpty ? "\(shortName) \(priceText)" : "\(shortName) \(priceText) \(pctText)"
            detailed = buildMenuBarDetailed(target: target, quote: quote, state: state, locale: locale, missed: missed)
            tone = menuBarTone(changePercent: quote.changePercent, convention: options.colorConvention)
        } else {
            compact = "\(shortName) —"
            standard = "\(shortName) —"
            detailed = locale.t("\(shortName) 正在获取行情…", "\(shortName) loading…")
            tone = "neutral"
        }

        let tooltip = buildTooltip(state: state, locale: locale, missed: missed, timeAxis: timeAxis)
        let failed = missed.contains(target.id)
        let cached = quote != nil ? locale.t("缓存", "Cached") : locale.t("暂无报价", "No quote")

        return [
            "pluginID": pluginID,
            "pluginName": pluginName,
            "symbol": "chart.line.uptrend.xyaxis",
            "sidebarText": "",
            "compactText": failed ? shortName + " " + cached : compact,
            "standardText": failed ? shortName + " " + cached : standard,
            "detailedText": failed ? shortName + " " + cached : detailed,
            "tone": failed ? "neutral" : tone,
            "tooltip": tooltip,
            "needsAttention": false,
        ]
    }

    private static func buildMenuBarDetailed(
        target: MarketInstrument,
        quote: MarketQuote,
        state: PersistedMarketState,
        locale: MarketLocale,
        missed: Set<String>
    ) -> String {
        let shortName = target.shortName(locale: locale)
        let priceText = formatPrice(quote.price, market: target.market, compact: false)
        let pctText = quote.changePercent.map { formatPercent($0, compact: false) } ?? ""
        let base = pctText.isEmpty ? "\(shortName) \(priceText)" : "\(shortName) \(priceText) \(pctText)"

        if target.id == "au9999", !missed.contains("xau"), let xau = state.cachedQuotes["xau"] {
            let xauPrice = formatPrice(xau.price, market: .goldGlobal, compact: true)
            return "\(base) · XAU \(xauPrice)"
        }
        if target.id == "xau", !missed.contains("au9999"), let au = state.cachedQuotes["au9999"] {
            let auPrice = formatPrice(au.price, market: .goldCN, compact: true)
            return "\(base) · AU9999 \(auPrice)"
        }
        return base
    }

    private static func cachedDetail(_ quote: MarketQuote, locale: MarketLocale, stamp: DateFormatter) -> String {
        let source = formatQuoteMonthDayTime(quote.quoteTimeText)
        let time = source.flatMap { $0.contains("-") ? $0 : nil } ?? stamp.string(from:quote.fetchedAt)
        return locale.t("缓存 ", "Cached ") + time
    }

    private static func buildTooltip(
        state: PersistedMarketState,
        locale: MarketLocale,
        missed: Set<String>, timeAxis: Bool
    ) -> String {
        // Quotes can come from different sessions. Redrawing is never a new observation.
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier: "en_US_POSIX")
        stamp.dateFormat = "MM-dd HH:mm"
        return state.visibleCharts.map { inst in
            let name = inst.shortName(locale: locale)
            guard let q = state.cachedQuotes[inst.id], q.price.isFinite, q.price > 0 else {
                return "\(name) —"
            }
            let price = formatPrice(q.price, market: inst.market, compact: false)
            let change = q.changePercent.map { " (\(formatPercent($0, compact: false)))" } ?? ""
            if timeAxis && !missed.contains(inst.id) {
                let time = formatQuoteMonthDayTime(q.quoteTimeText)
                return "\(name) \(price)\(change)" + (time.map { " · " + $0 } ?? "")
            }
            let time = missed.contains(inst.id)
                ? locale.t("缓存", "Cached") + " · " + stamp.string(from: q.fetchedAt)
                : formatQuoteMonthDayTime(q.quoteTimeText) ?? stamp.string(from: q.fetchedAt)
            return "\(name) \(price)\(change) · \(time)"
        }.joined(separator: "\n")
    }

    // MARK: - 380pt Menu Bar Popover Document

    public static func popoverDocument(
        state: PersistedMarketState,
        options: MarketOptions,
        locale: MarketLocale,
        now: Date = .now, instruments: Bool = false, selected: String? = nil, missed: Set<String> = [], timeAxis: Bool = false
    ) -> [String: Any] {
        if instruments {
            return chartDocument(state, options, locale, selected, compact: true, initial: [], missed:missed, timeAxis:timeAxis)
        }
        var blocks: [[String: Any]] = [
            rangeActionBar(selected: state.selectedRange, locale: locale, id: "market-popover-range"),
            goldHeroBlock(
                state: state,
                options: options,
                locale: locale,
                compact: true,
                now: now
            ),
            [
                "type": "metrics",
                "id": "market-popover-indices",
                "style": "bento",
                "items": CoreInstruments.allIndices.map {
                    indexMetricItem(
                        $0,
                        state: state,
                        options: options,
                        locale: locale,
                        compact: true,
                        now: now
                    )
                },
            ],
        ]

        let topWatch = Array(state.watchlist.prefix(3))
        if !topWatch.isEmpty {
            blocks.append([
                "type": "list",
                "id": "market-popover-watchlist",
                "title": locale.t("自选股票", "Watchlist"),
                "layout": "compact",
                "rows": topWatch.map {
                    watchlistRow(
                        $0,
                        state: state,
                        options: options,
                        locale: locale,
                        compact: true,
                        now: now
                    )
                },
            ])
        }

        let pinned = resolvePinnedInstrument(state: state, options: options)
        let badge: String?
        let badgeTone: String
        if let q = state.cachedQuotes[pinned.id], let pct = q.changePercent {
            badge = "\(pinned.shortName(locale: locale)) \(formatPercent(pct, compact: true))"
            badgeTone = semanticTone(changePercent: pct, convention: options.colorConvention)
        } else {
            badge = nil
            badgeTone = "neutral"
        }

        var doc: [String: Any] = [
            "title": locale.t("投资趋势", "Market Trends"),
            "badgeTone": badgeTone,
            "blocks": blocks,
        ]
        if let badge {
            doc["badge"] = badge
        }
        return doc
    }

    // MARK: - Main Page Document

    public static func pageDocument(
        state: PersistedMarketState,
        options: MarketOptions,
        sourceLabel: String,
        banner: MarketStatusBanner?,
        locale: MarketLocale,
        lastSyncAt: Date?,
        now: Date = .now, instruments: Bool = false, undoChart: (id: String, name: String)? = nil, selected: String? = nil, missed: Set<String> = [], timeAxis: Bool = false
    ) -> [String: Any] {
        let subtitle: String
        let sourceText = localizedSourceLabel(sourceLabel, locale: locale)
        if let lastSyncAt {
            let stamp = formatTimeHHMMSS(lastSyncAt)
            subtitle = locale.t(
                "5 项默认核心标的 · \(sourceText) · \(stamp) 更新",
                "5 core trackers · \(sourceText) · Updated \(stamp)"
            )
        } else {
            subtitle = locale.t(
                "5 项默认核心标的 · 正在拉取实时行情…",
                "5 core trackers · Fetching live quotes…"
            )
        }

        var blocks: [[String: Any]] = []

        if let banner {
            blocks.append([
                "type": "callout",
                "id": "market-status-banner",
                "title": banner.title,
                "message": banner.message,
                "tone": banner.tone,
                "action": [
                    "id": "dismiss-banner",
                    "title": locale.t("知道了", "Dismiss"),
                    "style": "quiet",
                ],
            ])
        }

        if instruments {
            return chartDocument(state, options, locale, selected, compact: false, initial: blocks,
                                 missed: missed, timeAxis:timeAxis, undo: undoChart)
        }

        // Block 1: Sliding period selector (Intraday / 5D / 30D)
        blocks.append(rangeActionBar(selected: state.selectedRange, locale: locale, id: "market-page-range"))

        // Block 2: Gold full-width oscilloscope hero (Spot XAU / SGE AU9999 toggle)
        blocks.append(
            goldHeroBlock(
                state: state,
                options: options,
                locale: locale,
                compact: false,
                now: now
            )
        )

        // Block 3: US Indices (2 items -> 2-column full row in host matrix)
        blocks.append([
            "type": "metrics",
            "id": "market-us-indices",
            "title": locale.t("美股指数", "US Indices"),
            "style": "bento",
            "items": CoreInstruments.usIndices.map {
                indexMetricItem(
                    $0,
                    state: state,
                    options: options,
                    locale: locale,
                    compact: false,
                    now: now
                )
            },
        ])

        // Block 4: APAC Indices (2 items -> 2-column full row in host matrix)
        blocks.append([
            "type": "metrics",
            "id": "market-apac-indices",
            "title": locale.t("亚太指数", "APAC Indices"),
            "style": "bento",
            "items": CoreInstruments.apacIndices.map {
                indexMetricItem(
                    $0,
                    state: state,
                    options: options,
                    locale: locale,
                    compact: false,
                    now: now
                )
            },
        ])

        // Block 5: Custom Watchlist (quiet empty state when unpopulated; compact rows once added)
        if state.watchlist.isEmpty {
            blocks.append([
                "type": "empty",
                "id": "market-watchlist-empty",
                "systemImage": "chart.line.uptrend.xyaxis",
                "title": locale.t("暂无自选股票", "No Watchlist Stocks"),
                "message": locale.t(
                    "支持添加 A 股、港股、美股代码或中文名称，与五大核心标的同步刷新。",
                    "Add A-share, Hong Kong, or US stock tickers to monitor alongside core indices."
                ),
                "action": addWatchlistAction(locale: locale, style: "secondary"),
            ])
        } else {
            blocks.append([
                "type": "list",
                "id": "market-watchlist",
                "title": locale.t("自选股票", "Watchlist"),
                "layout": "compact",
                "rows": state.watchlist.map {
                    watchlistRow(
                        $0,
                        state: state,
                        options: options,
                        locale: locale,
                        compact: false,
                        now: now
                    )
                },
            ])
        }

        let isoFormatter = ISO8601DateFormatter()
        return [
            "title": locale.t("投资趋势", "Market Trends"),
            "subtitle": subtitle,
            "headerActions": [addWatchlistAction(locale: locale, style: "secondary")],
            "blocks": blocks,
            "refreshedAt": isoFormatter.string(from: lastSyncAt ?? now),
        ]
    }

    // MARK: - Block Builders

    private static func rangeActionBar(
        selected: MarketRange,
        locale: MarketLocale,
        id: String,
        ranges: [MarketRange] = MarketRange.allCases
    ) -> [String: Any] {
        let items: [[String: Any]] = ranges.map { range in
            [
                "id": "set-range-\(range.rawValue)",
                "title": range.title(locale: locale),
                "style": range == selected ? "primary" : "quiet",
                "payload": ["range": range.rawValue],
            ]
        }
        return [
            "type": "actions",
            "id": id,
            "items": items,
        ]
    }

    private static func goldHeroBlock(
        state: PersistedMarketState,
        options: MarketOptions,
        locale: MarketLocale,
        compact: Bool,
        now: Date
    ) -> [String: Any] {
        let active = state.goldMode == .xau ? CoreInstruments.xau : CoreInstruments.au9999
        let other = state.goldMode == .xau ? CoreInstruments.au9999 : CoreInstruments.xau
        let quote = state.cachedQuotes[active.id]
        let otherQuote = state.cachedQuotes[other.id]
        let trend = state.observations(active.id, state.selectedRange)

        let effectiveChange = effectiveChangePercent(range: state.selectedRange, quote: quote, trend: trend)
        let pctSuffix = effectiveChange.map { "  \(formatPercent($0, compact: false))" } ?? ""
        let title = "\(active.displayName(locale: locale))\(pctSuffix)"

        let value: String
        if let quote {
            let num = formatPrice(quote.price, market: active.market, compact: false)
            if let unit = active.market.unitSuffix {
                value = "\(num) \(unit)"
            } else {
                value = num
            }
        } else {
            value = "—"
        }

        let tone = semanticTone(changePercent: effectiveChange, convention: options.colorConvention)
        let sessionState = MarketSchedule.sessionState(for: active.market, at: now)
        let sessionLabel = statusLabel(
            for: active.market,
            sessionState: sessionState,
            quote: quote,
            locale: locale
        )

        var subtitleParts: [String] = []
        if let otherQuote {
            let otherLabel = state.goldMode == .xau ? locale.t("国内 AU9999", "SGE AU9999") : locale.t("国际 XAU", "Spot XAU")
            let otherPrice = formatPrice(otherQuote.price, market: other.market, compact: false)
            let otherUnit = other.market == .goldCN ? "/g" : "/oz"
            if let oPct = otherQuote.changePercent {
                subtitleParts.append("\(otherLabel) \(otherPrice)\(otherUnit) (\(formatPercent(oPct, compact: true)))")
            } else {
                subtitleParts.append("\(otherLabel) \(otherPrice)\(otherUnit)")
            }
        }
        if !compact {
            let high = state.selectedRange == .intraday ? (quote?.dayHigh ?? trend?.periodHigh) : trend?.periodHigh
            let low = state.selectedRange == .intraday ? (quote?.dayLow ?? trend?.periodLow) : trend?.periodLow
            if let high, let low {
                let hStr = formatPlainNumber(high)
                let lStr = formatPlainNumber(low)
                subtitleParts.append(locale.t("高 \(hStr) · 低 \(lStr)", "H \(hStr) · L \(lStr)"))
            }
        }
        subtitleParts.append(sessionLabel)

        let toggleActions: [[String: Any]] = [
            [
                "id": "set-gold-xau",
                "title": locale.t("国际 XAU", "Spot XAU"),
                "style": state.goldMode == .xau ? "secondary" : "quiet",
            ],
            [
                "id": "set-gold-au9999",
                "title": locale.t("国内 AU9999", "AU9999"),
                "style": state.goldMode == .au9999 ? "secondary" : "quiet",
            ],
        ]

        var block: [String: Any] = [
            "type": "hero",
            "id": "market-gold-hero",
            "title": title,
            "value": value,
            "subtitle": subtitleParts.joined(separator: " · "),
            "tone": tone,
            "actions": toggleActions,
        ]

        if let trend,
           let norm = SparklineNormalizer.normalize(
            prices: trend.prices,
            referencePrice: state.selectedRange == .intraday ? (quote?.previousClose ?? trend.referencePrice) : trend.referencePrice,
            livePrice: quote?.price
           ) {
            block["sparkline"] = norm.primary
            if let secondary = norm.secondary {
                block["sparklineSecondary"] = secondary
            }
        }

        return block
    }

    private static func indexMetricItem(
        _ instrument: MarketInstrument,
        state: PersistedMarketState,
        options: MarketOptions,
        locale: MarketLocale,
        compact: Bool,
        now: Date
    ) -> [String: Any] {
        let quote = state.cachedQuotes[instrument.id]
        let trend = state.observations(instrument.id, state.selectedRange)
        let effectiveChange = effectiveChangePercent(range: state.selectedRange, quote: quote, trend: trend)

        let value = quote.map { formatPrice($0.price, market: instrument.market, compact: false) } ?? "—"
        let badge = effectiveChange.map { formatPercent($0, compact: false) }
        let tone = semanticTone(changePercent: effectiveChange, convention: options.colorConvention)
        let sessionState = MarketSchedule.sessionState(for: instrument.market, at: now)
        let sessionLabel = statusLabel(
            for: instrument.market,
            sessionState: sessionState,
            quote: quote,
            locale: locale
        )
        let auxFutureQuote: MarketQuote? = {
            guard state.selectedRange == .intraday, sessionState == .closed else { return nil }
            if instrument.id == "ndx" { return state.cachedQuotes[CoreInstruments.nqFuture.id] }
            if instrument.id == "spx" { return state.cachedQuotes[CoreInstruments.esFuture.id] }
            return nil
        }()

        let detail: String
        if state.selectedRange == .intraday {
            if let fut = auxFutureQuote {
                let futPrice = formatPlainNumber(fut.price, compact: compact)
                let futPct = fut.changePercent.map { " (\(formatPercent($0, compact: compact)))" } ?? ""
                if compact {
                    detail = locale.t("期指 \(futPrice)\(futPct)", "Fut \(futPrice)\(futPct)")
                } else {
                    detail = locale.t("期指 \(futPrice)\(futPct) · \(sessionLabel)", "Futures \(futPrice)\(futPct) · \(sessionLabel)")
                }
            } else if compact {
                if sessionState == .closed {
                    detail = sessionLabel
                } else if let high = quote?.dayHigh ?? trend?.periodHigh,
                          let low = quote?.dayLow ?? trend?.periodLow {
                    let h = formatPlainNumber(high, compact: true)
                    let l = formatPlainNumber(low, compact: true)
                    detail = instrument.market.isDelayedByFreeFeed
                        ? "\(sessionLabel) · \(l)–\(h)"
                        : locale.t("高 \(h) · 低 \(l)", "H \(h) · L \(l)")
                } else {
                    detail = sessionLabel
                }
            } else {
                let high = quote?.dayHigh ?? trend?.periodHigh
                let low = quote?.dayLow ?? trend?.periodLow
                if let high, let low {
                    let h = formatPlainNumber(high)
                    let l = formatPlainNumber(low)
                    if sessionState == .closed || instrument.market.isDelayedByFreeFeed {
                        detail = locale.t("\(sessionLabel) · 高 \(h) · 低 \(l)", "\(sessionLabel) · H \(h) · L \(l)")
                    } else {
                        detail = locale.t("高 \(h) · 低 \(l) · \(sessionLabel)", "H \(h) · L \(l) · \(sessionLabel)")
                    }
                } else {
                    detail = sessionLabel
                }
            }
        } else {
            let prefix = state.selectedRange.title(locale: locale)
            if let high = trend?.periodHigh, let low = trend?.periodLow {
                detail = "\(prefix) \(formatPlainNumber(low)) – \(formatPlainNumber(high))"
            } else {
                detail = sessionLabel
            }
        }

        var item: [String: Any] = [
            "id": "metric-\(instrument.id)",
            "label": instrument.displayName(locale: locale),
            "value": value,
            "detail": detail,
            "tone": tone,
        ]
        if let badge {
            item["badge"] = badge
            item["badgeTone"] = tone
        }
        if let trend,
           let norm = SparklineNormalizer.normalize(
            prices: trend.prices,
            referencePrice: state.selectedRange == .intraday ? (quote?.previousClose ?? trend.referencePrice) : trend.referencePrice,
            livePrice: quote?.price
           ) {
            item["sparkline"] = norm.primary
            if let secondary = norm.secondary {
                item["sparklineSecondary"] = secondary
            }
        }
        return item
    }

    private static func watchlistRow(
        _ instrument: MarketInstrument,
        state: PersistedMarketState,
        options: MarketOptions,
        locale: MarketLocale,
        compact: Bool,
        now: Date
    ) -> [String: Any] {
        let quote = state.cachedQuotes[instrument.id]
        let isPinned = resolvePinnedInstrument(state: state, options: options).id == instrument.id
        let sessionState = MarketSchedule.sessionState(for: instrument.market, at: now)
        let session = statusLabel(
            for: instrument.market,
            sessionState: sessionState,
            quote: quote,
            locale: locale
        )

        let priceText = quote.map { formatPrice($0.price, market: instrument.market, compact: false) } ?? "—"
        let pctText = quote?.changePercent.map { formatPercent($0, compact: false) } ?? "—"
        let tone = semanticTone(changePercent: quote?.changePercent, convention: options.colorConvention)

        let displayName = instrument.displayName(locale: locale)
        let title = displayName == instrument.symbol ? instrument.symbol : "\(displayName) · \(instrument.symbol)"

        var subtitleParts: [String] = [instrument.market.shortTag, session]
        if !compact, let high = quote?.dayHigh, let low = quote?.dayLow {
            subtitleParts.append(locale.t("区间 \(formatPlainNumber(low))–\(formatPlainNumber(high))", "Range \(formatPlainNumber(low))–\(formatPlainNumber(high))"))
        }

        var row: [String: Any] = [
            "id": "watch-\(instrument.id)",
            "title": title,
            "symbol": marketSymbol(for: instrument.market),
            "subtitle": subtitleParts.joined(separator: " · "),
            "secondaryValue": priceText,
            "value": pctText,
            "badgeTone": tone,
        ]
        if isPinned {
            row["badge"] = locale.t("菜单栏", "Pinned")
            row["badgeTone"] = "accent"
        }

        if !compact {
            row["action"] = manageWatchlistAction(
                instrument: instrument,
                isPinned: isPinned,
                locale: locale
            )
        }
        return row
    }

    // MARK: - Declarative Native Forms

    private static func addWatchlistAction(locale: MarketLocale, style: String) -> [String: Any] {
        [
            "id": "add-watchlist",
            "title": locale.t("添加自选", "Add Stock"),
            "systemImage": "plus",
            "style": style,
            "form": [
                "title": locale.t("添加自选股票", "Add Watchlist Stock"),
                "subtitle": locale.t(
                    "输入 A 股、港股或美股代码/中文名，提交前实时校验行情。",
                    "Enter an A-share, HK, or US ticker/name. Validated against live feeds."
                ),
                "submitTitle": locale.t("添加", "Add"),
                "fields": [
                    [
                        "key": "query",
                        "label": locale.t("代码或名称", "Ticker or Name"),
                        "kind": "text",
                        "placeholder": "AAPL / NVDA / 00700 / 600519",
                        "required": true,
                    ],
                    [
                        "key": "market",
                        "label": locale.t("市场", "Market"),
                        "kind": "choice",
                        "defaultValue": "auto",
                        "required": false,
                        "choices": [
                            ["value": "auto", "label": locale.t("自动识别", "Auto")],
                            ["value": "us", "label": locale.t("美股 (US)", "US")],
                            ["value": "hk", "label": locale.t("港股 (HK)", "Hong Kong")],
                            ["value": "cn", "label": locale.t("A 股 (SH/SZ)", "China A-Shares")],
                        ],
                    ],
                ],
            ],
        ]
    }

    private static func manageWatchlistAction(
        instrument: MarketInstrument,
        isPinned: Bool,
        locale: MarketLocale
    ) -> [String: Any] {
        [
            "id": "manage-watch-\(instrument.id)",
            "title": locale.t("管理", "Manage"),
            "style": "quiet",
            "payload": ["instrumentId": instrument.id],
            "form": [
                "title": instrument.displayName(locale: locale),
                "subtitle": "\(instrument.market.shortTag) · \(instrument.symbol)",
                "submitTitle": locale.t("确认", "Apply"),
                "fields": [
                    [
                        "key": "pinToMenuBar",
                        "label": locale.t("钉到顶部菜单栏", "Pin to Menu Bar"),
                        "kind": "toggle",
                        "defaultValue": isPinned,
                        "required": false,
                    ],
                    [
                        "key": "remove",
                        "label": locale.t("从自选列表移除", "Remove from Watchlist"),
                        "kind": "toggle",
                        "defaultValue": false,
                        "required": false,
                    ],
                ],
            ],
        ]
    }

    // MARK: - Formatting & Semantic Mapping Helpers

    public static func resolvePinnedInstrument(
        state: PersistedMarketState,
        options: MarketOptions
    ) -> MarketInstrument {
        if let overrideID = state.pinnedSymbolOverride {
            if let core = CoreInstruments.byID(overrideID) { return core }
            if let watch = state.watchlist.first(where: { $0.id == overrideID }) { return watch }
        }
        if let core = CoreInstruments.byID(options.menuBarSymbol) {
            return core
        }
        if let watch = state.watchlist.first(where: { $0.id == options.menuBarSymbol }) {
            return watch
        }
        return CoreInstruments.xau
    }

    /// Price direction follows the saved market convention even with a blue interface accent.
    public static func semanticTone(
        changePercent: Double?,
        convention: PriceColorConvention
    ) -> String {
        guard let changePercent, changePercent.isFinite else { return "neutral" }
        if abs(changePercent) < 0.005 { return "neutral" }
        switch convention {
        case .redUp:
            return changePercent > 0 ? "critical" : "success"
        case .greenUp:
            return changePercent > 0 ? "success" : "critical"
        }
    }

    private static func menuBarTone(
        changePercent: Double?,
        convention: PriceColorConvention
    ) -> String {
        guard let changePercent, changePercent.isFinite, abs(changePercent) >= 0.005 else {
            return "neutral"
        }
        switch convention {
        case .redUp:
            return changePercent > 0 ? "warning" : "healthy"
        case .greenUp:
            return changePercent > 0 ? "healthy" : "critical"
        }
    }

    private static func effectiveChangePercent(
        range: MarketRange,
        quote: MarketQuote?,
        trend: MarketTrendSeries?
    ) -> Double? {
        if range == .intraday {
            return quote?.changePercent ?? trend?.periodChangePercent
        }
        return trend?.periodChangePercent ?? quote?.changePercent
    }

    public static func formatPrice(_ value: Double, market: MarketKind, compact: Bool) -> String {
        let prefix = market.currencyPrefix
        let formatted = formatPlainNumber(value, compact: compact)
        return "\(prefix)\(formatted)"
    }

    public static func formatPlainNumber(_ value: Double, compact: Bool = false) -> String {
        guard value.isFinite else { return "—" }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.usesGroupingSeparator = !compact || value >= 10_000
        if value >= 10_000 && compact {
            formatter.minimumFractionDigits = 0
            formatter.maximumFractionDigits = 0
        } else {
            formatter.minimumFractionDigits = 2
            formatter.maximumFractionDigits = 2
        }
        return formatter.string(from: NSNumber(value: value)) ?? String(format: "%.2f", value)
    }

    public static func formatPercent(_ value: Double, compact: Bool) -> String {
        guard value.isFinite else { return "—" }
        let threshold = compact ? 0.05 : 0.005
        let normalized = abs(value) < threshold ? 0.0 : value
        let sign = normalized > 0 ? "+" : ""
        return compact ? String(format: "%@%.1f%%", sign, normalized) : String(format: "%@%.2f%%", sign, normalized)
    }

    private static func marketSymbol(for market: MarketKind) -> String {
        switch market {
        case .goldGlobal, .goldCN: "scalemass"
        case .usIndex, .usStock: "dollarsign.circle"
        case .hkIndex, .hkStock: "building.columns"
        case .cnIndex, .cnStock: "chart.line.uptrend.xyaxis"
        }
    }

    private static func localizedSourceLabel(_ raw: String, locale: MarketLocale) -> String {
        switch raw {
        case "sina+tencent": return locale.t("新浪/腾讯行情", "Sina/Tencent")
        case "sina": return locale.t("新浪行情", "Sina Feed")
        case "tencent": return locale.t("腾讯行情", "Tencent Feed")
        case "eastmoney": return locale.t("东财行情", "Eastmoney Feed")
        case "offline": return locale.t("缓存模式", "Cached")
        default:
            if raw.contains("sina") || raw.contains("tencent") {
                return locale.t("多源实时", "Multi-feed")
            }
            return raw
        }
    }

    private static func formatTimeHHMMSS(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: date)
    }

    /// Formats a closed market label with its real close date & time (e.g. `已收 12-07 15:05`),
    /// avoiding confusing "Prev close" wording when the main readout is already today's close.
    public static func statusLabel(
        for market: MarketKind,
        sessionState: MarketSessionState,
        quote: MarketQuote?,
        locale: MarketLocale
    ) -> String {
        if sessionState == .closed,
           let stamp = formatQuoteMonthDayTime(quote?.quoteTimeText, clampedCloseFor: market) {
            return locale.t("已收 \(stamp)", "Closed \(stamp)")
        }
        return sessionState.label(for: market, locale: locale)
    }

    /// Normalizes common exchange timestamps (`20261207150500`, `2026/12/07 16:08:27`, `2026-12-04 17:15:59`, `15:29:56`)
    /// into a compact `MM-dd HH:mm` (or `HH:mm`) readout. When `clampedCloseFor` is provided for closed A-share/US
    /// sessions, post-close settlement ticks (e.g., 16:14 CST for SSE or 17:15 EST for NDX) normalize to official close.
    public static func formatQuoteMonthDayTime(
        _ raw: String?,
        clampedCloseFor market: MarketKind? = nil
    ) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        func normalizeCloseHHMM(monthDay: String?, hh: String, mi: String) -> String {
            var outHH = hh
            var outMI = mi
            if let market, let h = Int(hh), let m = Int(mi) {
                let mins = h * 60 + m
                switch market {
                case .cnIndex, .cnStock:
                    if mins > 15 * 60 && mins <= 18 * 60 {
                        outHH = "15"
                        outMI = "00"
                    }
                case .usIndex, .usStock:
                    if mins > 16 * 60 && mins <= 18 * 60 {
                        outHH = "16"
                        outMI = "00"
                    }
                default:
                    break
                }
            }
            if let monthDay {
                return "\(monthDay) \(outHH):\(outMI)"
            }
            return "\(outHH):\(outMI)"
        }

        // 14-digit compact format: YYYYMMDDHHmmss (Tencent A-share)
        if trimmed.count >= 12, trimmed.prefix(12).allSatisfy(\.isNumber) {
            let chars = Array(trimmed)
            let month = String(chars[4...5])
            let day = String(chars[6...7])
            let hour = String(chars[8...9])
            let minute = String(chars[10...11])
            return normalizeCloseHHMM(monthDay: "\(month)-\(day)", hh: hour, mi: minute)
        }

        // Separated date & time: YYYY-MM-DD HH:mm[:ss] or YYYY/MM/DD HH:mm[:ss]
        let normalized = trimmed.replacingOccurrences(of: "/", with: "-")
        let parts = normalized.split(whereSeparator: { $0 == " " || $0 == "T" }).map(String.init)
        if parts.count >= 2 {
            let datePieces = parts[0].split(separator: "-").map(String.init)
            let timePieces = parts[1].split(separator: ":").map(String.init)
            if datePieces.count == 3, timePieces.count >= 2 {
                let mm = datePieces[1].count == 1 ? "0\(datePieces[1])" : datePieces[1]
                let dd = datePieces[2].count == 1 ? "0\(datePieces[2])" : datePieces[2]
                let hh = timePieces[0].count == 1 ? "0\(timePieces[0])" : timePieces[0]
                let mi = timePieces[1].count == 1 ? "0\(timePieces[1])" : timePieces[1]
                return normalizeCloseHHMM(monthDay: "\(mm)-\(dd)", hh: hh, mi: mi)
            }
        }

        // Time-only fallback: HH:mm[:ss]
        let timeOnly = trimmed.split(separator: ":").map(String.init)
        if timeOnly.count >= 2, timeOnly[0].count <= 2, timeOnly[1].count == 2 {
            let hh = timeOnly[0].count == 1 ? "0\(timeOnly[0])" : timeOnly[0]
            return normalizeCloseHHMM(monthDay: nil, hh: hh, mi: timeOnly[1])
        }

        return nil
    }
}

extension MarketPresenter {
    private static func chartDocument(_ state: PersistedMarketState, _ options: MarketOptions, _ loc: MarketLocale,
                                      _ selected: String?, compact: Bool, initial: [[String: Any]],
                                      missed: Set<String>, timeAxis: Bool, undo: (id: String, name: String)? = nil) -> [String: Any] {
        let range = timeAxis ? state.visibleRange : state.selectedRange
        let symbols = state.visibleCharts
        let selectedID = symbols.first(where: { $0.id == selected })?.id ?? symbols.first?.id
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.groupingSize = 3
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 2
        let limit = compact ? 96 : 256
        let stamp = DateFormatter()
        stamp.locale = Locale(identifier:"en_US_POSIX")
        stamp.dateFormat = "MM-dd HH:mm"
        let lines: [[String: Any]] = symbols.map { inst in
            let q = state.cachedQuotes[inst.id].flatMap { $0.price.isFinite && $0.price > 0 ? $0 : nil }
            let trend = state.observations(inst.id, range)
            let timeline = trend.flatMap { MarketTimeline($0, market: inst.market, limit:limit) }
            // The headline shows a quote. Its change must end at that same price,
            // even if the last observation on the chart is older or newer.
            let change = q.flatMap { quote -> Double? in
                if range == .intraday { return quote.changePercent }
                guard let base = timeline?.base else { return nil }
                let delta = (quote.price / base - 1) * 100
                return delta.isFinite ? delta : nil
            }
            let price = q?.price
            let isCached = missed.contains(inst.id)
            let name = chartName(inst, loc)
            var item: [String: Any] = [
                "id": inst.id, "title": name, "subtitle": inst.symbol,
                "selected": inst.id == selectedID,
                "value": price.map { formatPrice($0, market: inst.market, compact: false) } ?? "—",
                "tone": semanticTone(changePercent: change, convention: options.colorConvention),
                "status": price == nil ? loc.t("暂无报价","No quote") :
                    loc.t("该周期暂无曲线","No series for this period"),
                "action": ["id": "inspect-series", "title": name, "payload": ["instrumentId": inst.id]] as [String: Any]
            ]
            if !compact && (inst.id == selectedID || !timeAxis) {
                item["actions"] = [["id":"chart-remove","title":loc.t("移出自选","Remove from watchlist"),
                                    "style":"quiet","systemImage":"star.fill","payload":["instrumentId":inst.id]] as [String:Any]]
            }
            if let q {
                if isCached {
                    item["detail"] = cachedDetail(q, locale:loc, stamp:stamp)
                } else if timeAxis {
                    item["detail"] = formatQuoteMonthDayTime(q.quoteTimeText)
                } else {
                    item["detail"] = formatQuoteMonthDayTime(q.quoteTimeText) ?? stamp.string(from:q.fetchedAt)
                }
            } else {
                item["detail"] = loc.t("暂无报价","No quote")
            }
            func reference(_ base: Double?) -> String? {
                guard let base, base.isFinite, base > 0 else { return nil }
                let tag = range == .intraday ? loc.t("昨收 ","Prev. ") : loc.t("期初 ","Start ")
                return tag + (formatter.string(from: NSNumber(value:base)) ?? String(format:"%.2f",base))
            }
            if timeAxis {
                switch inst.market {
                case .goldCN: item["unit"] = loc.t("元/克","CNY/g")
                case .goldGlobal: item["unit"] = loc.t("美元/盎司","USD/oz")
                case .usIndex, .cnIndex, .hkIndex: item["unit"] = loc.t("点","pts")
                default: break
                }
                if q != nil { item["reference"] = reference(range == .intraday ? q?.previousClose : timeline?.base) }
                item["pointReference"] = reference(timeline?.base)
            }
            item["badge"] = change.map { formatPercent($0, compact: false) }
            guard let timeline else { return item }
            item["points"] = timeline.points.map { sample -> [String:Any] in
                let text = formatter.string(from:NSNumber(value:sample.amount)) ?? String(format:"%.2f",sample.amount)
                var point: [String:Any] = ["label":sample.label, "amount":sample.amount,
                                           "text":inst.market.currencyPrefix + text]
                if timeAxis {
                    point["position"] = sample.position
                    point["axisLabel"] = sample.axis
                    if sample.breakBefore { point["breakBefore"] = true }
                }
                if let base = timeline.base {
                    let delta = (sample.amount/base-1)*100
                    point["change"] = formatPercent(delta, compact:false)
                    point["tone"] = semanticTone(changePercent:delta, convention:options.colorConvention)
                }
                return point
            }
            return item
        }
        var panel: [String: Any] = ["layout": "series", "items": lines, "title": loc.t("自选行情","Watchlist")]
        var blocks = initial
        var doc: [String: Any] = ["title": loc.t("投资趋势", "Market Trends")]
        if let undo {
            let action = ["id":"chart-undo", "title":loc.t("撤销","Undo"), "style":"quiet", "payload":["undoId":undo.id]] as [String:Any]
            blocks.append(["type":"instrument","id":"chart-removed","panel":["layout":"note",
                 "title":loc.t("已移出","Removed ") + undo.name, "actions":[action]] as [String:Any]])
        }
        let currentIDs = Set(symbols.map(\.id))
        let available = state.candidates.filter { !currentIDs.contains($0.id) }
        let add = loc.t("添加自选","Add to watchlist")
        if !available.isEmpty && symbols.count < 36 && (!compact || symbols.isEmpty) {
            let choices = available.prefix(36).map { item in
                ["value":item.id, "label":chartName(item,loc), "caption":item.symbol]
            }
            let field = ["key":"symbol","kind":"choice","label":add,"choices":choices] as [String:Any]
            let form = ["title":add,"submitOnChoice":true,"fields":[field]] as [String:Any]
            var action = ["id":"chart-add","title":add,"style":symbols.isEmpty ? "primary":"quiet",
                          "systemImage":"plus","form":form] as [String:Any]
            if compact && timeAxis { action["openInWindow"] = true }
            if symbols.isEmpty {
                blocks.append(["id":"chart-empty","type":"actions","items":[action]])
            } else { panel["actions"] = [action] }
        }
        if !symbols.isEmpty {
            let ranges = timeAxis ? state.availableRanges : MarketRange.allCases
            if ranges.count > 1 {
                let control = rangeActionBar(selected: range, locale: loc, id: "market-popover-range", ranges:ranges)
                if compact { blocks.append(control) }
                else { panel["choices"] = control["items"] }
            }
            let failures = symbols.filter { missed.contains($0.id) }
            if !timeAxis && !failures.isEmpty {
                let hasHistory = failures.contains { state.cachedQuotes[$0.id] != nil }
                let message = hasHistory ? loc.t("行情未更新，显示上次行情。","Quotes delayed. Showing last available prices.")
                                         : loc.t("暂时无法获取行情","Quotes temporarily unavailable")
                blocks.append(["type":"instrument","id":"market-note",
                               "panel":["layout":"note","title":message,"tone":"warning","systemImage":"clock"]])
            }
            blocks.append(["id":"market-series","type":"instrument","panel":panel])
        }
        doc["blocks"] = blocks
        return doc
    }

    static func chartName(_ item: MarketInstrument, _ loc: MarketLocale) -> String {
        switch item.market {
        case .goldGlobal: loc.t("国际现货黄金","Spot gold")
        case .goldCN: loc.t("上金所黄金","SGE gold")
        default: item.displayName(locale: loc)
        }
    }
}
