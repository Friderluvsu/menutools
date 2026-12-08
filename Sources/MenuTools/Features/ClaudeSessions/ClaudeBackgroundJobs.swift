import Darwin
import Foundation

/// The command shells Claude Code has open, and which of them it is waiting on.
///
/// Claude's Bash tool runs every command in its own shell, a direct child of the Claude process
/// whose script sources `~/.claude/shell-snapshots/snapshot-*.sh`. A command started in the
/// background keeps that shell alive after the turn ends, and Claude comes back to it when it exits,
/// so the session is not finished yet. A server started the same way never exits: a shell whose
/// processes listen on a TCP port is a server, and a server alone never keeps a session working.
/// A job running longer than `maxAge` without a port (a watcher such as `tsc -w`) stops counting too.
/// Pure kernel reads (libproc, sysctl), no spawned tools.
enum ClaudeBackgroundJobs {
    struct Count: Equatable, Sendable {
        /// Jobs Claude is waiting on.
        var jobs = 0
        /// Background commands listening on a port, which Claude is not waiting on.
        var servers = 0
    }

    /// One of Claude's command shells and what runs in it.
    struct Shell: Identifiable, Equatable, Sendable {
        let pid: pid_t
        /// The command Claude ran, read back from the shell's script.
        let command: String
        /// The first program under the shell that is not a shell itself ("node", "Python").
        let program: String?
        /// TCP ports its processes listen on, ascending.
        let ports: [Int]
        let startedAt: Date?
        /// The regular file the shell writes its output to (Claude's task output for a background command).
        let outputPath: String?

        var id: pid_t { pid }
        var isServer: Bool { !ports.isEmpty }

        /// ":3000", ":3000 :5173"; nil without ports.
        var portsText: String? {
            ports.isEmpty ? nil : ports.map { ":\($0)" }.joined(separator: " ")
        }

        func age(now: Date) -> String? {
            guard let startedAt else { return nil }
            let seconds = Int(max(0, now.timeIntervalSince(startedAt)))
            if seconds < 60 { return "\(seconds)s" }
            if seconds < 3_600 { return "\(seconds / 60)m" }
            return "\(seconds / 3_600)h \(seconds % 3_600 / 60)m"
        }
    }

    static let maxAge: TimeInterval = 30 * 60
    /// Processes read below one shell at most, so a fork bomb costs nothing.
    private static let subtreeCap = 64
    private static let shellNames: Set<String> = ["zsh", "bash", "sh", "dash", "fish", "-zsh", "-bash"]

    nonisolated static func shells(under claude: pid_t) -> [Shell] {
        children(of: claude).compactMap { pid in
            guard let args = arguments(pid), args.contains(where: { $0.contains("/shell-snapshots/snapshot-") })
            else { return nil }
            let tree = subtree(of: pid)
            let ports = Array(Set(tree.flatMap(listeningPorts))).sorted()
            let program = tree.dropFirst().lazy.compactMap(name).first { !shellNames.contains($0) }
            return Shell(
                pid: pid,
                command: command(fromScript: args.last ?? "") ?? args.last ?? "",
                program: program,
                ports: ports,
                startedAt: startTime(pid),
                outputPath: outputFile(pid)
            )
        }
        .sorted { ($0.startedAt ?? .distantPast) < ($1.startedAt ?? .distantPast) }
    }

    /// Jobs and servers among `shells`. A job counts while it is younger than `maxAge`.
    nonisolated static func count(_ shells: [Shell], now: Date = Date()) -> Count {
        var count = Count()
        for shell in shells {
            if shell.isServer {
                count.servers += 1
            } else if let started = shell.startedAt, now.timeIntervalSince(started) <= maxAge {
                count.jobs += 1
            }
        }
        return count
    }

    /// The command inside Claude's shell script: the single-quoted argument of its `eval`,
    /// with `'\''` read back as a quote. Nil when the script has no such `eval`.
    nonisolated static func command(fromScript script: String) -> String? {
        guard let start = script.range(of: "eval '") else { return nil }
        var result = ""
        var index = start.upperBound
        while index < script.endIndex {
            let character = script[index]
            if character == "'" {
                let rest = script[script.index(after: index)...]
                guard rest.hasPrefix("\\''") else {
                    return result.trimmingCharacters(in: .whitespacesAndNewlines)
                }
                result.append("'")
                index = script.index(index, offsetBy: 4)
                continue
            }
            result.append(character)
            index = script.index(after: index)
        }
        return nil
    }

    nonisolated static func children(of pid: pid_t) -> [pid_t] {
        guard pid > 0 else { return [] }
        var list = [pid_t](repeating: 0, count: 256)
        let count = proc_listchildpids(pid, &list, Int32(list.count * MemoryLayout<pid_t>.size))
        guard count > 0 else { return [] }
        return Array(list.prefix(min(Int(count), list.count))).filter { $0 > 0 }
    }

    nonisolated private static func subtree(of root: pid_t) -> [pid_t] {
        var found = [root]
        var index = 0
        while index < found.count, found.count < subtreeCap {
            for child in children(of: found[index]) where found.count < subtreeCap { found.append(child) }
            index += 1
        }
        return found
    }

    /// Ports of the TCP sockets the process holds in the listening state.
    nonisolated static func listeningPorts(_ pid: pid_t) -> [Int] {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 8)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard used > 0 else { return [] }
        var ports: [Int] = []
        for fd in fds.prefix(Int(used) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let length = Int32(MemoryLayout<socket_fdinfo>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, length) == length else { continue }
            let tcp = info.psi.soi_proto.pri_tcp
            guard info.psi.soi_kind == Int32(SOCKINFO_TCP), tcp.tcpsi_state == TSI_S_LISTEN else { continue }
            // The local port is kept in network byte order.
            let port = Int(UInt16(bigEndian: UInt16(truncatingIfNeeded: tcp.tcpsi_ini.insi_lport)))
            if port > 0 { ports.append(port) }
        }
        return ports
    }

    /// The regular file on the shell's standard output, if any.
    nonisolated private static func outputFile(_ pid: pid_t) -> String? {
        var info = vnode_fdinfowithpath()
        let length = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        guard proc_pidfdinfo(pid, 1, PROC_PIDFDVNODEPATHINFO, &info, length) == length,
            UInt32(info.pvip.vip_vi.vi_stat.vst_mode) & UInt32(S_IFMT) == UInt32(S_IFREG)
        else { return nil }
        let path = withUnsafeBytes(of: &info.pvip.vip_path) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }

    nonisolated private static func name(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let name = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return name.isEmpty ? nil : name
    }

    nonisolated private static func startTime(_ pid: pid_t) -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        guard start.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }

    /// The process's argv (`KERN_PROCARGS2`), same user only.
    nonisolated private static func arguments(_ pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        // Layout: argc, exec path, NUL padding, then argc NUL-terminated arguments.
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }
        var args: [String] = []
        while args.count < Int(argc), index < size {
            while index < size, buffer[index] == 0 { index += 1 }
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            if start < index { args.append(String(decoding: buffer[start..<index], as: UTF8.self)) }
        }
        return args
    }
}
