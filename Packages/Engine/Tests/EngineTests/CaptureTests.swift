import Compression
import Core
import Foundation
import NIOCore
import Testing
import zlib
@testable import Engine

func gzip(_ data: Data, bits: Int32 = 31) -> Data {
    var stream = z_stream()
    deflateInit2_(&stream, 6, Z_DEFLATED, bits, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
    defer { deflateEnd(&stream) }
    var output = Data(count: Int(deflateBound(&stream, uLong(data.count))))
    let capacity = output.count
    var input = data
    let count = input.withUnsafeMutableBytes { source in
        output.withUnsafeMutableBytes { target -> Int in
            stream.next_in = source.bindMemory(to: UInt8.self).baseAddress
            stream.avail_in = uInt(source.count)
            stream.next_out = target.bindMemory(to: UInt8.self).baseAddress
            stream.avail_out = uInt(capacity)
            deflate(&stream, Z_FINISH)
            return capacity - Int(stream.avail_out)
        }
    }
    return output.prefix(count)
}

@Suite struct CaptureTests {
    @Test func bodiesAreDecodedForDisplayOnly() async throws {
        let text = Data(String(repeating: "hello world ", count: 500).utf8)
        let brotli = try (text as NSData).withBrotli()
        let cases: [(String, Data, Data)] = [("gzip", gzip(text), text), ("deflate", gzip(text, bits: 15), text), ("deflate", gzip(text, bits: -15), text),
                                             ("br", brotli, text), ("gzip, br", try (gzip(text) as NSData).withBrotli(), text),
                                             ("zstd", Data([0x28, 0xB5, 0x2F, 0xFD, 1]), Data([0x28, 0xB5, 0x2F, 0xFD, 1])),
                                             ("gzip", Data("not gzip".utf8), Data("not gzip".utf8))]
        let harness = try await Harness()
        for (index, (encoding, wire, shown)) in cases.enumerated() {
            let server = try await TestServer.http { connection, _ in
                connection.send(Array("HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Encoding: \(encoding)\r\nContent-Length: \(wire.count)\r\n\r\n".utf8) + wire)
            }
            #expect(try await harness.get("http://127.0.0.1:\(server.port)/").body == wire, "wire bytes are untouched")
            let row = try await harness.row(index)
            #expect(row.responseBody?.data == shown, "\(encoding)")
            #expect(row.responseBody?.size == shown.count)
            #expect(row.summary.responseSize == wire.count)
        }
    }

    @Test func decompressionBombIsContained() throws {
        let bomb = gzip(Data(count: 200 * 1024 * 1024))
        let start = Date()
        let result = try #require(BodyDecoder.decode(bomb, encodings: ["gzip"], cut: false, keep: 1000))
        #expect(result.data.count == 1000 && result.truncated && result.size <= BodyDecoder.countLimit + 65536)
        #expect(Date().timeIntervalSince(start) < 3)
        #expect(BodyDecoder.decode(gzip(Data("abcdef".utf8)).dropLast(9), encodings: ["gzip"], cut: true, keep: 1000)?.truncated == true)
    }

    @Test func pauseKeepsTrafficAndRulesButRecordsNothing() async throws {
        let server = try await TestServer.http { wire, _ in wire.send(ok("x", "Set-Cookie: s=1\r\n")) }
        let harness = try await Harness(rules: [CookieRule(action: .block, domain: "localhost", name: "a")])
        harness.engine.setPaused(true)
        #expect(harness.engine.isPaused)
        #expect(try await harness.get("http://localhost:\(server.port)/", "Cookie: a=1; b=2\r\n").text == "x")
        #expect(try server.last.head.fields.first("Cookie") == "b=2")
        try await Task.sleep(for: .milliseconds(150))
        #expect(harness.engine.exchanges().isEmpty && harness.engine.cookies().isEmpty)
        #expect(harness.events.with { $0.isEmpty })
        harness.engine.setPaused(false)
        _ = try await harness.get("http://localhost:\(server.port)/")
        #expect(try await harness.row().summary.seq == 1)
    }

    @Test func oldestRowsAreEvicted() async throws {
        let server = try await TestServer.http { wire, request in wire.send(ok(request.head.target)) }
        let harness = try await Harness(configure: { $0.maxExchanges = 3 })
        for index in 1...5 { _ = try await harness.get("http://127.0.0.1:\(server.port)/\(index)") }
        #expect(harness.engine.exchanges().map(\.path) == ["/3", "/4", "/5"])
        try await eventually("removed event") {
            harness.events.with { $0.reduce(0) { if case .removed(let ids) = $1 { $0 + ids.count } else { $0 } } } == 2 ? true : nil
        }
        var settings = Settings()
        settings.port = 0
        settings.maxExchanges = 1
        try await harness.engine.apply(settings)
        #expect(harness.engine.exchanges().map(\.path) == ["/5"])
    }

    @Test func memoryBudgetEvictsToo() async throws {
        let server = try await TestServer.http { wire, _ in wire.send(ok(String(repeating: "x", count: 100_000))) }
        var options = EngineOptions()
        options.limits.body = 60_000
        options.limits.total = 200_000
        let harness = try await Harness(options: options)
        for _ in 1...6 { _ = try await harness.get("http://127.0.0.1:\(server.port)/") }
        let rows = harness.engine.exchanges()
        #expect((2...3).contains(rows.count) && rows.last?.seq == 6)
        let body = try #require(harness.engine.detail(rows.last!.id)?.responseBody)
        #expect(body.data.count == 60_000 && body.size == 100_000 && body.truncated)
    }

    @Test func eventsAreBatchedAndStartWithPending() async throws {
        let server = try await TestServer.http { wire, _ in
            wire.channel.eventLoop.scheduleTask(in: .milliseconds(400)) { wire.send(ok("x")) }
        }
        let harness = try await Harness()
        let client = try await harness.client()
        client.send("GET http://127.0.0.1:\(server.port)/ HTTP/1.1\r\nHost: x\r\n\r\n")
        let states = { harness.events.with { $0.compactMap { event -> ExchangeState? in if case .exchanges(let rows) = event { rows.first?.state } else { nil } } } }
        try await eventually("pending row", timeout: 0.35) { states() == [.pending] ? true : nil }
        _ = try await client.reply()
        try await eventually("complete row") { states().last == .complete ? true : nil }
        #expect(states().count <= 3)
        harness.engine.clear()
        #expect(harness.engine.exchanges().isEmpty)
        try await eventually("cleared") { harness.events.with { if case .cleared? = $0.last { true } else { false } } ? true : nil }
    }

    @Test func harExport() async throws {
        let server = try await TestServer.http { wire, request in
            if request.head.method == "POST" { wire.send(ok(#"{"a":1}"#, "Content-Type: application/json\r\nSet-Cookie: s=1; Max-Age=0; HttpOnly\r\nLocation: /n\r\n")) }
            else { wire.send(Array("HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nContent-Length: 3\r\n\r\n".utf8) + [0xFF, 0xD8, 0]) }
        }
        let harness = try await Harness()
        let client = try await harness.client()
        let form = "k=v+w&%C3%A9=2"
        client.send("POST http://127.0.0.1:\(server.port)/p?x=1&y HTTP/1.1\r\nHost: x\r\nCookie: c=d\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: \(form.utf8.count)\r\n\r\n\(form)")
        _ = try await client.reply()
        _ = try await harness.get("http://127.0.0.1:\(server.port)/i")
        let ids = [try await harness.row(0).id, try await harness.row(1).id]
        let root = try #require(try JSONSerialization.jsonObject(with: harness.engine.har(nil)) as? [String: Any])
        let log = try #require(root["log"] as? [String: Any])
        #expect(log["version"] as? String == "1.2" && log["creator"] != nil)
        let entries = try #require(log["entries"] as? [[String: Any]])
        #expect(entries.count == 2)
        for entry in entries {
            let request = try #require(entry["request"] as? [String: Any]), response = try #require(entry["response"] as? [String: Any])
            for key in ["method", "url", "httpVersion", "cookies", "headers", "queryString", "headersSize", "bodySize"] { #expect(request[key] != nil, "\(key)") }
            for key in ["status", "statusText", "httpVersion", "cookies", "headers", "content", "redirectURL", "headersSize", "bodySize"] { #expect(response[key] != nil, "\(key)") }
            let timings = try #require(entry["timings"] as? [String: Double])
            #expect(abs(timings.values.reduce(0, +) - (entry["time"] as? Double ?? -1)) < 0.001 && timings.values.allSatisfy { $0 >= 0 })
            #expect(entry["cache"] != nil && (entry["startedDateTime"] as? String)?.contains("T") == true)
        }
        let request = try #require(entries[0]["request"] as? [String: Any])
        #expect((request["queryString"] as? [[String: String]]) == [["name": "x", "value": "1"], ["name": "y", "value": ""]])
        let post = try #require(request["postData"] as? [String: Any])
        #expect((post["params"] as? [[String: String]]) == [["name": "k", "value": "v w"], ["name": "é", "value": "2"]])
        let image = try #require((entries[1]["response"] as? [String: Any])?["content"] as? [String: Any])
        #expect(image["encoding"] as? String == "base64" && image["text"] as? String == "/9gA")
        let one = try JSONSerialization.jsonObject(with: harness.engine.har([ids[1]])) as? [String: [String: Any]]
        #expect((one?["log"]?["entries"] as? [Any])?.count == 1)
    }
}

extension NSData {
    func withBrotli() throws -> Data {
        var output = Data(count: count + 1024)
        let size = output.withUnsafeMutableBytes { target in
            compression_encode_buffer(target.bindMemory(to: UInt8.self).baseAddress!, target.count, bytes.assumingMemoryBound(to: UInt8.self), count, nil, COMPRESSION_BROTLI)
        }
        guard size > 0 else { throw TestFailure("brotli") }
        return output.prefix(size)
    }
}
