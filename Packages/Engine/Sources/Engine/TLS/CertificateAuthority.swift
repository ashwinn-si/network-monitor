import Core
import Crypto
import Foundation
import SwiftASN1
import X509

/// The machine's own certificate authority. Its key never leaves this Mac.
/// P-256: accepted by macOS, iOS and Android, and quick to sign with.
public struct CertificateAuthority: Sendable {
    public let certificatePEM: String
    public let certificateURL: URL
    /// SHA-256 of the certificate, colon-separated hex.
    public let fingerprint: String
    /// For Chrome's --ignore-certificate-errors-spki-list.
    public let spkiSHA256Base64: String

    let certificate: Certificate
    let certificateDER: [UInt8]
    let key: P256.Signing.PrivateKey

    static let certificateName = "network-monitor-ca.pem"
    static let keyName = "network-monitor-ca-key.pem"

    /// Loads the CA, or makes a new one when it is missing, damaged or expired.
    /// Half a CA is useless, so whatever is left of the old one is replaced too; users then have to trust the new one.
    public static func loadOrCreate(in directory: URL) throws -> CertificateAuthority {
        do {
            try PrivateFiles.prepare(directory)
            let certificateURL = directory.appending(path: certificateName)
            let keyURL = directory.appending(path: keyName)
            // Only an unreadable (not a missing) file is an error: replacing it would silently break trust.
            let certificateText = try PrivateFiles.read(certificateURL)
            let keyText = try PrivateFiles.read(keyURL)
            if let certificateText, let keyText, let existing = try? load(certificateText, keyText, certificateURL) {
                try PrivateFiles.restrict(keyURL)
                return existing
            }
            let (certificate, key) = try generate()
            try PrivateFiles.write(key.pemRepresentation, to: keyURL, mode: 0o600)
            try PrivateFiles.write(certificate.serializeAsPEM().pemString + "\n", to: certificateURL, mode: 0o644)
            return try CertificateAuthority(certificate: certificate, key: key, url: certificateURL)
        } catch let error as UserFacingError {
            throw error
        } catch {
            throw UserFacingError("The certificate could not be prepared in \(directory.path(percentEncoded: false)): \(error.localizedDescription)")
        }
    }

    private init(certificate: Certificate, key: P256.Signing.PrivateKey, url: URL) throws {
        self.certificate = certificate
        self.key = key
        certificateURL = url
        let pem = try certificate.serializeAsPEM()
        certificatePEM = pem.pemString + "\n"
        certificateDER = pem.derBytes
        fingerprint = SHA256.hash(data: certificateDER).map { String(format: "%02X", $0) }.joined(separator: ":")
        spkiSHA256Base64 = Data(SHA256.hash(data: key.publicKey.derRepresentation)).base64EncodedString()
    }

    private static func load(_ certificatePEM: String, _ keyPEM: String, _ url: URL) throws -> CertificateAuthority? {
        let certificate = try Certificate(pemEncoded: certificatePEM)
        let key = try P256.Signing.PrivateKey(pemRepresentation: keyPEM)
        guard certificate.publicKey == Certificate.PublicKey(key.publicKey),
              certificate.notValidBefore < Date(), certificate.notValidAfter > Date().addingTimeInterval(30 * 86400),
              case .isCertificateAuthority? = try certificate.extensions.basicConstraints else { return nil }
        return try CertificateAuthority(certificate: certificate, key: key, url: url)
    }

    private static func generate() throws -> (Certificate, P256.Signing.PrivateKey) {
        let key = P256.Signing.PrivateKey()
        let publicKey = Certificate.PublicKey(key.publicKey)
        // A unique name keeps devices from confusing this CA with an earlier one.
        let tag = (0..<3).map { _ in String(format: "%02X", UInt8.random(in: 0...255)) }.joined()
        let name = try DistinguishedName {
            CommonName("Network Monitor CA \(tag)")
            OrganizationName("Network Monitor")
        }
        let now = Date()
        let certificate = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: publicKey,
            notValidBefore: now.addingTimeInterval(-2 * 86400), notValidAfter: now.addingTimeInterval(10 * 365 * 86400),
            issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256,
            extensions: try Certificate.Extensions {
                Critical(BasicConstraints.isCertificateAuthority(maxPathLength: 0))
                Critical(KeyUsage(keyCertSign: true, cRLSign: true))
                SubjectKeyIdentifier(hash: publicKey)
            },
            issuerPrivateKey: .init(key))
        return (certificate, key)
    }
}

/// Files only this user can reach.
private enum PrivateFiles {
    static func prepare(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path(percentEncoded: false))
    }

    static func read(_ url: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) else { return nil }
        return String(decoding: try Data(contentsOf: url), as: UTF8.self)
    }

    static func restrict(_ url: URL) throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path(percentEncoded: false))
    }

    /// Writes a sibling file with the right mode from the start, then renames it into place.
    static func write(_ text: String, to url: URL, mode: mode_t) throws {
        let temporary = url.deletingLastPathComponent().appending(path: ".\(UUID().uuidString).tmp")
        let path = temporary.path(percentEncoded: false)
        let descriptor = open(path, O_WRONLY | O_CREAT | O_EXCL, mode)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        do {
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            try handle.write(contentsOf: Data(text.utf8))
            try handle.synchronize()
            try handle.close()
            guard rename(path, url.path(percentEncoded: false)) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        } catch {
            unlink(path)
            throw error
        }
    }
}
