import AppKit
import Core
import SwiftUI
import Testing
@testable import MonitorUI

/// Selecting a request must show its details without any further step, at any size and timing.
@MainActor @Suite struct InspectorLayoutTests {
    private func views<T: NSView>(_ type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(type, in: $0) }
    }

    @Test func bothPanesAlwaysGetRoom() {
        for total in stride(from: 20.0, through: 2000, by: 20) {
            for fraction in [-1, 0, 0.42, 1, 5] {
                let top = SplitLayout.top(total: total, fraction: fraction, minTop: 110, minBottom: 190)
                #expect(top > 0 && total - top > 0)
                if total >= 300 { #expect(top >= 110 && total - top >= 190) }
            }
        }
    }

    @Test(arguments: [NSSize(width: 1280, height: 800), NSSize(width: 1000, height: 650), NSSize(width: 860, height: 520)])
    func selectionShowsTheInspector(size: NSSize) async throws {
        for resizesLate in [false, true, false, true] {
            let api = MockMonitorAPI(backlog: 220, perSecond: 0)
            let model = WindowModel(store: MonitorStore(api: api))
            let host = NSHostingController(rootView: MonitorRootView(window: model))
            host.sizingOptions = .minSize
            let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 700, height: 300), styleMask: [.titled, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentViewController = host
            let frame = NSRect(origin: NSPoint(x: -20_000, y: -20_000), size: size)
            if !resizesLate { window.setFrame(frame, display: true) }
            window.orderBack(nil)
            if resizesLate { try await Task.sleep(for: .milliseconds(50)); window.setFrame(frame, display: true) }
            let row = try #require(api.exchanges().last { $0.path.hasPrefix("/api/v2/products") })
            model.current?.list.selection = [row.id]

            let content = try #require(window.contentView)
            func inspectorHeight() -> CGFloat { views(JSONOutlineView.self, in: content).first?.enclosingScrollView?.visibleRect.height ?? 0 }
            func tableHeight() -> CGFloat { views(MonitorTableView.self, in: content).first?.enclosingScrollView?.visibleRect.height ?? 0 }
            for _ in 0..<150 where inspectorHeight() < 30 { try await Task.sleep(for: .milliseconds(20)) }
            #expect(inspectorHeight() >= 30, "\(size), late resize: \(resizesLate)")
            #expect(tableHeight() >= 80)
            window.close()
        }
    }
}
