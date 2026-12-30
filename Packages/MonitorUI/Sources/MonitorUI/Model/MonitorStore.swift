import Core
import Foundation
import Observation

/// A browser, app or device in the sidebar. Counts change often, so each entry is observed on its own.
@MainActor @Observable
package final class SourceNode: Identifiable {
    package nonisolated let id: String
    package private(set) var source: Source
    package fileprivate(set) var count = 0
    package fileprivate(set) var backgroundCount = 0
    package fileprivate(set) var tabs: [TabNode] = []

    init(_ source: Source) { id = source.id; self.source = source }

    fileprivate func update(_ new: Source) { if source != new { source = new } }

    /// The extension has reported tabs, so requests without a tab are known to be background ones.
    package var hasTabs: Bool { !tabs.isEmpty }
}

@MainActor @Observable
package final class TabNode: Identifiable {
    package nonisolated let id: String
    package nonisolated let sourceID: String
    /// Nil until the extension describes it.
    package fileprivate(set) var tab: BrowserTab?
    package fileprivate(set) var count = 0

    init(id: String, sourceID: String) { self.id = id; self.sourceID = sourceID }

    package var scope: WorkspaceScope { .tab(sourceID: sourceID, tabID: id) }
    package var isOpen: Bool { tab?.isOpen ?? true }
    package var host: String { tab.flatMap { URL(string: $0.url)?.host() } ?? "" }
    package var title: String {
        if let title = tab?.title, !title.isEmpty { return title }
        return host.isEmpty ? "Untitled tab" : host
    }
}

package struct ChangeSet {
    package var cleared = false
    package var inserted: [Row] = []
    package var updated: [(old: Row, new: Row)] = []
    package var removed: [Row] = []
}

@MainActor
protocol ChangeObserver: AnyObject {
    func apply(_ change: ChangeSet)
}

/// The single subscriber to the API, shared by every window. Events are merged and applied a few
/// times a second; each pass costs only as much as what changed, not as much as what is stored.
@MainActor @Observable
public final class MonitorStore {
    @ObservationIgnored package let api: any MonitorAPI

    package private(set) var status: SystemStatus
    package private(set) var total = 0
    /// Stays true after Clear, so the setup guide does not come back mid-work.
    package private(set) var hasSeenTraffic = false
    package private(set) var browsers: [SourceNode] = []
    package private(set) var apps: [SourceNode] = []
    package private(set) var devices: [SourceNode] = []
    package private(set) var rules: [CookieRule] = []
    /// Increases when cookies change; the cookies themselves are read on demand.
    package private(set) var cookiesRevision = 0
    @ObservationIgnored package private(set) var cookies: [CookieRecord] = []

    @ObservationIgnored private(set) var rows: [UUID: Row] = [:]
    @ObservationIgnored private var nodes: [String: SourceNode] = [:]
    @ObservationIgnored private var tabNodes: [WorkspaceScope: TabNode] = [:]
    @ObservationIgnored private var cookieSources: Set<String> = []
    @ObservationIgnored private var observers: [ObjectIdentifier: WeakObserver] = [:]

    private struct WeakObserver { weak var value: (any ChangeObserver)? }

    private struct Pending {
        var cleared = false
        var rows: [UUID: ExchangeSummary] = [:]
        var removed: [UUID] = []
        var cookies: [CookieRecord]?
        var tabs: [BrowserTab]?
    }
    @ObservationIgnored private var pending = Pending()
    @ObservationIgnored private var flushScheduled = false
    static let interval: Duration = .milliseconds(120)

    public init(api: any MonitorAPI) {
        self.api = api
        status = api.status
        api.onStatus = { [weak self] in self?.receive($0) }
        api.onEvent = { [weak self] in self?.receive($0) }
        for row in api.exchanges() { pending.rows[row.id] = row }
        pending.cookies = api.cookies()
        pending.tabs = api.tabs()
        rules = api.cookieRules()
        flush()
    }

    // MARK: Events

    private func receive(_ new: SystemStatus) { if status != new { status = new } }

    package func receive(_ event: EngineEvent) {
        switch event {
        case .exchanges(let new): for row in new { pending.rows[row.id] = row }
        case .removed(let ids):
            for id in ids { pending.rows[id] = nil }
            pending.removed += ids
        case .cleared:
            pending.cleared = true
            pending.rows.removeAll()
            pending.removed.removeAll()
        case .cookies(let new): pending.cookies = new
        case .tabs(let new): pending.tabs = new
        case .rules(let new):
            if rules != new { rules = new } // Rare, and someone is waiting to see the result.
            return
        }
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: Self.interval)
            self?.flush()
        }
    }

    /// Applies everything received so far.
    package func flush() {
        flushScheduled = false
        let batch = pending
        pending = Pending()
        var change = ChangeSet()
        var structureChanged = false

        if batch.cleared {
            change.cleared = true
            rows.removeAll(keepingCapacity: true)
            for node in nodes.values { set(&node.count, 0); set(&node.backgroundCount, 0) }
            for node in tabNodes.values { set(&node.count, 0) }
            structureChanged = true
        }

        var delta: [String: (count: Int, background: Int)] = [:]
        var tabDelta: [WorkspaceScope: Int] = [:]
        func count(_ s: ExchangeSummary, _ by: Int) {
            delta[s.source.id, default: (0, 0)].count += by
            if let tab = s.tabID { tabDelta[.tab(sourceID: s.source.id, tabID: tab), default: 0] += by }
            else { delta[s.source.id, default: (0, 0)].background += by }
        }

        for id in batch.removed {
            guard let old = rows.removeValue(forKey: id) else { continue }
            change.removed.append(old)
            count(old.summary, -1)
        }
        for summary in batch.rows.values {
            if let old = rows[summary.id] {
                // A late event must not turn a finished request back into a running one.
                if old.summary.state != .pending, summary.state == .pending { continue }
                if old.summary == summary { continue }
                let new = Row(summary)
                rows[summary.id] = new
                change.updated.append((old, new))
                if old.summary.source != summary.source || old.summary.tabID != summary.tabID {
                    count(old.summary, -1)
                    count(summary, 1)
                    if node(for: summary.source) { structureChanged = true }
                }
            } else {
                let new = Row(summary)
                rows[summary.id] = new
                change.inserted.append(new)
                count(summary, 1)
                if node(for: summary.source) { structureChanged = true }
            }
        }

        for (id, d) in delta where d != (0, 0) {
            guard let node = nodes[id] else { continue }
            let wasEmpty = node.count == 0
            set(&node.count, node.count + d.count)
            set(&node.backgroundCount, node.backgroundCount + d.background)
            if wasEmpty != (node.count == 0) { structureChanged = true }
        }
        for (scope, d) in tabDelta where d != 0 {
            guard let id = scope.tabID else { continue }
            let node: TabNode
            if let known = tabNodes[scope] { node = known } else {
                node = TabNode(id: id, sourceID: scope.sourceID)
                tabNodes[scope] = node
                structureChanged = true
            }
            set(&node.count, node.count + d)
            if node.count == 0 { structureChanged = true }
        }

        if let tabs = batch.tabs { apply(tabs); structureChanged = true }
        if let new = batch.cookies {
            cookies = new
            cookiesRevision += 1
            var sources: Set<String> = []
            for cookie in new where sources.insert(cookie.source.id).inserted { _ = node(for: cookie.source) }
            if sources != cookieSources { cookieSources = sources; structureChanged = true }
        }
        if structureChanged { rebuildSidebar() }
        set(&total, rows.count)
        if !rows.isEmpty { set(&hasSeenTraffic, true) }

        guard change.cleared || !change.inserted.isEmpty || !change.updated.isEmpty || !change.removed.isEmpty else { return }
        change.inserted.sort { $0.summary.seq < $1.summary.seq }
        for (key, observer) in observers {
            if let value = observer.value { value.apply(change) } else { observers[key] = nil }
        }
    }

    private func set<T: Equatable>(_ value: inout T, _ new: T) { if value != new { value = new } }

    /// Creates or refreshes the entry; true if it is new.
    private func node(for source: Source) -> Bool {
        if let node = nodes[source.id] { node.update(source); return false }
        nodes[source.id] = SourceNode(source)
        return true
    }

    private func apply(_ tabs: [BrowserTab]) {
        var known: Set<WorkspaceScope> = []
        for tab in tabs {
            let scope = WorkspaceScope.tab(sourceID: tab.sourceID, tabID: tab.id)
            known.insert(scope)
            let node = tabNodes[scope] ?? TabNode(id: tab.id, sourceID: tab.sourceID)
            tabNodes[scope] = node
            if node.tab != tab { node.tab = tab }
            // The contract gives a tab only its source's id; there may be no traffic from it yet.
            if nodes[tab.sourceID] == nil { nodes[tab.sourceID] = SourceNode(AppIdentity.source(id: tab.sourceID, kind: .browser)) }
        }
        for (scope, node) in tabNodes where !known.contains(scope) && node.count == 0 { tabNodes[scope] = nil }
    }

    private func rebuildSidebar() {
        var tabsBySource: [String: [TabNode]] = [:]
        for (scope, node) in tabNodes where node.count > 0 || node.tab?.isOpen == true { tabsBySource[scope.sourceID, default: []].append(node) }
        var groups: [SourceKind: [SourceNode]] = [:]
        for node in nodes.values {
            let tabs = (tabsBySource[node.id] ?? []).sorted {
                if $0.isOpen != $1.isOpen { return $0.isOpen }
                let a = $0.tab?.openedAt ?? .distantFuture, b = $1.tab?.openedAt ?? .distantFuture
                return a == b ? $0.id < $1.id : a < b
            }
            if node.tabs.map(\.id) != tabs.map(\.id) { node.tabs = tabs }
            guard node.count > 0 || !tabs.isEmpty || cookieSources.contains(node.id) else { continue }
            groups[node.source.kind, default: []].append(node)
        }
        func sorted(_ list: [SourceNode]) -> [SourceNode] {
            list.sorted {
                if ($0.source.kind == .unknown) != ($1.source.kind == .unknown) { return $1.source.kind == .unknown }
                let order = $0.source.name.localizedStandardCompare($1.source.name)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
        }
        func publish(_ list: inout [SourceNode], _ new: [SourceNode]) { if list.map(\.id) != new.map(\.id) { list = new } }
        publish(&browsers, sorted(groups[.browser] ?? []))
        publish(&apps, sorted((groups[.app] ?? []) + (groups[.unknown] ?? [])))
        publish(&devices, sorted(groups[.device] ?? []))
    }

    // MARK: Reading

    func observe(_ observer: any ChangeObserver) { observers[ObjectIdentifier(observer)] = WeakObserver(value: observer) }
    func stopObserving(_ observer: any ChangeObserver) { observers[ObjectIdentifier(observer)] = nil }

    package func source(_ id: String) -> SourceNode? { nodes[id] }
    package func tab(_ scope: WorkspaceScope) -> TabNode? { tabNodes[scope] }

    package func sourceName(_ id: String) -> String { nodes[id]?.source.name ?? AppIdentity.source(id: id, kind: .unknown).name }

    package func tabName(sourceID: String, tabID: String) -> String {
        tabNodes[.tab(sourceID: sourceID, tabID: tabID)]?.title ?? "Closed tab"
    }

    package func title(_ item: SidebarItem) -> String {
        switch item {
        case .all: "All Traffic"
        case .setup: "Set Up Capture"
        case .scope(.source(let id)): sourceName(id)
        case .scope(let scope):
            if let tab = scope.tabID { tabName(sourceID: scope.sourceID, tabID: tab) } else { "Background" }
        }
    }

    package var captureDescription: String {
        CaptureState(status).title
    }

    /// Open tabs were reported, so the extension is working.
    package var extensionConnected: Bool { !connectedBrowsers.isEmpty }

    /// Lowercase bundle ids of the browsers with open tabs.
    package var connectedBrowsers: Set<String> {
        Set(browsers.compactMap { node in
            node.tabs.contains { $0.tab?.isOpen == true } ? node.source.bundleID?.lowercased() : nil
        })
    }

    /// The guide opens by itself once per run, not whenever the window is reopened.
    @ObservationIgnored var hasOfferedGuide = false
}
