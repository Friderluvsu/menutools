import Darwin
import Foundation

/// In-process queries on the kernel process table (no `pgrep`/zsh spawn).
enum ProcessLookup {
    /// Exact process-name match, same semantics as `pgrep -x`.
    /// `missRetry` > 0 skips the full process walk for that long after a miss (session pollers only).
    nonisolated static func isRunning(named name: String, missRetry: TimeInterval = 0) -> Bool {
        cachedMatch("name:" + name, missRetry: missRetry) { pid in
            var buffer = [CChar](repeating: 0, count: 64)
            return proc_name(pid, &buffer, UInt32(buffer.count)) > 0 && String(cString: buffer) == name
        }
    }

    /// Runs a binary directly (no zsh) and returns trimmed stdout+stderr; empty on launch failure.
    nonisolated static func output(of path: String, _ arguments: [String]) -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return ""
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Claude Code's binary is named after its version (`2.1.316`); the install path carries `claude`.
    /// When the process started; nil for a dead pid.
    nonisolated static func startTime(_ pid: pid_t) -> Date? {
        guard let info = kernelInfo(pid) else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        guard start.tv_sec > 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(start.tv_sec) + TimeInterval(start.tv_usec) / 1_000_000)
    }

    /// Stopped by a signal (Ctrl-Z in its terminal).
    nonisolated static func isStopped(_ pid: pid_t) -> Bool {
        kernelInfo(pid).map { Int32($0.kp_proc.p_stat) == SSTOP } ?? false
    }

    nonisolated private static func kernelInfo(_ pid: pid_t) -> kinfo_proc? {
        guard pid > 0 else { return nil }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0, info.kp_proc.p_pid == pid else {
            return nil
        }
        return info
    }

    nonisolated static func isLiveClaude(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        let hasClaudeComponent = { (full: String) in
            full.split(separator: "/").contains { $0.caseInsensitiveCompare("claude") == .orderedSame }
        }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        if proc_pidpath(pid, &path, UInt32(path.count)) > 0, hasClaudeComponent(String(cString: path)) { return true }
        // An update can move the running version's binary away (e.g. to ~/.Trash/2.1.326) while the
        // process keeps running; once the Trash is emptied `proc_pidpath` fails outright. The path it
        // was launched by (`~/.local/bin/claude`) still says so; a dead pid has no arguments.
        guard let launch = launchPaths(pid) else { return false }
        return launch.contains {
            hasClaudeComponent($0)
                || URL(fileURLWithPath: $0).lastPathComponent.caseInsensitiveCompare("claude") == .orderedSame
        }
    }

    /// The exec path and argv[0] the process was started with (`KERN_PROCARGS2`), same user only.
    nonisolated private static func launchPaths(_ pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        // Layout: argc (Int32), exec path, NUL padding, argv[0], ...
        var index = MemoryLayout<Int32>.size
        func nextString() -> String? {
            while index < size, buffer[index] == 0 { index += 1 }
            guard index < size else { return nil }
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            return String(decoding: buffer[start..<index], as: UTF8.self)
        }
        guard let execPath = nextString() else { return nil }
        return [execPath] + (nextString().map { [$0] } ?? [])
    }

    /// Codex CLI binary is named `codex` (mise shim or install dir). ChatGPT.app is not this.
    nonisolated static func isLiveCodex(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
        let full = String(cString: path)
        if full.contains("ChatGPT.app") { return false }
        return URL(fileURLWithPath: full).lastPathComponent.caseInsensitiveCompare("codex") == .orderedSame
    }

    nonisolated static func liveCodexPids() -> [pid_t] {
        pids(key: "codex") { isLiveCodex($0) }
    }

    /// Cursor's terminal agent runs as `node` from `~/.local/share/cursor-agent/versions/…`. The copy
    /// Cursor.app keeps for its own background worker lives under Application Support; skip it.
    nonisolated static func isCursorCLI(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
        let full = String(cString: path)
        if full.contains("/Library/Application Support/") { return false }
        return full.contains("/.local/share/cursor-agent/")
            || URL(fileURLWithPath: full).lastPathComponent == "cursor-agent"
    }

    nonisolated static func liveCursorCLIPids() -> [pid_t] {
        pids(key: "cursorcli") { isCursorCLI($0) }
    }

    /// The Antigravity CLI: a binary named `agy`, outside the IDE bundle.
    nonisolated static func liveAgyPids() -> [pid_t] {
        pids(key: "agy") { pid in
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
            let full = String(cString: path)
            return !full.contains(".app/")
                && URL(fileURLWithPath: full).lastPathComponent.caseInsensitiveCompare("agy") == .orderedSame
        }
    }

    /// Antigravity IDE (Electron) or the `agy` hub. A miss is trusted for 4 s, so the 2 s session
    /// poll does not walk the whole process table on every tick while Antigravity is closed.
    nonisolated static func isLiveAntigravity() -> Bool {
        cachedMatch("antigravity", missRetry: 4) { pid in
            var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
            guard proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { return false }
            let full = String(cString: path)
            // The IDE binary lives in "Antigravity IDE.app", so the component is not exactly "Antigravity".
            if full.split(separator: "/").contains(where: {
                $0.range(of: "antigravity", options: .caseInsensitive) != nil
            }) {
                return true
            }
            return URL(fileURLWithPath: full).lastPathComponent.caseInsensitiveCompare("agy") == .orderedSame
        }
    }

    // MARK: - Match cache

    /// Last pid that matched each query. Re-checking that one pid is a single syscall; the full
    /// walk (one `proc_pidpath` per process, ~800 on a busy Mac) runs only when it stops matching.
    nonisolated(unsafe) private static var matchedPid: [String: pid_t] = [:]
    nonisolated(unsafe) private static var missUntil: [String: Date] = [:]
    nonisolated private static let matchLock = NSLock()

    nonisolated private static func cachedMatch(
        _ key: String, missRetry: TimeInterval, _ matches: (pid_t) -> Bool
    ) -> Bool {
        matchLock.lock()
        let known = matchedPid[key]
        let quietUntil = missUntil[key]
        matchLock.unlock()

        if let known, matches(known) { return true }
        if known == nil, let quietUntil, quietUntil > Date() { return false }

        let found = firstPid(matching: matches)
        matchLock.lock()
        matchedPid[key] = found
        missUntil[key] = found == nil && missRetry > 0 ? Date().addingTimeInterval(missRetry) : nil
        matchLock.unlock()
        return found != nil
    }

    nonisolated private static func firstPid(matching: (pid_t) -> Bool) -> pid_t? {
        let capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0 else { return nil }
        var list = [pid_t](repeating: 0, count: capacity + 16)
        let count = Int(proc_listallpids(&list, Int32(list.count * MemoryLayout<pid_t>.size)))
        guard count > 0 else { return nil }
        return list.prefix(count).first { $0 > 0 && matching($0) }
    }

    /// Current working directory of a process, or nil if it is gone.
    nonisolated static func workingDirectory(_ pid: pid_t) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) > 0 else { return nil }
        return withUnsafeBytes(of: &info.pvi_cdir.vip_path) { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return nil }
            let path = String(cString: base)
            return path.isEmpty ? nil : path
        }
    }

    /// `kill(pid, 0)`, not `proc_pidpath`: the path lookup fails for a live process whose binary
    /// was deleted (an updated CLI whose old version was trashed and emptied).
    nonisolated static func isAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    /// Verdict per pid for each query. A tick lists the pids (one syscall) and classifies only pids
    /// not seen before; pids that matched are re-verified (one `proc_pidpath` each), so a reused pid
    /// is caught. The ~800-process `proc_pidpath` walk no longer runs on every 2 s session tick.
    nonisolated(unsafe) private static var verdicts: [String: (at: Date, map: [pid_t: Bool])] = [:]

    nonisolated private static func pids(key: String, matching: (pid_t) -> Bool) -> [pid_t] {
        let capacity = Int(proc_listallpids(nil, 0))
        guard capacity > 0 else { return [] }
        var list = [pid_t](repeating: 0, count: capacity + 16)
        let count = Int(proc_listallpids(&list, Int32(list.count * MemoryLayout<pid_t>.size)))
        guard count > 0 else { return [] }
        matchLock.lock()
        // Full re-walk every 30 s, so a pid that exec'd into a new binary after first sight is found
        // (a launcher script that execs the CLI); new pids are classified on the tick they appear.
        let cached = verdicts[key]
        let previous = (cached.map { Date().timeIntervalSince($0.at) < 30 } ?? false) ? cached!.map : [:]
        matchLock.unlock()
        var next: [pid_t: Bool] = [:]
        next.reserveCapacity(count)
        var result: [pid_t] = []
        for pid in list.prefix(count) where pid > 0 {
            let verdict: Bool
            if let old = previous[pid] { verdict = old ? matching(pid) : false } else { verdict = matching(pid) }
            next[pid] = verdict
            if verdict { result.append(pid) }
        }
        matchLock.lock()
        verdicts[key] = (previous.isEmpty ? Date() : cached?.at ?? Date(), next)
        matchLock.unlock()
        return result
    }

    /// Parent pid, or nil when the process is gone or is init.
    nonisolated static func parentPid(_ pid: pid_t) -> pid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let parent = info.kp_eproc.e_ppid
        return parent > 1 ? parent : nil
    }

    /// True when `pid` is `ancestor` or runs below it, within 16 parents.
    nonisolated static func descends(
        _ pid: pid_t, from ancestor: pid_t, parent: (pid_t) -> pid_t? = parentPid
    ) -> Bool {
        guard ancestor > 1 else { return false }
        var current = pid
        for _ in 0..<16 {
            if current == ancestor { return true }
            guard let next = parent(current), next != current else { return false }
            current = next
        }
        return false
    }
}
