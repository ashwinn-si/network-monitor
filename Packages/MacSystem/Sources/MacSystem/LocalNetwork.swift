import Darwin
import Foundation
import SystemConfiguration

public enum LocalNetwork {
    /// This Mac's IPv4 addresses that another device could reach, best first:
    /// the active Wi-Fi or Ethernet, other Wi-Fi or Ethernet, VPNs, then bridges.
    public static func addresses() -> [String] {
        order(interfaces().filter { $0.up && !$0.ip.contains(":") && usable($0.ip) }.map { ($0.name, $0.ip) },
              primary: primaryInterface())
    }

    static func order(_ found: [(name: String, ip: String)], primary: String?) -> [String] {
        func rank(_ name: String) -> Int {
            if name.hasPrefix("en") { return name == primary ? 0 : 1 }
            return ["bridge", "vmnet", "vmenet", "vboxnet"].contains { name.hasPrefix($0) } ? 3 : 2
        }
        func number(_ name: String) -> Int { Int(name.drop { !$0.isNumber }) ?? 0 }
        let sorted = found.sorted { (rank($0.name), number($0.name), $0.name) < (rank($1.name), number($1.name), $1.name) }
        var seen = Set<String>()
        return sorted.map(\.ip).filter { seen.insert($0).inserted }
    }

    static func usable(_ ip: String) -> Bool {
        !(ip.hasPrefix("127.") || ip.hasPrefix("169.254.") || ip.hasPrefix("0."))
    }

    /// Loopback, or any address of this Mac.
    static func isThisMac(_ ip: String) -> Bool {
        ip.hasPrefix("127.") || ip == "::1" || interfaces().contains { $0.ip == ip }
    }

    /// Without the IPv6 zone, and with IPv4-mapped addresses as plain IPv4.
    static func normalize(_ ip: String) -> String {
        let bare = String(ip.lowercased().prefix { $0 != "%" }).trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        var address = in6_addr()
        guard bare.contains(":"), inet_pton(AF_INET6, bare, &address) == 1 else { return bare }
        return withUnsafeBytes(of: &address) { text(ipv6: $0) }
    }

    static func text(ipv6 bytes: UnsafeRawBufferPointer) -> String {
        if bytes.prefix(10).allSatisfy({ $0 == 0 }) && bytes[10] == 0xff && bytes[11] == 0xff {
            return bytes[12..<16].map(String.init).joined(separator: ".")
        }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        inet_ntop(AF_INET6, bytes.baseAddress!, &buffer, socklen_t(buffer.count))
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    private static func interfaces() -> [(name: String, ip: String, up: Bool)] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var result: [(name: String, ip: String, up: Bool)] = []
        var next = list
        while let item = next {
            next = item.pointee.ifa_next
            guard let address = item.pointee.ifa_addr else { continue }
            let family = Int32(address.pointee.sa_family)
            guard family == AF_INET || family == AF_INET6 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
            let flags = Int32(bitPattern: item.pointee.ifa_flags)
            result.append((String(cString: item.pointee.ifa_name), normalize(ip), flags & IFF_UP != 0 && flags & IFF_RUNNING != 0))
        }
        return result
    }

    private static func primaryInterface() -> String? { global()?["PrimaryInterface"] as? String }
    /// True when macOS has a working IPv4 or IPv6 route.
    static func isOnline() -> Bool { global()?["PrimaryService"] != nil }

    private static func global() -> [String: Any]? {
        for family in ["IPv4", "IPv6"] {
            if let value = SCDynamicStoreCopyValue(nil, "State:/Network/Global/\(family)" as CFString) as? [String: Any] { return value }
        }
        return nil
    }
}
