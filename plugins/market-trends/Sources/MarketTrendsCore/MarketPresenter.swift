import Foundation

public enum MarketPresenter {
    public static let pluginID = "com.aibro.plugin.market-trends"
    public static let pluginVersion = "1.0.1"

    // MARK: - Menu Bar Payload

    public static func menuBarPayload(
        state: PersistedMarketState,
        options: MarketOptions,
        locale: MarketLocale,
        now: Date = .now
    ) -> [String: Any] {
        let pluginName = locale.t("投资趋势", "Market Trends")
        let target = resolvePinnedInstrument(state: state, options: options)
        let quote = state.cachedQuotes[target.id]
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
            detailed = buildMenuBarDetailed(target: target, quote: quote, state: state, locale: locale)
            tone = menuBarTone(changePercent: quote.changePercent, convention: options.colorConvention)
        } else {
            compact = "\(shortName) —"
            standard = "\(shortName) —"
            detailed = locale.t("\(shortName) 正在获取行情…", "\(shortName) loading…")
            tone = "neutral"
        }

        let tooltip = buildTooltip(state: state, locale: locale, now: now)

        return [
            "pluginID": pluginID,
            "pluginName": pluginName,
            "symbol": "chart.line.uptrend.xyaxis",
            "compactText": compact,
            "standardText": standard,
            "detailedText": detailed,
            "tone": tone,
            "tooltip": tooltip,
            "needsAttention": false,
        ]
    }

    private static func buildMenuBarDetailed(
        target: MarketInstrument,
        quote: MarketQuote,
        state: PersistedMarketState,
        locale: MarketLocale
    ) -> String {
        let shortName = target.shortName(locale: locale)
        let priceText = formatPrice(quote.price, market: target.market, compact: false)
        let pctText = quote.changePercent.map { formatPercent($0, compact: false) } ?? ""
        let base = pctText.isEmpty ? "\(shortName) \(priceText)" : "\(shortName) \(priceText) \(pctText)"

        if target.id == "au9999", let xau = state.cachedQuotes["xau"] {
            let xauPrice = formatPrice(xau.price, market: .goldGlobal, compact: true)
            return "\(base) · XAU \(xauPrice)"
        }
        if target.id == "xau", let au = state.cachedQuotes["au9999"] {
            let auPrice = formatPrice(au.price, market: .goldCN, compact: true)
            return "\(base) · AU9999 \(auPrice)"
        }
        return base
    }

    private static func buildTooltip(
        state: PersistedMarketState,
        locale: MarketLocale,
        now: Date
    ) -> String {
        var lines: [String] = []
        let activeGold = state.goldMode == .xau ? CoreInstruments.xau : CoreInstruments.au9999
        let ordered = [activeGold] + CoreInstruments.allIndices + Array(state.watchlist.prefix(3))
        for inst in ordered {
            let name = inst.shortName(locale: locale)
            if let q = state.cachedQuotes[inst.id] {
                let p = formatPrice(q.price, market: inst.market, compact: false)
                let c = q.changePercent.map { formatPercent($0, compact: false) } ?? "—"
                lines.append("\(name)：\(p) (\(c))")
            } else {
                lines.append("\(name)：—")
            }
        }
        let stamp = formatTimeHHMMSS(now)
        lines.append(locale.t("更新于 \(stamp)", "Updated \(stamp)"))
        return lines.joined(separator: "\n")
    }

    // MARK: - 380pt Menu Bar Popover Document

    public static func popoverDocument(
        state: PersistedMarketState,
        options: MarketOptions,
        locale: MarketLocale,
        now: Date = .now
    ) -> [String: Any] {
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
        now: Date = .now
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
        id: String
    ) -> [String: Any] {
        let items: [[String: Any]] = MarketRange.allCases.map { range in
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
        let trend = state.cachedTrends[PersistedMarketState.trendKey(instrumentID: active.id, range: state.selectedRange)]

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
        let session = MarketSchedule.sessionState(for: active.market, at: now).label(for: active.market, locale: locale)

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
        subtitleParts.append(session)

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
        let trend = state.cachedTrends[PersistedMarketState.trendKey(instrumentID: instrument.id, range: state.selectedRange)]
        let effectiveChange = effectiveChangePercent(range: state.selectedRange, quote: quote, trend: trend)

        let value = quote.map { formatPrice($0.price, market: instrument.market, compact: false) } ?? "—"
        let badge = effectiveChange.map { formatPercent($0, compact: false) }
        let tone = semanticTone(changePercent: effectiveChange, convention: options.colorConvention)
        let sessionState = MarketSchedule.sessionState(for: instrument.market, at: now)
        let session = sessionState.label(for: instrument.market, locale: locale)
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
                    detail = locale.t("期指 \(futPrice)\(futPct) · 现货休市", "Futures \(futPrice)\(futPct) · Cash closed")
                }
            } else if compact {
                if let prev = quote?.previousClose {
                    detail = locale.t("昨收 \(formatPlainNumber(prev)) · \(session)", "Prev \(formatPlainNumber(prev)) · \(session)")
                } else {
                    detail = session
                }
            } else {
                let high = quote?.dayHigh ?? trend?.periodHigh
                let low = quote?.dayLow ?? trend?.periodLow
                if let high, let low {
                    let h = formatPlainNumber(high)
                    let l = formatPlainNumber(low)
                    if instrument.market.isDelayedByFreeFeed {
                        detail = locale.t("\(session) · 高 \(h) · 低 \(l)", "\(session) · H \(h) · L \(l)")
                    } else {
                        detail = locale.t("高 \(h) · 低 \(l) · \(session)", "H \(h) · L \(l) · \(session)")
                    }
                } else {
                    detail = session
                }
            }
        } else {
            let prefix = state.selectedRange.title(locale: locale)
            if let high = trend?.periodHigh, let low = trend?.periodLow {
                detail = "\(prefix) \(formatPlainNumber(low)) – \(formatPlainNumber(high))"
            } else {
                detail = session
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
        let session = MarketSchedule.sessionState(for: instrument.market, at: now).label(for: instrument.market, locale: locale)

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

    /// Maps price direction cleanly onto Direction A semantic tones while keeping
    /// `redUp` metric values in neutral dark ink (using signal orange-red `accent` for gains and Swiss green `success` for drops).
    public static func semanticTone(
        changePercent: Double?,
        convention: PriceColorConvention
    ) -> String {
        guard let changePercent, changePercent.isFinite else { return "neutral" }
        if abs(changePercent) < 0.005 { return "neutral" }
        switch convention {
        case .redUp:
            return changePercent > 0 ? "accent" : "success"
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
}
