import Core
import Foundation
import NIOCore

/// Header text is kept as "wire strings": every byte becomes the Unicode scalar of the same
/// value. That is lossless for any byte, so what we forward is exactly what we received.
enum WireText {
    static func decode(_ bytes: some Collection<UInt8>) -> String {
        if bytes.allSatisfy({ $0 < 0x80 }) { return String(decoding: bytes, as: UTF8.self) }
        var scalars = String.UnicodeScalarView()
        for byte in bytes { scalars.append(Unicode.Scalar(byte)) }
        return String(scalars)
    }

    static func write(_ text: String, to buffer: inout ByteBuffer) {
        if text.utf8.allSatisfy({ $0 < 0x80 }) {
            buffer.writeString(text)
        } else {
            buffer.writeBytes(bytes(text))
        }
    }

    static func bytes(_ text: String) -> [UInt8] {
        text.unicodeScalars.map { UInt8(exactly: $0.value) ?? UInt8(ascii: "?") }
    }

    /// For people: UTF-8 when it is valid, otherwise Latin-1.
    static func display(_ text: String) -> String {
        if text.utf8.allSatisfy({ $0 < 0x80 }) { return text }
        return String(validating: bytes(text), as: UTF8.self) ?? text
    }

    /// Text typed by a person, to be sent as UTF-8.
    static func fromDisplay(_ text: String) -> String { decode(Array(text.utf8)) }
}

/// Ordered header list that keeps case and duplicates.
struct HTTPFields: Equatable, Sendable {
    struct Field: Equatable, Sendable {
        var name: String
        var value: String
        func isNamed(_ other: String) -> Bool { name.utf8.count == other.utf8.count && name.lowercased() == other.lowercased() }
    }
    var list: [Field] = []

    init() {}
    init(_ pairs: [(String, String)]) { list = pairs.map { Field(name: $0.0, value: $0.1) } }

    mutating func add(_ name: String, _ value: String) { list.append(Field(name: name, value: value)) }
    mutating func remove(_ name: String) { list.removeAll { $0.isNamed(name) } }
    func contains(_ name: String) -> Bool { list.contains { $0.isNamed(name) } }
    func first(_ name: String) -> String? { list.first { $0.isNamed(name) }?.value }
    func all(_ name: String) -> [String] { list.filter { $0.isNamed(name) }.map(\.value) }

    /// Replaces the first occurrence in place and drops the rest; adds it when missing.
    mutating func set(_ name: String, _ value: String) {
        guard let index = list.firstIndex(where: { $0.isNamed(name) }) else { return add(name, value) }
        list[index].value = value
        var position = -1
        list.removeAll { position += 1; return position > index && $0.isNamed(name) }
    }

    /// Lowercased elements of a comma-separated list header.
    func tokens(_ name: String) -> [String] {
        all(name).flatMap { $0.split(separator: ",") }
            .map { $0.trimmed.lowercased() }.filter { !$0.isEmpty }
    }

    var display: [Header] { list.map { Header(WireText.display($0.name), WireText.display($0.value)) } }

    func write(to buffer: inout ByteBuffer) {
        for field in list {
            WireText.write(field.name, to: &buffer)
            buffer.writeStaticString(": ")
            WireText.write(field.value, to: &buffer)
            buffer.writeStaticString("\r\n")
        }
    }
}

struct RequestHead: Equatable, Sendable {
    var method: String
    var target: String
    var minorVersion = 1
    var fields = HTTPFields()

    func write(to buffer: inout ByteBuffer) {
        WireText.write(method, to: &buffer)
        buffer.writeStaticString(" ")
        WireText.write(target, to: &buffer)
        buffer.writeStaticString(" HTTP/1.1\r\n")
        fields.write(to: &buffer)
        buffer.writeStaticString("\r\n")
    }

    var wantsClose: Bool {
        let tokens = fields.tokens("Connection") + fields.tokens("Proxy-Connection")
        return tokens.contains("close") || (minorVersion == 0 && !tokens.contains("keep-alive"))
    }

    /// The protocol to switch to. h2c is not offered: we only speak HTTP/1.1.
    var upgrade: String? {
        guard minorVersion == 1, fields.tokens("Connection").contains("upgrade"),
              let name = fields.tokens("Upgrade").first, name != "h2c", name != "h2" else { return nil }
        return name
    }
}

struct ResponseHead: Equatable, Sendable {
    var status: Int
    var reason: String
    var minorVersion = 1
    var fields = HTTPFields()

    func write(to buffer: inout ByteBuffer) {
        buffer.writeString("HTTP/1.1 \(status) ")
        WireText.write(reason, to: &buffer)
        buffer.writeStaticString("\r\n")
        fields.write(to: &buffer)
        buffer.writeStaticString("\r\n")
    }

    var wantsClose: Bool {
        let tokens = fields.tokens("Connection")
        return tokens.contains("close") || (minorVersion == 0 && !tokens.contains("keep-alive"))
    }
}

enum BodyFraming: Equatable, Sendable { case none, length(Int), chunked, untilClose }

enum HopByHop {
    /// Removes connection-level headers (RFC 9110 7.6.1). `Connection` itself is kept in place
    /// with only the options that also hold on our side.
    static func clean(_ fields: inout HTTPFields, upgrade: Bool, framing: BodyFraming) {
        let options = fields.tokens("Connection")
        // Naming end-to-end headers in Connection must not let a client strip them.
        let protected: Set<String> = ["host", "content-length", "transfer-encoding", "cookie", "set-cookie", "connection", "upgrade"]
        var drop = Set(options).subtracting(protected).subtracting(["close", "keep-alive"])
        drop.formUnion(["proxy-connection", "keep-alive", "te", "proxy-authorization"])
        if !upgrade { drop.insert("upgrade") }
        if framing == .chunked { drop.insert("content-length") }
        fields.list.removeAll { drop.contains($0.name.lowercased()) }

        let kept = options.filter { $0 == "close" || $0 == "keep-alive" || (upgrade && $0 == "upgrade") }
        guard fields.contains("Connection") else { return }
        if kept.isEmpty {
            fields.remove("Connection")
        } else if kept.count != options.count {
            fields.set("Connection", kept.map { $0 == "upgrade" ? "Upgrade" : $0 }.joined(separator: ", "))
        }
    }
}

enum ChunkWriter {
    static func write(_ body: ByteBuffer, to buffer: inout ByteBuffer) {
        guard body.readableBytes > 0 else { return }
        buffer.writeString(String(body.readableBytes, radix: 16))
        buffer.writeStaticString("\r\n")
        buffer.writeImmutableBuffer(body)
        buffer.writeStaticString("\r\n")
    }

    static func writeEnd(trailers: HTTPFields, to buffer: inout ByteBuffer) {
        buffer.writeStaticString("0\r\n")
        trailers.write(to: &buffer)
        buffer.writeStaticString("\r\n")
    }
}

extension StringProtocol {
    /// Without spaces and tabs at the ends. Foundation's `.whitespaces` also removes U+00A0,
    /// which in wire text is part of UTF-8 sequences.
    var trimmed: String {
        var view = Substring(self)
        while let first = view.utf8.first, first == 0x20 || first == 0x09 { view.removeFirst() }
        while let last = view.unicodeScalars.last, last == " " || last == "\t" { view.removeLast() }
        return String(view)
    }
}
