import Core
import Foundation
import NIOCore
import Testing
@testable import Engine

@Suite struct HostileTests {
    @Test func malformedRequestsAreRefused() async throws {
        let server = try await TestServer.http { wire, _ in wire.send(ok("x")) }
        let harness = try await Harness()
        let base = "http://127.0.0.1:\(server.port)/"
        let cases = [
            "GARBAGE\r\n\r\n", "GET\r\n\r\n", "GET \(base)\r\n\r\n", "GET \(base) HTTP/3.0\r\n\r\n", "GET  HTTP/1.1\r\n\r\n", "G<T \(base) HTTP/1.1\r\n\r\n",
            "GET \(base) HTTP/1.1\r\nNo colon\r\n\r\n", "GET \(base) HTTP/1.1\r\nName : x\r\n\r\n", "GET \(base) HTTP/1.1\r\n: x\r\n\r\n", "GET \(base) HTTP/1.1\r\nA: \0\r\n\r\n",
            "POST \(base) HTTP/1.1\r\nContent-Length: -1\r\n\r\n", "POST \(base) HTTP/1.1\r\nContent-Length: 1\r\nContent-Length: 2\r\n\r\n",
            "POST \(base) HTTP/1.1\r\nContent-Length: 99999999999999999999999\r\n\r\n", "POST \(base) HTTP/1.1\r\nTransfer-Encoding: gzip\r\n\r\n",
            "GET ftp://x/ HTTP/1.1\r\n\r\n", "GET http:// HTTP/1.1\r\n\r\n", "GET http://a:99999/ HTTP/1.1\r\n\r\n", "GET http://[::1/ HTTP/1.1\r\n\r\n",
            "CONNECT HTTP/1.1\r\n\r\n", "CONNECT :443 HTTP/1.1\r\n\r\n", "CONNECT a/b:443 HTTP/1.1\r\n\r\n", "CONNECT a:0 HTTP/1.1\r\n\r\n",
        ]
        for text in cases {
            let client = try await harness.client()
            client.send(text)
            let status = try await client.reply().status
            #expect([400, 505].contains(status), "\(text.debugDescription) gave \(status)")
        }
        #expect(server.requests.isEmpty)
        let big = try await harness.client()
        big.send("GET \(base) HTTP/1.1\r\nA: " + String(repeating: "a", count: 300_000))
        #expect(try await big.reply().status == 431)
    }

    @Test func lengthAndChunkedTogetherCannotSmuggle() async throws {
        let server = try await TestServer.http { wire, _ in wire.send(ok("x")) }
        let harness = try await Harness()
        let client = try await harness.client()
        client.send("POST http://127.0.0.1:\(server.port)/ HTTP/1.1\r\nHost: x\r\nContent-Length: 30\r\nTransfer-Encoding: chunked\r\n\r\n1\r\na\r\n0\r\n\r\n")
        #expect(try await client.reply().status == 200)
        #expect(try !server.last.head.fields.contains("Content-Length"))
        #expect(try server.last.body == Data("a".utf8))
    }

    @Test func brokenServersBecomeErrors() async throws {
        let harness = try await Harness()
        for text in ["", "nonsense\r\n\r\n", "HTTP/1.1 abc\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: x\r\n\r\n", "HTTP/1.1 101 Switch\r\n\r\n", "SSH-2.0-x\r\n"] {
            let server = try await TestServer.http { wire, _ in wire.send(text); wire.endOutput() }
            #expect(try await harness.get("http://127.0.0.1:\(server.port)/").status == 502, "\(text.debugDescription)")
        }
        let server = try await TestServer.http { wire, _ in wire.send("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\nzz\r\n") }
        await #expect(throws: (any Error).self) { try await harness.get("http://127.0.0.1:\(server.port)/") }
        #expect(harness.engine.exchanges().allSatisfy { $0.state == .failed && $0.error != nil })
    }

    /// Splits must not matter: every message is fed one byte at a time.
    @Test func parserAcceptsAnySplit() throws {
        let message = "\r\nPOST /a HTTP/1.1\r\nHost: b\r\nX: 1\r\n 2\r\nTransfer-Encoding: chunked\r\n\r\n3\r\nabc\r\n0\r\nT: 1\r\n\r\nGET /b HTTP/1.1\r\n\r\n"
        var parser = HTTPParser(.request)
        var body = "", heads: [RequestHead] = [], ends: [HTTPFields] = []
        for byte in message.utf8 {
            parser.feed(ByteBuffer(bytes: [byte]))
            while let event = try parser.next() {
                switch event {
                case .request(let head, _): heads.append(head)
                case .body(let bytes): body += String(buffer: bytes)
                case .end(let trailers): ends.append(trailers)
                case .response: break
                }
            }
        }
        #expect(heads.map(\.target) == ["/a", "/b"] && heads[0].fields.first("X") == "1 2")
        #expect(body == "abc" && ends == [HTTPFields([("T", "1")]), HTTPFields()])
    }

    @Test func randomInputNeverCrashes() async throws {
        var random = SystemRandomNumberGenerator()
        let seeds = ["GET http://h/ HTTP/1.1\r\nHost: h\r\nContent-Length: 5\r\n\r\nhello", "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n"]
        for round in 0..<20_000 {
            var bytes = Array(seeds[round % 2].utf8)
            for _ in 0..<Int.random(in: 1...6, using: &random) { bytes[Int.random(in: 0..<bytes.count, using: &random)] = UInt8.random(in: 0...255, using: &random) }
            for role in [HTTPParser.Role.request, .response] {
                var parser = HTTPParser(role)
                parser.feed(ByteBuffer(bytes: bytes))
                do { while try parser.next() != nil {}; _ = try parser.finish() } catch {}
            }
            var hello = ByteBuffer(bytes: [0x16, 3, 1, 0, 60, 1, 0, 0, 56])
            hello.writeBytes((0..<56).map { _ in UInt8.random(in: 0...3, using: &random) })
            _ = FirstBytes.inspect(hello)
            var observer = WebSocketObserver(deflate: round % 2 == 0, keepsContext: true, keep: 100)
            _ = observer.push(ByteBuffer(bytes: bytes.map { $0 & UInt8.random(in: 0...255, using: &random) }))
            _ = SetCookie(WireText.decode(bytes))
            _ = CookieDate.parse(WireText.decode(bytes))
        }
        var huge = WebSocketObserver(deflate: false, keepsContext: true, keep: 100)
        #expect(huge.push(ByteBuffer(bytes: [0x82, 127, 255, 255, 255, 255, 255, 255, 255, 255, 1, 2])).isEmpty)
    }

    @Test func abruptDisconnects() async throws {
        let server = try await TestServer.http(tls: "localhost") { wire, request in
            if request.head.target == "/reset" { wire.send("HTTP/1.1 200 OK\r\nContent-Length: 9\r\n\r\nab"); wire.reset() } else { wire.send(ok("x")) }
        }
        let plain = try await TestServer.http { wire, _ in wire.reset() }
        let harness = try await Harness()
        let steps = ["", "CONN", "CONNECT localhost:\(server.port) HTTP/1.1\r\n\r\n", "CONNECT localhost:\(server.port) HTTP/1.1\r\n\r\n\u{16}\u{3}\u{1}\u{2}\u{0}\u{1}",
                     "GET http://localhost:\(plain.port)/ HTTP/1.1\r\nHost: x\r\n\r\n", "POST http://localhost:\(plain.port)/ HTTP/1.1\r\nHost: x\r\nContent-Length: 100\r\n\r\nabc"]
        try await withThrowingTaskGroup(of: Void.self) { group in
            for round in 0..<120 {
                group.addTask {
                    let client = try await harness.client()
                    client.send(steps[round % steps.count])
                    if round % 3 == 0 { try await Task.sleep(for: .milliseconds(Int64.random(in: 0...20))) }
                    if round % 2 == 0 { client.wire.reset() } else { client.wire.close() }
                }
            }
            try await group.waitForAll()
        }
        for _ in 1...5 {
            let client = try await harness.secureClient("localhost", server.port, name: "localhost")
            client.send("GET /reset HTTP/1.1\r\nHost: localhost\r\n\r\n")
            await #expect(throws: (any Error).self) { try await client.reply() }
        }
        let client = try await harness.secureClient("localhost", server.port, name: "localhost")
        client.send("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
        #expect(try await client.reply().text == "x")
        try await eventually("no row left pending") { harness.engine.exchanges().contains { $0.state == .pending } ? nil : true }
    }
}
