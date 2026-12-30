import Core
import Foundation
import Testing
@testable import MonitorUI

private func summary(_ url: String = "https://example.com/", method: String = "GET", status: Int? = 200) -> ExchangeSummary {
    let parts = URLComponents(string: url)!
    var s = ExchangeSummary(seq: 1, source: .unknown, method: method, scheme: parts.scheme!, host: parts.host!, port: parts.port ?? 443,
                            path: parts.percentEncodedPath + (parts.percentEncodedQuery.map { "?" + $0 } ?? ""))
    s.status = status
    s.state = .complete
    return s
}

@Suite struct CurlTests {
    private func detail(_ method: String = "GET", headers: [Header] = [], body: Data? = nil, url: String = "https://example.com/a?b=1") -> ExchangeDetail {
        var d = ExchangeDetail(summary: summary(url, method: method))
        d.requestHeaders = headers
        d.requestBody = body.map { Body(data: $0, size: $0.count, truncated: false) }
        return d
    }

    /// Runs the words through real shells and compares what a program would receive.
    @Test(arguments: ["/bin/zsh", "/bin/bash"]) func quotingSurvivesTheShell(shell: String) throws {
        let hard = ["it's", "$(touch /tmp/x) `id` \\ \"q\"", "line\nbreak", "tab\tcr\r\u{1b}[31m7", "ünï 😀 !!", "", "@/etc/passwd", "\u{7f}\u{85}9"]
        for text in hard {
            // The script goes through stdin: Process would change the Unicode form of arguments.
            let process = Process(), pipe = Pipe(), script = Pipe()
            process.executableURL = URL(filePath: shell)
            process.arguments = ["-s"]
            process.standardInput = script
            process.environment = ["LC_ALL": "en_US.UTF-8"]
            process.standardOutput = pipe
            try process.run()
            script.fileHandleForWriting.write(Data(("printf %s " + Curl.quote(text) + "\n").utf8))
            script.fileHandleForWriting.closeFile()
            let out = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(out == Data(text.utf8), "\(text.debugDescription) in \(shell)")
        }
    }

    @Test func methodHeadersAndBody() {
        let command = Curl.command(detail("PUT", headers: [Header("Host", "example.com"), Header("Content-Length", "9"), Header("X-A", "it's"),
                                                            Header("Accept-Encoding", "gzip"), Header("X-Empty", "")], body: Data("@secret'".utf8)))
        #expect(command.contains("--request 'PUT'"))
        #expect(command.contains("--header 'X-A: it'\\''s'"))
        #expect(command.contains("--header 'X-Empty;'"))
        #expect(command.contains("--compressed"))
        #expect(command.contains("--data-raw '@secret'\\'''"))
        #expect(!command.contains("Content-Length") && !command.contains("Host"))
    }

    @Test func postIsImpliedAndHeadIsSafe() {
        #expect(!Curl.command(detail("POST", body: Data("a=1".utf8))).contains("--request"))
        #expect(Curl.command(detail("POST")).contains("--request 'POST'"))
        #expect(Curl.command(detail("HEAD")).contains("--head"))
    }

    @Test func hostileHeadersCannotInjectOrReadFiles() {
        let command = Curl.command(detail(headers: [Header("@/etc/passwd", "x"), Header("X-B", "a\r\nX-Evil: 1")]))
        #expect(!command.contains("passwd"))
        #expect(command.contains("'X-B: aX-Evil: 1'"))
    }

    @Test func binaryBodyIsPiped() {
        let command = Curl.command(detail("POST", body: Data([0, 255, 1])))
        #expect(command.hasPrefix("printf %s 'AP8B' | base64 --decode | curl"))
        #expect(command.contains("--data-binary @-"))
    }
}

@Suite struct FormatTests {
    @Test func bytes() {
        #expect(Format.bytes(nil) == "–")
        #expect([0, 999, 1000, 1540, 99_950, 999_499, 999_960, 1_500_000, 2_000_000_000].map { Format.bytes($0) }
                == ["0 B", "999 B", "1.0 KB", "1.5 KB", "100 KB", "999 KB", "1.0 MB", "1.5 MB", "2.0 GB"])
    }

    @Test func durations() {
        #expect([0.0001, 0.084, 0.9996, 1.244, 12.34, 59.97, 65, 3720].map { Format.duration($0) }
                == ["<1 ms", "84 ms", "1.00 s", "1.24 s", "12.3 s", "1m 0s", "1m 5s", "1h 2m"])
        #expect(Format.duration(.nan) == "–")
    }

    @Test func status() {
        var s = summary(status: 404)
        #expect(s.statusLabel == "404" && s.statusDescription == "404 Not Found" && s.isError)
        s.state = .tlsFailed; s.status = nil
        #expect(s.statusLabel == "TLS" && s.isError)
        s.state = .pending
        #expect(s.statusLabel == "…" && !s.isError)
    }
}

@Suite struct ParsingTests {
    @Test func queryAndForm() {
        #expect(HTTPParsing.query("/a?x=1&y=a%20b+c&flag&bad=%ZZ&e=a=b").map { "\($0.name)|\($0.value)" } == ["x|1", "y|a b c", "flag|", "bad|%ZZ", "e|a=b"])
        #expect(HTTPParsing.query("/a").isEmpty)
    }

    @Test func cookies() {
        #expect(HTTPParsing.requestCookies([Header("cookie", "a=1; b=x=y")]).map { "\($0.name)|\($0.value)" } == ["a|1", "b|x=y"])
        let set = HTTPParsing.responseCookies([Header("Set-Cookie", "a=1; Path=/; HttpOnly"), Header("Set-Cookie", "b=")])
        #expect(set.map(\.name) == ["a", "b"] && set[0].attributes == ["Path=/", "HttpOnly"])
    }

    @Test func multipart() {
        let body = Data("--X\r\nContent-Disposition: form-data; name=\"t\"\r\n\r\nhello\r\n--X\r\nContent-Disposition: form-data; name=\"f\"; filename=\"a.png\"\r\n\r\n12345\r\n--X--\r\n".utf8)
        #expect(HTTPParsing.multipart(body, contentType: "multipart/form-data; boundary=X")?.map { "\($0.name)=\($0.value)" } == ["t=hello", "f=a.png (5 B)"])
    }

    @Test func hostPatterns() {
        #expect(HostPattern.clean(" https://Api.Example.com/x ") == "api.example.com")
        #expect(HostPattern.clean("*.example.com") == "*.example.com")
        #expect(HostPattern.clean("*") == nil && HostPattern.clean("a b") == nil && HostPattern.clean("") == nil)
    }
}

@Suite struct JSONTests {
    @Test func keepsOrderDuplicatesAndNumbers() throws {
        let node = try #require(JSONNode.parse(Data(#"{"z":1.10,"a":[true,null,"x\n\u00e9\ud83d\ude00"],"z":12345678901234567890}"#.utf8)))
        #expect(node.children.map(\.key) == ["z", "a", "z"])
        #expect(node.children[0].text == "1.10" && node.children[2].text == "12345678901234567890")
        #expect(node.children[1].children[2].text == "x\né😀")
        #expect(JSONNode.parse(Data(node.formatted().utf8))?.formatted() == node.formatted())
    }

    @Test(arguments: ["", "{", "[1,]", "{\"a\"}", "01", "1 2", "\"\u{1}\"", "nul", "[1", "-", "\"\\x\"", "\"\\u12\""]) func rejectsInvalid(_ text: String) {
        #expect(JSONNode.parse(Data(text.utf8)) == nil)
    }

    @Test func hostileDepthAndSizeAreRefused() {
        #expect(JSONNode.parse(Data(String(repeating: "[", count: 1_000_000).utf8)) == nil)
        #expect(JSONNode.parse(Data("[1,2,3]".utf8), maxNodes: 3) == nil)
    }

    @Test func longListsAreSplit() throws {
        let node = try #require(JSONNode.parse(Data(("[" + (0..<1201).map(String.init).joined(separator: ",") + "]").utf8)))
        #expect(node.children.count == 1201)
        #expect(node.shown.map(\.key) == ["0 … 499", "500 … 999", "1000 … 1200"])
    }
}

@Suite struct BodyTests {
    private func make(_ data: Data, _ type: String?, truncated: Bool = false) -> BodyContent {
        BodyContent.make(Body(data: data, size: truncated ? data.count * 2 : data.count, truncated: truncated), contentType: type)
    }

    @Test func modes() {
        #expect(make(Data(#"{"a":1}"#.utf8), "application/json").modes == [.tree, .text, .hex])
        #expect(make(Data("a=1&b=2".utf8), "application/x-www-form-urlencoded").modes == [.form, .text, .hex])
        #expect(make(Data([0, 1, 2, 255]), nil).modes == [.hex])
        #expect(make(Data("<script>1</script>".utf8), "text/html").modes == [.text, .hex])
        #expect(make(Data("<svg xmlns='http://www.w3.org/2000/svg'/>".utf8), "image/svg+xml").modes == [.text, .hex])
    }

    @Test func truncatedJSONFallsBackToText() {
        let content = make(Data(#"{"a":"é"#.utf8).dropLast(1), "application/json", truncated: true)
        #expect(content.modes == [.text, .hex] && content.notes.count == 2)
    }

    @Test func hugeTextIsLimited() {
        let content = make(Data(String(repeating: "é", count: 1_000_000).utf8), "text/plain")
        #expect(content.text.utf8.count < 401_000 && !content.text.contains("\u{FFFD}") && content.textNote != nil)
        #expect(content.text.split(separator: "\n").allSatisfy { $0.utf8.count <= 2001 })
    }

    @Test func hex() {
        #expect(BodyContent.hexDump(Data("Hi\n".utf8)) == "00000000  48 69 0a" + String(repeating: " ", count: 42) + "Hi.")
    }
}
