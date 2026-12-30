import Core
@testable import Engine
import Foundation
@testable import MacSystem

/// What the UI would hold after following every event.
struct Mirror {
    var rows: [UUID: ExchangeSummary] = [:]
    var removed = 0, clears = 0
    var tabs: [BrowserTab] = [], cookies: [CookieRecord] = [], rules: [CookieRule] = []
    mutating func apply(_ event: EngineEvent) {
        switch event {
        case .exchanges(let changed): for row in changed { rows[row.id] = row }
        case .removed(let ids): removed += ids.count; for id in ids { rows[id] = nil }
        case .cleared: clears += 1; rows = [:]
        case .cookies(let all): cookies = all
        case .rules(let all): rules = all
        case .tabs(let all): tabs = all
        }
    }
}

struct Seen: Decodable { var method, host, path, query: String; var headers: [String: String] }

final class Suite: @unchecked Sendable {
    let folder: URL, engine: ProxyEngine, ca: CertificateAuthority
    let mirror = Box(Mirror())
    let lookups = Box((times: [TimeInterval](), unknown: [String]()))
    var port = 0, site = 0
    var tools: DevTools!
    let chromeID = "app:com.google.Chrome"
    var shop: String { "http://shop.localhost:\(site)" }
    var news: String { "http://news.localhost:\(site)" }

    init(_ folder: URL) throws {
        self.folder = folder
        ca = try CertificateAuthority.loadOrCreate(in: folder.appendingPathComponent("ca"))
        var settings = Settings()
        settings.port = 0   // any free port
        let identifier = SourceIdentifier(), mirror = mirror, lookups = lookups
        engine = ProxyEngine(ca: ca, settings: settings, rules: [], resolver: { client in
            @Sendable func ask() async -> Source {
                await identifier.source(remoteIP: client.remoteIP, remotePort: client.remotePort, localPort: client.localPort, userAgent: client.userAgent)
            }
            let start = Date()
            let source = await ask()
            lookups.with { $0.times.append(Date().timeIntervalSince(start)) }
            // Tells a client that hung up early from a socket that was overlooked.
            if source.kind == .unknown { Task { let again = await ask(); lookups.with { $0.unknown.append(again.id) } } }
            return source
        }, onEvent: { event in mirror.with { $0.apply(event) } })
    }

    // MARK: Helpers

    func rows(_ test: (ExchangeSummary) -> Bool = { _ in true }) -> [ExchangeSummary] { engine.exchanges().filter(test) }
    func local(_ row: ExchangeSummary) -> Bool { row.host.hasSuffix(".localhost") }
    func isWeb(_ row: ExchangeSummary, _ domain: String) -> Bool { row.host == domain || row.host.hasSuffix("." + domain) }
    func value(_ headers: [Header], _ name: String) -> String? { headers.first { $0.name.lowercased() == name }?.value }
    func seen() async throws -> [Seen] {
        try JSONDecoder().decode([Seen].self, from: try await directSession.data(from: URL(string: "http://127.0.0.1:\(site)/__seen")!).0)
    }
    /// The finished exchange for a path on the local sites.
    func exchange(_ path: String, _ seconds: Double = 5) async throws -> ExchangeDetail {
        var found: ExchangeSummary?
        await until(seconds) { found = rows { local($0) && $0.path == path }.last; return found.map { $0.state != .pending && $0.source.kind != .unknown } ?? false }
        guard let found, let detail = engine.detail(found.id) else { throw Failure("no exchange for \(path)") }
        return detail
    }
    func body(_ detail: ExchangeDetail) -> String { detail.responseBody.flatMap { String(data: $0.data, encoding: .utf8) } ?? "<none>" }
    /// A tab's token, found through the address the extension reported.
    func token(_ part: String) -> String? { engine.tabs().first { $0.isOpen && $0.url.contains(part) }?.id }
    func curl(_ arguments: [String]) async throws -> Output {
        try await E2E.run("/usr/bin/curl", ["-q", "-s", "--noproxy", "", "-x", "http://127.0.0.1:\(port)", "-m", "40"] + arguments)
    }

    // MARK: Run

    func run() async throws {
        try await engine.start()
        port = engine.port ?? 0
        guard port > 0, port != 9099 else { throw Failure("bad port \(port)") }
        try startSite()
        try await startChrome()

        async let first = open("\(shop)/tab?t=A")
        async let second = open("\(news)/tab?t=B")
        async let third = open("\(shop)/tab?t=C")
        async let worker = open("\(shop)/plain?t=S")
        async let wikipedia = open("https://www.wikipedia.org/")
        async let cloudflare = open("https://www.cloudflare.com/")
        async let tool = curl(["-o", "/dev/null", "-w", "%{http_code}\n", "\(shop)/curl?n=[1-60]"])
        async let toolTLS = curl(["--cacert", ca.certificateURL.path, "-w", "%{http_code}", "https://www.wikipedia.org/"])
        let (a, b, c, s) = try await (first, second, third, worker)
        let (wiki, cloud) = try await (wikipedia, cloudflare)
        let curls = try await (tool, toolTLS)

        async let web: Void = Report.part("3 HTTPS") { try await self.https(wiki, cloud) }
        async let contents: Void = Report.part("5 contents") { try await self.contents(b) }
        await Report.part("1 tabs") { try await self.tabs(a, b, c, s) }
        async let cookies: Void = Report.part("4 cookies") { try await self.cookies(a, c) }
        _ = await (web, contents, cookies)
        await Report.part("6 curl") { try await self.apps(curls.0, curls.1) }
        await Report.part("2 header") { try await self.header(a) }
        await Report.part("7 HAR") { try self.har() }
        await Report.part("8 tagging") { try await self.tagging(a, c) }
        await Report.part("9 load") { try await self.load(a) }
        let times = lookups.now.times.sorted(), unknown = lookups.now.unknown
        Report.note(String(format: "app lookups: %d, median %.0f ms, slowest %.0f ms; ", times.count, (times.isEmpty ? 0 : times[times.count / 2]) * 1000, (times.last ?? 0) * 1000)
                    + "\(unknown.count) unknown, of which \(unknown.filter { $0 != "unknown" }.count) were found when asked again")
        _ = try? await tools.send("Browser.close")
        await until(4) { !Cleanup.pids.now.contains { Cleanup.alive($0) && $0 == chromePID } }
        await engine.stop()
    }

    private var siteInput = Pipe()
    private var chromePID: pid_t = 0

    private func startSite() throws {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["node", URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("site.js").path]
        process.standardInput = siteInput
        process.standardOutput = output
        try process.run()
        Cleanup.pids.with { _ = $0.insert(process.processIdentifier) }
        site = Int(String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        guard site > 0 else { throw Failure("the test site did not start") }
    }

    private func startChrome() async throws {
        let profile = folder.appendingPathComponent("profile")
        let project = URL(fileURLWithPath: #filePath).pathComponents.dropLast(5).joined(separator: "/").dropFirst()
        guard let browser = CaptureBrowser.installedBrowser() else { throw Failure("no browser found") }
        let launched = try await CaptureBrowser.launch(
            browser: browser, port: port, spkiSHA256Base64: ca.spkiSHA256Base64, profile: profile,
            extensionFolder: URL(fileURLWithPath: String(project) + "/Extension"),
            // The mock keychain keeps Chrome away from the user's. The rest only makes it quiet.
            extra: ["--headless=new", "--remote-debugging-port=0", "--use-mock-keychain", "--disable-background-networking",
                    "--disable-component-update", "--disable-sync", "about:blank"])
        chromePID = launched.pid
        Cleanup.pids.with { _ = $0.insert(launched.pid) }
        Report.check("0.1 CaptureBrowser opened Google Chrome with the extension", launched.extensionID != nil && browser.lastPathComponent == "Google Chrome.app",
                     "\(browser.path), extension \(launched.extensionID ?? "missing")")
        tools = try await DevTools(profile: profile)
        let reported = await until(10) { !engine.tabs().isEmpty }
        Report.check("0.2 the extension found the engine and reports tabs", reported)
    }

    private func open(_ url: String) async throws -> Page { try await tools.open(url) }

    // MARK: 1

    private func tabs(_ a: Page, _ b: Page, _ c: Page, _ s: Page) async throws {
        async let loadedA: Void = a.loaded(), loadedB: Void = b.loaded(), loadedC: Void = c.loaded()
        _ = try await (loadedA, loadedB, loadedC)
        guard try await until(5, { try await s.eval("document.readyState === 'complete' && location.pathname === '/plain'") as? Bool == true }) else { throw Failure("the worker page did not load") }
        try await s.eval("navigator.serviceWorker.register('/sw.js').then(() => navigator.serviceWorker.ready).then(() => new Promise(r => { if (navigator.serviceWorker.controller) r(); navigator.serviceWorker.oncontrollerchange = () => r(); }))")
        _ = try await s.text("/through-sw?t=S")
        await pause(0.8)

        let expected = ["A": ("shop.localhost", a), "B": ("news.localhost", b), "C": ("shop.localhost", c)]
        await until(5) { expected.allSatisfy { t, e in engine.tabs().contains { $0.title == "Page \(t) on \(e.0)" } } }
        let log = try await seen()
        var tokens: [String: String] = [:]
        for (t, (host, _)) in expected.sorted(by: { $0.key < $1.key }) {
            let tab = engine.tabs().first { $0.url == "http://\(host):\(site)/tab?t=\(t)" }
            tokens[t] = tab?.id
            Report.check("1.1 tab \(t): title and address reported", tab?.title == "Page \(t) on \(host)" && tab?.sourceID == chromeID && tab?.isOpen == true,
                         tab.map { "\($0.title), \($0.url), \($0.sourceID)" } ?? "no such tab; have \(engine.tabs().map(\.url))")
            let mine = rows { local($0) && ($0.path.hasSuffix("?t=\(t)")) }
            let wrong = mine.filter { $0.tabID != tab?.id || $0.source.id != chromeID || $0.source.name != "Google Chrome" || $0.source.kind != .browser }
            let sent = log.filter { $0.query == "t=\(t)" }.map { $0.host + $0.path }.sorted()
            let recorded = mine.map { $0.host + $0.path.split(separator: "?")[0] }.sorted()
            Report.check("1.2 tab \(t): every request has the right app and tab", wrong.isEmpty && tab != nil && mine.count >= 9,
                         wrong.isEmpty ? "\(mine.count) requests" : wrong.map { "\($0.path): \($0.source.id) \($0.tabID ?? "no tab")" }.joined(separator: ", "))
            Report.check("1.3 tab \(t): recorded exactly what the site received", sent == recorded, sent == recorded ? "" : "site \(sent) recorded \(recorded)")
        }
        Report.check("1.4 tabs have different ids", Set(tokens.values).count == 3)
        let background = rows { local($0) && $0.path == "/sw-upstream?bg=1" }
        Report.check("1.5 a service worker's request is Chrome's, without a tab",
                     background.count == 1 && background.allSatisfy { $0.tabID == nil && $0.source.id == chromeID },
                     background.map { "\($0.source.id) \($0.tabID ?? "no tab")" }.joined(separator: ", "))
        let known = Set(engine.tabs().map(\.id))
        let strays = rows { $0.tabID.map { !known.contains($0) } ?? false }
        Report.check("1.6 every tab id on a request belongs to a reported tab", strays.isEmpty, strays.prefix(5).map(\.url).joined(separator: ", "))
    }

    // MARK: 3

    private func https(_ wiki: Page, _ cloud: Page) async throws {
        for (page, host, word) in [(wiki, "www.wikipedia.org", "Wikipedia"), (cloud, "www.cloudflare.com", "Cloudflare")] {
            _ = try await until(20) { try await page.eval("document.readyState === 'complete' && location.hostname === '\(host)'") as? Bool == true }
            await pause(0.5)
            let status = try await page.eval("performance.getEntriesByType('navigation')[0]?.responseStatus") as? Int
            let title = try await page.eval("document.title") as? String ?? ""
            await until { token(host) != nil }
            // What the user sees: the site itself, not Chrome's warning page.
            let shown = try await page.eval("document.body?.innerText ?? ''") as? String ?? ""
            Report.check("3.0 \(host): Chrome shows the page with this run's untrusted CA", title.contains(word) && shown.contains(word) && shown.count > 200, "“\(title)”, \(shown.count) characters of text")
            let tab = token(host)
            let problem = try await page.eval("(document.body?.innerText.match(/ERR_\\w+/) || [''])[0]") as? String ?? ""
            let main = rows { $0.host == host && $0.path == "/" && $0.source.id == chromeID }.first
            guard let main, let detail = engine.detail(main.id) else { Report.check("3.1 \(host): page recorded", false, "title \(title), status \(status ?? -1), \(problem)"); continue }
            Report.check("3.1 \(host): decrypted, same status as Chrome saw", main.scheme == "https" && main.state == .complete && status == 200 && main.status == status,
                         "recorded \(main.status ?? -1) \(main.state), Chrome \(status ?? -1), “\(title)”")
            Report.check("3.2 \(host): app and tab", tab != nil && main.tabID == tab, "\(main.source.name), \(main.tabID ?? "no tab")")
            let html = body(detail)
            Report.check("3.3 \(host): headers and readable body", value(detail.responseHeaders, "content-type")?.hasPrefix("text/html") == true
                         && value(detail.requestHeaders, "host") == host && html.lowercased().contains("<html") && html.contains(word),
                         "\(detail.requestHeaders.count)+\(detail.responseHeaders.count) headers, \(html.utf8.count) characters, \(value(detail.responseHeaders, "content-encoding") ?? "not compressed")")
            // Everything the page loaded, also from other hosts.
            let all = rows { $0.scheme == "https" && $0.tabID != nil && $0.tabID == tab }
            let done = all.filter { $0.state == .complete }
            let textual = done.compactMap { engine.detail($0.id) }.filter {
                $0.summary.status == 200 && [.html, .js, .css, .json].contains($0.summary.type) && $0.responseBody?.truncated == false && $0.summary.responseSize != 0 }
            let unreadable = textual.filter { ($0.responseBody?.data.isEmpty ?? true) || String(data: $0.responseBody!.data, encoding: .utf8) == nil }
            let failed = all.filter { $0.state == .failed || $0.state == .tlsFailed }
            Report.check("3.4 \(host): the page's other requests", failed.isEmpty && unreadable.isEmpty && done.count > 1,
                         "\(done.count) of \(all.count) complete, \(textual.count) text bodies"
                         + (failed.isEmpty ? "" : "; failed: " + failed.prefix(4).map { "\($0.url.prefix(90)) \($0.error ?? "")" }.joined(separator: ", "))
                         + (unreadable.isEmpty ? "" : "; unreadable: " + unreadable.prefix(4).map { "\($0.summary.url.prefix(90))" }.joined(separator: ", ")))
            let referred = rows { $0.source.id == chromeID }.compactMap { engine.detail($0.id) }
                .filter { value($0.requestHeaders, "referer")?.hasPrefix("https://\(host)/") == true }
            let wrong = referred.filter { $0.summary.tabID != tab }
            Report.check("3.5 \(host): requests naming this page as referrer are in its tab", wrong.isEmpty,
                         "\(referred.count) requests" + (wrong.isEmpty ? "" : "; wrong: " + wrong.prefix(4).map { "\($0.summary.url.prefix(90)) \($0.summary.tabID ?? "no tab")" }.joined(separator: ", ")))
        }
        let tls = rows { $0.state == .tlsFailed }
        Report.check("3.6 no app rejected the certificate", tls.isEmpty, tls.map { row in
            "\(row.host) (\(row.source.name)): \(row.error?.split(separator: ".").first ?? ""), \(rows { $0.host == row.host && $0.state == .complete }.count) other requests to it worked"
        }.joined(separator: "; "))
    }

    // MARK: 4

    private func cookies(_ a: Page, _ c: Page) async throws {
        let host = "shop.localhost"
        let tabA = token("t=A"), tabC = token("t=C")
        func find(_ name: String) -> CookieRecord? { engine.cookies().first { $0.name == name && $0.domain == host && $0.source.id == chromeID } }
        func echo(_ page: Page, _ tag: String) async throws -> (sent: String, row: ExchangeDetail) {
            let text = try await page.text("/echo?\(tag)")
            let reply = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String]
            return (reply?["cookie"] ?? "", try await exchange("/echo?\(tag)"))
        }

        _ = try await a.text("/setcookies")
        await until { find("tracker") != nil && find("session") != nil && find("user") != nil }
        let session = find("session"), user = find("user"), tracker = find("tracker")
        let lifetime = session?.expires?.timeIntervalSinceNow ?? 0
        Report.check("4.1 Set-Cookie attributes recorded",
                     session?.value == "s1" && session?.httpOnly == true && session?.sameSite?.lowercased() == "lax" && session?.path == "/" && abs(lifetime - 3600) < 60 && session?.attributesKnown == true
                     && user?.value == "real" && user?.httpOnly == false && user?.expires == nil
                     && tracker?.sameSite?.lowercased() == "strict" && tracker?.expires == Date(timeIntervalSince1970: 1_924_992_000),
                     "session \(session?.sameSite ?? "-") for \(Int(lifetime)) s, tracker until \(tracker?.expires.map { "\($0)" } ?? "-")")
        let before = find("session")?.tabIDs
        let c1 = try await echo(c, "c1")
        await until { find("session")?.tabIDs.count == 2 }
        Report.check("4.2 usage per tab", tabA != nil && tabC != nil && before == [tabA!] && find("session")?.tabIDs == [tabA!, tabC!] && c1.row.summary.sentCookies == 3,
                     "first \(before?.sorted() ?? []), then \(find("session")?.tabIDs.sorted() ?? [])")

        var rule = CookieRule(action: .override, domain: host, name: "user", value: "fake", sourceID: chromeID, tabID: tabA)
        engine.saveRule(rule)
        let (a2, c2) = try await (echo(a, "a2"), echo(c, "c2"))
        Report.check("4.3 override in one tab reaches the site from that tab only",
                     a2.sent.contains("user=fake") && !a2.sent.contains("user=real") && a2.sent.contains("session=s1") && c2.sent.contains("user=real") && !c2.sent.contains("fake"),
                     "A sent “\(a2.sent)”, C sent “\(c2.sent)”")
        Report.check("4.4 only the changed request is marked, and shows what was sent",
                     a2.row.summary.modified && !c2.row.summary.modified && value(a2.row.requestHeaders, "cookie") == a2.sent && value(c2.row.requestHeaders, "cookie") == c2.sent)
        let curlEcho = try await curl(["-b", "user=real", "\(shop)/echo?curl"]).text
        Report.check("4.5 the rule leaves curl alone", curlEcho.contains("user=real"), curlEcho)
        rule.enabled = false
        engine.saveRule(rule)

        let block = CookieRule(action: .block, domain: host, name: "tracker")
        engine.saveRule(block)
        let (a3, c3) = try await (echo(a, "a3"), echo(c, "c3"))
        _ = try await a.text("/settracker")
        let store = try await tools.cookies(host)
        Report.check("4.6 block: neither sent nor stored", !a3.sent.contains("tracker") && !c3.sent.contains("tracker") && a3.sent.contains("user=real") && store["tracker"] == "t1" && store["other"] == "o1",
                     "sent “\(a3.sent)”; Chrome keeps tracker=\(store["tracker"] ?? "nothing"), other=\(store["other"] ?? "nothing")")
        engine.deleteRule(block.id)

        let had = try await tools.cookies(host)["session"]
        let expire = CookieRule(action: .expire, domain: host, name: "session")
        engine.saveRule(expire)
        _ = try await echo(a, "a4")
        let left = try await tools.cookies(host)
        let c5 = try await echo(c, "c5")
        Report.check("4.7 expire: Chrome deleted the cookie, and only that one", had == "s1" && left["session"] == nil && left["user"] == "real" && left["tracker"] == "t1"
                     && !c5.sent.contains("session") && c5.sent.contains("user=real"), "Chrome has \(left.keys.sorted())")
        Report.check("4.8 expire rule ran once and is off", engine.rules().first { $0.id == expire.id }?.enabled == false)
        let listed = find("session")
        Report.check("4.9 the cookie list does not show it as live", listed == nil || (listed!.expires ?? .distantFuture) <= Date(), listed.map { "expires \($0.expires.map { "\($0)" } ?? "never")" } ?? "gone")
        engine.deleteRule(expire.id)
        engine.deleteRule(rule.id)
    }

    // MARK: 5

    private func contents(_ b: Page) async throws {
        try await b.loaded()
        await until { token("t=B") != nil }   // reported moments after the page opens
        let tab = token("t=B")
        let text = String(repeating: "Compressed text, zażółć 圧縮. ", count: 200)
        async let post = b.eval("fetch('/post', {method: 'POST', headers: {'content-type': 'application/json'}, body: JSON.stringify({name: 'Zoë', list: [1, 2]})}).then(r => r.text())")
        async let packed = b.eval("Promise.all(['/gzip', '/br', '/picture.png'].map(u => fetch(u).then(r => r.arrayBuffer()).then(b => b.byteLength)))")
        async let streamed = b.eval("""
            (async () => { const r = (await fetch('/stream')).body.getReader(), times = [];
              for (;;) { const {done} = await r.read(); if (done) return times[times.length - 1] - times[0]; times.push(performance.now()); } })()
            """)
        async let socket = b.eval("""
            new Promise((resolve, reject) => { const got = [], ws = new WebSocket('ws://news.localhost:\(site)/socket'); ws.binaryType = 'arraybuffer';
              ws.onopen = () => { ws.send('hello'); ws.send('Grüße 圧'); ws.send(new Uint8Array([1, 2, 255])); };
              ws.onmessage = m => { got.push(m.data); if (got.length === 3) ws.close(); };
              ws.onclose = () => resolve(got.length); ws.onerror = () => reject(new Error('socket failed')); })
            """)
        // While the stream runs it must already be visible.
        var partial: ExchangeSummary?
        await until(3) { partial = rows { $0.path == "/stream" }.first; return (partial?.responseSize ?? 0) > 0 }

        _ = try await post
        let sent = try await exchange("/post")
        let sentJSON = sent.requestBody.flatMap { try? JSONSerialization.jsonObject(with: $0.data) as? [String: Any] }
        Report.check("5.1 POST body and JSON answer", sent.summary.method == "POST" && sentJSON?["name"] as? String == "Zoë" && sent.summary.type == .json
                     && body(sent) == #"{"got":{"name":"Zoë","list":[1,2]}}"# && sent.summary.tabID == tab, body(sent))
        let sizes = try await packed as? [Int]
        for (path, name) in [("/gzip", "gzip"), ("/br", "br")] {
            let row = try await exchange(path)
            Report.check("5.2 \(name) answer is readable", body(row) == text && value(row.responseHeaders, "content-encoding") == name && row.summary.type == .text,
                         "\(row.summary.responseSize ?? 0) bytes on the wire, \(row.responseBody?.data.count ?? 0) decoded")
        }
        let image = try await exchange("/picture.png")
        Report.check("5.3 image", image.summary.type == .image && image.summary.mime == "image/png" && image.responseBody?.data.count == sizes?[2]
                     && image.responseBody?.data.starts(with: [0x89, 0x50, 0x4E, 0x47]) == true, "\(image.responseBody?.data.count ?? 0) bytes")
        let spread = try await streamed as? Double ?? 0
        let stream = try await exchange("/stream")
        Report.check("5.4 streamed answer passes through piece by piece", partial?.state == .pending && (partial?.responseSize ?? 99) < 42 && spread > 500
                     && body(stream) == (1...6).map { "part \($0)\n" }.joined() && (stream.summary.duration ?? 0) > 1,
                     "seen while running with \(partial?.responseSize ?? -1) bytes, spread over \(Int(spread)) ms in Chrome")
        _ = try await socket
        let ws = try await exchange("/socket")
        func messages(_ direction: WSMessage.Direction) -> [Data] { ws.messages.filter { $0.direction == direction }.map(\.body.data) }
        let wanted = [Data("hello".utf8), Data("Grüße 圧".utf8), Data([1, 2, 255])]
        Report.check("5.5 WebSocket messages", ws.summary.type == .websocket && ws.summary.scheme == "ws" && ws.summary.status == 101 && ws.summary.state == .complete
                     && messages(.sent) == wanted && messages(.received) == wanted && ws.messages.map(\.isText).filter { !$0 }.count == 2 && ws.summary.tabID == tab,
                     "\(ws.summary.state), \(messages(.sent).count) sent, \(messages(.received).count) received")
    }

    // MARK: 6 and 2

    private func apps(_ plain: Output, _ tls: Output) async throws {
        let mine = rows { local($0) && $0.path.hasPrefix("/curl?") }
        Report.check("6.1 curl requests, made while Chrome was loading, are curl's", plain.text.split(separator: "\n").filter { $0 == "200" }.count == 60 && mine.count == 60
                     && mine.allSatisfy { $0.source.name == "curl" && $0.source.id == "app:/usr/bin/curl" && $0.source.kind == .app && $0.tabID == nil && $0.state == .complete },
                     "\(mine.count) recorded as \(Set(mine.map(\.source.id)).sorted())")
        let secure = rows { $0.host == "www.wikipedia.org" && $0.path == "/" && $0.source.id != chromeID }
        Report.check("6.2 curl over HTTPS to the same site as a tab", tls.text.contains("Wikipedia") && secure.count == 1 && secure[0].source.name == "curl" && secure[0].tabID == nil && secure[0].status == 200,
                     secure.map { "\($0.source.id) \($0.status ?? -1)" }.joined(separator: ", "))
        // Independent evidence of who sent what: the user agent.
        let wrong = rows().compactMap { engine.detail($0.id) }.filter { detail in
            guard let agent = value(detail.requestHeaders, "user-agent") else { return detail.summary.source.id != chromeID }
            return (agent.contains("curl/") ? "curl" : agent.contains("Chrome/") ? "Google Chrome" : "?") != detail.summary.source.name
        }
        Report.check("6.3 all traffic: app matches the user agent", wrong.isEmpty, "\(rows().count) requests"
                     + (wrong.isEmpty ? "" : "; wrong: " + wrong.prefix(4).map { "\($0.summary.url.prefix(80)) \($0.summary.source.id) \(value($0.requestHeaders, "user-agent") ?? "no agent")" }.joined(separator: ", ")))
        // Programs that make one request and exit at once, eight at a time.
        let ok = await withTaskGroup(of: Int.self) { group in
            for lane in 0..<8 {
                group.addTask { [self] in
                    var count = 0
                    for n in 0..<8 { if let reply = try? await curl(["\(shop)/short?n=\(lane * 8 + n)"]), reply.status == 0 { count += 1 } }
                    return count
                }
            }
            return await group.reduce(0, +)
        }
        await pause(0.5)
        let short = rows { $0.path.hasPrefix("/short?") }
        let lost = short.filter { $0.source.name != "curl" }
        Report.check("6.4 curl runs of a single request are curl's too", ok == 64 && short.count == 64 && lost.isEmpty, "\(short.count) recorded, \(lost.count) as \(Set(lost.map(\.source.id)).sorted())")
    }

    /// DevTools shows the headers as they leave Chrome, so the check is not passed by a header that never existed.
    private func watch(_ page: Page) async throws -> Box<[(at: Date, tag: String?)]> {
        let log = Box([(at: Date, tag: String?)]())
        tools.listen(page.session) { method, params in
            guard method == "Network.requestWillBeSentExtraInfo", let headers = params["headers"] as? [String: String] else { return }
            log.with { $0.append((Date(), headers.first { $0.key.lowercased() == TabProtocol.header }?.value)) }
        }
        try await tools.send("Network.enable", session: page.session)
        return log
    }

    private func header(_ a: Page) async throws {
        let log = try await watch(a)
        _ = try await a.text("/tagged")
        await until(2) { !log.now.isEmpty }
        try await tools.send("Network.disable", session: a.session)
        Report.check("2.1 Chrome does send the tab header", log.now.count == 1 && log.now[0].tag != nil && log.now[0].tag == token("t=A"), log.now.first?.tag ?? "no header")
        let sites = try await seen()
        let leaked = sites.filter { $0.headers.keys.contains { $0.lowercased() == TabProtocol.header } }
        Report.check("2.2 no test site ever received it", leaked.isEmpty && sites.count > 100, "\(sites.count) requests" + (leaked.isEmpty ? "" : "; leaked to \(leaked.prefix(4).map { $0.host + $0.path })"))
        let all = rows().compactMap { engine.detail($0.id) }
        let recorded = all.filter { ($0.requestHeaders + $0.responseHeaders).contains { $0.name.lowercased() == TabProtocol.header } }
        Report.check("2.3 it is in no recorded headers, which are the ones sent on to public sites", recorded.isEmpty, "\(all.count) exchanges")
        Report.check("2.4 the extension's own requests are not listed", rows { $0.host == "network.monitor" }.isEmpty)
    }

    // MARK: 7

    private func har() throws {
        // Finished exchanges only, so nothing changes in between.
        let chosen = rows { $0.state == .complete }
        let data = try engine.har(chosen.map(\.id))
        try data.write(to: folder.appendingPathComponent("all.har"))
        let log = (try JSONSerialization.jsonObject(with: data) as? [String: Any])?["log"] as? [String: Any]
        let entries = log?["entries"] as? [[String: Any]] ?? []
        func part(_ entry: [String: Any], _ keys: String...) -> Any? { keys.reduce(entry as Any?) { ($0 as? [String: Any])?[$1] } }
        func url(_ entry: [String: Any]) -> String { part(entry, "request", "url") as? String ?? "" }
        Report.check("7.1 HAR 1.2 with one entry per exchange, in order", log?["version"] as? String == "1.2" && !entries.isEmpty && entries.map(url) == chosen.map(\.url), "\(entries.count) entries, \(data.count / 1024) KB")
        let broken = entries.filter { entry in
            !(entry["startedDateTime"] is String && entry["time"] is Double && entry["cache"] is [String: Any]
              && ["send", "wait", "receive"].allSatisfy { (part(entry, "timings", $0) as? Double ?? -1) >= 0 }
              && part(entry, "response", "status") as? Int ?? 0 > 0 && part(entry, "response", "content", "size") is Int && part(entry, "request", "headers") is [[String: String]])
        }
        Report.check("7.2 required fields present everywhere", broken.isEmpty, broken.prefix(3).map(url).joined(separator: ", "))
        func entry(_ path: String) -> [String: Any] { entries.first { url($0).hasSuffix(path) && url($0).contains(".localhost") } ?? [:] }
        Report.check("7.3 POST, compressed text, image, WebSocket and cookies",
                     (part(entry("/post"), "request", "postData", "text") as? String)?.contains("Zoë") == true
                     && (part(entry("/br"), "response", "content", "text") as? String)?.hasPrefix("Compressed text, zażółć") == true
                     && part(entry("/picture.png"), "response", "content", "encoding") as? String == "base64"
                     && (part(entry("/socket"), "_webSocketMessages") as? [Any])?.count == 6
                     && (part(entry("/setcookies"), "response", "cookies") as? [Any])?.count == 3)
        Report.check("7.4 the tab header is not in it", data.range(of: Data(TabProtocol.header.utf8)) == nil)
        let one = try JSONSerialization.jsonObject(with: engine.har([chosen[0].id])) as? [String: Any]
        Report.check("7.5 export of one selected exchange", (one?["log"] as? [String: Any]).flatMap { $0["entries"] as? [Any] }?.count == 1)
    }

    // MARK: 8

    private func tagging(_ a: Page, _ c: Page) async throws {
        let tabA = token("t=A"), tabC = token("t=C")
        try await c.close()
        let start = Date()
        let closed = await until(4) { engine.tabs().contains { $0.id == tabC && !$0.isOpen } }
        Report.check("8.1 a closed tab is marked closed and stays listed; others stay open",
                     closed && engine.tabs().contains { $0.id == tabA && $0.isOpen } && !rows { $0.tabID == tabC }.isEmpty, String(format: "after %.2f s", Date().timeIntervalSince(start)))

        // Three rounds: the extension polls once a second, so one round could be lucky.
        // In front, because Chrome slows down timers in background tabs.
        try await tools.send("Target.activateTarget", ["targetId": a.target])
        var delays: [Double] = [], resumed: [Double] = []
        for round in 1...3 {
            let log = try await watch(a)
            async let ticking = a.eval("(async () => { const end = performance.now() + 4200; let n = 0; while (performance.now() < end) { fetch('/tick?\(round)-' + n++).catch(() => {}); await new Promise(r => setTimeout(r, 40)); } return n; })()")
            await pause(0.5 + 0.3 * Double(round))
            let wasOn = log.now.last?.tag == tabA && tabA != nil
            let off = Date()
            engine.setTabTagging(false)
            _ = try await ticking
            await pause(0.2)
            let after = log.now.filter { $0.at > off }
            let last = after.last { $0.tag != nil }?.at ?? off
            try await tools.send("Network.disable", session: a.session)
            let end = after.last?.at.timeIntervalSince(off) ?? 0
            Report.note("round \(round): on \(wasOn), \(after.count) requests after, until \(String(format: "%.2f", end)) s, last with header at \(String(format: "%.2f", last.timeIntervalSince(off))) s, final \(after.last?.tag ?? "none")")
            delays.append(wasOn && after.count > 20 && end > 2.6 && after.last?.tag == nil ? last.timeIntervalSince(off) : 99)
            // And back on, when the user browses again.
            engine.setTabTagging(true)
            let on = Date()
            var back = false
            while !back, Date().timeIntervalSince(on) < 8 {
                try await a.eval("location.reload()")
                try await a.loaded()
                _ = try await a.text("/again?\(round)")
                back = try await exchange("/again?\(round)").summary.tabID == tabA
                if !back { await pause(0.7) }
            }
            resumed.append(back ? Date().timeIntervalSince(on) : 99)
        }
        Report.check("8.2 Chrome stops sending the header within 2.5 s of setTabTagging(false)", delays.allSatisfy { $0 <= 2.5 }, delays.map { String(format: "%.2f s", $0) }.joined(separator: ", "))
        Report.check("8.3 tagging resumes within 5 s when it is turned on again and the user browses", resumed.allSatisfy { $0 < 5 }, resumed.map { String(format: "%.2f s", $0) }.joined(separator: ", "))
        let leaked = try await seen().filter { $0.headers.keys.contains { $0.lowercased() == TabProtocol.header } }
        Report.check("8.4 still no header at the sites", leaked.isEmpty)
    }

    // MARK: 9

    private func loadCount() async throws -> Int {
        Int(String(decoding: try await directSession.data(from: URL(string: "http://127.0.0.1:\(site)/__loadcount")!).0, as: UTF8.self)) ?? -1
    }

    private func load(_ a: Page) async throws {
        let tabA = token("t=A")
        engine.clear()
        let before = memoryMB(), start = Date()
        let format = ["-Z", "--parallel-max", "40", "-o", "/dev/null", "-w", "%{http_code}\n"]
        async let browser = a.eval("""
            (async () => { let n = 0, ok = 0; const lane = async () => { while (n < 1500) { const r = await fetch('/load?chrome=' + n++, {cache: 'no-store'}); await r.text(); if (r.ok) ok++; } };
              await Promise.all(Array.from({length: 20}, lane)); return ok; })()
            """)
        async let one = curl(format + ["\(shop)/load?one=[1-1500]"])
        async let two = curl(format + ["\(news)/load?two=[1-1500]"])
        let ok = try await (browser as? Int, one.text.split(separator: "\n").filter { $0 == "200" }.count, two.text.split(separator: "\n").filter { $0 == "200" }.count)
        let seconds = Date().timeIntervalSince(start)
        await until(3) { rows { $0.path.hasPrefix("/load?") && $0.state == .pending }.isEmpty }
        let mine = rows { $0.path.hasPrefix("/load?") }
        let received = try await loadCount()
        Report.check("9.1 4500 requests from Chrome and two curls all succeed", ok == (1500, 1500, 1500) && received == 4500, String(format: "%d+%d+%d in %.1f s, %.0f per second", ok.0 ?? -1, ok.1, ok.2, seconds, 4500 / seconds))
        let bad = mine.filter { row in
            let fromChrome = row.path.hasPrefix("/load?chrome")
            return row.state != .complete || row.status != 200 || row.responseSize != 1000 || row.source.id != (fromChrome ? chromeID : "app:/usr/bin/curl") || row.tabID != (fromChrome ? tabA : nil)
        }
        Report.check("9.2 each recorded once with the right app and tab", mine.count == 4500 && Set(mine.map(\.path)).count == 4500 && Set(mine.map(\.seq)).count == 4500 && bad.isEmpty,
                     "\(mine.count) recorded" + (bad.isEmpty ? "" : ", \(bad.count) wrong, such as \(bad[0].path) \(bad[0].source.id) \(bad[0].state) \(bad[0].tabID ?? "no tab")"))
        let growth = memoryMB() - before
        // 4500 bodies of 1000 bytes are 4.5 MB; the rest is bookkeeping, buffers and this test's own copies.
        Report.check("9.3 memory", growth < 100, String(format: "%.0f MB before, %.0f MB more after", before, growth))
        let third = try await curl(format + ["\(shop)/load?three=[1-1500]"]).text.split(separator: "\n").filter { $0 == "200" }.count
        await pause(0.6)
        let newest = rows { $0.path.hasPrefix("/load?three") }.count
        Report.check("9.4 the oldest are dropped at the limit of 5000", third == 1500 && rows().count == 5000 && mirror.now.removed >= 1000 && newest == 1500, "\(third) answered, \(newest) of the newest 1500 kept, \(rows().count) kept, \(mirror.now.removed) dropped")
        let alive = try await a.text("/api/still?t=A").contains("still")
        Report.check("9.5 Chrome and the engine still work", alive && Cleanup.alive(chromePID))
        // Events come in batches, and Chrome may still send something of its own, so compare until both agree at one moment.
        var copy = Mirror(), differences: [String] = []
        await until(5) {
            let now = (rows: Set(rows()), tabs: engine.tabs(), cookies: Set(engine.cookies()))
            copy = mirror.now
            let odd = Set(copy.rows.values).symmetricDifference(now.rows).sorted { $0.seq < $1.seq }
            differences = odd.prefix(4).map { "#\($0.seq) \($0.url.prefix(80)) \($0.state) \($0.source.name)" }
            if copy.tabs != now.tabs { differences.append("tabs") }
            if Set(copy.cookies) != now.cookies { differences.append("cookies") }
            return differences.isEmpty
        }
        Report.check("9.6 the events alone give the UI the same list, tabs and cookies", differences.isEmpty && copy.clears == 1,
                     "\(copy.rows.count) rows, \(copy.tabs.count) tabs, \(copy.cookies.count) cookies" + (differences.isEmpty ? "" : "; different: \(differences)"))
    }
}
