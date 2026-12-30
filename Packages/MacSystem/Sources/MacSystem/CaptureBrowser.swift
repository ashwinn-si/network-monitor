import AppKit
import Core
import Foundation
import os

/// Opens a separate browser window that uses the proxy, without any system changes.
/// It has its own profile, so the user's normal browser is never touched.
public enum CaptureBrowser {
    private static let log = Logger(subsystem: "NetworkMonitor", category: "CaptureBrowser")

    /// The browser keeps running if this app quits. If the capture window is already open, opens another
    /// window in it. If the extension cannot be loaded, the browser still opens, without tab names.
    public static func launch(port: Int, spkiSHA256Base64: String, profile: URL, extensionFolder: URL?) async throws {
        guard let browser = installedBrowser() else {
            throw UserFacingError("No supported browser was found. Install Google Chrome, Chromium, Brave, Microsoft Edge or Vivaldi and try again.")
        }
        try await launch(browser: browser, port: port, spkiSHA256Base64: spkiSHA256Base64, profile: profile, extensionFolder: extensionFolder, extra: [])
    }

    struct Launched: Sendable {
        var pid: pid_t
        /// Nil when the extension was not loaded.
        var extensionID: String?
    }

    @discardableResult
    static func launch(browser: URL, port: Int, spkiSHA256Base64: String, profile: URL, extensionFolder: URL?, extra: [String]) async throws -> Launched {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result {
                    try start(browser, port, spkiSHA256Base64, profile, extensionFolder, extra)
                })
            }
        }
    }

    static func arguments(port: Int, spki: String, profile: URL) -> [String] {
        ["--user-data-dir=\(profile.path)", "--proxy-server=http://127.0.0.1:\(port)", "--proxy-bypass-list=<-loopback>",
         "--ignore-certificate-errors-spki-list=\(spki)", "--no-first-run", "--no-default-browser-check"]
    }

    private static func start(_ browser: URL, _ port: Int, _ spki: String, _ profile: URL, _ folder: URL?, _ extra: [String]) throws -> Launched {
        guard let executable = Bundle(url: browser)?.executableURL else { throw UserFacingError("\(name(browser)) could not be opened.") }
        do {
            try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        } catch { throw UserFacingError("The capture browser profile could not be created. \(error.localizedDescription)") }
        let arguments = arguments(port: port, spki: spki, profile: profile)

        if let running = runningInstance(profile) {
            // Proxy settings are fixed when a browser starts, so they must match.
            let current = Processes.arguments(running) ?? []
            guard arguments.filter({ $0.hasPrefix("--proxy-server") || $0.hasPrefix("--ignore-cert") }).allSatisfy(current.contains) else {
                throw UserFacingError("The capture browser is already open with older proxy settings. Quit it, then open it again.")
            }
            // Hands over to the running browser and exits.
            guard let path = Processes.path(running) else { throw UserFacingError("The capture browser is closing. Try again in a moment.") }
            try Spawn.reap(spawn(path, arguments + extra + ["--new-window"], fds: []))
            return Launched(pid: running, extensionID: nil)
        }

        let folder = folder.flatMap { FileManager.default.fileExists(atPath: $0.appendingPathComponent("manifest.json").path) ? $0 : nil }
        guard let folder, let toBrowser = Spawn.makePipe() else {
            return try launched(browser, spawn(executable.path, arguments + extra, fds: []), extensionID: nil)
        }
        guard let fromBrowser = Spawn.makePipe() else {
            close(toBrowser.read); close(toBrowser.write)
            return try launched(browser, spawn(executable.path, arguments + extra, fds: []), extensionID: nil)
        }
        defer { [toBrowser.read, toBrowser.write, fromBrowser.read, fromBrowser.write].forEach { close($0) } }

        // Branded Chrome no longer accepts --load-extension. Its replacement is a DevTools command over a
        // private pipe (descriptors 3 and 4), which unlike a debugging port no other program can reach.
        // Chrome quits when the pipe closes, so it also gets the far ends (5 and 6): that way the pipe
        // stays open for as long as Chrome runs, whether or not this app does.
        let fds = [(toBrowser.read, Int32(3)), (fromBrowser.write, 4), (toBrowser.write, 5), (fromBrowser.read, 6)]
        let pid = try spawn(executable.path, arguments + ["--remote-debugging-pipe", "--enable-unsafe-extension-debugging"] + extra,
                            fds: fds.map { (from: $0.0, to: $0.1) })
        let id = loadExtension(folder, write: toBrowser.write, read: fromBrowser.read, pid: pid)
        if id == nil { log.error("The browser did not load the companion extension") }
        return try launched(browser, pid, extensionID: id)
    }

    private static func spawn(_ path: String, _ arguments: [String], fds: [(from: Int32, to: Int32)]) throws -> pid_t {
        do { return try Spawn.start(path, arguments, fds: fds, newSession: true, disclaim: true) } catch {
            throw UserFacingError("The capture browser could not be opened. \(error.localizedDescription)")
        }
    }

    /// Fails if the browser stops right after starting.
    private static func launched(_ browser: URL, _ pid: pid_t, extensionID: String?) throws -> Launched {
        let exit = Locked<Int32?>(nil)
        Spawn.reap(pid) { status in exit.withLock { $0 = status } }
        for _ in 0..<(extensionID == nil ? 20 : 1) {
            if let status = exit.withLock({ $0 }), status != 0 { throw UserFacingError("\(name(browser)) stopped right after opening (code \(status)).") }
            usleep(50_000)
        }
        return Launched(pid: pid, extensionID: extensionID)
    }

    private static func loadExtension(_ folder: URL, write: Int32, read: Int32, pid: pid_t) -> String? {
        struct Reply: Decodable { struct Result: Decodable { var id: String }; var id: Int?; var result: Result? }
        guard var message = try? JSONSerialization.data(withJSONObject: ["id": 1, "method": "Extensions.loadUnpacked", "params": ["path": folder.path]]) else { return nil }
        message.append(0)
        // Smaller than the pipe's buffer, and we hold a read end, so this neither blocks nor raises SIGPIPE.
        guard message.withUnsafeBytes({ Darwin.write(write, $0.baseAddress, $0.count) }) == message.count else { return nil }
        let deadline = DispatchTime.now().uptimeNanoseconds + 15_000_000_000
        var data = Data()
        // Short reads, because our own copy of the pipe hides the end of file if the browser dies.
        while DispatchTime.now().uptimeNanoseconds < deadline, Processes.startTime(pid) != nil {
            data += Spawn.read(read, until: DispatchTime.now().uptimeNanoseconds + 100_000_000) { $0.contains(0) }
            for part in data.split(separator: 0) {
                if let reply = try? JSONDecoder().decode(Reply.self, from: Data(part)), reply.id == 1 { return reply.result?.id }
            }
        }
        return nil
    }

    /// Chrome marks an open profile with a link named SingletonLock that points to "<host>-<pid>".
    static func runningInstance(_ profile: URL) -> pid_t? {
        guard let lock = try? FileManager.default.destinationOfSymbolicLink(atPath: profile.appendingPathComponent("SingletonLock").path),
              let pid = lock.split(separator: "-").last.flatMap({ pid_t($0) }),
              // The lock can be stale and its pid reused, so check the process really has this profile.
              Processes.startTime(pid) != nil, Processes.arguments(pid)?.contains("--user-data-dir=\(profile.path)") == true else { return nil }
        return pid
    }

    private static func name(_ browser: URL) -> String { browser.deletingPathExtension().lastPathComponent }

    private static let candidates = [
        ("com.google.Chrome", "Google Chrome"), ("org.chromium.Chromium", "Chromium"), ("com.brave.Browser", "Brave Browser"),
        ("com.microsoft.edgemac", "Microsoft Edge"), ("com.vivaldi.Vivaldi", "Vivaldi"), ("com.google.Chrome.beta", "Google Chrome Beta"),
        ("com.google.Chrome.dev", "Google Chrome Dev"), ("com.google.Chrome.canary", "Google Chrome Canary"),
    ]

    static func installedBrowser() -> URL? {
        for (id, name) in candidates {
            // The usual places first: macOS may also know about copies in the Trash or on disk images.
            for folder in ["/Applications", NSHomeDirectory() + "/Applications"] {
                let url = URL(fileURLWithPath: "\(folder)/\(name).app")
                if Bundle(url: url)?.bundleIdentifier == id { return url }
            }
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id), !url.path.contains("/.Trash/") { return url }
        }
        return nil
    }
}
