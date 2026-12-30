import Core
import Darwin
@testable import Engine
import Foundation
@testable import MacSystem

// Proves that the engine, app identification, capture browser and extension work together.

setvbuf(stdout, nil, _IONBF, 0)
signal(SIGPIPE, SIG_IGN)
let signals = [SIGINT, SIGTERM].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
    source.setEventHandler { Cleanup.run(); exit(130) }
    source.resume()
    return source
}
DispatchQueue.global().asyncAfter(deadline: .now() + 180) {
    Report.check("finished within 3 minutes", false)
    Cleanup.run()
    exit(1)
}

let base = CommandLine.arguments.dropFirst().first ?? NSTemporaryDirectory() + "network-monitor-e2e"
let folder = URL(fileURLWithPath: base).appendingPathComponent("run-\(getpid())")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
Cleanup.folder.with { $0 = folder }

do { try await Suite(folder).run() } catch { Report.check("set-up", false, "\(error)") }
Cleanup.run()
let leftovers = try await run("/bin/ps", ["-axww", "-o", "pid=,command="]).text.split(separator: "\n").filter { $0.contains(folder.path) }
Report.check("0.4 no process of this test is left", leftovers.isEmpty, leftovers.joined(separator: " | ").prefix(300).description)
exit(Report.finish())
