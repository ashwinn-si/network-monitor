import Core
import Foundation

/// Browser tabs as reported by the companion extension.
struct TabList {
    private struct Entry { var tab: BrowserTab; var instance: String }
    private var entries: [Entry] = []
    /// Exchanges per tab, also for tabs not reported yet.
    private var uses: [String: Int] = [:]
    /// Last report of each browser profile with open tabs.
    private var reports: [String: TimeInterval] = [:]

    var snapshot: [BrowserTab] { entries.map(\.tab) }

    /// The new open tabs of one browser profile. Missing ones were closed.
    mutating func replace(instance: String, with tabs: [BrowserTab], at time: TimeInterval) {
        reports[instance] = tabs.isEmpty ? nil : time
        var incoming: [String: BrowserTab] = [:]
        for tab in tabs { incoming[tab.id] = tab }
        for index in entries.indices where entries[index].instance == instance {
            if var tab = incoming.removeValue(forKey: entries[index].tab.id) {
                tab.openedAt = entries[index].tab.openedAt
                entries[index].tab = tab
            } else {
                entries[index].tab.isOpen = false
                entries[index].tab.isActive = false
            }
        }
        for tab in tabs {
            if let new = incoming.removeValue(forKey: tab.id) { entries.append(Entry(tab: new, instance: instance)) }
        }
        dropUnused()
    }

    var oldestReport: TimeInterval? { reports.values.min() }

    mutating func restartClocks(at time: TimeInterval) { reports = reports.mapValues { _ in time } }

    /// Closes the tabs of profiles not heard from since `limit`. Returns whether there were any.
    mutating func closeSilent(since limit: TimeInterval) -> Bool {
        let silent = reports.filter { $0.value <= limit }.keys
        for instance in silent { replace(instance: instance, with: [], at: limit) }
        return !silent.isEmpty
    }

    mutating func use(_ id: String) { uses[id, default: 0] += 1 }

    /// Returns whether the list changed.
    mutating func unuse(_ id: String) -> Bool {
        guard let count = uses[id] else { return false }
        uses[id] = count > 1 ? count - 1 : nil
        return count > 1 ? false : dropUnused()
    }

    mutating func unuseAll() -> Bool {
        uses.removeAll()
        return dropUnused()
    }

    @discardableResult
    private mutating func dropUnused() -> Bool {
        let before = entries.count
        entries.removeAll { !$0.tab.isOpen && uses[$0.tab.id] == nil }
        return entries.count != before
    }
}
