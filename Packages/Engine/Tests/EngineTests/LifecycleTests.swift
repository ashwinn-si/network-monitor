import Core
import Foundation
import NIOCore
import NIOPosix
import NIOSSL
import Testing
import X509
@testable import Engine

@Suite struct LifecycleTests {
    private func settings(_ port: Int, lan: Bool = false) -> Settings {
        var settings = Settings()
        settings.port = port
        settings.allowLAN = lan
        return settings
    }

    @Test func portInUseIsExplainedAndRebindSurvivesIt() async throws {
        let other = try await TestServer.http { wire, _ in wire.send(ok("x")) }
        let blocked = ProxyEngine(ca: proxyCA, settings: settings(other.port), rules: [], resolver: { _ in testSource }, onEvent: { _ in })
        do {
            try await blocked.start()
            Issue.record("started on a port in use")
        } catch let error as UserFacingError { #expect(error.message.contains("\(other.port)") && error.message.contains("used by another app")) }
        await #expect(throws: UserFacingError.self) { try await blocked.start() }

        let harness = try await Harness()
        _ = try await harness.get("http://127.0.0.1:\(other.port)/")
        let port = harness.port
        await #expect(throws: UserFacingError.self) { try await harness.engine.apply(settings(other.port, lan: true)) }
        #expect(harness.port == port)
        #expect(!harness.engine.shared.settings.allowLAN)
        #expect(try await harness.get("http://127.0.0.1:\(other.port)/").text == "x")
    }

    @Test func anotherPortAfterAFailedStart() async throws {
        let other = try await TestServer.http { _, _ in }, free = try await TestServer.http { _, _ in }
        let next = free.port
        await free.stop()
        let engine = ProxyEngine(ca: proxyCA, settings: settings(other.port), rules: [], resolver: { _ in testSource }, onEvent: { _ in })
        #expect(!engine.isListening)
        await #expect(throws: UserFacingError.self) { try await engine.start() }
        #expect(!engine.isListening)
        try await engine.apply(settings(next))
        #expect(!engine.isListening, "apply alone does not start")
        try await engine.start()
        #expect(engine.isListening && engine.port == next)
        try await engine.start()
        #expect(engine.port == next)
        _ = try await TestClient.connect(next)
        await #expect(throws: UserFacingError.self) { try await engine.apply(settings(other.port)) }
        #expect(engine.isListening && engine.port == next, "the old port still works")
        _ = try await TestClient.connect(next)
        await engine.stop()
        #expect(!engine.isListening)
    }

    @Test func rebindKeepsDataAndConnections() async throws {
        let server = try await TestServer.http { wire, _ in wire.send(ok("x")) }
        let harness = try await Harness()
        let old = harness.port
        let client = try await harness.client()
        let request = "GET http://127.0.0.1:\(server.port)/ HTTP/1.1\r\nHost: x\r\n\r\n"
        client.send(request)
        _ = try await client.reply()
        let free = try await TestServer.http { _, _ in }
        let next = free.port
        await free.stop()
        try await harness.engine.apply(settings(next))
        #expect(harness.port == next)
        await #expect(throws: (any Error).self) { try await TestClient.connect(old) }
        client.send(request)
        #expect(try await client.reply().text == "x", "open connections continue")
        _ = try await harness.get("http://127.0.0.1:\(server.port)/")
        #expect(harness.engine.exchanges().count == 3)
        // Same port, other address.
        try await harness.engine.apply(settings(next, lan: true))
        #expect(harness.port == next)
        if let address = lanAddress() {
            let phone = try await TestClient.connect(next, host: address)
            try await harness.engine.apply(settings(next))
            try await phone.waitForEnd()
            await #expect(throws: (any Error).self) { try await TestClient.connect(next, host: address) }
        }
        #expect(try await harness.get("http://127.0.0.1:\(server.port)/").text == "x")
    }

    @Test func listensOnLoopbackOnly() async throws {
        let harness = try await Harness()
        if let address = lanAddress() {
            await #expect(throws: (any Error).self) { try await TestClient.connect(harness.port, host: address) }
        }
        let client = try await harness.client()
        let port = harness.port
        await harness.engine.stop()
        try await client.waitForEnd()
        await #expect(throws: (any Error).self) { try await TestClient.connect(port) }
        try await harness.engine.start()
        try await harness.engine.start()
        #expect(try await harness.get(PhoneSetup.setupURL).status == 200)
    }

    @Test func certificateAuthorityFiles() throws {
        let folder = temporaryFolder().appending(path: "deep")
        let first = try CertificateAuthority.loadOrCreate(in: folder)
        let key = folder.appending(path: CertificateAuthority.keyName)
        func mode(_ url: URL) throws -> Int { try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as! Int }
        #expect(try mode(folder) == 0o700 && mode(key) == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path).count == 2)
        let again = try CertificateAuthority.loadOrCreate(in: folder)
        #expect(again.fingerprint == first.fingerprint && again.spkiSHA256Base64 == first.spkiSHA256Base64)
        #expect(first.fingerprint.wholeMatch(of: /([0-9A-F]{2}:){31}[0-9A-F]{2}/) != nil)
        #expect(try String(contentsOf: first.certificateURL, encoding: .utf8) == first.certificatePEM)

        var seen: Set = [first.fingerprint]
        for damage in [{ try FileManager.default.removeItem(at: key) }, { try Data("junk".utf8).write(to: key) },
                       { try FileManager.default.removeItem(at: first.certificateURL) }, { try Data([0xFF]).write(to: first.certificateURL) },
                       { try Data(CertificateAuthority.loadOrCreate(in: temporaryFolder()).key.pemRepresentation.utf8).write(to: key) }] {
            try damage()
            let replaced = try CertificateAuthority.loadOrCreate(in: folder)
            #expect(seen.insert(replaced.fingerprint).inserted)
            #expect(try CertificateAuthority.loadOrCreate(in: folder).fingerprint == replaced.fingerprint)
            #expect(try mode(key) == 0o600)
        }
    }

    @Test func leafCertificates() throws {
        let leaves = LeafCertificates(ca: proxyCA, limit: 8)
        let leaf = try leaves.makeCertificate(for: "example.com")
        #expect(leaf.notValidAfter.timeIntervalSince(leaf.notValidBefore) < 398 * 86400)
        #expect(leaf.notValidBefore < Date().addingTimeInterval(-3600))
        #expect(try leaf.extensions.extendedKeyUsage == ExtendedKeyUsage([.serverAuth]))
        #expect(try leaf.extensions.subjectAlternativeNames == SubjectAlternativeNames([.dnsName("example.com")]))
        #expect(proxyCA.certificate.publicKey.isValidSignature(leaf.signature, for: leaf))
        _ = try leaves.makeCertificate(for: String(repeating: "a", count: 60) + "." + String(repeating: "b", count: 60) + ".example")
        #expect(try leaves.context(for: "a.test") === leaves.context(for: "a.test"))
        for index in 0..<50 { _ = try leaves.context(for: "\(index).test") }
        #expect(leaves.cachedCount <= 8)
        // Chrome's SPKI exception only works if the CA itself is sent.
        let chain = try leaves.chain(for: "a.test")
        #expect(try chain.count == 2 && chain[1].toDERBytes() == proxyCA.certificateDER)
    }
}
