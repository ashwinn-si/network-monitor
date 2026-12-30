import Foundation

public struct SystemStatus: Equatable, Sendable {
    public var running = false
    public var paused = false
    /// Is macOS currently pointed at our proxy?
    public var systemProxy = false
    public var certificateTrusted = false
    public var certificateFingerprint = ""
    public var lanAddresses: [String] = []
    public var settings = Settings()
    /// For example, the port is in use.
    public var error: String?
    public init() {}
}

/// Everything the UI can ask for. The App target implements it; MonitorUI has a mock.
/// Throwing methods throw errors whose localizedDescription can be shown as is.
@MainActor
public protocol MonitorAPI: AnyObject {
    var status: SystemStatus { get }
    /// Called on the main actor.
    var onStatus: ((SystemStatus) -> Void)? { get set }
    var onEvent: ((EngineEvent) -> Void)? { get set }

    func exchanges() -> [ExchangeSummary]
    func detail(_ id: UUID) async -> ExchangeDetail?
    func clear()
    func setPaused(_ paused: Bool)
    func updateSettings(_ settings: Settings) async throws

    func tabs() -> [BrowserTab]
    func cookies() -> [CookieRecord]
    func cookieRules() -> [CookieRule]
    func saveCookieRule(_ rule: CookieRule)
    func deleteCookieRule(_ id: UUID)

    /// May show the macOS password dialog.
    func setSystemProxy(_ enabled: Bool) async throws
    func setCertificateTrusted(_ trusted: Bool) async throws
    func revealCertificate()
    /// Shows the companion extension folder in Finder, for "Load unpacked".
    func revealExtension()
    /// Opens an isolated Chrome window that uses the proxy. No system changes.
    func launchCaptureBrowser() async throws
    /// Shows a save panel; nil exports everything.
    func exportHAR(_ ids: [UUID]?) async throws
}

/// Protocol between the companion browser extension and the proxy.
public enum TabProtocol {
    /// Request header added by the extension. The proxy always removes it.
    public static let header = "x-network-monitor-tab"
    /// GET: is capture live, and which hosts must not be tagged.
    public static let configURL = "http://network.monitor/extension/config"
    /// POST: full snapshot of open tabs.
    public static let tabsURL = "http://network.monitor/extension/tabs"
}

public enum PhoneSetup {
    /// Served by the proxy itself, so it only works once the phone uses the proxy.
    public static let setupURL = "http://network.monitor/"
    public static let certificateURL = "http://network.monitor/cert"
}
