import Core
import Foundation

package enum TypeFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All", api = "API/JSON", docs = "Docs", js = "JS", css = "CSS"
    case images = "Images", media = "Media", ws = "WS", other = "Other"
    package var id: Self { self }

    package init(_ type: ResourceType) {
        self = switch type {
        case .json: .api
        case .html: .docs
        case .js: .js
        case .css: .css
        case .image: .images
        case .media: .media
        case .websocket: .ws
        case .font, .text, .binary, .other: .other
        }
    }
}

/// One captured request, immutable so lists can still find the old position after an update.
package final class Row: Sendable, Identifiable {
    package let summary: ExchangeSummary
    let searchKey: String
    package var id: UUID { summary.id }

    package init(_ summary: ExchangeSummary) {
        self.summary = summary
        searchKey = "\(summary.method) \(summary.status.map(String.init) ?? "") \(summary.url)".lowercased()
    }
}

extension ExchangeSummary {
    package var isError: Bool {
        switch state {
        case .failed, .tlsFailed, .aborted: true
        case .pending, .complete: (status ?? 0) >= 400
        }
    }
}

package struct TrafficFilter: Equatable, Sendable {
    package var text = ""
    package var type = TypeFilter.all
    package var errorsOnly = false
    package var domain: String?
    package init(text: String = "", type: TypeFilter = .all, errorsOnly: Bool = false, domain: String? = nil) {
        self.text = text; self.type = type; self.errorsOnly = errorsOnly; self.domain = domain
    }

    package var isActive: Bool { self != TrafficFilter() }

    /// Words are combined with AND, so "post 500 api" narrows step by step.
    package struct Matcher: Sendable {
        let filter: TrafficFilter
        let words: [String]

        package func matches(_ row: Row) -> Bool {
            let s = row.summary
            if filter.type != .all, TypeFilter(s.type) != filter.type { return false }
            if filter.errorsOnly, !s.isError { return false }
            if let domain = filter.domain, s.host != domain { return false }
            return words.allSatisfy { row.searchKey.contains($0) }
        }
    }

    package var matcher: Matcher {
        Matcher(filter: self, words: text.lowercased().split(whereSeparator: \.isWhitespace).map(String.init))
    }
}

package enum SortColumn: String, CaseIterable, Sendable {
    case status, method, host, path, type, size, duration, started, source
}

/// No column means arrival order.
package struct SortOrder: Equatable, Sendable {
    package var column: SortColumn?
    package var ascending = true
    package init(column: SortColumn? = nil, ascending: Bool = true) { self.column = column; self.ascending = ascending }

    /// Ascending, then descending, then back to arrival order.
    package func clicking(_ clicked: SortColumn) -> SortOrder {
        if column != clicked { return SortOrder(column: clicked) }
        return ascending ? SortOrder(column: clicked, ascending: false) : SortOrder()
    }

    package func precedes(_ a: Row, _ b: Row) -> Bool {
        let order = compare(a.summary, b.summary)
        if order != 0 { return ascending ? order < 0 : order > 0 }
        return a.summary.seq < b.summary.seq
    }

    /// Whether an updated row stays where it was.
    func isSamePosition(_ a: Row, _ b: Row) -> Bool { compare(a.summary, b.summary) == 0 && a.summary.seq == b.summary.seq }

    private func compare(_ a: ExchangeSummary, _ b: ExchangeSummary) -> Int {
        func by<T: Comparable>(_ x: T, _ y: T) -> Int { x < y ? -1 : (x == y ? 0 : 1) }
        switch column {
        case nil: return 0
        case .status: return by(a.status ?? (a.isError ? 1000 : 0), b.status ?? (b.isError ? 1000 : 0))
        case .method: return by(a.method, b.method)
        case .host: return by(a.host, b.host)
        case .path: return by(a.path, b.path)
        case .type: return by(a.type.label, b.type.label)
        case .size: return by(a.responseSize ?? -1, b.responseSize ?? -1)
        case .duration: return by(a.duration ?? -1, b.duration ?? -1)
        case .started: return by(a.seq, b.seq)
        case .source: return by(a.source.name, b.source.name)
        }
    }
}
