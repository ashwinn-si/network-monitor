import Core
import Foundation
import Testing
@testable import Engine

@Suite struct MonitorSiteTests {
    private let origin = "Origin: chrome-extension://abc\r\n"
    private func post(_ harness: Harness, _ json: String, headers: String) async throws -> Int {
        let client = try await harness.client()
        client.send("POST \(TabProtocol.tabsURL) HTTP/1.1\r\nHost: network.monitor\r\nContent-Length: \(json.utf8.count)\r\n\(headers)\r\n\(json)")
        return try await client.reply().status
    }
    private func snapshot(_ tabs: [(String, String)]) -> String {
        let list = tabs.map { #"{"id":"i-\#($0.0)","title":"\#($0.1)","url":"https://x/","active":true}"# }.joined(separator: ",")
        return #"{"instance":"i","tabs":[\#(list)]}"#
    }

    @Test func setupPageAndCertificate() async throws {
        let harness = try await Harness()
        let page = try await harness.get(PhoneSetup.setupURL)
        #expect(page.status == 200)
        for text in ["Certificate Trust Settings", "Android", "/cert", proxyCA.fingerprint] { #expect(page.text.contains(text)) }
        let certificate = try await harness.get(PhoneSetup.certificateURL)
        #expect(certificate.fields.first("Content-Type") == "application/x-x509-ca-cert")
        #expect(Array(certificate.body) == proxyCA.certificateDER)
        #expect(try await harness.get("http://network.monitor/nope").status == 404)
        let tunnel = try await harness.client()
        tunnel.send("CONNECT network.monitor:443 HTTP/1.1\r\n\r\n")
        #expect(try await tunnel.reply().status == 502)
        #expect(harness.engine.exchanges().isEmpty)
    }

    @Test func extensionAccessChecks() async throws {
        let harness = try await Harness(configure: { $0.passthroughHosts = ["*.x.com"] })
        let config = try await harness.get(TabProtocol.configURL)
        #expect(config.status == 200)
        let json = try #require(try JSONSerialization.jsonObject(with: config.body) as? [String: Any])
        #expect(json["app"] as? String == "network-monitor" && json["version"] as? Int == 1 && json["excludedHosts"] as? [String] == ["*.x.com"])
        #expect(!config.fields.list.contains { $0.name.lowercased().hasPrefix("access-control") })
        #expect(try await harness.get(TabProtocol.configURL, origin).status == 200)
        #expect(try await harness.get(TabProtocol.configURL, "Origin: https://evil.example\r\n").status == 403)
        #expect(try await harness.get(TabProtocol.configURL, "Origin: null\r\n").status == 403)
        #expect(try await harness.get(TabProtocol.tabsURL, origin).status == 405)

        let type = "Content-Type: application/json\r\n", body = snapshot([("1", "One")])
        #expect(try await post(harness, body, headers: type) == 403)
        #expect(try await post(harness, body, headers: type + "Origin: https://evil.example\r\n") == 403)
        #expect(try await post(harness, body, headers: "Content-Type: text/plain\r\n" + origin) == 415)
        #expect(try await post(harness, "{", headers: type + origin) == 400)
        #expect(try await post(harness, #"{"instance":"i","tabs":[{"id":"j-1"}]}"#, headers: type + origin) == 400)
        #expect(harness.engine.tabs().isEmpty)
        #expect(try await post(harness, body, headers: "Content-Type: application/json; charset=utf-8\r\n" + origin) == 204)
        try await eventually("tab") { harness.engine.tabs().map(\.title) == ["One"] ? true : nil }
        #expect(harness.engine.exchanges().isEmpty)
    }

    @Test func otherDevicesHaveNoAccess() async throws {
        let server = try await TestServer.http { wire, _ in wire.send(ok("x")) }
        let harness = try await Harness(configure: { $0.allowLAN = true }) { connection in
            Source(id: "device:\(connection.remoteIP)", name: connection.userAgent ?? "none", kind: .device)
        }
        guard let address = lanAddress() else { return } // No network: nothing to test with.
        func get(_ url: String, _ headers: String) async throws -> Reply {
            let client = try await TestClient.connect(harness.port, host: address)
            client.send("GET \(url) HTTP/1.1\r\nHost: x\r\n\(headers)\r\n")
            return try await client.reply()
        }
        #expect(try await get(TabProtocol.configURL, origin).status == 403)
        #expect(try await get(PhoneSetup.setupURL, "").status == 200)
        #expect(try await get("http://\(address):\(harness.port)/", "").status == 508)
        // Services on localhost stay private; the tab header is dropped but not believed.
        #expect(try await get("http://127.0.0.1:\(server.port)/", "User-Agent: Phone\r\nx-network-monitor-tab: i-1\r\n").status == 403)
        #expect(server.requests.isEmpty)
        let row = try await eventually("row") { harness.engine.exchanges().last { $0.port == server.port && $0.source.kind == .device } }
        #expect(row.tabID == nil && row.source.name == "Phone")
    }

    @Test func tabLifecycle() async throws {
        let server = try await TestServer.http { wire, _ in wire.send(ok("x")) }
        let harness = try await Harness()
        let headers = "Content-Type: application/json\r\n" + origin
        #expect(try await post(harness, snapshot([("1", "One"), ("2", "Two")]), headers: headers) == 204)
        try await eventually("tabs") { harness.engine.tabs().count == 2 ? true : nil }
        #expect(harness.engine.tabs().allSatisfy { $0.isOpen && $0.isActive && $0.sourceID == testSource.id })
        _ = try await harness.get("http://127.0.0.1:\(server.port)/", "X-Network-Monitor-Tab: i-1\r\nX-Network-Monitor-Tab: i-9\r\n")
        #expect(try await harness.row().summary.tabID == "i-1")
        #expect(try !server.last.head.fields.contains(TabProtocol.header))

        let opened = harness.engine.tabs()[0].openedAt
        #expect(try await post(harness, snapshot([("1", "Renamed")]), headers: headers) == 204)
        try await eventually("new title") { harness.engine.tabs().map(\.title) == ["Renamed"] ? true : nil }
        #expect(harness.engine.tabs()[0].openedAt == opened)
        #expect(try await post(harness, snapshot([]), headers: headers) == 204)
        try await eventually("closed tab with traffic") { harness.engine.tabs().map(\.isOpen) == [false] ? true : nil }
        harness.engine.clear()
        #expect(harness.engine.tabs().isEmpty)
        try await eventually("tabs event") {
            harness.events.with { if case .tabs(let tabs)? = $0.last(where: { if case .tabs = $0 { true } else { false } }) { tabs.isEmpty } else { false } } ? true : nil
        }
    }

    @Test func tabsCloseWhenTheBrowserGoesSilent() async throws {
        let server = try await TestServer.http { wire, _ in wire.send(ok("x")) }
        #expect(EngineOptions().tabReportTimeout == 30)
        var options = EngineOptions()
        options.tabReportTimeout = 0.5
        let harness = try await Harness(options: options)
        let headers = "Content-Type: application/json\r\n" + origin
        _ = try await harness.get("http://127.0.0.1:\(server.port)/", "x-network-monitor-tab: i-1\r\n")
        // Regular reports keep it open.
        for _ in 1...4 {
            #expect(try await post(harness, snapshot([("1", "One")]), headers: headers) == 204)
            try await Task.sleep(for: .milliseconds(200))
            #expect(harness.engine.tabs().map(\.isOpen) == [true])
        }
        // Silence while tagging is off means nothing.
        harness.engine.setTabTagging(false)
        try await Task.sleep(for: .milliseconds(900))
        #expect(harness.engine.tabs().map(\.isOpen) == [true])
        harness.engine.setTabTagging(true)
        try await Task.sleep(for: .milliseconds(200))
        #expect(harness.engine.tabs().map(\.isOpen) == [true], "gets a full period after switching on")
        try await eventually("tab to close") { harness.engine.tabs().map(\.isOpen) == [false] ? true : nil }
        try await eventually("tabs event") {
            harness.events.with { $0.contains { if case .tabs(let tabs) = $0 { tabs.map(\.isOpen) == [false] } else { false } } } ? true : nil
        }
        #expect(try await post(harness, snapshot([("1", "One")]), headers: headers) == 204)
        try await eventually("reopened") { harness.engine.tabs().map(\.isOpen) == [true] ? true : nil }
    }

    @Test func taggingCanBeSwitchedOff() async throws {
        let server = try await TestServer.http { wire, _ in wire.send(ok("x")) }
        let harness = try await Harness()
        let headers = "Content-Type: application/json\r\n" + origin
        #expect(try await post(harness, snapshot([("1", "One")]), headers: headers) == 204)
        try await eventually("tab") { harness.engine.tabs().count == 1 ? true : nil }
        harness.engine.setTabTagging(false)
        #expect(try await harness.get(TabProtocol.configURL).status == 503)
        #expect(try await post(harness, snapshot([]), headers: headers) == 503)
        #expect(try await post(harness, snapshot([]), headers: "") == 403, "access checks still come first")
        #expect(harness.engine.tabs().map(\.isOpen) == [true])
        _ = try await harness.get("http://127.0.0.1:\(server.port)/", "x-network-monitor-tab: i-1\r\n")
        #expect(try !server.last.head.fields.contains(TabProtocol.header))
        harness.engine.setTabTagging(true)
        #expect(try await harness.get(TabProtocol.configURL).status == 200)
    }
}

/// An IPv4 address of this Mac that is not loopback.
func lanAddress() -> String? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0 else { return nil }
    defer { freeifaddrs(list) }
    for item in sequence(first: list, next: { $0?.pointee.ifa_next }) {
        guard let entry = item?.pointee, let address = entry.ifa_addr, address.pointee.sa_family == UInt8(AF_INET),
              entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0, entry.ifa_flags & UInt32(IFF_UP) != 0,
              String(cString: entry.ifa_name).hasPrefix("en") else { continue }
        var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        if getnameinfo(address, socklen_t(address.pointee.sa_len), &name, socklen_t(name.count), nil, 0, NI_NUMERICHOST) == 0 {
            return String(decoding: name.prefix { $0 != 0 }.map(UInt8.init), as: UTF8.self)
        }
    }
    return nil
}
