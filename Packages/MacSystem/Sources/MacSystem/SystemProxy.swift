import Core
import Foundation
import os
import SystemConfiguration

/// Points macOS at the local proxy and puts the user's own settings back afterwards.
///
/// The previous settings are written to `stateFile` before anything changes, and a small
/// detached process restores them if this app disappears without calling `disable()`.
public final class SystemProxy: Sendable {
    /// Everything that touches the system, replaceable in tests.
    struct Environment: Sendable {
        var network = NetworkSetup()
        var effective: @Sendable () -> [String: Any] = { SCDynamicStoreCopyProxies(nil) as? [String: Any] ?? [:] }
        var isOnline: @Sendable () -> Bool = { LocalNetwork.isOnline() }
        var effectiveTimeout: TimeInterval = 5
    }
    private struct State {
        /// In memory too, in case the file is deleted while we are active.
        var snapshot: ProxySnapshot?
        var watchdog: Watchdog?
        /// The last port asked about, used to clean up if there is no snapshot at all.
        var port: Int?
    }

    private let stateFile: URL
    private let environment: Environment
    private let state = Locked(State())
    private let terminating = Locked(false)
    /// All changes happen here, one at a time.
    private let queue = DispatchQueue(label: "MacSystem.proxy", qos: .userInitiated)
    private static let log = Logger(subsystem: "NetworkMonitor", category: "SystemProxy")

    public convenience init(stateFile: URL) { self.init(stateFile: stateFile, environment: Environment()) }

    init(stateFile: URL, environment: Environment) {
        self.stateFile = stateFile
        self.environment = environment
    }

    /// Call only once the proxy is listening on `port`. Calling it again with another port moves
    /// the settings and keeps the original snapshot.
    public func enable(port: Int) async throws { try await onQueue { try self.turnOn(port) } }

    public func disable() async throws { try await onQueue { try self.turnOff() } }

    /// Blocks until the previous settings are back. For applicationWillTerminate.
    /// If it fails, the watchdog tries again as soon as the app has exited.
    public func disableSync() {
        terminating.withLock { $0 = true }
        queue.sync {
            do { try turnOff() } catch { Self.log.error("Restoring the proxy failed: \(error.localizedDescription, privacy: .public)") }
        }
        terminating.withLock { $0 = false }
    }

    /// Have we changed the proxy settings and not yet put them back? Unlike `isEnabled`,
    /// this stays true while the Mac is offline.
    public var isActive: Bool { state.withLock { $0.snapshot != nil } }

    /// Is macOS sending both HTTP and HTTPS to 127.0.0.1:port right now?
    public func isEnabled(port: Int) -> Bool {
        let now = environment.effective()
        func flag(_ key: CFString) -> Bool { now[key as String] as? Int == 1 }
        func ours(_ enabled: CFString, _ host: CFString, _ proxyPort: CFString) -> Bool {
            flag(enabled) && now[host as String] as? String == ProxySetting.ourHost && now[proxyPort as String] as? Int == port
        }
        let enabled = ours(kSCPropNetProxiesHTTPEnable, kSCPropNetProxiesHTTPProxy, kSCPropNetProxiesHTTPPort)
            && ours(kSCPropNetProxiesHTTPSEnable, kSCPropNetProxiesHTTPSProxy, kSCPropNetProxiesHTTPSPort)
            && !flag(kSCPropNetProxiesProxyAutoConfigEnable) && !flag(kSCPropNetProxiesSOCKSEnable)
        if enabled { state.withLock { $0.port = port } }
        return enabled
    }

    /// Restores what an earlier run left behind. Does nothing if there is nothing to restore, or if
    /// another running copy of the app is using the proxy.
    public func recover() async {
        try? await onQueue {
            guard self.state.withLock({ $0.snapshot }) == nil, let snapshot = self.loadSnapshot() else { return }
            let isSelf = snapshot.ownerPID == getpid()
            guard isSelf || !Processes.isRunning(snapshot.ownerPID, startedAt: snapshot.ownerStart) else { return }
            Watchdog.stopLeftover(self.stateFile)
            do { try self.restore(snapshot) } catch {
                Self.log.error("Recovering the proxy failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: On the queue

    private func turnOn(_ port: Int) throws {
        guard (1...65535).contains(port) else { throw UserFacingError("The proxy port \(port) is not valid.") }
        let network = environment.network
        let services = try network.services().filter(\.enabled)
        let current = readStates(services)
        guard !current.isEmpty else { throw UserFacingError("macOS reports no network services that can use a proxy.") }

        // Another copy of the app may be active: its snapshot holds the user's real settings.
        let previous = state.withLock { $0.snapshot } ?? loadSnapshot()
        if let previous, previous.ownerPID != getpid(), Processes.isRunning(previous.ownerPID, startedAt: previous.ownerStart) {
            throw UserFacingError("Another copy of Network Monitor is already using the system proxy. Turn it off there first.")
        }
        let ports = (previous?.ports ?? []).filter { $0 != port } + [port]
        let old = Dictionary((previous?.services ?? []).map { ($0.name, $0) }) { first, _ in first }
        var saved = current.map { Self.original($0, old: old[$0.name], ports: ports) }
        // Keep services that are switched off or unplugged for now.
        saved += (previous?.services ?? []).filter { service in !current.contains { $0.name == service.name } }
        let snapshot = ProxySnapshot(ports: ports, services: saved, ownerPID: getpid(), ownerStart: Processes.startTime(getpid()) ?? 0)

        // macOS never reveals a proxy password, so such a proxy could not be put back.
        let locked = current.filter { ($0.web.enabled && $0.web.authenticated) || ($0.secureWeb.enabled && $0.secureWeb.authenticated) }
        let targets = current.filter { service in !locked.contains { $0.name == service.name } }
        let lockedError = UserFacingError("“\(locked.first?.name ?? "")” uses a proxy that needs a password. macOS does not let apps read that password, so the proxy could not be restored later. Turn it off in System Settings > Network first.")
        guard !targets.isEmpty else { throw lockedError }

        Watchdog.stopLeftover(stateFile)
        do {
            try save(snapshot)
            let watchdog = try Watchdog.start(snapshot, tool: network.tool, stateFile: stateFile)
            state.withLock { $0.snapshot = snapshot; $0.watchdog = watchdog; $0.port = port }
        } catch {
            let message = "The current proxy settings could not be saved, so nothing was changed. \(error.localizedDescription)"
            if previous == nil { try? FileManager.default.removeItem(at: stateFile) } else { try? restore(snapshot) }
            throw UserFacingError(message)
        }

        do {
            for service in targets {
                do { try network.point(service, at: port) } catch {
                    // Some VPNs manage their own settings; only a real interface is essential.
                    if services.first(where: { $0.name == service.name })?.hasDevice == true { throw error }
                    Self.log.info("Skipped a VPN service that does not accept proxy settings")
                }
            }
            try waitUntilEffective(port, otherwise: locked.isEmpty
                ? UserFacingError("macOS is still using other proxy settings. A VPN or a management profile probably controls them.") : lockedError)
        } catch {
            do { try restore(snapshot) } catch let second {
                throw UserFacingError("\(error.localizedDescription) \(second.localizedDescription)")
            }
            throw error
        }
    }

    private func turnOff() throws {
        let (known, port) = state.withLock { ($0.snapshot, $0.port) }
        if let snapshot = known ?? loadSnapshot() {
            // Never undo what another running copy of the app is doing.
            guard snapshot.ownerPID == getpid() || !Processes.isRunning(snapshot.ownerPID, startedAt: snapshot.ownerStart) else { return }
            Watchdog.stopLeftover(stateFile, unless: state.withLock { $0.watchdog })
            try restore(snapshot)
        } else if let port, isEnabled(port: port) {
            try restore(ProxySnapshot(ports: [port], services: [], ownerPID: getpid(), ownerStart: 0))
        } else { return }
        // macOS applies the change a moment later; wait so isEnabled is right straight away.
        guard let port else { return }
        for _ in 0..<40 where isEnabled(port: port) && !terminating.withLock({ $0 }) { usleep(50_000) }
        state.withLock { $0.port = nil }
    }

    private func restore(_ snapshot: ProxySnapshot) throws {
        let script = RestoreScript.text(snapshot, tool: environment.network.tool, stateFile: stateFile)
        let file = stateFile.appendingPathExtension("restore.sh")
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            try FileManager.default.createDirectory(at: stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.write(Data(script.utf8), to: file)
        } catch {
            throw UserFacingError("The previous proxy settings could not be restored. \(error.localizedDescription)")
        }
        let result = Spawn.run("/bin/sh", [file.path], timeout: 30)
        guard result.status == 0 else {
            let reason = result.timedOut ? "macOS did not respond." : result.output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw UserFacingError("The previous proxy settings could not be restored completely. Check System Settings > Network > Proxies. \(reason)")
        }
        // The snapshot file is gone, so the watchdog would leave by itself; this is just quicker.
        let watchdog = state.withLock { state in
            defer { state.snapshot = nil; state.watchdog = nil; state.port = nil }
            return state.watchdog
        }
        watchdog?.stop()
        Watchdog.removeFiles(stateFile)
    }

    /// The user's setting behind `now`: the saved one where we are active, otherwise what is there.
    static func original(_ now: ServiceState, old: ServiceState?, ports: [Int]) -> ServiceState {
        var result = now
        let web = now.web.isOurs(ports), secure = now.secureWeb.isOurs(ports)
        if web { result.web = old?.web ?? ProxySetting() }
        if secure { result.secureWeb = old?.secureWeb ?? ProxySetting() }
        // We turned these off; if they are on now, the user did that.
        if web || secure, let old {
            if !now.socks.enabled { result.socks = old.socks }
            if !now.autoProxyEnabled { result.autoProxyURL = old.autoProxyURL; result.autoProxyEnabled = old.autoProxyEnabled }
            if !now.autoDiscovery { result.autoDiscovery = old.autoDiscovery }
        }
        return result
    }

    private func readStates(_ services: [NetworkSetup.Service]) -> [ServiceState] {
        let results = Locked([Int: ServiceState]())
        DispatchQueue.concurrentPerform(iterations: services.count) { index in
            // A service that cannot be read (removed meanwhile, or an unusual VPN) is left alone.
            if let state = try? environment.network.state(of: services[index].name) { results.withLock { $0[index] = state } }
        }
        return results.withLock { found in services.indices.compactMap { found[$0] } }
    }

    private func waitUntilEffective(_ port: Int, otherwise error: UserFacingError) throws {
        let deadline = Date().addingTimeInterval(environment.effectiveTimeout)
        while !isEnabled(port: port) {
            if terminating.withLock({ $0 }) { return }   // about to be undone anyway
            // Offline there is no active service to check; the settings apply on reconnecting.
            if Date() > deadline {
                if environment.isOnline() { throw error } else { return }
            }
            usleep(50_000)
        }
    }

    private func loadSnapshot() -> ProxySnapshot? {
        (try? Data(contentsOf: stateFile)).flatMap { try? JSONDecoder().decode(ProxySnapshot.self, from: $0) }
    }

    private func save(_ snapshot: ProxySnapshot) throws {
        try FileManager.default.createDirectory(at: stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(atPath: RestoreScript.markerPath(stateFile))
        try Self.write(JSONEncoder().encode(snapshot), to: stateFile)
    }

    /// Atomic, flushed to disk, and readable only by the user.
    static func write(_ data: Data, to url: URL) throws {
        let temporary = url.path + ".tmp"
        try? FileManager.default.removeItem(atPath: temporary)
        let fd = open(temporary, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let written = data.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
        let ok = written == data.count && fsync(fd) == 0
        close(fd)
        guard ok, rename(temporary, url.path) == 0 else {
            let code = errno
            unlink(temporary)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
    }

    private func onQueue(_ work: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async { continuation.resume(with: Result(catching: work)) }
        }
    }
}
