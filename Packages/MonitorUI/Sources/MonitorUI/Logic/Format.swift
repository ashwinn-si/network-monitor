import Core
import Foundation

package enum Format {
    package static func bytes(_ count: Int?) -> String {
        guard let count else { return "–" }
        if count < 1000 { return "\(count) B" }
        var value = Double(count) / 1000
        for unit in ["KB", "MB", "GB"] {
            // Compare the rounded value so 999,960 becomes "1.0 MB", not "1000 KB".
            if value < 999.5 || unit == "GB" {
                return fixed(value, value < 99.95 ? 1 : 0) + " " + unit
            }
            value /= 1000
        }
        return "\(count) B"
    }

    package static func duration(_ seconds: TimeInterval?) -> String {
        guard let seconds, seconds.isFinite else { return "–" }
        let s = max(0, seconds)
        if s < 0.0005 { return "<1 ms" }
        if s < 0.9995 { return "\(Int((s * 1000).rounded())) ms" }
        if s < 59.95 { return fixed(s, s < 9.995 ? 2 : 1) + " s" }
        let whole = Int(s.rounded())
        if whole < 3600 { return "\(whole / 60)m \(whole % 60)s" }
        return "\(whole / 3600)h \(whole % 3600 / 60)m"
    }

    package static func time(_ date: Date) -> String { date.formatted(clock) }
    private static let clock = Date.FormatStyle.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits).second(.twoDigits)

    package static func requests(_ count: Int) -> String { count == 1 ? "1 request" : "\(count.formatted()) requests" }

    private static func fixed(_ value: Double, _ digits: Int) -> String { String(format: "%.\(digits)f", value) }
}

extension ResourceType {
    package var label: String {
        switch self {
        case .json: "JSON"
        case .html: "HTML"
        case .js: "JS"
        case .css: "CSS"
        case .image: "Image"
        case .font: "Font"
        case .media: "Media"
        case .text: "Text"
        case .binary: "Binary"
        case .websocket: "WS"
        case .other: "Other"
        }
    }
}

extension ExchangeSummary {
    /// Short text for the status column.
    package var statusLabel: String {
        switch state {
        case .failed: status.map(String.init) ?? "Failed"
        case .tlsFailed: "TLS"
        case .aborted: status.map(String.init) ?? "Aborted"
        case .pending, .complete: status.map(String.init) ?? (state == .pending ? "…" : "–")
        }
    }

    /// Full sentence-like status for the summary and VoiceOver.
    package var statusDescription: String {
        switch state {
        case .tlsFailed: return "Not decrypted"
        case .failed where status == nil: return "Failed"
        case .aborted where status == nil: return "Aborted"
        case .pending where status == nil: return "Waiting"
        default: break
        }
        guard let status else { return "No status" }
        let text = statusText.flatMap { $0.isEmpty ? nil : $0 } ?? Self.reason(status)
        return text.isEmpty ? "\(status)" : "\(status) \(text)"
    }

    private static func reason(_ status: Int) -> String {
        [200: "OK", 201: "Created", 204: "No Content", 101: "Switching Protocols", 301: "Moved Permanently", 302: "Found",
         304: "Not Modified", 307: "Temporary Redirect", 308: "Permanent Redirect", 400: "Bad Request", 401: "Unauthorized",
         403: "Forbidden", 404: "Not Found", 429: "Too Many Requests", 500: "Internal Server Error", 502: "Bad Gateway",
         503: "Service Unavailable", 504: "Gateway Timeout"][status] ?? ""
    }
}
