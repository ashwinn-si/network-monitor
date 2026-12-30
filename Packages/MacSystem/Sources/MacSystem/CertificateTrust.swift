import Core
import CryptoKit
import Foundation
import Security

/// Trust for our certificate authority: current user only, and only for HTTPS (SSL).
public enum CertificateTrust {
    /// Will macOS accept websites signed by this certificate? Never prompts.
    public static func isTrusted(_ certificate: URL) async -> Bool {
        await background {
            guard let certificate = try? load(certificate) else { return false }
            return isValidAuthority(certificate) && settingsTrust(certificate) && !LoginKeychain.copies(of: certificate).isEmpty
        }
    }

    /// Shows the macOS password or Touch ID dialog.
    public static func trust(_ certificate: URL) async throws {
        try await background { Result { try trust(load(certificate), in: LoginKeychain()) } }.get()
    }

    /// May show the macOS password or Touch ID dialog. Removes only this exact certificate.
    public static func untrust(_ certificate: URL) async throws {
        try await background { Result { try untrust(load(certificate), in: LoginKeychain()) } }.get()
    }

    static func trust(_ certificate: SecCertificate, in store: some TrustStore) throws {
        let added = store.add(certificate)
        guard added == errSecSuccess || added == errSecDuplicateItem else {
            throw failure(added, "The certificate could not be added to your login keychain.")
        }
        let status = store.setTrust(certificate)
        guard status == errSecSuccess else {
            if added == errSecSuccess { _ = store.delete(certificate) }   // leave nothing behind
            throw failure(status, "macOS did not accept the certificate trust change.")
        }
    }

    static func untrust(_ certificate: SecCertificate, in store: some TrustStore) throws {
        let status = store.removeTrust(certificate)
        guard [errSecSuccess, errSecItemNotFound, errSecNoTrustSettings].contains(status) else {
            throw failure(status, "The certificate trust could not be removed.")
        }
        let deleted = store.delete(certificate)
        guard deleted == errSecSuccess || deleted == errSecItemNotFound else {
            throw failure(deleted, "The certificate is no longer trusted, but it could not be deleted from your login keychain.")
        }
    }

    static func failure(_ status: OSStatus, _ message: String) -> UserFacingError {
        // -60006 and -60005: the authorisation dialog was cancelled or the password was refused.
        if status == errSecUserCanceled || status == -60006 {
            return UserFacingError("The certificate change was cancelled. Nothing was changed.")
        }
        if status == errSecAuthFailed || status == -60005 { return UserFacingError("\(message) The password was not accepted.") }
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? "Unknown error"
        return UserFacingError("\(message) \(detail) (\(status))")
    }

    /// Unexpired and well formed. macOS refuses to evaluate an authority itself as a web server, so
    /// trust is read from the settings that macOS applies to the certificates it signs.
    static func isValidAuthority(_ certificate: SecCertificate) -> Bool {
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificate, SecPolicyCreateSSL(false, nil), &trust) == errSecSuccess, let trust else { return false }
        SecTrustSetNetworkFetchAllowed(trust, false)
        SecTrustSetAnchorCertificates(trust, [certificate] as CFArray)
        return SecTrustEvaluateWithError(trust, nil)
    }

    private static func settingsTrust(_ certificate: SecCertificate) -> Bool {
        for domain in [SecTrustSettingsDomain.user, .admin] {   // the user's settings win
            var settings: CFArray?
            if SecTrustSettingsCopyTrustSettings(certificate, domain, &settings) == errSecSuccess,
               let decision = decision(settings as? [[String: Any]] ?? []) { return decision }
        }
        return false
    }

    /// What trust settings say about SSL; nil if nothing. An empty list means "always trust".
    static func decision(_ settings: [[String: Any]]) -> Bool? {
        if settings.isEmpty { return true }
        for setting in settings where setting[kSecTrustSettingsPolicyString as String] == nil {
            if let value = setting[kSecTrustSettingsPolicy as String] {
                guard CFGetTypeID(value as CFTypeRef) == SecPolicyGetTypeID(),
                      let properties = SecPolicyCopyProperties(value as! SecPolicy) as? [String: Any],
                      properties[kSecPolicyOid as String] as? String == kSecPolicyAppleSSL as String else { continue }
            }
            let result = (setting[kSecTrustSettingsResult as String] as? NSNumber)?.uint32Value ?? SecTrustSettingsResult.trustRoot.rawValue
            switch SecTrustSettingsResult(rawValue: result) {
            case .trustRoot, .trustAsRoot: return true
            case .deny: return false
            default: continue
            }
        }
        return nil
    }

    /// Accepts PEM or DER.
    static func load(_ url: URL) throws -> SecCertificate {
        guard var data = try? Data(contentsOf: url) else { throw UserFacingError("The certificate file could not be read.") }
        if let pem = String(data: data, encoding: .utf8), let start = pem.range(of: "-----BEGIN CERTIFICATE-----"),
           let end = pem.range(of: "-----END CERTIFICATE-----", range: start.upperBound..<pem.endIndex),
           let der = Data(base64Encoded: String(pem[start.upperBound..<end.lowerBound]), options: .ignoreUnknownCharacters) {
            data = der
        }
        guard let certificate = SecCertificateCreateWithData(nil, data as CFData) else {
            throw UserFacingError("The certificate file is not a valid certificate.")
        }
        return certificate
    }

    static func hash(_ certificate: SecCertificate) -> SHA256.Digest { SHA256.hash(data: SecCertificateCopyData(certificate) as Data) }

    /// Security calls block, some of them until the user answers a dialog.
    private static func background<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }
}

/// The calls that change the keychain, separated so tests never make them.
protocol TrustStore {
    func add(_ certificate: SecCertificate) -> OSStatus
    func setTrust(_ certificate: SecCertificate) -> OSStatus
    func removeTrust(_ certificate: SecCertificate) -> OSStatus
    func delete(_ certificate: SecCertificate) -> OSStatus
}

private struct LoginKeychain: TrustStore {
    func add(_ certificate: SecCertificate) -> OSStatus {
        SecItemAdd([kSecClass: kSecClassCertificate, kSecValueRef: certificate] as CFDictionary, nil)
    }

    func setTrust(_ certificate: SecCertificate) -> OSStatus {
        let settings: [String: Any] = [
            kSecTrustSettingsPolicy as String: SecPolicyCreateSSL(true, nil),
            kSecTrustSettingsResult as String: NSNumber(value: SecTrustSettingsResult.trustRoot.rawValue),
        ]
        return SecTrustSettingsSetTrustSettings(certificate, .user, [settings] as CFArray)
    }

    func removeTrust(_ certificate: SecCertificate) -> OSStatus { SecTrustSettingsRemoveTrustSettings(certificate, .user) }

    func delete(_ certificate: SecCertificate) -> OSStatus {
        let ours = Self.copies(of: certificate)
        guard !ours.isEmpty else { return errSecItemNotFound }
        for item in ours {
            let status = SecItemDelete([kSecClass: kSecClassCertificate, kSecMatchItemList: [item]] as CFDictionary)
            if status != errSecSuccess { return status }
        }
        return errSecSuccess
    }

    /// The same certificate in the user's keychains, matched by hash. Reading certificates never prompts.
    static func copies(of certificate: SecCertificate) -> [SecCertificate] {
        var found: CFTypeRef?
        let query = [kSecClass: kSecClassCertificate, kSecReturnRef: true, kSecMatchLimit: kSecMatchLimitAll] as CFDictionary
        guard SecItemCopyMatching(query, &found) == errSecSuccess else { return [] }
        let hash = CertificateTrust.hash(certificate)
        return (found as? [SecCertificate] ?? []).filter { CertificateTrust.hash($0) == hash }
    }
}
