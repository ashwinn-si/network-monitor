import SwiftUI

extension FocusedValues {
    @Entry var monitorWindow: WindowModel?
}

/// Menu commands. They act on the front window and are greyed out when they do not apply.
public struct MonitorCommands: Commands {
    @FocusedValue(\.monitorWindow) private var window
    @Environment(\.openWindow) private var openWindow

    public init() {}

    private var workspace: WorkspaceModel? { window?.current }
    private var traffic: WorkspaceModel? { workspace?.tab == .traffic ? workspace : nil }

    public var body: some Commands {
        SidebarCommands()
        CommandGroup(replacing: .importExport) {
            Button("Export as HAR…") { window?.requestExport() }.keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(window?.canExport != true)
        }
        CommandGroup(after: .textEditing) {
            Button("Search") { workspace?.focusSearch() }.keyboardShortcut("f").disabled(workspace == nil)
        }
        CommandGroup(before: .sidebar) {
            Button("Show Traffic") { workspace?.tab = .traffic }.keyboardShortcut("1").disabled(workspace == nil)
            Button("Show Cookies") { workspace?.tab = .cookies }.keyboardShortcut("2").disabled(workspace == nil)
            Button(traffic?.showsInspector == false ? "Show Inspector" : "Hide Inspector") { traffic?.showsInspector.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option]).disabled(traffic == nil)
            Divider()
        }
        CommandMenu("Capture") {
            let status = window?.store.status
            Button(status?.paused == true ? "Resume" : "Pause") { window?.togglePause() }
                .keyboardShortcut("p", modifiers: [.command, .option]).disabled(status?.running != true)
            Button("Clear All Traffic") { window?.clear() }.keyboardShortcut("k").disabled((window?.store.total ?? 0) == 0)
            Divider()
            Button(status?.systemProxy == true ? "Turn Off System Proxy" : "Turn On System Proxy") {
                if let window { window.setSystemProxy(!window.store.status.systemProxy) }
            }
            .disabled(status == nil || window?.isBusy("proxy") == true)
            Button("Open Capture Browser") { window?.openCaptureBrowser() }.disabled(status?.running != true)
            Button("Guided Setup…") { window?.showsGuide = true }.disabled(window == nil)
            Button("Set Up Capture") { window?.selection = .setup }.disabled(window == nil)
        }
        CommandMenu("Request") {
            let selected = traffic?.list.selection.count ?? 0
            Button(selected > 1 ? "Copy URLs" : "Copy URL") { if let list = traffic?.list { window?.copyURLs(list.selectedRows) } }
                .keyboardShortcut("c", modifiers: [.command, .shift]).disabled(selected == 0)
            Button("Copy as cURL") { if let id = traffic?.list.selection.first { window?.copyCurl(id) } }
                .keyboardShortcut("c", modifiers: [.command, .option]).disabled(selected != 1)
            Button("Export Selected as HAR…") { if let list = traffic?.list { window?.requestExport(list.selectedRows.map(\.id)) } }.disabled(selected == 0)
        }
        CommandGroup(before: .windowList) {
            Button("Open in New Window") { if let scope = window?.selection?.workspace { openWindow(id: "workspace", value: scope) } }
                .keyboardShortcut("n", modifiers: [.command, .option]).disabled(window?.selection?.workspace == nil)
        }
    }
}
