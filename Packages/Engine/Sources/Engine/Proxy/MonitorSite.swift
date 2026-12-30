import Core
import Foundation
import NIOCore

/// http://network.monitor: phone setup, and the companion extension's endpoints. Never recorded.
final class MonitorSite: ClientRequest {
    private static let bodyLimit = 1024 * 1024

    private unowned let client: ClientHandler
    private let head: RequestHead
    private var body = ByteBuffer()
    private var tooLarge = false

    init(_ client: ClientHandler, _ head: RequestHead) {
        self.client = client
        self.head = head
    }

    var acceptsRequestBytes: Bool { true }
    var responseStarted: Bool { false }
    func clientGone(_ reason: String) {}
    func clientWritabilityChanged() {}

    func requestBody(_ bytes: ByteBuffer) {
        if body.readableBytes + bytes.readableBytes > Self.bodyLimit {
            tooLarge = true
            body = ByteBuffer()
        } else if !tooLarge {
            body.writeImmutableBuffer(bytes)
        }
    }

    func requestEnd(_ trailers: HTTPFields) {
        let answer = answer()
        let close = head.wantsClose
        client.send(ErrorPage.response(answer.status, answer.reason, type: answer.type, body: answer.body, extra: answer.extra,
                                       headOnly: head.method == "HEAD", close: close))
        client.flush()
        client.requestDone(close: close)
    }

    private struct Answer {
        var status: Int
        var reason: String
        var type: String?
        var body: [UInt8] = []
        var extra: [(String, String)] = []
        static func text(_ status: Int, _ reason: String) -> Answer {
            Answer(status: status, reason: reason, type: "text/plain; charset=utf-8", body: Array((reason + "\n").utf8))
        }
    }

    private func answer() -> Answer {
        let isRead = head.method == "GET" || head.method == "HEAD"
        switch CookieScope.withoutQuery(head.target) {
        case "/":
            guard isRead else { return .text(405, "Method Not Allowed") }
            return Answer(status: 200, reason: "OK", type: "text/html; charset=utf-8",
                          body: Array(SetupPage.html(fingerprint: client.shared.ca.fingerprint).utf8))
        case "/cert":
            guard isRead else { return .text(405, "Method Not Allowed") }
            // "inline" makes iOS offer the profile instead of saving a file.
            return Answer(status: 200, reason: "OK", type: "application/x-x509-ca-cert", body: client.shared.ca.certificateDER,
                          extra: [("Content-Disposition", "inline; filename=\"network-monitor.cer\"")])
        case "/extension/config": return config()
        case "/extension/tabs": return tabs()
        default: return .text(404, "Not Found")
        }
    }

    // MARK: Extension

    /// Only the extension on this Mac: websites always send their own Origin, or none for simple GETs
    /// whose answers they cannot read.
    private func mayUseExtension(needsOrigin: Bool) -> Bool {
        guard client.isLocal else { return false }
        let origins = head.fields.all("Origin")
        if origins.isEmpty { return !needsOrigin }
        return origins.allSatisfy { $0.hasPrefix("chrome-extension://") }
    }

    private func config() -> Answer {
        guard mayUseExtension(needsOrigin: false) else { return .text(403, "Forbidden") }
        guard head.method == "GET" else { return .text(405, "Method Not Allowed") }
        guard client.shared.tabTagging else { return .text(503, "Service Unavailable") }
        struct Config: Encodable { let app = "network-monitor"; let version = 1; let excludedHosts: [String] }
        let json = (try? JSONEncoder().encode(Config(excludedHosts: client.shared.settings.passthroughHosts))) ?? Data()
        return Answer(status: 200, reason: "OK", type: "application/json", body: Array(json))
    }

    private struct Snapshot: Decodable {
        struct Tab: Decodable { var id: String; var title: String?; var url: String?; var active: Bool? }
        var instance: String
        var tabs: [Tab]
    }

    private func tabs() -> Answer {
        guard mayUseExtension(needsOrigin: true) else { return .text(403, "Forbidden") }
        guard head.method == "POST" else { return .text(405, "Method Not Allowed") }
        guard client.shared.tabTagging else { return .text(503, "Service Unavailable") }
        let type = head.fields.first("Content-Type")?.prefix { $0 != ";" }.trimmed.lowercased()
        guard type == "application/json" else { return .text(415, "Unsupported Media Type") }
        guard !tooLarge else { return .text(413, "Content Too Large") }
        guard let snapshot = try? JSONDecoder().decode(Snapshot.self, from: Data(body.readableBytesView)),
              (1...100).contains(snapshot.instance.utf8.count), snapshot.tabs.count <= 5000,
              snapshot.tabs.allSatisfy({ $0.id.hasPrefix(snapshot.instance + "-") && $0.id.utf8.count <= 200 }) else {
            return .text(400, "Bad Request")
        }
        let store = client.shared.store
        client.source.whenKnown { source in
            store.setTabs(instance: snapshot.instance, snapshot.tabs.map { tab in
                BrowserTab(id: tab.id, sourceID: source.id, title: String((tab.title ?? "").prefix(500)),
                           url: String((tab.url ?? "").prefix(4096)), isActive: tab.active ?? false)
            })
        }
        return Answer(status: 204, reason: "No Content")
    }
}

enum SetupPage {
    static func html(fingerprint: String) -> String {
        """
        <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <title>Set up Network Monitor</title><style>\(ErrorPage.style)</style></head><body><main>
        <h1>This device is connected to Network Monitor</h1>
        <p>To read encrypted (HTTPS) traffic, install and trust the certificate of the Mac you are using.</p>
        <a class="button" href="/cert">Download certificate</a>
        <h2>iPhone and iPad</h2><ol>
        <li>Open this page in Safari, tap <b>Download certificate</b>, then <b>Allow</b>.</li>
        <li>Open <b>Settings</b>, tap <b>Profile Downloaded</b>, then <b>Install</b>.</li>
        <li>Go to <b>Settings › General › About › Certificate Trust Settings</b> and turn on <b>Network Monitor CA</b>. Without this step nothing is decrypted.</li>
        </ol>
        <h2>Android</h2><ol>
        <li>Tap <b>Download certificate</b>.</li>
        <li>Open <b>Settings</b> and search for <b>CA certificate</b> (usually under Security › Encryption &amp; credentials › Install a certificate).</li>
        <li>Choose <b>CA certificate</b>, then <b>Install anyway</b>, and pick the downloaded file.</li>
        </ol>
        <p class="quiet">Chrome on Android uses the certificate right away. Most other Android apps only do so if their developer allowed it.</p>
        <h2>When you are done</h2>
        <p>Turn off the proxy in the Wi-Fi settings and remove the certificate again.</p>
        <p class="quiet">Certificate fingerprint (SHA-256), to compare with the one shown on the Mac:<br><code>\(fingerprint)</code></p>
        </main></body></html>
        """
    }
}
