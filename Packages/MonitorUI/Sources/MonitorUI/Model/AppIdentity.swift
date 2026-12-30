import AppKit
import Core

/// Names and icons for sources.
@MainActor
enum AppIdentity {
    private static var icons: [String: NSImage] = [:]

    /// For sources without an app icon.
    static func symbol(_ kind: SourceKind) -> String {
        switch kind {
        case .browser: "globe"
        case .app: "app.dashed"
        case .device: "iphone"
        case .unknown: "questionmark.app.dashed"
        }
    }

    /// The app's own icon, or a template symbol.
    static func icon(_ source: Source) -> NSImage {
        if let icon = icons[source.id] { return icon }
        let icon: NSImage
        if let path = source.path, FileManager.default.fileExists(atPath: path) {
            icon = NSWorkspace.shared.icon(forFile: path)
        } else if let id = source.bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            icon = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            icon = NSImage(systemSymbolName: symbol(source.kind), accessibilityDescription: nil) ?? NSImage()
        }
        icons[source.id] = icon
        return icon
    }

    /// A best guess from the id alone, for a source that has not sent anything yet.
    static func source(id: String, kind: SourceKind) -> Source {
        if id.hasPrefix("device:") {
            let ip = String(id.dropFirst(7))
            return Source(id: id, name: ip, kind: .device, ip: ip)
        }
        guard id.hasPrefix("app:") else { return id == Source.unknown.id ? .unknown : Source(id: id, name: id, kind: kind) }
        let key = String(id.dropFirst(4))
        let url = key.hasPrefix("/") ? URL(filePath: key) : NSWorkspace.shared.urlForApplication(withBundleIdentifier: key)
        return Source(id: id, name: url?.deletingPathExtension().lastPathComponent ?? key, kind: kind == .unknown ? .app : kind,
                      bundleID: key.hasPrefix("/") ? nil : key, path: url?.path)
    }

    /// Browsers the companion extension can be loaded into.
    static func supportsExtension(_ source: Source) -> Bool {
        source.bundleID.map(supportsExtension(bundleID:)) ?? false
    }

    nonisolated static func supportsExtension(bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        return ["com.google.chrome", "com.ardia.browser", "company.thebrowser.", "com.brave.browser", "com.microsoft.edgemac", "org.chromium.", "com.vivaldi.", "com.operasoftware."]
            .contains { id.hasPrefix($0) }
    }
}

extension SourceKind {
    /// "this browser", "this app", "this device".
    var noun: String {
        switch self {
        case .browser: "browser"
        case .app, .unknown: "app"
        case .device: "device"
        }
    }
}
