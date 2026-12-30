# Architecture

Native macOS app (Swift 6, SwiftUI, macOS 15+). A local HTTPS-intercepting proxy
captures traffic from any browser, Mac app or phone that uses it. Every browser,
app and device gets its own workspace (traffic and cookies) and can open in its own
window. Browsers are further split by tab.

| Package | Job |
|---|---|
| `Packages/Core` | Shared models and the `MonitorAPI` protocol. The contract: change only through the integrator. |
| `Packages/Engine` | SwiftNIO proxy, certificates, exchange store, cookies, HAR |
| `Packages/MacSystem` | System proxy, certificate trust, app identification, browser launch |
| `Packages/MonitorUI` | SwiftUI views, with a mock `MonitorAPI` |
| `Extension` | Companion extension for Chromium browsers (Chrome, Arc, Brave, Edge): identifies tabs |
| `App` | Entry point; implements `MonitorAPI` by joining the others |

## Interfaces

```swift
// Engine
public struct ClientConnection: Sendable { remoteIP: String; remotePort: Int; localPort: Int; userAgent: String? }
public typealias SourceResolver = @Sendable (ClientConnection) async -> Source
public struct CertificateAuthority: Sendable {
    public static func loadOrCreate(in directory: URL) throws -> CertificateAuthority
    public let certificatePEM: String; public let certificateURL: URL
    public let fingerprint: String        // SHA-256, colon-separated hex
    public let spkiSHA256Base64: String   // for Chrome's SPKI flag
}
public final class ProxyEngine: Sendable {
    public init(ca: CertificateAuthority, settings: Settings, rules: [CookieRule],
                resolver: @escaping SourceResolver, onEvent: @escaping @Sendable (EngineEvent) -> Void)
    public func start() async throws; public func stop() async
    public func apply(_ settings: Settings) async throws   // rebinds if needed, keeps data
    public var isPaused: Bool { get }; public func setPaused(_: Bool)
    public func exchanges() -> [ExchangeSummary]; public func detail(_: UUID) -> ExchangeDetail?
    public func clear()
    public func tabs() -> [BrowserTab]
    public func setTabTagging(_ enabled: Bool)   // false: extension endpoints answer 503; header still stripped
    public func cookies() -> [CookieRecord]; public func rules() -> [CookieRule]
    public func saveRule(_: CookieRule); public func deleteRule(_: UUID)
    public func har(_ ids: [UUID]?) throws -> Data
}

// MacSystem
public final class SystemProxy: Sendable {
    public init(stateFile: URL)
    public func enable(port: Int) async throws   // snapshots previous settings first
    public func disable() async throws           // restores them
    public func disableSync()                    // on app termination
    public func isEnabled(port: Int) -> Bool
    public func recover() async                  // at launch, after a crash
}
public enum CertificateTrust {
    public static func isTrusted(_ certificate: URL) async -> Bool
    public static func trust(_ certificate: URL) async throws
    public static func untrust(_ certificate: URL) async throws
}
public final class SourceIdentifier: Sendable {
    public init()
    public func source(remoteIP: String, remotePort: Int, localPort: Int, userAgent: String?) async -> Source
}
public enum LocalNetwork { public static func addresses() -> [String] }
public enum CaptureBrowser { public static func launch(port: Int, spkiSHA256Base64: String, profile: URL, extensionFolder: URL?) async throws }

// MonitorUI
@MainActor @Observable public final class MonitorStore { public init(api: any MonitorAPI) }  // the only api.onEvent/onStatus subscriber; shared by all windows
public enum WorkspaceScope: Hashable, Codable, Sendable { case source(String), tab(sourceID: String, tabID: String) }
public struct MonitorRootView: View { public init(store: MonitorStore) }
public struct WorkspaceWindowView: View { public init(store: MonitorStore, scope: WorkspaceScope) }
// The App declares WindowGroup(id: "workspace", for: WorkspaceScope.self); views call openWindow(id: "workspace", value:)
public struct MonitorCommands: Commands { public init() }
@MainActor public final class MockMonitorAPI: MonitorAPI { public init() }
```

## Decisions

- Clients and servers are both offered HTTP/1.1 only (ALPN). Browsers fall back
  transparently; gRPC-only apps need passthrough. HTTP/3 is not proxied.
- Cookie management acts on the wire; browser cookie stores are never touched.

## Safety rules

- Listen on 127.0.0.1 unless `allowLAN` is on.
- System proxy and certificate trust change only when the user clicks. The previous proxy is restored on quit and after a crash.
- The CA key is generated per machine, stored with mode 0600, never exported.
- Upstream certificates stay verified.
- Captured data stays in memory; never logged or sent anywhere.
- If the app dies while the system proxy is on, a watchdog process restores the previous settings within seconds. `recover()` at next launch is the second line of defence.
- HAR exports contain cookies and tokens; the UI warns before exporting.

## Robustness

- CONNECT tunnels whose first bytes are not TLS or HTTP are relayed untouched. Protocols where the server speaks first are relayed after a short wait for client bytes.
- Hosts in `passthroughHosts` are relayed undecrypted. Pinned Apple services are there by default.
- The engine connects upstream directly and never through the system proxy, so it cannot loop. Requests aimed at the proxy's own address are refused.

## What it cannot see

- Apps that ignore the macOS proxy, Safari traffic sent through iCloud Private Relay, and some VPN traffic.
- Contents of apps that pin certificates, and of Android apps that do not trust user certificates.
- The tab for Safari and Firefox (no extension yet), and for browsers without the extension: their traffic is shown per browser.

## Tabs

A proxy cannot tell tabs apart, so the extension marks requests. For each tab it installs a
`declarativeNetRequest` *session* rule (`tabIds: [id]`) that sets `x-network-monitor-tab: <instance>-<tabId>`.
`instance` is a random per-profile string.

- The engine removes the header from **every** request before recording or forwarding, and only trusts it from loopback clients.
- `GET /extension/config` returns `{"app":"network-monitor","version":1,"excludedHosts":[...passthrough patterns]}`.
- `POST /extension/tabs` sends `{"instance":"..","tabs":[{"id":"<instance>-<tabId>","title":"..","url":"..","active":true}]}` and gets 204. A snapshot replaces that instance's open tabs.
- Both accept only loopback clients whose `Origin`, when present, is `chrome-extension://`; POST requires it and `application/json`. No CORS headers, so websites cannot use them.
- The header must never leak to websites: rules exist only while the config endpoint answers (checked often and on errors), are removed otherwise, exclude passthrough hosts, and are session-only. The value is meaningless to a website.
- Before the system proxy is restored, the App turns tagging off and waits 2.5 s so the extension removes its rules. If the app crashes, up to about 2 s of requests may carry the header.
- Requests from service workers and the browser itself have no tab and show as "Background".
- Tabs in a browser share cookies. A tab's cookie view lists cookies that tab used; a rule with `tabID` changes them for that tab only.

## Milestones

1. Core contract. 2. Engine, MacSystem and MonitorUI in parallel, each with its own tests.
3. App target, signed bundle. 4. End-to-end test through the built app: real HTTPS sites, app identification, cookies, HAR, crash recovery.
