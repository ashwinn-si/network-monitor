import AppKit
import SwiftUI

/// NSOutlineView creates only the rows on screen and brings the arrow keys with it.
struct JSONTreeView: NSViewRepresentable {
    let root: JSONNode
    var onSelect: (JSONNode?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = context.coordinator.outline
        outline.style = .plain
        outline.rowHeight = 20
        outline.indentationPerLevel = 14
        outline.backgroundColor = .clear
        outline.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        outline.setAccessibilityLabel("JSON")
        for (id, title, width) in [("key", "Key", 190.0), ("value", "Value", 300.0)] {
            let column = NSTableColumn(identifier: .init(id))
            column.title = title
            column.width = width
            column.minWidth = 80
            column.maxWidth = 5000
            outline.addTableColumn(column)
        }
        outline.outlineTableColumn = outline.tableColumns[0]
        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        outline.onCopy = { [weak coordinator = context.coordinator] in coordinator?.copyValue() }
        let menu = NSMenu()
        menu.delegate = context.coordinator
        outline.menu = menu
        let scroll = NSScrollView()
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.onSelect = onSelect
        context.coordinator.show(root)
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate, NSMenuDelegate {
        let outline = JSONOutlineView()
        var onSelect: (JSONNode?) -> Void = { _ in }
        private var root: JSONNode?

        func show(_ new: JSONNode) {
            guard root !== new else { return }
            root = new
            outline.reloadData()
            // Open level by level while everything still fits in a few screens.
            var level = new.shown, rows = level.count
            while !level.isEmpty {
                let next = level.filter { !$0.shown.isEmpty }
                rows += next.reduce(0) { $0 + $1.shown.count }
                guard rows <= 80 else { break }
                next.forEach { outline.expandItem($0) }
                level = next.flatMap(\.shown)
            }
        }

        private func children(_ item: Any?) -> [JSONNode] {
            if let node = item as? JSONNode { return node.shown }
            guard let root else { return [] }
            return root.isContainer ? root.shown : [root]
        }

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(item).count }
        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(item)[index] }
        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { !children(item).isEmpty && (item as? JSONNode)?.isContainer == true }

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let tableColumn, let node = item as? JSONNode else { return nil }
            let cell: JSONCell
            if let reused = outlineView.makeView(withIdentifier: tableColumn.identifier, owner: nil) as? JSONCell { cell = reused } else {
                cell = JSONCell()
                cell.identifier = tableColumn.identifier
                let label = NSTextField(labelWithString: "")
                label.lineBreakMode = .byTruncatingTail
                label.translatesAutoresizingMaskIntoConstraints = false
                label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                cell.addSubview(label)
                cell.textField = label
                NSLayoutConstraint.activate([
                    label.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 2),
                    label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -2),
                    label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
            }
            guard let label = cell.textField else { return cell }
            if tableColumn.identifier.rawValue == "key" {
                label.font = .monospacedSystemFont(ofSize: 12, weight: .medium)
                cell.color = .labelColor
                label.stringValue = String((node.key ?? "").prefix(300))
            } else {
                label.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
                cell.color = switch node.kind {
                case .string: Palette.string
                case .number: Palette.number
                case .bool, .null: Palette.literal
                case .object, .array, .range: .secondaryLabelColor
                }
                label.stringValue = node.preview
            }
            return cell
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            onSelect(outline.item(atRow: outline.selectedRow) as? JSONNode)
        }

        private var target: JSONNode? {
            outline.item(atRow: outline.clickedRow >= 0 ? outline.clickedRow : outline.selectedRow) as? JSONNode
        }

        func copyValue() { target.map(copy) }

        private func copy(_ node: JSONNode) {
            if !node.isContainer { Pasteboard.copy(node.text); return }
            Task { Pasteboard.copy(await Task.detached { node.formatted() }.value) }
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            guard let node = target else { return }
            menu.addItem(ClosureItem("Copy Value") { [weak self] in self?.copy(node) })
            if let key = node.key, node.kind != .range { menu.addItem(ClosureItem("Copy Key") { Pasteboard.copy(key) }) }
            if node.isContainer, node.children.count <= JSONNode.chunk {
                menu.addItem(.separator())
                menu.addItem(ClosureItem("Expand") { [weak self] in self?.outline.expandItem(node) })
                menu.addItem(ClosureItem("Collapse All Inside") { [weak self] in self?.outline.collapseItem(node, collapseChildren: true) })
            }
        }
    }
}

/// Takes the highlight's text colour while selected, so values stay readable.
private final class JSONCell: NSTableCellView {
    var color = NSColor.labelColor { didSet { apply() } }
    override var backgroundStyle: NSView.BackgroundStyle { didSet { apply() } }
    private func apply() { textField?.textColor = backgroundStyle == .emphasized ? .alternateSelectedControlTextColor : color }
}

final class JSONOutlineView: NSOutlineView {
    var onCopy: () -> Void = {}
    @objc func copy(_ sender: Any?) { onCopy() }
    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(copy(_:)) ? selectedRow >= 0 : super.validateUserInterfaceItem(item)
    }
}
