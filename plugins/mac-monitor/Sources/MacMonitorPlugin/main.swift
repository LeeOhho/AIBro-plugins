import Darwin
import MacMonitorCore

setbuf(stdout, nil)
let server = MacMonitorServer()
server.run()
