import AppKit
import Core

/// An installed browser that can load the companion extension.
package struct GuideBrowser: Identifiable, Hashable, Sendable {
    package var bundleID: String
    package var name: String
    package var url: URL
    package var id: String { bundleID }

    package init(bundleID: String, name: String, url: URL) { self.bundleID = bundleID; self.name = name; self.url = url }

    package enum Status: Equatable, Sendable {
        case connected
        /// It worked before, so the extension is probably still there and waits for the proxy.
        case setUpBefore
        case notConnected
    }

    /// Keeps the first copy of each supported browser. Web apps and test builds have their own ids.
    package static func supported(_ apps: [(bundleID: String, url: URL)]) -> [GuideBrowser] {
        var seen: Set<String> = []
        return apps.filter { app in
            let id = app.bundleID.lowercased()
            return AppIdentity.supportsExtension(bundleID: id) && !id.contains(".app.") && !id.contains("for.testing") && seen.insert(id).inserted
        }
        .map { GuideBrowser(bundleID: $0.bundleID, name: $0.url.deletingPathExtension().lastPathComponent, url: $0.url) }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Every app that opens web pages, asked from macOS.
    @MainActor package static func installed() -> [GuideBrowser] {
        guard let page = URL(string: "https://example.com") else { return [] }
        return supported(NSWorkspace.shared.urlsForApplications(toOpen: page).compactMap { url in
            Bundle(url: url)?.bundleIdentifier.map { ($0, url) }
        })
    }

    package static let extensionsPage = "chrome://extensions"

    /// Chrome opens this address when macOS hands it over. If a browser refuses it, it still comes
    /// forward, and the address is on the clipboard.
    @MainActor package func openExtensionsPage() async throws {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.addsToRecentItems = false
        do {
            guard let page = URL(string: Self.extensionsPage) else { return }
            _ = try await NSWorkspace.shared.open([page], withApplicationAt: url, configuration: configuration)
        } catch {
            _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        }
    }
}

/// What the capture indicator says.
package enum CaptureState: Equatable, Sendable {
    case starting
    case failed(String)
    case paused
    /// Running, but this Mac's traffic does not come here.
    case proxyOff
    case capturing

    package init(_ status: SystemStatus) {
        if !status.running { self = status.error.map(CaptureState.failed) ?? .starting }
        else if status.paused { self = .paused }
        else { self = status.systemProxy ? .capturing : .proxyOff }
    }

    package var title: String {
        switch self {
        case .starting: "Starting…"
        case .failed: "Capture is not running"
        case .paused: "Paused"
        case .proxyOff: "Not capturing this Mac"
        case .capturing: "Capturing this Mac"
        }
    }

    package var detail: String {
        switch self {
        case .starting: "One moment."
        case .failed(let reason): reason
        case .paused: "New requests are not recorded."
        case .proxyOff: "Only the capture browser and connected phones are recorded."
        case .capturing: "Browsers and apps are recorded."
        }
    }
}

/// Why a list is empty, and what to do about it.
package struct EmptyState: Equatable, Sendable {
    package enum Action: Equatable, Sendable { case resume, capture }
    package var title: String
    package var detail: String
    package var action: Action?

    /// `isClosed` is for a tab that no longer exists.
    package init(state: CaptureState, scope: SidebarItem, name: String, kind: SourceKind?, isClosed: Bool = false) {
        let waiting = switch scope {
        case .all, .setup: "Waiting for traffic"
        case .scope(.source): "Waiting for traffic from \(name)"
        case .scope(let tab): tab.isBackground ? "No background requests" : "Waiting for traffic from this tab"
        }
        switch state {
        case .starting: self.init(waiting, "Capture is starting.")
        case .failed(let reason): self.init("Capture is not running", reason)
        case .paused: self.init("Capture is paused", "New requests are not recorded until you resume.", .resume)
        case _ where isClosed: self.init("This tab is closed", "Its requests are no longer kept.")
        case .proxyOff where kind != .device:
            self.init(scope == .all ? "This Mac is not being captured" : "\(name) is not being captured",
                      "The system proxy is off, so requests do not come through this app.", .capture)
        case .proxyOff, .capturing:
            let hint = switch scope {
            case .all, .setup: "Open a page in your browser, or use any app."
            case .scope(.source): kind == .browser ? "Open or reload a page in it." : "Use it, and its requests appear here."
            case .scope(let tab): tab.isBackground ? "Requests that belong to no tab appear here." : "Reload the page to see its requests."
            }
            self.init(waiting, hint)
        }
    }

    private init(_ title: String, _ detail: String, _ action: Action? = nil) { self.title = title; self.detail = detail; self.action = action }
}
