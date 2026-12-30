import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS

/// Receives what happens on a connection to a server. All calls are on the client's event loop.
protocol UpstreamOwner: AnyObject {
    func upstreamReady()
    func upstreamReceived(_ bytes: ByteBuffer)
    func upstreamReadComplete()
    /// The server sent everything; we may still send.
    func upstreamInputClosed()
    /// Gone. `error` is nil after an ordinary close.
    func upstreamClosed(_ error: UpstreamError?)
    func upstreamWritabilityChanged()
    /// False pauses reading, which slows the server down.
    var acceptsUpstreamBytes: Bool { get }
}

/// One connection to a server, on the same event loop as its client.
final class Upstream: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    enum State { case connecting, ready, closed }

    let destination: Destination
    private(set) var state = State.connecting
    weak var owner: (any UpstreamOwner)?
    /// It already served a request, so the server may close it at any moment.
    var reused = false

    private let shared: ProxyContext
    private let eventLoop: any EventLoop
    private let allowLoopback: Bool
    /// The server's certificate is being checked; this can take a while.
    private var checking = false
    private var rejection: String?
    /// The server hung up during the check. The check's result explains it better.
    private var failureDuringCheck: UpstreamError?
    private var context: ChannelHandlerContext?
    private var channel: (any Channel)?

    private var readHeld = false
    private var inputClosed = false
    private var outputClosed = false
    private var lastBytes: ByteBuffer?
    private var timeout: Scheduled<Void>?

    /// - Parameter allowLoopback: false for other devices, which must not reach services local to this Mac.
    init(_ destination: Destination, shared: ProxyContext, eventLoop: any EventLoop, allowLoopback: Bool, owner: any UpstreamOwner) {
        self.destination = destination
        self.shared = shared
        self.eventLoop = eventLoop
        self.allowLoopback = allowLoopback
        self.owner = owner
    }

    var isWritable: Bool { state == .ready && channel?.isWritable == true }

    func connect() {
        let host = destination.address, port = destination.port
        if let address = try? SocketAddress(ipAddress: host, port: port) { return finish(bootstrap().connect(to: address)) }
        // The connect timeout only starts once the address is known.
        shared.names.addresses(of: host, on: eventLoop).assumeIsolated().whenComplete { result in
            guard self.state == .connecting else { return }
            switch result {
            case .success(let addresses):
                self.finish(self.bootstrap().resolver(KnownAddresses(addresses: addresses, eventLoop: self.eventLoop)).connect(host: host, port: port))
            case .failure(let error):
                self.fail(.connecting(to: self.destination.host, error))
            }
        }
    }

    private func bootstrap() -> ClientBootstrap {
        ClientBootstrap(group: eventLoop)
            .connectTimeout(shared.options.connectTimeout)
            .channelOption(.autoRead, value: false)
            .channelOption(.allowRemoteHalfClosure, value: true)
            .channelOption(.socketOption(.so_keepalive), value: 1)
            .channelOption(.tcpOption(.tcp_nodelay), value: 1)
    }

    private func finish(_ connection: EventLoopFuture<any Channel>) {
        connection.assumeIsolated().whenComplete { result in
            switch result {
            case .success(let channel): self.connected(channel)
            case .failure(let error):
                self.shared.names.forget(self.destination.address)
                self.fail(.connecting(to: self.destination.host, error))
            }
        }
    }

    private func connected(_ channel: any Channel) {
        guard state == .connecting else { return channel.close(promise: nil) }
        self.channel = channel
        let local = channel.localAddress, remote = channel.remoteAddress
        // Same address on both ends means this Mac.
        let isThisMac = remote?.ipAddress != nil && remote?.ipAddress == local?.ipAddress
        if isThisMac, let port = remote?.port, port == shared.listeningPort { return fail(.loop) }
        if !allowLoopback, let ip = remote?.ipAddress, HostName.isLoopback(ip) { return fail(.loopbackDenied) }
        do {
            let pipeline = channel.pipeline.syncOperations
            if destination.tls {
                guard let tls = shared.upstreamTLS else { return fail(.tls("TLS is not available.")) }
                timeout = eventLoop.assumeIsolated().scheduleTask(in: shared.options.handshakeTimeout) { self.fail(.timedOut) }
                let bound = NIOLoopBound(self, eventLoop: eventLoop), eventLoop = eventLoop
                let handler = try tls.handler(host: destination.host) { check in
                    // The start is reported on the loop and must be noted before a close that arrives with it.
                    if eventLoop.inEventLoop { bound.value.certificate(check) } else { eventLoop.execute { bound.value.certificate(check) } }
                }
                try pipeline.addHandlers([handler, self])
            } else {
                try pipeline.addHandler(self)
            }
            try channel.syncOptions?.setOption(.autoRead, value: true)
        } catch {
            return fail(.tlsFailure(error))
        }
        if !destination.tls { becomeReady() }
    }

    private func certificate(_ check: UpstreamTLS.Check) {
        switch check {
        case .started: checking = true
        case .accepted: checking = false
        case .rejected(let reason):
            checking = false
            rejection = reason
        }
        if !checking, let failureDuringCheck { fail(rejection.map(UpstreamError.certificate) ?? failureDuringCheck) }
    }

    /// The handshake ended without success.
    private func handshakeFailed(_ error: UpstreamError, hungUp: Bool) {
        if let rejection { return fail(.certificate(rejection)) }
        if hungUp, !checking, let tls = shared.upstreamTLS, !tls.isClassic(destination.host) {
            // Nothing was sent yet, so trying again is safe. Events of the old channel are ignored from here on.
            tls.useClassic(destination.host)
            timeout?.cancel()
            // Closing reports back at once, so detach first.
            let old = channel
            channel = nil
            context = nil
            inputClosed = false
            old?.close(promise: nil)
            return connect()
        }
        if checking { failureDuringCheck = failureDuringCheck ?? error } else { fail(error) }
    }

    private func becomeReady() {
        guard state == .connecting else { return }
        timeout?.cancel()
        state = .ready
        if let lastBytes { sendLast(lastBytes) } else { owner?.upstreamReady() }
    }

    func write(_ bytes: ByteBuffer) {
        guard state == .ready, let context else { return }
        context.write(wrapOutboundOut(bytes), promise: nil)
    }

    func flush() { context?.flush() }

    /// Nothing more to send. Bytes already written still go out.
    func closeOutput() {
        guard state == .ready, !outputClosed, let context else { return }
        outputClosed = true
        if inputClosed {
            let promise = context.eventLoop.makePromise(of: Void.self)
            promise.futureResult.assumeIsolated().whenComplete { _ in self.close() }
            context.writeAndFlush(wrapOutboundOut(ByteBuffer()), promise: promise)
        } else {
            context.close(mode: .output, promise: nil)
        }
    }

    /// The client is gone for good, but what it sent before should still arrive. Delivers that
    /// without any owner, then closes: when the server does, or at the latest after `limit`.
    func deliverAndClose(_ bytes: ByteBuffer, limit: TimeAmount) {
        guard state != .closed, lastBytes == nil else { return }
        owner = nil
        lastBytes = bytes
        eventLoop.assumeIsolated().scheduleTask(in: limit) { self.close() }
        if state == .ready { sendLast(bytes) }
        resumeReading()
    }

    private func sendLast(_ bytes: ByteBuffer) {
        if bytes.readableBytes > 0 { write(bytes) }
        flush()
        closeOutput()
    }

    /// Closes without telling the owner.
    func close() {
        owner = nil
        shutDown(nil)
    }

    private func fail(_ error: UpstreamError) {
        guard state != .closed else { return }
        shutDown(error)
    }

    private func shutDown(_ error: UpstreamError?) {
        let wasClosed = state == .closed
        state = .closed
        timeout?.cancel()
        channel?.close(promise: nil)
        channel = nil
        if !wasClosed { owner?.upstreamClosed(error) }
        owner = nil
    }

    /// Resumes reading once the owner accepts bytes again.
    func resumeReading() {
        guard readHeld, owner?.acceptsUpstreamBytes ?? true else { return }
        readHeld = false
        context?.read()
    }

    // MARK: ChannelDuplexHandler

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func handlerRemoved(context: ChannelHandlerContext) { if isCurrent(context) { self.context = nil } }
    private func isCurrent(_ context: ChannelHandlerContext) -> Bool { context === self.context }

    func read(context: ChannelHandlerContext) {
        if state != .ready || owner?.acceptsUpstreamBytes ?? true { context.read() } else { readHeld = true }
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard state == .ready else { return }
        // An idle server has nothing to say; whatever this is, do not mistake it for the next response.
        guard let owner else { return lastBytes == nil ? close() : () }
        owner.upstreamReceived(unwrapInboundIn(data))
    }

    func channelReadComplete(context: ChannelHandlerContext) { owner?.upstreamReadComplete() }

    func channelWritabilityChanged(context: ChannelHandlerContext) { owner?.upstreamWritabilityChanged() }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        guard isCurrent(context) else { return }
        if case TLSUserEvent.handshakeCompleted = event {
            becomeReady()
        } else if case ChannelEvent.inputClosed = event {
            guard !inputClosed else { return }
            inputClosed = true
            if state == .ready, let owner { owner.upstreamInputClosed() } else { closedByServer() }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        guard isCurrent(context) else { return }
        if let error = error as? NIOSSLError, error == .uncleanShutdown { return } // Common; the close follows.
        if state == .connecting {
            return handshakeFailed(.tlsFailure(error), hungUp: error is IOError || TLSErrorText.isEOF(error))
        }

        fail(.connecting(to: destination.host, error))
    }

    func channelInactive(context: ChannelHandlerContext) { if isCurrent(context) { closedByServer() } }

    private func closedByServer() {
        guard state != .closed else { return }
        if state == .connecting { return handshakeFailed(.tls("the server closed the connection."), hungUp: true) }
        shutDown(nil)
    }
}
