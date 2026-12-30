import Foundation

/// Drives Chrome through a DevTools port of its own.
final class DevTools: @unchecked Sendable {
    typealias Object = [String: Any]
    private struct State {
        var nextID = 0
        var waiting: [Int: CheckedContinuation<Box<Object>, Error>] = [:]
        var listeners: [String: (String, Object) -> Void] = [:]
    }
    private let socket: URLSessionWebSocketTask
    private let state = Box(State())

    init(profile: URL) async throws {
        let file = profile.appendingPathComponent("DevToolsActivePort")
        var lines: [String] = []
        await until(15) {
            lines = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
            return lines.count == 2
        }
        guard lines.count == 2, let url = URL(string: "ws://127.0.0.1:\(lines[0])\(lines[1])") else { throw Failure("Chrome opened no DevTools port") }
        socket = directSession.webSocketTask(with: url)
        socket.maximumMessageSize = 64 << 20
        socket.resume()
        receive()
    }

    private func receive() {
        socket.receive { [self] result in
            switch result {
            case .failure(let error):
                let waiting = state.with { state in defer { state.waiting = [:] }; return state.waiting }
                waiting.values.forEach { $0.resume(throwing: error) }
            case .success(let message):
                var data = Data()
                switch message { case .string(let text): data = Data(text.utf8); case .data(let bytes): data = bytes; @unknown default: break }
                if let object = try? JSONSerialization.jsonObject(with: data) as? Object { handle(object) }
                receive()
            }
        }
    }

    private func handle(_ message: Object) {
        if let id = message["id"] as? Int {
            guard let call = state.with({ $0.waiting.removeValue(forKey: id) }) else { return }
            if let error = message["error"] as? Object { call.resume(throwing: Failure("DevTools: \(error["message"] ?? error)")) } else {
                call.resume(returning: Box(message["result"] as? Object ?? [:]))
            }
        } else if let session = message["sessionId"] as? String, let method = message["method"] as? String {
            state.now.listeners[session]?(method, message["params"] as? Object ?? [:])
        }
    }

    func listen(_ session: String, _ body: @escaping (String, Object) -> Void) { state.with { $0.listeners[session] = body } }

    @discardableResult
    func send(_ method: String, _ params: Object = [:], session: String? = nil) async throws -> Object {
        let id = state.with { state in state.nextID += 1; return state.nextID }
        var message: Object = ["id": id, "method": method, "params": params]
        message["sessionId"] = session
        let text = String(decoding: try JSONSerialization.data(withJSONObject: message), as: UTF8.self)
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Box<Object>, Error>) in
            state.with { $0.waiting[id] = continuation }
            socket.send(.string(text)) { [self] error in
                if let error { state.with { $0.waiting.removeValue(forKey: id) }?.resume(throwing: error) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 40) { [self] in
                state.with { $0.waiting.removeValue(forKey: id) }?.resume(throwing: Failure("\(method) timed out"))
            }
        }.now
    }

    func open(_ url: String) async throws -> Page {
        guard let target = try await send("Target.createTarget", ["url": url])["targetId"] as? String,
              let session = try await send("Target.attachToTarget", ["targetId": target, "flatten": true])["sessionId"] as? String
        else { throw Failure("could not open \(url)") }
        return Page(tools: self, target: target, session: session)
    }

    /// Chrome's own cookie store: name -> value for one host.
    func cookies(_ host: String) async throws -> [String: String] {
        let all = try await send("Storage.getCookies")["cookies"] as? [Object] ?? []
        return Dictionary(all.filter { $0["domain"] as? String == host }.map { ($0["name"] as! String, $0["value"] as! String) }) { $1 }
    }
}

struct Page: Sendable {
    var tools: DevTools, target: String, session: String

    /// Runs JavaScript (promises are awaited) and returns its JSON value.
    @discardableResult
    func eval(_ script: String) async throws -> Any? {
        let reply = try await tools.send("Runtime.evaluate", ["expression": script, "awaitPromise": true, "returnByValue": true, "userGesture": true], session: session)
        if let problem = reply["exceptionDetails"] as? [String: Any] {
            throw Failure("page script failed: \((problem["exception"] as? [String: Any])?["description"] ?? problem["text"] ?? problem)")
        }
        return (reply["result"] as? [String: Any])?["value"]
    }
    func text(_ path: String) async throws -> String { try await eval("fetch('\(path)', {cache: 'no-store'}).then(r => r.text())") as? String ?? "" }
    /// The page's own promise, once the page is there.
    func loaded() async throws {
        guard try await until(15, { try await eval("!!window.done") as? Bool == true }) else { throw Failure("page did not load") }
        try await eval("window.done")
    }
    func close() async throws { try await tools.send("Target.closeTarget", ["targetId": target]) }
}
