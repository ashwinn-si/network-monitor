import Core
import Foundation
import NIOCore

/// One request and its response, streamed through while being recorded.
final class Transaction: ClientRequest, UpstreamOwner {
    private unowned let client: ClientHandler
    private let shared: ProxyContext
    private let store: CaptureStore
    private let destination: Destination
    private let tabID: String?
    private var head: RequestHead
    private let framing: BodyFraming
    private let upgrade: String?
    private let clientWantsClose: Bool
    private let clientMinorVersion: Int

    private var id: UUID?
    private let startedAt = Date()
    private var upstream: Upstream?
    /// Request bytes waiting for the connection.
    private var queue = ByteBuffer()
    /// A request without body, kept to repeat it if a reused connection turns out to be dead.
    private var replay: ByteBuffer?
    private var parser: HTTPParser
    private var requestComplete = false
    private(set) var responseStarted = false
    private var responseComplete = false
    private var chunkedToClient = false
    private var closeClient = false
    private var keepUpstream = false
    /// Nothing more happens; late callbacks must not touch the client.
    private var over = false

    init(_ client: ClientHandler, _ head: RequestHead, _ framing: BodyFraming, _ destination: Destination, tabID: String?) {
        self.client = client
        shared = client.shared
        store = client.shared.store
        self.destination = destination
        self.tabID = tabID
        self.head = head
        self.framing = framing
        upgrade = head.upgrade
        clientWantsClose = head.wantsClose
        clientMinorVersion = head.minorVersion
        parser = HTTPParser(.response, requestMethod: head.method)
    }

    // MARK: Request

    func start() {
        HopByHop.clean(&head.fields, upgrade: upgrade != nil, framing: framing)
        beginRow()
        if shared.isSelf(destination.address, destination.port) { return fail(.loop) }
        if client.source.source == nil, CookieRules.needsSource(shared.rules.all, host: destination.host) {
            client.source.wait(shared.options.sourceWait) { _ in self.send() }
        } else {
            send()
        }
    }

    private func beginRow() {
        let source = client.source
        let known = source.source
        let isWebSocket = upgrade == "websocket"
        let scheme = isWebSocket ? (destination.tls ? "wss" : "ws") : (destination.tls ? "https" : "http")
        id = store.begin({ seq in
            var row = ExchangeSummary(seq: seq, startedAt: startedAt, source: known ?? .unknown, method: WireText.display(head.method), scheme: scheme,
                                      host: destination.host, port: destination.port, path: WireText.display(head.target))
            row.tabID = tabID
            if isWebSocket { row.type = .websocket }
            return row
        }, headers: head.fields)
        guard let id else { return }
        store.update(id) { $0.detail.httpVersion = "HTTP/1.\(self.clientMinorVersion)" }
        if known == nil { source.whenKnown { [store] in store.setSource(id, $0) } }

        // Cookies as the client holds them, before any rule.
        let cookies = CookiePairs.parse(head.fields)
        if !cookies.isEmpty { sight(id) { $0.sent(cookies, $1) } }
    }

    private func sight(_ id: UUID, _ record: @escaping (inout CookieJar, CookieSighting) -> Void) {
        var seen = CookieSighting(source: .unknown, host: destination.host, target: head.target, tabID: tabID, exchange: id)
        client.source.whenKnown { [store] source in
            seen.source = source
            store.editJar { record(&$0, seen) }
        }
    }

    private var ruleContext: CookieRules.Context {
        .init(host: destination.host, target: head.target, secure: destination.tls, sourceID: client.source.source?.id, tabID: tabID)
    }

    /// Sends the head; body bytes that arrived meanwhile are queued behind it.
    private func send() {
        guard !over else { return }
        if shared.rules.applyToRequest(ruleContext, &head.fields) {
            store.update(id) { record in
                record.setRequestHeaders(self.head.fields)
                record.detail.summary.modified = true
            }
        }
        var bytes = ByteBuffer()
        head.write(to: &bytes)
        if framing == .none { replay = bytes }
        let early = queue
        queue = bytes
        queue.writeImmutableBuffer(early)
        connect(fresh: false)
    }

    private func connect(fresh: Bool) {
        let upstream = client.upstream(for: destination, owner: self, fresh: fresh)
        self.upstream = upstream
        if upstream.state == .ready { upstreamReady() }
    }

    func upstreamReady() {
        guard !over, let upstream else { return }
        upstream.write(queue)
        upstream.flush()
        queue = ByteBuffer()
        if requestComplete { markSent() }
        client.resumeReading()
    }

    var acceptsRequestBytes: Bool {
        guard let upstream, upstream.state == .ready else { return queue.readableBytes < ClientHandler.bufferLimit }
        return upstream.isWritable
    }

    func requestBody(_ bytes: ByteBuffer) {
        store.requestBody(id, bytes)
        if framing == .chunked {
            var chunk = ByteBuffer()
            ChunkWriter.write(bytes, to: &chunk)
            forward(chunk)
        } else {
            forward(bytes)
        }
    }

    func requestEnd(_ trailers: HTTPFields) {
        requestComplete = true
        if framing == .chunked {
            var end = ByteBuffer()
            ChunkWriter.writeEnd(trailers: trailers, to: &end)
            forward(end)
        }
        if upstream?.state == .ready { markSent() }
        if responseComplete { finishBoth() }
    }

    private func markSent() {
        let elapsed = Date().timeIntervalSince(startedAt)
        store.update(id) { $0.detail.requestSent = elapsed }
    }

    private func forward(_ bytes: ByteBuffer) {
        if let upstream, upstream.state == .ready {
            upstream.write(bytes)
            upstream.flush()
        } else if !responseComplete {
            queue.writeImmutableBuffer(bytes)
        }
    }

    func upstreamWritabilityChanged() { client.resumeReading() }

    // MARK: Response

    var acceptsUpstreamBytes: Bool { client.isWritable }
    func clientWritabilityChanged() { upstream?.resumeReading() }
    func upstreamReadComplete() { client.flush() }

    func upstreamReceived(_ bytes: ByteBuffer) {
        parser.feed(bytes)
        do {
            while !over, !responseComplete, let event = try parser.next() { handle(event) }
        } catch HTTPParseError.malformed(let what) {
            fail(.badResponse(what))
        } catch {
            fail(.badResponse("the headers are too large"))
        }
    }

    private func handle(_ event: HTTPParser.Event) {
        switch event {
        case .response(let response, let framing):
            replay = nil
            if response.status == 101 {
                switchProtocols(response)
            } else if response.status < 200 {
                interim(response)
            } else {
                begin(response, framing)
            }
        case .body(let bytes):
            store.responseBody(id, bytes)
            if chunkedToClient {
                var chunk = ByteBuffer()
                ChunkWriter.write(bytes, to: &chunk)
                client.send(chunk)
            } else {
                client.send(bytes)
            }
        case .end(let trailers):
            if chunkedToClient {
                var end = ByteBuffer()
                ChunkWriter.writeEnd(trailers: trailers, to: &end)
                client.send(end)
            }
            client.flush()
            finishResponse()
        case .request: break
        }
    }

    /// "100 Continue" and "103 Early Hints". HTTP/1.0 clients do not know them.
    private func interim(_ response: ResponseHead) {
        guard clientMinorVersion == 1 else { return }
        var response = response
        HopByHop.clean(&response.fields, upgrade: false, framing: .none)
        var bytes = ByteBuffer()
        response.write(to: &bytes)
        client.send(bytes)
        client.flush()
    }

    private func begin(_ original: ResponseHead, _ framing: BodyFraming) {
        responseStarted = true
        var response = original
        // For old clients, chunks are unpacked and the end is marked by closing.
        let unchunk = framing == .chunked && clientMinorVersion == 0
        chunkedToClient = framing == .chunked && !unchunk
        closeClient = clientWantsClose || clientMinorVersion == 0 || original.wantsClose || framing == .untilClose
        keepUpstream = !original.wantsClose && framing != .untilClose
        HopByHop.clean(&response.fields, upgrade: false, framing: framing)
        if unchunk { response.fields.remove("Transfer-Encoding") }
        if closeClient { response.fields.set("Connection", "close") }
        let modified = applyRules(&response)
        record(response, modified: modified)

        var bytes = ByteBuffer()
        response.write(to: &bytes)
        client.send(bytes)
    }

    private func applyRules(_ response: inout ResponseHead) -> Bool {
        let modified = shared.rules.applyToResponse(ruleContext, &response.fields)
        if let id {
            let cookies = response.fields.all("Set-Cookie").compactMap { SetCookie($0) }
            if !cookies.isEmpty { sight(id) { $0.received(cookies, $1) } }
        }
        return modified
    }

    private func record(_ response: ResponseHead, modified: Bool) {
        let elapsed = Date().timeIntervalSince(startedAt)
        store.update(id) { record in
            record.setResponseHeaders(response.fields)
            record.detail.httpVersion = "HTTP/1.\(response.minorVersion)"
            record.detail.firstByte = elapsed
            record.detail.summary.status = response.status
            record.detail.summary.statusText = WireText.display(response.reason)
            record.detail.summary.responseSize = 0
            if modified { record.detail.summary.modified = true }
        }
    }

    private func finishResponse() {
        responseComplete = true
        store.finish(id, .complete)
        if requestComplete {
            finishBoth()
        } else if upstream?.state != .ready || !keepUpstream {
            // The server answered without reading the whole request and will not read the rest.
            release()
            client.closeGracefully()
        }
    }

    private func finishBoth() {
        guard !over else { return }
        release()
        client.requestDone(close: closeClient)
    }

    /// Lets go of the connection, keeping it for the next request when it is clean.
    private func release() {
        over = true
        guard let upstream else { return }
        self.upstream = nil
        if keepUpstream, requestComplete, responseComplete, parser.isIdle, upstream.state == .ready {
            upstream.owner = nil
            upstream.resumeReading()
        } else {
            upstream.close()
        }
    }

    // MARK: Upgrade

    private func switchProtocols(_ original: ResponseHead) {
        guard let upgrade, requestComplete, let upstream else { return fail(.badResponse("unexpected protocol switch")) }
        var response = original
        HopByHop.clean(&response.fields, upgrade: true, framing: .none)
        let modified = applyRules(&response)
        record(response, modified: modified)
        var bytes = ByteBuffer()
        response.write(to: &bytes)
        client.send(bytes)

        let relay = Relay(client, upgraded: upstream, id: id, webSocket: upgrade == "websocket" ? WebSocketDeflate(response.fields) : nil)
        over = true
        self.upstream = nil
        let fromServer = parser.takeRemaining()
        client.become(relay, fromServer: fromServer)
    }

    // MARK: Ends

    func upstreamInputClosed() { serverEnded(nil) }
    func upstreamClosed(_ error: UpstreamError?) { serverEnded(error) }

    private func serverEnded(_ error: UpstreamError?) {
        guard !over else { return }
        if responseComplete {
            // Only the request was still being sent.
            release()
            return client.closeGracefully()
        }
        if responseStarted {
            if error == nil, let event = try? parser.finish() { return handle(event) }
            return fail(error ?? .closedEarly)
        }
        if let upstream, upstream.reused, parser.bufferedBytes == 0 {
            // The server gave up the idle connection just as we used it.
            if let replay, ["GET", "HEAD", "OPTIONS", "TRACE"].contains(head.method) {
                self.replay = nil
                queue = replay
                return connect(fresh: true)
            }
            // Not safe to repeat. Pass the close on: clients know how to handle it.
            store.finish(id, .failed, error: UpstreamError.closedEarly.reason)
            release()
            return client.close()
        }
        fail(error ?? .closedEarly)
    }

    private func fail(_ error: UpstreamError) {
        guard !over else { return }
        store.finish(id, .failed, error: error.reason)
        release()
        if responseStarted {
            // The client has to notice that the response is incomplete.
            client.abort()
        } else {
            client.respond(.init(error), headOnly: head.method == "HEAD")
        }
    }

    func clientGone(_ reason: String) {
        guard !over else { return }
        store.finish(id, .aborted, error: reason)
        release()
    }
}
