import Darwin
import Foundation

struct Failure: Error, CustomStringConvertible { var description: String; init(_ text: String) { description = text } }

final class Box<Value>: @unchecked Sendable {
    private var value: Value
    private let lock = NSLock()
    init(_ value: Value) { self.value = value }
    func with<T>(_ body: (inout Value) throws -> T) rethrows -> T { lock.lock(); defer { lock.unlock() }; return try body(&value) }
    var now: Value { with { $0 } }
}

/// Collects results and prints one line per check.
enum Report {
    private static let state = Box((passed: 0, failed: [String]()))
    static let start = Date()

    static func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
        let text = detail()
        state.with { if ok { $0.passed += 1 } else { $0.failed.append(name) } }
        line("\(ok ? "PASS" : "FAIL")  \(name)\(text.isEmpty ? "" : "  [\(text)]")")
    }
    static func note(_ text: String) { line("      \(text)") }
    private static func line(_ text: String) {
        FileHandle.standardOutput.write(Data((String(format: "%5.1fs ", Date().timeIntervalSince(start)) + text + "\n").utf8))
    }
    /// A part that throws counts as one failure and does not stop the others.
    static func part(_ name: String, _ body: () async throws -> Void) async {
        do { try await body() } catch { check("\(name) ran to the end", false, "\(error)") }
    }
    static func finish() -> Int32 {
        let (passed, failed) = state.now
        line("\(failed.isEmpty ? "ALL PASSED" : "FAILED"): \(passed) passed, \(failed.count) failed")
        failed.forEach { print("  - \($0)") }
        return failed.isEmpty && passed > 0 ? 0 : 1
    }
}

func pause(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }

/// Polls until the condition holds. Returns whether it did.
@discardableResult
func until(_ seconds: Double = 5, _ test: () async throws -> Bool) async rethrows -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while true {
        if try await test() { return true }
        if Date() > end { return false }
        await pause(0.03)
    }
}

/// Everything started by this test, so that nothing is left behind.
enum Cleanup {
    static let pids = Box<Set<pid_t>>([])
    static let folder = Box<URL?>(nil)
    static func alive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    static func run() {
        for pid in pids.now where alive(pid) { kill(pid, SIGTERM) }
        for _ in 0..<40 where pids.now.contains(where: alive) { usleep(50_000) }
        for pid in pids.now where alive(pid) { kill(pid, SIGKILL) }
        usleep(100_000)
        if let folder = folder.now { try? FileManager.default.removeItem(at: folder) }
    }
}

struct Output: Sendable { var status: Int32; var data: Data; var text: String { String(decoding: data, as: UTF8.self) } }

func run(_ path: String, _ arguments: [String]) async throws -> Output {
    try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global().async {
            let process = Process(), pipe = Pipe()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = pipe
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return continuation.resume(throwing: error) }
            let pid = process.processIdentifier
            Cleanup.pids.with { _ = $0.insert(pid) }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            Cleanup.pids.with { _ = $0.remove(pid) }
            continuation.resume(returning: Output(status: process.terminationStatus, data: data))
        }
    }
}

/// Physical memory of this process, as Activity Monitor shows it.
func memoryMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
}

/// Never uses the macOS proxy settings, which may point at the user's own copy of the app.
let directSession: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.connectionProxyDictionary = [:]
    return URLSession(configuration: configuration)
}()
