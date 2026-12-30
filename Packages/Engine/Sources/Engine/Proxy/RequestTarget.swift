import Foundation

enum RequestTarget {
    /// Where a request goes and the origin-form target to send. Outside a tunnel only
    /// absolute addresses are accepted, as proxies receive them.
    static func resolve(_ head: RequestHead, tunnel: ClientHandler.Tunnel?) -> (Destination, String)? {
        if let absolute = parse(head.target, method: head.method) {
            guard let tunnel else { return (absolute.0, absolute.1) }
            // Inside a tunnel the connection decides where a request goes.
            return (destination(tunnel), absolute.1)
        }
        guard let tunnel, head.target.hasPrefix("/") || (head.target == "*" && head.method == "OPTIONS") else { return nil }
        return (destination(tunnel), head.target)
    }

    private static func destination(_ tunnel: ClientHandler.Tunnel) -> Destination {
        Destination(host: tunnel.serverName ?? tunnel.host, port: tunnel.port, tls: tunnel.tls, address: tunnel.host)
    }

    private static func parse(_ target: String, method: String) -> (Destination, String)? {
        guard let separator = target.range(of: "://") else { return nil }
        let tls: Bool
        switch target[..<separator.lowerBound].lowercased() {
        case "http", "ws": tls = false
        case "https", "wss": tls = true
        default: return nil
        }
        let rest = target[separator.upperBound...]
        let end = rest.firstIndex { $0 == "/" || $0 == "?" || $0 == "#" } ?? rest.endIndex
        var authority = rest[..<end]
        if let at = authority.lastIndex(of: "@") { authority = authority[authority.index(after: at)...] }
        guard let (host, port) = HostName.split(authority, defaultPort: tls ? 443 : 80) else { return nil }
        var path = String(rest[end...].prefix { $0 != "#" })
        if path.isEmpty { path = method == "OPTIONS" ? "*" : "/" } else if path.hasPrefix("?") { path = "/" + path }
        return (Destination(host: host, port: port, tls: tls), path)
    }
}
