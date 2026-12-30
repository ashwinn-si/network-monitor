// CrashHelper <fake networksetup> <state file> <port>: enables the proxy, prints "ready", then waits to be killed.
import Foundation
@testable import MacSystem

let arguments = CommandLine.arguments
guard arguments.count == 4, let port = Int(arguments[3]), arguments[1] != "/usr/sbin/networksetup" else { exit(64) }
var environment = SystemProxy.Environment()
environment.network.tool = arguments[1]
environment.effective = { [:] }
environment.isOnline = { false }
environment.effectiveTimeout = 0
let proxy = SystemProxy(stateFile: URL(fileURLWithPath: arguments[2]), environment: environment)
try await proxy.enable(port: port)
try? Data().write(to: URL(fileURLWithPath: arguments[2] + ".ready"))
while true { sleep(60) }
