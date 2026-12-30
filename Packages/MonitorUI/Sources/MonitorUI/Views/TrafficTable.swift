import AppKit
import Core
import SwiftUI

/// NSTableView rather than SwiftUI's Table: rows can be inserted, removed and redrawn one by
/// one, so an update costs the same with 50 rows as with 5,000 (Table compares all rows each time).
struct TrafficTable: NSViewRepresentable {
    let list: TrafficListModel
    let window: WindowModel
    var showsSource: Bool
    /// Increases when the search field hands over the keyboard.
    var focusRequest: Int
    var onOpen: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(list: list, window: window) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = context.coordinator.table
        context.coordinator.build(showsSource: showsSource)
        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        context.coordinator.focusRequest = focusRequest
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        let coordinator = context.coordinator
        coordinator.onOpen = onOpen
        coordinator.showSort(list.sort)
        coordinator.syncSelection()
        if coordinator.focusRequest != focusRequest {
            coordinator.focusRequest = focusRequest
            coordinator.takeFocus()
        }
    }

    static func dismantleNSView(_ view: NSScrollView, coordinator: Coordinator) {
        if coordinator.list.display === coordinator { coordinator.list.display = nil }
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate, TrafficListDisplay {
        let list: TrafficListModel
        let window: WindowModel
        let table = MonitorTableView()
        var onOpen: () -> Void = {}
        var focusRequest = 0
        private var updating = false
        private var wasAtEnd = true
        private var anchor: (id: UUID, offset: CGFloat)?

        init(list: TrafficListModel, window: WindowModel) {
            self.list = list
            self.window = window
        }

        func build(showsSource: Bool) {
            table.style = .fullWidth
            table.rowHeight = 22
            table.usesAlternatingRowBackgroundColors = true
            table.allowsMultipleSelection = true
            table.allowsColumnReordering = true
            table.columnAutoresizingStyle = .noColumnAutoresizing
            table.intercellSpacing = NSSize(width: 10, height: 0)
            table.setAccessibilityLabel("Requests")
            for column in Column.all where column.id != .source || showsSource {
                let c = NSTableColumn(identifier: .init(column.id.rawValue))
                c.title = column.title
                c.width = column.width
                c.minWidth = column.minWidth
                c.maxWidth = 2000
                c.headerCell.alignment = column.trailing ? .right : .left
                c.headerToolTip = "Sort by \(column.title.lowercased()). Click a third time for arrival order."
                table.addTableColumn(c)
            }
            table.dataSource = self
            table.delegate = self
            table.target = self
            table.doubleAction = #selector(openRow)
            table.onReturn = { [weak self] in self?.onOpen() }
            table.onCopy = { [weak self] in
                guard let self else { return }
                self.window.copyURLs(self.list.selectedRows)
            }
            let menu = NSMenu()
            menu.delegate = self
            table.menu = menu
            list.display = self
            listDidReload()
        }

        @objc private func openRow() { if table.clickedRow >= 0 { onOpen() } }

        func takeFocus() {
            table.window?.makeFirstResponder(table)
            if table.selectedRow < 0, !list.rows.isEmpty { table.selectRowIndexes([0], byExtendingSelection: false); table.scrollRowToVisible(0) }
        }

        // MARK: Live updates

        private var isAtEnd: Bool {
            let visible = table.visibleRect
            return visible.isEmpty || visible.maxY >= table.bounds.maxY - table.rowHeight
        }

        func listWillChange() {
            wasAtEnd = isAtEnd
            let top = table.visibleRect.minY + (table.headerView?.frame.height ?? 0)
            let first = table.row(at: NSPoint(x: 1, y: top))
            anchor = list.rows.indices.contains(first) ? (list.rows[first].id, table.rect(ofRow: first).minY - table.visibleRect.minY) : nil
        }

        func listDidChange(removed: IndexSet, inserted: IndexSet, reloaded: IndexSet) {
            updating = true
            if !removed.isEmpty || !inserted.isEmpty {
                table.beginUpdates()
                table.removeRows(at: removed, withAnimation: [])
                table.insertRows(at: inserted, withAnimation: [])
                table.endUpdates()
            }
            if !reloaded.isEmpty { table.reloadData(forRowIndexes: reloaded, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns)) }
            updating = false
            syncSelection()
            // Follow new requests only when already at the end; otherwise keep the same rows in view.
            if wasAtEnd, list.sort.column == nil {
                if !inserted.isEmpty { table.scrollRowToVisible(list.rows.count - 1) }
            } else if let anchor, !removed.isEmpty || !inserted.isEmpty, let i = list.index(of: anchor.id) {
                let y = table.rect(ofRow: i).minY - anchor.offset
                if abs(y - table.visibleRect.minY) > 0.5 { table.scroll(NSPoint(x: table.visibleRect.minX, y: y)) }
            }
        }

        func listDidReload() {
            let atEnd = isAtEnd
            updating = true
            table.reloadData()
            updating = false
            syncSelection()
            if let selected = table.selectedRowIndexes.first { table.scrollRowToVisible(selected) }
            else if atEnd, list.sort.column == nil, !list.rows.isEmpty { table.scrollRowToVisible(list.rows.count - 1) }
        }

        /// The model owns the selection by id; the table only knows positions.
        func syncSelection() {
            guard !updating else { return }
            let wanted = IndexSet(list.selection.compactMap { list.index(of: $0) })
            guard wanted != table.selectedRowIndexes else { return }
            updating = true
            table.selectRowIndexes(wanted, byExtendingSelection: false)
            updating = false
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !updating else { return }
            list.selection = Set(table.selectedRowIndexes.compactMap { list.rows.indices.contains($0) ? list.rows[$0].id : nil })
        }

        // MARK: Sorting

        func tableView(_ tableView: NSTableView, didClick tableColumn: NSTableColumn) {
            guard let column = SortColumn(rawValue: tableColumn.identifier.rawValue) else { return }
            list.sort = list.sort.clicking(column)
            showSort(list.sort)
        }

        func showSort(_ sort: SortOrder) {
            for column in table.tableColumns {
                let sorted = column.identifier.rawValue == sort.column?.rawValue
                let image = sorted ? NSImage(named: sort.ascending ? "NSAscendingSortIndicator" : "NSDescendingSortIndicator") : nil
                if table.indicatorImage(in: column) !== image { table.setIndicatorImage(image, in: column) }
                if sorted, table.highlightedTableColumn !== column { table.highlightedTableColumn = column }
            }
            if sort.column == nil, table.highlightedTableColumn != nil { table.highlightedTableColumn = nil }
        }

        // MARK: Cells

        func numberOfRows(in tableView: NSTableView) -> Int { list.rows.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let tableColumn, let id = SortColumn(rawValue: tableColumn.identifier.rawValue), list.rows.indices.contains(row) else { return nil }
            let cell = table.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? TrafficCell ?? TrafficCell(id)
            cell.show(list.rows[row].summary)
            return cell
        }

        // MARK: Menu

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard list.rows.indices.contains(table.clickedRow) else { return }
            let clicked = list.rows[table.clickedRow]
            let rows = table.selectedRowIndexes.contains(table.clickedRow) ? list.selectedRows : [clicked]
            func add(_ title: String, _ action: @escaping @MainActor () -> Void) { menu.addItem(ClosureItem(title, action)) }
            let window = window, list = list
            add(rows.count == 1 ? "Copy URL" : "Copy \(rows.count) URLs") { window.copyURLs(rows) }
            if rows.count == 1 { add("Copy as cURL") { window.copyCurl(clicked.id) } }
            menu.addItem(.separator())
            let host = clicked.summary.host
            if list.filter.domain == host { add("Show All Domains") { list.filter.domain = nil } }
            else { add("Show Only \(host)") { list.filter.domain = host } }
            if window.store.status.settings.passthroughHosts.contains(where: { $0.caseInsensitiveCompare(host) == .orderedSame }) {
                add("Decrypt \(host) Again") { window.setPassthrough(host, false) }
            } else if clicked.summary.scheme != "http", !window.store.status.settings.isPassthrough(host) {
                add("Don’t Decrypt \(host)") { window.setPassthrough(host, true) }
            }
            menu.addItem(.separator())
            add(rows.count == 1 ? "Export as HAR…" : "Export \(rows.count) Requests as HAR…") { window.requestExport(rows.map(\.id)) }
        }
    }

    struct Column {
        let id: SortColumn
        let title: String
        let width: CGFloat
        let minWidth: CGFloat
        var trailing = false

        static let all = [
            Column(id: .status, title: "Status", width: 54, minWidth: 48),
            Column(id: .method, title: "Method", width: 62, minWidth: 50),
            Column(id: .host, title: "Host", width: 140, minWidth: 70),
            Column(id: .path, title: "Path", width: 200, minWidth: 90),
            Column(id: .type, title: "Type", width: 46, minWidth: 40),
            Column(id: .size, title: "Size", width: 58, minWidth: 48, trailing: true),
            Column(id: .duration, title: "Duration", width: 62, minWidth: 54, trailing: true),
            Column(id: .started, title: "Time", width: 62, minWidth: 56, trailing: true),
            Column(id: .source, title: "Source", width: 110, minWidth: 60),
        ]
    }
}

final class ClosureItem: NSMenuItem {
    private let run: @MainActor () -> Void
    init(_ title: String, _ run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    @available(*, unavailable) required init(coder: NSCoder) { fatalError("not used") }
    @objc private func fire() {
        let run = run
        MainActor.assumeIsolated { run() }
    }
}

final class MonitorTableView: NSTableView {
    var onReturn: () -> Void = {}
    var onCopy: () -> Void = {}

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 { onReturn() } else { super.keyDown(with: event) }
    }

    @objc func copy(_ sender: Any?) { onCopy() }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(copy(_:)) ? selectedRow >= 0 : super.validateUserInterfaceItem(item)
    }

    /// The path column takes whatever width is left, until someone sizes it by hand.
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fillWidth()
    }

    private var fittedWidth: CGFloat = 0
    private func fillWidth() {
        guard let available = enclosingScrollView?.contentSize.width, available != fittedWidth, available > 100,
              let path = tableColumns.first(where: { $0.identifier.rawValue == SortColumn.path.rawValue }) else { return }
        fittedWidth = available
        // On a narrow window the path matters more than the clock time, which the inspector also shows.
        if let time = tableColumns.first(where: { $0.identifier.rawValue == SortColumn.started.rawValue }), time.isHidden != (available < 800) {
            time.isHidden = available < 800 && highlightedTableColumn !== time
        }
        let used = tableColumns.reduce(0) { $1.isHidden ? $0 : $0 + ($1 === path ? 0 : $1.width) + intercellSpacing.width }
        path.width = max(path.minWidth, available - used - 6)
    }
}

/// One text cell. Colours follow the selection so that text stays readable on the highlight.
private final class TrafficCell: NSTableCellView {
    private let label = NSTextField(labelWithString: "")
    private let icon: NSImageView?
    private let column: SortColumn
    private var color = NSColor.labelColor

    init(_ column: SortColumn) {
        self.column = column
        icon = column == .source ? NSImageView() : nil
        super.init(frame: .zero)
        identifier = .init(column.rawValue)
        label.lineBreakMode = column == .host ? .byTruncatingHead : .byTruncatingTail
        label.cell?.truncatesLastVisibleLine = true
        label.allowsExpansionToolTips = true
        switch column {
        case .size, .duration, .started:
            label.alignment = .right
            label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        case .status: label.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        case .method: label.font = .systemFont(ofSize: 11, weight: .semibold)
        default: label.font = .systemFont(ofSize: 12)
        }
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        textField = label
        var constraints = [label.trailingAnchor.constraint(equalTo: trailingAnchor), label.centerYAnchor.constraint(equalTo: centerYAnchor)]
        if let icon {
            icon.translatesAutoresizingMaskIntoConstraints = false
            icon.imageScaling = .scaleProportionallyDown
            icon.setAccessibilityElement(false)
            addSubview(icon)
            constraints += [icon.leadingAnchor.constraint(equalTo: leadingAnchor), icon.centerYAnchor.constraint(equalTo: centerYAnchor),
                            icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16),
                            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5)]
        } else {
            constraints.append(label.leadingAnchor.constraint(equalTo: leadingAnchor))
        }
        NSLayoutConstraint.activate(constraints)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ s: ExchangeSummary) {
        color = .labelColor
        let text: String
        switch column {
        case .status:
            text = s.statusLabel
            color = Palette.status(s)
            label.setAccessibilityLabel(s.statusDescription)
            label.toolTip = s.error ?? s.statusDescription
        case .method: text = s.method; color = Palette.method(s.method)
        case .host: text = s.host
        case .path: text = s.path; color = s.path == "/" ? .secondaryLabelColor : .labelColor
        case .type: text = s.type.label; color = .secondaryLabelColor
        case .size: text = Format.bytes(s.responseSize); color = .secondaryLabelColor
        case .duration: text = Format.duration(s.duration); color = .secondaryLabelColor
        case .started: text = Format.time(s.startedAt); color = .secondaryLabelColor
        case .source:
            text = s.source.name
            icon?.image = AppIdentity.icon(s.source)
            icon?.contentTintColor = .secondaryLabelColor
        }
        if label.stringValue != text { label.stringValue = text }
        applyColor()
    }

    override var backgroundStyle: NSView.BackgroundStyle { didSet { applyColor() } }

    private func applyColor() { label.textColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : color }
}
