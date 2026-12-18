import Foundation
@testable import MarketTrendsCore
import XCTest

final class MarketTrendsCoreTests: XCTestCase {
    // MARK: - Feed Parsers

    func testParseSinaAllCoreFeeds() {
        let raw = """
        var hq_str_hf_XAU="3767.57,3794.920,3767.57,3767.92,3823.05,3753.20,15:05:00,3794.92,3799.05,0,0,0,2026-12-07,伦敦金";
        var hq_str_gds_AU9999="808.00,0,807.55,808.00,814.00,779.00,15:05:05,782.49,786.50,701682,186.00,2617.00,2026-12-07,沪金99";
        var hq_str_gb_ndx="纳斯达克100,26895.3871,-2.59,2026-12-05 09:16:24,-715.6057,27119.5814,27274.0910,26791.5352,31361.3691,22841.4180,1654324741,1562750648,0,0.00,--,0.00,0.00,0.00,0.00,0,0,0.0000,0.00,0.00,,Dec 04 05:15PM EST,27610.9928";
        var hq_str_gb_inx="标普500指数,7297.0698,-1.47,2026-12-05 05:45:44,-108.9100,7351.6899,7372.1401,7269.2002,7844.5200,6316.9102,3153024254,3457000477,0,0.00,--,0.00,0.00,0.00,0.00,0,0,0.0000,0.00,0.00,,Dec 04 04:45PM EST,7405.9800";
        var hq_str_s_sh000001="上证指数,3600.6209,-18.0681,-0.50,4552263,73322067";
        var hq_str_hkHSI="HSI,恒生指数,22337.250,22272.520,22544.390,22206.530,22395.400,122.881,0.552,0,0,153661161,9872790019,0,0,28056.100,21915.880,2026/12/07,14:45";
        """

        let quotes = MarketFeedParsers.parseSinaQuotes(raw, instruments: CoreInstruments.all)
        XCTAssertEqual(quotes.count, 6)
        XCTAssertEqual(quotes["xau"]?.price ?? 0, 3767.57, accuracy: 0.01)
        XCTAssertEqual(quotes["xau"]?.previousClose ?? 0, 3794.92, accuracy: 0.01)
        XCTAssertEqual(quotes["au9999"]?.price ?? 0, 808.00, accuracy: 0.01)
        XCTAssertEqual(quotes["au9999"]?.changePercent ?? 0, ((808.00 - 782.49) / 782.49) * 100, accuracy: 0.01)
        XCTAssertEqual(quotes["ndx"]?.price ?? 0, 26895.3871, accuracy: 0.01)
        XCTAssertEqual(quotes["ndx"]?.changePercent ?? 0, -2.59, accuracy: 0.01)
        XCTAssertEqual(quotes["spx"]?.price ?? 0, 7297.0698, accuracy: 0.01)
        XCTAssertEqual(quotes["sse"]?.price ?? 0, 3600.6209, accuracy: 0.01)
        XCTAssertEqual(quotes["hsi"]?.price ?? 0, 22395.40, accuracy: 0.01)
        XCTAssertEqual(quotes["hsi"]?.changePercent ?? 0, 0.552, accuracy: 0.01)
    }

    func testParseTencentBatchQuotes() {
        let raw = """
        v_usNDX="200~纳斯达克100~.NDX~26895.39~27610.99~27119.58~1654324741~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~~2026-12-04 17:15:59~-715.60~-2.59~27274.09~26791.54~USD";
        v_sh000001="1~上证指数~000001~3600.62~3618.69~3606.14~455226318~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~~20261207150500~-18.07~-0.50~3622.40~3578.00~3600.62";
        """
        let quotes = MarketFeedParsers.parseTencentQuotes(raw, instruments: CoreInstruments.all)
        XCTAssertEqual(quotes["ndx"]?.price ?? 0, 26895.39, accuracy: 0.01)
        XCTAssertEqual(quotes["ndx"]?.dayHigh ?? 0, 27274.09, accuracy: 0.01)
        XCTAssertEqual(quotes["sse"]?.dayHigh ?? 0, 3622.40, accuracy: 0.01)
        XCTAssertEqual(quotes["sse"]?.dayLow ?? 0, 3578.00, accuracy: 0.01)
    }

    func testParseTrendSeriesFormats() {
        let sinaUS = """
        /*<script>location.href='//sina.com';</script>*/
        var t=([{"d":"2026-12-03 15:55:00","o":"27500","h":"27550","l":"27480","c":"27520"},{"d":"2026-12-04 09:35:00","o":"27120","h":"27274","l":"27050","c":"27100"},{"d":"2026-12-04 16:00:00","o":"26910","h":"26950","l":"26791","c":"26895.39"}]);
        """
        let usIntraday = MarketFeedParsers.parseSinaUSMinK(
            sinaUS,
            instrumentID: "ndx",
            range: .intraday,
            fallbackPrevClose: 27610.99
        )
        XCTAssertEqual(usIntraday?.prices.count, 2)
        XCTAssertEqual(usIntraday?.referencePrice ?? 0, 27610.99, accuracy: 0.01)

        let us5D = MarketFeedParsers.parseSinaUSMinK(
            sinaUS,
            instrumentID: "ndx",
            range: .fiveDay,
            fallbackPrevClose: nil
        )
        XCTAssertEqual(us5D?.prices.count, 3)

        let sinaXAU = """
        /*<script>location.href='//sina.com';</script>*/
        var t=({"minLine_1d":[["2026-12-07","3794.920","LIFFE","","07:00","3786.640","0","0","3791.626","2026-12-07 07:00:00"],["07:01","3788.100","0","0","3790.0","2026-12-07 07:01:00"],["07:02","3766.310","0","0","3780.0","2026-12-07 07:02:00"]]});
        """
        let xauMin = MarketFeedParsers.parseSinaGlobalGoldMinLine(sinaXAU, instrumentID: "xau", fallbackPrevClose: nil)
        XCTAssertEqual(xauMin?.prices, [3786.64, 3788.10, 3766.31])
        XCTAssertEqual(xauMin?.referencePrice ?? 0, 3794.92, accuracy: 0.01)

        let qqMinuteJSON = Data(#"{"code":0,"data":{"sh000001":{"data":{"data":["0930 3606.14 1 1","0931 3603.70 2 2","0932 3600.62 3 3"]},"qt":{"sh000001":["1","上证指数","000001","3600.62","3618.69"]}}}}"#.utf8)
        let sseMin = MarketFeedParsers.parseTencentMinuteTrend(qqMinuteJSON, code: "sh000001", instrumentID: "sse", fallbackPrevClose: nil)
        XCTAssertEqual(sseMin?.prices, [3606.14, 3603.70, 3600.62])
        XCTAssertEqual(sseMin?.referencePrice ?? 0, 3618.69, accuracy: 0.01)
    }

    func testSparklineNormalizerDownsamplesAndIncludesRefLine() {
        let raw = (0..<240).map { 3600.0 + sin(Double($0) / 15.0) * 30.0 }
        let normalized = SparklineNormalizer.normalize(prices: raw, referencePrice: 3600.0, livePrice: 3612.0)
        XCTAssertNotNil(normalized)
        XCTAssertEqual(normalized?.primary.count, 60)
        XCTAssertEqual(normalized?.secondary?.count, 2)
        for v in normalized?.primary ?? [] {
            XCTAssertTrue(v >= 0 && v <= 1)
        }
        // Flat series stays centered safely at 0.5 without NaN.
        let flat = SparklineNormalizer.normalize(prices: [100, 100, 100], referencePrice: 100)
        XCTAssertEqual(flat?.primary, [0.5, 0.5, 0.5])
        XCTAssertEqual(flat?.secondary, [0.5, 0.5])
    }

    func testSearchSmartboxAndDirectInference() {
        let smartbox = #"v_hint="us~aapl.oq~\u82f9\u679c~pg~GP^hk~00700~\u817e\u8baf\u63a7\u80a1~txkg~GP""#
        let parsed = MarketFeedParsers.parseTencentSmartbox(smartbox)
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0].symbol, "AAPL")
        XCTAssertEqual(parsed[0].nameZh, "苹果")
        XCTAssertEqual(parsed[0].sinaCode, "gb_aapl")
        XCTAssertEqual(parsed[1].symbol, "00700")
        XCTAssertEqual(parsed[1].nameZh, "腾讯控股")

        let directCN = MarketFeedParsers.inferDirectCandidate(query: "600519")
        XCTAssertEqual(directCN?.sinaCode, "sh600519")
        let directHK = MarketFeedParsers.inferDirectCandidate(query: "700")
        XCTAssertEqual(directHK?.sinaCode, "hk00700")
        let directUS = MarketFeedParsers.inferDirectCandidate(query: "NVDA")
        XCTAssertEqual(directUS?.sinaCode, "gb_nvda")
    }

    // MARK: - Multi-Source Fallback & Full JSON-RPC Server Flow

    func testFetcherFallbackFromSinaFailureToTencentAndEastmoney() {
        let transport = MockHTTPTransport { url in
            let s = url.absoluteString
            if s.contains("hq.sinajs.cn") {
                throw MarketFetchError.timeout
            }
            if s.contains("qt.gtimg.cn") {
                let body = """
                v_usNDX="200~纳斯达克100~.NDX~26895.39~27610.99~27119.58~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~~2026-12-04~-715.60~-2.59~27274.09~26791.54~USD";
                v_usINX="200~标普500~.INX~7297.07~7405.98~7351.69~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~~2026-12-04~-108.91~-1.47~7372.14~7269.20~USD";
                v_sh000001="1~上证指数~000001~3600.62~3618.69~3606.14~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~~20261207150500~-18.07~-0.50~3622.40~3578.00~3600.62";
                v_hkHSI="100~恒生指数~HSI~22388.90~22272.52~22337.25~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~~2026/12/07~116.38~0.52~22544.39~22206.53~HKD";
                """
                return HTTPResponseData(statusCode: 200, data: Data(body.utf8))
            }
            if s.contains("push2.eastmoney.com") {
                let json = #"{"rc":0,"data":{"diff":[{"f13":122,"f12":"XAU","f2":3766.31,"f3":-0.76,"f4":-28.84,"f15":3823.14,"f16":3753.30,"f18":3795.15},{"f13":118,"f12":"AU9999","f2":807.55,"f3":3.20,"f4":25.06,"f15":814.00,"f16":779.00,"f18":782.49}]}}"#
                return HTTPResponseData(statusCode: 200, data: Data(json.utf8))
            }
            return HTTPResponseData(statusCode: 404, data: Data())
        }

        let fetcher = MarketDataFetcher(transport: transport)
        let res = fetcher.fetchBatchQuotes(instruments: CoreInstruments.all)
        XCTAssertEqual(res.quotes.count, 6)
        XCTAssertEqual(res.quotes["xau"]?.source, "eastmoney")
        XCTAssertEqual(res.quotes["au9999"]?.source, "eastmoney")
        XCTAssertEqual(res.quotes["ndx"]?.source, "tencent")
        XCTAssertEqual(res.primarySourceLabel, "tencent+eastmoney")
    }

    func testServerProtocolLifecycleActionsAndBilingualRendering() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("aibro-market-trends-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let transport = MockHTTPTransport { url in
            let s = url.absoluteString
            if s.contains("smartbox.gtimg.cn") {
                return HTTPResponseData(statusCode: 200, data: Data(#"v_hint="us~aapl.oq~\u82f9\u679c~pg~GP""#.utf8))
            }
            if s.contains("hq.sinajs.cn") {
                let body = """
                var hq_str_hf_XAU="3766.31,3795.15,3766.31,3766.50,3823.14,3753.30,15:05:00,3795.15,3799.00";
                var hq_str_gds_AU9999="807.55,0,807.55,807.80,814.00,779.00,15:05:05,782.49,786.50";
                var hq_str_gb_ndx="纳斯达克100,26895.39,-2.59,2026-12-05,-715.60,27119.58,27274.09,26791.54,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,27610.99";
                var hq_str_gb_inx="标普500,7297.07,-1.47,2026-12-05,-108.91,7351.69,7372.14,7269.20,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,7405.98";
                var hq_str_s_sh000001="上证指数,3600.62,-18.07,-0.50,0,0";
                var hq_str_hkHSI="HSI,恒生指数,22337.25,22272.52,22544.39,22206.53,22346.24,73.72,0.33,0,0,0,0,0,0,0,0,2026/12/07,14:50";
                var hq_str_gb_aapl="苹果,345.87,-0.28,2026-12-05,-0.98,349.76,350.92,344.27,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,346.85";
                var hq_str_hf_NQ="26816.080,,26832.250,26833.750,27120.000,26621.500,16:56:53,26937.750,26923.750,0,1,1,2026-12-07,纳斯达克期指,0";
                var hq_str_hf_ES="7302.743,,7299.000,7299.250,7331.000,7264.000,16:56:54,7305.000,7300.000,0,4,5,2026-12-07,标普500指数期货,0";
                """
                return HTTPResponseData(statusCode: 200, data: Data(body.utf8))
            }
            if s.contains("qt.gtimg.cn") {
                let body = """
                v_sh000001="1~上证指数~000001~3600.62~3618.69~3606.14~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~~20261207150500~-18.07~-0.50~3622.40~3578.00~3600.62";
                v_usAAPL="200~苹果~AAPL.OQ~345.87~346.85~349.76~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~0~~2026-12-04~-0.98~-0.28~350.92~344.27~USD";
                """
                return HTTPResponseData(statusCode: 200, data: Data(body.utf8))
            }
            if s.contains("GlobalFuturesService.getGlobalFuturesMinLine") {
                return HTTPResponseData(statusCode: 200, data: Data(#"var t=({"minLine_1d":[["2026-12-07","3795.15","LIFFE","","07:00","3799.0","0","0","3799","2026-12-07 07:00"],["07:01","3766.31","0","0","3780","2026-12-07 07:01"]]});"#.utf8))
            }
            if s.contains("InnerFuturesNewService.getMinLine") {
                return HTTPResponseData(statusCode: 200, data: Data(#"var t=([["09:00","786.50","786.50","1","1","782.49"],["15:00","807.55","799.00","1","1"]]);"#.utf8))
            }
            if s.contains("US_MinKService.getMinK") {
                return HTTPResponseData(statusCode: 200, data: Data(#"var t=([{"d":"2026-12-04 09:35:00","o":"27119","h":"27274","l":"27000","c":"27100"},{"d":"2026-12-04 16:00:00","o":"26900","h":"26950","l":"26791","c":"26895.39"}]);"#.utf8))
            }
            if s.contains("minute/query") {
                let code = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "code" })?.value ?? "sh000001"
                let json = #"{"code":0,"data":{"\#(code)":{"data":{"data":["0930 3606.14 1 1","1500 3600.62 2 2"]}}}}"#
                return HTTPResponseData(statusCode: 200, data: Data(json.utf8))
            }
            return HTTPResponseData(statusCode: 404, data: Data())
        }

        let collector = OutputCollector()
        let server = MarketTrendsServer(
            store: MarketStore(),
            fetcher: MarketDataFetcher(transport: transport),
            writer: { collector.append($0) },
            enableTimers: false
        )

        // 1. Handshake
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "plugin.handshake",
            "params": [
                "protocolVersion": 1,
                "locale": "zh-Hans",
                "dataDirectory": tmpDir.path,
                "options": ["menuBarSymbol": "au9999", "colorConvention": "redUp"],
            ],
        ])
        let hs = try XCTUnwrap(collector.response(id: 1)?["result"] as? [String: Any])
        XCTAssertEqual(hs["protocolVersion"] as? Int, 1)
        XCTAssertEqual(hs["pluginID"] as? String, "com.aibro.plugin.market-trends")

        // 2. Force refresh page render (at Mon 16:50 CST when US cash is closed and futures are live)
        var shCal = Calendar(identifier: .gregorian)
        shCal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let monAfternoon = shCal.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 16, minute: 50))!
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": 2,
            "method": "page.render",
            "params": ["forceRefresh": true],
        ], now: monAfternoon)
        let pageDoc = try XCTUnwrap(collector.response(id: 2)?["result"] as? [String: Any])
        XCTAssertEqual(pageDoc["title"] as? String, "投资趋势")
        let blocks = try XCTUnwrap(pageDoc["blocks"] as? [[String: Any]])
        // actions + gold hero + us bento (2) + apac bento (2) + empty watchlist
        XCTAssertEqual(blocks.count, 5)
        XCTAssertEqual(blocks[1]["type"] as? String, "hero")
        XCTAssertNotNil(blocks[1]["sparkline"])
        XCTAssertNotNil(blocks[1]["sparklineSecondary"])
        let usItems = try XCTUnwrap(blocks[2]["items"] as? [[String: Any]])
        XCTAssertEqual(usItems.count, 2)
        // During US cash closure, NQ/ES live futures appear in card detail
        XCTAssertTrue((usItems[0]["detail"] as? String ?? "").contains("期指 26,816.08"))
        let apacItems = try XCTUnwrap(blocks[3]["items"] as? [[String: Any]])
        XCTAssertEqual(apacItems.count, 2)
        // Closed SSE & HSI show explicit close date/time instead of misleading "昨收"
        XCTAssertTrue((apacItems[0]["detail"] as? String ?? "").contains("已收 12-07 15:00"))
        XCTAssertFalse((apacItems[0]["detail"] as? String ?? "").contains("昨收"))
        XCTAssertTrue((apacItems[1]["detail"] as? String ?? "").contains("已收 12-07 14:50"))
        XCTAssertFalse((apacItems[1]["detail"] as? String ?? "").contains("昨收"))
        XCTAssertEqual(blocks[4]["type"] as? String, "empty")

        // 3. Switch gold to Spot XAU
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": 3,
            "method": "page.action",
            "params": ["actionId": "set-gold-xau"],
        ])
        let xauDoc = try XCTUnwrap(collector.response(id: 3)?["result"] as? [String: Any])
        let xauHero = try XCTUnwrap((xauDoc["blocks"] as? [[String: Any]])?[1])
        XCTAssertTrue((xauHero["value"] as? String ?? "").contains("$3,766.31"))

        // 4. Add AAPL via native form action
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": 4,
            "method": "page.action",
            "params": [
                "actionId": "add-watchlist",
                "payload": ["values": ["query": "AAPL", "market": "auto"]],
            ],
        ])
        let addedDoc = try XCTUnwrap(collector.response(id: 4)?["result"] as? [String: Any])
        let watchBlock = try XCTUnwrap((addedDoc["blocks"] as? [[String: Any]])?.last)
        XCTAssertEqual(watchBlock["type"] as? String, "list")
        XCTAssertEqual((watchBlock["rows"] as? [[String: Any]])?.count, 1)

        // 5. Pin AAPL to menu bar & check menubar.render (zh-Hans -> "苹果", en -> "AAPL")
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": 5,
            "method": "page.action",
            "params": [
                "actionId": "manage-watch-us_aapl",
                "payload": ["instrumentId": "us_aapl", "values": ["pinToMenuBar": true, "remove": false]],
            ],
        ])
        server.handleMessageSync(["jsonrpc": "2.0", "id": 6, "method": "menubar.render", "params": [:]])
        let mbZh = try XCTUnwrap(collector.response(id: 6)?["result"] as? [String: Any])
        XCTAssertTrue((mbZh["standardText"] as? String ?? "").contains("苹果"))

        // 6. Switch locale to English & verify menubar + popover + colorConvention option
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "method": "plugin.localeChanged",
            "params": ["locale": "en"],
        ])
        server.handleMessageSync(["jsonrpc": "2.0", "id": 7, "method": "menubar.render", "params": [:]])
        let mbEn = try XCTUnwrap(collector.response(id: 7)?["result"] as? [String: Any])
        XCTAssertTrue((mbEn["standardText"] as? String ?? "").contains("AAPL"))

        server.handleMessageSync([
            "jsonrpc": "2.0",
            "method": "plugin.optionsChanged",
            "params": ["colorConvention": "greenUp"],
        ])
        server.handleMessageSync(["jsonrpc": "2.0", "id": 8, "method": "popover.render", "params": [:]])
        let pop = try XCTUnwrap(collector.response(id: 8)?["result"] as? [String: Any])
        XCTAssertEqual(pop["title"] as? String, "Market Trends")
        let popBlocks = try XCTUnwrap(pop["blocks"] as? [[String: Any]])
        // range bar + gold hero + 4-item 2x2 bento + watchlist (1 row)
        XCTAssertEqual(popBlocks.count, 4)
        let popIndices = try XCTUnwrap(popBlocks[2]["items"] as? [[String: Any]])
        XCTAssertEqual(popIndices.count, 4)
        // Under greenUp, NDX (-2.59%) is critical (red) and HSI (+0.33%) is success (green).
        XCTAssertEqual(popIndices[0]["tone"] as? String, "critical")
        XCTAssertEqual(popIndices[3]["tone"] as? String, "success")

        // 7. Remove AAPL from watchlist and verify empty state returns
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": 9,
            "method": "page.action",
            "params": [
                "actionId": "manage-watch-us_aapl",
                "payload": ["instrumentId": "us_aapl", "values": ["pinToMenuBar": false, "remove": true]],
            ],
        ])
        let removedDoc = try XCTUnwrap(collector.response(id: 9)?["result"] as? [String: Any])
        let removedBlocks = try XCTUnwrap(removedDoc["blocks"] as? [[String: Any]])
        XCTAssertEqual(removedBlocks.last?["type"] as? String, "empty")

        // Re-add AAPL so persistence reload verifies non-empty watchlist
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": 10,
            "method": "page.action",
            "params": [
                "actionId": "add-watchlist",
                "payload": ["values": ["query": "AAPL", "market": "auto"]],
            ],
        ])
        server.handleMessageSync([
            "jsonrpc": "2.0",
            "id": 11,
            "method": "page.action",
            "params": [
                "actionId": "manage-watch-us_aapl",
                "payload": ["instrumentId": "us_aapl", "values": ["pinToMenuBar": true, "remove": false]],
            ],
        ])

        // Check popover closed timestamp formatting too
        server.handleMessageSync(["jsonrpc": "2.0", "id": 12, "method": "popover.render", "params": [:]], now: monAfternoon)
        let popClosed = try XCTUnwrap(collector.response(id: 12)?["result"] as? [String: Any])
        let popClosedIndices = try XCTUnwrap((popClosed["blocks"] as? [[String: Any]])?[2]["items"] as? [[String: Any]])
        XCTAssertEqual(popClosedIndices[2]["detail"] as? String, "Closed 12-07 15:00")
        XCTAssertEqual(popClosedIndices[3]["detail"] as? String, "Closed 12-07 14:50")

        // 8. Verify persisted state reloads cleanly in a new MarketStore instance
        let reloaded = MarketStore()
        XCTAssertNil(reloaded.configure(dataDirectory: tmpDir.path))
        XCTAssertEqual(reloaded.state.goldMode, .xau)
        XCTAssertEqual(reloaded.state.watchlist.count, 1)
        XCTAssertEqual(reloaded.state.watchlist.first?.symbol, "AAPL")
        XCTAssertEqual(reloaded.state.pinnedSymbolOverride, "us_aapl")
    }

    func testQuoteTimestampFormatting() {
        XCTAssertEqual(MarketPresenter.formatQuoteMonthDayTime("20261207150500"), "12-07 15:05")
        XCTAssertEqual(MarketPresenter.formatQuoteMonthDayTime("20261207161411", clampedCloseFor: .cnIndex), "12-07 15:00")
        XCTAssertEqual(MarketPresenter.formatQuoteMonthDayTime("2026/12/07 16:08:27", clampedCloseFor: .hkIndex), "12-07 16:08")
        XCTAssertEqual(MarketPresenter.formatQuoteMonthDayTime("2026-12-04 17:15:59", clampedCloseFor: .usIndex), "12-04 16:00")
        XCTAssertEqual(MarketPresenter.formatQuoteMonthDayTime("15:29:56"), "15:29")
        XCTAssertNil(MarketPresenter.formatQuoteMonthDayTime(""))
    }

    func testScheduleAdaptiveIntervals() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        // Saturday afternoon CST -> all markets closed -> 300s backoff
        let sat = cal.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 15, minute: 0))!
        XCTAssertEqual(MarketSchedule.recommendedSnapshotInterval(for: CoreInstruments.all, at: sat), 300)
        // Monday 10:00 CST -> CN/HK/Gold open -> 5s active UI cadence, 15s idle cadence
        let mon = cal.date(from: DateComponents(year: 2026, month: 12, day: 7, hour: 10, minute: 0))!
        XCTAssertEqual(MarketSchedule.recommendedSnapshotInterval(for: CoreInstruments.all, isUIActive: true, at: mon), 5)
        XCTAssertEqual(MarketSchedule.recommendedSnapshotInterval(for: CoreInstruments.all, isUIActive: false, at: mon), 15)
    }
    func testCandidateClickRemovalAndUndoUseCurrentSelectionAndSingleUseReceipt() throws {
        let collector = OutputCollector()
        let store = MarketStore()
        let transport = MockHTTPTransport { _ in HTTPResponseData(statusCode:503,data:Data()) }
        let server = MarketTrendsServer(store:store,fetcher:MarketDataFetcher(transport:transport),
                                       writer:{ collector.append($0) },enableTimers:false)
        server.handleMessageSync(["jsonrpc":"2.0","id":1,"method":"plugin.handshake",
            "params":["protocolVersion":1,"locale":"zh-Hans","hostCapabilities":["ui.instrument","ui.form.inlineFeedback"]]])
        func invoke(_ id:Int, _ action:String, _ payload:[String:Any]) throws -> [[String:Any]] {
            server.handleMessageSync(["jsonrpc":"2.0","id":id,"method":"page.action",
                                     "params":["actionId":action,"payload":payload]])
            let page = try XCTUnwrap(collector.response(id:id)?["result"] as? [String:Any])
            return try XCTUnwrap(page["blocks"] as? [[String:Any]])
        }
        let added = try invoke(2, "chart-add", ["values":["symbol":"us_msft"]])
        let panel = try XCTUnwrap(added.last?["panel"] as? [String:Any])
        let rows = try XCTUnwrap(panel["items"] as? [[String:Any]])
        XCTAssertEqual(rows.last?["selected"] as? Bool,true)
        let before = store.state.visibleCharts.map(\.id)
        _ = try invoke(3,"chart-remove",["instrumentId":"spx"])
        XCTAssertEqual(store.state.visibleCharts.map(\.id),before)
        let removed = try invoke(4,"chart-remove",["instrumentId":"us_msft"])
        XCTAssertEqual(store.state.visibleCharts.map(\.id),Array(before.dropLast()))
        let note = try XCTUnwrap(removed.first?["panel"] as? [String:Any])
        let undo = try XCTUnwrap((note["actions"] as? [[String:Any]])?.first?["payload"] as? [String:Any])
        _ = try invoke(5,"chart-undo",undo)
        XCTAssertEqual(store.state.visibleCharts.map(\.id),before)
        _ = try invoke(6,"chart-remove",["instrumentId":"us_msft"])
        _ = try invoke(7,"chart-undo",undo)
        XCTAssertEqual(store.state.visibleCharts.map(\.id),Array(before.dropLast()))
    }
}

private final class MockHTTPTransport: MarketHTTPTransport, @unchecked Sendable {
    private let handler: @Sendable (URL) throws -> HTTPResponseData
    init(_ handler: @escaping @Sendable (URL) throws -> HTTPResponseData) {
        self.handler = handler
    }
    func get(url: URL, headers: [String: String], timeout: TimeInterval) throws -> HTTPResponseData {
        try handler(url)
    }
}

private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var messages: [[String: Any]] = []

    func append(_ msg: [String: Any]) {
        lock.withLock { messages.append(msg) }
    }

    func response(id: Int) -> [String: Any]? {
        lock.withLock {
            messages.last { ($0["id"] as? Int) == id }
        }
    }
}
