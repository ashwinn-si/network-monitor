import Core
import Foundation
import NIOCore
import Testing
@testable import Engine

@Suite struct HTTPTests {
    @Test func plainRequestIsForwardedFaithfully() async throws {
        let server = try await TestServer.http { wire, _ in
            wire.send("HTTP/1.1 201 Très Bien\r\nX-b: 1\r\nx-A: 2\r\nX-b: 3\r\nContent-Length: 2\r\nKeep-Alive: timeout=5\r\n\r\nhi")
        }
        let harness = try await Harness()
        let client = try await harness.client()
        // 0xE9 is é in Latin-1 and not valid UTF-8.
        let head = "POST http://user:pw@127.0.0.1:\(server.port)/p?q=1#frag HTTP/1.1\r\nHost: wrong\r\nzeta: 1\r\nAlpha: 2\r\nzeta: 3\r\nX-Raw: caf"
        client.wire.send(Array(head.utf8) + [0xE9] + Array("\r\nProxy-Connection: keep-alive\r\nProxy-Authorization: secret\r\nTE: trailers\r\nConnection: keep-alive, X-Hop\r\nX-Hop: 1\r\nContent-Length: 4\r\n\r\nbody".utf8))
        let reply = try await client.reply()
        #expect(reply.status == 201)
        #expect(reply.text == "hi")
        #expect(reply.fields.list.prefix(3).map(\.name) == ["X-b", "x-A", "X-b"])
        #expect(!reply.fields.contains("Keep-Alive"))

        let got = try server.last
        #expect(got.head.target == "/p?q=1")
        #expect(got.body == Data("body".utf8))
        #expect(got.head.fields == HTTPFields([("Host", "127.0.0.1:\(server.port)"), ("zeta", "1"), ("Alpha", "2"), ("zeta", "3"),
                                               ("X-Raw", "caf\u{E9}"), ("Connection", "keep-alive"), ("Content-Length", "4")]))
        let row = try await harness.row()
        #expect(row.summary.state == .complete)
        #expect(row.summary.method == "POST")
        #expect(row.summary.path == "/p?q=1")
        #expect(row.summary.source == testSource)
        #expect(row.requestBody?.data == Data("body".utf8))
        #expect(row.responseBody?.data == Data("hi".utf8))
        #expect(row.requestHeaders.contains(Header("X-Raw", "café")))
        #expect(row.summary.duration != nil && row.firstByte != nil && row.requestSent != nil)
    }

    @Test func httpsIsDecryptedWithKeepAlive() async throws {
        let server = try await TestServer.http(tls: "localhost") { wire, request in wire.send(ok(request.head.target)) }
        let harness = try await Harness()
        let client = try await harness.secureClient("localhost", server.port, name: "localhost")
        for index in 1...3 {
            client.send("GET /\(index) HTTP/1.1\r\nHost: localhost\r\n\r\n")
            #expect(try await client.reply().text == "/\(index)")
        }
        #expect(server.connections == 1)
        let row = try await harness.row(2)
        #expect(row.summary.url == "https://localhost:\(server.port)/3")
        #expect(row.responseBody?.data == Data("/3".utf8))
    }

    @Test func clientsOfferingHTTP2GetHTTP1() async throws {
        let server = try await TestServer.http(tls: "localhost") { wire, _ in wire.send(ok("one")) }
        let harness = try await Harness()
        let client = try await harness.client()
        try await client.openTunnel("localhost:\(server.port)")
        try await client.startTLS("localhost", alpn: ["h2", "http/1.1"])
        client.send("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
        #expect(try await client.reply().text == "one")
    }

    @Test func pipelinedRequestsAreAnsweredInOrder() async throws {
        let server = try await TestServer.http { wire, request in
            let delay = request.head.target == "/1" ? 60 : 0
            wire.channel.eventLoop.scheduleTask(in: .milliseconds(Int64(delay))) { wire.send(ok(request.head.target)) }
        }
        let harness = try await Harness()
        let client = try await harness.client()
        let base = "http://127.0.0.1:\(server.port)"
        client.send((1...4).map { "GET \(base)/\($0) HTTP/1.1\r\nHost: x\r\n\r\n" }.joined())
        for index in 1...4 { #expect(try await client.reply().text == "/\(index)") }
    }

    @Test func responsesWithoutBody() async throws {
        let server = try await TestServer.http { wire, request in
            switch request.head.target {
            case "/head": wire.send("HTTP/1.1 200 OK\r\nContent-Length: 999\r\n\r\n")
            case "/204": wire.send("HTTP/1.1 204 No Content\r\n\r\n")
            case "/304": wire.send("HTTP/1.1 304 Not Modified\r\nContent-Length: 10\r\nETag: a\r\n\r\n")
            default: wire.send(ok("end"))
            }
        }
        let harness = try await Harness()
        let client = try await harness.client()
        let base = "http://127.0.0.1:\(server.port)"
        for (method, path, status) in [("HEAD", "/head", 200), ("GET", "/204", 204), ("GET", "/304", 304), ("GET", "/end", 200)] {
            client.send("\(method) \(base)\(path) HTTP/1.1\r\nHost: x\r\n\r\n")
            let reply = try await client.reply(to: method)
            #expect(reply.status == status)
            if path == "/head" { #expect(reply.fields.first("Content-Length") == "999") }
        }
        #expect(server.connections == 1)
    }

    @Test func chunkedBodiesAndTrailers() async throws {
        let server = try await TestServer.http { wire, _ in
            wire.send("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTrailer: X-Sum\r\n\r\n3;ext=1\r\nabc\r\n2\r\nde\r\n0\r\nX-Sum: 9\r\n\r\n")
        }
        let harness = try await Harness()
        let client = try await harness.client()
        client.send("POST http://127.0.0.1:\(server.port)/ HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel")
        try await Task.sleep(for: .milliseconds(30))
        client.send("lo\r\n1\r\n!\r\n0\r\nX-T: 1\r\nX-Network-Monitor-Tab: a-1\r\n\r\n")
        let reply = try await client.reply()
        #expect(reply.text == "abcde")
        #expect(reply.trailers.first("X-Sum") == "9")
        let got = try server.last
        #expect(got.body == Data("hello!".utf8))
        #expect(got.trailers == HTTPFields([("X-T", "1")]))
    }

    @Test func expectContinue() async throws {
        let server = try await TestServer.raw { wire, bytes in
            let text = String(buffer: bytes)
            if text.contains("Expect: 100-continue") { wire.send("HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 103 Early Hints\r\nLink: x\r\n\r\n") }
            if text.contains("data") { wire.send(ok("done")) }
        }
        let harness = try await Harness()
        let client = try await harness.client()
        client.send("PUT http://127.0.0.1:\(server.port)/ HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 4\r\n\r\n")
        _ = try await client.read(until: "103 Early Hints")
        client.send("data")
        let reply = try await client.reply()
        #expect(reply.interim == [100, 103])
        #expect(reply.text == "done")
    }

    @Test func refusedExpectationEndsCleanly() async throws {
        let server = try await TestServer.raw { wire, _ in wire.send("HTTP/1.1 417 Expectation Failed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") }
        let harness = try await Harness()
        let client = try await harness.client()
        client.send("PUT http://127.0.0.1:\(server.port)/ HTTP/1.1\r\nHost: x\r\nExpect: 100-continue\r\nContent-Length: 4\r\n\r\n")
        #expect(try await client.reply().status == 417)
        try await client.waitForEnd()
    }

    @Test func oldClientGetsUnchunkedResponse() async throws {
        let server = try await TestServer.http { wire, _ in wire.send("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\n\r\n") }
        let harness = try await Harness()
        let client = try await harness.client()
        client.send("GET http://127.0.0.1:\(server.port)/ HTTP/1.0\r\n\r\n")
        let reply = try await client.reply()
        #expect(reply.text == "abc")
        #expect(!reply.fields.contains("Transfer-Encoding"))
        try await client.waitForEnd()
    }

    @Test func bodyEndedByClosing() async throws {
        let server = try await TestServer.http { wire, _ in wire.send("HTTP/1.0 200 OK\r\n\r\nuntil the end"); wire.close() }
        let harness = try await Harness()
        #expect(try await harness.get("http://127.0.0.1:\(server.port)/").text == "until the end")
        #expect(try await harness.row().summary.state == .complete)
    }

    @Test func cutOffResponseFails() async throws {
        let server = try await TestServer.http { wire, _ in wire.send("HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npartial"); wire.close() }
        let harness = try await Harness()
        await #expect(throws: (any Error).self) { try await harness.get("http://127.0.0.1:\(server.port)/") }
        let row = try await harness.row()
        #expect(row.summary.state == .failed)
        #expect(row.responseBody?.data == Data("partial".utf8))
    }

    @Test func deadKeepAliveConnectionIsReplaced() async throws {
        // The server closes after the second request arrives on a connection, without answering it.
        let server = try await TestServer.http { wire, request in
            if request.connection == 1, request.head.target == "/2" { wire.close() } else { wire.send(ok(request.head.target)) }
        }
        let harness = try await Harness()
        let client = try await harness.client()
        for path in ["/1", "/2"] {
            client.send("GET http://127.0.0.1:\(server.port)\(path) HTTP/1.1\r\nHost: x\r\n\r\n")
            #expect(try await client.reply().text == path)
        }
        #expect(server.connections == 2)
    }

    @Test func halfClosedClientStillGetsItsAnswer() async throws {
        let server = try await TestServer.http { wire, _ in
            wire.channel.eventLoop.scheduleTask(in: .milliseconds(80)) { wire.send(ok("late")) }
        }
        let harness = try await Harness()
        let client = try await harness.client()
        client.send("GET http://127.0.0.1:\(server.port)/ HTTP/1.1\r\nHost: x\r\n\r\n")
        client.wire.endOutput()
        #expect(try await client.reply().text == "late")
        try await client.waitForEnd()
    }

    @Test func ipv6AndHostSwitching() async throws {
        let six = try await TestServer.http(host: "::1") { wire, _ in wire.send(ok("six")) }
        let four = try await TestServer.http { wire, _ in wire.send(ok("four")) }
        let harness = try await Harness()
        let client = try await harness.client()
        client.send("GET http://[::1]:\(six.port)/ HTTP/1.1\r\nHost: x\r\n\r\n")
        #expect(try await client.reply().text == "six")
        #expect(try six.last.head.fields.first("Host") == "[::1]:\(six.port)")
        client.send("GET http://127.0.0.1:\(four.port)/ HTTP/1.1\r\nHost: x\r\n\r\n")
        #expect(try await client.reply().text == "four")
        #expect(try await harness.row().summary.url == "http://[::1]:\(six.port)/")
    }

    @Test func unreachableServer() async throws {
        let server = try await TestServer.http { _, _ in }
        let port = server.port
        await server.stop()
        let harness = try await Harness()
        let reply = try await harness.get("http://127.0.0.1:\(port)/")
        #expect(reply.status == 502)
        #expect(reply.text.contains("refused the connection"))
        let row = try await harness.row()
        #expect(row.summary.state == .failed)
        #expect(row.summary.error?.contains("refused") == true)
    }

    @Test func requestsToTheProxyItselfAreRefused() async throws {
        let harness = try await Harness()
        for host in ["127.0.0.1", "localhost", "0.0.0.0", "127.1"] {
            #expect(try await harness.get("http://\(host):\(harness.port)/").status == 508, "\(host)")
        }
        let tunnel = try await harness.client()
        tunnel.send("CONNECT localhost:\(harness.port) HTTP/1.1\r\n\r\n")
        #expect(try await tunnel.reply().status == 508)
        let direct = try await harness.client()
        direct.send("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        #expect(try await direct.reply().status == 400)
    }

    @Test func slowSourceDelaysAtMostTheCapOnce() async throws {
        let calls = Locked(0)
        let harness = try await Harness(resolver: { _ in
            calls.with { $0 += 1 }
            try? await Task.sleep(for: .milliseconds(900))
            return testSource
        })
        let server = try await TestServer.http { wire, _ in wire.send(ok("fast")) }
        func time(_ client: TestClient, _ target: String) async throws -> Double {
            let start = Date()
            client.send("GET \(target) HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\nCookie: a=1\r\n\r\n")
            _ = try await client.reply()
            return Date().timeIntervalSince(start)
        }
        let client = try await harness.client()
        let first = try await time(client, "http://127.0.0.1:\(server.port)/")
        #expect(first > 0.15 && first < 0.4)
        #expect(try await time(client, "http://127.0.0.1:\(server.port)/") < 0.1)
        #expect(harness.engine.exchanges().allSatisfy { $0.source == .unknown })
        // In a tunnel the CONNECT has done the waiting.
        let tunnel = try await harness.client()
        let start = Date()
        try await tunnel.openTunnel("127.0.0.1:\(server.port)")
        let opened = Date().timeIntervalSince(start)
        #expect(opened > 0.15 && opened < 0.4)
        #expect(try await time(tunnel, "/") < 0.1)
        #expect(try await harness.row(2).summary.source == testSource)
        #expect(calls.with { $0 } == 2)
        #expect(harness.engine.cookies().map(\.source) == [testSource])
    }

    /// The real lookup finds a program only while its socket is open.
    @Test func shortLivedProgramsAreIdentified() async throws {
        let gone = Locked(false)
        let harness = try await Harness(configure: { $0.passthroughHosts = ["localhost"] }, resolver: { _ in
            try? await Task.sleep(for: .milliseconds(60))
            return gone.with { $0 } ? .unknown : testSource
        })
        let server = try await TestServer.http { wire, _ in wire.send(ok("x")) }
        let raw = try await TestServer.raw { wire, bytes in wire.send(bytes) }
        func run(_ body: (TestClient) async throws -> Void) async throws {
            gone.with { $0 = false }
            let client = try await harness.client()
            try await body(client)
            gone.with { $0 = true }
            client.wire.reset()
            try await Task.sleep(for: .milliseconds(120))
        }
        try await run { client in
            client.send("GET http://127.0.0.1:\(server.port)/ HTTP/1.1\r\nHost: x\r\n\r\n")
            _ = try await client.reply()
        }
        for host in ["localhost", "127.0.0.1"] { // Passthrough, then an unknown protocol.
            try await run { client in
                try await client.openTunnel("\(host):\(raw.port)")
                client.wire.send([0, 1])
                try await eventually("echo") { client.wire.state.with { $0.bytes.readableBytes } == 2 ? true : nil }
            }
        }
        try await run { client in
            try await client.openTunnel("pinned.test:443")
            await #expect(throws: (any Error).self) { try await client.startTLS("pinned.test", trusting: nil) }
        }
        #expect(harness.engine.exchanges().map(\.source) == Array(repeating: testSource, count: 4))
        #expect(harness.engine.exchanges().last?.state == .tlsFailed)
    }

    @Test func otherDevicesDoNotWaitForTheirSource() async throws {
        guard let address = lanAddress() else { return } // No network: nothing to test with.
        let harness = try await Harness(configure: { $0.allowLAN = true }, resolver: { _ in
            try? await Task.sleep(for: .milliseconds(700))
            return testSource
        })
        let server = try await TestServer.http(host: address) { wire, _ in wire.send(ok("x")) }
        let phone = try await TestClient.connect(harness.port, host: address)
        let start = Date()
        try await phone.openTunnel("\(address):\(server.port)")
        phone.send("GET / HTTP/1.1\r\nHost: x\r\n\r\n")
        #expect(try await phone.reply().text == "x")
        #expect(Date().timeIntervalSince(start) < 0.15)
        #expect(try await harness.row().summary.source == testSource)
    }

    @Test func eagerAndHalfClosingTunnelClientsSurviveTheWait() async throws {
        let harness = try await Harness(resolver: { _ in
            try? await Task.sleep(for: .milliseconds(100))
            return testSource
        })
        let raw = try await TestServer.raw { wire, bytes in wire.send(bytes) }
        let client = try await harness.client()
        // Everything at once, without waiting for the 200.
        client.send("CONNECT 127.0.0.1:\(raw.port) HTTP/1.1\r\n\r\n\u{0}abc")
        client.wire.endOutput()
        #expect(try await client.read(until: "\r\n\r\n").hasPrefix("HTTP/1.1 200"))
        try await client.waitForEnd()
        try await eventually("the bytes") { raw.wires.first?.ended == true ? true : nil }
        #expect(try await harness.row().summary.requestSize == 4)
    }
}
