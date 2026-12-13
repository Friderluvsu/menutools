import Foundation

/// One live Claude Code process, read from `~/.claude/sessions/<pid>.json`.
struct ClaudeSession: Identifiable, Equatable, Sendable {
    let pid: pid_t
    let sessionId: String
    let name: String
    let project: String
    /// Working directory the session was started in.
    let cwd: String
    /// Claude's main-loop word: "idle", "busy", "waiting". Idle while a subagent runs.
    let status: String
    /// Why the main loop is paused, e.g. "input needed". Nil while it is generating.
    let waitingFor: String?
    /// Unfinished `subagents/*.meta.json` under the transcript dir. Main can be idle then.
    let activeSubagents: Int
    /// Background commands Claude is waiting on while its main loop is idle (`ClaudeBackgroundJobs`).
    var backgroundJobs: Int = 0
    /// Background commands listening on a port (servers); they never keep the session working.
    var backgroundServers: Int = 0
    /// Every command shell Claude has open, background or not, oldest first.
    var shells: [ClaudeBackgroundJobs.Shell] = []
    /// Running subagents, then the ones that ended in the last 30 minutes (`ClaudeSubagents`).
    var subagents: [ClaudeSubagents.Subagent] = []
    let kind: String
    let entrypoint: String
    let version: String?
    let startedAt: Date?
    /// When Claude last changed `status` (`statusUpdatedAt`): when a wait or an idle began.
    var statusChangedAt: Date? = nil
    /// Stopped with Ctrl-Z (`SSTOP`): the file keeps its last status, but nothing runs.
    var suspended = false
    /// A background session (`claude --bg`, `kind` "bg"): no terminal; `claude attach <jobId>` opens it.
    var jobId: String? = nil

    var isBackground: Bool { kind.lowercased() == "bg" }

    /// `claude attach 7b0aad1e` for a background session.
    var attachCommand: String? {
        guard isBackground, let id = ClaudeBackgroundAttach.attachID(jobId: jobId, sessionId: sessionId) else {
            return nil
        }
        return "claude attach \(id)"
    }

    var id: String { "\(pid)" }

    var hasActiveWork: Bool { activeSubagents > 0 }

    /// "1 subagent running", "7 subagents running"; nil when none.
    var subagentsText: String? {
        guard activeSubagents > 0 else { return nil }
        return "\(activeSubagents) subagent\(activeSubagents == 1 ? "" : "s") running"
    }

    /// "1 shell", "2 shells · :3000 :5173"; nil when none.
    var shellsText: String? {
        guard !shells.isEmpty else { return nil }
        let ports = shells.flatMap(\.ports)
        let head = "\(shells.count) shell\(shells.count == 1 ? "" : "s")"
        return ports.isEmpty ? head : head + " · " + ports.map { ":\($0)" }.joined(separator: " ")
    }

    var needsInput: Bool {
        if suspended { return false }
        let reason = (waitingFor ?? "").lowercased()
        return reason.contains("input") || reason.contains("permission") || status.lowercased() == "waiting"
    }

    /// Main is generating, or waiting on a subagent / other delegated work.
    var isWorking: Bool {
        if suspended || needsInput { return false }
        if hasActiveWork || backgroundJobs > 0 { return true }
        switch status.lowercased() {
        case "busy", "running", "working": return true
        default: return false
        }
    }

    /// The thing the row should shout: "Input needed", "Running", otherwise the status word.
    var statusTitle: String {
        if suspended { return "Suspended" }
        if needsInput {
            if let waitingFor, !waitingFor.isEmpty { return Self.leadingCapital(waitingFor) }
            return "Input needed"
        }
        if isWorking {
            let generating = ["busy", "running", "working"].contains(status.lowercased())
            if !generating, !hasActiveWork, backgroundJobs > 0 {
                return backgroundJobs == 1
                    ? "Waiting on a background job" : "Waiting on \(backgroundJobs) background jobs"
            }
            return "Running"
        }
        if let waitingFor, !waitingFor.isEmpty { return Self.leadingCapital(waitingFor) }
        // At the prompt with only a background server left running (Claude says `shell`).
        if status.lowercased() == "shell" { return backgroundServers > 0 ? "Idle, server running" : "Idle" }
        if status.isEmpty { return "Live" }
        return Self.leadingCapital(status)
    }

    var shortCwd: String {
        let home = NSHomeDirectory()
        if cwd.hasPrefix(home) { return "~" + cwd.dropFirst(home.count) }
        return cwd
    }

    func uptime(now: Date) -> String {
        guard let startedAt else { return "—" }
        let seconds = Int(now.timeIntervalSince(startedAt))
        if seconds < 60 { return "now" }
        return AIResetFormatter.short(until: now.addingTimeInterval(TimeInterval(seconds)), now: now)
    }

    var tooltip: String {
        var lines = [name, cwd, statusTitle]
        if let subagentsText { lines.append(subagentsText) }
        if let shellsText { lines.append(shellsText) }
        if !isWorking, !status.isEmpty, Self.leadingCapital(status).caseInsensitiveCompare(statusTitle) != .orderedSame
        {
            lines.append(Self.leadingCapital(status))
        }
        var meta = [String]()
        if !kind.isEmpty { meta.append(Self.leadingCapital(kind)) }
        if !entrypoint.isEmpty { meta.append(entrypoint.lowercased() == "cli" ? "CLI" : entrypoint) }
        if let version, !version.isEmpty { meta.append(version) }
        if !meta.isEmpty { lines.append(meta.joined(separator: " · ")) }
        lines.append("pid \(pid)")
        lines.append(sessionId)
        return lines.joined(separator: "\n")
    }

    private static func leadingCapital(_ raw: String) -> String {
        guard let first = raw.first else { return raw }
        return first.uppercased() + raw.dropFirst()
    }

    static let samples: [ClaudeSession] = [
        ClaudeSession(
            pid: 83592,
            sessionId: "11111111-2222-4333-8444-555555555555",
            name: "salesiq-fd",
            project: "salesiq",
            cwd: "/Users/me/projects/salesiq",
            status: "waiting",
            waitingFor: "input needed",
            activeSubagents: 0,
            kind: "interactive",
            entrypoint: "cli",
            version: "2.1.316",
            startedAt: Date(timeIntervalSinceNow: -35 * 60)
        ),
        ClaudeSession(
            pid: 12004,
            sessionId: "66666666-7777-4888-8999-aaaaaaaaaaaa",
            name: "menutools",
            project: "menutools",
            cwd: "/Users/me/projects/menutools",
            status: "idle",
            waitingFor: nil,
            activeSubagents: 7,
            shells: [
                ClaudeBackgroundJobs.Shell(
                    pid: 12010, command: "pnpm dev", program: "node", ports: [5173],
                    startedAt: Date(timeIntervalSinceNow: -6 * 60), outputPath: "/tmp/claude/tasks/b1.output"),
                ClaudeBackgroundJobs.Shell(
                    pid: 12020, command: "swift test --parallel 2>&1 | tail -40", program: "swift-test", ports: [],
                    startedAt: Date(timeIntervalSinceNow: -50), outputPath: "/tmp/claude/tasks/b2.output"),
            ],
            subagents: [
                .sample("a1", "Explore", "Find where panel height is measured", "Grep  measuredHeight", -5 * 60),
                .sample(
                    "a2", "general-purpose", "Port the shell list to Codex rows",
                    "Edit  ~/projects/menutools/Sources/MenuTools/Views/Components/CodexSessionsCard.swift", -3 * 60),
                .sample(
                    "a3", "Plan", "Plan the settings page split", "Read  ~/projects/menutools/docs/AGENT_GUIDE.md", -40),
                .sample("a5", "Explore", "List every caller of SessionUsage", "Grep  detailLines", -4 * 60),
                .sample(
                    "a6", "general-purpose", "Write tests for the shell parser",
                    "Bash  swift test --filter ClaudeBackgroundJobs", -2 * 60),
                .sample(
                    "a7", "Explore", "Find the popover height limit",
                    "Read  ~/projects/menutools/Sources/MenuTools/App/PopoverController.swift", -90),
                .sample(
                    "a8", "general-purpose", "Draft the release notes", "Write  ~/projects/menutools/CHANGELOG.md", -20),
                .sample(
                    "a4", "Explore", "Check how Terax reads transcripts",
                    "Found it in agent_chat.rs, the parser keeps 200 items.", -12 * 60, done: true),
            ],
            kind: "interactive",
            entrypoint: "cli",
            version: "2.1.316",
            startedAt: Date(timeIntervalSinceNow: -8 * 60)
        ),
        // Idle with no finish: folds under "+1 idle".
        ClaudeSession(
            pid: 12101,
            sessionId: "12121212-3434-4565-8787-909090909090",
            name: "translator-5f",
            project: "translator",
            cwd: "/Users/me/projects/translator",
            status: "idle",
            waitingFor: nil,
            activeSubagents: 0,
            kind: "interactive",
            entrypoint: "cli",
            version: "2.1.316",
            startedAt: Date(timeIntervalSinceNow: -17 * 60)
        ),
        // Finished run: the preview marks it Done.
        ClaudeSession(
            pid: 12077,
            sessionId: "bbbbbbbb-cccc-4ddd-8eee-ffffffffffff",
            name: "refactor build script",
            project: "menutools",
            cwd: "/Users/me/projects/menutools",
            status: "idle",
            waitingFor: nil,
            activeSubagents: 0,
            kind: "interactive",
            entrypoint: "cli",
            version: "2.1.316",
            startedAt: Date(timeIntervalSinceNow: -26 * 60)
        ),
    ]
}

extension ClaudeSubagents.Subagent {
    /// Preview rows only.
    static func sample(
        _ id: String, _ type: String, _ description: String, _ activity: String, _ started: TimeInterval,
        done: Bool = false
    ) -> Self {
        Self(
            id: id, type: type, description: description, model: "claude-opus-5-5", background: id != "a3",
            state: done ? .finished : .running, startedAt: Date(timeIntervalSinceNow: started),
            lastActivity: Date(timeIntervalSinceNow: done ? -2 * 60 : -4), activity: activity,
            transcriptPath: "/tmp/claude/agent-\(id).jsonl")
    }
}

enum ClaudeSessionFiles {
    /// `$CLAUDE_CONFIG_DIR/sessions`, or `~/.claude/sessions`.
    static var directory: URL {
        let root =
            ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".claude")
        return URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("sessions", isDirectory: true)
    }

    /// Sessions whose pid is still a live Claude Code process. Needs-input, then working, then idle.
    static func load() -> [ClaudeSession] {
        let dir = directory
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return [] }
        var sessions: [ClaudeSession] = []
        var seen = Set<String>()
        var live: [RawSession] = []
        for name in names where name.hasSuffix(".json") {
            let url = dir.appendingPathComponent(name)
            seen.insert(url.path)
            guard let raw = cachedRaw(url), ProcessLookup.isLiveClaude(raw.pid), raw.isSameProcess() else { continue }
            live.append(raw)
        }
        // One process scan per load, and none without a live session. A session started from
        // another session's shell is a session, never that one's detached process.
        let oldest = live.compactMap { ProcessLookup.startTime($0.pid) }.min()
        let detached =
            live.isEmpty ? [:] : ClaudeBackgroundJobs.detachedShells(excluding: Set(live.map(\.pid)), since: oldest)
        for raw in live {
            sessions.append(raw.session(detached: detached[raw.pid] ?? []))
        }
        pruneRawCache(keeping: seen)
        return sessions.sorted { lhs, rhs in
            if lhs.needsInput != rhs.needsInput { return lhs.needsInput }
            if lhs.isWorking != rhs.isWorking { return lhs.isWorking }
            return (lhs.startedAt ?? .distantPast) > (rhs.startedAt ?? .distantPast)
        }
    }

    /// Claude's session JSON is the main loop only (`idle` / `busy` / `waiting`).
    /// Subagents live under `projects/<cwd-as-dashes>/<sessionId>/subagents/*.meta.json`.
    /// A meta without `finished` is only active work if it was not stopped by the user (Esc leaves
    /// no `finished`) and it is live by `ClaudeSubagents.isLive`: stale metas from an interrupted or
    /// resumed session would otherwise keep the session Running forever.
    static func activeSubagentCount(
        sessionId: String, cwd: String, since processStart: Date? = nil, shellStarts: [Date] = []
    ) -> Int {
        guard let dir = subagentDirectory(sessionId: sessionId, cwd: cwd) else { return 0 }
        let names = metaNames(in: dir)
        let now = Date()
        var count = 0
        for name in names where name.hasSuffix(".meta.json") {
            let url = dir.appendingPathComponent(name)
            // Stat every meta (cheap): a finished subagent can be resumed and its meta rewritten.
            guard let modified = modificationDate(url), let meta = cachedMeta(url, modified: modified),
                meta.finished != true, meta.stoppedByUser != true
            else { continue }
            let transcript = dir.appendingPathComponent(String(name.dropLast(".meta.json".count)) + ".jsonl")
            let transcriptModified = modificationDate(transcript)
            let lastActivity = max(modified, transcriptModified ?? .distantPast)
            if ClaudeSubagents.isLive(
                last: lastActivity, now: now, transcript: transcript, transcriptModified: transcriptModified,
                since: processStart, shellStarts: shellStarts)
            {
                count += 1
            }
        }
        return count
    }

    /// Plain `stat` (no extended-attribute lookups, unlike `attributesOfItem` / resource values).
    static func modificationDate(_ url: URL) -> Date? {
        var info = stat()
        guard stat(url.path, &info) == 0 else { return nil }
        return Date(
            timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
    }

    /// Session files decoded once per modification date; the 2 s tick only stats them.
    nonisolated(unsafe) private static var rawCache: [String: (modified: Date, raw: RawSession)] = [:]

    private static func cachedRaw(_ url: URL) -> RawSession? {
        guard let modified = modificationDate(url) else { return nil }
        metaLock.lock()
        let cached = rawCache[url.path]
        metaLock.unlock()
        if let cached, cached.modified == modified { return cached.raw }
        // Claude rewrites the file in place, so a read can land on half of it: keep the last good copy
        // until the next write, instead of dropping the session (and its Done) for a poll.
        guard let data = try? Data(contentsOf: url), let raw = try? JSONDecoder().decode(RawSession.self, from: data)
        else { return cached?.raw }
        metaLock.lock()
        rawCache[url.path] = (modified, raw)
        metaLock.unlock()
        return raw
    }

    static func procStartDateForCheck(_ text: String) -> Date? { RawSession.procStartDate(text) }

    private static func pruneRawCache(keeping paths: Set<String>) {
        metaLock.lock()
        if rawCache.count > paths.count { rawCache = rawCache.filter { paths.contains($0.key) } }
        metaLock.unlock()
    }

    /// Meta file names per subagent folder, re-listed only when the folder's modification date moves.
    nonisolated(unsafe) private static var listingCache: [String: (modified: Date, names: [String])] = [:]

    private static func metaNames(in dir: URL) -> [String] {
        guard let modified = modificationDate(dir) else { return [] }
        metaLock.lock()
        let cached = listingCache[dir.path]
        metaLock.unlock()
        if let cached, cached.modified == modified { return cached.names }
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasSuffix(".meta.json") }
        metaLock.lock()
        if listingCache.count > 200 { listingCache.removeAll() }
        listingCache[dir.path] = (modified, names)
        metaLock.unlock()
        return names
    }

    /// Decoded metas by path, reused while the file's modification date is unchanged (polled every 2 s).
    private static let metaLock = NSLock()
    nonisolated(unsafe) private static var metaCache: [String: (modified: Date, meta: SubagentMeta)] = [:]
    nonisolated(unsafe) private static var directoryCache: [String: URL] = [:]
    nonisolated(unsafe) private static var missedAt: [String: Date] = [:]

    private static func cachedMeta(_ url: URL, modified: Date) -> SubagentMeta? {
        metaLock.lock()
        let cached = metaCache[url.path]
        metaLock.unlock()
        if let cached, cached.modified == modified { return cached.meta }
        guard let data = try? Data(contentsOf: url), let meta = try? JSONDecoder().decode(SubagentMeta.self, from: data)
        else { return nil }
        metaLock.lock()
        if metaCache.count > 400 { metaCache.removeAll() }
        metaCache[url.path] = (modified, meta)
        metaLock.unlock()
        return meta
    }

    static func subagentDirectory(sessionId: String, cwd: String) -> URL? {
        metaLock.lock()
        let known = directoryCache[sessionId]
        let missed = missedAt[sessionId]
        metaLock.unlock()
        if let known { return known }
        let projects = directory.deletingLastPathComponent().appendingPathComponent("projects", isDirectory: true)
        // Claude Code turns every character other than a letter or digit into "-".
        let encoded = String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
        var candidates = [encoded, cwd.replacingOccurrences(of: "/", with: "-")]
        var found: URL?
        var isDir: ObjCBool = false
        for name in candidates {
            let url = projects.appendingPathComponent(name, isDirectory: true)
                .appendingPathComponent(sessionId, isDirectory: true)
                .appendingPathComponent("subagents", isDirectory: true)
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                found = url
                break
            }
        }
        // The expected folders cost two stats and are looked at on every read, so the first subagent
        // shows at once. Listing every project (a cwd encoded differently) waits 10 s after a miss.
        let scans = missed.map { Date().timeIntervalSince($0) >= 10 } ?? true
        if found == nil, scans {
            candidates = (try? FileManager.default.contentsOfDirectory(atPath: projects.path)) ?? []
            for name in candidates {
                let url = projects.appendingPathComponent(name, isDirectory: true)
                    .appendingPathComponent(sessionId, isDirectory: true)
                    .appendingPathComponent("subagents", isDirectory: true)
                if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                    found = url
                    break
                }
            }
        }
        // Hits are kept; a missed scan is retried after 10 s (the folder appears with the first subagent).
        metaLock.lock()
        if directoryCache.count > 200 { directoryCache.removeAll() }
        if missedAt.count > 200 { missedAt.removeAll() }
        if let found {
            directoryCache[sessionId] = found
            missedAt[sessionId] = nil
        } else if scans {
            missedAt[sessionId] = Date()
        }
        metaLock.unlock()
        return found
    }
}

private struct SubagentMeta: Decodable {
    let finished: Bool?
    let stoppedByUser: Bool?
}

private struct RawSession: Decodable {
    let pid: Int32
    let sessionId: String
    let cwd: String?
    let startedAt: Double?
    let version: String?
    let kind: String?
    let entrypoint: String?
    let name: String?
    let status: String?
    let waitingFor: String?
    let statusUpdatedAt: Double?
    /// The process start as Claude saw it, in UTC (`Wed Dec  9 17:41:04 2026`).
    let procStart: String?
    let jobId: String?

    /// The pid still runs the process that wrote this file: a crashed session's file stays behind
    /// and its pid can be reused by another Claude. Files without `procStart` are trusted.
    func isSameProcess() -> Bool {
        guard let procStart, let written = Self.procStartDate(procStart), let started = ProcessLookup.startTime(pid)
        else { return true }
        return abs(written.timeIntervalSince(started)) < 3
    }

    nonisolated(unsafe) private static let procStartFormat: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        return formatter
    }()

    static func procStartDate(_ text: String) -> Date? {
        let single = text.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return procStartFormat.date(from: single)
    }

    func session(detached: [ClaudeBackgroundJobs.Shell]) -> ClaudeSession {
        let directory = cwd ?? ""
        let project = URL(fileURLWithPath: directory).lastPathComponent
        let trimmedName = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let started = startedAt.map { Date(timeIntervalSince1970: $0 / 1000) }
        // Only an idle main loop can be waiting on a background command; a busy one is working anyway.
        // Claude reports `shell` instead of `idle` while a command it started in the background runs,
        // server or not, so both are looked at.
        let idle = ["idle", "shell"].contains((status ?? "").lowercased())
        let shells = (ClaudeBackgroundJobs.shells(under: pid) + detached)
            .sorted { ($0.startedAt ?? .distantPast) < ($1.startedAt ?? .distantPast) }
        let background = idle ? ClaudeBackgroundJobs.count(shells) : ClaudeBackgroundJobs.Count()
        let shellStarts = shells.filter { !$0.detached }.compactMap(\.startedAt)
        return ClaudeSession(
            pid: pid,
            sessionId: sessionId,
            name: trimmedName.isEmpty ? (project.isEmpty ? sessionId : project) : trimmedName,
            project: project.isEmpty ? "—" : project,
            cwd: directory,
            status: status ?? "",
            waitingFor: waitingFor.flatMap { $0.isEmpty ? nil : $0 },
            activeSubagents: ClaudeSessionFiles.activeSubagentCount(
                sessionId: sessionId, cwd: directory, since: started, shellStarts: shellStarts),
            backgroundJobs: background.jobs,
            backgroundServers: background.servers,
            shells: shells,
            subagents: ClaudeSubagents.list(
                sessionId: sessionId, cwd: directory, since: started, shellStarts: shellStarts),
            kind: kind ?? "",
            entrypoint: entrypoint ?? "",
            version: version,
            startedAt: started,
            statusChangedAt: statusUpdatedAt.map { Date(timeIntervalSince1970: $0 / 1000) },
            suspended: ProcessLookup.isStopped(pid),
            jobId: jobId
        )
    }
}
