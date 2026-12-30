import Foundation
@testable import MacSystem

/// A stateful stand-in for networksetup: a real executable, so the watchdog's shell script and
/// its quoting are tested too. No test in this package ever runs the real tool with -set.
struct FakeNetworkSetup: Sendable {
    let folder: URL
    var tool: String { folder.appendingPathComponent("networksetup").path }
    var stateFile: URL { folder.appendingPathComponent("It's my state/proxy.json") }

    init(_ services: [String] = ["Wi-Fi", "USB 10/100/1000 LAN"], disabled: [String] = [], vpn: [String] = []) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("nm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.script.write(toFile: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool)
        try setServices(services, disabled: disabled, vpn: vpn)
    }

    func setServices(_ services: [String], disabled: [String] = [], vpn: [String] = []) throws {
        let lines = services.map { "\(disabled.contains($0) ? "*" : "-")\(vpn.contains($0) ? "v" : "d")\($0)\n" }
        try lines.joined().write(to: folder.appendingPathComponent("services"), atomically: true, encoding: .utf8)
    }

    /// Commands containing one of these texts fail.
    func fail(_ patterns: [String]) throws {
        try patterns.map { $0 + "\n" }.joined().write(to: folder.appendingPathComponent("fail"), atomically: true, encoding: .utf8)
    }

    @discardableResult func run(_ arguments: String...) throws -> String { try NetworkSetup(tool: tool).run(arguments) }
    func state(_ service: String) throws -> ServiceState { try NetworkSetup(tool: tool).state(of: service) }
    var log: [String] {
        ((try? String(contentsOf: folder.appendingPathComponent("log"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }
    var hasSnapshot: Bool { FileManager.default.fileExists(atPath: stateFile.path) }
    var leftovers: [String] { (try? FileManager.default.contentsOfDirectory(atPath: stateFile.deletingLastPathComponent().path)) ?? [] }
    func remove() { try? FileManager.default.removeItem(at: folder) }

    /// The first service counts as the active network, as in macOS.
    func proxy(online: Bool = true, effective: (@Sendable () -> [String: Any])? = nil) -> SystemProxy {
        var environment = SystemProxy.Environment()
        environment.network.tool = tool
        environment.isOnline = { online }
        environment.effectiveTimeout = 0.3
        environment.effective = effective ?? { [self] in
            guard let list = try? NetworkSetup(tool: tool).services(), let first = list.first(where: \.enabled),
                  let state = try? state(first.name) else { return [:] }
            return ["HTTPEnable": state.web.enabled ? 1 : 0, "HTTPProxy": state.web.host, "HTTPPort": state.web.port,
                    "HTTPSEnable": state.secureWeb.enabled ? 1 : 0, "HTTPSProxy": state.secureWeb.host, "HTTPSPort": state.secureWeb.port,
                    "SOCKSEnable": state.socks.enabled ? 1 : 0, "ProxyAutoConfigEnable": state.autoProxyEnabled ? 1 : 0]
        }
        return SystemProxy(stateFile: stateFile, environment: environment)
    }

    private static let script = #"""
    #!/bin/sh
    # Fake networksetup. State is kept in files next to this script.
    dir=${0%/*}; command=$1; service=$2
    printf '%s\n' "$*" >> "$dir/log"
    if [ -e "$dir/fail" ]; then
      while IFS= read -r pattern; do
        case "$*" in *"$pattern"*) echo "** Error: The operation failed ($pattern)."; exit 0;; esac
      done < "$dir/fail"
    fi
    case $command in
      -listallnetworkservices)
        echo 'An asterisk (*) denotes that a network service is disabled.'
        while IFS= read -r l; do case $l in '*'*) printf '*%s\n' "${l#??}";; *) printf '%s\n' "${l#??}";; esac; done < "$dir/services"; exit 0;;
      -listnetworkserviceorder)
        echo 'An asterisk (*) denotes that a network service is disabled.'; n=1
        while IFS= read -r l; do
          case $l in '*'*) i='*';; *) i=$n;; esac
          case $l in ?v*) d=;; *) d="en$n";; esac
          printf '(%s) %s\n(Hardware Port: %s, Device: %s)\n\n' "$i" "${l#??}" "${l#??}" "$d"; n=$((n+1))
        done < "$dir/services"; exit 0;;
    esac
    found=0
    while IFS= read -r l; do [ "${l#??}" = "$service" ] && found=1; done < "$dir/services"
    [ $found = 1 ] || { echo '** Error: Unable to find item in network database.'; exit 8; }
    key=$dir/$(printf '%s' "$service" | cksum | tr ' ' _)
    kind=${command#-?et}; kind=${kind%state}
    file=$key.$kind
    on=No; host=; port=0; auth=0
    [ -e "$file" ] && { IFS= read -r on; IFS= read -r host; IFS= read -r port; IFS= read -r auth; } < "$file"
    [ "$3" = on ] && new=Yes || new=No
    save() { printf '%s\n' "$on" "$host" "$port" "$auth" > "$file.$$"; mv "$file.$$" "$file"; }
    case $command in
      -getwebproxy|-getsecurewebproxy|-getsocksfirewallproxy)
        printf 'Enabled: %s\nServer: %s\nPort: %s\nAuthenticated Proxy Enabled: %s\n' "$on" "$host" "$port" "$auth";;
      -getautoproxyurl) printf 'URL: %s\nEnabled: %s\n' "${host:-(null)}" "$on";;
      -getproxyautodiscovery) [ $on = Yes ] && echo 'Auto Proxy Discovery: On' || echo 'Auto Proxy Discovery: Off';;
      -setwebproxystate|-setsecurewebproxystate|-setsocksfirewallproxystate|-setproxyautodiscovery) on=$new; save;;
      -setautoproxystate) file=$key.autoproxyurl; host=
        [ -e "$file" ] && { IFS= read -r on; IFS= read -r host; } < "$file"; on=$new; save;;
      -setwebproxy|-setsecurewebproxy|-setsocksfirewallproxy)
        on=Yes; host=$3; port=$4; [ "$5" = on ] && auth=1; [ "$5" = off ] && auth=0; save;;
      -setautoproxyurl) on=Yes; host=$3; save;;
      *) echo '** Error: The parameters were not valid.'; exit 4;;
    esac
    """#
}

func eventually(_ timeout: TimeInterval = 5, _ condition: () throws -> Bool) async rethrows -> Bool {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if try condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return try condition()
}
