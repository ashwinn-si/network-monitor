import NIOCore

enum HTTPParseError: Error, Equatable {
    case malformed(String)
    case headTooLarge
    case unsupportedVersion
    /// The peer speaks HTTP/2 without having negotiated it.
    case http2
    case truncated
}

/// Incremental HTTP/1.x parser. Feed bytes, then call `next()` until it returns nil.
/// Requests are parsed strictly (anything ambiguous is refused); responses tolerantly, like browsers do.
struct HTTPParser {
    enum Event: Equatable {
        case request(RequestHead, BodyFraming)
        case response(ResponseHead, BodyFraming)
        case body(ByteBuffer)
        case end(HTTPFields)
    }
    enum Role { case request, response }
    private enum State { case head, length(Int), chunkSize, chunkData(Int), chunkEnd, trailers, untilClose, end, stopped }

    static let maxHead = 256 * 1024
    private static let maxChunkLine = 16 * 1024

    let role: Role
    /// For responses: the request's method, because HEAD responses have no body.
    var requestMethod = ""
    private var state = State.head
    private var buffer = ByteBuffer()
    /// Bytes already searched for a line end, so slow senders do not cost quadratic time.
    private var scanned = 0

    init(_ role: Role, requestMethod: String = "") {
        self.role = role
        self.requestMethod = requestMethod
    }

    var bufferedBytes: Int { buffer.readableBytes }
    /// Between messages, with nothing received for the next one.
    var isIdle: Bool { if case .head = state { return buffer.readableBytes == 0 } else { return false } }

    mutating func feed(_ bytes: ByteBuffer) {
        if buffer.readableBytes == 0 {
            buffer = bytes
        } else {
            buffer.discardReadBytes()
            buffer.writeImmutableBuffer(bytes)
        }
    }

    /// Hands over everything unread and stops parsing (after an upgrade or CONNECT).
    mutating func takeRemaining() -> ByteBuffer {
        defer { buffer = ByteBuffer(); state = .stopped; scanned = 0 }
        return buffer
    }

    /// The peer closed. Returns the final event for close-delimited bodies.
    mutating func finish() throws -> Event? {
        switch state {
        case .untilClose:
            state = .head
            return .end(HTTPFields())
        case .head where buffer.readableBytes == 0, .stopped:
            return nil
        default:
            throw HTTPParseError.truncated
        }
    }

    mutating func next() throws -> Event? {
        while true {
            switch state {
            case .stopped:
                return nil
            case .head:
                return try parseHead()
            case .end:
                state = .head
                return .end(HTTPFields())
            case .untilClose:
                return takeBody(limit: .max).map(Event.body)
            case .length(let left):
                guard let slice = takeBody(limit: left) else { return nil }
                state = slice.readableBytes == left ? .end : .length(left - slice.readableBytes)
                return .body(slice)
            case .chunkSize:
                guard let line = try takeLine(max: Self.maxChunkLine) else { return nil }
                let size = try Self.chunkSize(line)
                state = size == 0 ? .trailers : .chunkData(size)
            case .chunkData(let left):
                guard let slice = takeBody(limit: left) else { return nil }
                state = slice.readableBytes == left ? .chunkEnd : .chunkData(left - slice.readableBytes)
                return .body(slice)
            case .chunkEnd:
                guard let line = try takeLine(max: 2) else { return nil }
                guard line.isEmpty else { throw HTTPParseError.malformed("chunk is longer than its size") }
                state = .chunkSize
            case .trailers:
                guard let block = try takeBlock() else { return nil }
                state = .head
                return .end(try fields(from: block[...]))
            }
        }
    }

    // MARK: Heads

    private mutating func parseHead() throws -> Event? {
        // Stray line ends between messages are allowed.
        while let byte = buffer.getInteger(at: buffer.readerIndex, as: UInt8.self), byte == 13 || byte == 10, scanned == 0 {
            buffer.moveReaderIndex(forwardBy: 1)
        }
        guard let lines = try takeBlock() else { return nil }
        guard let first = lines.first else { throw HTTPParseError.malformed("empty head") }
        return role == .request ? try request(first, lines.dropFirst()) : try response(first, lines.dropFirst())
    }

    private mutating func request(_ line: [UInt8], _ rest: ArraySlice<[UInt8]>) throws -> Event {
        let parts = line.split(separator: 0x20, omittingEmptySubsequences: false)
        guard parts.count == 3, !parts[1].isEmpty else { throw HTTPParseError.malformed("request line") }
        guard Self.isToken(parts[0]) else { throw HTTPParseError.malformed("method") }
        guard parts[1].allSatisfy({ $0 > 0x20 && $0 != 0x7F }) else { throw HTTPParseError.malformed("request target") }
        let version = WireText.decode(parts[2])
        if version == "HTTP/2.0" { throw HTTPParseError.http2 }
        guard version.hasPrefix("HTTP/") else { throw HTTPParseError.malformed("request line") }
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else { throw HTTPParseError.unsupportedVersion }

        var head = RequestHead(method: WireText.decode(parts[0]), target: WireText.decode(parts[1]),
                               minorVersion: version == "HTTP/1.1" ? 1 : 0)
        head.fields = try fields(from: rest)
        let framing: BodyFraming
        let codings = head.fields.tokens("Transfer-Encoding")
        if head.fields.contains("Transfer-Encoding") {
            guard codings.last == "chunked", codings.filter({ $0 == "chunked" }).count == 1 else {
                throw HTTPParseError.malformed("Transfer-Encoding")
            }
            framing = .chunked
        } else if let length = try contentLength(head.fields) {
            framing = length == 0 ? .none : .length(length)
        } else {
            framing = .none
        }
        start(framing)
        return .request(head, framing)
    }

    private mutating func response(_ line: [UInt8], _ rest: ArraySlice<[UInt8]>) throws -> Event {
        let parts = line.split(separator: 0x20, maxSplits: 2, omittingEmptySubsequences: false)
        let version = WireText.decode(parts[0])
        guard version.hasPrefix("HTTP/1."), parts.count >= 2, parts[1].count == 3,
              let status = Int(WireText.decode(parts[1])), status >= 100 else {
            throw HTTPParseError.malformed("status line")
        }
        var head = ResponseHead(status: status, reason: parts.count > 2 ? WireText.decode(parts[2]) : "",
                                minorVersion: version == "HTTP/1.0" ? 0 : 1)
        head.fields = try fields(from: rest)

        if status == 101 {
            state = .stopped
            return .response(head, .none)
        }
        if status < 200 {
            state = .head
            return .response(head, .none)
        }
        let framing: BodyFraming
        if requestMethod == "HEAD" || status == 204 || status == 304 {
            framing = .none
        } else if head.fields.contains("Transfer-Encoding") {
            framing = head.fields.tokens("Transfer-Encoding").last == "chunked" ? .chunked : .untilClose
        } else if let length = try contentLength(head.fields) {
            framing = length == 0 ? .none : .length(length)
        } else {
            framing = .untilClose
        }
        start(framing)
        return .response(head, framing)
    }

    private mutating func start(_ framing: BodyFraming) {
        switch framing {
        case .none: state = .end
        case .length(let count): state = .length(count)
        case .chunked: state = .chunkSize
        case .untilClose: state = .untilClose
        }
    }

    private func contentLength(_ fields: HTTPFields) throws -> Int? {
        guard fields.contains("Content-Length") else { return nil }
        let values = Set(fields.tokens("Content-Length"))
        guard values.count == 1, let text = values.first, text.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let length = Int(text) else {
            throw HTTPParseError.malformed("Content-Length")
        }
        return length
    }

    private func fields(from lines: ArraySlice<[UInt8]>) throws -> HTTPFields {
        var result = HTTPFields()
        let strict = role == .request
        for line in lines {
            if line.contains(0) { throw HTTPParseError.malformed("NUL in header") }
            if strict, line.contains(13) { throw HTTPParseError.malformed("line end in header") }
            if let first = line.first, first == 0x20 || first == 0x09 {
                // Obsolete line folding.
                guard !result.list.isEmpty else {
                    if strict { throw HTTPParseError.malformed("header") } else { continue }
                }
                result.list[result.list.count - 1].value += " " + WireText.decode(Self.trim(line[...]))
                continue
            }
            guard let colon = line.firstIndex(of: 0x3A) else {
                if strict { throw HTTPParseError.malformed("header without a colon") } else { continue }
            }
            var name = line[..<colon]
            if !strict { name = Self.trim(name) }
            guard Self.isToken(name) else {
                if strict { throw HTTPParseError.malformed("header name") } else { continue }
            }
            var value = Array(Self.trim(line[(colon + 1)...]))
            if value.contains(13) { value = value.map { $0 == 13 ? 0x20 : $0 } }
            result.add(WireText.decode(name), WireText.decode(value))
        }
        return result
    }

    // MARK: Bytes

    private mutating func takeBody(limit: Int) -> ByteBuffer? {
        let count = min(limit, buffer.readableBytes)
        return count == 0 ? nil : buffer.readSlice(length: count)
    }

    /// A line without its line end.
    private mutating func takeLine(max: Int) throws -> [UInt8]? {
        let view = buffer.readableBytesView
        guard let end = view.dropFirst(scanned).firstIndex(of: 10) else {
            scanned = view.count
            if scanned > max { throw HTTPParseError.malformed("line too long") }
            return nil
        }
        let length = end - view.startIndex
        scanned = 0
        guard length <= max else { throw HTTPParseError.malformed("line too long") }
        var line = buffer.readBytes(length: length + 1)!
        line.removeLast()
        if line.last == 13 { line.removeLast() }
        return line
    }

    /// Lines up to and including an empty line, which is dropped.
    private mutating func takeBlock() throws -> [[UInt8]]? {
        let view = buffer.readableBytesView
        var index = view.startIndex + scanned
        var end: Int?
        while let lineEnd = view[index...].firstIndex(of: 10) {
            // An empty line is a line end right after another one, or at the very start (trailers).
            var previous = lineEnd - 1
            if previous >= view.startIndex, view[previous] == 13 { previous -= 1 }
            if previous < view.startIndex || view[previous] == 10 { end = lineEnd; break }
            index = lineEnd + 1
        }
        guard let end else {
            if view.count > Self.maxHead { throw HTTPParseError.headTooLarge }
            // Resume at the unfinished line; its line end decides.
            scanned = index - view.startIndex
            // Remember long unfinished lines without rescanning them.
            if view.count - scanned > 4096 { scanned = view.count - 2 }
            return nil
        }
        let length = end - view.startIndex + 1
        scanned = 0
        guard length <= Self.maxHead else { throw HTTPParseError.headTooLarge }
        let bytes = buffer.readBytes(length: length)!
        var lines: [[UInt8]] = []
        for part in bytes.split(separator: 10, omittingEmptySubsequences: false) {
            let line = part.last == 13 ? part.dropLast() : part
            if line.isEmpty { break }
            lines.append(Array(line))
        }
        return lines
    }

    private static func chunkSize(_ line: [UInt8]) throws -> Int {
        let digits = trim(line.prefix { $0 != 0x3B })
        guard !digits.isEmpty, digits.count <= 15 || digits.allSatisfy({ $0 == 48 }) else { throw HTTPParseError.malformed("chunk size") }
        var size = 0
        for digit in digits.suffix(15) {
            let value: UInt8
            switch digit {
            case 48...57: value = digit - 48
            case 65...70: value = digit - 55
            case 97...102: value = digit - 87
            default: throw HTTPParseError.malformed("chunk size")
            }
            size = size << 4 | Int(value)
        }
        return size
    }

    private static func trim(_ bytes: ArraySlice<UInt8>) -> ArraySlice<UInt8> {
        var slice = bytes
        while let first = slice.first, first == 0x20 || first == 0x09 { slice.removeFirst() }
        while let last = slice.last, last == 0x20 || last == 0x09 || last == 13 { slice.removeLast() }
        return slice
    }

    private static func isToken(_ bytes: ArraySlice<UInt8>) -> Bool {
        !bytes.isEmpty && bytes.allSatisfy { byte in
            switch byte {
            case 48...57, 65...90, 97...122: true
            case 33, 35, 36, 37, 38, 39, 42, 43, 45, 46, 94, 95, 96, 124, 126: true
            default: false
            }
        }
    }
}
