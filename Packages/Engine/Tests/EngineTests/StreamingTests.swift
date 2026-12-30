import Core
import Foundation
import NIOCore
import Testing
@testable import Engine

@Suite(.serialized) struct StreamingTests {
    @Test(arguments: [false, true]) func eventsArriveBeforeTheResponseEnds(secure: Bool) async throws {
        let server = try await TestServer.http(tls: secure ? "localhost" : nil) { wire, _ in
            wire.send("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\nb\r\ndata: one\n\n\r\n")
        }
        var options = EngineOptions()
        options.halfClosedIdle = .milliseconds(300)
        let harness = try await Harness(options: options)
        let client = secure ? try await harness.secureClient("localhost", server.port, name: "localhost") : try await harness.client()
        client.send("GET \(secure ? "" : "http://127.0.0.1:\(server.port)")/ HTTP/1.1\r\nHost: localhost\r\n\r\n")
        _ = try await client.read(until: "data: one")
        let row = try await harness.row(done: false)
        #expect(row.summary.state == .pending)
        #expect(row.responseBody?.data == Data("data: one\n\n".utf8))
        // Leaving ends the server's side too.
        client.wire.close()
        #expect(try await harness.row().summary.state == .aborted)
        try await eventually("upstream to close") { server.wires[0].channel.isActive ? nil : true }
    }

    @Test func bigDownloadIsNotBuffered() async throws {
        let total = 400 * 1024 * 1024
        let sent = Locked(0), mostInFlight = Locked(0), client = Locked<TestClient?>(nil)
        let server = try await TestServer.http { wire, _ in
            wire.send("HTTP/1.1 200 OK\r\nContent-Length: \(total)\r\n\r\n")
            let block = ByteBuffer(repeating: 65, count: 256 * 1024)
            @Sendable func next() {
                let arrived = client.with { $0 }?.wire.state.with { $0.total } ?? 0
                let done = sent.with { sent in
                    sent += block.readableBytes
                    mostInFlight.with { $0 = max($0, sent - arrived) }
                    return sent >= total
                }
                wire.channel.writeAndFlush(block).whenSuccess { if !done { next() } }
            }
            next()
        }
        let harness = try await Harness()
        let reader = try await harness.client()
        client.with { $0 = reader }
        reader.wire.discards = true
        // Not reading at all: the server has to stall.
        try await reader.wire.channel.setOption(.autoRead, value: false).get()
        reader.send("GET http://127.0.0.1:\(server.port)/ HTTP/1.1\r\nHost: x\r\n\r\n")
        try await Task.sleep(for: .milliseconds(700))
        #expect(sent.with { $0 } < 40 * 1024 * 1024, "server was not slowed down")
        try await reader.wire.channel.setOption(.autoRead, value: true).get()
        reader.wire.channel.read()
        try await eventually("the download", timeout: 60) { reader.wire.state.with { $0.total } > total ? true : nil }
        #expect(mostInFlight.with { $0 } < 40 * 1024 * 1024, "bytes piled up on the way")
        let row = try await harness.row()
        #expect(row.summary.responseSize == total)
        #expect(row.responseBody?.data.count == 5 * 1024 * 1024)
        #expect(row.responseBody?.truncated == true)
    }

    @Test func bigUploadSlowsTheClientDown() async throws {
        let total = 200 * 1024 * 1024
        let received = Locked(0), sent = Locked(0)
        let server = try await TestServer.raw { wire, bytes in
            if received.with({ $0 += bytes.readableBytes; return $0 }) >= total { wire.send(ok("stored")) }
        }
        let harness = try await Harness()
        let client = try await harness.client()
        client.send("POST http://127.0.0.1:\(server.port)/ HTTP/1.1\r\nHost: x\r\nContent-Length: \(total)\r\n\r\n")
        let wire = try await eventually("upstream connection") { server.wires.first?.channel == nil ? nil : server.wires.first }
        try await wire.channel.setOption(.autoRead, value: false).get()
        let block = ByteBuffer(repeating: 66, count: 256 * 1024)
        @Sendable func next() {
            let done = sent.with { $0 += block.readableBytes; return $0 >= total }
            client.wire.channel.writeAndFlush(block).whenSuccess { if !done { next() } }
        }
        next()
        try await Task.sleep(for: .milliseconds(500))
        #expect(sent.with { $0 } < 40 * 1024 * 1024, "client was not slowed down")
        try await wire.channel.setOption(.autoRead, value: true).get()
        wire.channel.read()
        #expect(try await client.reply(timeout: 60).text == "stored")
        #expect(try await harness.row().summary.requestSize == total)
    }
}
