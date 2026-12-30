import Core
import Foundation
import NIOCore

/// Passes bytes both ways without changing them: passthrough hosts, unknown protocols,
/// and connections after an HTTP upgrade.
final class Relay: UpstreamOwner {
    enum Mode {
        /// Answers the CONNECT only once the server is connected.
        case passthrough
        /// Connected in case the server speaks first; the client may still decide otherwise.
        case candidate
        case active
        /// After "101 Switching Protocols".
        case upgraded
    }

    private unowned let client: ClientHandler
    private let destination: Destination
    private let store: CaptureStore
    private var mode: Mode
    private var upstream: Upstream?
    private var queue = ByteBuffer()
    private var id: UUID?
    private var clientDone = false
    private var serverDone = false
    private var finished = false
    private var failure: UpstreamError?
    private var sent: WebSocketObserver?
    private var received: WebSocketObserver?

    init(_ client: ClientHandler, _ destination: Destination, mode: Mode) {
        self.client = client
        self.destination = destination
        self.mode = mode
        store = client.shared.store
    }

    /// Continues on an upgraded connection.
    init(_ client: ClientHandler, upgraded upstream: Upstream, id: UUID?, webSocket: WebSocketDeflate?) {
        self.client = client
        self.upstream = upstream
        self.id = id
        destination = upstream.destination
        mode = .upgraded
        store = client.shared.store
        if let webSocket, id != nil {
            let keep = client.shared.options.limits.body
            sent = WebSocketObserver(deflate: webSocket.enabled, keepsContext: webSocket.clientKeepsContext, keep: keep)
            received = WebSocketObserver(deflate: webSocket.enabled, keepsContext: webSocket.serverKeepsContext, keep: keep)
        }
        upstream.owner = self
    }

    func start() {
        let upstream = Upstream(destination, shared: client.shared, eventLoop: client.eventLoop, allowLoopback: client.isLocal, owner: self)
        self.upstream = upstream
        upstream.connect()
    }

    func record(_ id: UUID?) { self.id = id }

    /// The candidate was right. If its server is already gone, so is the tunnel.
    func commit() {
        mode = .active
        guard let upstream else { return }
        if upstream.state == .ready { store.update(id) { $0.detail.summary.status = 200 } }
        if upstream.state == .closed { end(failure ?? .closedEarly) }
    }

    func cancel() {
        upstream?.close()
        upstream = nil
    }

    // MARK: Client side

    var acceptsClientBytes: Bool {
        guard let upstream, upstream.state == .ready else { return queue.readableBytes < ClientHandler.bufferLimit }
        return upstream.isWritable
    }

    func clientReceived(_ bytes: ByteBuffer) {
        count(bytes, sent: true)
        if let upstream, upstream.state == .ready { upstream.write(bytes) } else { queue.writeImmutableBuffer(bytes) }
    }

    func clientReadComplete() { upstream?.flush() }
    func clientWritabilityChanged() { upstream?.resumeReading() }

    func clientInputClosed() {
        clientDone = true
        guard let upstream, upstream.state == .ready else { return }
        upstream.closeOutput()
        if mode == .upgraded {
            // Neither side uses half-open connections here.
            finish(nil)
            client.closeGracefully()
            client.eventLoop.assumeIsolated().scheduleTask(in: client.shared.options.linger) { upstream.close() }
        } else if serverDone {
            finish(nil)
        }
    }

    func clientGone() {
        finish(nil)
        // A client that finished properly may still have bytes waiting for the connection.
        if clientDone { deliverRest() } else { upstream?.close() }
        upstream = nil
    }

    private func deliverRest() {
        upstream?.deliverAndClose(queue, limit: client.shared.options.halfClosedIdle)
        queue = ByteBuffer()
    }

    /// The client is taken as gone without having said so.
    func abandon() {
        finish(nil)
        if upstream?.state == .connecting { deliverRest() } else { upstream?.close() }
        upstream = nil
    }

    // MARK: Server side

    var acceptsUpstreamBytes: Bool { client.isWritable }
    func upstreamWritabilityChanged() { client.resumeReading() }

    func upstreamReady() {
        if mode == .passthrough {
            client.send(ByteBuffer(string: "HTTP/1.1 200 Connection Established\r\n\r\n"))
            client.flush()
            mode = .active
        }
        store.update(id) { $0.detail.summary.status = 200 }
        if queue.readableBytes > 0 {
            upstream?.write(queue)
            queue = ByteBuffer()
        }
        upstream?.flush()
        if clientDone { upstream?.closeOutput() }
        client.resumeReading()
    }

    func upstreamReceived(_ bytes: ByteBuffer) {
        if mode == .candidate { client.startRelay() }
        count(bytes, sent: false)
        client.send(bytes)
    }

    func upstreamReadComplete() { client.flush() }

    func upstreamInputClosed() {
        serverDone = true
        if mode == .candidate { return client.close() }
        if mode == .upgraded || clientDone {
            upstream?.close()
            return end(nil)
        }
        client.closeOutput()
    }

    func upstreamClosed(_ error: UpstreamError?) {
        // A candidate that failed only matters if the client turns out to need it.
        if mode == .candidate { failure = error; return }
        end(error)
    }

    private func end(_ error: UpstreamError?) {
        finish(error)
        if mode == .passthrough, let error { return client.respond(.init(error)) }
        client.closeGracefully()
    }

    // MARK: Recording

    private func finish(_ error: UpstreamError?) {
        guard !finished else { return }
        finished = true
        store.finish(id, error == nil ? .complete : .failed, error: error?.reason)
    }

    private func count(_ bytes: ByteBuffer, sent isSent: Bool) {
        guard let id else { return }
        if sent != nil {
            let messages = (isSent ? sent?.push(bytes) : received?.push(bytes)) ?? []
            for message in messages { store.message(id, isSent ? .sent : .received, message) }
            return
        }
        store.update(id) { record in
            if isSent {
                record.detail.summary.requestSize += bytes.readableBytes
            } else {
                record.detail.summary.responseSize = (record.detail.summary.responseSize ?? 0) + bytes.readableBytes
            }
        }
    }
}
