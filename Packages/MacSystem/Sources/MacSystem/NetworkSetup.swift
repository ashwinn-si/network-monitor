import Core
import Foundation

/// Reads and changes proxy settings with /usr/sbin/networksetup.
struct NetworkSetup: Sendable {
    typealias Runner = @Sendable (_ tool: String, _ arguments: [String]) -> Spawn.Result

    var tool = "/usr/sbin/networksetup"
    var runner: Runner = { Spawn.run($0, $1, timeout: 15) }

    struct Service: Equatable { var name: String; var enabled: Bool; var hasDevice: Bool }

    /// Services of the current location in priority order. VPN services have no device.
    func services() throws -> [Service] {
        var result: [Service] = []
        for line in try run(["-listnetworkserviceorder"]).split(separator: "\n") {
            if let match = line.wholeMatch(of: /\((\d+|\*)\) (.*)/) {
                result.append(Service(name: String(match.2), enabled: match.1 != "*", hasDevice: true))
            } else if line.hasPrefix("(Hardware Port:"), !result.isEmpty {
                result[result.count - 1].hasDevice = line.wholeMatch(of: /.*, Device: *\)/) == nil
            }
        }
        return result
    }

    func state(of service: String) throws -> ServiceState {
        let pac = Self.fields(try run(["-getautoproxyurl", service]))
        let url = pac["URL"].flatMap { $0 == "(null)" || $0.isEmpty ? nil : $0 }
        return ServiceState(
            name: service,
            web: Self.proxy(try run(["-getwebproxy", service])),
            secureWeb: Self.proxy(try run(["-getsecurewebproxy", service])),
            socks: Self.proxy(try run(["-getsocksfirewallproxy", service])),
            autoProxyURL: url, autoProxyEnabled: pac["Enabled"] == "Yes",
            autoDiscovery: Self.fields(try run(["-getproxyautodiscovery", service]))["Auto Proxy Discovery"] == "On")
    }

    /// Points one service at 127.0.0.1:port, changing only what differs.
    func point(_ now: ServiceState, at port: Int) throws {
        for (current, command) in [(now.web, "-setwebproxy"), (now.secureWeb, "-setsecurewebproxy")]
        where !(current.isOurs([port]) && !current.authenticated) {
            // A stored user name would otherwise be offered to our proxy.
            try run([command, now.name, ProxySetting.ourHost, String(port)] + (current.authenticated ? ["off"] : []))
        }
        // These take priority over the HTTP and HTTPS proxies.
        if now.socks.enabled { try run(["-setsocksfirewallproxystate", now.name, "off"]) }
        if now.autoProxyEnabled { try run(["-setautoproxystate", now.name, "off"]) }
        if now.autoDiscovery { try run(["-setproxyautodiscovery", now.name, "off"]) }
    }

    @discardableResult
    func run(_ arguments: [String]) throws -> String {
        let result = runner(tool, arguments)
        // networksetup sometimes reports an error and still exits with 0.
        guard result.status != 0 || result.output.contains("** Error") else { return result.output }
        if result.output.localizedCaseInsensitiveContains("admin privileges") {
            throw UserFacingError("macOS needs an administrator account to change the network proxy.")
        }
        let reason = result.timedOut ? "macOS did not respond." : result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        throw UserFacingError("macOS could not read or change the network proxy settings. \(reason)")
    }

    static func proxy(_ output: String) -> ProxySetting {
        let fields = fields(output)
        return ProxySetting(enabled: fields["Enabled"] == "Yes", host: fields["Server"] ?? "", port: Int(fields["Port"] ?? "") ?? 0,
                            authenticated: fields["Authenticated Proxy Enabled"] == "1")
    }

    private static func fields(_ output: String) -> [String: String] {
        var result: [String: String] = [:]
        for line in output.split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            result[String(line[..<colon])] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        return result
    }
}

struct ProxySetting: Codable, Equatable, Sendable {
    static let ourHost = "127.0.0.1"
    var enabled = false
    var host = ""
    var port = 0
    var authenticated = false
    func isOurs(_ ports: [Int]) -> Bool { enabled && host == Self.ourHost && ports.contains(port) }
}

struct ServiceState: Codable, Equatable, Sendable {
    var name: String
    var web = ProxySetting()
    var secureWeb = ProxySetting()
    var socks = ProxySetting()
    var autoProxyURL: String?
    var autoProxyEnabled = false
    var autoDiscovery = false
}

/// The user's own settings, saved before we change anything.
struct ProxySnapshot: Codable, Equatable, Sendable {
    /// Every port we have pointed macOS at since the snapshot was taken.
    var ports: [Int]
    var services: [ServiceState]
    var ownerPID: Int32
    var ownerStart: Double
}
