import Core
import Foundation

/// The cookie rules, plus the parts of applying them that need shared state.
final class RuleBook: Sendable {
    private let rules: Locked<[CookieRule]>
    private let store: CaptureStore

    init(_ rules: [CookieRule], store: CaptureStore) {
        self.rules = Locked(rules)
        self.store = store
    }

    var all: [CookieRule] { rules.with { $0 } }

    func save(_ rule: CookieRule) {
        edit { rules in
            if let index = rules.firstIndex(where: { $0.id == rule.id }) { rules[index] = rule } else { rules.append(rule) }
        }
    }

    func delete(_ id: UUID) { edit { $0.removeAll { $0.id == id } } }

    /// The report happens under the lock so that snapshots cannot overtake each other.
    private func edit(_ body: (inout [CookieRule]) -> Void) {
        rules.with { rules in
            body(&rules)
            store.report(rules: rules)
        }
    }

    func applyToRequest(_ context: CookieRules.Context, _ fields: inout HTTPFields) -> Bool {
        let rules = all
        return !rules.isEmpty && CookieRules.applyToRequest(rules, context, &fields)
    }

    /// Blocks first, then one-time deletions, which must come last to win over the server's own Set-Cookie.
    func applyToResponse(_ context: CookieRules.Context, _ fields: inout HTTPFields) -> Bool {
        let rules = all
        guard !rules.isEmpty else { return false }
        var modified = CookieRules.applyBlocks(rules, context, &fields)
        for rule in rules where rule.action == .expire && CookieRules.matches(rule, context) {
            guard let headers = fire(rule, context) else { continue }
            for header in headers { fields.add("Set-Cookie", header) }
            modified = true
        }
        return modified
    }

    /// Uses the rule up, once even when several responses arrive together.
    private func fire(_ rule: CookieRule, _ context: CookieRules.Context) -> [String]? {
        let name = rule.name
        let known = context.sourceID.map { source in store.state.with { $0.jar.cookies(source: source, name: name) } } ?? []
        let headers = CookieRules.expiry(for: rule, context, known: known)
        guard !headers.isEmpty else { return nil }
        var won = false
        edit { rules in
            guard let index = rules.firstIndex(where: { $0.id == rule.id }), rules[index].enabled else { return }
            rules[index].enabled = false
            won = true
        }
        guard won else { return nil }
        if let source = context.sourceID {
            // Also while paused, so the list does not keep showing a deleted cookie.
            let deletions = headers.compactMap { SetCookie($0) }
            let seen = CookieSighting(source: .unknown, host: context.host, target: context.target, exchange: rule.id)
            store.editJar { $0.expired(deletions, sourceID: source, seen) }
        }
        return headers
    }
}
