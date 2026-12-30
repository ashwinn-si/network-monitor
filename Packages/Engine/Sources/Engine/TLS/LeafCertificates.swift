import Core
import Crypto
import Foundation
import NIOSSL
import SwiftASN1
import X509

/// Makes and caches the certificates shown to clients, one per host.
final class LeafCertificates: Sendable {
    private struct Entry { var context: NIOSSLContext; var renewAfter: Date; var used: UInt64 }
    private struct Cache { var entries: [String: Entry] = [:]; var clock: UInt64 = 0 }

    private let ca: CertificateAuthority
    /// All leaves share a key made at launch, so a new host costs one signature.
    private let key = P256.Signing.PrivateKey()
    private let limit: Int
    private let cache = Locked(Cache())

    init(ca: CertificateAuthority, limit: Int = 1000) {
        self.ca = ca
        self.limit = limit
    }

    var cachedCount: Int { cache.with { $0.entries.count } }

    func context(for host: String) throws -> NIOSSLContext {
        let hit = cache.with { cache -> NIOSSLContext? in
            guard let entry = cache.entries[host], entry.renewAfter > Date() else { return nil }
            cache.clock += 1
            cache.entries[host]?.used = cache.clock
            return entry.context
        }
        if let hit { return hit }

        var configuration = TLSConfiguration.makeServerConfiguration(
            certificateChain: try chain(for: host).map { .certificate($0) },
            privateKey: .privateKey(try NIOSSLPrivateKey(bytes: Array(key.derRepresentation), format: .der)))
        configuration.applicationProtocols = ["http/1.1"]
        let context = try NIOSSLContext(configuration: configuration)
        cache.with { cache in
            if cache.entries.count >= limit {
                // Drop the least recently used quarter.
                let cutoff = cache.entries.values.map(\.used).sorted()[cache.entries.count / 4]
                cache.entries = cache.entries.filter { $0.value.used > cutoff }
            }
            cache.clock += 1
            cache.entries[host] = Entry(context: context, renewAfter: Date().addingTimeInterval(180 * 86400), used: cache.clock)
        }
        return context
    }

    /// The leaf, then our CA. Sending the CA is not optional: the capture browser accepts it by
    /// its key, and Chrome only compares that key with the certificates it is sent.
    func chain(for host: String) throws -> [NIOSSLCertificate] {
        var serializer = DER.Serializer()
        try serializer.serialize(makeCertificate(for: host))
        return [try NIOSSLCertificate(bytes: serializer.serializedBytes, format: .der),
                try NIOSSLCertificate(bytes: ca.certificateDER, format: .der)]
    }

    func makeCertificate(for host: String) throws -> Certificate {
        let publicKey = Certificate.PublicKey(key.publicKey)
        let now = Date()
        let name: GeneralName = if let bytes = HostName.ipBytes(host) {
            .ipAddress(ASN1OctetString(contentBytes: bytes[...]))
        } else {
            .dnsName(host)
        }
        // Common names are limited to 64 characters; clients only look at the SAN.
        let subject = try DistinguishedName {
            CommonName(host.utf8.count <= 64 ? host : "Network Monitor")
            OrganizationName("Network Monitor")
        }
        return try Certificate(
            version: .v3, serialNumber: .init(), publicKey: publicKey,
            // Apple platforms refuse server certificates valid for more than 398 days.
            notValidBefore: now.addingTimeInterval(-86400), notValidAfter: now.addingTimeInterval(365 * 86400),
            issuer: ca.certificate.subject, subject: subject, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.notCertificateAuthority)
                Critical(KeyUsage(digitalSignature: true))
                try ExtendedKeyUsage([.serverAuth])
                SubjectAlternativeNames([name])
                SubjectKeyIdentifier(hash: publicKey)
                AuthorityKeyIdentifier(keyIdentifier: SubjectKeyIdentifier(hash: ca.certificate.publicKey).keyIdentifier)
            },
            issuerPrivateKey: .init(ca.key))
    }
}
