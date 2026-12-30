import Core
import Foundation
import Observation

@MainActor
protocol TrafficListDisplay: AnyObject {
    func listWillChange()
    /// Removed indexes refer to the old rows; inserted and reloaded ones to the new rows.
    func listDidChange(removed: IndexSet, inserted: IndexSet, reloaded: IndexSet)
    func listDidReload()
}

/// Filtered, sorted rows of one scope. Kept up to date from changes alone; the full set is
/// only gone through when the scope opens or its search, filter or order changes.
@MainActor @Observable
package final class TrafficListModel: ChangeObserver {
    @ObservationIgnored let store: MonitorStore
    @ObservationIgnored package let scope: SidebarItem

    package private(set) var visibleCount = 0
    package private(set) var scopeCount = 0
    /// Response bytes of the visible rows.
    package private(set) var visibleBytes = 0
    package private(set) var hosts: [String] = []

    package var filter = TrafficFilter() { didSet { if filter != oldValue { matcher = filter.matcher; rebuild() } } }
    package var sort = SortOrder() { didSet { if sort != oldValue { rebuild() } } }
    package var selection: Set<UUID> = [] { didSet { if selection != oldValue { onSelection?() } } }

    @ObservationIgnored package private(set) var rows: [Row] = []
    @ObservationIgnored private var hostCounts: [String: Int] = [:]
    @ObservationIgnored private var matcher = TrafficFilter().matcher
    @ObservationIgnored private var active = false
    @ObservationIgnored weak var display: (any TrafficListDisplay)?
    @ObservationIgnored var onSelection: (() -> Void)?
    /// The selected request changed.
    @ObservationIgnored var onSelectedUpdate: (() -> Void)?

    package init(store: MonitorStore, scope: SidebarItem) { self.store = store; self.scope = scope }

    /// Lists that are not on screen do no work.
    package func activate() {
        guard !active else { return }
        active = true
        store.observe(self)
        rebuild()
        if !selection.isEmpty { onSelectedUpdate?() }
    }

    package func deactivate() {
        active = false
        store.stopObserving(self)
    }

    package func row(_ id: UUID) -> Row? { store.rows[id] }

    package var selectedRow: Row? { selection.count == 1 ? selection.first.flatMap(row) : nil }

    /// In list order.
    package var selectedRows: [Row] {
        selection.compactMap(row).sorted(by: sort.precedes)
    }

    private func rebuild() {
        guard active else { return }
        hostCounts.removeAll(keepingCapacity: true)
        var bytes = 0, inScope = 0
        var new: [Row] = []
        new.reserveCapacity(store.rows.count)
        for row in store.rows.values where scope.contains(row.summary) {
            inScope += 1
            hostCounts[row.summary.host, default: 0] += 1
            if matcher.matches(row) { new.append(row); bytes += row.summary.responseSize ?? 0 }
        }
        new.sort(by: sort.precedes)
        rows = new
        hosts = hostCounts.keys.sorted()
        publish(bytes: bytes, scopeCount: inScope)
        display?.listDidReload()
        if !selection.isEmpty {
            let kept = selection.filter { index(of: $0) != nil }
            if kept.count != selection.count { selection = kept }
        }
    }

    private func publish(bytes: Int, scopeCount count: Int) {
        if visibleCount != rows.count { visibleCount = rows.count }
        if visibleBytes != bytes { visibleBytes = bytes }
        if scopeCount != count { scopeCount = count }
    }

    package func index(of id: UUID) -> Int? { store.rows[id].flatMap(position) }

    private func position(_ row: Row) -> Int? {
        let i = insertionPoint(row)
        return i < rows.count && rows[i].id == row.id ? i : nil
    }

    /// First index whose row does not come before the given one.
    private func insertionPoint(_ row: Row) -> Int {
        if let last = rows.last, sort.precedes(last, row) { return rows.count }
        var low = 0, high = rows.count
        while low < high {
            let mid = (low + high) / 2
            if sort.precedes(rows[mid], row) { low = mid + 1 } else { high = mid }
        }
        return low
    }

    func apply(_ change: ChangeSet) {
        if change.cleared || change.inserted.count + change.updated.count + change.removed.count > 1500 {
            rebuild()
            onSelectedUpdate?()
            return
        }
        var bytes = visibleBytes, inScope = scopeCount, hostsChanged = false
        func countHost(_ host: String, _ by: Int) {
            let old = hostCounts[host] ?? 0
            hostCounts[host] = old + by == 0 ? nil : old + by
            if (old == 0) != (old + by == 0) { hostsChanged = true }
            inScope += by
        }

        var removals = IndexSet()
        var arriving: [Row] = [], reloaded: [Row] = []
        var replacements: [(Int, Row)] = []
        var selectedChanged = false
        for old in change.removed where scope.contains(old.summary) {
            countHost(old.summary.host, -1)
            guard matcher.matches(old), let i = position(old) else { continue }
            removals.insert(i)
            bytes -= old.summary.responseSize ?? 0
        }
        for (old, new) in change.updated {
            let was = scope.contains(old.summary), now = scope.contains(new.summary)
            guard was || now else { continue }
            if selection.contains(new.id) { selectedChanged = true }
            if was { countHost(old.summary.host, -1) }
            if now { countHost(new.summary.host, 1) }
            let oldIndex = was && matcher.matches(old) ? position(old) : nil
            let visible = now && matcher.matches(new)
            if let i = oldIndex {
                bytes -= old.summary.responseSize ?? 0
                if visible, sort.isSamePosition(old, new) {
                    replacements.append((i, new))
                    reloaded.append(new)
                    bytes += new.summary.responseSize ?? 0
                    continue
                }
                removals.insert(i)
            }
            if visible { arriving.append(new); bytes += new.summary.responseSize ?? 0 }
        }
        for new in change.inserted where scope.contains(new.summary) {
            countHost(new.summary.host, 1)
            if matcher.matches(new) { arriving.append(new); bytes += new.summary.responseSize ?? 0 }
        }

        if !removals.isEmpty || !arriving.isEmpty || !replacements.isEmpty {
            display?.listWillChange()
            for (i, row) in replacements { rows[i] = row }
            for range in removals.rangeView.reversed() { rows.removeSubrange(range) }
            var insertions = IndexSet()
            arriving.sort(by: sort.precedes)
            for row in arriving {
                let i = insertionPoint(row)
                rows.insert(row, at: i)
                insertions.insert(i)
            }
            display?.listDidChange(removed: removals, inserted: insertions, reloaded: IndexSet(reloaded.compactMap(position)))
        }
        publish(bytes: bytes, scopeCount: inScope)
        if hostsChanged { hosts = hostCounts.keys.sorted() }
        // Rows that stop matching the filter leave the selection with the list.
        if !selection.isEmpty, !removals.isEmpty {
            let kept = selection.filter { index(of: $0) != nil }
            if kept.count != selection.count { selection = kept }
        }
        if selectedChanged { onSelectedUpdate?() }
    }
}
