import AttendanceCore
import Darwin

setbuf(stdout, nil)
let server = AttendanceServer()
server.run()
