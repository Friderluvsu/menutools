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
/// A command that ends with `server &` leaves the server behind when its shell exits; launchd adopts
/// it, so it is found by its environment instead (`detachedShells`).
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
        /// Its shell has exited and the processes run on their own; `pid` is the dead shell's
        /// process group. Claude is not waiting on them.
        var detached = false
        /// It listened on a port earlier in its life. A dev server that restarts has no port for a
        /// moment and is still a server then.
        var listened = false

        /// Detached entries are keyed apart: their `pid` is a group id, which can equal a live pid.
        var id: pid_t { detached ? -pid : pid }
        var isServer: Bool { !ports.isEmpty || listened }
        /// A command that runs until stopped without listening (`tsc -w`, `tail -f`): Claude is not
        /// waiting for it to end.
        var isWatcher: Bool { ClaudeBackgroundJobs.isWatchCommand(command) }

        /// A command Claude waits on: no port, not a watcher, its shell alive, younger than `maxAge`.
        func countsAsJob(now: Date) -> Bool {
            guard !isServer, !detached, !isWatcher, let startedAt else { return false }
            return now.timeIntervalSince(startedAt) <= ClaudeBackgroundJobs.maxAge
        }

        /// The command without the output redirections at its end (`> out.txt 2>&1`), for a row.
        var displayCommand: String { ClaudeBackgroundJobs.withoutTrailingRedirects(command) }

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
            let started = startTime(pid)
            return Shell(
                pid: pid,
                command: command(fromScript: args.last ?? "") ?? args.last ?? "",
                program: program,
                ports: ports,
                startedAt: started,
                outputPath: outputFile(pid),
                listened: hasListened(pid, startedAt: started, listening: !ports.isEmpty)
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
            } else if shell.countsAsJob(now: now) {
                count.jobs += 1
            }
        }
        return count
    }

    /// Shells seen listening, by pid with their start time (a reused pid is another process).
    private static let listenedLock = NSLock()
    nonisolated(unsafe) private static var listenedShells: [pid_t: Date] = [:]

    /// Whether the shell listens now or did earlier; remembers it while it lives.
    nonisolated static func hasListened(_ pid: pid_t, startedAt: Date?, listening: Bool) -> Bool {
        let started = startedAt ?? .distantPast
        listenedLock.lock()
        defer { listenedLock.unlock() }
        if listening {
            if listenedShells.count >= 256 {
                listenedShells = listenedShells.filter { startTime($0.key) == $0.value }
            }
            listenedShells[pid] = started
            return true
        }
        return listenedShells[pid] == started
    }

    /// `cmd > out.txt 2>&1` reads `cmd`: redirections at the end only, never in the middle.
    nonisolated static func withoutTrailingRedirects(_ command: String) -> String {
        var text = command.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [#"\s*[0-9]?>&[0-9]$"#, #"\s*(&>>?|[0-9]?>>?)\s*[^\s;&|<>'"]+$"#]
        var changed = true
        while changed {
            changed = false
            for pattern in patterns {
                guard let range = text.range(of: pattern, options: .regularExpression),
                    range.lowerBound > text.startIndex
                else { continue }
                text = String(text[..<range.lowerBound])
                changed = true
            }
        }
        return text.isEmpty ? command : text
    }

    /// Watch modes and followers: commands that run until stopped and never listen on a port.
    nonisolated static func isWatchCommand(_ command: String) -> Bool {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ";&|()"))
        let tokens = command.lowercased().components(separatedBy: separators).filter { !$0.isEmpty }
        let words = Set(tokens)
        let names = Set(tokens.map { ($0 as NSString).lastPathComponent })
        if !words.isDisjoint(with: ["--watch", "--watchall", "--follow", "port-forward"]) { return true }
        if tokens.contains(where: { $0.hasPrefix("--watch=") }) { return true }
        if !names.isDisjoint(with: ["nodemon", "watchexec", "fswatch", "entr", "ngrok"]) { return true }
        // `cargo watch`, `tsx watch`, `npm run watch`, `bun --watch`
        if words.contains("watch") { return true }
        if names.contains("tsc"), words.contains("-w") { return true }
        // Tokens are lowercased, so `tail -F` reads as `-f` too.
        if names.contains("tail") || names.contains("journalctl"), !words.isDisjoint(with: ["-f", "-fn"]) {
            return true
        }
        if words.contains("logs"), words.contains("-f") { return true }
        let compose = names.contains("docker-compose") || (names.contains("docker") && words.contains("compose"))
        if compose, words.contains("up"), words.isDisjoint(with: ["-d", "--detach"]) { return true }
        return false
    }

    /// Processes Claude started that outlived their shell, keyed by the Claude pid. launchd adopted
    /// them, but each keeps `CLAUDE_PID` in its environment and the dead shell's process group, which
    /// puts the processes of one command back together. Only launchd's children that are not group
    /// leaders are looked at (apps and agents lead their own group), so few environments are read.
    nonisolated static func detachedShells(excluding sessions: Set<pid_t> = [], since oldest: Date? = nil)
        -> [pid_t: [Shell]]
    {
        let uid = getuid()
        // One command's processes share the dead shell's group, and only one session started them;
        // a group can still hold processes of another session (a Claude started from a Claude).
        struct GroupKey: Hashable {
            let claude: pid_t
            let group: pid_t
        }
        var groups: [GroupKey: [pid_t]] = [:]
        for pid in allProcesses() where pid > 1 && !sessions.contains(pid) {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_ppid == 1,
                info.pbi_uid == uid
            else { continue }
            if pid_t(info.pbi_pgid) == pid {
                // A daemon that started its own group (`setsid`, `--daemonize`) leads it like an app
                // does. Only one started since the oldest session that listens is looked at further.
                guard let oldest, TimeInterval(info.pbi_start_tvsec) >= oldest.timeIntervalSince1970 - 1,
                    !listeningPorts(pid).isEmpty
                else { continue }
            }
            guard let claude = processStrings(pid)?.environment["CLAUDE_PID"].flatMap({ pid_t($0) }), claude > 1
            else { continue }
            groups[GroupKey(claude: claude, group: pid_t(info.pbi_pgid)), default: []].append(pid)
        }
        var result: [pid_t: [Shell]] = [:]
        for (key, members) in groups {
            let roots = members.sorted()
            let started = roots.compactMap(startTime).min()
            // A reused pid is not the Claude that started them.
            if let started, let claudeStarted = startTime(key.claude), claudeStarted > started { continue }
            var tree: [pid_t] = []
            for root in roots where tree.count < subtreeCap { tree += subtree(of: root, stoppingAt: sessions) }
            let shell = Shell(
                pid: key.group,
                command: roots.compactMap(commandLine).joined(separator: " & "),
                program: tree.lazy.compactMap(name).first { !shellNames.contains($0) },
                ports: Array(Set(tree.flatMap(listeningPorts))).sorted(),
                startedAt: started,
                outputPath: roots.lazy.compactMap(outputFile).first,
                detached: true
            )
            result[key.claude, default: []].append(shell)
        }
        return result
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

    /// The user's processes whose arguments pass `test` (one argument read per process).
    nonisolated static func processes(whereArguments test: ([String]) -> Bool) -> [pid_t] {
        let uid = getuid()
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return allProcesses().filter { pid in
            guard pid > 1, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_uid == uid,
                let args = arguments(pid)
            else { return false }
            return test(args)
        }
    }

    nonisolated private static func allProcesses() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var list = [pid_t](repeating: 0, count: Int(count) + 64)
        let found = proc_listallpids(&list, Int32(list.count * MemoryLayout<pid_t>.size))
        guard found > 0 else { return [] }
        return Array(list.prefix(min(Int(found), list.count)))
    }

    /// "node --watch server/index.js": the arguments with the program's directory dropped.
    nonisolated private static func commandLine(_ pid: pid_t) -> String? {
        guard var args = processStrings(pid)?.arguments, let first = args.first else { return nil }
        if first.hasPrefix("/") { args[0] = (first as NSString).lastPathComponent }
        let line = args.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return line.isEmpty ? nil : line
    }

    nonisolated private static func subtree(of root: pid_t, stoppingAt sessions: Set<pid_t> = []) -> [pid_t] {
        var found = [root]
        var index = 0
        while index < found.count, found.count < subtreeCap {
            for child in children(of: found[index]) where found.count < subtreeCap && !sessions.contains(child) {
                found.append(child)
            }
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

    nonisolated private static func arguments(_ pid: pid_t) -> [String]? {
        processStrings(pid)?.arguments
    }

    /// The process's argv and environment (`KERN_PROCARGS2`), same user only.
    nonisolated private static func processStrings(_ pid: pid_t) -> (
        arguments: [String], environment: [String: String]
    )? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        // Layout: argc, exec path, NUL padding, argc NUL-terminated arguments, then the environment.
        var index = MemoryLayout<Int32>.size
        while index < size, buffer[index] != 0 { index += 1 }
        var strings: [String] = []
        while index < size {
            while index < size, buffer[index] == 0 { index += 1 }
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            if start < index { strings.append(String(decoding: buffer[start..<index], as: UTF8.self)) }
        }
        // A program that sets its own title (npm) writes it over its arguments, padded with spaces
        // to their old length: one string stands where `argc` were.
        var argumentCount = min(Int(argc), strings.count)
        if argc > 1, let first = strings.first, first.hasSuffix(" ") {
            argumentCount = 1
            strings[0] = first.trimmingCharacters(in: .whitespaces)
        }
        let args = Array(strings.prefix(argumentCount))
        var environment: [String: String] = [:]
        for string in strings.dropFirst(argumentCount) {
            guard let (name, value) = variable(string) else { continue }
            if environment[name] == nil { environment[name] = value }
        }
        return (args, environment)
    }

    /// "CLAUDE_PID=65714" as a name and value; nil for anything else (the kernel's lowercase
    /// `executable_path=` entries included).
    nonisolated static func variable(_ string: String) -> (String, String)? {
        guard let equals = string.firstIndex(of: "="), equals != string.startIndex else { return nil }
        let name = string[..<equals]
        guard name.first.map({ $0 == "_" || ($0.isASCII && $0.isUppercase) }) == true,
            name.allSatisfy({ $0 == "_" || ($0.isASCII && ($0.isUppercase || $0.isNumber)) })
        else { return nil }
        return (String(name), String(string[string.index(after: equals)...]))
    }
}
