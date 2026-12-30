import Foundation

public enum SourceKind: String, Codable, Sendable { case browser, app, device, unknown }

/// Who sent the traffic: a Mac browser or app, or a phone on the network.
public struct Source: Hashable, Codable, Sendable, Identifiable {
    /// "app:<bundle id or path>", "device:<ip>" or "unknown".
    public var id: String
    public var name: String
    public var kind: SourceKind
    public var bundleID: String?
    /// The .app bundle or executable; used for the icon.
    public var path: String?
    public var ip: String?
    public init(id: String, name: String, kind: SourceKind, bundleID: String? = nil, path: String? = nil, ip: String? = nil) {
        self.id = id; self.name = name; self.kind = kind; self.bundleID = bundleID; self.path = path; self.ip = ip
    }
    public static let unknown = Source(id: "unknown", name: "Unknown", kind: .unknown)
}

/// A browser tab reported by the companion extension.
public struct BrowserTab: Identifiable, Hashable, Sendable {
    /// Token from the tab header, "<extension instance>-<browser tab id>".
    public var id: String
    public var sourceID: String
    public var title: String
    public var url: String
    public var isActive: Bool
    /// Closed tabs stay listed while they still have captured traffic.
    public var isOpen: Bool
    public var openedAt: Date
    public init(id: String, sourceID: String, title: String, url: String, isActive: Bool = false, isOpen: Bool = true, openedAt: Date = Date()) {
        self.id = id; self.sourceID = sourceID; self.title = title; self.url = url
        self.isActive = isActive; self.isOpen = isOpen; self.openedAt = openedAt
    }
}

public struct Header: Hashable, Codable, Sendable {
    public var name: String
    public var value: String
    public init(_ name: String, _ value: String) { self.name = name; self.value = value }
}

public enum ExchangeState: String, Codable, Sendable { case pending, complete, aborted, failed, tlsFailed }

public enum ResourceType: String, Codable, Sendable, CaseIterable {
    case json, html, js, css, image, font, media, text, binary, websocket, other
}

/// Light row for the list: no headers or bodies.
public struct ExchangeSummary: Identifiable, Hashable, Sendable {
    public var id: UUID
    /// Increasing arrival order.
    public var seq: Int
    public var startedAt: Date
    public var source: Source
    /// BrowserTab.id. Nil for apps, browsers without the extension, and background requests.
    public var tabID: String?
    public var method: String
    public var scheme: String
    public var host: String
    public var port: Int
    /// Path including the query string.
    public var path: String
    public var state: ExchangeState = .pending
    public var status: Int?
    public var statusText: String?
    public var mime: String?
    public var type: ResourceType = .other
    public var requestSize: Int = 0
    public var responseSize: Int?
    public var duration: TimeInterval?
    /// Readable reason for aborted, failed or tlsFailed.
    public var error: String?
    public var sentCookies: Int = 0
    public var setCookies: Int = 0
    /// A cookie rule changed this exchange.
    public var modified: Bool = false
    public init(id: UUID = UUID(), seq: Int, startedAt: Date = Date(), source: Source, method: String, scheme: String, host: String, port: Int, path: String) {
        self.id = id; self.seq = seq; self.startedAt = startedAt; self.source = source
        self.method = method; self.scheme = scheme; self.host = host; self.port = port; self.path = path
    }
    public var url: String {
        let standard = (scheme == "https" || scheme == "wss") ? 443 : 80
        let h = host.contains(":") ? "[\(host)]" : host
        return "\(scheme)://\(h)\(port == standard ? "" : ":\(port)")\(path)"
    }
}

public struct Body: Hashable, Sendable {
    /// Decompressed bytes, possibly cut short.
    public var data: Data
    /// Full size in bytes, even when truncated.
    public var size: Int
    public var truncated: Bool
    public init(data: Data, size: Int, truncated: Bool) { self.data = data; self.size = size; self.truncated = truncated }
}

public struct WSMessage: Identifiable, Hashable, Sendable {
    public enum Direction: String, Sendable { case sent, received }
    public var id: UUID
    public var at: Date
    public var direction: Direction
    public var isText: Bool
    public var body: Body
    public init(id: UUID = UUID(), at: Date = Date(), direction: Direction, isText: Bool, body: Body) {
        self.id = id; self.at = at; self.direction = direction; self.isText = isText; self.body = body
    }
}

public struct ExchangeDetail: Identifiable, Sendable {
    public var summary: ExchangeSummary
    public var httpVersion: String?
    /// As sent upstream, after cookie rules.
    public var requestHeaders: [Header] = []
    /// As delivered to the client, after cookie rules.
    public var responseHeaders: [Header] = []
    public var requestBody: Body?
    public var responseBody: Body?
    /// Seconds from the start.
    public var requestSent: TimeInterval?
    public var firstByte: TimeInterval?
    public var messages: [WSMessage] = []
    public var id: UUID { summary.id }
    public init(summary: ExchangeSummary) { self.summary = summary }
}

/// A cookie seen on the wire, unique by source + domain + path + name.
public struct CookieRecord: Identifiable, Hashable, Sendable {
    public var source: Source
    public var name: String
    public var value: String
    /// No leading dot.
    public var domain: String
    public var path: String
    public var expires: Date?
    public var httpOnly: Bool
    public var secure: Bool
    public var sameSite: String?
    /// False if only seen in a Cookie request header, so the other attributes are unknown.
    public var attributesKnown: Bool
    public var firstSeen: Date
    public var lastSeen: Date
    public var lastExchange: UUID
    /// Tabs that sent or received it. Browsers share cookies between tabs, so this is usage, not ownership.
    public var tabIDs: Set<String> = []
    public var id: String { [source.id, domain, path, name].joined(separator: "|") }
    public init(source: Source, name: String, value: String, domain: String, path: String = "/", expires: Date? = nil,
                httpOnly: Bool = false, secure: Bool = false, sameSite: String? = nil, attributesKnown: Bool,
                firstSeen: Date = Date(), lastSeen: Date = Date(), lastExchange: UUID) {
        self.source = source; self.name = name; self.value = value; self.domain = domain; self.path = path
        self.expires = expires; self.httpOnly = httpOnly; self.secure = secure; self.sameSite = sameSite
        self.attributesKnown = attributesKnown; self.firstSeen = firstSeen; self.lastSeen = lastSeen; self.lastExchange = lastExchange
    }
}

/// Cookies are managed on the wire, not in the browser's store.
public struct CookieRule: Identifiable, Hashable, Codable, Sendable {
    public enum Action: String, Codable, Sendable, CaseIterable {
        /// Strip from Cookie request headers and Set-Cookie responses.
        case block
        /// Replace or add the value in Cookie request headers.
        case override
        /// Once: append an expired Set-Cookie to the next matching response so the
        /// browser deletes the cookie, then disable the rule.
        case expire
    }
    public var id: UUID
    public var enabled: Bool
    public var action: Action
    /// Matches this domain and its subdomains. No leading dot.
    public var domain: String
    public var path: String?
    public var name: String
    public var value: String?
    /// Limits the rule to one source.
    public var sourceID: String?
    /// Limits the rule to one browser tab.
    public var tabID: String?
    public init(id: UUID = UUID(), enabled: Bool = true, action: Action, domain: String, path: String? = nil, name: String, value: String? = nil, sourceID: String? = nil, tabID: String? = nil) {
        self.id = id; self.enabled = enabled; self.action = action; self.domain = domain
        self.path = path; self.name = name; self.value = value; self.sourceID = sourceID; self.tabID = tabID
    }
}

public struct Settings: Hashable, Codable, Sendable {
    public var port: Int = 9099
    /// Listen on the network so phones can connect. Off = 127.0.0.1 only.
    public var allowLAN: Bool = false
    /// Tunnelled without decryption (certificate-pinned apps).
    /// "*.example.com" matches example.com and all its subdomains; case-insensitive.
    public var passthroughHosts: [String] = Settings.defaultPassthroughHosts
    public var maxExchanges: Int = 5000
    public init() {}

    /// Apple services that pin certificates and break when decrypted.
    public static let defaultPassthroughHosts = [
        "*.push.apple.com", "*.icloud.com", "*.itunes.apple.com", "*.apps.apple.com",
        "*.mzstatic.com", "*.cdn-apple.com", "gs.apple.com", "gsa.apple.com",
        "identity.apple.com", "ocsp.apple.com", "ocsp2.apple.com",
    ]

    public static func host(_ host: String, matches pattern: String) -> Bool {
        let h = host.lowercased(), p = pattern.lowercased().trimmingCharacters(in: .whitespaces)
        guard p.hasPrefix("*.") else { return h == p }
        return h == p.dropFirst(2) || h.hasSuffix(p.dropFirst(1))
    }
    public func isPassthrough(_ host: String) -> Bool {
        passthroughHosts.contains { Settings.host(host, matches: $0) }
    }
}

public enum EngineEvent: Sendable {
    /// Batched inserts and updates, by id.
    case exchanges([ExchangeSummary])
    case removed([UUID])
    case cleared
    /// Full snapshots.
    case cookies([CookieRecord])
    case rules([CookieRule])
    case tabs([BrowserTab])
}

public struct UserFacingError: LocalizedError, Sendable {
    public var message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}
