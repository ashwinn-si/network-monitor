import Core
import Foundation
import Testing
@testable import MacSystem

/// Accepts connections on loopback, reports each client, and answers every request with "ok".
final class TestServer: Sendable {
    let port: Int
    /// Clients that had already hung up when their request had been handled.
    let closed = Locked<Set<Int>>([])
    private let fd: Int32
    init(ipv6: Bool = false, onRequest: @escaping @Sendable (_ clientPort: Int, _ request: String) -> Void) throws {
        let fd = socket(ipv6 ? AF_INET6 : AF_INET, SOCK_STREAM, 0)
        var bound: Int32
        var actual = sockaddr_storage()
        var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
        if ipv6 {
            var address = sockaddr_in6(); address.sin6_family = sa_family_t(AF_INET6); address.sin6_len = 28; address.sin6_addr = in6addr_loopback
            bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, 28) } }
        } else {
            var address = sockaddr_in(); address.sin_family = sa_family_t(AF_INET); address.sin_len = 16; address.sin_addr.s_addr = inet_addr("127.0.0.1")
            bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, 16) } }
        }
        bound |= listen(fd, 128)
        bound |= withUnsafeMutablePointer(to: &actual) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) } }
        try #require(bound == 0)
        self.fd = fd
        port = Self.port(actual)
        Thread.detachNewThread { [closed] in
            while true {
                var peer = sockaddr_storage()
                var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
                let client = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &length) } }
                if client < 0 { return }
                let clientPort = Self.port(peer)
                Thread.detachNewThread {
                    var buffer = [UInt8](repeating: 0, count: 8192)
                    let count = read(client, &buffer, buffer.count)
                    if count > 0 { onRequest(clientPort, String(decoding: buffer.prefix(count), as: UTF8.self)) }
                    var probe: UInt8 = 0
                    if recv(client, &probe, 1, MSG_PEEK | MSG_DONTWAIT) == 0 { closed.withLock { _ = $0.insert(clientPort) } }
                    _ = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok".withCString { write(client, $0, strlen($0)) }
                    close(client)
                }
            }
        }
    }
    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }
    private static func port(_ address: sockaddr_storage) -> Int {
        withUnsafeBytes(of: address) { Int($0[2]) << 8 | Int($0[3]) }   // same place for IPv4 and IPv6
    }
}

@Suite struct IdentifierTests {
    let identifier = SourceIdentifier()

    /// Resolves the source while the connection is open, as the proxy does.
    private func resolve(_ ip: String, _ clientPort: Int, _ port: Int) -> Source {
        let done = DispatchSemaphore(value: 0)
        let result = Locked<Source?>(nil)
        Task.detached { [identifier] in
            let source = await identifier.source(remoteIP: ip, remotePort: clientPort, localPort: port, userAgent: nil)
            result.withLock { $0 = source }
            done.signal()
        }
        done.wait()
        return result.withLock { $0! }
    }

    @Test(arguments: [("127.0.0.1", false), ("::ffff:127.0.0.1", false), ("::1", true)])
    func identifiesCurl(ip: String, ipv6: Bool) async throws {
        let found = Locked<[Source]>([])
        let port = Locked(0)
        let server = try TestServer(ipv6: ipv6) { client, _ in
            let source = resolve(ip, client, port.withLock { $0 })
            found.withLock { $0.append(source) }
        }
        defer { server.stop() }
        port.withLock { $0 = server.port }
        let result = Spawn.run("/usr/bin/curl", ["-s", "--noproxy", "*", "http://\(ipv6 ? "[::1]" : "127.0.0.1"):\(server.port)/"], timeout: 10)
        #expect(result.output == "ok")
        #expect(found.withLock { $0 } == [Source(id: "app:/usr/bin/curl", name: "curl", kind: .app, path: "/usr/bin/curl")])
    }

    @Test func burstsAreFast() async throws {
        let ports = Locked<[Int]>([])
        let server = try TestServer { client, _ in ports.withLock { $0.append(client) }; sleep(3) }
        defer { server.stop() }
        var clients: [Int32] = []
        for _ in 0..<100 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in(); address.sin_family = sa_family_t(AF_INET); address.sin_len = 16
            address.sin_addr.s_addr = inet_addr("127.0.0.1"); address.sin_port = in_port_t(server.port).bigEndian
            _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, 16) } }
            _ = write(fd, "x", 1)
            clients.append(fd)
        }
        defer { clients.forEach { close($0) } }
        #expect(await eventually { ports.withLock { $0.count } == 100 })
        let start = Date()
        let sources = await withTaskGroup(of: Source.self) { group in
            for port in ports.withLock({ $0 }) {
                group.addTask { await identifier.source(remoteIP: "127.0.0.1", remotePort: port, localPort: server.port, userAgent: nil) }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
        let elapsed = Date().timeIntervalSince(start)
        print("100 lookups in \(elapsed * 1000) ms")
        #expect(Set(sources).count == 1 && sources[0].kind != .unknown && elapsed < 2)
    }

    /// A child that inherited the socket is not the owner, even though macOS lists both.
    @Test func inheritedSocketsBelongToTheParent() async throws {
        let ports = Locked<[Int]>([])
        let server = try TestServer { client, _ in ports.withLock { $0.append(client) }; sleep(2) }
        defer { server.stop() }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in(); address.sin_family = sa_family_t(AF_INET); address.sin_len = 16
        address.sin_addr.s_addr = inet_addr("127.0.0.1"); address.sin_port = in_port_t(server.port).bigEndian
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, 16) } }
        _ = write(fd, "x", 1)
        let child = try Spawn.start("/bin/sleep", ["5"], fds: [(fd, 9)], newSession: true)
        Spawn.reap(child)
        defer { kill(child, SIGKILL) }
        #expect(await eventually { ports.withLock { !$0.isEmpty } })
        let owner = await SocketOwners().owner(of: SocketKey(ip: "127.0.0.1", port: ports.withLock { $0[0] }, peerPort: server.port))
        #expect(owner == getpid())
    }

    @Test func unknownSocketsAndDevices() async {
        let start = Date()
        #expect(await identifier.source(remoteIP: "127.0.0.1", remotePort: 1, localPort: 2, userAgent: nil) == .unknown)
        print("Miss took \(Date().timeIntervalSince(start) * 1000) ms")
        let phone = await identifier.source(remoteIP: "::ffff:203.0.113.7", remotePort: 1, localPort: 2, userAgent: "MyApp/1 CFNetwork/1 Darwin/25")
        #expect(phone == Source(id: "device:203.0.113.7", name: "Device 203.0.113.7", kind: .device, ip: "203.0.113.7"))
        _ = await identifier.source(remoteIP: "203.0.113.7", remotePort: 1, localPort: 2, userAgent: "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X)")
        #expect(await identifier.source(remoteIP: "203.0.113.7", remotePort: 1, localPort: 2, userAgent: nil).name == "iPhone")
    }

    @Test(arguments: [
        ("Mozilla/5.0 (iPad; CPU OS 17_0 like Mac OS X)", "iPad"),
        ("Mozilla/5.0 (Linux; Android 14; Pixel 6a Build/AP2A.240805; wv) AppleWebKit", "Pixel 6a"),
        ("Dalvik/2.1.0 (Linux; U; Android 13; SM-G991B Build/TP1A)", "SM-G991B"),
        ("Mozilla/5.0 (Linux; U; Android 9; en-us; Redmi Note 8 Build/P) x", "Redmi Note 8"),
        ("Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36", "Android device"),
        ("Mozilla/5.0 (Android 14; Mobile; rv:130.0) Gecko", "Android device"),
        ("okhttp/4.12.0", nil),
    ]) func deviceNames(agent: String, name: String?) { #expect(SourceIdentifier.deviceName(agent) == name) }

    @Test func appBundles() {
        #expect(AppCatalog.appBundle(in: "/Applications/Google Chrome.app/Contents/Frameworks/X/Helpers/Google Chrome Helper.app/Contents/MacOS/H") == "/Applications/Google Chrome.app")
        #expect(AppCatalog.appBundle(in: "/usr/bin/curl") == nil)
        #expect(AppCatalog.appBundle(in: "/Applications/Xcode.app/Contents/Developer/usr/bin/git") == nil)
        #expect(AppCatalog.appBundle(in: "/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app/Contents/MacOS/Simulator") == "/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app")
        #expect(AppCatalog.source(path: "/Users/me/.local/share/claude/versions/2.1.3", processName: "claude").name == "claude")
        #expect(AppCatalog.source(path: "/opt/a-very-long-tool-name", processName: "a-very-long-tool").name == "a-very-long-tool-name")
        for id in ["com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome.canary", "company.thebrowser.Browser", "company.thebrowser.dia",
                   "com.brave.Browser.nightly", "com.microsoft.edgemac.Beta", "org.mozilla.firefoxdeveloperedition", "com.operasoftware.OperaGX",
                   "com.vivaldi.Vivaldi", "com.kagi.kagimacOS.RC", "app.zen-browser.zen", "org.torproject.torbrowser", "com.duckduckgo.macos.browser", "com.ardia.browser"] {
            #expect(AppCatalog.isBrowser(id: id, info: [:]), "\(id)")
        }
        #expect(!AppCatalog.isBrowser(id: "com.apple.mail", info: [:]) && !AppCatalog.isBrowser(id: "org.mozilla.thunderbird", info: [:]))
    }

    /// Whatever is installed here must be classified sensibly.
    @Test func installedApps() {
        for (name, kind) in [("Safari", SourceKind.browser), ("Google Chrome", .browser), ("Ardia", .browser), ("VLC", .app), ("Claude", .app), ("Docker", .app)] {
            let path = "/Applications/\(name).app"
            guard FileManager.default.fileExists(atPath: path) else { continue }
            let source = AppCatalog.source(path: path + "/Contents/MacOS/x", processName: nil)
            print(source)
            #expect(source.kind == kind && source.bundleID != nil)
        }
    }

    @Test func addressOrder() {
        let found = [("bridge100", "10.1.1.1"), ("utun3", "10.8.0.2"), ("en5", "192.168.2.2"), ("en0", "192.168.1.2"), ("en0", "192.168.1.2")]
        #expect(LocalNetwork.order(found, primary: "en5") == ["192.168.2.2", "192.168.1.2", "10.8.0.2", "10.1.1.1"])
        #expect(LocalNetwork.order(found, primary: "utun3").first == "192.168.1.2")
        #expect(!LocalNetwork.usable("127.0.0.1") && !LocalNetwork.usable("169.254.3.4") && LocalNetwork.usable("172.20.10.2"))
        #expect(LocalNetwork.normalize("::FFFF:192.168.1.5") == "192.168.1.5" && LocalNetwork.normalize("fe80::1%en0") == "fe80::1")
        for ip in LocalNetwork.addresses() { #expect(LocalNetwork.isThisMac(ip)) }
    }

    @Test func spawnTimesOut() {
        let start = Date()
        let result = Spawn.run("/bin/sh", ["-c", "sleep 20 & sleep 20"], timeout: 0.5)
        #expect(result.timedOut && Date().timeIntervalSince(start) < 3)
        #expect(Spawn.run("/bin/sh", ["-c", "echo hi; exit 3"], timeout: 5).status == 3)
    }
}

/// Real Chrome, headless, with a temporary profile.
@Suite(.enabled(if: CaptureBrowser.installedBrowser() != nil)) struct CaptureBrowserTests {
    @Test func launchesWithExtensionAndIsIdentified() async throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("nm-chrome-\(UUID().uuidString)")
        let extensionFolder = folder.appendingPathComponent("My Extension"), profile = folder.appendingPathComponent("The profile")
        try FileManager.default.createDirectory(at: extensionFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try #"{"manifest_version":3,"name":"T","version":"1","background":{"service_worker":"sw.js"},"host_permissions":["<all_urls>"]}"#
            .write(to: extensionFolder.appendingPathComponent("manifest.json"), atomically: true, encoding: .utf8)
        try "fetch('http://extension.test/hello').catch(() => {});".write(to: extensionFolder.appendingPathComponent("sw.js"), atomically: true, encoding: .utf8)

        let identifier = SourceIdentifier()
        let clients = Locked<[(Int, Source, String)]>([]), port = Locked(0)
        let server = try TestServer { client, request in
            let line = String(request.prefix { $0 != "\r" }), done = DispatchSemaphore(value: 0)
            Task.detached {
                let source = await identifier.source(remoteIP: "127.0.0.1", remotePort: client, localPort: port.withLock { $0 }, userAgent: nil)
                clients.withLock { $0.append((client, source, line)) }
                done.signal()
            }
            done.wait()
        }
        defer { server.stop() }
        port.withLock { $0 = server.port }
        func saw(_ text: String) -> Bool { clients.withLock { $0.contains { $0.2.contains(text) } } }

        let browser = try #require(CaptureBrowser.installedBrowser()), spki = "47DEQpj8HBSa+/TImW+5JCeuQeRkm5NMpJWZG3hSuFU="
        let first = try await CaptureBrowser.launch(browser: browser, port: server.port, spkiSHA256Base64: spki, profile: profile,
                                                    extensionFolder: extensionFolder, extra: ["--headless=new", "http://localhost:\(server.port)/page"])
        defer { kill(first.pid, SIGTERM) }
        #expect(first.extensionID != nil)
        #expect(await eventually(15) { saw("http://extension.test/hello") && saw("/page") })
        let source = try #require(clients.withLock { $0.first { $0.1.kind == .browser }?.1 })
        print("Chrome was identified as \(source)")
        // Chrome drops some early connections; those that already hung up may be unknown, the others not.
        try await Task.sleep(for: .milliseconds(500))
        let hungUp = server.closed.withLock { $0 }
        let missed = clients.withLock { $0.filter { $0.1 != source && !hungUp.contains($0.0) }.map { "\($0.2): \($0.1)" } }
        #expect(missed == [])
        #expect(source.kind == .browser && source.path == browser.path)

        // Still open after our ends of the pipe have closed, and no debugging port.
        try await Task.sleep(for: .seconds(2))
        #expect(Processes.startTime(first.pid) != nil)
        let listening = Spawn.run("/usr/sbin/lsof", ["-nP", "-a", "-p", "\(first.pid)", "-iTCP", "-sTCP:LISTEN"], timeout: 10).output
        #expect(!listening.contains("LISTEN"))

        // Opening it again uses the same browser; another port is refused with an explanation.
        #expect(CaptureBrowser.runningInstance(profile) == first.pid)
        let second = try await CaptureBrowser.launch(browser: browser, port: server.port, spkiSHA256Base64: spki, profile: profile,
                                                     extensionFolder: extensionFolder, extra: ["--headless=new", "http://second.test/again"])
        #expect(second.pid == first.pid)
        print("Second window request arrived: \(await eventually(5) { saw("second.test") })")
        await #expect(throws: UserFacingError.self) {
            try await CaptureBrowser.launch(browser: browser, port: server.port + 1, spkiSHA256Base64: spki, profile: profile, extensionFolder: nil, extra: ["--headless=new"])
        }
        kill(first.pid, SIGTERM)
        #expect(await eventually(10) { Processes.startTime(first.pid) == nil })

        // Chrome does not run the extension again by itself, so every launch loads it.
        clients.withLock { $0 = [] }
        let relaunched = try await CaptureBrowser.launch(browser: browser, port: server.port, spkiSHA256Base64: spki, profile: profile,
                                                         extensionFolder: extensionFolder, extra: ["--headless=new"])
        defer { kill(relaunched.pid, SIGTERM) }
        #expect(relaunched.extensionID == first.extensionID)
        #expect(await eventually(15) { saw("http://extension.test/hello") })
        kill(relaunched.pid, SIGTERM)
        #expect(await eventually(10) { Processes.startTime(relaunched.pid) == nil })
    }
}
