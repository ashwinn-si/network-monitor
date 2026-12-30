import Darwin
import Foundation

/// Thin layer over posix_spawn: arguments are always an array, never a shell string.
enum Spawn {
    struct Result: Sendable {
        var status: Int32
        var output: String
        var timedOut = false
    }

    /// Starts a program. Only the descriptors in `fds` (source -> target) are inherited;
    /// stdin, stdout and stderr are /dev/null unless listed.
    static func start(_ path: String, _ arguments: [String], environment: [String: String]? = nil,
                      fds: [(from: Int32, to: Int32)] = [], newSession: Bool, disclaim: Bool = false) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer { posix_spawn_file_actions_destroy(&actions); posix_spawnattr_destroy(&attributes) }

        for fd in Int32(0)...2 where !fds.contains(where: { $0.to == fd }) {
            posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", fd == 0 ? O_RDONLY : O_WRONLY, 0)
        }
        for fd in fds { posix_spawn_file_actions_adddup2(&actions, fd.from, fd.to) }

        // The child must not inherit signals this app ignores or blocks (SIGPIPE, for example).
        var all = sigset_t(), none = sigset_t()
        sigfillset(&all); sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setsigmask(&attributes, &none)
        var flags = POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        if newSession { flags |= POSIX_SPAWN_SETSID } else { flags |= POSIX_SPAWN_SETPGROUP }
        posix_spawnattr_setflags(&attributes, Int16(truncatingIfNeeded: flags))
        if disclaim { Responsibility.disclaim(&attributes) }

        var argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        let variables = environment ?? ProcessInfo.processInfo.environment
        var envp: [UnsafeMutablePointer<CChar>?] = variables.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { (argv + envp).forEach { free($0) } }

        var pid: pid_t = 0
        let code = posix_spawn(&pid, path, &actions, &attributes, &argv, &envp)
        guard code == 0 else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
        return pid
    }

    /// Collects the exit status in the background so the child never becomes a zombie.
    static func reap(_ pid: pid_t, onExit: (@Sendable (Int32) -> Void)? = nil) {
        Thread.detachNewThread {
            var status: Int32 = 0
            while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
            onExit?(exitCode(status))
        }
    }

    /// Runs a program and returns its combined output. Kills its process group after `timeout`.
    static func run(_ path: String, _ arguments: [String], timeout: TimeInterval) -> Result {
        guard let pipe = makePipe() else { return Result(status: -1, output: "Too many open files.") }
        defer { close(pipe.read) }
        let environment = ["LC_ALL": "C", "TZ": "UTC", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": NSHomeDirectory()]
        let pid: pid_t
        do {
            pid = try start(path, arguments, environment: environment, fds: [(pipe.write, 1), (pipe.write, 2)], newSession: false)
            close(pipe.write)
        } catch {
            close(pipe.write)
            return Result(status: -1, output: error.localizedDescription)
        }
        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(timeout * 1e9)
        let data = read(pipe.read, until: deadline)
        var status: Int32 = 0
        while true {
            let done = waitpid(pid, &status, WNOHANG)
            if done == pid { break }
            if done == -1 && errno != EINTR { status = -1; break }
            if DispatchTime.now().uptimeNanoseconds > deadline {
                kill(-pid, SIGKILL)
                while waitpid(pid, &status, 0) == -1 && errno == EINTR {}
                return Result(status: -1, output: String(decoding: data, as: UTF8.self), timedOut: true)
            }
            usleep(1000)
        }
        return Result(status: exitCode(status), output: String(decoding: data, as: UTF8.self))
    }

    /// Reads until end of file, `stop` returns true, or the deadline (uptime nanoseconds).
    static func read(_ fd: Int32, until deadline: UInt64, stop: (Data) -> Bool = { _ in false }) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while !stop(data) {
            let now = DispatchTime.now().uptimeNanoseconds
            guard now < deadline else { break }
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(min((deadline - now) / 1_000_000 + 1, 60_000)))
            if ready < 0 && errno != EINTR { break }
            guard ready > 0 else { continue }
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 { data.append(contentsOf: buffer[0..<count]) } else if count == 0 || errno != EINTR { break }
        }
        return data
    }

    /// Close-on-exec pipe whose descriptors are clear of the low numbers used as targets.
    static func makePipe() -> (read: Int32, write: Int32)? {
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { return nil }
        let moved = ends.map { fcntl($0, F_DUPFD_CLOEXEC, 20) }
        ends.forEach { close($0) }
        guard moved.allSatisfy({ $0 >= 0 }) else { moved.filter { $0 >= 0 }.forEach { close($0) }; return nil }
        return (moved[0], moved[1])
    }

    private static func exitCode(_ status: Int32) -> Int32 {
        status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
    }
}
