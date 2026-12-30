import Core
import Foundation
import NIOCore

/// The part of a body that is kept, as it was on the wire.
struct CapturedBody {
    var data = Data()
    var size = 0
    var truncated: Bool { size > data.count }

    /// Returns how many bytes were kept.
    mutating func append(_ buffer: ByteBuffer, limit: Int) -> Int {
        size += buffer.readableBytes
        let count = min(buffer.readableBytes, max(0, limit - data.count))
        if count > 0 { data.append(contentsOf: buffer.readableBytesView.prefix(count)) }
        return count
    }

    func body(encodings: [String], keep: Int) -> Body? {
        guard size > 0 else { return nil }
        if !encodings.isEmpty, let decoded = BodyDecoder.decode(data, encodings: encodings, cut: truncated, keep: keep) {
            return Body(data: decoded.data, size: decoded.size, truncated: decoded.truncated)
        }
        return Body(data: data, size: size, truncated: truncated)
    }
}

/// Everything known about one exchange. A class so that appending never copies bodies.
final class ExchangeRecord {
    var detail: ExchangeDetail
    var request = CapturedBody()
    var response = CapturedBody()
    var requestEncodings: [String] = []
    var responseEncodings: [String] = []
    /// Approximate memory held, for the budget.
    var cost = 0
    var messageBytes = 0
    /// Failed TLS handshakes folded into this row.
    var attempts = 1
    /// A TLS failure guessed from the client hanging up; it never said that it was one.
    var isGuess = false

    init(_ summary: ExchangeSummary) { detail = ExchangeDetail(summary: summary) }

    func setRequestHeaders(_ fields: HTTPFields) {
        cost -= Self.cost(detail.requestHeaders)
        detail.requestHeaders = fields.display
        cost += Self.cost(detail.requestHeaders)
        requestEncodings = fields.tokens("Content-Encoding")
        detail.summary.sentCookies = CookiePairs.parse(fields).count
    }

    func setResponseHeaders(_ fields: HTTPFields) {
        cost -= Self.cost(detail.responseHeaders)
        detail.responseHeaders = fields.display
        cost += Self.cost(detail.responseHeaders)
        responseEncodings = fields.tokens("Content-Encoding")
        detail.summary.setCookies = fields.all("Set-Cookie").count
        let mime = fields.first("Content-Type")?.prefix { $0 != ";" && $0 != "," }.trimmed.lowercased()
        detail.summary.mime = mime?.isEmpty == false ? mime : nil
        if detail.summary.type != .websocket {
            detail.summary.type = .from(mime: detail.summary.mime, path: detail.summary.path)
        }
    }

    private static func cost(_ headers: [Header]) -> Int {
        headers.reduce(0) { $0 + $1.name.utf8.count + $1.value.utf8.count + 64 }
    }
}

struct CaptureLimits: Sendable {
    var body = 5 * 1024 * 1024
    var total = 300 * 1024 * 1024
    var messages = 5_000
    /// WebSocket messages of one exchange; the oldest go first.
    var messageBytes = 20 * 1024 * 1024
}
