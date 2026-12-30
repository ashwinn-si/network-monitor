import Core
import Foundation
import Testing
@testable import Engine

/// The real thing: curl through the proxy to public sites. Skipped without internet.
@Suite struct CurlTests {
    private func curl(_ arguments: [String]) async throws -> (code: Int32, output: String) {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/curl")
        process.arguments = ["-q", "-sS", "--max-time", "20"] + arguments
        process.environment = [:]
        process.standardOutput = pipe
        process.standardError = pipe
        return try await withCheckedThrowingContinuation { done in
            process.terminationHandler = { process in
                done.resume(returning: (process.terminationStatus, String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)))
            }
            do { try process.run() } catch { done.resume(throwing: error) }
        }
    }

    @Test func publicSites() async throws {
        guard try await curl(["--noproxy", "*", "-o", "/dev/null", "https://www.wikipedia.org/"]).code == 0 else {
            print("No internet: curl test skipped")
            return
        }
        let harness = try await Harness()
        let proxy = ["--proxy", "http://127.0.0.1:\(harness.port)", "--cacert", proxyCA.certificateURL.path]
        let write = ["-o", "/dev/null", "-w", "%{http_code} %{http_version} %{ssl_verify_result}"]
        async let example = curl(proxy + write + ["https://www.wikipedia.org/"])
        async let apple = curl(proxy + write + ["--compressed", "https://www.apple.com/"])
        async let plain = curl(proxy + write + ["http://captive.apple.com/"])
        async let distrusting = curl(["--proxy", "http://127.0.0.1:\(harness.port)", "https://github.com/"])
        for result in try await [example, apple] { #expect(result.code == 0 && result.output == "200 1.1 0", "\(result)") }
        #expect(try await plain.output.hasPrefix("200"))
        #expect(try await distrusting.code == 60)
        try await eventually("rows") { harness.engine.exchanges().count == 4 && !harness.engine.exchanges().contains { $0.state == .pending } ? true : nil }
        for row in harness.engine.exchanges() {
            print("curl:", row.url, row.state, row.status ?? 0, row.mime ?? "-", row.error ?? "")
            #expect(row.state == (row.host == "github.com" ? .tlsFailed : .complete))
        }
        let page = try #require(harness.engine.exchanges().first { $0.host == "www.apple.com" })
        let shown = try #require(harness.engine.detail(page.id)?.responseBody)
        let html = String(decoding: shown.data, as: UTF8.self)
        #expect(html.contains("</html>"))
    }

    /// Certificates that must not be accepted, checked by macOS itself.
    @Test func badPublicCertificates() async throws {
        let harness = try await Harness()
        let proxy = ["--proxy", "http://127.0.0.1:\(harness.port)", "--cacert", proxyCA.certificateURL.path]
        for host in ["expired.badssl.com", "self-signed.badssl.com", "wrong.host.badssl.com"] {
            guard try await curl(["--noproxy", "*", "-k", "-o", "/dev/null", "https://\(host)/"]).code == 0 else { continue }
            let result = try await curl(proxy + ["-w", "%{http_code}", "https://\(host)/"])
            #expect(result.output.hasSuffix("502"))
            print("curl:", host, harness.engine.exchanges().last?.error ?? "no error")
        }
    }
}
