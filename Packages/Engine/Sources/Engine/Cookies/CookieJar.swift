import Core
import Foundation

struct StoredCookie {
    var record: CookieRecord
    /// The forms this cookie was set in. Browsers only delete a cookie when the form matches.
    var hostOnly: Bool
    var withDomain: Bool
    var partitioned = false

    func isExpired(_ now: Date) -> Bool { record.expires.map { $0 <= now } ?? false }
}

/// Where and when cookies were seen.
struct CookieSighting {
    var source: Source
    var host: String
    /// Request target, with query.
    var target: String
    var tabID: String?
    var exchange: UUID
    var at = Date()
}

/// What each source's browser or app is believed to hold: cookies it sent, and cookies it was given.
struct CookieJar {
    private struct Key: Hashable { var source: String; var name: String }
    private static let limit = 10_000
    private var entries: [Key: [StoredCookie]] = [:]
    private var count = 0

    /// Sorted, without expired cookies. Slow for many cookies: call it on a copy, not under a lock.
    func list(now: Date = Date()) -> [CookieRecord] {
        var records: [CookieRecord] = []
        records.reserveCapacity(count)
        for list in entries.values {
            for cookie in list where !cookie.isExpired(now) { records.append(cookie.record) }
        }
        let keys = records.map(\.id)
        return records.indices.sorted { keys[$0] < keys[$1] }.map { records[$0] }
    }

    mutating func removeExpired(now: Date = Date()) { removeAll { $0.isExpired(now) } }

    func cookies(source: String, name: String) -> [StoredCookie] { entries[Key(source: source, name: name)] ?? [] }

    mutating func sent(_ pairs: [CookiePairs.Pair], _ seen: CookieSighting) {
        let path = CookieScope.withoutQuery(seen.target)
        var used = Set<String>()
        for pair in pairs {
            let name = WireText.display(pair.name), value = WireText.display(pair.value)
            edit(Key(source: seen.source.id, name: name)) { list in
                list.removeAll { $0.isExpired(seen.at) }
                let candidates = list.indices.filter { index in
                    let cookie = list[index], record = cookie.record
                    guard !used.contains(record.id) else { return false }
                    guard record.attributesKnown else { return record.domain == seen.host }
                    let hostFits = record.domain == seen.host || (cookie.withDomain && CookieScope.host(seen.host, within: record.domain))
                    return hostFits && CookieScope.path(path, within: record.path)
                }
                // Browsers send the most specific path first.
                let best = candidates.first { list[$0].record.value == value }
                    ?? candidates.max { list[$0].record.path.utf8.count < list[$1].record.path.utf8.count }
                let index: Int
                if let best {
                    index = best
                    list[index].record.value = value
                } else {
                    let record = CookieRecord(source: seen.source, name: name, value: value, domain: seen.host,
                                              attributesKnown: false, firstSeen: seen.at, lastExchange: seen.exchange)
                    if let same = list.firstIndex(where: { $0.record.id == record.id }) {
                        index = same
                    } else {
                        list.append(StoredCookie(record: record, hostOnly: true, withDomain: true))
                        index = list.count - 1
                    }
                }
                Self.touch(&list[index].record, seen)
                used.insert(list[index].record.id)
            }
        }
        trim()
    }

    mutating func received(_ cookies: [SetCookie], _ seen: CookieSighting) {
        for cookie in cookies {
            if let domain = cookie.domain {
                // A browser refuses cookies for other sites and for whole top-level domains.
                guard CookieScope.host(seen.host, within: domain), domain == seen.host || domain.contains(".") else { continue }
            }
            let name = WireText.display(cookie.name)
            var record = CookieRecord(
                source: seen.source, name: name, value: WireText.display(cookie.value), domain: cookie.domain ?? seen.host,
                path: WireText.display(cookie.path ?? CookieScope.defaultPath(seen.target)), expires: cookie.expires,
                httpOnly: cookie.httpOnly, secure: cookie.secure, sameSite: cookie.sameSite, attributesKnown: true,
                firstSeen: seen.at, lastExchange: seen.exchange)
            edit(Key(source: seen.source.id, name: name)) { list in
                list.removeAll { $0.isExpired(seen.at) }
                // Now that the attributes are known, the placeholder from a request is obsolete.
                if let index = list.firstIndex(where: { !$0.record.attributesKnown && $0.record.domain == seen.host }) {
                    record.firstSeen = list[index].record.firstSeen
                    record.tabIDs = list[index].record.tabIDs
                    list.remove(at: index)
                }
                let existing = list.firstIndex { $0.record.id == record.id }
                if cookie.isExpired {
                    if let existing { list.remove(at: existing) }
                    return
                }
                var stored = StoredCookie(record: record, hostOnly: cookie.domain == nil, withDomain: cookie.domain != nil,
                                          partitioned: cookie.partitioned)
                if let existing {
                    let old = list[existing]
                    stored.hostOnly = stored.hostOnly || (old.record.attributesKnown && old.hostOnly)
                    stored.withDomain = stored.withDomain || (old.record.attributesKnown && old.withDomain)
                    stored.record.firstSeen = old.record.firstSeen
                    stored.record.tabIDs.formUnion(old.record.tabIDs)
                    Self.touch(&stored.record, seen)
                    list[existing] = stored
                } else {
                    Self.touch(&stored.record, seen)
                    list.append(stored)
                }
            }
        }
        trim()
    }

    /// Cookies that a rule told the client to delete.
    mutating func expired(_ cookies: [SetCookie], sourceID: String, _ seen: CookieSighting) {
        for cookie in cookies {
            let domain = cookie.domain ?? seen.host, path = WireText.display(cookie.path ?? "/")
            edit(Key(source: sourceID, name: WireText.display(cookie.name))) { list in
                list.removeAll { stored in
                    stored.record.domain == domain && (stored.record.path == path || !stored.record.attributesKnown)
                }
            }
        }
    }

    private static func touch(_ record: inout CookieRecord, _ seen: CookieSighting) {
        record.source = seen.source
        record.lastSeen = seen.at
        record.lastExchange = seen.exchange
        if let tab = seen.tabID { record.tabIDs.insert(tab) }
    }

    private mutating func edit(_ key: Key, _ body: (inout [StoredCookie]) -> Void) {
        var list = entries[key] ?? []
        count -= list.count
        body(&list)
        count += list.count
        entries[key] = list.isEmpty ? nil : list
    }

    private mutating func removeAll(where matches: (StoredCookie) -> Bool) {
        for (key, list) in entries where list.contains(where: matches) {
            edit(key) { $0.removeAll(where: matches) }
        }
    }

    private mutating func trim() {
        guard count > Self.limit else { return }
        removeExpired()
        guard count > Self.limit else { return }
        let dates = entries.values.flatMap { $0.map(\.record.lastSeen) }.sorted()
        let cutoff = dates[dates.count / 10]
        removeAll { $0.record.lastSeen <= cutoff }
    }
}
