import AppKit
import Core
import SwiftUI

public struct MonitorRootView: View {
    @State private var window: WindowModel

    public init(store: MonitorStore) { self.init(window: WindowModel(store: store)) }
    package init(window: WindowModel) { _window = State(initialValue: window) }

    public var body: some View {
        NavigationSplitView {
            SidebarView(window: window).navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 360)
        } detail: {
            WindowContent(window: window)
        }
        .frame(minWidth: 860, minHeight: 520)
        .modifier(WindowChrome(window: window))
    }
}

/// One browser, app, device or tab in its own window.
public struct WorkspaceWindowView: View {
    @State private var window: WindowModel

    public init(store: MonitorStore, scope: WorkspaceScope) {
        self.init(window: WindowModel(store: store, selection: .scope(scope), isWorkspaceWindow: true))
    }
    package init(window: WindowModel) { _window = State(initialValue: window) }

    public var body: some View {
        WindowContent(window: window)
            .frame(minWidth: 640, minHeight: 440)
            .modifier(WindowChrome(window: window))
    }
}

private struct WindowContent: View {
    let window: WindowModel

    var body: some View {
        VStack(spacing: 0) {
            if let error = window.store.status.error {
                Banner(symbol: "exclamationmark.triangle", text: error) {
                    HStack {
                        if !window.store.status.running { Button("Try Again") { window.update { _ in } } }
                        SettingsLink { Text("Settings…") }
                    }
                }
                Divider()
            }
            if window.showsSetup {
                SetupView(window: window)
            } else if let workspace = window.current {
                WorkspaceView(window: window, workspace: workspace).id(workspace.scope)
            }
        }
    }
}

/// Title, toolbar, alerts and menu connection shared by both kinds of window.
private struct WindowChrome: ViewModifier {
    @Bindable var window: WindowModel

    private var title: String { window.showsSetup ? "Set Up Capture" : window.store.title(window.selection ?? .all) }

    private var subtitle: String {
        let state = window.store.captureDescription
        guard !window.showsSetup, case .scope(.tab(let source, _)) = window.selection else { return state }
        return "\(window.store.sourceName(source)) · \(state)"
    }

    func body(content: Content) -> some View {
        let status = window.store.status
        content
            .navigationTitle(Text(verbatim: title))
            .navigationSubtitle(Text(verbatim: subtitle))
            .toolbar {
                if let workspace = window.current {
                    ToolbarItem(placement: .principal) { WorkspaceTabPicker(workspace: workspace) }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(status.paused ? "Resume" : "Pause", systemImage: status.paused ? "play.fill" : "pause.fill") { window.togglePause() }
                        .help(status.paused ? "Resume capturing" : "Pause capturing. Traffic keeps flowing.").disabled(!status.running)
                    Button("Clear All Traffic", systemImage: "trash") { window.clear() }
                        .help("Clear captured traffic from every browser, app and device").disabled(window.store.total == 0)
                    Button("Export…", systemImage: "square.and.arrow.up") { window.requestExport() }
                        .help("Export the requests shown as a HAR file").disabled(!window.canExport)
                }
                ToolbarItem(placement: .primaryAction) {
                    Toggle(isOn: Binding(get: { status.systemProxy }, set: { window.setSystemProxy($0) })) {
                        Label("System Proxy", systemImage: "network")
                    }
                    .labelStyle(.titleAndIcon)
                    .help(status.systemProxy ? "This Mac’s traffic goes through the monitor. Click to restore your previous proxy settings." : "Send this Mac’s traffic through the monitor")
                    .disabled(window.isBusy("proxy") || (!status.running && !status.systemProxy))
                }
                if let workspace = window.current, workspace.tab == .traffic {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Inspector", systemImage: "rectangle.bottomthird.inset.filled") { workspace.showsInspector.toggle() }
                            .help(workspace.showsInspector ? "Hide the request details" : "Show the request details")
                    }
                }
            }
            .focusedSceneValue(\.monitorWindow, window)
            .alert("Something Went Wrong", isPresented: Binding(get: { window.errorMessage != nil }, set: { if !$0 { window.errorMessage = nil } })) {
                Button("OK") {}
            } message: { Text(verbatim: window.errorMessage ?? "") }
            .confirmationDialog("HTTPS Will Stop Working Until You Trust the Certificate", isPresented: $window.confirmsUntrustedProxy) {
                Button("Show Setup") { window.showSetup(.mac) }
                Button("Turn On Anyway") { window.setSystemProxy(true, evenIfUntrusted: true) }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Browsers and apps on this Mac will report insecure connections while the system proxy is on and the certificate is not trusted.") }
            .alert("This Export Contains Private Data", isPresented: Binding(get: { window.exportRequest != nil }, set: { if !$0 { window.exportRequest = nil } }),
                   presenting: window.exportRequest) { request in
                Button("Export \(Format.requests(request.count))…") { window.export(request) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("A HAR file includes cookies, passwords and access tokens in readable form. Anyone who gets the file could sign in as you. Share it only with people you trust.")
            }
    }
}

extension WindowModel {
    var canExport: Bool { (current?.list.visibleCount ?? store.total) > 0 }
}

private struct WorkspaceTabPicker: View {
    @Bindable var workspace: WorkspaceModel
    var body: some View {
        Picker("View", selection: $workspace.tab) { ForEach(WorkspaceTab.allCases) { Text($0.rawValue).tag($0) } }
            .pickerStyle(.segmented).labelsHidden()
    }
}

struct WorkspaceView: View {
    let window: WindowModel
    let workspace: WorkspaceModel

    var body: some View {
        Group {
            switch workspace.tab {
            case .traffic: TrafficView(window: window, workspace: workspace)
            case .cookies: CookiesView(window: window, workspace: workspace)
            }
        }
        .onAppear { workspace.list.activate() }
        .onDisappear { workspace.list.deactivate() }
    }
}

private struct TrafficView: View {
    let window: WindowModel
    @Bindable var workspace: WorkspaceModel
    @State private var tableFocus = 0
    @AppStorage("split.inspector") private var split = 0.42

    var body: some View {
        VStack(spacing: 0) {
            FilterBar(workspace: workspace) { tableFocus += 1 }
            Divider()
            SplitPanes(fraction: $split, minTop: 110, minBottom: 190, showsBottom: workspace.showsInspector) { table } bottom: {
                InspectorView(window: window, workspace: workspace)
            }
        }
    }

    private var table: some View {
        TrafficTable(list: workspace.list, window: window, showsSource: workspace.scope == .all, focusRequest: tableFocus) { workspace.showsInspector = true }
            .overlay {
                if workspace.list.visibleCount == 0 { emptyState.background(Color(nsColor: .controlBackgroundColor)).padding(.top, 28) }
            }
    }

    @ViewBuilder private var emptyState: some View {
        let list = workspace.list
        VStack(spacing: 8) {
            if list.scopeCount > 0 {
                Text("No matching requests").font(.headline)
                Button("Clear Search and Filters") { list.filter = TrafficFilter() }
            } else {
                Text("No requests yet").font(.headline)
                Text(window.store.status.paused ? "Capturing is paused." : "New requests appear here as they happen.").foregroundStyle(.secondary)
                if window.store.status.paused { Button("Resume") { window.togglePause() } }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct FilterBar: View {
    @Bindable var workspace: WorkspaceModel
    var moveToResults: () -> Void

    var body: some View {
        @Bindable var list = workspace.list
        VStack(spacing: 7) {
            HStack(spacing: 10) {
                SearchField(text: $list.filter.text, prompt: "Search URL, method or status", focusRequest: workspace.searchRequest, onDown: moveToResults)
                    .frame(minWidth: 140)
                Picker("Domain", selection: $list.filter.domain) {
                    Text("All Domains").tag(String?.none)
                    Divider()
                    ForEach(list.hosts, id: \.self) { Text(verbatim: $0).tag(String?.some($0)) }
                    if let domain = list.filter.domain, !list.hosts.contains(domain) { Text(verbatim: domain).tag(String?.some(domain)) }
                }
                .labelsHidden().frame(width: 190).accessibilityLabel("Domain")
                Toggle("Errors Only", isOn: $list.filter.errorsOnly).toggleStyle(.checkbox).fixedSize()
            }
            HStack(spacing: 10) {
                Picker("Type", selection: $list.filter.type) { ForEach(TypeFilter.allCases) { Text($0.rawValue).tag($0) } }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    Text(verbatim: "\(counts), \(Format.bytes(workspace.list.visibleBytes))")
                    Text(verbatim: counts)
                    Text(verbatim: workspace.list.visibleCount.formatted())
                }
                .font(.callout).monospacedDigit().foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }

    private var counts: String {
        let list = workspace.list
        return list.visibleCount == list.scopeCount ? Format.requests(list.scopeCount) : "\(list.visibleCount.formatted()) of \(Format.requests(list.scopeCount))"
    }
}
