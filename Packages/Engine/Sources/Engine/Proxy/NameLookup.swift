import Foundation
import NIOCore
import NIOPosix

/// Host name lookups on their own threads. `getaddrinfo` blocks, for half a minute when a name
/// server is dead, and NIO's own resolver would make unrelated names wait behind it.
final class NameLookup: Sendable {
    typealias Function = @Sendable (String) throws -> [SocketAddress]
    struct TimedOut: Error {}

    /// One caller; whichever of answer and timeout comes first wins.
    private final class Waiter: Sendable {
        private let promise: Locked<EventLoopPromise<[SocketAddress]>?>
        private let eventLoop: any EventLoop
        init(_ promise: EventLoopPromise<[SocketAddress]>) {
            self.promise = Locked(promise)
            eventLoop = promise.futureResult.eventLoop
        }
        func finish(_ result: Result<[SocketAddress], any Error>) {
            promise.with { promise in
                defer { promise = nil }
                return promise
            }?.completeWith(result)
        }
        func startClock(_ limit: TimeAmount) {
            eventLoop.scheduleTask(in: limit) { self.finish(.failure(TimedOut())) }
        }
    }

    private struct Job { var started = false; var waiters: [Waiter] = [] }
    private struct State {
        var jobs: [String: Job] = [:]
        var queue = CircularBuffer<String>()
        var running = 0
        var cache: [String: (addresses: [SocketAddress], until: NIODeadline)] = [:]
    }

    private let state = Locked(State())
    private let function: Function
    private let threads: Int
    /// For one lookup, not counting time spent waiting for a free thread.
    private let limit: TimeAmount
    private let cacheTime: TimeAmount

    init(_ function: @escaping Function = NameLookup.system, threads: Int = 64, limit: TimeAmount, cacheTime: TimeAmount = .seconds(10)) {
        self.function = function
        self.threads = threads
        self.limit = limit
        self.cacheTime = cacheTime
    }

    func addresses(of host: String, on eventLoop: any EventLoop) -> EventLoopFuture<[SocketAddress]> {
        let promise = eventLoop.makePromise(of: [SocketAddress].self)
        let waiter = Waiter(promise)
        let (cached, started, next) = state.with { state -> ([SocketAddress]?, Bool, String?) in
            if let hit = state.cache[host], hit.until > .now() { return (hit.addresses, false, nil) }
            if state.jobs[host] == nil {
                state.jobs[host] = Job()
                state.queue.append(host)
            }
            let next = takeNext(&state)
            state.jobs[host]!.waiters.append(waiter)
            return (nil, state.jobs[host]!.started, next)
        }
        if let cached { waiter.finish(.success(cached)) }
        if started { waiter.startClock(limit) }
        if let next { run(next) }
        return promise.futureResult
    }

    /// The addresses did not work; ask again next time.
    func forget(_ host: String) { state.with { $0.cache[host] = nil } }

    private func takeNext(_ state: inout State) -> String? {
        guard state.running < threads, let host = state.queue.popFirst() else { return nil }
        state.running += 1
        state.jobs[host]?.started = true
        return host
    }

    /// Own threads rather than a dispatch queue, whose shared pool blocked lookups could exhaust.
    private func run(_ first: String) {
        let thread = Thread {
            var host = first
            while true {
                let result = Result { try self.function(host) }
                let (waiters, next) = self.state.with { state -> ([Waiter], (String, [Waiter])?) in
                    let waiters = state.jobs.removeValue(forKey: host)?.waiters ?? []
                    if case .success(let addresses) = result { self.remember(host, addresses, &state) }
                    state.running -= 1
                    return (waiters, self.takeNext(&state).map { ($0, state.jobs[$0]?.waiters ?? []) })
                }
                for waiter in waiters { waiter.finish(result) }
                guard let next else { return }
                for waiter in next.1 { waiter.startClock(self.limit) }
                host = next.0
            }
        }
        thread.name = "network-monitor.dns"
        thread.start()
    }

    private func remember(_ host: String, _ addresses: [SocketAddress], _ state: inout State) {
        if state.cache.count >= 256 { state.cache.removeAll() }
        state.cache[host] = (addresses, .now() + cacheTime)
    }

    static let system: Function = { host in
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &list)
        guard status == 0 else { throw UpstreamError.unknownHost(host) }
        defer { freeaddrinfo(list) }
        var addresses: [SocketAddress] = []
        for item in sequence(first: list, next: { $0?.pointee.ai_next }) {
            guard let entry = item?.pointee, let address = entry.ai_addr else { continue }
            switch entry.ai_family {
            case AF_INET: addresses.append(address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { SocketAddress($0.pointee) })
            case AF_INET6: addresses.append(address.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { SocketAddress($0.pointee) })
            default: break
            }
        }
        guard !addresses.isEmpty else { throw UpstreamError.unknownHost(host) }
        return addresses
    }
}

/// Hands finished lookups to NIO, which then races IPv6 against IPv4.
struct KnownAddresses: Resolver {
    let addresses: [SocketAddress]
    let eventLoop: any EventLoop

    private func matching(_ family: NIOBSDSocket.AddressFamily, _ port: Int) -> EventLoopFuture<[SocketAddress]> {
        eventLoop.makeSucceededFuture(addresses.filter { $0.protocol == family.protocolFamily }.map { address in
            var address = address
            address.port = port
            return address
        })
    }
    func initiateAQuery(host: String, port: Int) -> EventLoopFuture<[SocketAddress]> { matching(.inet, port) }
    func initiateAAAAQuery(host: String, port: Int) -> EventLoopFuture<[SocketAddress]> { matching(.inet6, port) }
    func cancelQueries() {}
}

private extension NIOBSDSocket.AddressFamily {
    var protocolFamily: NIOBSDSocket.ProtocolFamily { self == .inet ? .inet : .inet6 }
}
