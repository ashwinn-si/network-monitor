import Core
import Foundation
import NIOCore
import NIOPosix

/// Owns the listening socket and the client connections.
final class Listener: Sendable {
    private struct State {
        var server: (any Channel)?
        var clients: [ObjectIdentifier: any Channel] = [:]
    }

    private let shared: ProxyContext
    private let group = MultiThreadedEventLoopGroup.singleton
    private let state = Locked(State())
    private let gate = Gate()

    init(shared: ProxyContext) { self.shared = shared }

    var isListening: Bool { state.with { $0.server?.isActive ?? false } }

    func start() async throws {
        try await gate.run { [self] in
            guard !isListening else { return }
            Self.raiseFileLimit()
            let settings = shared.settings
            try await adopt(bind(port: settings.port, lan: settings.allowLAN, ownPort: nil))
        }
    }

    func stop() async {
        try? await gate.run { [self] in
            let server = state.with { state in
                defer { state.server = nil }
                return state.server
            }
            try? await server?.close()
            shared.listeningPort = nil
            await closeClients { _ in true }
        }
    }

    /// Only stores the settings while not listening; `start()` then uses them.
    /// Moves to the new address before leaving the old one, so a failure changes nothing.
    func apply(_ settings: Settings) async throws {
        try await gate.run { [self] in
            let old = shared.settings
            if isListening, old.port != settings.port || old.allowLAN != settings.allowLAN {
                let port = old.port == settings.port ? shared.listeningPort ?? settings.port : settings.port
                try await adopt(bind(port: port, lan: settings.allowLAN, ownPort: shared.listeningPort))
                if !settings.allowLAN {
                    await closeClients { !HostName.isLoopback($0.remoteAddress?.ipAddress ?? "") }
                }
            }
            shared.settings = settings
            shared.store.setMaxExchanges(settings.maxExchanges)
        }
    }

    private func adopt(_ server: any Channel) async {
        let old = state.with { state in
            defer { state.server = server }
            return state.server
        }
        shared.listeningPort = server.localAddress?.port
        try? await old?.close()
    }

    private func bind(port: Int, lan: Bool, ownPort: Int?) async throws -> any Channel {
        guard (0...65535).contains(port) else { throw UserFacingError("\(port) is not a valid port. Use a number from 1024 to 65535.") }
        // With SO_REUSEADDR macOS lets two programs share a port when one listens on all
        // addresses. That would quietly take traffic from the other one, so look first.
        if port != 0, port != ownPort, await isInUse(port) { throw Self.inUse(port) }
        do {
            return try await ServerBootstrap(group: group)
                .serverChannelOption(.backlog, value: 512)
                .serverChannelOption(.socketOption(.so_reuseaddr), value: 1)
                .childChannelOption(.allowRemoteHalfClosure, value: true)
                .childChannelOption(.socketOption(.so_keepalive), value: 1)
                // Notice phones that left the network after about a minute, not two hours.
                .childChannelOption(.tcpOption(.init(rawValue: TCP_KEEPALIVE)), value: 60)
                .childChannelOption(.tcpOption(.tcp_nodelay), value: 1)
                .childChannelInitializer { [self] channel in
                    channel.eventLoop.makeCompletedFuture { try accept(channel) }
                }
                .bind(host: lan ? "0.0.0.0" : "127.0.0.1", port: port).get()
        } catch let error as IOError where error.errnoCode == EADDRINUSE {
            throw Self.inUse(port)
        } catch let error as IOError where error.errnoCode == EACCES {
            throw UserFacingError("macOS does not allow this app to use port \(port). Choose one from 1024 to 65535.")
        } catch {
            throw UserFacingError("The proxy could not start on port \(port): \(error.localizedDescription)")
        }
    }

    private static func inUse(_ port: Int) -> UserFacingError {
        UserFacingError("Port \(port) is already used by another app. Quit that app or choose another port in Settings.")
    }

    private func isInUse(_ port: Int) async -> Bool {
        guard let probe = try? await ClientBootstrap(group: group).connectTimeout(.seconds(1)).connect(host: "127.0.0.1", port: port).get()
        else { return false }
        try? await probe.close()
        return true
    }

    private func accept(_ channel: any Channel) throws {
        guard let remote = channel.remoteAddress, let ip = remote.ipAddress, let port = remote.port else { throw ChannelError.ioOnClosedChannel }
        let key = ObjectIdentifier(channel)
        state.with { $0.clients[key] = channel }
        channel.closeFuture.whenComplete { [state] _ in state.with { $0.clients[key] = nil } }
        let connection = ClientConnection(remoteIP: ip, remotePort: port, localPort: channel.localAddress?.port ?? 0)
        try channel.pipeline.syncOperations.addHandler(ClientHandler(connection: connection, shared: shared, eventLoop: channel.eventLoop))
    }

    private func closeClients(where matches: @Sendable (any Channel) -> Bool) async {
        for channel in state.with({ Array($0.clients.values) }) where matches(channel) { try? await channel.close() }
    }

    /// Apps start with 256 file descriptors; a busy browser needs more through a proxy.
    private static func raiseFileLimit() {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0, limit.rlim_cur < 10_240 else { return }
        limit.rlim_cur = min(10_240, limit.rlim_max)
        setrlimit(RLIMIT_NOFILE, &limit)
    }
}

/// Runs asynchronous operations one after another, in call order.
private actor Gate {
    private var tail: Task<Void, Never>?

    func run<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) async throws -> T {
        let previous = tail
        let task = Task {
            await previous?.value
            return try await operation()
        }
        tail = Task { _ = try? await task.value }
        return try await task.value
    }
}
