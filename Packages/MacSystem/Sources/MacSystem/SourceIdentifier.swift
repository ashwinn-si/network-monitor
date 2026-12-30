import Core
import Darwin
import Foundation

/// Finds out which app, browser or device a proxy client is.
public final class SourceIdentifier: Sendable {
    private let sockets = SocketOwners()
    private let apps = AppCatalog()
    private let devices = Locked<[String: String]>([:])

    public init() {}

    public func source(remoteIP: String, remotePort: Int, localPort: Int, userAgent: String?) async -> Source {
        let ip = LocalNetwork.normalize(remoteIP)
        guard LocalNetwork.isThisMac(ip) else { return device(ip, userAgent) }
        guard let pid = await sockets.owner(of: SocketKey(ip: ip, port: remotePort, peerPort: localPort)) else { return .unknown }
        return apps.source(pid: pid)
    }

    /// The first user agent that reveals the model names the device from then on: apps on the
    /// same phone often send one that says nothing.
    private func device(_ ip: String, _ userAgent: String?) -> Source {
        let name = devices.withLock { known in
            if let name = userAgent.flatMap(Self.deviceName) { known[ip] = known[ip] ?? name }
            return known[ip]
        }
        return Source(id: "device:\(ip)", name: name ?? "Device \(ip)", kind: .device, ip: ip)
    }

    static func deviceName(_ userAgent: String) -> String? {
        if userAgent.contains("iPad") { return "iPad" }
        if userAgent.contains("iPhone") { return "iPhone" }
        if userAgent.contains("iPod") { return "iPod touch" }
        guard let android = userAgent.range(of: "Android") else { return nil }
        // "Linux; Android 14; Pixel 6a Build/AP2A; wv)" or "Linux; U; Android 14; en-us; SM-G991B Build/..."
        let details = userAgent[android.upperBound...].prefix { $0 != ")" }
        for part in details.split(separator: ";").dropFirst() {
            let text = part.replacing(/\s*Build\/.*/, with: "").trimmingCharacters(in: .whitespaces)
            // Chrome replaces the model with "K"; "wv", "Mobile" and locales are not models either.
            if text.count < 2 || text == "wv" || text == "Mobile" || text == "Tablet" || text.hasPrefix("rv:")
                || text.wholeMatch(of: /[a-z]{2}([-_][A-Za-z]{2})?/) != nil { continue }
            return text
        }
        return "Android device"
    }
}

/// A value behind a lock.
final class Locked<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T {
        lock.lock(); defer { lock.unlock() }
        return try body(&value)
    }
}
