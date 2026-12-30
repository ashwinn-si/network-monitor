import Core
import Foundation
import NIOCore

/// Reads one direction of a WebSocket as it passes by. It never changes or delays the
/// bytes; anything it cannot follow simply ends the observation.
struct WebSocketObserver {
    struct Message { var isText: Bool; var body: Body }
    private static let messageLimit = 64 * 1024 * 1024

    private var buffer = ByteBuffer()
    private var frame: Frame?
    private var message: Pending?
    private var dead = false
    private let inflater: Inflater?
    private let keepsContext: Bool
    private let keep: Int

    private struct Frame { var left: UInt64; var mask: [UInt8]?; var offset = 0; var final: Bool; var isData: Bool }
    private struct Pending { var isText: Bool; var compressed: Bool; var data = Data(); var size = 0; var failed = false }

    /// - Parameters:
    ///   - deflate: permessage-deflate was agreed.
    ///   - keepsContext: the compression window carries over between messages.
    init(deflate: Bool, keepsContext: Bool, keep: Int) {
        inflater = deflate ? Inflater(.raw) : nil
        self.keepsContext = keepsContext
        self.keep = keep
    }

    mutating func push(_ bytes: ByteBuffer) -> [Message] {
        guard !dead else { return [] }
        buffer.discardReadBytes()
        buffer.writeImmutableBuffer(bytes)
        var messages: [Message] = []
        while !dead {
            if frame == nil, !readHeader() { break }
            guard var current = frame else { break }
            let count = Int(min(current.left, UInt64(buffer.readableBytes)))
            if count > 0, var payload = buffer.readBytes(length: count) {
                if let mask = current.mask {
                    for index in payload.indices { payload[index] ^= mask[(current.offset + index) & 3] }
                }
                current.offset = (current.offset + count) & 3
                current.left -= UInt64(count)
                if current.isData { append(payload) }
            }
            frame = current
            guard current.left == 0 else { break }
            frame = nil
            if current.isData, current.final, let done = finish() { messages.append(done) }
        }
        if dead { buffer = ByteBuffer() }
        return messages
    }

    private mutating func readHeader() -> Bool {
        let start = buffer.readerIndex
        guard let first = buffer.getInteger(at: start, as: UInt8.self),
              let second = buffer.getInteger(at: start + 1, as: UInt8.self) else { return false }
        var position = start + 2
        var length = UInt64(second & 0x7F)
        if length == 126 {
            guard let value = buffer.getInteger(at: position, as: UInt16.self) else { return false }
            length = UInt64(value); position += 2
        } else if length == 127 {
            guard let value = buffer.getInteger(at: position, as: UInt64.self) else { return false }
            length = value; position += 8
        }
        var mask: [UInt8]?
        if second & 0x80 != 0 {
            guard let bytes = buffer.getBytes(at: position, length: 4) else { return false }
            mask = bytes; position += 4
        }
        buffer.moveReaderIndex(to: position)

        let opcode = first & 0x0F
        switch opcode {
        case 1, 2:
            guard message == nil else { dead = true; return false }
            message = Pending(isText: opcode == 1, compressed: first & 0x40 != 0)
        case 0:
            guard message != nil else { dead = true; return false }
        case 8, 9, 10: break
        default: dead = true; return false
        }
        frame = Frame(left: length, mask: mask, final: first & 0x80 != 0, isData: opcode < 8)
        return true
    }

    private mutating func append(_ payload: [UInt8]) {
        guard var pending = message else { return }
        message = nil
        if pending.compressed, let inflater {
            if !pending.failed { pending.failed = inflate(payload, inflater, &pending) == .failed }
        } else {
            pending.size += payload.count
            pending.data.append(contentsOf: payload.prefix(max(0, keep - pending.data.count)))
        }
        message = pending
    }

    private func inflate(_ payload: [UInt8], _ inflater: Inflater, _ pending: inout Pending) -> Inflater.Outcome {
        inflater.push(payload) { bytes in
            pending.size += bytes.count
            pending.data.append(contentsOf: bytes.prefix(max(0, keep - pending.data.count)))
            return pending.size < Self.messageLimit
        }
    }

    private mutating func finish() -> Message? {
        guard var pending = message else { return nil }
        message = nil
        if pending.compressed, let inflater {
            if !pending.failed { pending.failed = inflate([0, 0, 0xFF, 0xFF], inflater, &pending) == .failed }
            if !keepsContext { inflater.reset() } else if pending.failed { dead = true }
        }
        let body = Body(data: pending.data, size: pending.size, truncated: pending.failed || pending.size > pending.data.count)
        return Message(isText: pending.isText, body: body)
    }
}

/// What the server agreed to in Sec-WebSocket-Extensions.
struct WebSocketDeflate {
    var enabled = false
    var clientKeepsContext = true
    var serverKeepsContext = true

    init(_ response: HTTPFields) {
        let parts = response.all("Sec-WebSocket-Extensions").joined(separator: ",").lowercased()
            .split(whereSeparator: { $0 == ";" || $0 == "," }).map { $0.trimmed }
        enabled = parts.contains("permessage-deflate")
        clientKeepsContext = !parts.contains("client_no_context_takeover")
        serverKeepsContext = !parts.contains("server_no_context_takeover")
    }
}
