import CustomTriggersCore
import Darwin
import Foundation

signal(SIGPIPE, SIG_IGN)
setbuf(stdout, nil)

TriggerServer().run()
