import NIOCore

/// Looks at the first bytes a client sends through a tunnel.
enum FirstBytes: Equatable {
    case needMore
    /// `serverName` is nil when the client did not send SNI.
    case tls(serverName: String?)
    case http
    case other

    private static let methods = ["GET ", "POST ", "PUT ", "HEAD ", "DELETE ", "OPTIONS ", "PATCH ", "TRACE ", "CONNECT ",
                                  "PROPFIND ", "PROPPATCH ", "MKCOL ", "COPY ", "MOVE ", "LOCK ", "UNLOCK ", "REPORT ", "SEARCH "]
        .map { Array($0.utf8) }

    static func inspect(_ buffer: ByteBuffer) -> FirstBytes {
        let start = Array(buffer.readableBytesView.prefix(10))
        guard let first = start.first else { return .needMore }
        if first == 0x16 {
            guard start.count >= 3 else { return start.count == 2 && start[1] != 3 ? .other : .needMore }
            return start[1] == 3 ? clientHello(buffer) : .other
        }
        for method in methods {
            if start.count >= method.count ? start.starts(with: method) : method.starts(with: start) {
                return start.count >= method.count ? .http : .needMore
            }
        }
        return .other
    }

    /// The handshake message may be split over several TLS records.
    private static func clientHello(_ buffer: ByteBuffer) -> FirstBytes {
        var records = buffer
        var message = ByteBuffer()
        while true {
            if message.readableBytes >= 4 {
                let header = message.getInteger(at: message.readerIndex, as: UInt32.self)!
                // Not a ClientHello, or an absurd size: let the TLS library report it.
                guard header >> 24 == 1, header & 0xFFFFFF <= 64 * 1024 else { return .tls(serverName: nil) }
                if message.readableBytes >= 4 + Int(header & 0xFFFFFF) {
                    message.moveReaderIndex(forwardBy: 4)
                    return .tls(serverName: message.readSlice(length: Int(header & 0xFFFFFF)).flatMap(serverName))
                }
            }
            guard let type: UInt8 = records.getInteger(at: records.readerIndex) else { return .needMore }
            guard type == 0x16 else { return .tls(serverName: nil) }
            guard let length: UInt16 = records.getInteger(at: records.readerIndex + 3) else { return .needMore }
            guard length > 0, length <= 16 * 1024 + 256 else { return .tls(serverName: nil) }
            guard records.readableBytes >= 5 + Int(length) else { return .needMore }
            records.moveReaderIndex(forwardBy: 5)
            var payload = records.readSlice(length: Int(length))!
            message.writeBuffer(&payload)
        }
    }

    private static func serverName(_ hello: ByteBuffer) -> String? {
        var hello = hello
        guard hello.readSlice(length: 34) != nil, // version, random
              skip(&hello, UInt8.self), skip(&hello, UInt16.self), skip(&hello, UInt8.self), // session, ciphers, compression
              let size: UInt16 = hello.readInteger(), var extensions = hello.readSlice(length: Int(size)) else { return nil }
        while let type: UInt16 = extensions.readInteger(), let length: UInt16 = extensions.readInteger(),
              var data = extensions.readSlice(length: Int(length)) {
            guard type == 0 else { continue }
            guard data.readInteger(as: UInt16.self) != nil, data.readInteger(as: UInt8.self) == 0,
                  let count: UInt16 = data.readInteger(), let bytes = data.readBytes(length: Int(count)) else { return nil }
            return HostName.normalize(WireText.decode(bytes)).flatMap { HostName.isIP($0) ? nil : $0 }
        }
        return nil
    }

    private static func skip<T: FixedWidthInteger>(_ buffer: inout ByteBuffer, _: T.Type) -> Bool {
        guard let length: T = buffer.readInteger() else { return false }
        return buffer.readSlice(length: Int(length)) != nil
    }
}
