import Foundation

/// Immutable JSON that keeps key order, duplicate keys and the exact number text.
package final class JSONNode: Sendable {
    package enum Kind: Sendable { case object, array, string, number, bool, null, range }
    package let key: String?
    package let kind: Kind
    /// Decoded string, or the literal for numbers, booleans and null.
    package let text: String
    package let children: [JSONNode]
    /// Children as shown: long lists are split into ranges so that expanding one stays instant.
    package let shown: [JSONNode]

    static let chunk = 500

    init(key: String?, kind: Kind, text: String = "", children: [JSONNode] = []) {
        self.key = key; self.kind = kind; self.text = text; self.children = children
        if children.count > Self.chunk, kind != .range {
            shown = stride(from: 0, to: children.count, by: Self.chunk).map { start in
                let end = min(start + Self.chunk, children.count)
                return JSONNode(key: "\(start) … \(end - 1)", kind: .range, children: Array(children[start..<end]))
            }
        } else {
            shown = children
        }
    }

    package var isContainer: Bool { kind == .object || kind == .array || kind == .range }

    /// One-line value for the tree.
    package var preview: String {
        switch kind {
        case .object: children.count == 1 ? "1 key" : "\(children.count.formatted()) keys"
        case .array, .range: children.count == 1 ? "1 item" : "\(children.count.formatted()) items"
        case .string: "\"" + text.prefix(400).replacingOccurrences(of: "\n", with: "\\n") + (text.utf8.count > 1600 || text.count > 400 ? "…" : "") + "\""
        case .number, .bool, .null: text
        }
    }

    /// Formatted JSON of this node.
    package func formatted() -> String {
        var out = ""
        write(to: &out, indent: 0)
        return out
    }

    private func write(to out: inout String, indent: Int) {
        switch kind {
        case .string: Self.writeString(text, to: &out)
        case .number, .bool, .null: out += text
        case .object, .array, .range:
            let braces = kind == .object ? ("{", "}") : ("[", "]")
            guard !children.isEmpty else { out += braces.0 + braces.1; return }
            out += braces.0
            for (i, child) in children.enumerated() {
                out += i == 0 ? "\n" : ",\n"
                out += String(repeating: "  ", count: indent + 1)
                if kind == .object { Self.writeString(child.key ?? "", to: &out); out += ": " }
                child.write(to: &out, indent: indent + 1)
            }
            out += "\n" + String(repeating: "  ", count: indent) + braces.1
        }
    }

    private static func writeString(_ text: String, to out: inout String) {
        out += "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 32: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        out += "\""
    }

    /// Nil if it is not strictly valid JSON, or is nested or populated beyond what is safe to show.
    package static func parse(_ data: Data, maxNodes: Int = 1_000_000) -> JSONNode? {
        data.withUnsafeBytes { raw in
            var parser = Parser(bytes: raw.bindMemory(to: UInt8.self), nodesLeft: maxNodes)
            return parser.document()
        }
    }

    private struct Parser {
        let bytes: UnsafeBufferPointer<UInt8>
        var nodesLeft: Int
        var i = 0
        /// Captured input is untrusted: a limit keeps recursion within a small thread stack.
        static let maxDepth = 200

        init(bytes: UnsafeBufferPointer<UInt8>, nodesLeft: Int) { self.bytes = bytes; self.nodesLeft = nodesLeft }

        mutating func document() -> JSONNode? {
            if bytes.count >= 3, bytes[0] == 0xEF, bytes[1] == 0xBB, bytes[2] == 0xBF { i = 3 }
            skipSpace()
            guard let node = value(key: nil, depth: 0) else { return nil }
            skipSpace()
            return i == bytes.count ? node : nil
        }

        private mutating func skipSpace() {
            while i < bytes.count, bytes[i] == 32 || bytes[i] == 10 || bytes[i] == 13 || bytes[i] == 9 { i += 1 }
        }

        private mutating func take(_ byte: UInt8) -> Bool {
            guard i < bytes.count, bytes[i] == byte else { return false }
            i += 1
            return true
        }

        private mutating func value(key: String?, depth: Int) -> JSONNode? {
            nodesLeft -= 1
            guard i < bytes.count, nodesLeft >= 0, depth < Self.maxDepth else { return nil }
            switch bytes[i] {
            case UInt8(ascii: "{"):
                i += 1
                var children: [JSONNode] = []
                skipSpace()
                if take(UInt8(ascii: "}")) { return JSONNode(key: key, kind: .object) }
                while true {
                    skipSpace()
                    guard let name = string() else { return nil }
                    skipSpace()
                    guard take(UInt8(ascii: ":")) else { return nil }
                    skipSpace()
                    guard let child = value(key: name, depth: depth + 1) else { return nil }
                    children.append(child)
                    skipSpace()
                    if take(UInt8(ascii: ",")) { continue }
                    return take(UInt8(ascii: "}")) ? JSONNode(key: key, kind: .object, children: children) : nil
                }
            case UInt8(ascii: "["):
                i += 1
                var children: [JSONNode] = []
                skipSpace()
                if take(UInt8(ascii: "]")) { return JSONNode(key: key, kind: .array) }
                while true {
                    skipSpace()
                    guard let child = value(key: String(children.count), depth: depth + 1) else { return nil }
                    children.append(child)
                    skipSpace()
                    if take(UInt8(ascii: ",")) { continue }
                    return take(UInt8(ascii: "]")) ? JSONNode(key: key, kind: .array, children: children) : nil
                }
            case UInt8(ascii: "\""):
                return string().map { JSONNode(key: key, kind: .string, text: $0) }
            case UInt8(ascii: "t"): return literal("true", .bool, key)
            case UInt8(ascii: "f"): return literal("false", .bool, key)
            case UInt8(ascii: "n"): return literal("null", .null, key)
            default: return number(key)
            }
        }

        private mutating func literal(_ word: StaticString, _ kind: Kind, _ key: String?) -> JSONNode? {
            let count = word.utf8CodeUnitCount
            guard i + count <= bytes.count, memcmp(bytes.baseAddress! + i, word.utf8Start, count) == 0 else { return nil }
            i += count
            return JSONNode(key: key, kind: kind, text: word.description)
        }

        private mutating func digits() -> Bool {
            let start = i
            while i < bytes.count, (48...57).contains(bytes[i]) { i += 1 }
            return i > start
        }

        private mutating func number(_ key: String?) -> JSONNode? {
            let start = i
            _ = take(UInt8(ascii: "-"))
            if !take(UInt8(ascii: "0")) { guard digits() else { return nil } }
            if take(UInt8(ascii: ".")) { guard digits() else { return nil } }
            if take(UInt8(ascii: "e")) || take(UInt8(ascii: "E")) {
                if !take(UInt8(ascii: "+")) { _ = take(UInt8(ascii: "-")) }
                guard digits() else { return nil }
            }
            return JSONNode(key: key, kind: .number, text: String(decoding: bytes[start..<i], as: UTF8.self))
        }

        private mutating func hex4() -> UInt32? {
            guard i + 4 <= bytes.count else { return nil }
            var value: UInt32 = 0
            for _ in 0..<4 {
                guard let digit = Character(UnicodeScalar(bytes[i])).hexDigitValue else { return nil }
                value = value << 4 | UInt32(digit)
                i += 1
            }
            return value
        }

        private mutating func string() -> String? {
            guard take(UInt8(ascii: "\"")) else { return nil }
            let start = i
            while i < bytes.count, bytes[i] != UInt8(ascii: "\""), bytes[i] != UInt8(ascii: "\\"), bytes[i] >= 32 { i += 1 }
            guard i < bytes.count, bytes[i] >= 32 else { return nil }
            if take(UInt8(ascii: "\"")) { return String(decoding: bytes[start..<(i - 1)], as: UTF8.self) }
            var out = Array(bytes[start..<i])
            while i < bytes.count {
                let byte = bytes[i]
                i += 1
                if byte == UInt8(ascii: "\"") { return String(decoding: out, as: UTF8.self) }
                guard byte >= 32 else { return nil }
                guard byte == UInt8(ascii: "\\") else { out.append(byte); continue }
                guard i < bytes.count else { return nil }
                let escape = bytes[i]
                i += 1
                switch escape {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(escape)
                case UInt8(ascii: "b"): out.append(8)
                case UInt8(ascii: "f"): out.append(12)
                case UInt8(ascii: "n"): out.append(10)
                case UInt8(ascii: "r"): out.append(13)
                case UInt8(ascii: "t"): out.append(9)
                case UInt8(ascii: "u"):
                    guard var code = hex4() else { return nil }
                    if (0xD800..<0xDC00).contains(code), i + 1 < bytes.count, bytes[i] == UInt8(ascii: "\\"), bytes[i + 1] == UInt8(ascii: "u") {
                        let before = i
                        i += 2
                        guard let low = hex4() else { return nil }
                        if (0xDC00..<0xE000).contains(low) { code = 0x10000 + (code - 0xD800) << 10 + (low - 0xDC00) } else { i = before }
                    }
                    out.append(contentsOf: String(UnicodeScalar(code) ?? "\u{FFFD}").utf8)
                default: return nil
                }
            }
            return nil
        }
    }
}
