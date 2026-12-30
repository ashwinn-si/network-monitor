import Core
import Foundation

/// Turns a process into the app a person would recognise.
final class AppCatalog: Sendable {
    private let cache = Locked<[String: Source]>([:])

    func source(pid: pid_t) -> Source {
        guard var path = Processes.path(pid) else {
            guard let name = Processes.name(pid) else { return .unknown }
            return Source(id: "app:\(name)", name: name, kind: .app)
        }
        var pid = pid
        // System helpers such as com.apple.WebKit.Networking work on behalf of an app.
        if Self.appBundle(in: path) == nil, path.contains(".xpc/") || path.contains(".appex/"),
           let owner = Responsibility.responsible(for: pid), let ownerPath = Processes.path(owner) {
            pid = owner; path = ownerPath
        }
        if let known = cache.withLock({ $0[path] }) { return known }
        let source = Self.source(path: path, processName: Processes.name(pid))
        cache.withLock { $0[path] = source }
        return source
    }

    static func source(path: String, processName: String?) -> Source {
        if let bundle = appBundle(in: path), let info = infoPlist(bundle) {
            func text(_ key: String) -> String? { (info[key] as? String).flatMap { $0.isEmpty ? nil : $0 } }
            let id = text("CFBundleIdentifier")
            var name = text("CFBundleDisplayName") ?? text("CFBundleName") ?? URL(fileURLWithPath: bundle).deletingPathExtension().lastPathComponent
            if path.contains("/CoreSimulator/") { name += " (Simulator)" }
            return Source(id: "app:\(id ?? bundle)", name: name, kind: isBrowser(id: id, info: info) ? .browser : .app, bundleID: id, path: bundle)
        }
        // The file can have an unhelpful name such as a version number; the process name is better,
        // but macOS cuts long ones short.
        let file = URL(fileURLWithPath: path).lastPathComponent
        let name = processName.map { file.hasPrefix($0) ? file : $0 } ?? file
        return Source(id: "app:\(path)", name: name, kind: .app, path: path)
    }

    /// The outermost .app: ".../Google Chrome.app/.../Google Chrome Helper.app/..." is Google Chrome.
    /// Tools and apps inside Xcode's Developer folder are programs of their own.
    static func appBundle(in path: String) -> String? {
        let start = path.range(of: ".app/Contents/Developer/")?.upperBound ?? path.startIndex
        guard let end = path.range(of: ".app/", range: start..<path.endIndex) else { return nil }
        return String(path[..<end.lowerBound]) + ".app"
    }

    private static func infoPlist(_ bundle: String) -> [String: Any]? {
        for file in ["Contents/Info.plist", "Info.plist"] {   // Mac layout, then iOS simulator layout
            if let data = FileManager.default.contents(atPath: "\(bundle)/\(file)"),
               let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] { return info }
        }
        return nil
    }

    /// Prefixes, so that beta, dev, canary and nightly channels match too.
    private static let browserIDs = [
        "com.apple.safari", "com.apple.mobilesafari", "com.google.chrome", "org.chromium.chromium", "company.thebrowser.",
        "com.brave.browser", "com.microsoft.edgemac", "org.mozilla.firefox", "org.mozilla.nightly", "com.operasoftware.opera",
        "com.vivaldi.vivaldi", "com.kagi.kagimacos", "app.zen-browser.", "org.torproject.torbrowser", "com.duckduckgo.",
        "com.ardia.browser", "ai.perplexity.comet", "com.openai.atlas", "net.waterfox.", "org.mozilla.librewolf",
        "io.gitlab.librewolf", "net.imput.helium", "com.sigmaos.", "ru.yandex.desktop.yandex-browser", "com.naver.whale",
    ]

    static func isBrowser(id: String?, info: [String: Any]) -> Bool {
        if let id = id?.lowercased(), browserIDs.contains(where: { id.hasPrefix($0) }) { return true }
        // Anything else that macOS would offer as a default browser.
        let schemes = (info["CFBundleURLTypes"] as? [[String: Any]] ?? []).flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        let activities = info["NSUserActivityTypes"] as? [String] ?? []
        return schemes.contains("http") && schemes.contains("https") && activities.contains("NSUserActivityTypeBrowsingWeb")
    }
}
