import Foundation

/// One Set-Cookie header, in wire text.
struct SetCookie: Equatable {
    var name: String
    var value: String
    /// Lowercased, no leading dot. Nil means the cookie belongs to the exact host only.
    var domain: String?
    var path: String?
    var expires: Date?
    var isExpired = false
    var secure = false
    var httpOnly = false
    var partitioned = false
    var sameSite: String?

    init?(_ header: String, now: Date = Date()) {
        let parts = header.split(separator: ";", omittingEmptySubsequences: false).map { $0.trimmed }
        guard let first = parts.first, let pair = CookiePairs.pair(first[...]), !(pair.name.isEmpty && pair.value.isEmpty) else { return nil }
        name = pair.name
        value = pair.value
        var maxAge: Double?
        for part in parts.dropFirst() {
            let split = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = split[0].trimmed.lowercased()
            let text = split.count > 1 ? split[1].trimmed : ""
            switch key {
            case "domain":
                let host = text.lowercased()
                let bare = host.hasPrefix(".") ? String(host.dropFirst()) : host
                domain = bare.isEmpty ? nil : bare
            case "path": path = text.hasPrefix("/") ? text : nil
            case "expires": if let date = CookieDate.parse(text) { expires = date }
            case "max-age":
                let digits = text.hasPrefix("-") ? text.dropFirst() : text[...]
                if !digits.isEmpty, digits.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let seconds = Double(text) { maxAge = seconds }
            case "secure": secure = true
            case "httponly": httpOnly = true
            case "partitioned": partitioned = true
            case "samesite": sameSite = text.isEmpty ? nil : text
            default: break
            }
        }
        // Max-Age wins over Expires. Browsers cap lifetimes far below this.
        if let maxAge { expires = maxAge <= 0 ? .distantPast : now.addingTimeInterval(min(maxAge, 10 * 365 * 86400)) }
        if let expires { isExpired = expires <= now }
    }
}

/// Cookie request headers: "a=1; b=2".
enum CookiePairs {
    struct Pair: Equatable { var name: String; var value: String }

    static func pair(_ text: Substring) -> Pair? {
        let trimmed = text.trimmed
        guard !trimmed.isEmpty else { return nil }
        guard let equals = trimmed.firstIndex(of: "=") else { return Pair(name: "", value: trimmed) }
        return Pair(name: trimmed[..<equals].trimmed,
                    value: trimmed[trimmed.index(after: equals)...].trimmed)
    }

    static func parse(_ fields: HTTPFields) -> [Pair] {
        fields.all("Cookie").flatMap { $0.split(separator: ";").compactMap { pair($0) } }
    }
}

enum CookieScope {
    static func isIP(_ host: String) -> Bool { HostName.isIP(host) }

    /// `host` is `domain` or one of its subdomains.
    static func host(_ host: String, within domain: String) -> Bool {
        host == domain || (host.hasSuffix("." + domain) && !isIP(host))
    }

    /// RFC 6265 5.1.4.
    static func path(_ request: String, within cookiePath: String) -> Bool {
        if request == cookiePath { return true }
        guard request.hasPrefix(cookiePath) else { return false }
        return cookiePath.hasSuffix("/") || request.dropFirst(cookiePath.count).first == "/"
    }

    static func withoutQuery(_ target: String) -> String { String(target.prefix { $0 != "?" && $0 != "#" }) }

    static func defaultPath(_ target: String) -> String {
        let path = withoutQuery(target)
        guard path.hasPrefix("/"), let slash = path.lastIndex(of: "/"), slash != path.startIndex else { return "/" }
        return String(path[..<slash])
    }
}
