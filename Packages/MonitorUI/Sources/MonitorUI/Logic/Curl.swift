import Core
import Foundation

/// Builds a command that can be pasted into zsh or bash. Everything captured is untrusted,
/// so every value is quoted and nothing can start another command or read a local file.
package enum Curl {
    package static func command(_ detail: ExchangeDetail) -> String {
        let s = detail.summary
        var url = s.url
        if url.hasPrefix("ws") { url = "http" + url.dropFirst(2) }
        var parts = ["curl --globoff --url \(quote(url))"]
        let body = detail.requestBody.flatMap { $0.data.isEmpty ? nil : $0 }
        if s.method == "HEAD" {
            parts.append("--head")
        } else if s.method != (body == nil ? "GET" : "POST") {
            parts.append("--request \(quote(s.method))")
        }
        var compressed = false
        for header in detail.requestHeaders {
            switch header.name.lowercased() {
            case "content-length", "transfer-encoding", "connection", "proxy-connection": continue
            case "content-encoding" where body != nil: continue // The captured body is already decompressed.
            case "accept-encoding": compressed = true; continue
            case "host" where header.value == s.host: continue
            default: break
            }
            // A name such as "@file" would make curl read a file.
            guard !header.name.isEmpty, header.name.utf8.allSatisfy(isToken) else { continue }
            let value = String(String.UnicodeScalarView(header.value.unicodeScalars.filter { $0.value != 13 && $0.value != 10 && $0.value != 0 }))
            parts.append("--header " + quote(value.isEmpty ? "\(header.name);" : "\(header.name): \(value)"))
        }
        if compressed { parts.append("--compressed") }
        guard let body else { return parts.joined(separator: " \\\n  ") }
        if let text = String(data: body.data, encoding: .utf8), !text.unicodeScalars.contains("\0") {
            parts.append("--data-raw \(quote(text))") // Unlike --data, never treats "@…" as a file.
            return parts.joined(separator: " \\\n  ")
        }
        parts.append("--data-binary @-")
        return "printf %s \(quote(body.data.base64EncodedString())) | base64 --decode | " + parts.joined(separator: " \\\n  ")
    }

    /// Single quotes, or $'…' when there are control characters that a terminal would act on.
    package static func quote(_ text: String) -> String {
        let hasControl = text.unicodeScalars.contains { ($0.value < 32 && $0.value != 10) || (127...159).contains($0.value) }
        guard hasControl else { return "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        var out = "$'"
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 92: out += "\\\\"
            case 39: out += "\\'"
            case 10: out += "\\n"
            case 13: out += "\\r"
            case 9: out += "\\t"
            // Always three octal digits, so a following digit is not swallowed.
            case 0..<32, 127...159:
                for byte in String(scalar).utf8 { out += String(format: "\\%03o", byte) }
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "'"
    }

    private static func isToken(_ byte: UInt8) -> Bool {
        switch byte {
        case 48...57, 65...90, 97...122: true
        default: "!#$%&'*+-.^_`|~".utf8.contains(byte)
        }
    }
}
