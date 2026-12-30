import Core
import Foundation
import Testing
@testable import MacSystem

private func setting(_ enabled: Bool, _ host: String, _ port: Int) -> ProxySetting { ProxySetting(enabled: enabled, host: host, port: port) }

@Suite struct SystemProxyTests {
    @Test func enablesAndRestoresExactly() async throws {
        let names = ["Wi-Fi", "USB 10/100/1000 LAN", "Ann's \"odd\" $(touch /tmp/x) `id` \\ * service", "Off", "Thunderbolt Bridge"]
        let fake = try FakeNetworkSetup(names, disabled: ["Off"]); defer { fake.remove() }
        // Proxyman active on Wi-Fi; an unused address on the LAN; SOCKS, PAC and discovery on the odd one.
        try fake.run("-setwebproxy", names[0], "127.0.0.1", "9091")
        try fake.run("-setsecurewebproxy", names[0], "127.0.0.1", "9091")
        try fake.run("-setwebproxy", names[1], "proxy.corp", "8080")
        try fake.run("-setwebproxystate", names[1], "off")
        try fake.run("-setsocksfirewallproxy", names[2], "socks.corp", "1080")
        try fake.run("-setautoproxyurl", names[2], "http://wpad/it's a.pac?x=$HOME&y=`z`")
        try fake.run("-setproxyautodiscovery", names[2], "on")
        let before = try names.map(fake.state)

        let proxy = fake.proxy()
        #expect(!proxy.isEnabled(port: 9099) && !proxy.isActive)
        try await proxy.enable(port: 9099)
        #expect(proxy.isActive)
        #expect(proxy.isEnabled(port: 9099) && !proxy.isEnabled(port: 9100))
        for name in names where name != "Off" {
            let state = try fake.state(name)
            #expect(state.web == setting(true, "127.0.0.1", 9099) && state.secureWeb == state.web)
            #expect(!state.socks.enabled && !state.autoProxyEnabled && !state.autoDiscovery)
        }
        #expect(try fake.state("Off") == before[3])
        let mode = try FileManager.default.attributesOfItem(atPath: fake.stateFile.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)

        try await proxy.disable()
        #expect(!proxy.isEnabled(port: 9099) && !proxy.isActive)
        for (name, old) in zip(names, before) {
            var now = try fake.state(name)
            // networksetup cannot erase an address, so where there was none ours stays behind, switched off.
            for key in [\ServiceState.web, \.secureWeb] where old[keyPath: key].host.isEmpty && !now[keyPath: key].enabled { now[keyPath: key] = old[keyPath: key] }
            #expect(now == old)
        }
        #expect(fake.leftovers.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: "/tmp/x"))
    }

    @Test func changingPortKeepsTheOriginalSnapshot() async throws {
        let fake = try FakeNetworkSetup(); defer { fake.remove() }
        try fake.run("-setwebproxy", "Wi-Fi", "127.0.0.1", "9091")
        try fake.run("-setsocksfirewallproxy", "Wi-Fi", "socks", "1080")
        let proxy = fake.proxy()
        try await proxy.enable(port: 9099)
        try fake.setServices(["Wi-Fi", "USB 10/100/1000 LAN", "New"])
        try await proxy.enable(port: 9100)
        try await proxy.enable(port: 9100)
        #expect(proxy.isEnabled(port: 9100))
        #expect(try fake.state("New").web.port == 9100)
        try await proxy.disable()
        #expect(try fake.state("Wi-Fi").web == setting(true, "127.0.0.1", 9091))
        #expect(try !fake.state("Wi-Fi").secureWeb.enabled)
        #expect(try fake.state("Wi-Fi").socks == setting(true, "socks", 1080))
        #expect(try !fake.state("New").web.enabled)
    }

    @Test func leavesTheUsersChangesAlone() async throws {
        let fake = try FakeNetworkSetup(["Wi-Fi", "LAN", "Half"]); defer { fake.remove() }
        try fake.run("-setsocksfirewallproxy", "LAN", "socks", "1080")
        let proxy = fake.proxy()
        try await proxy.enable(port: 9099)
        for command in ["-setwebproxy", "-setsecurewebproxy"] { try fake.run(command, "LAN", "mine", "3128") }
        try fake.run("-setwebproxy", "Half", "mine", "3128")
        try await proxy.disable()
        #expect(try fake.state("LAN").web == setting(true, "mine", 3128) && fake.state("LAN").secureWeb.host == "mine")
        #expect(try !fake.state("LAN").socks.enabled)
        #expect(try fake.state("Half").web == setting(true, "mine", 3128) && !fake.state("Half").secureWeb.enabled)
        #expect(try !fake.state("Wi-Fi").web.enabled)
    }

    @Test func servicesThatDisappearOrGetRenamed() async throws {
        let fake = try FakeNetworkSetup(["Wi-Fi", "Gone", "Old name"]); defer { fake.remove() }
        let proxy = fake.proxy()
        try await proxy.enable(port: 9099)
        try fake.setServices(["Wi-Fi", "New name"], disabled: ["Wi-Fi"])
        try fake.run("-setwebproxy", "New name", "127.0.0.1", "9099")
        try await proxy.disable()
        #expect(try !fake.state("Wi-Fi").web.enabled && !fake.state("New name").web.enabled)
        #expect(!fake.hasSnapshot)
    }

    @Test func rollsBackWhenOneServiceFails() async throws {
        let fake = try FakeNetworkSetup(["Wi-Fi", "LAN"]); defer { fake.remove() }
        try fake.run("-setwebproxy", "Wi-Fi", "127.0.0.1", "9091")
        let before = try fake.state("Wi-Fi")
        try fake.fail(["-setsecurewebproxy LAN"])
        let proxy = fake.proxy()
        await #expect(throws: UserFacingError.self) { try await proxy.enable(port: 9099) }
        #expect(try fake.state("Wi-Fi").web == before.web && !fake.state("Wi-Fi").secureWeb.enabled && !fake.state("LAN").web.enabled)
        #expect(fake.leftovers.isEmpty)
    }

    @Test func rollsBackWhenMacOSUsesOtherSettings() async throws {
        let fake = try FakeNetworkSetup(); defer { fake.remove() }
        await #expect(throws: UserFacingError.self) { try await fake.proxy(effective: { [:] }).enable(port: 9099) }
        #expect(try !fake.state("Wi-Fi").web.enabled && !fake.hasSnapshot)
        // Offline there is nothing to compare with, so it stays on.
        let offline = fake.proxy(online: false, effective: { [:] })
        try await offline.enable(port: 9099)
        #expect(try fake.state("Wi-Fi").web.enabled)
        try await offline.disable()
        #expect(try !fake.state("Wi-Fi").web.enabled)
    }

    @Test func toleratesVPNAndPasswordProxies() async throws {
        let fake = try FakeNetworkSetup(["Wi-Fi", "VPN", "Work"], vpn: ["VPN"]); defer { fake.remove() }
        try fake.fail(["-setwebproxy VPN"])
        try NetworkSetup(tool: fake.tool).run(["-setwebproxy", "Work", "corp", "80", "on", "me", "secret"])
        let work = try fake.state("Work")
        #expect(work.web.authenticated)
        let proxy = fake.proxy()
        try await proxy.enable(port: 9099)
        #expect(try fake.state("Work") == work)
        try await proxy.disable()
        #expect(try fake.state("Work") == work)

        try fake.setServices(["Work", "Wi-Fi"])   // now the active one
        let error = await #expect(throws: UserFacingError.self) { try await proxy.enable(port: 9099) }
        #expect(error?.message.contains("password") == true)
        #expect(try fake.state("Work") == work && !fake.state("Wi-Fi").web.enabled)
    }

    @Test func nothingChangesWhenTheSnapshotCannotBeSaved() async throws {
        let fake = try FakeNetworkSetup(); defer { fake.remove() }
        try Data().write(to: fake.stateFile.deletingLastPathComponent())   // a file where the folder should be
        await #expect(throws: UserFacingError.self) { try await fake.proxy().enable(port: 9099) }
        #expect(!fake.log.contains { $0.hasPrefix("-set") })
    }

    @Test func reportsMissingAdminRights() {
        let network = NetworkSetup(tool: "/nowhere", runner: { _, _ in .init(status: 14, output: "** Error: Command requires admin privileges.") })
        let error = #expect(throws: UserFacingError.self) { try network.services() }
        #expect(error?.message.contains("administrator") == true)
    }

    @Test func failedRestoreKeepsTheSnapshotAndCanBeRepeated() async throws {
        let fake = try FakeNetworkSetup(["Wi-Fi"]); defer { fake.remove() }
        try fake.run("-setwebproxy", "Wi-Fi", "old", "80")
        try fake.run("-setsecurewebproxy", "Wi-Fi", "old", "80")
        let proxy = fake.proxy()
        try await proxy.enable(port: 9099)
        try fake.fail(["-listallnetworkservices"])
        await #expect(throws: UserFacingError.self) { try await proxy.disable() }
        #expect(fake.hasSnapshot)
        try fake.fail([])
        proxy.disableSync()
        #expect(try fake.state("Wi-Fi").web == setting(true, "old", 80))
        #expect(fake.leftovers.isEmpty)
        proxy.disableSync()   // harmless
        try await proxy.disable()
    }

    @Test func recoversAfterACrash() async throws {
        let fake = try FakeNetworkSetup(["Wi-Fi", "Clean"]); defer { fake.remove() }
        // As a crash would leave it, interrupted between setting the old address and switching it off again.
        try fake.run("-setwebproxy", "Wi-Fi", "corp", "80")
        try fake.run("-setsecurewebproxy", "Wi-Fi", "127.0.0.1", "9099")
        var wifi = ServiceState(name: "Wi-Fi", web: setting(false, "corp", 80), secureWeb: setting(true, "corp", 443))
        wifi.socks = setting(true, "socks", 1080)
        let snapshot = ProxySnapshot(ports: [9099], services: [wifi, ServiceState(name: "Clean")], ownerPID: 99_999_999, ownerStart: 1)
        try FileManager.default.createDirectory(at: fake.stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SystemProxy.write(JSONEncoder().encode(snapshot), to: fake.stateFile)
        try Data().write(to: URL(fileURLWithPath: RestoreScript.markerPath(fake.stateFile)))
        await fake.proxy().recover()
        let now = try fake.state("Wi-Fi")
        #expect(now.web == setting(false, "corp", 80) && now.secureWeb == setting(true, "corp", 443) && now.socks.enabled)
        #expect(fake.leftovers.isEmpty)
        let count = fake.log.count
        await fake.proxy().recover()   // nothing left to do
        #expect(fake.log.count == count)
    }

    @Test func staleSettingsWithoutASnapshotAreNotSavedAsTheUsers() async throws {
        let fake = try FakeNetworkSetup(["Wi-Fi"]); defer { fake.remove() }
        for command in ["-setwebproxy", "-setsecurewebproxy"] { try fake.run(command, "Wi-Fi", "127.0.0.1", "9099") }
        let proxy = fake.proxy()
        #expect(proxy.isEnabled(port: 9099))
        try await proxy.disable()   // cleans up even without a snapshot
        #expect(try !fake.state("Wi-Fi").web.enabled)
        for command in ["-setwebproxy", "-setsecurewebproxy"] { try fake.run(command, "Wi-Fi", "127.0.0.1", "9099") }
        try await proxy.enable(port: 9099)
        try await proxy.disable()
        #expect(try !fake.state("Wi-Fi").web.enabled && !fake.state("Wi-Fi").secureWeb.enabled)
    }
}

private final class Marker {}

@Suite struct WatchdogTests {
    private func startHelper(_ fake: FakeNetworkSetup) async throws -> pid_t {
        let helper = Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().appendingPathComponent("CrashHelper")
        let pid = try Spawn.start(helper.path, [fake.tool, fake.stateFile.path, "9099"], newSession: true)
        Spawn.reap(pid)
        #expect(await eventually(20) { FileManager.default.fileExists(atPath: fake.stateFile.path + ".ready") })
        return pid
    }

    private func watchdog(_ fake: FakeNetworkSetup) throws -> Watchdog {
        try JSONDecoder().decode(Watchdog.self, from: Data(contentsOf: Watchdog.infoFile(fake.stateFile)))
    }

    @Test func restoresWhenTheAppIsForceKilled() async throws {
        let fake = try FakeNetworkSetup(["Wi-Fi", "Ann's"]); defer { fake.remove() }
        try fake.run("-setwebproxy", "Wi-Fi", "127.0.0.1", "9091")
        let pid = try await startHelper(fake)
        let watchdog = try watchdog(fake)
        #expect(try fake.state("Ann's").web.port == 9099 && watchdog.isRunning)
        kill(pid, SIGKILL)
        let killed = Date()
        #expect(await eventually(8) { !fake.hasSnapshot })
        print("Watchdog restored after \(Date().timeIntervalSince(killed)) s")
        #expect(try fake.state("Wi-Fi").web == setting(true, "127.0.0.1", 9091))
        #expect(try !fake.state("Wi-Fi").secureWeb.enabled && !fake.state("Ann's").web.enabled)
        #expect(await eventually { !watchdog.isRunning })
    }

    @Test func relaunchTakesOverFromTheWatchdog() async throws {
        let fake = try FakeNetworkSetup(["Wi-Fi"]); defer { fake.remove() }
        let pid = try await startHelper(fake)
        let watchdog = try watchdog(fake)
        // A second copy must not undo or replace what the first is doing.
        await fake.proxy().recover()
        try await fake.proxy().disable()
        await #expect(throws: UserFacingError.self) { try await fake.proxy().enable(port: 9100) }
        #expect(try fake.state("Wi-Fi").web.port == 9099 && fake.state("Wi-Fi").web.enabled && watchdog.isRunning)
        kill(pid, SIGKILL)
        _ = await eventually { Processes.startTime(pid) == nil }
        await fake.proxy().recover()
        #expect(try !fake.state("Wi-Fi").web.enabled)
        #expect(!fake.hasSnapshot && !watchdog.isRunning)
    }

    @Test func leavesQuietlyOnDisable() async throws {
        let fake = try FakeNetworkSetup(["Wi-Fi"]); defer { fake.remove() }
        let proxy = fake.proxy()
        try await proxy.enable(port: 9099)
        let first = try watchdog(fake)
        try await proxy.enable(port: 9100)
        let second = try watchdog(fake)
        #expect(!first.isRunning && second.isRunning)
        try await proxy.disable()
        #expect(!second.isRunning)
    }

    /// Runs the watchdog script against a process that is not this one.
    private func watch(_ fake: FakeNetworkSetup, pid: pid_t, started: String) throws -> Watchdog {
        for command in ["-setwebproxy", "-setsecurewebproxy"] { try fake.run(command, "Wi-Fi", "127.0.0.1", "9099") }
        let snapshot = ProxySnapshot(ports: [9099], services: [ServiceState(name: "Wi-Fi")], ownerPID: pid, ownerStart: 0)
        try FileManager.default.createDirectory(at: fake.stateFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try SystemProxy.write(JSONEncoder().encode(snapshot), to: fake.stateFile)
        let file = fake.folder.appendingPathComponent("watch.sh")
        try SystemProxy.write(Data(RestoreScript.text(snapshot, tool: fake.tool, stateFile: fake.stateFile, watching: (pid, started)).utf8), to: file)
        let child = try Spawn.start("/bin/sh", [file.path], newSession: true)
        let start = try #require(Processes.startTime(child))
        Spawn.reap(child)
        return Watchdog(pid: child, started: start)
    }

    @Test func noticesAReusedPID() async throws {
        let fake = try FakeNetworkSetup(["Wi-Fi"]); defer { fake.remove() }
        let watchdog = try watch(fake, pid: getpid(), started: "Thu Jan  1 00:00:00 1970")
        #expect(await eventually { !fake.hasSnapshot })
        #expect(try !fake.state("Wi-Fi").web.enabled)
        #expect(await eventually { !watchdog.isRunning })
    }

    @Test func retriesAndStopsWhenTheSnapshotIsGone() async throws {
        let fake = try FakeNetworkSetup(["Wi-Fi"]); defer { fake.remove() }
        try fake.fail(["-setsecurewebproxystate"])
        _ = try watch(fake, pid: 99_999_999, started: "never")
        try await Task.sleep(for: .seconds(2))
        #expect(fake.hasSnapshot)
        try fake.fail([])
        #expect(await eventually(8) { !fake.hasSnapshot })
        #expect(try !fake.state("Wi-Fi").secureWeb.enabled)

        let started = Spawn.run("/bin/ps", ["-o", "lstart=", "-p", String(getpid())], timeout: 5).output.trimmingCharacters(in: .whitespacesAndNewlines)
        let alive = try watch(fake, pid: getpid(), started: started)
        try await Task.sleep(for: .seconds(2.5))
        #expect(alive.isRunning)
        #expect(try fake.state("Wi-Fi").web.enabled)
        try FileManager.default.removeItem(at: fake.stateFile)
        #expect(await eventually { !alive.isRunning })
        #expect(try fake.state("Wi-Fi").web.enabled)   // it only left
    }
}

@Suite struct RealReadOnlyTests {
    /// Only -get and -list commands.
    @Test func readsThisMacsSettings() throws {
        let start = Date()
        let network = NetworkSetup()
        let services = try network.services()
        #expect(!services.isEmpty)
        for service in services { print(service, (try? network.state(of: service.name)).map { "web \($0.web)" } ?? "unreadable") }
        print("Read in \(Date().timeIntervalSince(start)) s; addresses \(LocalNetwork.addresses()); online \(LocalNetwork.isOnline())")
        let proxy = SystemProxy(stateFile: FileManager.default.temporaryDirectory.appendingPathComponent("nm-none.json"))
        #expect(!proxy.isEnabled(port: 1))
    }
}
