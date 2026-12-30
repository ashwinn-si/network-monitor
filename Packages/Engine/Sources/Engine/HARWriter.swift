import Core
import Foundation

/// HTTP Archive 1.2 (http://www.softwareishard.com/blog/har-12-spec/).
enum HARWriter {
    /// Entries are encoded one by one, so only one body is held in extra copies at a time.
    static func write(_ ids: some Sequence<UUID>, detail: (UUID) -> ExchangeDetail?) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        var output = Data(#"{"log":{"version":"1.2","creator":{"name":"Network Monitor","version":"1.0"},"entries":["#.utf8)
        var first = true
        for id in ids {
            guard let detail = detail(id) else { continue }
            if !first { output.append(UInt8(ascii: ",")) }
            first = false
            output.append(try autoreleasepool { try encoder.encode(Entry(detail)) })
        }
        output.append(Data("]}}".utf8))
        return output
    }

    private struct Pair: Encodable { var name: String; var value: String }

    private struct Cookie: Encodable {
        var name: String
        var value: String
        var path: String?
        var domain: String?
        var expires: String?
        var httpOnly: Bool?
        var secure: Bool?
    }

    private struct PostData: Encodable {
        var mimeType: String
        var params: [Pair]
        var text: String
        var comment: String?
        /// Not in the specification, but what Chrome does for binary bodies.
        var _encoding: String?
    }

    private struct Request: Encodable {
        var method: String
        var url: String
        var httpVersion: String
        var cookies: [Cookie]
        var headers: [Pair]
        var queryString: [Pair]
        var postData: PostData?
        var headersSize = -1
        var bodySize: Int
    }

    private struct Content: Encodable {
        var size: Int
        var mimeType: String
        var text: String?
        var encoding: String?
        var comment: String?
    }

    private struct Response: Encodable {
        var status: Int
        var statusText: String
        var httpVersion: String
        var cookies: [Cookie]
        var headers: [Pair]
        var content: Content
        var redirectURL: String
        var headersSize = -1
        var bodySize: Int
    }

    private struct Timings: Encodable { var send: Double; var wait: Double; var receive: Double }
    private struct Empty: Encodable {}

    private struct Message: Encodable { var type: String; var time: Double; var opcode: Int; var data: String }

    private struct Entry: Encodable {
        var startedDateTime: String
        var time: Double
        var request: Request
        var response: Response
        var cache = Empty()
        var timings: Timings
        var comment: String?
        var _webSocketMessages: [Message]?
        var _error: String?

        init(_ detail: ExchangeDetail) {
            let summary = detail.summary
            startedDateTime = summary.startedAt.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            let total = max(0, summary.duration ?? 0) * 1000
            let sent = min(total, max(0, detail.requestSent ?? 0) * 1000)
            let first = min(total, max(sent, (detail.firstByte ?? 0) * 1000))
            timings = Timings(send: sent, wait: first - sent, receive: total - first)
            time = timings.send + timings.wait + timings.receive
            request = HARWriter.request(detail)
            response = HARWriter.response(detail)
            comment = "Source: \(summary.source.name)"
            _error = summary.error
            if !detail.messages.isEmpty {
                _webSocketMessages = detail.messages.map { message in
                    Message(type: message.direction == .sent ? "send" : "receive", time: message.at.timeIntervalSince1970,
                            opcode: message.isText ? 1 : 2,
                            data: message.isText ? String(decoding: message.body.data, as: UTF8.self) : message.body.data.base64EncodedString())
                }
            }
        }
    }

    private static func pairs(_ headers: [Header]) -> [Pair] { headers.map { Pair(name: $0.name, value: $0.value) } }

    private static func values(_ headers: [Header], _ name: String) -> [String] {
        headers.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(\.value)
    }

    private static func request(_ detail: ExchangeDetail) -> Request {
        let summary = detail.summary
        var fields = HTTPFields()
        for value in values(detail.requestHeaders, "Cookie") { fields.add("Cookie", value) }
        let query = summary.path.split(separator: "?", maxSplits: 1).dropFirst().first ?? ""
        return Request(
            method: summary.method, url: summary.url, httpVersion: detail.httpVersion ?? "HTTP/1.1",
            cookies: CookiePairs.parse(fields).map { Cookie(name: $0.name, value: $0.value) },
            headers: pairs(detail.requestHeaders), queryString: form(query),
            postData: detail.requestBody.map { body in
                let mime = values(detail.requestHeaders, "Content-Type").first ?? ""
                let text = String(validating: body.data, as: UTF8.self)
                let isForm = mime.lowercased().hasPrefix("application/x-www-form-urlencoded")
                return PostData(mimeType: mime, params: isForm ? form(Substring(text ?? "")) : [],
                                text: text ?? body.data.base64EncodedString(), comment: note(body), _encoding: text == nil ? "base64" : nil)
            },
            bodySize: summary.requestSize)
    }

    private static func response(_ detail: ExchangeDetail) -> Response {
        let summary = detail.summary, body = detail.responseBody
        let text = body.flatMap { String(validating: $0.data, as: UTF8.self) }
        return Response(
            status: summary.status ?? 0, statusText: summary.statusText ?? "", httpVersion: detail.httpVersion ?? "HTTP/1.1",
            cookies: values(detail.responseHeaders, "Set-Cookie").compactMap { SetCookie($0) }.map { cookie in
                Cookie(name: cookie.name, value: cookie.value, path: cookie.path, domain: cookie.domain,
                       expires: cookie.expires.map { $0 == .distantPast ? "1970-01-01T00:00:00Z" : $0.formatted(.iso8601) },
                       httpOnly: cookie.httpOnly, secure: cookie.secure)
            },
            headers: pairs(detail.responseHeaders),
            content: Content(size: body?.size ?? 0, mimeType: values(detail.responseHeaders, "Content-Type").first ?? "x-unknown",
                             text: text ?? body?.data.base64EncodedString(), encoding: body != nil && text == nil ? "base64" : nil,
                             comment: body.flatMap(note)),
            redirectURL: values(detail.responseHeaders, "Location").first ?? "", bodySize: summary.responseSize ?? -1)
    }

    private static func note(_ body: Body) -> String? {
        body.truncated ? "Only the first \(body.data.count) of \(body.size) bytes were kept" : nil
    }

    private static func form(_ text: Substring) -> [Pair] {
        text.split(separator: "&").map { part in
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map { piece in
                let spaced = piece.replacingOccurrences(of: "+", with: " ")
                return spaced.removingPercentEncoding ?? spaced
            }
            return Pair(name: pair[0], value: pair.count > 1 ? pair[1] : "")
        }
    }
}
