import Core
import Foundation

/// Applies cookie rules to the headers that go over the wire. Pure functions.
enum CookieRules {
    struct Context {
        var host: String
        /// Request target, with query.
        var target: String
        var secure: Bool
        var sourceID: String?
        var tabID: String?
    }

    static func domain(_ rule: CookieRule) -> String {
        var domain = rule.domain.trimmed.lowercased()
        if domain.hasPrefix("*") { domain.removeFirst() }
        if domain.hasPrefix(".") { domain.removeFirst() }
        return domain
    }

    /// Whether a rule for one source might apply, so it is worth waiting to learn the source.
    static func needsSource(_ rules: [CookieRule], host: String) -> Bool {
        rules.contains { $0.enabled && $0.sourceID != nil && CookieScope.host(host, within: domain($0)) }
    }

    static func matches(_ rule: CookieRule, _ context: Context) -> Bool {
        guard rule.enabled, !name(rule).isEmpty, CookieScope.host(context.host, within: domain(rule)) else { return false }
        if let source = rule.sourceID, source != context.sourceID { return false }
        if let tab = rule.tabID, tab != context.tabID { return false }
        return true
    }

    // MARK: Requests

    /// Block wins over override. Returns whether anything changed.
    static func applyToRequest(_ rules: [CookieRule], _ context: Context, _ fields: inout HTTPFields) -> Bool {
        let path = CookieScope.withoutQuery(context.target)
        let active = rules.filter { rule in
            rule.action != .expire && matches(rule, context) && self.path(rule).map { CookieScope.path(path, within: $0) } ?? true
        }
        guard !active.isEmpty else { return false }
        let blocked = Set(active.filter { $0.action == .block }.map(name))
        var overrides: [(name: String, value: String)] = []
        for rule in active where rule.action == .override && !blocked.contains(name(rule)) {
            overrides.removeAll { $0.name == name(rule) }
            overrides.append((name(rule), clean(rule.value ?? "")))
        }

        var changed = false
        var found = Set<String>()
        var emptied = false
        for index in fields.list.indices where fields.list[index].isNamed("Cookie") {
            var touched = false
            var segments: [String] = []
            for segment in fields.list[index].value.split(separator: ";") {
                guard let pair = CookiePairs.pair(segment) else { continue }
                if blocked.contains(pair.name) { touched = true; continue }
                if let override = overrides.first(where: { $0.name == pair.name }) {
                    found.insert(pair.name)
                    if pair.value != override.value {
                        touched = true
                        segments.append("\(override.name)=\(override.value)")
                        continue
                    }
                }
                segments.append(segment.trimmed)
            }
            if touched {
                changed = true
                fields.list[index].value = segments.joined(separator: "; ")
                emptied = emptied || segments.isEmpty
            }
        }
        if emptied { fields.list.removeAll { $0.isNamed("Cookie") && $0.value.isEmpty } }
        for missing in overrides where !found.contains(missing.name) {
            changed = true
            let text = "\(missing.name)=\(missing.value)"
            if let index = fields.list.lastIndex(where: { $0.isNamed("Cookie") }) {
                fields.list[index].value += fields.list[index].value.isEmpty ? text : "; " + text
            } else {
                fields.add("Cookie", text)
            }
        }
        return changed
    }

    // MARK: Responses

    /// Strips Set-Cookie headers of blocked cookies.
    static func applyBlocks(_ rules: [CookieRule], _ context: Context, _ fields: inout HTTPFields) -> Bool {
        let blocks = rules.filter { $0.action == .block && matches($0, context) }
        guard !blocks.isEmpty else { return false }
        let before = fields.list.count
        fields.list.removeAll { field in
            guard field.isNamed("Set-Cookie"), let cookie = SetCookie(field.value) else { return false }
            let cookiePath = cookie.path ?? CookieScope.defaultPath(context.target)
            return blocks.contains { name($0) == cookie.name && (path($0).map { CookieScope.path(cookiePath, within: $0) } ?? true) }
        }
        return fields.list.count != before
    }

    /// The Set-Cookie headers that make the client delete the rule's cookie, or none when this
    /// response cannot delete it (then the rule keeps waiting for one that can).
    static func expiry(for rule: CookieRule, _ context: Context, known: [StoredCookie]) -> [String] {
        guard rule.action == .expire, matches(rule, context) else { return [] }
        // Cookies are identified by their path. Rules without one mean the usual "/".
        let rulePath = path(rule) ?? "/"
        guard CookieScope.path(CookieScope.withoutQuery(context.target), within: rulePath) else { return [] }

        let ruleDomain = domain(rule)
        var relevant = known.filter { cookie in
            let domain = cookie.record.domain
            return (CookieScope.host(domain, within: ruleDomain) || CookieScope.host(ruleDomain, within: domain))
                && (!cookie.record.attributesKnown || WireText.fromDisplay(cookie.record.path) == rulePath)
        }
        let exact = relevant.filter { $0.record.domain == ruleDomain }
        if !exact.isEmpty { relevant = exact }

        if relevant.isEmpty { return guesses(rule, rulePath, context) }
        var headers: [String] = []
        for cookie in relevant where !cookie.record.secure || context.secure {
            let domain = cookie.record.domain
            guard cookie.record.attributesKnown else {
                // The client sent it to exactly this host, so only this host surely covers it.
                if domain == context.host { headers += guesses(rule, rulePath, context) }
                continue
            }
            let path = WireText.fromDisplay(cookie.record.path)
            if cookie.hostOnly, domain == context.host {
                headers.append(header(rule, path: path, domain: nil, context, partitioned: cookie.partitioned))
            }
            if cookie.withDomain, CookieScope.host(context.host, within: domain) {
                headers.append(header(rule, path: path, domain: domain, context, partitioned: cookie.partitioned))
            }
        }
        return unique(headers)
    }

    /// Every form the cookie could have on this host; clients ignore those that do not exist.
    private static func guesses(_ rule: CookieRule, _ path: String, _ context: Context) -> [String] {
        var domains: [String?] = [nil]
        if !CookieScope.isIP(context.host), !name(rule).hasPrefix("__Host-") {
            var labels = context.host.split(separator: ".")
            while labels.count >= 2, domains.count < 8 {
                domains.append(labels.joined(separator: "."))
                labels.removeFirst()
            }
        }
        return domains.map { header(rule, path: path, domain: $0, context, partitioned: false) }
    }

    private static func header(_ rule: CookieRule, path: String, domain: String?, _ context: Context, partitioned: Bool) -> String {
        var text = "\(name(rule))=; Expires=Thu, 01 Jan 1970 00:00:00 GMT; Max-Age=0; Path=\(strip(path))"
        if let domain { text += "; Domain=\(domain)" }
        // SameSite=None lets the deletion work in embedded (cross-site) responses too.
        if context.secure { text += "; Secure; SameSite=None" }
        if partitioned { text += "; Partitioned" }
        return text
    }

    // MARK: Text

    static func name(_ rule: CookieRule) -> String {
        clean(rule.name).replacingOccurrences(of: "=", with: "").trimmed
    }

    static func path(_ rule: CookieRule) -> String? {
        guard let path = rule.path?.trimmed, !path.isEmpty else { return nil }
        return WireText.fromDisplay(path.hasPrefix("/") ? path : "/" + path)
    }

    /// Keeps user text from breaking out of its header or cookie.
    private static func clean(_ text: String) -> String { strip(WireText.fromDisplay(text)) }
    private static func strip(_ wire: String) -> String {
        String(String.UnicodeScalarView(wire.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F && $0 != ";" }))
    }

    private static func unique(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }
}
