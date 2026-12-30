import Foundation
import NIOCore

/// An answer written by the proxy itself, with an explanation for the person looking at it.
struct ErrorPage {
    var status: Int
    var reason: String
    var title: String
    var message: String

    init(_ status: Int, _ reason: String, _ message: String) {
        self.init(status: status, reason: reason, title: reason, message: message)
    }

    init(status: Int, reason: String, title: String, message: String) {
        self.status = status
        self.reason = reason
        self.title = title
        self.message = message
    }

    init(_ error: UpstreamError) {
        switch error {
        case .loop: self.init(status: 508, reason: "Loop Detected", title: error.title, message: error.reason)
        case .loopbackDenied: self.init(status: 403, reason: "Forbidden", title: error.title, message: error.reason)
        case .timedOut: self.init(status: 504, reason: "Gateway Timeout", title: error.title, message: error.reason)
        default: self.init(status: 502, reason: "Bad Gateway", title: error.title, message: error.reason)
        }
    }

    static let notAProxyRequest = ErrorPage(
        status: 400, reason: "Bad Request", title: "This is a proxy, not a website",
        message: "Set this address as the HTTP proxy of your device, then open http://network.monitor/ to continue.")

    func response(headOnly: Bool) -> ByteBuffer {
        let html = """
        <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">\
        <title>\(Self.escape(title))</title><style>\(Self.style)</style></head><body><main>\
        <h1>\(Self.escape(title))</h1><p>\(Self.escape(message))</p><p class="quiet">Sent by Network Monitor, not by the website.</p>\
        </main></body></html>
        """
        return Self.response(status, reason, type: "text/html; charset=utf-8", body: Array(html.utf8), headOnly: headOnly)
    }

    static func response(_ status: Int, _ reason: String, type: String?, body: [UInt8], extra: [(String, String)] = [],
                         headOnly: Bool = false, close: Bool = true) -> ByteBuffer {
        var fields = HTTPFields()
        if let type { fields.add("Content-Type", type) }
        if status != 204 { fields.add("Content-Length", String(body.count)) }
        fields.add("Cache-Control", "no-store")
        fields.add("X-Content-Type-Options", "nosniff")
        for (name, value) in extra { fields.add(name, value) }
        if close { fields.add("Connection", "close") }
        var buffer = ByteBuffer()
        ResponseHead(status: status, reason: reason, fields: fields).write(to: &buffer)
        if !headOnly { buffer.writeBytes(body) }
        return buffer
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static let style = """
    :root{color-scheme:light dark}body{font:17px/1.5 -apple-system,system-ui,sans-serif;margin:0;padding:24px}\
    main{max-width:560px;margin:0 auto}h1{font-size:26px;line-height:1.25}h2{font-size:20px;margin-top:32px}\
    li{margin:8px 0}.quiet{opacity:.65;font-size:15px}code{font-size:.9em;overflow-wrap:anywhere}\
    a.button{display:block;text-align:center;background:#0a66d8;color:#fff;text-decoration:none;font-weight:600;padding:14px;border-radius:12px;margin:24px 0}
    """
}
