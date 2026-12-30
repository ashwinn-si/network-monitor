import Core
import Foundation
import NIOCore
import NIOSSL
import Testing
@testable import Engine

/// A masked client frame.
func frame(_ text: [UInt8], opcode: UInt8 = 1, final: Bool = true, compressed: Bool = false) -> [UInt8] {
    let mask: [UInt8] = [1, 2, 3, 4]
    var bytes: [UInt8] = [(final ? 0x80 : 0) | (compressed ? 0x40 : 0) | opcode]
    if text.count < 126 { bytes.append(0x80 | UInt8(text.count)) } else { bytes += [0x80 | 126, UInt8(text.count >> 8), UInt8(text.count & 0xFF)] }
    return bytes + mask + text.enumerated().map { $1 ^ mask[$0 & 3] }
}

@Suite struct TunnelTests {
    private static let accept: TestServer.Responder = { wire, _ in
        wire.send("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: x\r\nSet-Cookie: ws=1\r\n\r\n")
    }

    @Test(arguments: [false, true]) func webSocket(secure: Bool) async throws {
        let server = try await TestServer.http(tls: secure ? "localhost" : nil, Self.accept)
        let harness = try await Harness()
        let client = secure ? try await harness.secureClient("localhost", server.port, name: "localhost") : try await harness.client()
        // The first frame does not wait for the 101.
        client.wire.send(Array("GET \(secure ? "" : "http://localhost:\(server.port)")/chat HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive, Upgrade\r\nUpgrade: websocket\r\nx-network-monitor-tab: i-7\r\n\r\n".utf8)
            + frame(Array("hello".utf8)))
        #expect(try await client.reply().status == 101)
        client.wire.send(frame(Array("par".utf8), final: false) + frame([], opcode: 9) + frame(Array("ts".utf8), opcode: 0) + frame([1, 2], opcode: 2))
        let row = try await eventually("six messages") { () -> ExchangeDetail? in
            guard let id = harness.engine.exchanges().first?.id, let detail = harness.engine.detail(id), detail.messages.count == 6 else { return nil }
            return detail
        }
        #expect(row.summary.scheme == (secure ? "wss" : "ws"))
        #expect(row.summary.type == .websocket)
        #expect(row.summary.status == 101)
        #expect(row.summary.state == .pending)
        #expect(row.summary.tabID == "i-7")
        let sent = row.messages.filter { $0.direction == .sent }
        #expect(sent.map(\.body.data) == [Data("hello".utf8), Data("parts".utf8), Data([1, 2])])
        #expect(sent.map(\.isText) == [true, true, false])
        #expect(try !server.last.head.fields.contains(TabProtocol.header))
        #expect(try server.last.head.fields.first("Connection") == "keep-alive, Upgrade")
        client.wire.close()
        #expect(try await harness.row().summary.state == .complete)
    }

    @Test func compressedWebSocketMessages() throws {
        // "Hello" twice with context takeover, from RFC 7692 7.2.3.2.
        var observer = WebSocketObserver(deflate: true, keepsContext: true, keep: 1000)
        let first = frame([0xF2, 0x48, 0xCD, 0xC9, 0xC9, 0x07, 0x00], compressed: true)
        let second = frame([0xF2, 0x00, 0x11, 0x00, 0x00], compressed: true)
        var texts: [String] = []
        for byte in first + second { texts += observer.push(ByteBuffer(bytes: [byte])).map { String(decoding: $0.body.data, as: UTF8.self) } }
        #expect(texts == ["Hello", "Hello"])
    }

    @Test func unknownProtocolIsRelayed() async throws {
        let server = try await TestServer.raw { wire, bytes in wire.send(bytes) }
        let harness = try await Harness()
        let client = try await harness.client()
        try await client.openTunnel("127.0.0.1:\(server.port)")
        client.wire.send([0, 1, 2, 3])
        try await eventually("echo") { client.wire.state.with { $0.bytes.readableBytes } >= 4 ? true : nil }
        let row = try await harness.row(done: false)
        #expect(row.summary.method == "CONNECT")
        #expect(row.summary.status == 200)
        // Half-close travels through and back.
        client.wire.endOutput()
        try await eventually("server to see the end") { server.wires[0].channel.isActive ? nil : true }
        try await client.waitForEnd()
        let done = try await harness.row()
        #expect(done.summary.state == .complete)
        #expect(done.summary.requestSize == 4 && done.summary.responseSize == 4)
    }

    @Test func lastBytesArriveAlthoughTheClientLeftWhileConnecting() async throws {
        let received = Locked(ByteBuffer())
        let server = try await TestServer.raw { _, bytes in received.with { _ = $0.writeImmutableBuffer(bytes) } }
        var options = EngineOptions()
        options.lookup = { _ in
            Thread.sleep(forTimeInterval: 0.6)
            return [try SocketAddress(ipAddress: "127.0.0.1", port: 0)]
        }
        let harness = try await Harness(options: options)
        let client = try await harness.client()
        try await client.openTunnel("slow.test:\(server.port)")
        client.wire.send([0, 1, 2, 3])
        client.wire.endOutput()
        try await Task.sleep(for: .milliseconds(150))
        client.wire.reset()
        try await Task.sleep(for: .milliseconds(100))
        #expect(server.connections == 0, "still looking up")
        try await eventually("the bytes") { received.with { $0.readableBytes } == 4 ? true : nil }
        try await eventually("the end") { server.wires[0].ended ? true : nil }
    }

    @Test func abandonedServerConnectionIsClosed() async throws {
        let server = try await TestServer.raw(staysOpen: true) { wire, bytes in wire.send(bytes) }
        var options = EngineOptions()
        options.halfClosedIdle = .milliseconds(400)
        let harness = try await Harness(options: options)
        let client = try await harness.client()
        try await client.openTunnel("127.0.0.1:\(server.port)")
        client.wire.send([0, 1])
        try await eventually("echo") { client.wire.state.with { $0.bytes.readableBytes } == 2 ? true : nil }
        client.wire.endOutput()
        try await eventually("half-close at the server") { server.wires[0].ended ? true : nil }
        client.wire.reset()
        #expect(server.wires[0].channel.isActive)
        // Writing to a socket the proxy really closed fails; a leaked one would swallow it for ever.
        try await eventually("the proxy to let go") {
            server.wires[0].send([9])
            return server.wires[0].channel.isActive ? nil : true
        }
    }

    @Test func serverMaySpeakFirst() async throws {
        let server = try await TestServer.raw(greeting: "220 mail ready\r\n") { wire, bytes in wire.send(bytes) }
        let harness = try await Harness()
        let client = try await harness.client()
        try await client.openTunnel("127.0.0.1:\(server.port)")
        _ = try await client.read(until: "220 mail ready")
        client.send("EHLO x\r\n")
        _ = try await client.read(until: "EHLO x")
    }

    @Test func slowClientIsStillDecrypted() async throws {
        let server = try await TestServer.http(tls: "localhost") { wire, _ in wire.send(ok("ok")) }
        let harness = try await Harness()
        let client = try await harness.client()
        try await client.openTunnel("localhost:\(server.port)")
        try await Task.sleep(for: .milliseconds(500))
        #expect(harness.engine.exchanges().isEmpty)
        try await client.startTLS("localhost")
        client.send("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
        #expect(try await client.reply().text == "ok")
    }

    @Test func plainHTTPInsideATunnel() async throws {
        let server = try await TestServer.http { wire, _ in wire.send(ok("plain")) }
        let harness = try await Harness()
        let client = try await harness.client()
        // Sent together with the CONNECT, without waiting.
        client.send("CONNECT 127.0.0.1:\(server.port) HTTP/1.1\r\n\r\nGET /a HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        _ = try await client.read(until: "plain")
        #expect(try await harness.row().summary.url == "http://127.0.0.1:\(server.port)/a")
    }

    @Test(arguments: [true, false]) func passthroughIsNotDecrypted(byName: Bool) async throws {
        let server = try await TestServer.http(tls: "localhost") { wire, _ in wire.send(ok("private")) }
        let harness = try await Harness(configure: { $0.passthroughHosts = ["*.localhost"] })
        let client = try await harness.client()
        // With an IP address, only SNI reveals the host.
        try await client.openTunnel("\(byName ? "localhost" : "127.0.0.1"):\(server.port)")
        // Trusting only the server's own CA proves we see its certificate, not ours.
        try await client.startTLS("localhost", trusting: serverCA)
        client.send("GET /secret HTTP/1.1\r\nHost: localhost\r\n\r\n")
        #expect(try await client.reply().text == "private")
        client.wire.close()
        let row = try await harness.row()
        #expect(row.summary.method == "CONNECT")
        #expect(row.summary.host == "localhost")
        #expect(row.summary.scheme == "https")
        #expect(row.summary.state == .complete)
        #expect(row.responseBody == nil && (row.summary.responseSize ?? 0) > 100)
        #expect(harness.engine.exchanges().count == 1)
    }

    @Test func passthroughToUnreachableHost() async throws {
        let server = try await TestServer.http { _, _ in }
        let port = server.port
        await server.stop()
        let harness = try await Harness(configure: { $0.passthroughHosts = ["localhost"] })
        let client = try await harness.client()
        client.send("CONNECT localhost:\(port) HTTP/1.1\r\n\r\n")
        #expect(try await client.reply().status == 502)
        #expect(try await harness.row().summary.state == .failed)
    }

    @Test func untrustedProxyCertificateIsExplainedOnce() async throws {
        let harness = try await Harness()
        for _ in 1...3 {
            let client = try await harness.client()
            try await client.openTunnel("pinned.test:443")
            await #expect(throws: (any Error).self) { try await client.startTLS("pinned.test", trusting: nil) }
        }
        let row = try await eventually("three attempts") { harness.engine.exchanges().first { $0.error?.contains("3 attempts") == true } }
        #expect(row.state == .tlsFailed)
        #expect(row.host == "pinned.test")
        #expect(row.source == testSource)
        #expect(row.error?.contains("rejected the certificate") == true && row.error?.contains("passthrough") == true)
        #expect(harness.engine.exchanges().count == 1)
    }

    /// Chrome drops spare connections in the middle of the handshake.
    @Test func silentHangUpsOnlyCountWhenNothingElseWorks() async throws {
        let server = try await TestServer.http(tls: "localhost") { wire, _ in wire.send(ok("x")) }
        let harness = try await Harness()
        /// A genuine ClientHello, taken from a client whose server hangs up.
        func hello(_ name: String) async throws -> ByteBuffer {
            let bytes = Locked(ByteBuffer())
            let trap = try await TestServer.raw { wire, new in
                bytes.with { _ = $0.writeImmutableBuffer(new) }
                wire.close()
            }
            try? await TestClient.connect(trap.port).startTLS(name)
            return bytes.with { $0 }
        }
        func hangUp(_ host: String, reset: Bool = false) async throws {
            let client = try await harness.client()
            try await client.openTunnel("\(host):\(server.port)")
            let greeting = try await hello(host)
            client.wire.send(greeting)
            try await eventually("the proxy's certificate") { client.wire.state.with { $0.bytes.readableBytes } > 500 ? true : nil }
            if reset { client.wire.reset() } else { client.wire.close() }
        }
        _ = try await harness.secureClient("localhost", server.port, name: "localhost")
        for reset in [false, true, false] { try await hangUp("localhost", reset: reset) }
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.engine.exchanges().isEmpty)
        // An app that never gets further shows up from the second time on.
        try await hangUp("silent.test")
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.engine.exchanges().isEmpty)
        try await hangUp("silent.test", reset: true)
        let row = try await harness.row().summary
        #expect(row.host == "silent.test" && row.state == .tlsFailed && row.error?.contains("(2 attempts)") == true, "\(row)")
    }

    @Test func hangUpsAreRememberedPerHostAndSource() {
        let store = CaptureStore(maxExchanges: 10, limits: .init(), tabReportTimeout: 30) { _ in }
        let other = Source(id: "app:other", name: "Other", kind: .app)
        func fail(_ host: String, _ source: Source = testSource, silent: Bool = true) {
            store.tlsFailure(host: host, port: 443, source: source, reason: "why", silent: silent)
        }
        fail("a.test"); fail("a.test", other); fail("b.test")
        #expect(store.exchanges().isEmpty)
        fail("a.test") // A pinning app that closes silently keeps trying.
        #expect(store.exchanges().map(\.error) == ["why (2 attempts)"])
        fail("a.test")
        #expect(store.exchanges().map(\.error) == ["why (3 attempts)"])
        // It does work, so the guess was wrong.
        store.tlsSucceeded(host: "a.test", source: testSource)
        fail("a.test"); fail("a.test")
        #expect(store.exchanges().isEmpty)
        // An alert is never a guess: recorded at once, and it stays.
        fail("a.test", silent: false)
        store.tlsSucceeded(host: "a.test", source: testSource)
        #expect(store.exchanges().map(\.error) == ["why"])
        fail("a.test", other)
        #expect(store.exchanges().count == 2, "the other app has its own count")
    }

    @Test func hangingUpDuringTheHandshake() async throws {
        let harness = try await Harness()
        // Leaving before any TLS is normal for browsers and not worth a row.
        let early = try await harness.client()
        try await early.openTunnel("a.test:443")
        early.wire.close()
        let client = try await harness.client()
        try await client.openTunnel("b.test:443")
        client.wire.send([0x16, 3, 1, 0, 5, 1, 0, 0, 1, 0]) // A tiny, broken ClientHello.
        try await client.waitForEnd()
        let row = try await harness.row()
        #expect(row.summary.host == "b.test")
        #expect(row.summary.state == .tlsFailed)
    }

    @Test func invalidServerCertificates() async throws {
        let otherCA = try CertificateAuthority.loadOrCreate(in: temporaryFolder())
        let untrusted = try await TestServer.http(tls: "localhost", ca: otherCA) { wire, _ in wire.send(ok("never")) }
        let wrongName = try await TestServer.http(tls: "other.example") { wire, _ in wire.send(ok("never")) }
        let harness = try await Harness()
        for server in [untrusted, wrongName] {
            let client = try await harness.secureClient("localhost", server.port, name: "localhost")
            client.send("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
            let reply = try await client.reply()
            #expect(reply.status == 502)
            #expect(reply.text.contains("certificate"))
            #expect(server.requests.isEmpty)
        }
        for index in 0...1 {
            let row = try await harness.row(index)
            #expect(row.summary.state == .failed)
            #expect(row.summary.error?.contains("Invalid server certificate") == true, "\(row.summary.error ?? "")")
        }
    }

    @Test func serversThatCannotHandleABigGreeting() async throws {
        let server = try await TestServer.http(tls: "localhost", refusesBigHello: true) { wire, _ in wire.send(ok("small")) }
        let harness = try await Harness()
        for connections in [2, 3] { // One failed try, remembered for the next time.
            let client = try await harness.secureClient("localhost", server.port, name: "localhost")
            client.send("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
            #expect(try await client.reply().text == "small")
            #expect(server.connections == connections)
        }
        // Falling back never relaxes certificate checks.
        let wrong = try await TestServer.http(tls: "other.example", refusesBigHello: true) { wire, _ in wire.send(ok("never")) }
        let client = try await Harness().secureClient("localhost", wrong.port, name: "localhost")
        client.send("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
        #expect(try await client.reply().text.contains("certificate"))
        #expect(wrong.requests.isEmpty)
    }

    @Test func ipAddressWithoutSNI() async throws {
        let server = try await TestServer.http(tls: "127.0.0.1") { wire, _ in wire.send(ok("by address")) }
        let harness = try await Harness()
        let client = try await harness.secureClient("127.0.0.1", server.port, name: nil)
        client.send("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        #expect(try await client.reply().text == "by address")
    }

    @Test func http2OnlyAppIsExplained() async throws {
        let harness = try await Harness()
        let client = try await harness.secureClient("grpc.test", 443, name: "grpc.test")
        client.send("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
        #expect(try await harness.row().summary.error?.contains("HTTP/2") == true)
    }
}
