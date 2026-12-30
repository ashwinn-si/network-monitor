import Core
import Foundation
import Testing
@testable import MonitorUI

@MainActor @Suite struct GuideTests {
    private let chrome = GuideBrowser(bundleID: "com.google.Chrome", name: "Google Chrome", url: URL(filePath: "/x/Google Chrome.app"))
    private let ardia = GuideBrowser(bundleID: "com.ardia.browser", name: "Ardia", url: URL(filePath: "/x/Ardia.app"))

    /// Settings of its own that leave nothing behind.
    private func withDefaults(_ body: @MainActor (UserDefaults) async throws -> Void) async throws {
        let name = "MonitorUITests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try await body(defaults)
    }

    private func openTab(_ store: MonitorStore, in bundleID: String, open: Bool = true) {
        store.receive(.exchanges([ExchangeSummary(seq: 1, source: Source(id: "app:\(bundleID)", name: "B", kind: .browser, bundleID: bundleID), method: "GET", scheme: "https", host: "a.com", port: 443, path: "/")]))
        store.receive(.tabs([BrowserTab(id: "i-1", sourceID: "app:\(bundleID)", title: "T", url: "https://a.com", isOpen: open)]))
        store.flush()
    }

    @Test func listsOnlyRealChromiumBrowsersOnce() {
        func app(_ id: String, _ path: String) -> (bundleID: String, url: URL) { (id, URL(filePath: path)) }
        let list = GuideBrowser.supported([
            app("com.apple.Safari", "/Applications/Safari.app"), app("com.google.Chrome", "/Applications/Google Chrome.app"),
            app("com.google.Chrome", "/Volumes/Old/Google Chrome.app"), app("com.google.Chrome.app.abcdef", "/Users/me/Applications/Mail.app"),
            app("com.google.chrome.for.testing", "/x/Google Chrome for Testing.app"), app("org.mozilla.firefox", "/Applications/Firefox.app"),
            app("com.ardia.browser", "/Applications/Ardia.app"), app("company.thebrowser.Browser", "/Applications/Arc.app"),
        ])
        #expect(list.map(\.name) == ["Arc", "Ardia", "Google Chrome"])
        #expect(list.last?.url.path == "/Applications/Google Chrome.app")
    }

    @Test func statusIsPerBrowserAndRemembered() async throws {
        try await withDefaults { defaults in
            let store = MonitorStore(api: MockMonitorAPI(backlog: 0, perSecond: 0))
            let window = WindowModel(store: store, launchDefaults: defaults)
            #expect(window.status(of: ardia) == .notConnected)
            openTab(store, in: "com.ardia.browser")
            window.rememberConnectedBrowsers()
            #expect(window.status(of: ardia) == .connected && window.status(of: chrome) == .notConnected)
            openTab(store, in: "com.ardia.browser", open: false)
            #expect(window.status(of: ardia) == .setUpBefore)
            #expect(WindowModel(store: store, launchDefaults: defaults).status(of: ardia) == .setUpBefore)
            #expect(WindowModel(store: store).status(of: ardia) == .notConnected)
        }
    }

    @Test func opensOnceAtLaunchAfterCaptureStarted() async throws {
        try await withDefaults { defaults in
            let api = MockMonitorAPI(backlog: 0, perSecond: 0)
            api.preset { $0.running = false }
            let store = MonitorStore(api: api)
            let window = WindowModel(store: store, launchDefaults: defaults)
            let offer = Task { await window.offerGuideAtLaunch() }
            try await Task.sleep(for: .milliseconds(700))
            #expect(!window.showsGuide)
            api.preset { $0.running = true }
            await offer.value
            #expect(window.showsGuide)
            // Reopening the window does not bring it back.
            let reopened = WindowModel(store: store, launchDefaults: defaults)
            await reopened.offerGuideAtLaunch()
            #expect(!reopened.showsGuide)
        }
    }

    @Test func staysClosedWhenUnwantedOrFinished() async throws {
        try await withDefaults { defaults in
            @MainActor func opens(_ defaults: UserDefaults?, done: Bool = false) async -> Bool {
                let api = MockMonitorAPI(backlog: 0, perSecond: 0)
                let store = MonitorStore(api: api)
                if done { api.preset { $0.certificateTrusted = true; $0.systemProxy = true }; openTab(store, in: "com.google.Chrome") }
                let window = WindowModel(store: store, launchDefaults: defaults)
                await window.offerGuideAtLaunch()
                return window.showsGuide
            }
            #expect(await opens(defaults))
            #expect(await !opens(defaults, done: true))
            #expect(await !opens(nil))
            defaults.set(false, forKey: WindowModel.guideAtLaunchKey)
            #expect(await !opens(defaults))
        }
    }

    @Test func aFailedStartStillOpensTheGuide() async throws {
        try await withDefaults { defaults in
            let api = MockMonitorAPI(backlog: 0, perSecond: 0)
            api.preset { $0.running = false; $0.error = "Port 9099 is in use." }
            let window = WindowModel(store: MonitorStore(api: api), launchDefaults: defaults)
            await window.offerGuideAtLaunch()
            #expect(window.showsGuide)
        }
    }

    @Test func openingTheGuideChangesNothing() async throws {
        let api = MockMonitorAPI(backlog: 0, perSecond: 0)
        let window = WindowModel(store: MonitorStore(api: api))
        let before = api.status
        window.showsGuide = true
        window.findBrowsers()
        try await Task.sleep(for: .milliseconds(300))
        #expect(api.status == before && window.busy.isEmpty)
        window.errorMessage = "x"
        window.showsGuide = false
        #expect(window.errorMessage == nil)
    }

    @Test func captureState() {
        var status = SystemStatus()
        #expect(CaptureState(status) == .starting)
        status.error = "In use"
        #expect(CaptureState(status) == .failed("In use"))
        status.running = true
        #expect(CaptureState(status) == .proxyOff)
        status.systemProxy = true
        #expect(CaptureState(status) == .capturing)
        status.paused = true
        #expect(CaptureState(status) == .paused)
    }

    @Test func emptyStatesNameTheReason() {
        let browser = SidebarItem.scope(.source("app:b")), tab = SidebarItem.scope(.tab(sourceID: "app:b", tabID: "i-1"))
        func empty(_ state: CaptureState, _ scope: SidebarItem, _ kind: SourceKind? = .browser, closed: Bool = false) -> EmptyState {
            EmptyState(state: state, scope: scope, name: "Ardia", kind: kind, isClosed: closed)
        }
        #expect(empty(.capturing, browser).title == "Waiting for traffic from Ardia" && empty(.capturing, browser).action == nil)
        #expect(empty(.proxyOff, browser).action == .capture)
        // A phone does not depend on this Mac's proxy setting.
        #expect(empty(.proxyOff, browser, .device).action == nil)
        #expect(empty(.paused, tab).action == .resume)
        #expect(empty(.capturing, tab, closed: true).title == "This tab is closed")
        #expect(empty(.failed("In use"), .all, nil).detail == "In use")
    }
}
