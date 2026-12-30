import Core
import Foundation

/// A detached /bin/sh that restores the proxy settings if this app dies. It is not a copy of
/// the app, so "killall" or an update of the app does not take it down too.
struct Watchdog: Codable, Equatable, Sendable {
    var pid: pid_t
    var started: Double

    static func start(_ snapshot: ProxySnapshot, tool: String, stateFile: URL) throws -> Watchdog {
        let ps = Spawn.run("/bin/ps", ["-o", "lstart=", "-p", String(getpid())], timeout: 5)
        let started = ps.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard ps.status == 0, !started.isEmpty else { throw UserFacingError("The safety process could not be started.") }

        let script = scriptFile(stateFile)
        try SystemProxy.write(Data(RestoreScript.text(snapshot, tool: tool, stateFile: stateFile, watching: (getpid(), started)).utf8), to: script)
        // A new session keeps it alive when macOS cleans up after the app.
        let pid = try Spawn.start("/bin/sh", [script.path], environment: ["HOME": NSHomeDirectory()], newSession: true)
        guard let start = Processes.startTime(pid) else {
            Spawn.reap(pid)
            throw UserFacingError("The safety process could not be started.")
        }
        Spawn.reap(pid)
        let watchdog = Watchdog(pid: pid, started: start)
        do { try SystemProxy.write(JSONEncoder().encode(watchdog), to: infoFile(stateFile)) } catch {
            watchdog.stop()
            throw error
        }
        return watchdog
    }

    /// Stops the watchdog of an earlier run (or an earlier `enable`), even in the middle of a restore.
    static func stopLeftover(_ stateFile: URL, unless current: Watchdog? = nil) {
        guard let data = try? Data(contentsOf: infoFile(stateFile)),
              let watchdog = try? JSONDecoder().decode(Watchdog.self, from: data), watchdog != current else { return }
        watchdog.stop()
    }

    static func removeFiles(_ stateFile: URL) {
        for file in [scriptFile(stateFile), infoFile(stateFile)] { try? FileManager.default.removeItem(at: file) }
    }

    /// Kills its whole session, so no command of its own is left running, and waits for that.
    func stop() {
        guard isRunning else { return }
        kill(-pid, SIGKILL)
        for _ in 0..<200 where isRunning { usleep(5000) }
    }

    var isRunning: Bool { Processes.isRunning(pid, startedAt: started) }

    private static func scriptFile(_ stateFile: URL) -> URL { stateFile.appendingPathExtension("watchdog.sh") }
    static func infoFile(_ stateFile: URL) -> URL { stateFile.appendingPathExtension("watchdog.json") }
}
