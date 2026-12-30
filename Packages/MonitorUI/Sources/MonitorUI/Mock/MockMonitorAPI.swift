import AppKit
import Core
import Foundation

/// Realistic pretend traffic for previews and tests. Touches neither the network nor the system.
@MainActor
public final class MockMonitorAPI: MonitorAPI {
    public private(set) var status = SystemStatus() { didSet { if status != oldValue { onStatus?(status) } } }
    public var onStatus: ((SystemStatus) -> Void)?
    public var onEvent: ((EngineEvent) -> Void)?

    /// Makes the throwing methods fail, to try the error messages.
    package var failure: UserFacingError?

    /// Sets the state directly, as if the setup had already been done.
    package func preset(_ change: (inout SystemStatus) -> Void) { change(&status) }

    private var details: [UUID: ExchangeDetail] = [:]
    private var order: [UUID] = []
    private var tabList: [BrowserTab] = []
    private var cookieJar: [CookieRecord.ID: CookieRecord] = [:]
    private var rules: [CookieRule] = []
    private var seq = 0
    private var random = SplitMix(state: 42)
    private var timer: Task<Void, Never>?

    public convenience init() { self.init(backlog: 180, perSecond: 4) }

    /// `perSecond: 0` gives fixed content.
    package init(backlog: Int, perSecond: Double) {
        status.running = true
        status.certificateFingerprint = (0..<32).map { String(format: "%02X", ($0 * 37 + 11) % 256) }.joined(separator: ":")
        status.lanAddresses = ["192.168.1.24"]
        guard backlog > 0 || perSecond > 0 else { return }
        tabList = Self.tabs
        let start = Date().addingTimeInterval(-Double(backlog) * 0.4)
        for i in 0..<backlog { add(next(at: start.addingTimeInterval(Double(i) * 0.4), finished: true)) }
        rules = [
            CookieRule(action: .override, domain: "shop.example.com", name: "currency", value: "EUR", sourceID: Self.chrome.id, tabID: "c1-12"),
            CookieRule(enabled: false, action: .block, domain: "metrics.example.net", name: "_track"),
        ]
        guard perSecond > 0 else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1 / perSecond))
                self?.tick()
            }
        }
    }

    deinit { timer?.cancel() }

    // MARK: MonitorAPI

    public func exchanges() -> [ExchangeSummary] { order.compactMap { details[$0]?.summary } }
    public func detail(_ id: UUID) async -> ExchangeDetail? { details[id] }

    public func clear() {
        details.removeAll()
        order.removeAll()
        cookieJar.removeAll()
        tabList.removeAll { !$0.isOpen }
        onEvent?(.cleared)
        onEvent?(.cookies([]))
        onEvent?(.tabs(tabList))
    }

    public func setPaused(_ paused: Bool) { status.paused = paused }

    public func updateSettings(_ settings: Core.Settings) async throws {
        try await pretend()
        if settings.port == 8080 { throw UserFacingError("Port 8080 is already used by another app. Choose a different port.") }
        status.settings = settings
    }

    public func tabs() -> [BrowserTab] { tabList }
    public func cookies() -> [CookieRecord] { Array(cookieJar.values) }
    public func cookieRules() -> [CookieRule] { rules }

    public func saveCookieRule(_ rule: CookieRule) {
        if let i = rules.firstIndex(where: { $0.id == rule.id }) { rules[i] = rule } else { rules.append(rule) }
        onEvent?(.rules(rules))
    }

    public func deleteCookieRule(_ id: UUID) {
        rules.removeAll { $0.id == id }
        onEvent?(.rules(rules))
    }

    public func setSystemProxy(_ enabled: Bool) async throws { try await pretend(); status.systemProxy = enabled }
    public func setCertificateTrusted(_ trusted: Bool) async throws { try await pretend(); status.certificateTrusted = trusted }
    public func revealCertificate() {}
    public func revealExtension() {}
    public func launchCaptureBrowser() async throws { try await pretend() }
    public func exportHAR(_ ids: [UUID]?) async throws { try await pretend() }

    private func pretend() async throws {
        try await Task.sleep(for: .milliseconds(200))
        if let failure { throw failure }
    }

    // MARK: Traffic

    private func tick() {
        guard !status.paused else { return }
        var detail = next(at: Date(), finished: false)
        let finished = detail
        detail.summary.state = .pending
        detail.summary.status = nil
        detail.summary.duration = nil
        detail.summary.responseSize = nil
        detail.responseHeaders = []
        detail.responseBody = nil
        detail.firstByte = nil
        add(detail)
        onEvent?(.exchanges([detail.summary]))
        let id = detail.id
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(min(finished.summary.duration ?? 0.3, 3)))
            guard let self, self.details[id] != nil else { return }
            self.details[id] = finished
            self.record(finished)
            self.onEvent?(.exchanges([finished.summary]))
            self.onEvent?(.cookies(self.cookies()))
        }
        let extra = order.count - status.settings.maxExchanges
        if extra > 0 {
            let old = Array(order.prefix(extra))
            order.removeFirst(extra)
            for id in old { details[id] = nil }
            onEvent?(.removed(old))
        }
    }

    private func add(_ detail: ExchangeDetail) {
        details[detail.id] = detail
        order.append(detail.id)
        if detail.summary.state != .pending { record(detail) }
    }

    private func record(_ detail: ExchangeDetail) {
        let s = detail.summary
        func put(_ name: String, _ value: String, set: SetCookie?) {
            var cookie = CookieRecord(source: s.source, name: name, value: value, domain: s.host, attributesKnown: set != nil,
                                      firstSeen: s.startedAt, lastSeen: s.startedAt, lastExchange: s.id)
            if let old = cookieJar[cookie.id] {
                if set == nil { cookie = old; cookie.lastSeen = s.startedAt } else { cookie.firstSeen = old.firstSeen; cookie.tabIDs = old.tabIDs }
            }
            if let set {
                let flags = set.attributes.map { $0.lowercased() }
                cookie.secure = flags.contains("secure")
                cookie.httpOnly = flags.contains("httponly")
                cookie.sameSite = set.attributes.first { $0.hasPrefix("SameSite=") }.map { String($0.dropFirst(9)) }
                if flags.contains(where: { $0.hasPrefix("max-age") }) { cookie.expires = s.startedAt.addingTimeInterval(86_400 * 180) }
            }
            if let tab = s.tabID { cookie.tabIDs.insert(tab) }
            cookieJar[cookie.id] = cookie
        }
        for field in HTTPParsing.requestCookies(detail.requestHeaders) { put(field.name, field.value, set: nil) }
        for cookie in HTTPParsing.responseCookies(detail.responseHeaders) { put(cookie.name, cookie.value, set: cookie) }
    }

    // MARK: Content

    private static func app(_ name: String, _ kind: SourceKind, _ id: String) -> Source {
        Source(id: "app:\(id)", name: name, kind: kind, bundleID: id)
    }
    static let chrome = app("Google Chrome", .browser, "com.google.Chrome")
    static let arc = app("Arc", .browser, "company.thebrowser.Browser")
    static let safari = app("Safari", .browser, "com.apple.Safari")
    static let brave = app("Brave Browser", .browser, "com.brave.Browser")
    static let slack = app("Slack", .app, "com.tinyspeck.slackmacgap")
    static let curl = Source(id: "app:/usr/bin/curl", name: "curl", kind: .app, path: "/usr/bin/curl")
    static let iPhone = Source(id: "device:192.168.1.57", name: "iPhone", kind: .device, ip: "192.168.1.57")

    private static let tabs: [BrowserTab] = {
        func tab(_ id: String, _ source: Source, _ title: String, _ url: String, active: Bool = false, open: Bool = true, _ age: Double) -> BrowserTab {
            BrowserTab(id: id, sourceID: source.id, title: title, url: url, isActive: active, isOpen: open, openedAt: Date().addingTimeInterval(-age))
        }
        return [
            tab("c1-12", chrome, "Trail Running Shoes – Example Shop", "https://shop.example.com/shoes/trail", active: true, 900),
            tab("c1-15", chrome, "Orders dashboard", "https://admin.example.com/orders", 700),
            tab("c1-18", chrome, "Weather radar", "https://weather.example.org/radar", 500),
            tab("c1-9", chrome, "Release notes", "https://docs.example.com/releases", open: false, 1200),
            tab("a7-3", arc, "Team board", "https://board.example.io/team/42", active: true, 800),
            tab("a7-4", arc, "Inbox (3)", "https://mail.example.io/inbox", 600),
        ]
    }()

    private struct Template {
        var source: Source, tab: String?, method = "GET", host: String, path: String, status = 200, type: ResourceType, mime: String
        var state = ExchangeState.complete
        var error: String?
        var weight = 2
    }

    private static let templates: [Template] = [
        Template(source: chrome, tab: "c1-12", host: "shop.example.com", path: "/shoes/trail", type: .html, mime: "text/html; charset=utf-8"),
        Template(source: chrome, tab: "c1-12", host: "shop.example.com", path: "/api/v2/products?category=trail&size=42&sort=price%20asc&page=1", type: .json, mime: "application/json; charset=utf-8", weight: 5),
        Template(source: chrome, tab: "c1-12", method: "POST", host: "shop.example.com", path: "/api/v2/cart", status: 201, type: .json, mime: "application/json"),
        Template(source: chrome, tab: "c1-12", host: "cdn.example.com", path: "/assets/app.8f3c21.js", type: .js, mime: "application/javascript"),
        Template(source: chrome, tab: "c1-12", host: "cdn.example.com", path: "/assets/app.8f3c21.css", type: .css, mime: "text/css"),
        Template(source: chrome, tab: "c1-12", host: "images.example.com", path: "/shoes/trail-1.png", type: .image, mime: "image/png", weight: 4),
        Template(source: chrome, tab: "c1-12", host: "metrics.example.net", path: "/collect?event=view&id=88121", status: 204, type: .other, mime: ""),
        Template(source: chrome, tab: "c1-15", host: "admin.example.com", path: "/api/orders/export", type: .json, mime: "application/json"),
        Template(source: chrome, tab: "c1-15", method: "PATCH", host: "admin.example.com", path: "/api/orders/10293", status: 422, type: .json, mime: "application/json"),
        Template(source: chrome, tab: "c1-15", host: "admin.example.com", path: "/live", status: 101, type: .websocket, mime: "", weight: 1),
        Template(source: chrome, tab: "c1-15", method: "DELETE", host: "admin.example.com", path: "/api/orders/10277", status: 500, type: .json, mime: "application/json", weight: 1),
        Template(source: chrome, tab: "c1-18", host: "weather.example.org", path: "/tiles/7/66/41.png", status: 304, type: .image, mime: "image/png"),
        Template(source: chrome, tab: "c1-9", host: "docs.example.com", path: "/releases", type: .html, mime: "text/html", weight: 1),
        Template(source: chrome, tab: nil, host: "update.example.com", path: "/service/check", type: .json, mime: "application/json", weight: 1),
        Template(source: arc, tab: "a7-3", method: "POST", host: "board.example.io", path: "/graphql", type: .json, mime: "application/json", weight: 4),
        Template(source: arc, tab: "a7-3", host: "board.example.io", path: "/fonts/text.woff2", type: .font, mime: "font/woff2", weight: 1),
        Template(source: arc, tab: "a7-4", method: "POST", host: "mail.example.io", path: "/login", status: 302, type: .html, mime: "text/html", weight: 1),
        Template(source: arc, tab: "a7-4", host: "mail.example.io", path: "/api/threads?folder=inbox&limit=50", type: .json, mime: "application/json"),
        Template(source: safari, tab: nil, host: "news.example.org", path: "/", type: .html, mime: "text/html"),
        Template(source: safari, tab: nil, host: "news.example.org", path: "/img/lead.png", type: .image, mime: "image/png"),
        Template(source: safari, tab: nil, host: "video.example.org", path: "/clip/segment-14.m4s", type: .media, mime: "video/mp4", state: .aborted, error: "The browser closed the connection before the response finished.", weight: 1),
        Template(source: brave, tab: nil, host: "search.example.com", path: "/?q=network+monitor", type: .html, mime: "text/html", weight: 1),
        Template(source: slack, tab: nil, method: "POST", host: "chat.example.com", path: "/api/conversations.history", type: .json, mime: "application/json"),
        Template(source: slack, tab: nil, host: "wss.example.com", path: "/?ticket=8231", status: 101, type: .websocket, mime: "", weight: 1),
        Template(source: curl, tab: nil, host: "localhost", path: "/health", type: .text, mime: "text/plain", weight: 1),
        Template(source: curl, tab: nil, host: "missing.example.invalid", path: "/", type: .other, mime: "", state: .failed, error: "The server missing.example.invalid could not be found.", weight: 1),
        Template(source: iPhone, tab: nil, host: "api.example.app", path: "/v1/feed?cursor=eyJpZCI6OTF9", type: .json, mime: "application/json"),
        Template(source: iPhone, tab: nil, method: "CONNECT", host: "bank.example.com", path: "", type: .other, mime: "", state: .tlsFailed, error: "The app rejected this app’s certificate. It probably accepts only its own.", weight: 2),
    ]
    private static let deck = templates.indices.flatMap { Array(repeating: $0, count: templates[$0].weight) }

    private func pick(_ range: ClosedRange<Double>) -> Double { Double.random(in: range, using: &random) }

    private func next(at date: Date, finished: Bool) -> ExchangeDetail {
        seq += 1
        let t = Self.templates[Self.deck.randomElement(using: &random)!]
        let isSocket = t.type == .websocket
        let isLocal = t.host == "localhost"
        var s = ExchangeSummary(seq: seq, startedAt: date, source: t.source, method: t.method,
                                scheme: isSocket ? "wss" : isLocal ? "http" : "https", host: t.host, port: isLocal ? 3000 : 443, path: t.path)
        s.tabID = t.tab
        s.type = t.type
        s.mime = t.mime.isEmpty ? nil : String(t.mime.prefix { $0 != ";" })
        s.state = t.state
        s.error = t.error
        let duration = pick(0.02...0.6) * (t.type == .media ? 4 : 1)
        s.duration = duration
        var detail = ExchangeDetail(summary: s)
        guard t.state == .complete || t.state == .aborted else { return detail }

        detail.httpVersion = "HTTP/1.1"
        var request = [Header("Host", isLocal ? "localhost:3000" : t.host), Header("User-Agent", t.source.kind == .browser ? "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36" : "\(t.source.name)/5.2"),
                       Header("Accept", t.type == .json ? "application/json" : "*/*"), Header("Accept-Encoding", "gzip, deflate, br"), Header("Accept-Language", "en-GB,en;q=0.9")]
        let site = t.source.kind == .browser && !["cdn.example.com", "images.example.com"].contains(t.host)
        if site {
            var cookies = "session=s%3A9f2c71e0a4.Q0tq; theme=dark"
            if t.host == "shop.example.com" { cookies += "; currency=EUR; cart=3"; s.modified = true }
            if t.host == "metrics.example.net" { cookies = "_track=u-5512087" }
            request.append(Header("Cookie", cookies))
            s.sentCookies = cookies.split(separator: ";").count
        }
        if let body = MockBodies.request(t.host, t.path, t.method) {
            request += [Header("Content-Type", body.mime), Header("Content-Length", String(body.data.count))]
            detail.requestBody = Body(data: body.data, size: body.data.count, truncated: false)
            s.requestSize = body.data.count
        }
        detail.requestHeaders = request
        detail.requestSent = duration * 0.2
        detail.firstByte = duration * 0.75

        s.status = t.status
        var response = [Header("Date", "Tue, 29 Dec 2026 10:14:0\(seq % 10) GMT"), Header("Server", "nginx")]
        if !t.mime.isEmpty { response.append(Header("Content-Type", t.mime)) }
        if isSocket { response = [Header("Upgrade", "websocket"), Header("Connection", "Upgrade")] }
        if t.status == 302 { response.append(Header("Location", "/inbox")) }
        if site, t.type == .html {
            response += [Header("Set-Cookie", "session=s%3A9f2c71e0a4.Q0tq; Path=/; HttpOnly; Secure; SameSite=Lax"),
                         Header("Set-Cookie", "theme=dark; Path=/; Max-Age=15552000; SameSite=Lax")]
            s.setCookies = 2
        }
        if t.host == "metrics.example.net" { response.append(Header("Set-Cookie", "_track=u-5512087; Path=/; Max-Age=15552000; Secure; SameSite=None")); s.setCookies = 1 }
        let body = [204, 304, 101].contains(t.status) ? Data() : MockBodies.response(t.type, t.host, t.path, t.status)
        if !body.isEmpty { response.append(Header("Content-Length", String(body.count))) }
        response.append(Header("Cache-Control", t.type == .json ? "no-store" : "public, max-age=3600"))
        detail.responseHeaders = response
        let cut = t.type == .media
        if !body.isEmpty { detail.responseBody = Body(data: body, size: cut ? 4_200_000 : body.count, truncated: cut) }
        s.responseSize = cut ? 4_200_000 : body.count
        if isSocket {
            s.duration = 42
            detail.messages = MockBodies.messages(from: date)
            s.responseSize = detail.messages.reduce(0) { $0 + $1.body.size }
        }
        detail.summary = s
        return detail
    }
}

struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

@MainActor
private enum MockBodies {
    static func request(_ host: String, _ path: String, _ method: String) -> (mime: String, data: Data)? {
        switch (host, method) {
        case ("shop.example.com", "POST"): ("application/json", Data(#"{"productId":"tr-204","size":42,"quantity":1,"note":"It's a gift"}"#.utf8))
        case ("admin.example.com", "PATCH"): ("application/json", Data(#"{"status":"shipped","carrier":null}"#.utf8))
        case ("board.example.io", "POST"): ("application/json", Data(#"{"operationName":"Board","variables":{"id":"42"},"query":"query Board($id: ID!) { board(id: $id) { title cards { id title } } }"}"#.utf8))
        case ("mail.example.io", "POST"): ("application/x-www-form-urlencoded", Data("email=sam%40example.io&password=correct+horse&remember=on".utf8))
        case ("chat.example.com", "POST"): ("application/json", Data(#"{"channel":"C024","limit":28}"#.utf8))
        default: nil
        }
    }

    static func response(_ type: ResourceType, _ host: String, _ path: String, _ status: Int) -> Data {
        switch type {
        case .json where status == 422: Data(#"{"error":{"code":"invalid_carrier","message":"carrier must be set when status is \"shipped\"","fields":["carrier"]}}"#.utf8)
        case .json where status >= 500: Data(#"{"error":"internal","requestId":"7f1c-22ab"}"#.utf8)
        case .json where path.hasSuffix("export"): large
        case .json where host == "shop.example.com": products
        case .json: Data(#"{"ok":true,"items":[{"id":91,"title":"First","unread":false},{"id":92,"title":"Second","unread":true}],"next":null,"took":0.0132}"#.utf8)
        case .html: Data("<!doctype html>\n<html lang=\"en\">\n<head>\n  <title>\(host)</title>\n  <script src=\"/app.js\"></script>\n</head>\n<body>\n  <main id=\"root\"></main>\n</body>\n</html>\n".utf8)
        case .js: script
        case .css: Data("body{margin:0;font:16px/1.5 system-ui}\n.card{border-radius:8px;padding:16px}\n".utf8)
        case .image: png
        case .font, .media, .binary: Data((0..<90_000).map { UInt8(truncatingIfNeeded: $0 &* 31 ^ $0 >> 3) })
        case .text: Data("ok\n".utf8)
        case .websocket, .other: Data()
        }
    }

    static let products = Data("""
    {"total":128,"page":1,"filters":{"category":"trail","size":42},"products":[\((1...12).map {
        #"{"id":"tr-\#(200 + $0)","name":"Ridge Runner \#($0)","price":{"amount":\#(89 + $0).50,"currency":"EUR"},"sizes":[40,41,42,43],"inStock":\#($0 % 3 != 0),"description":"Light trail shoe with a grippy outsole, a wide toe box and a 6 mm drop.","rating":4.\#($0 % 10)}"#
    }.joined(separator: ","))]}
    """.utf8)

    static let large = Data(("[" + (1...12_000).map {
        #"{"id":\#($0),"customer":"Customer \#($0)","email":"c\#($0)@example.com","total":\#($0 % 900).25,"paid":\#($0 % 4 != 0),"lines":[{"sku":"A-\#($0 % 77)","qty":\#($0 % 5 + 1)}]}"#
    }.joined(separator: ",") + "]").utf8)

    static let script = Data(("(()=>{" + String(repeating: "const a=e=>t(e,{passive:!0}),n=()=>r.map(o=>o.id);", count: 6000) + "})();").utf8)

    static let png: Data = {
        let size = 480, height = 300
        guard let context = CGContext(data: nil, width: size, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return Data() }
        context.setFillColor(CGColor(red: 0.80, green: 0.88, blue: 0.93, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size, height: height))
        for (i, shade) in [0.62, 0.48, 0.34].enumerated() {
            context.setFillColor(CGColor(red: shade * 0.7, green: shade, blue: shade * 0.8, alpha: 1))
            let base = Double(150 - i * 45)
            context.move(to: .zero)
            for x in stride(from: 0, through: size, by: 40) { context.addLine(to: CGPoint(x: Double(x), y: base + Double((x / 40 + i) % 3) * 26)) }
            context.addLine(to: CGPoint(x: size, y: 0))
            context.fillPath()
        }
        return context.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) } ?? Data()
    }()

    static func messages(from date: Date) -> [WSMessage] {
        (0..<24).map { i in
            let sent = i % 4 == 0
            let text = sent ? #"{"type":"ping","n":\#(i)}"# : #"{"type":"order.updated","order":{"id":\#(10_200 + i),"status":"packed","total":\#(20 + i).90}}"#
            let data = i == 9 ? Data([0, 1, 2, 250, 251, 252]) : Data(text.utf8)
            return WSMessage(at: date.addingTimeInterval(Double(i) * 1.7), direction: sent ? .sent : .received, isText: i != 9, body: Body(data: data, size: data.count, truncated: false))
        }
    }
}
