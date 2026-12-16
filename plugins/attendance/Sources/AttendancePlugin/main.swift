import AttendanceCore
import Darwin
import Foundation

setbuf(stdout, nil)
if CommandLine.arguments.dropFirst().first == ShortArchiveWorker.argument {
    exit(ShortArchiveWorker.run(arguments: Array(CommandLine.arguments.dropFirst(2))))
}
let server = AttendanceServer(
    logBackfiller: MacOSScreenLogBackfiller(workerExecutable: Bundle.main.executableURL),
    sqlReader: PanlongSQLReader()
)
server.run()
