import AppKit
import Core
import Foundation
import Observation

package enum WorkspaceTab: String, CaseIterable, Identifiable, Sendable {
    case traffic = "Traffic", cookies = "Cookies"
    package var id: Self { self }
}

/// The request shown in the inspector, kept fresh while it changes.
@MainActor @Observable
package final class InspectorModel {
    package private(set) var detail: ExchangeDetail?
    package private(set) var isMissing = false
    @ObservationIgnored private let api: any MonitorAPI
    @ObservationIgnored private var id: UUID?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var stale = false

    init(api: any MonitorAPI) { self.api = api }

    package func show(_ new: UUID?) {
        guard new != id else { return }
        id = new
        task?.cancel()
        task = nil
        isMissing = false
        if new == nil { detail = nil } else { refresh() }
    }

    /// One request at a time, at most a few per second.
    package func refresh() {
        guard let id else { return }
        stale = true
        guard task == nil else { return }
        task = Task { [weak self, api] in
            while let self, self.stale, !Task.isCancelled {
                self.stale = false
                let new = await api.detail(id)
                guard !Task.isCancelled, self.id == id else { return }
                self.detail = new
                self.isMissing = new == nil
                try? await Task.sleep(for: .milliseconds(250))
            }
            if !Task.isCancelled { self?.task = nil }
        }
    }
}

@MainActor @Observable
package final class CookiesModel {
    @ObservationIgnored let store: MonitorStore
    @ObservationIgnored let scope: SidebarItem
    package var search = "" { didSet { if search != oldValue { refresh() } } }
    package var sort = [KeyPathComparator(\CookieRecord.domain), KeyPathComparator(\CookieRecord.name)] { didSet { refresh() } }
    package var selection: Set<CookieRecord.ID> = []
    package private(set) var cookies: [CookieRecord] = []
    package private(set) var scopeCount = 0

    init(store: MonitorStore, scope: SidebarItem) { self.store = store; self.scope = scope }

    package func refresh() {
        let mine = store.cookies.filter { scope.contains($0) }
        let words = search.lowercased().split(whereSeparator: \.isWhitespace)
        let new = mine.filter { c in
            words.allSatisfy { "\(c.name) \(c.domain) \(c.value) \(c.source.name)".lowercased().contains($0) }
        }.sorted(using: sort)
        scopeCount = mine.count
        if new != cookies { cookies = new }
    }

    package var selected: CookieRecord? {
        guard selection.count == 1, let id = selection.first else { return nil }
        return cookies.first { $0.id == id }
    }
}

/// Everything one scope remembers in one window.
@MainActor @Observable
package final class WorkspaceModel {
    package let scope: SidebarItem
    @ObservationIgnored package let store: MonitorStore
    package var tab = WorkspaceTab.traffic
    package var showsInspector = true
    package let list: TrafficListModel
    package let inspector: InspectorModel
    package let cookies: CookiesModel
    /// Changes when something asks for the search field.
    package private(set) var searchRequest = 0
    package var ruleDraft: RuleDraft?

    init(store: MonitorStore, scope: SidebarItem) {
        self.store = store
        self.scope = scope
        list = TrafficListModel(store: store, scope: scope)
        inspector = InspectorModel(api: store.api)
        cookies = CookiesModel(store: store, scope: scope)
        list.onSelection = { [weak self] in
            guard let self else { return }
            inspector.show(list.selection.count == 1 ? list.selection.first : nil)
        }
        list.onSelectedUpdate = { [weak self] in self?.inspector.refresh() }
    }

    func focusSearch() { searchRequest += 1 }
}

package struct RuleDraft: Identifiable {
    package var rule: CookieRule
    package var isNew: Bool
    /// Where "this tab" and "this browser" point.
    package var sourceID: String?
    package var tabID: String?
    package var id: UUID { rule.id }
}

struct ExportRequest: Identifiable {
    let id = UUID()
    /// Nil exports everything.
    var ids: [UUID]?
    var count: Int
}

/// State and actions of one window. Menus, toolbar and context menus all call these.
@MainActor @Observable
package final class WindowModel {
    @ObservationIgnored package let store: MonitorStore
    package var selection: SidebarItem?
    /// What a window without a sidebar returns to after showing setup.
    @ObservationIgnored package private(set) var home: SidebarItem?
    package var setupPage = SetupPage.browser
    /// Shown as an alert in this window.
    package var errorMessage: String?
    var exportRequest: ExportRequest?
    var confirmsUntrustedProxy = false
    /// Work in progress, to disable its controls.
    private(set) var busy: Set<String> = []
    @ObservationIgnored private var workspaces: [SidebarItem: WorkspaceModel] = [:]

    // The guided setup.
    package static let guideAtLaunchKey = "guide.showAtLaunch"
    private static let knownBrowsersKey = "guide.connectedBrowsers"
    package var showsGuide = false { didSet { if !showsGuide { errorMessage = nil } } }
    package private(set) var browsers: [GuideBrowser] = []
    /// The browser whose steps are open.
    package var browserInSetup: GuideBrowser.ID?
    private(set) var knownBrowsers: Set<String> = []
    /// Set by the real app only: opens the guide at launch and remembers which browsers connected.
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored package var installedBrowsers: @MainActor () -> [GuideBrowser] = GuideBrowser.installed

    package init(store: MonitorStore, selection: SidebarItem = .all, isWorkspaceWindow: Bool = false, launchDefaults: UserDefaults? = nil) {
        defaults = launchDefaults
        knownBrowsers = Set(launchDefaults?.stringArray(forKey: Self.knownBrowsersKey) ?? [])
        self.store = store
        self.selection = selection
        home = isWorkspaceWindow ? selection : nil
    }

    package func workspace(_ item: SidebarItem) -> WorkspaceModel {
        if let known = workspaces[item] { return known }
        let new = WorkspaceModel(store: store, scope: item)
        workspaces[item] = new
        return new
    }

    /// Until there is traffic, the main window shows how to get some.
    package var showsSetup: Bool { selection == .setup || (selection ?? .all) == .all && !store.hasSeenTraffic && !store.status.systemProxy }

    package var current: WorkspaceModel? { showsSetup ? nil : workspace(selection ?? .all) }

    // MARK: Actions

    func isBusy(_ key: String) -> Bool { busy.contains(key) }

    /// Runs one action at a time per key and shows its error.
    func run(_ key: String, _ action: @escaping @MainActor () async throws -> Void) {
        guard busy.insert(key).inserted else { return }
        Task {
            defer { busy.remove(key) }
            do { try await action() } catch is CancellationError {} catch { errorMessage = error.localizedDescription }
        }
    }

    func togglePause() { store.api.setPaused(!store.status.paused) }
    func clear() { store.api.clear() }

    func setSystemProxy(_ on: Bool, evenIfUntrusted: Bool = false) {
        if on, !store.status.certificateTrusted, !evenIfUntrusted { confirmsUntrustedProxy = true; return }
        run("proxy") { try await self.store.api.setSystemProxy(on) }
    }

    func setTrusted(_ on: Bool) { run("trust") { try await self.store.api.setCertificateTrusted(on) } }
    func openCaptureBrowser() {
        run("browser") {
            try await self.store.api.launchCaptureBrowser()
            self.showsGuide = false
        }
    }

    // MARK: Guide

    /// Waits until capture runs or has failed, so the first thing shown is true.
    package func offerGuideAtLaunch() async {
        guard let defaults, !store.hasOfferedGuide else { return }
        store.hasOfferedGuide = true
        while !store.status.running, store.status.error == nil {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { store.hasOfferedGuide = false; return }
        }
        // The certificate is checked right after the start.
        try? await Task.sleep(for: .milliseconds(400))
        guard defaults.object(forKey: Self.guideAtLaunchKey) as? Bool ?? true, !isSetUp else { return }
        showsGuide = true
    }

    package var isSetUp: Bool { store.status.certificateTrusted && store.status.systemProxy && !store.connectedBrowsers.isEmpty }

    func findBrowsers() {
        let found = installedBrowsers()
        if found != browsers { browsers = found }
    }

    package func status(of browser: GuideBrowser) -> GuideBrowser.Status {
        let id = browser.bundleID.lowercased()
        return store.connectedBrowsers.contains(id) ? .connected : knownBrowsers.contains(id) ? .setUpBefore : .notConnected
    }

    package func rememberConnectedBrowsers() {
        guard let defaults, !store.connectedBrowsers.isSubset(of: knownBrowsers) else { return }
        knownBrowsers.formUnion(store.connectedBrowsers)
        defaults.set(knownBrowsers.sorted(), forKey: Self.knownBrowsersKey)
    }

    func revealExtension() { store.api.revealExtension() }

    func setUp(_ browser: GuideBrowser) {
        browserInSetup = browser.id
        run("extension") {
            self.revealExtension()
            Pasteboard.copy(GuideBrowser.extensionsPage)
            // Finder comes forward first; the browser should end up in front of it.
            try await Task.sleep(for: .milliseconds(700))
            try await browser.openExtensionsPage()
        }
    }

    func update(_ change: (inout Core.Settings) -> Void) {
        var settings = store.status.settings
        change(&settings)
        // Saving the same settings again retries a failed start.
        guard settings != store.status.settings || !store.status.running else { return }
        let new = settings
        run("settings") { try await self.store.api.updateSettings(new) }
    }

    func setPassthrough(_ host: String, _ on: Bool) {
        update {
            if on { if !$0.isPassthrough(host) { $0.passthroughHosts.append(host.lowercased()) } }
            else { $0.passthroughHosts.removeAll { $0.caseInsensitiveCompare(host) == .orderedSame } }
        }
    }

    func showSetup(_ page: SetupPage) { setupPage = page; selection = .setup }

    /// What the current view shows, or the given rows.
    func requestExport(_ ids: [UUID]? = nil) {
        if let ids { exportRequest = ExportRequest(ids: ids, count: ids.count); return }
        guard let list = current?.list else { exportRequest = ExportRequest(ids: nil, count: store.total); return }
        if list.scope == .all, !list.filter.isActive { exportRequest = ExportRequest(ids: nil, count: store.total) }
        else { exportRequest = ExportRequest(ids: list.rows.map(\.id), count: list.rows.count) }
    }

    func export(_ request: ExportRequest) { run("export") { try await self.store.api.exportHAR(request.ids) } }

    func copyURLs(_ rows: [Row]) { Pasteboard.copy(rows.map(\.summary.url).joined(separator: "\n")) }

    func copyCurl(_ id: UUID) {
        run("curl") {
            guard let detail = await self.store.api.detail(id) else { throw UserFacingError("This request is no longer stored.") }
            Pasteboard.copy(await Task.detached { Curl.command(detail) }.value)
            if detail.requestBody?.truncated == true {
                throw UserFacingError("The cURL command was copied, but the request body in it is incomplete because only part of it was kept.")
            }
        }
    }

    func copyBody(_ body: Core.Body, contentType: String?) {
        run("body") {
            let text = await Task.detached { () -> String? in
                BodyContent.decode(body.data, mime: (contentType ?? "").lowercased(), contentType: contentType, truncated: body.truncated)
            }.value
            guard let text else { throw UserFacingError("This body is not text. Use Save Body instead.") }
            Pasteboard.copy(text)
        }
    }

    func saveBody(_ body: Core.Body, suggestedName: String) {
        run("save") {
            let panel = NSSavePanel()
            panel.nameFieldStringValue = suggestedName
            let answer = if let window = NSApp.keyWindow { await panel.beginSheetModal(for: window) } else { panel.runModal() }
            guard answer == .OK, let url = panel.url else { return }
            try await Task.detached { try body.data.write(to: url, options: .atomic) }.value
        }
    }

    package func draft(_ action: CookieRule.Action, for cookie: CookieRecord, in scope: SidebarItem) -> RuleDraft {
        let tab = scope.workspace?.tabID
        let rule = CookieRule(action: action, domain: cookie.domain,
                              path: cookie.attributesKnown && cookie.path != "/" ? cookie.path : nil, name: cookie.name,
                              value: action == .override ? cookie.value : nil, sourceID: cookie.source.id, tabID: tab)
        return RuleDraft(rule: rule, isNew: true, sourceID: cookie.source.id, tabID: tab)
    }

    func delete(_ rule: CookieRule, undo: UndoManager?) {
        store.api.deleteCookieRule(rule.id)
        undo?.registerUndo(withTarget: store) { store in
            MainActor.assumeIsolated { store.api.saveCookieRule(rule) }
        }
        undo?.setActionName("Remove Cookie Rule")
    }
}

@MainActor
enum Pasteboard {
    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

package enum SetupPage: String, CaseIterable, Identifiable, Sendable {
    case browser = "Capture Browser", mac = "This Mac", phone = "Phone", tabs = "Browser Tabs"
    package var id: Self { self }
}
