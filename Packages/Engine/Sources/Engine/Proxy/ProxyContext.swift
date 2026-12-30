import Core
import Foundation
import NIOCore

struct EngineOptions: Sendable {
    var limits = CaptureLimits()
    /// How long a tunnel may stay silent before the server gets a chance to speak first.
    var silence = TimeAmount.milliseconds(300)
    /// How long a request may wait to learn its source when a rule depends on it.
    var sourceWait = TimeAmount.seconds(1)
    /// How long the first request of a local connection may wait for its source in any case. The
    /// program can only be found while its socket is open, and short-lived ones exit with the answer.
    var firstWait = TimeAmount.milliseconds(200)
    var connectTimeout = TimeAmount.seconds(15)
    var lookupTimeout = TimeAmount.seconds(15)
    /// Blocking; replaced in tests.
    var lookup: NameLookup.Function = NameLookup.system
    var lookupThreads = 64
    var handshakeTimeout = TimeAmount.seconds(20)
    /// How long to let the client finish after our last byte.
    var linger = TimeAmount.seconds(3)
    /// A client that ended its side may still read, or may be gone: TCP cannot tell. After this
    /// long without traffic it is taken as gone.
    var halfClosedIdle = TimeAmount.seconds(30)
    /// The extension reports every 10 s; after this long without a report its browser is gone.
    var tabReportTimeout: TimeInterval = 30
    /// Tests only: more roots for upstream servers. Verification itself cannot be turned off.
    var extraRootsDER: [[UInt8]] = []
}

/// What all connections of one engine share.
final class ProxyContext: Sendable {
    static let controlHost = "network.monitor"

    let ca: CertificateAuthority
    let leaves: LeafCertificates
    let upstreamTLS: UpstreamTLS?
    let names: NameLookup
    let store: CaptureStore
    let rules: RuleBook
    let resolver: SourceResolver
    let options: EngineOptions
    /// While false the extension endpoints answer 503, so the extension stops marking requests.
    var tabTagging: Bool {
        get { store.expectsTabReports }
        set { store.expectsTabReports = newValue }
    }
    private let current: Locked<Settings>
    private let port = Locked<Int?>(nil)

    init(ca: CertificateAuthority, settings: Settings, rules: [CookieRule], resolver: @escaping SourceResolver,
         options: EngineOptions, onEvent: @escaping @Sendable (EngineEvent) -> Void) {
        self.ca = ca
        self.resolver = resolver
        self.options = options
        names = NameLookup(options.lookup, threads: options.lookupThreads, limit: options.lookupTimeout)
        leaves = LeafCertificates(ca: ca)
        upstreamTLS = try? UpstreamTLS(extraRootsDER: options.extraRootsDER)
        store = CaptureStore(maxExchanges: settings.maxExchanges, limits: options.limits, tabReportTimeout: options.tabReportTimeout, onEvent: onEvent)
        self.rules = RuleBook(rules, store: store)
        current = Locked(settings)
    }

    var settings: Settings {
        get { current.with { $0 } }
        set { current.with { $0 = newValue } }
    }
    /// The port we listen on, nil when stopped.
    var listeningPort: Int? {
        get { port.with { $0 } }
        set { port.with { $0 = newValue } }
    }

    func isPassthrough(_ host: String) -> Bool { current.with { $0.isPassthrough(host) } }

    /// Requests to ourselves would loop. Names that resolve to this Mac are caught after connecting.
    func isSelf(_ host: String, _ port: Int) -> Bool {
        port == listeningPort && (HostName.isLoopback(host) || host == "0.0.0.0" || host == "::")
    }
}

/// Where a request goes.
struct Destination: Equatable, Sendable {
    /// Name for display, certificates and SNI.
    var host: String
    var port: Int
    var tls: Bool
    /// What to connect to; an IP address when the client resolved the name itself.
    var address: String

    init(host: String, port: Int, tls: Bool, address: String? = nil) {
        self.host = host
        self.port = port
        self.tls = tls
        self.address = address ?? host
    }
}
