import AppKit
import Core
import Testing
@testable import MonitorUI

/// The real table in a window that is never shown.
@MainActor @Suite struct TableTests {
    let store = MonitorStore(api: MockMonitorAPI(backlog: 0, perSecond: 0))
    let list: TrafficListModel
    let coordinator: TrafficTable.Coordinator
    let scroll: NSScrollView
    let window: NSWindow
    var table: NSTableView { coordinator.table }

    init() {
        list = TrafficListModel(store: store, scope: .all)
        coordinator = .init(list: list, window: WindowModel(store: store))
        scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 900, height: 300))
        window = NSWindow(contentRect: scroll.frame, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        scroll.documentView = coordinator.table
        window.contentView = scroll
        coordinator.build(showsSource: true)
        add(1...200)
        list.activate()
        scroll.layoutSubtreeIfNeeded()
    }

    private func add(_ range: ClosedRange<Int>) {
        store.receive(.exchanges(range.map { ExchangeSummary(seq: $0, source: .unknown, method: "GET", scheme: "https", host: "a.com", port: 443, path: "/\($0)") }))
        store.flush()
    }

    private var firstVisible: Int { list.rows[table.rows(in: table.visibleRect).location].summary.seq }
    private var showsLast: Bool { NSLocationInRange(list.rows.count - 1, table.rows(in: table.visibleRect)) }

    @Test func followsOnlyAtTheEnd() {
        table.scrollRowToVisible(199)
        #expect(showsLast)
        add(201...230)
        #expect(table.numberOfRows == 230 && showsLast)

        table.scroll(table.rect(ofRow: 100).origin)
        let before = firstVisible
        add(231...260)
        #expect(firstVisible == before && !showsLast)
        // Dropping the oldest rows does not move what is on screen.
        store.receive(.removed(list.rows.prefix(20).map(\.id)))
        store.flush()
        #expect(table.numberOfRows == 240 && firstVisible == before)
    }

    @Test func selectionStaysOnTheSameRequest() {
        table.selectRowIndexes([50], byExtendingSelection: false)
        let id = list.rows[50].id
        #expect(list.selection == [id])
        store.receive(.removed(list.rows.prefix(10).map(\.id)))
        store.flush()
        #expect(list.selection == [id] && table.selectedRow == 40)
        list.sort = SortOrder(column: .started, ascending: false)
        #expect(list.selection == [id] && list.rows[table.selectedRow].id == id)
        list.filter = TrafficFilter(text: "/199")
        #expect(list.selection.isEmpty && table.numberOfRows == 1 && table.selectedRow == -1)
    }
}
