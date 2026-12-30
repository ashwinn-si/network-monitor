import AppKit
import Core
import Engine
import MacSystem
import UniformTypeIdentifiers

/// Joins the engine and the macOS layer behind the API the UI uses.
@MainActor
final class AppController: MonitorAPI {
    private(set) var status = SystemStatus() {
        didSet { if status != oldValue { onStatus?(status) } }
    }
    var onStatus: ((SystemStatus) -> Void)?
    var onEvent: ((EngineEvent) -> Void)?

    private let folder: URL
    private let defaults = UserDefaults.standard
    private let systemProxy: SystemProxy
    private var ca: CertificateAuthority?
    private var engine: ProxyEngine?
    private var refreshTask: Task<Void, Never>?
    private var refreshCount = 0
    private var lastChange: Task<Void, Never>?

    init() {
        folder = URL.applicationSupportDirectory.appending(path: "NetworkMonitor", directoryHint: .isDirectory)
        systemProxy = SystemProxy(stateFile: folder.appending(path: "previous-proxy.json"))
        if let saved: Settings = load("settings") { status.settings = saved }
    }

    // MARK: Lifecycle

    func launch() async {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            // If the last run crashed, give the user their own proxy settings back first.
            await systemProxy.recover()
            let ca = try CertificateAuthority.loadOrCreate(in: folder.appending(path: "ca", directoryHint: .isDirectory))
            self.ca = ca
            status.certificateFingerprint = ca.fingerprint

            let identifier = SourceIdentifier()
            let (events, continuation) = AsyncStream.makeStream(of: EngineEvent.self)
            let engine = ProxyEngine(
                ca: ca, settings: status.settings, rules: load("cookieRules") ?? [],
                resolver: { c in
                    await identifier.source(remoteIP: c.remoteIP, remotePort: c.remotePort,
                                            localPort: c.localPort, userAgent: c.userAgent)
                },
                onEvent: { continuation.yield($0) })
            self.engine = engine
            Task { [weak self] in
                for await event in events { self?.receive(event) }
            }
            // The window may have asked for the rules before the engine existed.
            onEvent?(.rules(engine.rules()))
            try await engine.start()
            status.running = engine.isListening
            status.error = nil
        } catch {
            status.running = engine?.isListening ?? false
            status.error = error.localizedDescription
        }
        await refresh()
        refreshTask = Task { [weak self] in
            // The user can change the proxy or the network outside the app.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                await self?.refresh()
            }
        }
    }

    /// Tells the browser extension to stop marking requests, and gives it time to
    /// notice, so the tab header never reaches a website once traffic goes direct.
    func retireTabTagging() async {
        guard systemProxy.isEnabled(port: status.settings.port), engine?.tabs().contains(where: \.isOpen) == true else { return }
        engine?.setTabTagging(false)
        try? await Task.sleep(for: .seconds(2.5))
    }

    /// Called while the app terminates: must finish before the process exits.
    func shutDown() {
        refreshTask?.cancel()
        systemProxy.disableSync()
    }

    func refresh() async {
        refreshCount += 1
        let current = refreshCount
        let trusted = if let ca { await CertificateTrust.isTrusted(ca.certificateURL) } else { false }
        guard current == refreshCount else { return }   // a newer refresh is on its way
        // Read everything else after waiting, so nothing here is out of date.
        var next = status
        next.certificateTrusted = trusted
        next.lanAddresses = LocalNetwork.addresses()
        next.systemProxy = systemProxy.isEnabled(port: next.settings.port)
        next.running = engine?.isListening ?? false
        status = next
    }

    /// Runs proxy and port changes one at a time, so macOS never ends up on a closed port.
    private func serially(_ work: @escaping @MainActor () async throws -> Void) async throws {
        let previous = lastChange
        let task = Task { @MainActor in
            await previous?.value
            try await work()
        }
        lastChange = Task { _ = try? await task.value }
        try await task.value
    }

    private func receive(_ event: EngineEvent) {
        if case .rules(let rules) = event { save(rules, "cookieRules") }
        onEvent?(event)
    }

    // MARK: Traffic

    func exchanges() -> [ExchangeSummary] { engine?.exchanges() ?? [] }
    func detail(_ id: UUID) async -> ExchangeDetail? {
        guard let engine else { return nil }
        // Decompressing a large body must not block the window.
        return await Task.detached(priority: .userInitiated) { engine.detail(id) }.value
    }
    func clear() { engine?.clear() }
    func setPaused(_ paused: Bool) {
        engine?.setPaused(paused)
        status.paused = paused
    }

    func updateSettings(_ settings: Settings) async throws {
        guard (1024...65535).contains(settings.port) else {
            throw UserFacingError("Choose a port between 1024 and 65535.")
        }
        try await serially { try await self.changeSettings(settings) }
    }

    private func changeSettings(_ settings: Settings) async throws {
        guard let engine else { throw UserFacingError("The capture engine is not available.") }
        let old = status.settings
        let proxyWasOn = systemProxy.isActive || systemProxy.isEnabled(port: old.port)
        do {
            try await engine.apply(settings)
            try await engine.start()   // does nothing if it is already listening
        } catch {
            status.running = engine.isListening
            throw error
        }
        status.settings = settings
        status.running = engine.isListening
        status.error = nil
        save(settings, "settings")
        if proxyWasOn, old.port != settings.port {
            // Point macOS at the new port, or restore it rather than leave it on a dead one.
            do { try await systemProxy.enable(port: settings.port) }
            catch {
                let reason = error.localizedDescription
                do { try await systemProxy.disable() } catch {
                    await refresh()
                    throw UserFacingError("\(reason) \(error.localizedDescription)")
                }
                await refresh()
                throw UserFacingError("\(reason) The system proxy was turned off.")
            }
        }
        await refresh()
    }

    func tabs() -> [BrowserTab] { engine?.tabs() ?? [] }
    func cookies() -> [CookieRecord] { engine?.cookies() ?? [] }
    func cookieRules() -> [CookieRule] { engine?.rules() ?? [] }
    func saveCookieRule(_ rule: CookieRule) { engine?.saveRule(rule) }
    func deleteCookieRule(_ id: UUID) { engine?.deleteRule(id) }

    // MARK: Mac

    func setSystemProxy(_ enabled: Bool) async throws {
        defer { Task { await refresh() } }
        try await serially { try await self.changeSystemProxy(enabled) }
    }

    private func changeSystemProxy(_ enabled: Bool) async throws {
        if enabled {
            guard engine?.isListening == true else { throw UserFacingError("Capture is not running, so the system proxy was left off.") }
            try await systemProxy.enable(port: status.settings.port)
        } else {
            await retireTabTagging()
            // The capture browser uses the proxy directly, so tagging comes back afterwards.
            defer { engine?.setTabTagging(true) }
            try await systemProxy.disable()
        }
    }

    func setCertificateTrusted(_ trusted: Bool) async throws {
        guard let ca else { throw UserFacingError("The certificate is not available.") }
        defer { Task { await refresh() } }
        if trusted { try await CertificateTrust.trust(ca.certificateURL) }
        else { try await CertificateTrust.untrust(ca.certificateURL) }
    }

    func revealCertificate() {
        if let ca { NSWorkspace.shared.activateFileViewerSelecting([ca.certificateURL]) }
    }

    func revealExtension() {
        do { NSWorkspace.shared.activateFileViewerSelecting([try installedExtension()]) }
        catch { status.error = "The browser extension could not be prepared: \(error.localizedDescription)" }
    }

    func launchCaptureBrowser() async throws {
        guard let ca, status.running else { throw UserFacingError("Capture is not running yet.") }
        try await CaptureBrowser.launch(
            port: status.settings.port, spkiSHA256Base64: ca.spkiSHA256Base64,
            profile: folder.appending(path: "capture-browser", directoryHint: .isDirectory),
            extensionFolder: try? installedExtension())
    }

    /// Browsers keep loading an unpacked extension from its folder, so it lives in a
    /// stable place rather than inside an app bundle that may move.
    private func installedExtension() throws -> URL {
        let fm = FileManager.default
        guard let bundled = Bundle.main.url(forResource: "Extension", withExtension: nil) else {
            throw UserFacingError("The extension is missing from this copy of the app.")
        }
        let target = folder.appending(path: "Browser Extension", directoryHint: .isDirectory)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        for item in try fm.contentsOfDirectory(at: bundled, includingPropertiesForKeys: nil) {
            let destination = target.appending(path: item.lastPathComponent)
            if fm.fileExists(atPath: destination.path) {
                if fm.contentsEqual(atPath: item.path, andPath: destination.path) { continue }
                try fm.removeItem(at: destination)
            }
            try fm.copyItem(at: item, to: destination)
        }
        return target
    }

    func exportHAR(_ ids: [UUID]?) async throws {
        guard let engine else { throw UserFacingError("There is nothing to export.") }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Capture \(Date().formatted(.iso8601.year().month().day())).har"
        panel.allowedContentTypes = [UTType(filenameExtension: "har") ?? .json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try await Task.detached {
            try engine.har(ids).write(to: url, options: .atomic)
        }.value
    }

    // MARK: Storage

    private func load<T: Decodable>(_ key: String) -> T? {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }
    private func save<T: Encodable>(_ value: T, _ key: String) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key) }
    }
}
