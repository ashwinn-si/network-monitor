import Core
import Foundation

package struct Field: Identifiable, Hashable, Sendable {
    package var id: Int
    package var name: String
    package var value: String
}

package struct SetCookie: Identifiable, Hashable, Sendable {
    package var id: Int
    package var name: String
    package var value: String
    package var attributes: [String]
}

package enum HTTPParsing {
    package static func fields(_ headers: [Header]) -> [Field] {
        headers.enumerated().map { Field(id: $0.offset, name: $0.element.name, value: $0.element.value) }
    }

    package static func value(_ name: String, in headers: [Header]) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    /// Query parameters, decoded for reading.
    package static func query(_ path: String) -> [Field] {
        guard let mark = path.firstIndex(of: "?") else { return [] }
        return urlEncoded(String(path[path.index(after: mark)...].prefix { $0 != "#" }))
    }

    package static func urlEncoded(_ text: String, limit: Int = 1000) -> [Field] {
        text.split(separator: "&", omittingEmptySubsequences: true).prefix(limit).enumerated().map { i, pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return Field(id: i, name: decode(parts[0]), value: parts.count > 1 ? decode(parts[1]) : "")
        }
    }

    private static func decode(_ text: Substring) -> String {
        let spaced = text.replacingOccurrences(of: "+", with: " ")
        return spaced.removingPercentEncoding ?? spaced
    }

    package static func requestCookies(_ headers: [Header]) -> [Field] {
        headers.filter { $0.name.caseInsensitiveCompare("cookie") == .orderedSame }
            .flatMap { $0.value.split(separator: ";") }
            .enumerated().map { i, pair in
                let (name, value) = split(pair)
                return Field(id: i, name: name, value: value)
            }
    }

    package static func responseCookies(_ headers: [Header]) -> [SetCookie] {
        headers.filter { $0.name.caseInsensitiveCompare("set-cookie") == .orderedSame }.enumerated().map { i, header in
            let parts = header.value.split(separator: ";", omittingEmptySubsequences: false)
            let (name, value) = split(parts.first ?? "")
            return SetCookie(id: i, name: name, value: value,
                             attributes: parts.dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        }
    }

    private static func split(_ pair: Substring) -> (String, String) {
        let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let name = parts.first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        return parts.count > 1 ? (name, parts[1].trimmingCharacters(in: .whitespaces)) : ("", name)
    }

    /// Field names and text values of multipart/form-data; files are described, not shown.
    package static func multipart(_ data: Data, contentType: String, limit: Int = 200) -> [Field]? {
        guard let boundary = parameter("boundary", in: contentType), !boundary.isEmpty else { return nil }
        let marker = Data("--\(boundary)".utf8), blank = Data("\r\n\r\n".utf8)
        var fields: [Field] = []
        var position = data.startIndex
        while fields.count < limit, let start = data.range(of: marker, in: position..<data.endIndex) {
            let next = data.range(of: marker, in: start.upperBound..<data.endIndex)
            let part = data[start.upperBound..<(next?.lowerBound ?? data.endIndex)]
            position = next?.lowerBound ?? data.endIndex
            guard let gap = part.range(of: blank) else { if next == nil { break }; continue }
            let head = String(decoding: part[part.startIndex..<gap.lowerBound], as: UTF8.self)
            guard let line = head.split(whereSeparator: \.isNewline).first(where: { $0.lowercased().hasPrefix("content-disposition") }),
                  let name = parameter("name", in: String(line)) else { continue }
            var content = part[gap.upperBound...]
            if content.suffix(2) == Data("\r\n".utf8) { content = content.dropLast(2) }
            let value: String
            if let file = parameter("filename", in: String(line)) {
                value = "\(file) (\(Format.bytes(content.count)))"
            } else {
                value = String(decoding: content.prefix(10_000), as: UTF8.self) + (content.count > 10_000 ? "…" : "")
            }
            fields.append(Field(id: fields.count, name: name, value: value))
        }
        return fields.isEmpty ? nil : fields
    }

    package static func parameter(_ name: String, in header: String) -> String? {
        for part in header.split(separator: ";").dropFirst() {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, pair[0].trimmingCharacters(in: .whitespaces).lowercased() == name else { continue }
            return pair[1].trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        }
        return nil
    }
}
