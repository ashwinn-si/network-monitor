import Darwin
import Foundation

/// The client's end of a connection to the proxy.
struct SocketKey: Hashable, Sendable {
    var ip: String
    var port: Int
    var peerPort: Int
}

/// Maps sockets to processes with libproc. Lookups that arrive during a scan share the next
/// one. Answers are not cached, so a reused port can never return the previous owner.
///
/// A client that has already hung up cannot be found, so ask as soon as a connection is accepted.
/// Sockets of other users' processes (system daemons) stay unknown: macOS shows them only to root.
/// netstat is no way around that, because macOS 27 gives it an empty table when an app launches it.
final class SocketOwners: Sendable {
    private struct State {
        var waiting: [(key: SocketKey, reply: @Sendable (pid_t?) -> Void)] = []
        var scanning = false
    }
    private let state = Locked(State())
    private let scanner = DispatchQueue(label: "MacSystem.sockets", qos: .userInitiated)

    func owner(of key: SocketKey) async -> pid_t? {
        await withCheckedContinuation { continuation in
            let start = state.withLock { state in
                state.waiting.append((key, { continuation.resume(returning: $0) }))
                defer { state.scanning = true }
                return !state.scanning
            }
            if start { scanner.async { self.drain() } }
        }
    }

    private func drain() {
        while true {
            let batch = state.withLock { state in
                defer { state.waiting = [] }
                if state.waiting.isEmpty { state.scanning = false }
                return state.waiting
            }
            guard !batch.isEmpty else { return }
            let wanted = Set(batch.map(\.key))
            // While an app starts a child process, the child briefly holds copies of all its sockets.
            // The real owner is the oldest holder, so every process has to be looked at.
            let found = Self.scan(Processes.all(), for: wanted)
            for item in batch { item.reply(found[item.key]) }
        }
    }

    private static func scan(_ pids: [pid_t], for wanted: Set<SocketKey>) -> [SocketKey: pid_t] {
        var holders: [SocketKey: Set<pid_t>] = [:]
        var descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: 1024)
        let stride = MemoryLayout<proc_fdinfo>.stride
        for pid in pids {
            var bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride))
            while bytes >= descriptors.count * stride && descriptors.count < 1 << 20 {   // may be cut short
                descriptors = [proc_fdinfo](repeating: proc_fdinfo(), count: descriptors.count * 4)
                bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &descriptors, Int32(descriptors.count * stride))
            }
            guard bytes > 0 else { continue }   // another user's process, or gone
            for item in descriptors.prefix(Int(bytes) / stride) where item.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
                var info = socket_fdinfo()
                let size = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, item.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                      info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
                let socket = info.psi.soi_proto.pri_tcp.tcpsi_ini
                let port = Int(UInt16(truncatingIfNeeded: socket.insi_lport).byteSwapped)
                let peer = Int(UInt16(truncatingIfNeeded: socket.insi_fport).byteSwapped)
                guard wanted.contains(where: { $0.port == port && $0.peerPort == peer }) else { continue }
                let key = SocketKey(ip: address(socket), port: port, peerPort: peer)
                if wanted.contains(key) { holders[key, default: []].insert(pid) }
            }
        }
        return holders.compactMapValues { pids in
            pids.count == 1 ? pids.first : pids.min { (Processes.startTime($0) ?? .infinity, $0) < (Processes.startTime($1) ?? .infinity, $1) }
        }
    }

    private static func address(_ socket: in_sockinfo) -> String {
        if Int32(socket.insi_vflag) & INI_IPV4 != 0 {
            var address = socket.insi_laddr.ina_46.i46a_addr4
            return withUnsafeBytes(of: &address) { $0.map(String.init).joined(separator: ".") }
        }
        var address = socket.insi_laddr.ina_6
        return withUnsafeBytes(of: &address) { LocalNetwork.text(ipv6: $0) }
    }
}
