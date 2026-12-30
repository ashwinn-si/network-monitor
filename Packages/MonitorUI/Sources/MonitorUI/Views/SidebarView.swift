import AppKit
import Core
import SwiftUI

struct SidebarView: View {
    @Bindable var window: WindowModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let store = window.store
        List(selection: $window.selection) {
            Row("All Traffic", symbol: "tray.full", count: store.total).tag(SidebarItem.all)
            Label { Text("Set Up Capture") } icon: { SidebarSymbol("gearshape.2") }.tag(SidebarItem.setup)
            if !store.browsers.isEmpty {
                Section("Browsers") { ForEach(store.browsers) { BrowserRows(window: window, node: $0) } }
            }
            if !store.apps.isEmpty {
                Section("Apps") { ForEach(store.apps) { SourceRow(node: $0).tag(SidebarItem.scope(.source($0.id))) } }
            }
            if !store.devices.isEmpty {
                Section("Devices") { ForEach(store.devices) { SourceRow(node: $0).tag(SidebarItem.scope(.source($0.id))) } }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) { Divider(); CaptureIndicator(window: window) }.background(Color(nsColor: .windowBackgroundColor))
        }
        .contextMenu(forSelectionType: SidebarItem.self) { items in
            if let scope = items.first?.workspace { Button("Open in New Window") { openWindow(id: "workspace", value: scope) } }
        } primaryAction: { items in
            if let scope = items.first?.workspace { openWindow(id: "workspace", value: scope) }
        }
    }

    fileprivate struct Row: View {
        var title: String
        var symbol: String
        var count: Int
        init(_ title: String, symbol: String, count: Int) { self.title = title; self.symbol = symbol; self.count = count }
        var body: some View {
            HStack { Label { Text(title) } icon: { SidebarSymbol(symbol) }; Spacer(minLength: 4); Count(count) }.accessibilityElement(children: .combine)
        }
    }

    fileprivate struct Count: View {
        var count: Int
        init(_ count: Int) { self.count = count }
        var body: some View {
            Text(verbatim: count.formatted()).font(.callout).monospacedDigit().foregroundStyle(.secondary)
                .accessibilityLabel(Format.requests(count))
        }
    }
}

/// A fixed colour: the hierarchical styles were drawn almost black in a dark sidebar.
private struct SidebarSymbol: View {
    var name: String
    init(_ name: String) { self.name = name }
    var body: some View { Image(systemName: name).foregroundStyle(Color(nsColor: .secondaryLabelColor)) }
}

private struct SourceRow: View {
    let node: SourceNode
    var body: some View {
        HStack {
            Label {
                Text(verbatim: node.source.name).lineLimit(1).truncationMode(.middle)
            } icon: {
                let icon = AppIdentity.icon(node.source)
                if icon.isTemplate { SidebarSymbol(AppIdentity.symbol(node.source.kind)) }
                else { Image(nsImage: icon).resizable().scaledToFit().frame(width: 18, height: 18) }
            }
            Spacer(minLength: 4)
            SidebarView.Count(node.count)
        }
        .accessibilityElement(children: .combine)
        .help(node.source.ip ?? node.source.path ?? node.source.name)
    }
}

private struct BrowserRows: View {
    let window: WindowModel
    let node: SourceNode
    @State private var expanded = true

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if node.hasTabs {
                ForEach(node.tabs) { tab in TabRow(tab: tab).tag(SidebarItem.scope(tab.scope)) }
                if node.backgroundCount > 0 {
                    HStack { Text("Background"); Spacer(minLength: 4); SidebarView.Count(node.backgroundCount) }
                        .accessibilityElement(children: .combine)
                        .help("Requests from service workers and the browser itself, which belong to no tab")
                        .tag(SidebarItem.scope(.background(sourceID: node.id)))
                }
            } else if AppIdentity.supportsExtension(node.source) {
                Button("Set Up Tabs…") { window.showSetup(.tabs) }.buttonStyle(.link)
                    .help("Load the companion extension to see each tab on its own").selectionDisabled()
            } else {
                Text("Tabs not available").font(.callout).foregroundStyle(.secondary).selectionDisabled()
                    .help("There is no companion extension for \(node.source.name), so its traffic is shown as a whole")
            }
        } label: { SourceRow(node: node).tag(SidebarItem.scope(.source(node.id))) }
        .tag(SidebarItem.scope(.source(node.id)))
    }
}

private struct TabRow: View {
    let tab: TabNode
    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(verbatim: tab.title).lineLimit(1)
                Text(verbatim: tab.isOpen ? tab.host : "Closed · \(tab.host)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            SidebarView.Count(tab.count)
        }
        .opacity(tab.isOpen ? 1 : 0.6)
        .accessibilityElement(children: .combine)
        .help(tab.tab?.url ?? tab.title)
    }
}
