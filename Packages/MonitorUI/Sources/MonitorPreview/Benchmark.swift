import AppKit
import Core
import MonitorUI
import SwiftUI

/// Compares the app's table with SwiftUI's Table: 5,000 rows, 100 new rows, 200 updates and
/// 100 removals a second, delivered in ten batches a second for five seconds, off screen.
@MainActor
enum Benchmark {
    static func run() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Task {
            let feed = Feed()
            let store = MonitorStore(api: feed.api)
            for row in feed.rows { store.receive(.exchanges([row])) }
            store.flush()
            await measure("Whole app window (NSTableView)", MonitorRootView(window: WindowModel(store: store))) {
                let (changed, removed) = feed.step()
                store.receive(.exchanges(changed))
                store.receive(.removed(removed))
            }
            let plain = Plain()
            plain.rows = feed.rows
            await measure("SwiftUI Table alone", PlainTable(model: plain)) {
                _ = feed.step()
                plain.rows = feed.rows
            }
            exit(0)
        }
        app.run()
    }

    private static func measure(_ name: String, _ view: some View, step: () -> Void) async {
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 1200, height: 780), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: view)
        window.setFrame(NSRect(x: -20_000, y: -20_000, width: 1200, height: 780), display: true)
        window.orderBack(nil)
        try? await Task.sleep(for: .seconds(2))
        var worst = 0.0
        let cpu = clock(), clockStart = ContinuousClock.now
        // How late a 5 ms timer fires is how long the main thread was busy.
        let probe = Task {
            while !Task.isCancelled {
                let start = ContinuousClock.now
                try? await Task.sleep(for: .milliseconds(5))
                worst = max(worst, (ContinuousClock.now - start) / .milliseconds(1) - 5)
            }
        }
        for _ in 0..<50 { step(); try? await Task.sleep(for: .milliseconds(100)) }
        probe.cancel()
        let used = Double(clock() - cpu) / Double(CLOCKS_PER_SEC), elapsed = (ContinuousClock.now - clockStart) / .seconds(1)
        print("\(name): \(Int(used / elapsed * 100))% CPU, longest main-thread stall \(Int(worst)) ms")
        window.close()
    }

    @MainActor final class Feed {
        let api = MockMonitorAPI(backlog: 0, perSecond: 0)
        var rows: [ExchangeSummary] = []
        private var seq = 0
        private let sources = (0..<12).map { Source(id: "app:s\($0)", name: "Source \($0)", kind: $0 < 4 ? .browser : .app) }

        init() { rows = (0..<5000).map { _ in new() } }

        private func new() -> ExchangeSummary {
            seq += 1
            return ExchangeSummary(seq: seq, source: sources[seq % 12], method: "GET", scheme: "https", host: "host\(seq % 60).example.com", port: 443, path: "/items/\(seq)?q=1")
        }

        func step() -> ([ExchangeSummary], [UUID]) {
            let removed = rows.prefix(10).map(\.id)
            rows.removeFirst(10)
            rows += (0..<10).map { _ in new() }
            for i in (rows.count - 20)..<rows.count {
                rows[i].responseSize = (rows[i].responseSize ?? 0) + 100
                if i < rows.count - 10 { rows[i].state = .complete; rows[i].status = 200; rows[i].duration = 0.1 }
            }
            return (Array(rows.suffix(20)), removed)
        }
    }

    @MainActor @Observable final class Plain { var rows: [ExchangeSummary] = [] }

    struct PlainTable: View {
        let model: Plain
        var body: some View {
            Table(model.rows) {
                TableColumn("Status") { Text($0.status.map(String.init) ?? "") }
                TableColumn("Method") { Text($0.method) }
                TableColumn("Host") { Text($0.host) }
                TableColumn("Path") { Text($0.path) }
                TableColumn("Size") { Text(String($0.responseSize ?? 0)) }
                TableColumn("Source") { Text($0.source.name) }
            }
        }
    }
}
