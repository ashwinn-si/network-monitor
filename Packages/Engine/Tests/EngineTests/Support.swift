import Core
import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import NIOTLS
import Testing
@testable import Engine

struct TestFailure: Error, CustomStringConvertible { var description: String; init(_ text: String) { description = text } }

/// Polls until `value` is non-nil.
@discardableResult
func eventually<T>(_ what: String = "condition", timeout: Double = 8, _ value: () throws -> T?) async throws -> T {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if let found = try value() { return found }
        try await Task.sleep(for: .milliseconds(5))
    }
    throw TestFailure("timed out waiting for \(what)")
}

func temporaryFolder() -> URL { FileManager.default.temporaryDirectory.appending(path: "engine-tests-\(UUID().uuidString)") }

/// Signs the certificates of test servers; engines under test trust it as an extra root.
let serverCA = try! CertificateAuthority.loadOrCreate(in: temporaryFolder())
let proxyCA = try! CertificateAuthority.loadOrCreate(in: temporaryFolder())

// MARK: Raw connection

final class Wire: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    struct State { var bytes = ByteBuffer(); var total = 0; var ended = false; var secure = false; var error: String? }
    let state = Locked(State())
    /// Server side: called on the event loop with new bytes.
    var onBytes: (@Sendable (Wire, ByteBuffer) -> Void)?
    var discards = false
    /// A server that ignores the end of the client's input.
    var staysOpen = false
    private(set) var channel: (any Channel)!

    func handlerAdded(context: ChannelHandlerContext) { channel = context.channel }
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let bytes = unwrapInboundIn(data)
        if let onBytes { return onBytes(self, bytes) }
        state.with {
            $0.total += bytes.readableBytes
            if !discards { $0.bytes.writeImmutableBuffer(bytes) }
        }
    }
    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case ChannelEvent.inputClosed = event {
            state.with { $0.ended = true }
            if onBytes != nil, !staysOpen { context.close(promise: nil) }
        }
        if case TLSUserEvent.handshakeCompleted = event { state.with { $0.secure = true } }
    }
    func channelInactive(context: ChannelHandlerContext) { state.with { $0.ended = true } }
    func errorCaught(context: ChannelHandlerContext, error: any Error) {
        state.with { $0.error = $0.error ?? String(describing: error) }
        context.close(promise: nil)
    }

    func send(_ text: String) { send(ByteBuffer(string: text)) }
    func send(_ bytes: [UInt8]) { send(ByteBuffer(bytes: bytes)) }
    func send(_ buffer: ByteBuffer) { channel.writeAndFlush(buffer, promise: nil) }
    func endOutput() { channel.close(mode: .output, promise: nil) }
    func close() { channel.close(promise: nil) }
    /// Drops the connection with a TCP reset.
    func reset() {
        let channel = channel!
        (channel as! any SocketOptionProvider).setSoLinger(linger(l_onoff: 1, l_linger: 0)).whenComplete { _ in channel.close(promise: nil) }
    }
    var ended: Bool { state.with { $0.ended } }
}

struct Reply { var status: Int; var fields: HTTPFields; var body: Data; var trailers: HTTPFields; var interim: [Int]
    var text: String { String(decoding: body, as: UTF8.self) } }

final class TestClient: Sendable {
    let wire: Wire
    private let parser = Locked<ByteBuffer>(ByteBuffer())
    private init(_ wire: Wire) { self.wire = wire }

    static func connect(_ port: Int, host: String = "127.0.0.1") async throws -> TestClient {
        let wire = Wire()
        _ = try await ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .channelOption(.allowRemoteHalfClosure, value: true)
            .channelInitializer { channel in channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(wire) } }
            .connect(host: host, port: port).get()
        return TestClient(wire)
    }

    func send(_ text: String) { wire.send(text) }

    /// Everything received so far, once it contains `text`.
    func read(until text: String) async throws -> String {
        try await eventually("“\(text)” from the proxy") {
            let all = wire.state.with { String(buffer: $0.bytes) }
            if all.contains(text) { return all }
            if wire.ended { throw TestFailure("closed after: \(all.prefix(500))") }
            return nil
        }
    }

    func take() -> ByteBuffer { wire.state.with { state in defer { state.bytes = ByteBuffer() }; return state.bytes } }

    func reply(to method: String = "GET", timeout: Double = 8) async throws -> Reply {
        var parser = HTTPParser(.response, requestMethod: method)
        var reply = Reply(status: 0, fields: .init(), body: Data(), trailers: .init(), interim: [])
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            let ended = wire.ended
            let bytes = take()
            parser.feed(bytes)
            var last: HTTPParser.Event?
            while let event = try parser.next() { if step(event, &reply) { last = event; break } }
            if last == nil, ended, wire.state.with({ $0.bytes.readableBytes }) == 0 {
                guard let event = try parser.finish() else { throw TestFailure("closed without a response") }
                last = event
                _ = step(event, &reply)
            }
            if last != nil {
                let rest = parser.takeRemaining()
                wire.state.with { state in var all = rest; all.writeImmutableBuffer(state.bytes); state.bytes = all }
                return reply
            }
            try await Task.sleep(for: .milliseconds(3))
        }
        throw TestFailure("no complete response, status \(reply.status), \(reply.body.count) bytes")
    }

    private func step(_ event: HTTPParser.Event, _ reply: inout Reply) -> Bool {
        switch event {
        case .response(let head, _):
            if head.status < 200, head.status != 101 { reply.interim.append(head.status); return false }
            reply.status = head.status; reply.fields = head.fields
            return head.status == 101
        case .body(let bytes): reply.body.append(contentsOf: bytes.readableBytesView); return false
        case .end(let trailers): reply.trailers = trailers; return true
        case .request: return false
        }
    }

    func openTunnel(_ authority: String, extra: String = "") async throws {
        send("CONNECT \(authority) HTTP/1.1\r\nHost: \(authority)\r\n\(extra)\r\n")
        let text = try await read(until: "\r\n\r\n")
        guard text.hasPrefix("HTTP/1.1 200") else { throw TestFailure("tunnel refused: \(text)") }
        _ = take()
    }

    /// Turns the connection into TLS. `trusting: nil` behaves like a client without our certificate.
    func startTLS(_ name: String?, trusting ca: CertificateAuthority? = proxyCA, alpn: [String] = []) async throws {
        var configuration = TLSConfiguration.makeClientConfiguration()
        if let ca { configuration.trustRoots = .certificates([try NIOSSLCertificate(bytes: ca.certificateDER, format: .der)]) }
        else { configuration.trustRoots = .certificates([try NIOSSLCertificate(bytes: serverCA.certificateDER, format: .der)]) }
        configuration.applicationProtocols = alpn
        let context = try NIOSSLContext(configuration: configuration)
        let channel = wire.channel!
        try await channel.eventLoop.submit {
            try channel.pipeline.syncOperations.addHandler(NIOSSLClientHandler(context: context, serverHostname: name), position: .first)
        }.get()
        _ = try await eventually("TLS handshake") {
            if let error = self.wire.state.with({ $0.error }) { throw TestFailure(error) }
            if self.wire.ended { throw TestFailure("closed during the handshake") }
            return self.wire.state.with { $0.secure } ? true : nil
        }
    }

    func waitForEnd(timeout: Double = 8) async throws { _ = try await eventually("the connection to end", timeout: timeout) { wire.ended ? true : nil } }
}

// MARK: Server

/// Resets connections that begin with a big ClientHello, like some old servers and routers.
final class BigHelloFilter: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private var passed = false
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if !passed, unwrapInboundIn(data).readableBytes > 1000 {
            let channel = context.channel
            (channel as! any SocketOptionProvider).setSoLinger(linger(l_onoff: 1, l_linger: 0)).whenComplete { _ in channel.close(promise: nil) }
            return
        }
        passed = true
        context.fireChannelRead(data)
    }
}

struct Received: Sendable { var head: RequestHead; var body: Data; var trailers: HTTPFields; var connection: Int }

final class TestServer: Sendable {
    typealias Responder = @Sendable (Wire, Received) -> Void
    private struct State { var requests: [Received] = []; var connections = 0; var wires: [Wire] = [] }
    private let state = Locked(State())
    private let channel = Locked<(any Channel)?>(nil)
    var port: Int { channel.with { $0!.localAddress!.port! } }
    var requests: [Received] { state.with { $0.requests } }
    var connections: Int { state.with { $0.connections } }
    var wires: [Wire] { state.with { $0.wires } }
    var last: Received { get throws { guard let last = requests.last else { throw TestFailure("server got no request") }; return last } }

    /// Complete requests go to `respond`.
    static func http(tls: String? = nil, ca: CertificateAuthority = serverCA, host: String = "127.0.0.1", refusesBigHello: Bool = false, _ respond: @escaping Responder) async throws -> TestServer {
        let server = TestServer()
        try await server.listen(tls: tls, ca: ca, host: host, refusesBigHello: refusesBigHello) { wire, number in
            let parser = Locked(HTTPParser(.request)), current = Locked<Received?>(nil), upgraded = Locked(false)
            return { wire, bytes in
                if upgraded.with({ $0 }) { wire.send(bytes); return } // Echo after an upgrade.
                parser.with { $0.feed(bytes) }
                while let event = try? parser.with({ try $0.next() }) {
                    switch event {
                    case .request(let head, _): current.with { $0 = Received(head: head, body: Data(), trailers: .init(), connection: number) }
                    case .body(let bytes): current.with { $0?.body.append(contentsOf: bytes.readableBytesView) }
                    case .end(let trailers):
                        let request = current.with { current -> Received in current!.trailers = trailers; return current! }
                        server.state.with { $0.requests.append(request) }
                        respond(wire, request)
                        if request.head.upgrade != nil {
                            upgraded.with { $0 = true }
                            let rest = parser.with { $0.takeRemaining() }
                            if rest.readableBytes > 0 { wire.send(rest) }
                            return
                        }
                    case .response: break
                    }
                }
            }
        }
        return server
    }

    /// Bytes go to `receive`; `greeting` is sent on connect.
    static func raw(greeting: String? = nil, staysOpen: Bool = false, _ receive: @escaping @Sendable (Wire, ByteBuffer) -> Void) async throws -> TestServer {
        let server = TestServer()
        try await server.listen(tls: nil, ca: serverCA, host: "127.0.0.1", greeting: greeting, staysOpen: staysOpen) { _, _ in receive }
        return server
    }

    private func listen(tls: String?, ca: CertificateAuthority, host: String, greeting: String? = nil, staysOpen: Bool = false, refusesBigHello: Bool = false,
                        _ make: @escaping @Sendable (Wire, Int) -> @Sendable (Wire, ByteBuffer) -> Void) async throws {
        let context = try tls.map { try LeafCertificates(ca: ca).context(for: $0) }
        let bound = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .serverChannelOption(.backlog, value: 256)
            .childChannelOption(.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    if refusesBigHello { try channel.pipeline.syncOperations.addHandler(BigHelloFilter()) }
                    if let context { try channel.pipeline.syncOperations.addHandler(NIOSSLServerHandler(context: context)) }
                    let wire = Wire()
                    wire.staysOpen = staysOpen
                    let number = self.state.with { $0.connections += 1; $0.wires.append(wire); return $0.connections }
                    wire.onBytes = make(wire, number)
                    try channel.pipeline.syncOperations.addHandler(wire)
                    if let greeting { channel.eventLoop.execute { wire.send(greeting) } }
                }
            }
            .bind(host: host, port: 0).get()
        channel.with { $0 = bound }
    }

    func stop() async { let bound = channel.with { $0 }; try? await bound?.close() }
}

func ok(_ body: String, _ headers: String = "") -> String { "HTTP/1.1 200 OK\r\nContent-Length: \(body.utf8.count)\r\n\(headers)\r\n\(body)" }

// MARK: Engine

let testSource = Source(id: "app:test", name: "Test", kind: .browser)

final class Harness: Sendable {
    let engine: ProxyEngine
    let events = Locked<[EngineEvent]>([])
    var port: Int { engine.port! }

    init(rules: [CookieRule] = [], options: EngineOptions = .init(), configure: (inout Settings) -> Void = { _ in },
         resolver: @escaping SourceResolver = { _ in testSource }) async throws {
        var settings = Settings()
        settings.port = 0
        configure(&settings)
        var options = options
        options.extraRootsDER = [serverCA.certificateDER]
        let events = events
        engine = ProxyEngine(ca: proxyCA, settings: settings, rules: rules, resolver: resolver, options: options) { event in events.with { $0.append(event) } }
        try await engine.start()
    }

    func client() async throws -> TestClient { try await TestClient.connect(port) }

    /// Client inside a decrypted tunnel.
    func secureClient(_ host: String, _ port: Int, name: String?, extra: String = "") async throws -> TestClient {
        let client = try await client()
        try await client.openTunnel("\(host):\(port)", extra: extra)
        try await client.startTLS(name)
        return client
    }

    /// The only row, once it is finished and its source is known.
    func row(_ index: Int = 0, done: Bool = true) async throws -> ExchangeDetail {
        try await eventually("row \(index)") {
            let rows = engine.exchanges()
            guard rows.count > index, !done || (rows[index].state != .pending && rows[index].source != .unknown) else { return nil }
            return engine.detail(rows[index].id)
        }
    }

    func get(_ url: String, _ headers: String = "") async throws -> Reply {
        let client = try await client()
        client.send("GET \(url) HTTP/1.1\r\nHost: x\r\n\(headers)\r\n")
        return try await client.reply()
    }
}
