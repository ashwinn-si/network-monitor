import Core
import Foundation
import Security
import Testing
@testable import MacSystem

private final class FakeStore: TrustStore {
    var calls: [String] = []
    var results: [String: OSStatus] = [:]
    private func call(_ name: String) -> OSStatus { calls.append(name); return results[name] ?? errSecSuccess }
    func add(_: SecCertificate) -> OSStatus { call("add") }
    func setTrust(_: SecCertificate) -> OSStatus { call("setTrust") }
    func removeTrust(_: SecCertificate) -> OSStatus { call("removeTrust") }
    func delete(_: SecCertificate) -> OSStatus { call("delete") }
}

@Suite struct CertificateTrustTests {
    let folder: URL
    let pem: URL
    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("nm-cert-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        pem = folder.appendingPathComponent("ca.pem")
        let config = folder.appendingPathComponent("c.cnf")
        try "[req]\ndistinguished_name=d\nx509_extensions=x\nprompt=no\n[d]\nCN=NM Test CA\n[x]\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\nsubjectKeyIdentifier=hash\n"
            .write(to: config, atomically: true, encoding: .utf8)
        let result = Spawn.run("/usr/bin/openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "800", "-config", config.path,
                                                    "-keyout", folder.appendingPathComponent("k.pem").path, "-out", pem.path], timeout: 20)
        try #require(result.status == 0, "\(result.output)")
    }

    @Test func untrustedCertificateIsReportedAsSuch() async throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(await !CertificateTrust.isTrusted(pem))
        #expect(await !CertificateTrust.isTrusted(folder.appendingPathComponent("missing.pem")))
        let certificate = try CertificateTrust.load(pem)
        #expect(CertificateTrust.isValidAuthority(certificate))
        let der = folder.appendingPathComponent("ca.der")
        try (SecCertificateCopyData(certificate) as Data).write(to: der)
        #expect(try CertificateTrust.hash(CertificateTrust.load(der)) == CertificateTrust.hash(certificate))
        try Data("junk".utf8).write(to: der)
        #expect(throws: UserFacingError.self) { try CertificateTrust.load(der) }
    }

    @Test func trustAndUntrust() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        let certificate = try CertificateTrust.load(pem)
        let store = FakeStore()
        try CertificateTrust.trust(certificate, in: store)
        #expect(store.calls == ["add", "setTrust"])

        for code: OSStatus in [errSecUserCanceled, -60006] {
            store.calls = []; store.results = ["setTrust": code]
            let error = #expect(throws: UserFacingError.self) { try CertificateTrust.trust(certificate, in: store) }
            #expect(error?.message.contains("cancelled") == true)
            #expect(store.calls == ["add", "setTrust", "delete"])
        }
        store.calls = []; store.results = ["add": errSecDuplicateItem, "setTrust": errSecUserCanceled]
        #expect(throws: UserFacingError.self) { try CertificateTrust.trust(certificate, in: store) }
        #expect(store.calls == ["add", "setTrust"])   // it was there before, so it stays

        store.calls = []; store.results = ["removeTrust": errSecItemNotFound, "delete": errSecItemNotFound]
        try CertificateTrust.untrust(certificate, in: store)
        #expect(store.calls == ["removeTrust", "delete"])
        store.calls = []; store.results = ["removeTrust": errSecUserCanceled]
        #expect(throws: UserFacingError.self) { try CertificateTrust.untrust(certificate, in: store) }
        #expect(store.calls == ["removeTrust"])
    }

    @Test func readsTrustSettings() {
        defer { try? FileManager.default.removeItem(at: folder) }
        func setting(_ policy: SecPolicy?, _ result: SecTrustSettingsResult?) -> [String: Any] {
            var value: [String: Any] = [:]
            value[kSecTrustSettingsPolicy as String] = policy
            value[kSecTrustSettingsResult as String] = result.map { NSNumber(value: $0.rawValue) }
            return value
        }
        let ssl = SecPolicyCreateSSL(true, nil), basic = SecPolicyCreateBasicX509()
        #expect(CertificateTrust.decision([]) == true)
        #expect(CertificateTrust.decision([setting(ssl, .trustRoot)]) == true)
        #expect(CertificateTrust.decision([setting(ssl, nil)]) == true && CertificateTrust.decision([setting(nil, .trustRoot)]) == true)
        #expect(CertificateTrust.decision([setting(basic, .trustRoot)]) == nil)
        #expect(CertificateTrust.decision([setting(basic, .trustRoot), setting(ssl, .deny)]) == false)
        #expect(CertificateTrust.decision([setting(ssl, .unspecified)]) == nil)
    }
}
