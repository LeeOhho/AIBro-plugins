import Darwin
import WifiScheduleCore

setbuf(stdout, nil)
let server = WifiScheduleServer()
server.run()
