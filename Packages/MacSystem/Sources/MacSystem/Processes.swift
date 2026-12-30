import Darwin
import Foundation

/// Facts about running processes, without spawning anything.
enum Processes {
    static func path(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard pid > 0, proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return string(buffer)
    }

    static func name(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 256)
        guard pid > 0, proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return string(buffer)
    }

    /// Start time identifies a process even when its pid is reused. Nil if it is gone.
    static func startTime(_ pid: pid_t) -> Double? {
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard pid > 0, sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else { return nil }
        guard Int32(info.kp_proc.p_stat) != SZOMB else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Double(start.tv_sec) + Double(start.tv_usec) / 1e6
    }

    static func isRunning(_ pid: pid_t, startedAt: Double) -> Bool {
        startTime(pid).map { abs($0 - startedAt) < 0.001 } ?? false
    }

    static func all() -> [pid_t] {
        let estimate = proc_listallpids(nil, 0)
        guard estimate > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(estimate) + 256)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.stride))
        return Array(pids.prefix(Int(max(0, count))))
    }

    /// Command line of one of the user's own processes.
    static func arguments(_ pid: pid_t) -> [String]? {
        var mib = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return nil }
        let argc = buffer.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        var rest = buffer[4..<size]
        rest = rest.drop { $0 != 0 }.drop { $0 == 0 }   // executable path and padding
        let parts = rest.split(separator: 0, maxSplits: argc, omittingEmptySubsequences: false)
        return parts.prefix(argc).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func string(_ buffer: [CChar]) -> String {
        String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}

/// macOS records which app an XPC service works for. The calls are private, so they are
/// looked up at run time and everything still works without them.
enum Responsibility {
    private static let lookup: (@convention(c) (pid_t) -> pid_t)? = symbol("responsibility_get_pid_responsible_for_pid")
        .map { unsafeBitCast($0, to: (@convention(c) (pid_t) -> pid_t).self) }
    private typealias Disclaim = @convention(c) (UnsafeMutablePointer<posix_spawnattr_t?>, Int32) -> Int32
    private static let setDisclaim: Disclaim? = symbol("responsibility_spawnattrs_setdisclaim")
        .map { unsafeBitCast($0, to: Disclaim.self) }

    static func responsible(for pid: pid_t) -> pid_t? {
        guard let owner = lookup?(pid), owner > 0, owner != pid else { return nil }
        return owner
    }

    /// The new process answers for itself instead of counting as part of this app
    /// (so privacy prompts name Chrome, not us).
    static func disclaim(_ attributes: inout posix_spawnattr_t?) { _ = setDisclaim?(&attributes, 1) }

    private static func symbol(_ name: String) -> UnsafeMutableRawPointer? {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name)   // RTLD_DEFAULT
    }
}
