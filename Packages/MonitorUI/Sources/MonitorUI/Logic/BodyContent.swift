import Core
import CoreGraphics
import Foundation
import ImageIO

package enum BodyMode: String, CaseIterable, Identifiable, Sendable {
    case tree = "Tree", form = "Form", image = "Preview", text = "Raw", hex = "Hex"
    package var id: Self { self }
}

/// A body prepared for display. Built off the main thread; everything is size-limited,
/// and markup is only ever shown as text.
package struct BodyContent: Sendable {
    package var modes: [BodyMode] = []
    package var json: JSONNode?
    package var fields: [Field] = []
    package var image: CGImage?
    package var imageSize: CGSize = .zero
    package var text = ""
    package var hex = ""
    package var notes: [String] = []
    /// Only about the raw view.
    package var textNote: String?

    static let textLimit = 400_000
    static let hexLimit = 64_000
    static let lineLimit = 2_000
    static let jsonLimit = 32_000_000

    package static func prepare(_ body: Body, contentType: String?) async -> BodyContent {
        await Task.detached(priority: .userInitiated) { make(body, contentType: contentType) }.value
    }

    package static func make(_ body: Body, contentType: String?) -> BodyContent {
        var content = BodyContent()
        let data = body.data
        let mime = (contentType ?? "").split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        if body.truncated {
            content.notes.append("Only the first \(Format.bytes(data.count)) of \(Format.bytes(body.size)) was kept.")
        }
        guard !data.isEmpty else { return content }

        if let text = decode(data, mime: mime, contentType: contentType, truncated: body.truncated) {
            if mime == "application/x-www-form-urlencoded" {
                content.fields = HTTPParsing.urlEncoded(text)
            }
            let first = data.first { $0 > 32 }
            let looksJSON = mime.contains("json") || first == UInt8(ascii: "{") || first == UInt8(ascii: "[")
            if looksJSON, data.count <= jsonLimit {
                content.json = JSONNode.parse(data)
                if content.json == nil, mime.contains("json") {
                    content.notes.append(body.truncated ? "The JSON is incomplete, so it can only be shown as text." : "This is not valid JSON, so it is shown as text.")
                }
            }
            (content.text, content.textNote) = limited(text)
        } else if mime == "multipart/form-data" {
            content.fields = HTTPParsing.multipart(data, contentType: contentType ?? "") ?? []
        } else {
            content.loadImage(data)
        }
        if mime == "multipart/form-data", content.fields.isEmpty {
            content.fields = HTTPParsing.multipart(data, contentType: contentType ?? "") ?? []
        }

        if content.json != nil { content.modes.append(.tree) }
        if !content.fields.isEmpty { content.modes.append(.form) }
        if content.image != nil { content.modes.append(.image) }
        if !content.text.isEmpty { content.modes.append(.text) }
        content.hex = hexDump(data.prefix(hexLimit))
        content.modes.append(.hex)
        return content
    }

    /// Nil when the bytes are not text.
    package static func decode(_ data: Data, mime: String, contentType: String?, truncated: Bool) -> String? {
        if mime.hasPrefix("image/"), !mime.contains("svg") { return nil }
        if ["audio/", "video/", "font/"].contains(where: mime.hasPrefix) { return nil }
        if let text = String(data: data, encoding: .utf8) { return text.utf8.contains(0) ? nil : text }
        if truncated { // The cut may have split a character.
            for drop in 1...3 where data.count > drop {
                if let text = String(data: data.dropLast(drop), encoding: .utf8), !text.utf8.contains(0) { return text }
            }
        }
        if let name = contentType.flatMap({ HTTPParsing.parameter("charset", in: $0) }) {
            let encoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
            if encoding != kCFStringEncodingInvalidId {
                return String(data: data, encoding: String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding)))
            }
        }
        return mime.hasPrefix("text/") || mime.contains("json") || mime.contains("javascript") ? String(decoding: data, as: UTF8.self) : nil
    }

    /// Text layout runs on the main thread, so the amount and the line length are bounded.
    static func limited(_ text: String) -> (String, String?) {
        var out: [UInt8] = []
        out.reserveCapacity(min(text.utf8.count, textLimit) + 1024)
        var line = 0, wrapped = false, cut = false
        for byte in text.utf8 {
            let isStart = byte & 0xC0 != 0x80 // Break only between characters.
            if out.count >= textLimit, isStart { cut = true; break }
            if byte == 10 { line = 0 } else {
                if line >= lineLimit, isStart { out.append(10); line = 0; wrapped = true }
                line += 1
            }
            out.append(byte)
        }
        var note: String?
        if cut { note = "Showing the first \(Format.bytes(textLimit)) of \(Format.bytes(text.utf8.count)). Copy or save the body to get all of it." }
        else if wrapped { note = "Very long lines are broken up here. Copy or save the body to get the original." }
        return (String(decoding: out, as: UTF8.self), note)
    }

    static func hexDump(_ data: Data) -> String {
        let bytes = [UInt8](data)
        let digits = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count * 5)
        for start in stride(from: 0, to: bytes.count, by: 16) {
            if start > 0 { out.append(10) }
            for shift in stride(from: 28, through: 0, by: -4) { out.append(digits[start >> shift & 15]) }
            out.append(32)
            for i in start..<(start + 16) {
                out.append(32)
                if i - start == 8 { out.append(32) }
                if i < bytes.count { out.append(digits[Int(bytes[i] >> 4)]); out.append(digits[Int(bytes[i] & 15)]) } else { out += [32, 32] }
            }
            out += [32, 32]
            for i in start..<min(start + 16, bytes.count) { out.append((32...126).contains(bytes[i]) ? bytes[i] : 46) }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private mutating func loadImage(_ data: Data) {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = info[kCGImagePropertyPixelWidth] as? Int, let height = info[kCGImagePropertyPixelHeight] as? Int
        else { return }
        imageSize = CGSize(width: width, height: height)
        // A tiny file can claim huge dimensions.
        guard width > 0, height > 0, width.multipliedReportingOverflow(by: height).partialValue <= 120_000_000, width < 65_536, height < 65_536 else {
            notes.append("The image is too large to preview (\(width) × \(height)).")
            return
        }
        image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 1600,
        ] as CFDictionary)
    }
}
