import Core
import Foundation

/// A workspace that can have its own window.
public enum WorkspaceScope: Hashable, Codable, Sendable {
    case source(String)
    case tab(sourceID: String, tabID: String)

    /// Stands for a browser's requests that belong to no tab. Real tab ids contain a dash.
    public static let backgroundTabID = "background"

    public static func background(sourceID: String) -> WorkspaceScope {
        .tab(sourceID: sourceID, tabID: backgroundTabID)
    }

    package var sourceID: String {
        switch self {
        case .source(let id), .tab(let id, _): id
        }
    }

    /// The real tab, if any.
    package var tabID: String? {
        guard case .tab(_, let id) = self, id != Self.backgroundTabID else { return nil }
        return id
    }

    package var isBackground: Bool { self == .background(sourceID: sourceID) }
}

/// What the sidebar can select.
package enum SidebarItem: Hashable, Sendable {
    case all
    case setup
    case scope(WorkspaceScope)

    package var workspace: WorkspaceScope? {
        guard case .scope(let scope) = self else { return nil }
        return scope
    }

    package func contains(_ row: ExchangeSummary) -> Bool {
        switch self {
        case .all: true
        case .setup: false
        case .scope(.source(let id)): row.source.id == id
        case .scope(.tab(let source, let tab)):
            row.source.id == source && (tab == WorkspaceScope.backgroundTabID ? row.tabID == nil : row.tabID == tab)
        }
    }

    package func contains(_ cookie: CookieRecord) -> Bool {
        switch self {
        case .all: true
        case .setup: false
        case .scope(.source(let id)): cookie.source.id == id
        case .scope(.tab(let source, let tab)):
            cookie.source.id == source
                && (tab == WorkspaceScope.backgroundTabID ? cookie.tabIDs.isEmpty : cookie.tabIDs.contains(tab))
        }
    }

    /// Rules that can change this scope's traffic, including the ones that apply everywhere.
    package func isAffected(by rule: CookieRule) -> Bool {
        switch self {
        case .all: return true
        case .setup: return false
        case .scope(let scope):
            if let id = rule.sourceID, id != scope.sourceID { return false }
            guard let tab = rule.tabID, case .tab(_, let mine) = scope else { return true }
            return tab == mine
        }
    }
}
