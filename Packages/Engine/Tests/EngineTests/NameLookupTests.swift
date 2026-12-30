import Core
import Foundation
import NIOCore
import NIOPosix
import Testing
@testable import Engine

@Suite struct NameLookupTests {
    private static let home = try! SocketAddress(ipAddress: "127.0.0.1", port: 0)

    @Test func deadNamesDoNotDelayOthers() async throws {
        let server = try await TestServer.http { wire, _ in wire.send(ok("fast")) }
        var options = EngineOptions()
        options.lookupTimeout = .milliseconds(800)
        options.lookup = { host in
            if host.hasPrefix("dead") { Thread.sleep(forTimeInterval: 3) }
            return [Self.home]
        }
        let harness = try await Harness(options: options)
        // More dead names than there are event loops.
        var dead: [TestClient] = []
        for index in 0..<30 {
            let client = try await harness.client()
            client.send("GET http://dead\(index).test:\(server.port)/ HTTP/1.1\r\nHost: x\r\n\r\n")
            dead.append(client)
        }
        try await Task.sleep(for: .milliseconds(100))
        let start = Date()
        for index in 0..<12 { #expect(try await harness.get("http://fast\(index).test:\(server.port)/").text == "fast") }
        #expect(Date().timeIntervalSince(start) < 0.5)
        let reply = try await dead[0].reply()
        #expect(reply.status == 502 && reply.text.contains("took too long"))
    }

    @Test func waitingForAThreadIsNotATimeout() async throws {
        let running = Locked((now: 0, most: 0)), calls = Locked(0)
        let names = NameLookup({ _ in
            running.with { $0.now += 1; $0.most = max($0.most, $0.now) }
            calls.with { $0 += 1 }
            Thread.sleep(forTimeInterval: 0.2)
            running.with { $0.now -= 1 }
            return [Self.home]
        }, threads: 2, limit: .milliseconds(450))
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        // Six rounds of 0.2 s each: later ones wait longer than the limit for a thread.
        let all = (0..<12).map { names.addresses(of: "\($0)", on: loop) } + (0..<5).map { _ in names.addresses(of: "11", on: loop) }
        for future in all { #expect(try await future.get() == [Self.home]) }
        #expect(running.with { $0.most } == 2)
        #expect(calls.with { $0 } == 12, "equal names share a lookup")
        _ = try await names.addresses(of: "11", on: loop).get()
        #expect(calls.with { $0 } == 12, "cached")
        names.forget("11")
        _ = try await names.addresses(of: "11", on: loop).get()
        #expect(calls.with { $0 } == 13)
    }

    @Test func addressesNeedNoLookup() async throws {
        let server = try await TestServer.http { wire, _ in wire.send(ok("x")) }
        var options = EngineOptions()
        options.lookup = { throw UpstreamError.unknownHost($0) }
        let harness = try await Harness(options: options)
        #expect(try await harness.get("http://127.0.0.1:\(server.port)/").text == "x")
        #expect(try await harness.get("http://nowhere.test/").text.contains("could not be found"))
        #expect(try NameLookup.system("localhost").contains { $0.ipAddress == "127.0.0.1" })
    }
}
