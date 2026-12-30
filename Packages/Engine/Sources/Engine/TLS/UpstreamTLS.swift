import Foundation
import NIOCore
import NIOSSL
@preconcurrency import Security

/// TLS to real servers, verified by macOS exactly like Safari would: system roots plus any
/// roots and trust settings from the user's or company's keychain.
final class UpstreamTLS: Sendable {
    private let context: NIOSSLContext
    /// Without the post-quantum key share, whose size some servers and routers cannot handle.
    private let classicContext: NIOSSLContext
    private let classicHosts = Locked(Set<String>())
    /// Only for tests.
    private let extraRoots: [SecCertificate]
    private let queue = DispatchQueue(label: "network-monitor.trust", qos: .userInitiated, attributes: .concurrent)

    init(extraRootsDER: [[UInt8]] = []) throws {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.applicationProtocols = ["http/1.1"]
        configuration.minimumTLSVersion = .tlsv12
        context = try NIOSSLContext(configuration: configuration)
        configuration.curves = [.x25519, .secp256r1, .secp384r1]
        classicContext = try NIOSSLContext(configuration: configuration)
        extraRoots = extraRootsDER.compactMap { SecCertificateCreateWithData(nil, Data($0) as CFData) }
    }

    func isClassic(_ host: String) -> Bool { classicHosts.with { $0.contains(host) } }

    /// The host hung up on the larger greeting. X25519 alone is still strong, and the certificate is checked all the same.
    func useClassic(_ host: String) {
        classicHosts.with { hosts in
            if hosts.count >= 1000 { hosts.removeAll() }
            hosts.insert(host)
        }
    }

    enum Check: Sendable { case started, accepted, rejected(String) }

    /// `report` is called on any thread as the server's certificate is checked, before the handshake reacts.
    func handler(host: String, report: @escaping @Sendable (Check) -> Void) throws -> NIOSSLClientHandler {
        let isIP = HostName.isIP(host)
        return try NIOSSLClientHandler(context: isClassic(host) ? classicContext : context, serverHostname: isIP ? nil : host, customVerificationCallback: { chain, promise in
            report(.started)
            let certificates = chain.compactMap { certificate in
                (try? certificate.toDERBytes()).flatMap { SecCertificateCreateWithData(nil, Data($0) as CFData) }
            }
            self.verify(certificates, complete: certificates.count == chain.count, host: host) { reason in
                report(reason.map(Check.rejected) ?? .accepted)
                promise.succeed(reason == nil ? .certificateVerified : .failed)
            }
        })
    }

    /// Calls back with nil when valid, otherwise with a reason to show.
    private func verify(_ chain: [SecCertificate], complete: Bool, host: String, done: @escaping @Sendable (String?) -> Void) {
        let extraRoots = extraRoots
        // Evaluation may fetch missing intermediates, so it must not block an event loop.
        queue.async {
            guard complete, !chain.isEmpty else { return done("The server sent an unreadable certificate.") }
            var created: SecTrust?
            guard SecTrustCreateWithCertificates(chain as CFArray, SecPolicyCreateSSL(true, host as CFString), &created) == errSecSuccess,
                  let trust = created else { return done("The server's certificate could not be checked.") }
            if !extraRoots.isEmpty {
                guard SecTrustSetAnchorCertificates(trust, extraRoots as CFArray) == errSecSuccess,
                      SecTrustSetAnchorCertificatesOnly(trust, false) == errSecSuccess else {
                    return done("The server's certificate could not be checked.")
                }
            }
            var error: CFError?
            if SecTrustEvaluateWithError(trust, &error) { return done(nil) }
            done(error.map { CFErrorCopyDescription($0) as String } ?? "The server's certificate is not trusted.")
        }
    }
}
