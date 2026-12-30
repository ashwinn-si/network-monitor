import Core
import NIOCore
import NIOSSL
import NIOTLS

/// The request a client is currently sending or waiting for.
protocol ClientRequest: AnyObject {
    func requestBody(_ bytes: ByteBuffer)
    func requestEnd(_ trailers: HTTPFields)
    /// The client left; nothing can be delivered any more.
    func clientGone(_ reason: String)
    func clientWritabilityChanged()
    var responseStarted: Bool { get }
    /// False pauses reading, which slows the client down.
    var acceptsRequestBytes: Bool { get }
}

/// One client connection: plain proxy requests, or a tunnel that is decrypted or relayed.
final class ClientHandler: ChannelDuplexHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    enum Phase { case http, hold, peek, handshake, relay(Relay), closing, closed }
    /// What the client asked for with CONNECT.
    struct Tunnel { var host: String; var port: Int; var serverName: String?; var tls = false }

    static let bufferLimit = 64 * 1024

    let shared: ProxyContext
    let source: SourceLookup
    let isLocal: Bool
    let eventLoop: any EventLoop
    var phase = Phase.http
    var tunnel: Tunnel?
    var peeked = ByteBuffer()
    var peekTimer: Scheduled<Void>?
    /// Connected early in case the server speaks first.
    var candidate: Relay?
    private(set) var context: ChannelHandlerContext?
    private(set) var inputEnded = false

    private var parser = HTTPParser(.request)
    private var request: (any ClientRequest)?
    private var requestComplete = false
    private var processing = false
    private var readHeld = false
    private var upstream: Upstream?
    private var lastSend = NIODeadline.now()

    init(connection: ClientConnection, shared: ProxyContext, eventLoop: any EventLoop) {
        self.shared = shared
        self.eventLoop = eventLoop
        isLocal = HostName.isLoopback(connection.remoteIP)
        source = SourceLookup(connection, eventLoop: eventLoop, resolver: shared.resolver)
        // Another device is identified by its first request's User-Agent. For local clients
        // every moment counts: the socket has to be found while it is still open.
        if isLocal { source.start() }
    }

    // MARK: Requests

    private func process() {
        guard !processing else { return }
        processing = true
        defer { processing = false }
        while case .http = phase {
            if request != nil, requestComplete { return } // One at a time; the rest waits in the parser.
            do {
                guard let event = try parser.next() else {
                    if request == nil, inputEnded { closeGracefully() }
                    return
                }
                switch event {
                case .request(let head, let framing): begin(head, framing)
                case .body(let bytes): request?.requestBody(bytes)
                case .end(let trailers):
                    requestComplete = true
                    var trailers = trailers
                    trailers.remove(TabProtocol.header)
                    request?.requestEnd(trailers)
                case .response: break
                }
            } catch {
                return refuse(error)
            }
        }
    }

    private func begin(_ original: RequestHead, _ framing: BodyFraming) {
        var head = original
        let tab = head.fields.first(TabProtocol.header)?.trimmed
        head.fields.remove(TabProtocol.header)
        let agent = head.fields.first("User-Agent").map(WireText.display)
        // A CONNECT without User-Agent is followed by a better request, unless it is only relayed.
        if agent != nil || head.method != "CONNECT" { source.start(userAgent: agent) }
        requestComplete = false

        if head.method == "CONNECT" {
            guard tunnel == nil else { return respond(.init(400, "Bad Request", "CONNECT is not possible inside a tunnel.")) }
            return connect(head)
        }
        guard let (destination, target) = RequestTarget.resolve(head, tunnel: tunnel) else {
            return respond(tunnel == nil ? .notAProxyRequest : .init(400, "Bad Request", "The request address is not valid."))
        }
        if tunnel == nil || head.target != target {
            // The request line wins over a differing Host header.
            head.fields.set("Host", HostName.authority(destination.host, destination.port, defaultPort: destination.tls ? 443 : 80))
        }
        head.target = target
        if destination.host == ProxyContext.controlHost {
            request = MonitorSite(self, head)
        } else {
            let tabID = isLocal ? tab.flatMap { (1...200).contains($0.utf8.count) ? WireText.display($0) : nil } : nil
            let transaction = Transaction(self, head, framing, destination, tabID: tabID)
            request = transaction
            transaction.start()
        }
    }

    /// Runs `action` once the source is known, or has taken too long. Without a rule that depends on
    /// it, only the first request of a local connection waits; other devices can be told apart later.
    func waitForSource(needed: Bool, _ action: @escaping () -> Void) {
        if needed {
            source.wait(shared.options.sourceWait) { _ in action() }
        } else if isLocal {
            source.waitOnce(shared.options.firstWait) { _ in action() }
        } else {
            action()
        }
    }

    /// The current exchange is complete in both directions.
    func requestDone(close: Bool) {
        request = nil
        requestComplete = false
        if close { return closeGracefully() }
        process()
        resumeReading()
    }

    /// Takes the connection over from HTTP, for upgrades and CONNECT.
    func takeUnparsedBytes() -> ByteBuffer { parser.takeRemaining() }

    func restartParser() { parser = HTTPParser(.request) }

    /// Leaves HTTP after an upgrade.
    func become(_ relay: Relay, fromServer: ByteBuffer) {
        request = nil
        upstream = nil
        phase = .relay(relay)
        let fromClient = parser.takeRemaining()
        if fromServer.readableBytes > 0 { relay.upstreamReceived(fromServer) }
        flush()
        if fromClient.readableBytes > 0 {
            relay.clientReceived(fromClient)
            relay.clientReadComplete()
        }
        resumeReading()
    }

    private func refuse(_ error: any Error) {
        if let request {
            self.request = nil
            request.clientGone("The client sent an invalid request.")
            return close()
        }
        switch error as? HTTPParseError {
        case .http2:
            source.start()
            if let tunnel {
                let host = tunnel.serverName ?? tunnel.host
                let id = shared.store.begin { seq in
                    var row = ExchangeSummary(seq: seq, source: source.source ?? .unknown, method: "PRI", scheme: tunnel.tls ? "https" : "http",
                                              host: host, port: tunnel.port, path: "*")
                    row.state = .failed
                    row.error = "This app only speaks HTTP/2, which cannot be decrypted here. Add \(host) to the passthrough hosts."
                    return row
                }
                source.whenKnown { [store = shared.store] in store.setSource(id, $0) }
            }
            close()
        case .headTooLarge: respond(.init(431, "Request Header Fields Too Large", "The request headers are too large."))
        case .unsupportedVersion: respond(.init(505, "HTTP Version Not Supported", "Only HTTP/1.0 and HTTP/1.1 are supported."))
        default: respond(.init(400, "Bad Request", "The request is not valid HTTP."))
        }
    }

    /// Answers in place of a server and ends the connection.
    func respond(_ page: ErrorPage, headOnly: Bool = false) {
        send(page.response(headOnly: headOnly))
        flush()
        closeGracefully()
    }

    // MARK: Server connections

    /// The connection of the previous request when it leads to the same place, otherwise a new one.
    func upstream(for destination: Destination, owner: any UpstreamOwner, fresh: Bool) -> Upstream {
        if !fresh, let upstream, upstream.state == .ready, upstream.destination == destination {
            upstream.reused = true
            upstream.owner = owner
            return upstream
        }
        upstream?.close()
        let new = Upstream(destination, shared: shared, eventLoop: eventLoop, allowLoopback: isLocal, owner: owner)
        upstream = new
        new.connect()
        return new
    }

    // MARK: Output

    var isWritable: Bool { context?.channel.isWritable ?? false }

    func send(_ bytes: ByteBuffer) {
        guard let context, bytes.readableBytes > 0 else { return }
        lastSend = .now()
        context.write(wrapOutboundOut(bytes), promise: nil)
    }

    func flush() { context?.flush() }

    /// Ends our side once everything is written; the client may continue.
    func closeOutput() {
        guard let context else { return }
        let promise = eventLoop.makePromise(of: Void.self)
        promise.futureResult.assumeIsolated().whenComplete { _ in
            guard let context = self.context else { return }
            context.close(mode: self.inputEnded ? .all : .output, promise: nil)
        }
        context.writeAndFlush(wrapOutboundOut(ByteBuffer()), promise: promise)
    }

    /// Delivers everything, then closes. Closing at once while the client still sends would
    /// reset the connection and could destroy the response on its way.
    func closeGracefully() {
        switch phase {
        case .closing, .closed: return
        default: phase = .closing
        }
        request = nil
        guard let context else { return }
        let promise = eventLoop.makePromise(of: Void.self)
        promise.futureResult.assumeIsolated().whenComplete { _ in
            guard let context = self.context else { return }
            if self.inputEnded { return context.close(promise: nil) }
            context.close(mode: .output, promise: nil)
            self.eventLoop.assumeIsolated().scheduleTask(in: self.shared.options.linger) { self.close() }
        }
        context.writeAndFlush(wrapOutboundOut(ByteBuffer()), promise: promise)
        resumeReading()
    }

    /// Ends an incomplete response: what was received is delivered, then the connection breaks.
    func abort() {
        request = nil
        phase = .closing
        guard let context else { return }
        let promise = eventLoop.makePromise(of: Void.self)
        promise.futureResult.assumeIsolated().whenComplete { _ in self.close() }
        context.writeAndFlush(wrapOutboundOut(ByteBuffer()), promise: promise)
    }

    func close() {
        guard let context else { return }
        context.close(promise: nil)
    }

    // MARK: Flow control

    private var acceptsBytes: Bool {
        switch phase {
        case .http:
            guard let request else { return true }
            return requestComplete ? parser.bufferedBytes < Self.bufferLimit : request.acceptsRequestBytes
        case .hold: return peeked.readableBytes < Self.bufferLimit
        case .relay(let relay): return relay.acceptsClientBytes
        default: return true
        }
    }

    func resumeReading() {
        guard readHeld, acceptsBytes else { return }
        readHeld = false
        context?.read()
    }

    func read(context: ChannelHandlerContext) {
        if acceptsBytes { context.read() } else { readHeld = true }
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if case .relay(let relay) = phase { relay.clientWritabilityChanged() } else { request?.clientWritabilityChanged() }
    }

    // MARK: Input

    func handlerAdded(context: ChannelHandlerContext) { self.context = context }
    func handlerRemoved(context: ChannelHandlerContext) { self.context = nil }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let bytes = unwrapInboundIn(data)
        switch phase {
        case .http:
            parser.feed(bytes)
            process()
        case .hold: peeked.writeImmutableBuffer(bytes)
        case .peek:
            peeked.writeImmutableBuffer(bytes)
            inspect()
        case .relay(let relay): relay.clientReceived(bytes)
        case .handshake, .closing, .closed: break
        }
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        if case .relay(let relay) = phase { relay.clientReadComplete() }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case TLSUserEvent.handshakeCompleted = event {
            handshakeCompleted()
        } else if case ChannelEvent.inputClosed = event {
            guard !inputEnded else { return }
            inputEnded = true
            clientFinishedSending()
        }
    }

    func clientFinishedSending() {
        switch phase {
        case .http:
            guard let request else { return closeGracefully() }
            // Programs may half-close and still wait for the answer. Browsers never do that
            // over TLS: there it means the tab or download is gone.
            if !requestComplete || tunnel?.tls == true {
                self.request = nil
                request.clientGone("The client closed the connection.")
                close()
            } else {
                watchHalfClosed()
            }
        case .hold: break // Looked at again when the wait is over.
        case .peek:
            guard peeked.readableBytes > 0 else { return close() }
            startRelay().clientInputClosed()
            watchHalfClosed()
        case .relay(let relay):
            relay.clientInputClosed()
            watchHalfClosed()
        case .handshake, .closing, .closed: close()
        }
    }

    private func watchHalfClosed() {
        let idle = shared.options.halfClosedIdle
        let wait = max(.zero, lastSend + idle - .now()) + .milliseconds(10)
        eventLoop.assumeIsolated().scheduleTask(in: wait) {
            guard self.context != nil else { return }
            if self.lastSend + idle > .now() { return self.watchHalfClosed() }
            switch self.phase {
            case .relay(let relay): relay.abandon()
            case .http:
                guard let request = self.request else { return }
                // A slow server gets all the time it needs to begin.
                guard request.responseStarted else { return self.watchHalfClosedLater() }
                self.request = nil
                request.clientGone("The client closed the connection.")
            default: return
            }
            self.close()
        }
    }

    private func watchHalfClosedLater() {
        lastSend = .now()
        watchHalfClosed()
    }

    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        if case .handshake = phase { return handshakeFailed(error) }
        if let error = error as? NIOSSLError, error == .uncleanShutdown { return }
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        let last = phase
        phase = .closed
        peekTimer?.cancel()
        candidate?.cancel()
        candidate = nil
        request?.clientGone("The client closed the connection.")
        request = nil
        if case .relay(let relay) = last { relay.clientGone() }
        upstream?.close()
        upstream = nil
        context.fireChannelInactive()
    }
}
