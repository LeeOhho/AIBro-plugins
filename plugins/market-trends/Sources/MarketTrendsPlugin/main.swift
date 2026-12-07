import Darwin
import MarketTrendsCore

setbuf(stdout, nil)
let server = MarketTrendsServer()
server.run()
