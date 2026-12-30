import AppKit
import Core
import MonitorUI
import SwiftUI

struct PreviewApp: App {
    @NSApplicationDelegateAdaptor(Delegate.self) private var delegate
    @State private var store = MonitorStore(api: MockMonitorAPI())

    var body: some Scene {
        WindowGroup { MonitorRootView(store: store) }.defaultSize(width: 1200, height: 780).commands { MonitorCommands() }
        WindowGroup(id: "workspace", for: WorkspaceScope.self) { $scope in
            if let scope { WorkspaceWindowView(store: store, scope: scope) }
        }
        Settings { SettingsView(store: store) }
    }

    final class Delegate: NSObject, NSApplicationDelegate {
        func applicationDidFinishLaunching(_ notification: Notification) {
            guard CommandLine.arguments.contains("--menus") else { NSApp.setActivationPolicy(.regular); return }
            // Prints the menu bar without showing anything, then quits.
            NSApp.setActivationPolicy(.prohibited)
            NSApp.windows.forEach { $0.alphaValue = 0 }
            Task {
                try? await Task.sleep(for: .seconds(2))
                func show(_ menu: NSMenu, _ indent: String) {
                    for item in menu.items where !item.isHidden {
                        print(indent + (item.isSeparatorItem ? "--" : item.title), item.keyEquivalent.isEmpty ? "" : "[\(item.keyEquivalentModifierMask.rawValue >> 17) \(item.keyEquivalent)]")
                        if let sub = item.submenu { show(sub, indent + "    ") }
                    }
                }
                NSApp.mainMenu.map { show($0, "") }
                exit(0)
            }
        }
    }
}

if let flag = CommandLine.arguments.firstIndex(of: "--snapshot"), CommandLine.arguments.indices.contains(flag + 1) {
    Snapshots.run(folder: URL(filePath: CommandLine.arguments[flag + 1], directoryHint: .isDirectory))
} else if CommandLine.arguments.contains("--benchmark") {
    Benchmark.run()
} else {
    PreviewApp.main()
}
