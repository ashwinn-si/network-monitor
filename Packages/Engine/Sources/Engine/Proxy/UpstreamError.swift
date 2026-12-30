import Foundation
import NIOCore
import NIOPosix
import NIOSSL

/// Why a server could not be reached, in words for the user.
enum UpstreamError: Error {
    case unreachable(String)
    case certificate(String)
    case tls(String)
    case timedOut
    case loop
    case loopbackDenied
    case closedEarly
    case badResponse(String)

    var title: String {
        switch self {
        case .certificate: "The server's certificate is not valid"
        case .loop: "This address is Network Monitor itself"
        case .loopbackDenied: "Not available from other devices"
        default: "The server could not be reached"
        }
    }

    var reason: String {
        switch self {
        case .unreachable(let text): text
        case .certificate(let text): "Invalid server certificate: \(text)"
        case .tls(let text): "A secure connection to the server failed: \(text)"
        case .timedOut: "The server did not answer in time."
        case .loop: "The request points at the proxy itself, so it was refused to avoid a loop."
        case .loopbackDenied: "Other devices cannot reach services that only listen on this Mac (localhost)."
        case .closedEarly: "The server closed the connection before sending a complete response."
        case .badResponse(let text): "The server sent an invalid response: \(text)."
        }
    }

    static func unknownHost(_ host: String) -> UpstreamError { .unreachable("The host name “\(host)” could not be found.") }

    static func connecting(to host: String, _ error: any Error) -> UpstreamError {
        if let error = error as? UpstreamError { return error }
        if error is NameLookup.TimedOut { return .unreachable("Looking up the host name “\(host)” took too long.") }
        if let error = error as? ChannelError, case .connectTimeout = error { return .timedOut }
        if let error = error as? NIOConnectionError {
            if let attempt = error.connectionErrors.first { return connecting(to: host, attempt.error) }
            return .unknownHost(host)
        }
        if let error = error as? IOError {
            switch error.errnoCode {
            case ECONNREFUSED: return .unreachable("\(host) refused the connection.")
            case ETIMEDOUT: return .timedOut
            case EHOSTUNREACH, ENETUNREACH, ENETDOWN, EHOSTDOWN: return .unreachable("There is no network route to \(host).")
            case ECONNRESET, EPIPE: return .closedEarly
            default: return .unreachable("Connecting to \(host) failed: \(String(cString: strerror(error.errnoCode))).")
            }
        }
        return .unreachable("Connecting to \(host) failed.")
    }

    static func tlsFailure(_ error: any Error) -> UpstreamError {
        if error is IOError || TLSErrorText.isEOF(error) { return .tls("the server closed the connection.") }
        let name = TLSErrorText.name(error)
        return .tls(name.isEmpty ? "the handshake failed." : name.replacingOccurrences(of: "_", with: " ").lowercased() + ".")
    }
}

enum TLSErrorText {
    static func isEOF(_ error: any Error) -> Bool {
        if let error = error as? NIOSSLError, error == .uncleanShutdown { return true }
        return String(describing: error).localizedCaseInsensitiveContains("eof")
    }

    /// BoringSSL's name for the error, such as "TLSV1_ALERT_PROTOCOL_VERSION", or "".
    static func name(_ error: any Error) -> String {
        String(describing: error).matches(of: /[A-Z][A-Z0-9]+(?:_[A-Z0-9]+)+/)
            .map { String($0.output) }.first { !$0.hasPrefix("OPENSSL") } ?? ""
    }
}
