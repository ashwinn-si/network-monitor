import Core
import Foundation
import Testing
@testable import Engine

@Suite struct CookieSyntaxTests {
    @Test func dates() {
        let expected = Date(timeIntervalSince1970: 1_445_412_480)
        for text in ["Wed, 21 Oct 2015 07:28:00 GMT", "Wednesday, 21-Oct-15 07:28:00 GMT", "Wed Oct 21 07:28:00 2015", "21 oct 2015 7:28:0"] {
            #expect(CookieDate.parse(text) == expected, "\(text)")
        }
        for text in ["", "tomorrow", "Wed, 32 Oct 2015 07:28:00 GMT", "21 Oct 2015", "21 Oct 1500 07:28:00"] { #expect(CookieDate.parse(text) == nil) }
    }

    @Test func attributes() throws {
        let cookie = try #require(SetCookie("sid = a=b ; Domain=.Example.COM; Path=/x; Expires=Wed, 21 Oct 2015 07:28:00 GMT; Max-Age=60; Secure; HttpOnly; SameSite=Lax"))
        #expect(cookie.name == "sid" && cookie.value == "a=b")
        #expect(cookie.domain == "example.com" && cookie.path == "/x")
        #expect(cookie.secure && cookie.httpOnly && cookie.sameSite == "Lax")
        #expect(!cookie.isExpired, "Max-Age wins")
        #expect(try #require(SetCookie("a=1; Max-Age=0")).isExpired)
        #expect(try #require(SetCookie("a=1; Max-Age=-5; Expires=Wed, 21 Oct 2099 07:28:00 GMT")).isExpired)
        #expect(try #require(SetCookie("a=1; Max-Age=99999999999999999999999")).isExpired == false)
        #expect(try #require(SetCookie("a=1; Expires=Wed, 21 Oct 2015 07:28:00 GMT")).isExpired)
        #expect(SetCookie("") == nil && SetCookie("=") == nil && SetCookie(";;") == nil)
    }

    @Test func paths() {
        #expect(CookieScope.defaultPath("/a/b?x=/c") == "/a")
        #expect(CookieScope.defaultPath("/a") == "/")
        #expect(CookieScope.path("/ab", within: "/a") == false)
        #expect(CookieScope.path("/a/b", within: "/a"))
        #expect(CookieScope.host("notexample.com", within: "example.com") == false)
    }
}

@Suite struct CookieTests {
    private let server: TestServer
    private let received = Locked<[String]>([])
    init() async throws {
        server = try await TestServer.http { wire, request in
            let cookies = request.head.fields.all("X-Set").map { "Set-Cookie: \($0)\r\n" }.joined()
            wire.send(ok("x", cookies))
        }
    }

    // *.localhost always resolves to this Mac.
    private func url(_ host: String = "www.shop.localhost", _ path: String = "/") -> String { "http://\(host):\(server.port)\(path)" }
    private func rule(_ action: CookieRule.Action, _ name: String, value: String? = nil, domain: String = "shop.localhost", path: String? = nil,
                      source: String? = nil, tab: String? = nil) -> CookieRule {
        CookieRule(action: action, domain: domain, path: path, name: name, value: value, sourceID: source, tabID: tab)
    }
    private func sentCookie() throws -> String? { try server.last.head.fields.first("Cookie") }

    @Test func blockStripsBothDirections() async throws {
        let harness = try await Harness(rules: [rule(.block, "track")])
        let reply = try await harness.get(url(), "Cookie: a=1; track=9; b=2\r\nX-Set: track=5; Path=/\r\nX-Set: a=3; Expires=Wed, 21 Oct 2099 07:28:00 GMT\r\nX-Set: b=4\r\n")
        #expect(try sentCookie() == "a=1; b=2")
        #expect(reply.fields.all("Set-Cookie") == ["a=3; Expires=Wed, 21 Oct 2099 07:28:00 GMT", "b=4"])
        let row = try await harness.row()
        #expect(row.summary.modified && row.summary.sentCookies == 2 && row.summary.setCookies == 2)
        #expect(row.requestHeaders.first { $0.name == "Cookie" }?.value == "a=1; b=2")

        _ = try await harness.get(url(), "Cookie: track=9\r\n")
        #expect(try sentCookie() == nil)
        // Another site, and a name that only looks similar.
        _ = try await harness.get(url("shop2.localhost"), "Cookie: track=9; Track=1\r\n")
        #expect(try sentCookie() == "track=9; Track=1")
        #expect(try await harness.row(2).summary.modified == false)
    }

    @Test func overrideReplacesOrAdds() async throws {
        let harness = try await Harness(rules: [rule(.override, "lang", value: "de; x=1\r\nEvil: 1")])
        _ = try await harness.get(url(), "Cookie: a=1; lang=en;b=2\r\n")
        #expect(try sentCookie() == "a=1; lang=de x=1Evil: 1; b=2")
        #expect(try !server.last.head.fields.contains("Evil"))
        _ = try await harness.get(url(), "Cookie: a=1\r\n")
        #expect(try sentCookie() == "a=1; lang=de x=1Evil: 1")
        _ = try await harness.get(url())
        #expect(try sentCookie() == "lang=de x=1Evil: 1")
        #expect(try await harness.row(2).summary.modified)
    }

    @Test func pathSourceTabAndEnabledLimitRules() async throws {
        var off = rule(.block, "off")
        off.enabled = false
        let harness = try await Harness(rules: [
            off, rule(.block, "path", path: "/app"), rule(.block, "mine", source: "app:test"), rule(.block, "other", source: "app:other"),
            rule(.block, "tab", tab: "i-1"),
        ])
        let all = "Cookie: off=1; path=1; mine=1; other=1; tab=1\r\n"
        _ = try await harness.get(url("shop.localhost", "/app/x?y"), all + "x-network-monitor-tab: i-1\r\n")
        #expect(try sentCookie() == "off=1; other=1")
        _ = try await harness.get(url("shop.localhost", "/apple"), all + "x-network-monitor-tab: i-2\r\n")
        #expect(try sentCookie() == "off=1; path=1; other=1; tab=1")
        #expect(server.requests.allSatisfy { !$0.head.fields.contains(TabProtocol.header) })
    }

    @Test func sourceRuleWaitsForTheSource() async throws {
        let harness = try await Harness(rules: [rule(.block, "a", source: "app:test")], resolver: { _ in
            try? await Task.sleep(for: .milliseconds(200))
            return testSource
        })
        _ = try await harness.get(url(), "Cookie: a=1; b=2\r\n")
        #expect(try sentCookie() == "b=2")
    }

    @Test func expireDeletesOnceInTheOriginalForm() async throws {
        let harness = try await Harness()
        _ = try await harness.get(url("www.shop.localhost", "/a/b"), "X-Set: host=1\r\nX-Set: wide=1; Domain=shop.localhost; Path=/\r\n")
        try await eventually("cookies") { harness.engine.cookies().count == 2 ? true : nil }
        harness.engine.saveRule(rule(.expire, "host", domain: "www.shop.localhost", path: "/a"))
        harness.engine.saveRule(rule(.expire, "wide"))

        // This host cannot delete the host-only cookie of www, but can delete the domain-wide one.
        let first = try await harness.get(url("api.shop.localhost"), "X-Set: wide=2; Domain=shop.localhost; Path=/\r\n").fields.all("Set-Cookie")
        #expect(first.count == 2)
        let deletion = try #require(first.last.flatMap { SetCookie($0) })
        #expect(deletion.name == "wide" && deletion.isExpired && deletion.domain == "shop.localhost" && deletion.path == "/")
        #expect(harness.engine.rules().map(\.enabled) == [true, false])

        #expect(try await harness.get(url()).fields.all("Set-Cookie").isEmpty, "outside the rule's path")
        let second = try await harness.get(url("www.shop.localhost", "/a/c")).fields.all("Set-Cookie")
        #expect(second.count == 1)
        let hostOnly = try #require(second.first.flatMap { SetCookie($0) })
        #expect(hostOnly.name == "host" && hostOnly.isExpired && hostOnly.domain == nil && hostOnly.path == "/a")
        #expect(try await harness.get(url()).fields.all("Set-Cookie").isEmpty)
        #expect(harness.engine.rules().allSatisfy { !$0.enabled })
        try await eventually("empty list") { harness.engine.cookies().isEmpty ? true : nil }
        try await eventually("rules event") {
            harness.events.with { $0.contains { if case .rules(let rules) = $0 { rules.allSatisfy { !$0.enabled } } else { false } } } ? true : nil
        }
    }

    @Test func expireWithoutKnownAttributesTriesEveryForm() async throws {
        let harness = try await Harness(rules: [rule(.expire, "js", domain: "www.shop.localhost")])
        let cookies = try await harness.get(url(), "Cookie: js=1\r\n").fields.all("Set-Cookie").compactMap { SetCookie($0) }
        #expect(cookies.contains { $0.domain == nil })
        #expect(cookies.contains { $0.domain == "shop.localhost" })
        #expect(cookies.allSatisfy { $0.isExpired && $0.name == "js" })
    }

    @Test func expireWithoutPathMeansRoot() async throws {
        let harness = try await Harness()
        let deep = url("shop.localhost", "/a/b")
        _ = try await harness.get(deep, "X-Set: a=root; Path=/\r\nX-Set: a=deep; Path=/a\r\n")
        try await eventually("cookies") { harness.engine.cookies().count == 2 ? true : nil }
        harness.engine.saveRule(rule(.expire, "a"))
        let headers = try await harness.get(deep).fields.all("Set-Cookie")
        #expect(headers.count == 1 && headers[0].contains("; Path=/") && SetCookie(headers[0])?.path == "/")
        try await eventually("only the root cookie gone") { harness.engine.cookies().map(\.path) == ["/a"] ? true : nil }
        // Never seen before: still Path=/, not the request's folder.
        harness.engine.saveRule(rule(.expire, "unseen"))
        let guesses = try await harness.get(deep).fields.all("Set-Cookie").compactMap { SetCookie($0) }
        #expect(!guesses.isEmpty && guesses.allSatisfy { $0.path == "/" })
    }

    @Test func expiredCookiesDisappearAndMayReturn() {
        var jar = CookieJar()
        let start = Date()
        func seen(_ offset: Double) -> CookieSighting { CookieSighting(source: testSource, host: "a.test", target: "/", exchange: UUID(), at: start + offset) }
        jar.received([SetCookie("a=1; Max-Age=10", now: start)!], seen(0))
        #expect(jar.list(now: start).count == 1 && jar.list(now: start + 11).isEmpty)
        jar.sent([.init(name: "a", value: "2")], seen(12))
        #expect(jar.list(now: start + 13).map(\.value) == ["2"])
    }

    @Test func bigCookieListsDoNotHoldUpTraffic() async throws {
        let store = CaptureStore(maxExchanges: 10, limits: .init(), tabReportTimeout: 30) { _ in }
        store.editJar { jar in
            for index in 0..<10_000 {
                let seen = CookieSighting(source: testSource, host: "h\((index * 7919) % 500).test", target: "/", exchange: UUID())
                jar.received([SetCookie("name\(index)=1")!], seen)
            }
        }
        let clock = ContinuousClock()
        let locked = clock.measure { _ = store.state.with { $0.jar } }
        var cookies: [CookieRecord] = []
        let whole = clock.measure { cookies = store.cookies() }
        #expect(cookies.count == 10_000 && zip(cookies, cookies.dropFirst()).allSatisfy { $0.id < $1.id })
        print("cookies: \(locked) locked, \(whole) in all")
        #expect(locked < whole / 10)
    }

    @Test func expireOnHTTPS() throws {
        let context = CookieRules.Context(host: "shop.example", target: "/", secure: true)
        #expect(CookieRules.expiry(for: rule(.expire, "a", domain: "shop.example"), context, known: []).allSatisfy { $0.contains("; Secure; SameSite=None") })
        let prefixed = CookieRules.expiry(for: rule(.expire, "__Host-a", domain: "shop.example"), context, known: [])
        #expect(prefixed.count == 1 && !prefixed[0].contains("Domain"))
    }

    @Test func listFollowsWhatTheBrowserHolds() async throws {
        let harness = try await Harness()
        let tab = "x-network-monitor-tab: i-1\r\n"
        _ = try await harness.get(url(), "Cookie: a=1\r\n" + tab)
        let guess = try await eventually("cookie") { harness.engine.cookies().first }
        #expect(!guess.attributesKnown && guess.domain == "www.shop.localhost" && guess.tabIDs == ["i-1"])
        _ = try await harness.get(url(), "X-Set: a=2; Domain=.shop.localhost; HttpOnly\r\nX-Set: evil=1; Domain=other.com\r\n")
        let known = try await eventually("attributes") { harness.engine.cookies().first { $0.attributesKnown } }
        #expect(known.domain == "shop.localhost" && known.httpOnly && known.value == "2" && known.tabIDs == ["i-1"])
        #expect(harness.engine.cookies().count == 1)
        // A subdomain sends it: same cookie.
        _ = try await harness.get(url("api.shop.localhost"), "Cookie: a=3\r\n")
        try await eventually("new value") { harness.engine.cookies().map(\.value) == ["3"] ? true : nil }
        _ = try await harness.get(url(), "X-Set: a=; Domain=shop.localhost; Max-Age=0\r\n")
        try await eventually("deletion") { harness.engine.cookies().isEmpty ? true : nil }
    }
}
