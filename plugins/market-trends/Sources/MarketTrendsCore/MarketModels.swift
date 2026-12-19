import Foundation

public enum MarketLocale: String, Codable, Sendable, Equatable {
    case zhHans = "zh-Hans"
    case en = "en"

    public init(raw: String?) {
        let lower = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("en") {
            self = .en
        } else {
            self = .zhHans
        }
    }

    public func t(_ zh: String, _ en: String) -> String {
        self == .en ? en : zh
    }
}

public enum MarketRange: String, Codable, Sendable, Equatable, CaseIterable {
    case intraday = "1d"
    case fiveDay = "5d"
    case thirtyDay = "30d"

    public func title(locale: MarketLocale) -> String {
        switch self {
        case .intraday: locale.t("分时", "Intraday")
        case .fiveDay: locale.t("5 日", "5D")
        case .thirtyDay: locale.t("30 日", "30D")
        }
    }
}

public enum GoldQuoteMode: String, Codable, Sendable, Equatable {
    case xau = "xau"
    case au9999 = "au9999"

    public var instrumentID: String { rawValue }
}

public enum PriceColorConvention: String, Codable, Sendable, Equatable {
    case redUp = "redUp"
    case greenUp = "greenUp"

    public init(raw: String?) {
        let trimmed = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        self = trimmed == "greenUp" ? .greenUp : .redUp
    }
}

public enum MarketKind: String, Codable, Sendable, Equatable {
    case goldGlobal
    case goldCN
    case usIndex
    case cnIndex
    case hkIndex
    case usStock
    case cnStock
    case hkStock

    public var shortTag: String {
        switch self {
        case .goldGlobal: "XAU"
        case .goldCN: "SGE"
        case .usIndex, .usStock: "US"
        case .cnIndex, .cnStock: "CN"
        case .hkIndex, .hkStock: "HK"
        }
    }

    public var isDelayedByFreeFeed: Bool {
        self == .hkIndex || self == .hkStock
    }

    public var currencyPrefix: String {
        switch self {
        case .goldGlobal, .usStock: "$"
        case .goldCN, .cnStock: "¥"
        case .hkStock: "HK$"
        case .usIndex, .cnIndex, .hkIndex: ""
        }
    }

    public var unitSuffix: String? {
        switch self {
        case .goldGlobal: "USD/oz"
        case .goldCN: "CNY/g"
        default: nil
        }
    }
}

public struct MarketInstrument: Codable, Sendable, Equatable, Hashable, Identifiable {
    public let id: String
    public let symbol: String
    public let nameZh: String
    public let nameEn: String
    public let shortZh: String
    public let shortEn: String
    public let market: MarketKind
    public let sinaCode: String
    public let tencentCode: String?
    public let eastmoneySecID: String?
    public let isCore: Bool

    public init(
        id: String,
        symbol: String,
        nameZh: String,
        nameEn: String,
        shortZh: String,
        shortEn: String,
        market: MarketKind,
        sinaCode: String,
        tencentCode: String?,
        eastmoneySecID: String?,
        isCore: Bool
    ) {
        self.id = id
        self.symbol = symbol
        self.nameZh = nameZh
        self.nameEn = nameEn
        self.shortZh = shortZh
        self.shortEn = shortEn
        self.market = market
        self.sinaCode = sinaCode
        self.tencentCode = tencentCode
        self.eastmoneySecID = eastmoneySecID
        self.isCore = isCore
    }

    public func displayName(locale: MarketLocale) -> String {
        locale == .en ? nameEn : nameZh
    }

    public func shortName(locale: MarketLocale) -> String {
        locale == .en ? shortEn : shortZh
    }
}

/// The 5 default user-approved core trackers (gold carries both global XAU and domestic AU9999 feeds).
public enum CoreInstruments {
    public static let xau = MarketInstrument(
        id: "xau",
        symbol: "XAU",
        nameZh: "黄金 · 伦敦现货 XAU",
        nameEn: "Gold · Spot XAU",
        shortZh: "伦敦金",
        shortEn: "XAU",
        market: .goldGlobal,
        sinaCode: "hf_XAU",
        tencentCode: nil,
        eastmoneySecID: "122.XAU",
        isCore: true
    )

    public static let au9999 = MarketInstrument(
        id: "au9999",
        symbol: "AU9999",
        nameZh: "黄金 · 上金所 AU9999",
        nameEn: "Gold · SGE AU9999",
        shortZh: "沪金99",
        shortEn: "AU9999",
        market: .goldCN,
        sinaCode: "gds_AU9999",
        tencentCode: nil,
        eastmoneySecID: "118.AU9999",
        isCore: true
    )

    public static let ndx = MarketInstrument(
        id: "ndx",
        symbol: "NDX",
        nameZh: "纳指 100",
        nameEn: "NASDAQ 100",
        shortZh: "纳指100",
        shortEn: "NDX",
        market: .usIndex,
        sinaCode: "gb_ndx",
        tencentCode: "usNDX",
        eastmoneySecID: "100.NDX100",
        isCore: true
    )

    public static let spx = MarketInstrument(
        id: "spx",
        symbol: "SPX",
        nameZh: "标普 500",
        nameEn: "S&P 500",
        shortZh: "标普500",
        shortEn: "SPX",
        market: .usIndex,
        sinaCode: "gb_inx",
        tencentCode: "usINX",
        eastmoneySecID: "100.SPX",
        isCore: true
    )

    public static let sse = MarketInstrument(
        id: "sse",
        symbol: "000001",
        nameZh: "上证指数",
        nameEn: "SSE Composite",
        shortZh: "上证",
        shortEn: "SSE",
        market: .cnIndex,
        sinaCode: "s_sh000001",
        tencentCode: "sh000001",
        eastmoneySecID: "1.000001",
        isCore: true
    )

    public static let hsi = MarketInstrument(
        id: "hsi",
        symbol: "HSI",
        nameZh: "恒生指数",
        nameEn: "Hang Seng",
        shortZh: "恒生",
        shortEn: "HSI",
        market: .hkIndex,
        sinaCode: "hkHSI",
        tencentCode: "hkHSI",
        eastmoneySecID: "100.HSI",
        isCore: true
    )

    public static let nqFuture = MarketInstrument(
        id: "nq_fut",
        symbol: "NQ",
        nameZh: "纳指 100 期货",
        nameEn: "NASDAQ 100 Futures",
        shortZh: "纳指期",
        shortEn: "NQ",
        market: .goldGlobal,
        sinaCode: "hf_NQ",
        tencentCode: nil,
        eastmoneySecID: nil,
        isCore: false
    )

    public static let esFuture = MarketInstrument(
        id: "es_fut",
        symbol: "ES",
        nameZh: "标普 500 期货",
        nameEn: "S&P 500 Futures",
        shortZh: "标普期",
        shortEn: "ES",
        market: .goldGlobal,
        sinaCode: "hf_ES",
        tencentCode: nil,
        eastmoneySecID: nil,
        isCore: false
    )

    public static let all: [MarketInstrument] = [xau, au9999, ndx, spx, sse, hsi]
    /// Auxiliary 23x5 US index futures piggybacked on the same Sina batch request to show live pre/after-hours moves.
    public static let auxiliaryFutures: [MarketInstrument] = [nqFuture, esFuture]
    public static let usIndices: [MarketInstrument] = [ndx, spx]
    public static let apacIndices: [MarketInstrument] = [sse, hsi]
    public static let allIndices: [MarketInstrument] = [ndx, spx, sse, hsi]

    static func quoteBatch(_ instruments: [MarketInstrument]) -> [MarketInstrument] {
        let ids = Set(instruments.map(\.id))
        guard ids.contains(ndx.id) || ids.contains(spx.id) else { return instruments }
        return instruments + auxiliaryFutures.filter { !ids.contains($0.id) }
    }

    public static func byID(_ id: String) -> MarketInstrument? {
        all.first { $0.id == id }
    }
}

public struct MarketQuote: Codable, Sendable, Equatable {
    public let instrumentID: String
    public let price: Double
    public let previousClose: Double?
    public let change: Double?
    public let changePercent: Double?
    public let dayHigh: Double?
    public let dayLow: Double?
    public let source: String
    public let quoteTimeText: String?
    public let fetchedAt: Date

    public init(
        instrumentID: String,
        price: Double,
        previousClose: Double? = nil,
        change: Double? = nil,
        changePercent: Double? = nil,
        dayHigh: Double? = nil,
        dayLow: Double? = nil,
        source: String,
        quoteTimeText: String? = nil,
        fetchedAt: Date = .now
    ) {
        self.instrumentID = instrumentID
        self.price = price
        self.previousClose = previousClose
        if let change {
            self.change = change
        } else if let previousClose, previousClose > 0 {
            self.change = price - previousClose
        } else {
            self.change = nil
        }
        if let changePercent {
            self.changePercent = changePercent
        } else if let previousClose, previousClose > 0 {
            self.changePercent = ((price - previousClose) / previousClose) * 100.0
        } else {
            self.changePercent = nil
        }
        self.dayHigh = dayHigh
        self.dayLow = dayLow
        self.source = source
        self.quoteTimeText = quoteTimeText
        self.fetchedAt = fetchedAt
    }
}

public struct MarketTrendSeries: Codable, Sendable, Equatable {
    public let instrumentID: String
    public let range: MarketRange
    public let prices: [Double]
    public let sampleLabels: [String]?
    public let referencePrice: Double?
    public let periodHigh: Double?
    public let periodLow: Double?
    public let source: String
    public let fetchedAt: Date

    public init(
        instrumentID: String,
        range: MarketRange,
        prices: [Double],
        sampleLabels: [String]? = nil,
        referencePrice: Double?,
        periodHigh: Double? = nil,
        periodLow: Double? = nil,
        source: String,
        fetchedAt: Date = .now
    ) {
        self.instrumentID = instrumentID
        self.range = range
        self.prices = prices
        self.sampleLabels = sampleLabels?.count == prices.count ? sampleLabels : nil
        self.referencePrice = referencePrice
        self.periodHigh = periodHigh ?? prices.max()
        self.periodLow = periodLow ?? prices.min()
        self.source = source
        self.fetchedAt = fetchedAt
    }

    public var periodChangePercent: Double? {
        guard let last = prices.last else { return nil }
        let base = referencePrice ?? prices.first
        guard let base, base > 0 else { return nil }
        return ((last - base) / base) * 100.0
    }
}

public struct MarketOptions: Codable, Sendable, Equatable {
    public var menuBarSymbol: String
    public var colorConvention: PriceColorConvention

    public init(menuBarSymbol: String = "xau", colorConvention: PriceColorConvention = .redUp) {
        self.menuBarSymbol = menuBarSymbol
        self.colorConvention = colorConvention
    }
}

public struct MarketStatusBanner: Sendable, Equatable {
    public let title: String
    public let message: String
    public let tone: String

    public init(title: String, message: String, tone: String) {
        self.title = title
        self.message = message
        self.tone = tone
    }
}

public struct PersistedMarketState: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var selectedRange: MarketRange
    public var goldMode: GoldQuoteMode
    public var pinnedSymbolOverride: String?
    public var watchlist: [MarketInstrument]
    /// Page and popover visibility is independent of subscriptions and menu bar pinning.
    public var hiddenChartIDs: [String]?

    var chartOptions: [MarketInstrument] {
        let gold = goldMode == .xau ? CoreInstruments.xau : CoreInstruments.au9999
        var seen = Set<String>()
        return ([gold] + CoreInstruments.allIndices + watchlist.prefix(30)).filter { seen.insert($0.id).inserted }
    }

    // nil uses the legacy gold preference and hidden rows. An explicit [] is a real empty list.
    public var chartOrder: [String]?

    static let suggested: [MarketInstrument] = [
        ("AAPL","苹果","Apple"), ("NVDA","英伟达","NVIDIA"), ("MSFT","微软","Microsoft")
    ].map { code, zh, en in
        StockSearchCandidate(symbol: code, nameZh: zh, nameEn: en, market: .usStock,
                             sinaCode: "gb_" + code.lowercased(), tencentCode: "us" + code,
                             eastmoneySecID: "105." + code).toInstrument()
    }

    var candidates: [MarketInstrument] {
        var seen = Set<String>()
        return (chartOptions + [CoreInstruments.xau,CoreInstruments.au9999] + Self.suggested)
            .filter { seen.insert($0.id).inserted }
    }

    var visibleCharts: [MarketInstrument] {
        if let chartOrder {
            let lookup = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) })
            var seen = Set<String>()
            return chartOrder.filter { seen.insert($0).inserted }.prefix(36).compactMap { lookup[$0] }
        }
        let options = chartOptions
        let hidden = Set(hiddenChartIDs ?? [])
        let visible = options.filter { !hidden.contains($0.id) }
        return visible.isEmpty ? options : visible
    }
    public var cachedQuotes: [String: MarketQuote]
    public var cachedTrends: [String: MarketTrendSeries]

    public init(
        schemaVersion: Int = 1,
        selectedRange: MarketRange = .intraday,
        goldMode: GoldQuoteMode = .xau,
        pinnedSymbolOverride: String? = nil,
        watchlist: [MarketInstrument] = [],
        cachedQuotes: [String: MarketQuote] = [:],
        cachedTrends: [String: MarketTrendSeries] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.selectedRange = selectedRange
        self.goldMode = goldMode
        self.pinnedSymbolOverride = pinnedSymbolOverride
        self.watchlist = watchlist
        self.cachedQuotes = cachedQuotes
        self.cachedTrends = cachedTrends
    }

    public static func trendKey(instrumentID: String, range: MarketRange) -> String {
        "\(instrumentID)|\(range.rawValue)"
    }
}
