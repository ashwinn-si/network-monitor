import Core
import Foundation

public struct ClientConnection: Sendable {
    public var remoteIP: String
    public var remotePort: Int
    public var localPort: Int
    /// Known for other devices only; Mac apps are identified by their socket.
    public var userAgent: String?
    public init(remoteIP: String, remotePort: Int, localPort: Int, userAgent: String? = nil) {
        self.remoteIP = remoteIP
        self.remotePort = remotePort
        self.localPort = localPort
        self.userAgent = userAgent
    }
}

public typealias SourceResolver = @Sendable (ClientConnection) async -> Source

/// The capturing proxy. `onEvent` is called on a background queue, one event at a time.
public final class ProxyEngine: Sendable {
    let shared: ProxyContext
    private let listener: Listener

    public convenience init(ca: CertificateAuthority, settings: Settings, rules: [CookieRule],
                            resolver: @escaping SourceResolver, onEvent: @escaping @Sendable (EngineEvent) -> Void) {
        self.init(ca: ca, settings: settings, rules: rules, resolver: resolver, options: EngineOptions(), onEvent: onEvent)
    }

    init(ca: CertificateAuthority, settings: Settings, rules: [CookieRule], resolver: @escaping SourceResolver,
         options: EngineOptions, onEvent: @escaping @Sendable (EngineEvent) -> Void) {
        shared = ProxyContext(ca: ca, settings: settings, rules: rules, resolver: resolver, options: options, onEvent: onEvent)
        listener = Listener(shared: shared)
    }

    /// Does nothing when already listening.
    public func start() async throws { try await listener.start() }

    /// Also ends open connections. Captured data stays.
    public func stop() async { await listener.stop() }

    /// Whether the port is open right now. After a failed rebind the old one still is.
    public var isListening: Bool { listener.isListening }

    /// Rebinds only when port or LAN access change. If that fails, everything stays as it was.
    /// While not listening the settings are only stored, for the next `start()`.
    public func apply(_ settings: Settings) async throws { try await listener.apply(settings) }

    /// The port in use, nil while stopped.
    var port: Int? { shared.listeningPort }

    /// While paused, traffic flows and cookie rules apply, but nothing is recorded.
    public var isPaused: Bool { shared.store.isPaused }
    public func setPaused(_ paused: Bool) { shared.store.isPaused = paused }

    /// While false the companion extension is told to stop marking requests. Known tabs are kept.
    public func setTabTagging(_ enabled: Bool) { shared.tabTagging = enabled }

    public func exchanges() -> [ExchangeSummary] { shared.store.exchanges() }
    public func detail(_ id: UUID) -> ExchangeDetail? { shared.store.detail(id) }
    /// Forgets captured traffic. Cookies, rules and open tabs stay.
    public func clear() { shared.store.clear() }
    public func tabs() -> [BrowserTab] { shared.store.tabs() }

    public func cookies() -> [CookieRecord] { shared.store.cookies() }
    public func rules() -> [CookieRule] { shared.rules.all }
    public func saveRule(_ rule: CookieRule) { shared.rules.save(rule) }
    public func deleteRule(_ id: UUID) { shared.rules.delete(id) }

    /// HAR 1.2. Nil exports everything. Contains cookies and tokens.
    public func har(_ ids: [UUID]?) throws -> Data {
        let wanted = ids.map(Set.init)
        let rows = exchanges().filter { wanted?.contains($0.id) ?? true }
        return try HARWriter.write(rows.lazy.map(\.id)) { self.detail($0) }
    }
}
