import AppKit
import Core
import MonitorUI
import SwiftUI

/// Draws the app's own windows into PNG files. The windows stay off screen and never take focus.
@MainActor
enum Snapshots {
    static func run(folder: URL) {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                for dark in [false, true] {
                    app.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    try await all(folder, dark: dark)
                }
            } catch { print("Snapshot failed: \(error)"); exit(1) }
            exit(0)
        }
        app.run()
    }

    private static func all(_ folder: URL, dark: Bool) async throws {
        let api = MockMonitorAPI(backlog: 220, perSecond: 0)
        let store = MonitorStore(api: api)
        let rows = api.exchanges()
        let chrome = "app:com.google.Chrome"
        let shop = SidebarItem.scope(.tab(sourceID: chrome, tabID: "c1-12"))
        let admin = SidebarItem.scope(.tab(sourceID: chrome, tabID: "c1-15"))

        func last(_ match: (ExchangeSummary) -> Bool) -> Set<UUID> { Set(rows.last(where: match).map { [$0.id] } ?? []) }
        func root(_ item: SidebarItem, _ change: (WindowModel) -> Void = { _ in }) -> WindowModel {
            let model = WindowModel(store: store, selection: item)
            change(model)
            return model
        }
        func save(_ name: String, _ view: some View, width: CGFloat = 1280, height: CGFloat = 800, wait: Duration = .milliseconds(900)) async throws {
            try await capture(view, size: NSSize(width: width, height: height), dark: dark, wait: wait, to: folder.appending(path: "\(name)-\(dark ? "dark" : "light").png"))
        }

        // The guide and empty states, on APIs of their own. No browser is opened and nothing is copied.
        let fresh = MockMonitorAPI(backlog: 0, perSecond: 0)
        let freshStore = MonitorStore(api: fresh)
        func guide(_ store: MonitorStore, setup: String? = nil, error: String? = nil) -> MonitorRootView {
            let model = WindowModel(store: store)
            model.showsGuide = true
            model.browserInSetup = setup
            model.errorMessage = error
            return MonitorRootView(window: model)
        }
        try await save("guide-1-nothing", guide(freshStore))
        try await save("guide-1-error", guide(freshStore, error: "The certificate was not trusted because the password was not entered."))
        try await save("guide-behind", MonitorRootView(window: WindowModel(store: freshStore)), width: 1000, height: 650)
        fresh.preset { $0.certificateTrusted = true }
        try await save("guide-2-trusted", guide(freshStore))
        fresh.preset { $0.systemProxy = true }
        try await save("guide-3-browser-steps", guide(freshStore, setup: "com.ardia.browser"))
        try await save("empty-all", MonitorRootView(window: WindowModel(store: freshStore)), width: 1000, height: 650)
        api.preset { $0.certificateTrusted = true; $0.systemProxy = true }
        try await save("guide-4-done", guide(store))
        let quiet = SidebarItem.scope(.source("app:com.ardia.browser"))
        try await save("empty-browser", WorkspaceWindowView(window: WindowModel(store: freshStore, selection: quiet)), width: 1000, height: 650)
        api.preset { $0.systemProxy = false }
        try await save("empty-not-captured", MonitorRootView(window: root(quiet)), width: 1000, height: 650)
        api.preset { $0.systemProxy = true }
        try await save("traffic", MonitorRootView(window: root(.all) { $0.workspace(.all).list.selection = last { $0.path.hasPrefix("/api/v2/products") } }))
        try await save("traffic-1000x650", MonitorRootView(window: root(.all) { $0.workspace(.all).list.selection = last { $0.state == .tlsFailed } }), width: 1000, height: 650)
        try await save("browser", MonitorRootView(window: root(.scope(.source(chrome))) { $0.workspace(.scope(.source(chrome))).list.selection = last { $0.host == "images.example.com" } }))
        try await save("tab-window", WorkspaceWindowView(window: root(admin) { $0.workspace(admin).list.selection = last { $0.type == .websocket && $0.source.id == chrome } }), width: 1000, height: 700)
        try await save("tab-window-narrow", WorkspaceWindowView(window: root(shop) { $0.workspace(shop).list.selection = last { $0.method == "POST" && $0.tabID == "c1-12" } }), width: 660, height: 650)
        try await save("large-json", MonitorRootView(window: root(admin) { $0.workspace(admin).list.selection = last { $0.path.hasSuffix("export") } }))
        try await save("cookies-tab", MonitorRootView(window: root(shop) { $0.workspace(shop).tab = .cookies }), width: 1000, height: 650)
        try await save("cookies-all", MonitorRootView(window: root(.all) { $0.workspace(.all).tab = .cookies }))
        let sheet = root(shop) {
            let workspace = $0.workspace(shop)
            workspace.tab = .cookies
            if let cookie = store.cookies.first(where: { $0.name == "session" && $0.domain == "shop.example.com" }) { workspace.ruleDraft = $0.draft(.override, for: cookie, in: shop) }
        }
        try await save("rule-editor", MonitorRootView(window: sheet), width: 1000, height: 650)
        // Registered defaults last only as long as this process.
        UserDefaults.standard.register(defaults: ["inspector.response": "Timing", "inspector.request": "Body"])
        try await save("timing", WorkspaceWindowView(window: root(shop) { $0.workspace(shop).list.selection = last { $0.method == "POST" && $0.tabID == "c1-12" } }), width: 1000, height: 650)
        UserDefaults.standard.register(defaults: ["inspector.response": "Body", "inspector.request": "Headers"])
        try await save("setup-browser", MonitorRootView(window: root(.setup)), width: 1000, height: 650)
        try await save("setup-mac", MonitorRootView(window: root(.setup) { $0.setupPage = .mac }), width: 1000, height: 650)
        try await save("setup-tabs", MonitorRootView(window: root(.setup) { $0.setupPage = .tabs }), width: 1000, height: 760)
        var lan = store.status.settings
        lan.allowLAN = true
        try await api.updateSettings(lan)
        try await save("setup-phone", MonitorRootView(window: root(.setup) { $0.setupPage = .phone }), width: 1000, height: 1150)
        try await save("settings", SettingsView(store: store), width: 540, height: 520)
    }

    private static func capture(_ view: some View, size: NSSize, dark: Bool, wait: Duration, to file: URL) async throws {
        let host = NSHostingController(rootView: view)
        host.sceneBridgingOptions = .all
        host.sizingOptions = .minSize
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentViewController = host
        window.setFrame(NSRect(x: -20_000, y: -20_000, width: size.width, height: size.height), display: true)
        window.orderBack(nil)
        try await Task.sleep(for: wait)
        // Loading must end by itself; a spinner that stays is a bug, not a picture.
        func isLoading(_ view: NSView) -> Bool { view is NSProgressIndicator || view.subviews.contains(where: isLoading) }
        for _ in 0..<100 where window.contentView.map(isLoading) == true { try await Task.sleep(for: .milliseconds(100)) }
        if window.contentView.map(isLoading) == true { print("STILL LOADING:", file.lastPathComponent) }
        try await Task.sleep(for: .milliseconds(200))
        // The frame view includes the title bar and toolbar.
        guard let frame = (window.attachedSheet ?? window).contentView?.superview, let image = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) else { throw CocoaError(.fileWriteUnknown) }
        frame.cacheDisplay(in: frame.bounds, to: image)
        guard let png = image.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
        try png.write(to: file)
        print(file.lastPathComponent, Int(window.frame.width), "x", Int(window.frame.height))
        window.attachedSheet.map(window.endSheet)
        window.close()
    }
}
