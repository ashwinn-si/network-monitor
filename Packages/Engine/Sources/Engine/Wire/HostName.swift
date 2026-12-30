import Foundation

enum HostName {
    /// Network-order address bytes, 4 or 16, or nil when the host is not an IP literal.
    static func ipBytes(_ host: String) -> [UInt8]? {
        var v4 = in_addr()
        if inet_pton(AF_INET, host, &v4) == 1 { return withUnsafeBytes(of: &v4) { Array($0) } }
        var v6 = in6_addr()
        // A scoped address (fe80::1%en0) is still an IP address.
        let bare = host.split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        if inet_pton(AF_INET6, bare, &v6) == 1 { return withUnsafeBytes(of: &v6) { Array($0) } }
        return nil
    }

    static func isIP(_ host: String) -> Bool { ipBytes(host) != nil }

    static func isLoopback(_ host: String) -> Bool {
        guard let bytes = ipBytes(host) else {
            let name = host.lowercased()
            return name == "localhost" || name.hasSuffix(".localhost")
        }
        if bytes.count == 4 { return bytes[0] == 127 }
        if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 0xFF, bytes[11] == 0xFF { return bytes[12] == 127 }
        return bytes.dropLast().allSatisfy { $0 == 0 } && bytes[15] == 1
    }

    /// Lowercased, no brackets, no trailing dot. Nil for anything that cannot be a host.
    static func normalize(_ raw: some StringProtocol) -> String? {
        var host = raw.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
            return isIP(host) ? host : nil
        }
        if host.contains(":") { return isIP(host) ? host : nil }
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, host.utf8.count <= 253,
              host.utf8.allSatisfy({ $0 > 0x20 && $0 < 0x7F && !"/\\?#@:[]<>\"'%".utf8.contains($0) }) else { return nil }
        return host
    }

    /// "host", "host:port" or "[v6]:port".
    static func split(_ authority: some StringProtocol, defaultPort: Int) -> (host: String, port: Int)? {
        let text = String(authority)
        let hostEnd: String.Index
        if text.hasPrefix("[") {
            guard let bracket = text.firstIndex(of: "]") else { return nil }
            hostEnd = text.index(after: bracket)
        } else {
            hostEnd = text.lastIndex(of: ":") ?? text.endIndex
        }
        guard let host = normalize(text[..<hostEnd]) else { return nil }
        let rest = text[hostEnd...]
        if rest.isEmpty || rest == ":" { return (host, defaultPort) }
        guard rest.hasPrefix(":"), rest.utf8.count <= 6, rest.dropFirst().utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let port = Int(rest.dropFirst()), (1...65535).contains(port) else { return nil }
        return (host, port)
    }

    /// For URLs and Host headers.
    static func authority(_ host: String, _ port: Int, defaultPort: Int) -> String {
        let name = host.contains(":") ? "[\(host)]" : host
        return port == defaultPort ? name : "\(name):\(port)"
    }
}
