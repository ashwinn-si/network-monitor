import AppKit
import Core
import MonitorUI
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = AppController()
    private(set) lazy var store = MonitorStore(api: controller)
    private var signals: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Quit cleanly on Ctrl-C and `kill` too, so the proxy settings are restored.
        for number in [SIGINT, SIGTERM, SIGHUP] {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            // Not directly: terminating from inside a main-queue block would stop the queue
            // that the shutdown work needs, and hang.
            source.setEventHandler { RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } } }
            source.resume()
            signals.append(source)
        }
        Task { await controller.launch() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            await controller.retireTabTagging()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) { controller.shutDown() }

    // Closing the window must not silently stop a capture that is in use.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct NetworkMonitorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("Network Monitor", id: "main") {
            MonitorRootView(store: delegate.store, opensGuideAtLaunch: true)
                .frame(minWidth: 1000, minHeight: 620)
        }
        .defaultSize(width: 1360, height: 840)
        .commands { MonitorCommands() }

        WindowGroup(id: "workspace", for: WorkspaceScope.self) { $scope in
            if let scope {
                WorkspaceWindowView(store: delegate.store, scope: scope)
                    .frame(minWidth: 800, minHeight: 500)
            }
        }
        .defaultSize(width: 1200, height: 760)
        // Scopes refer to live traffic, so there is nothing to restore after a relaunch.
        .restorationBehavior(.disabled)

        SwiftUI.Settings { SettingsView(store: delegate.store) }
    }
}
