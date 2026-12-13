import Foundation

/// Subagents of a Claude session, read from `<session>/subagents/agent-<id>.meta.json` and the
/// transcript beside it. A transcript can be tens of megabytes, so only its first line (the prompt)
/// and its last 64 KiB (the latest step) are read, and both are cached by size and modification date.
enum ClaudeSubagents {
    struct Subagent: Identifiable, Equatable, Sendable {
        enum State: Equatable, Sendable { case running, finished, stopped }

        let id: String
        /// "Explore", "general-purpose", a custom agent's name.
        let type: String
        /// The short description Claude gave the task.
        let description: String
        let model: String?
        /// Started with `run_in_background`; the session can go idle while it runs.
        let background: Bool
        let state: State
        let startedAt: Date?
        /// The transcript's (or meta's) last write: the latest step, or when it ended.
        let lastActivity: Date
        /// The latest step: "Bash  pnpm test", "Edit  App.tsx", or the start of its last message.
        let activity: String?
        let transcriptPath: String

        var isRunning: Bool { state == .running }

        /// "Opus 5.5" from "claude-opus-5-5"; dated suffixes dropped.
        var modelLabel: String? {
            // A fork runs on its parent's model ("inherit").
            guard let model, !model.isEmpty, model != "inherit" else { return nil }
            var parts = model.split(separator: "-").map(String.init)
            if parts.first == "claude" { parts.removeFirst() }
            parts.removeAll { $0.count >= 6 && $0.allSatisfy(\.isNumber) }
            guard let family = parts.first else { return model }
            let version = parts.dropFirst().joined(separator: ".")
            let name = family.prefix(1).uppercased() + family.dropFirst()
            return version.isEmpty ? name : "\(name) \(version)"
        }
    }

    /// Running subagents beyond this age without a write are treated as gone (same rule as the count),
    /// unless they wait on a tool call (`isLive`).
    static let staleAfter: TimeInterval = 600
    /// A subagent inside one tool call (a long build or test run) writes nothing until it returns.
    /// Its last entry is the call; it counts as running this long after it.
    static let toolCallLimit: TimeInterval = 3 * 3600

    /// The tool call a transcript ends in: its tool's name and when it was made.
    struct PendingCall: Equatable, Sendable {
        var tool: String
        var at: Date?
    }

    /// A running subagent (no `finished` or `stoppedByUser`) is live: written in the last
    /// `staleAfter`, or still inside a tool call that this process started (a call from before the
    /// process started belongs to an interrupted run) and younger than `toolCallLimit`. A Bash call
    /// also needs a shell of the session started for it, so a call that died without a result
    /// does not hold the session for hours.
    nonisolated static func isLive(
        last: Date, now: Date, transcript: URL, transcriptModified: Date?, since processStart: Date?,
        shellStarts: [Date] = []
    ) -> Bool {
        let age = now.timeIntervalSince(last)
        if age < staleAfter { return true }
        guard age < toolCallLimit, let transcriptModified else { return false }
        if let processStart, transcriptModified < processStart { return false }
        guard let call = pendingCall(transcript, modified: transcriptModified) else { return false }
        return holds(call, shellStarts: shellStarts)
    }

    /// Pure: a pending call still holds its subagent.
    nonisolated static func holds(_ call: PendingCall, shellStarts: [Date]) -> Bool {
        guard call.tool == "Bash" else { return true }
        guard let at = call.at else { return !shellStarts.isEmpty }
        return shellStarts.contains { $0 >= at.addingTimeInterval(-5) }
    }

    nonisolated(unsafe) private static var toolCalls: [String: (modified: Date, call: PendingCall?)] = [:]

    /// The transcript's last message is the assistant's, with a `tool_use` and nothing after it.
    nonisolated static func pendingCall(_ url: URL, modified: Date) -> PendingCall? {
        lock.lock()
        let cached = toolCalls[url.path]
        lock.unlock()
        if let cached, cached.modified == modified { return cached.call }
        let call = lastMessage(url).flatMap(pendingCall)
        lock.lock()
        if toolCalls.count > 200 { toolCalls.removeAll() }
        toolCalls[url.path] = (modified, call)
        lock.unlock()
        return call
    }

    /// The last `user` or `assistant` entry in the transcript's final 64 KiB.
    nonisolated private static func lastMessage(_ url: URL) -> [String: Any]? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return nil }
        let window: UInt64 = 64 * 1024
        try? handle.seek(toOffset: size > window ? size - window : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() {
            guard let entry = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                let type = entry["type"] as? String
            else { continue }
            if type == "user" || type == "assistant" { return entry }
        }
        return nil
    }

    nonisolated(unsafe) private static let timestampFormat: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    nonisolated static func pendingCall(_ entry: [String: Any]) -> PendingCall? {
        guard entry["type"] as? String == "assistant", let message = entry["message"] as? [String: Any],
            let content = message["content"] as? [[String: Any]],
            let use = content.last(where: { $0["type"] as? String == "tool_use" })
        else { return nil }
        lock.lock()
        let at = (entry["timestamp"] as? String).flatMap { timestampFormat.date(from: $0) }
        lock.unlock()
        return PendingCall(tool: use["name"] as? String ?? "", at: at)
    }

    /// Finished subagents are listed for this long after they end, at most `recentLimit` of them.
    static let recentFor: TimeInterval = 30 * 60
    static let recentLimit = 4

    /// Running subagents first (oldest first), then the latest finished ones.
    nonisolated static func list(
        sessionId: String, cwd: String, since processStart: Date? = nil, shellStarts: [Date] = [], now: Date = Date()
    ) -> [Subagent] {
        guard let dir = ClaudeSessionFiles.subagentDirectory(sessionId: sessionId, cwd: cwd) else { return [] }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
        var running: [Subagent] = []
        var ended: [Subagent] = []
        for name in names where name.hasSuffix(".meta.json") {
            let metaURL = dir.appendingPathComponent(name)
            guard let metaModified = ClaudeSessionFiles.modificationDate(metaURL) else { continue }
            // Long-finished subagents cost one stat.
            let base = String(name.dropLast(".meta.json".count))
            let transcript = dir.appendingPathComponent(base + ".jsonl")
            let transcriptModified = ClaudeSessionFiles.modificationDate(transcript)
            let last = max(metaModified, transcriptModified ?? .distantPast)
            guard now.timeIntervalSince(last) < max(recentFor, toolCallLimit),
                let meta = meta(metaURL, modified: metaModified)
            else {
                continue
            }
            let state: Subagent.State =
                meta.finished == true ? .finished : meta.stoppedByUser == true ? .stopped : .running
            if state != .running, now.timeIntervalSince(last) >= recentFor { continue }
            if state == .running,
                !isLive(
                    last: last, now: now, transcript: transcript, transcriptModified: transcriptModified,
                    since: processStart, shellStarts: shellStarts)
            {
                continue
            }
            let tail = transcriptModified.flatMap { summary(transcript, modified: $0) }
            let id = base.hasPrefix("agent-") ? String(base.dropFirst("agent-".count)) : base
            let agent = Subagent(
                id: id,
                type: meta.agentType ?? "agent",
                description: meta.description ?? "",
                model: meta.model,
                background: meta.requestShape == "background",
                state: state,
                startedAt: tail?.startedAt,
                lastActivity: last,
                activity: tail?.activity,
                transcriptPath: transcript.path
            )
            if state == .running { running.append(agent) } else { ended.append(agent) }
        }
        running.sort { ($0.startedAt ?? $0.lastActivity) < ($1.startedAt ?? $1.lastActivity) }
        ended.sort { $0.lastActivity > $1.lastActivity }
        return running + ended.prefix(recentLimit)
    }

    // MARK: - Meta

    private struct Meta: Decodable {
        let agentType: String?
        let description: String?
        let model: String?
        let requestShape: String?
        let finished: Bool?
        let stoppedByUser: Bool?
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var metas: [String: (modified: Date, meta: Meta)] = [:]
    nonisolated(unsafe) private static var summaries: [String: (modified: Date, summary: Summary)] = [:]

    private static func meta(_ url: URL, modified: Date) -> Meta? {
        lock.lock()
        let cached = metas[url.path]
        lock.unlock()
        if let cached, cached.modified == modified { return cached.meta }
        guard let data = try? Data(contentsOf: url), let meta = try? JSONDecoder().decode(Meta.self, from: data)
        else { return nil }
        lock.lock()
        if metas.count > 400 { metas.removeAll() }
        metas[url.path] = (modified, meta)
        lock.unlock()
        return meta
    }

    // MARK: - Transcript

    struct Summary: Equatable {
        var startedAt: Date?
        var prompt: String?
        var activity: String?
    }

    private static func summary(_ url: URL, modified: Date) -> Summary? {
        lock.lock()
        let cached = summaries[url.path]
        lock.unlock()
        if let cached, cached.modified == modified { return cached.summary }
        // The head never changes, so it is kept from the previous summary.
        var summary = cached?.summary ?? head(url)
        // Large request records can fill the end of a transcript; look further back only then.
        summary.activity = nil
        for bytes in [64 * 1024, 1024 * 1024] {
            if let last = ClaudeTranscript.steps(ClaudeTranscript.tail(url.path, bytes: bytes)).last {
                summary.activity = last.line
                break
            }
        }
        lock.lock()
        if summaries.count > 200 { summaries.removeAll() }
        summaries[url.path] = (modified, summary)
        lock.unlock()
        return summary
    }

    private static func head(_ url: URL) -> Summary {
        guard let first = ClaudeTranscript.firstLine(url.path),
            let object = try? JSONSerialization.jsonObject(with: first) as? [String: Any]
        else { return Summary() }
        let message = object["message"] as? [String: Any]
        return Summary(
            startedAt: (object["timestamp"] as? String).flatMap(ClaudeTranscript.date),
            prompt: ClaudeTranscript.text(message?["content"]),
            activity: nil
        )
    }
}

/// Reading Claude transcripts (JSON lines) for display: steps, prompt, times.
enum ClaudeTranscript {
    struct Step: Identifiable, Equatable {
        enum Kind: Equatable { case tool, text, result, error }

        let id: String
        let kind: Kind
        /// Tool name for a tool step.
        let title: String?
        let detail: String
        let at: Date?

        /// One line for a row: "Bash  pnpm test", or the message's first line.
        var line: String {
            let first = detail.split(separator: "\n", omittingEmptySubsequences: true).first.map(String.init) ?? ""
            guard let title else { return first }
            return first.isEmpty ? title : "\(title)  \(first)"
        }
    }

    /// The last `bytes` of a file, starting at a whole line.
    static func tail(_ path: String, bytes: Int) -> Data {
        guard let handle = FileHandle(forReadingAtPath: path) else { return Data() }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(bytes) ? size - UInt64(bytes) : 0
        try? handle.seek(toOffset: start)
        var data = (try? handle.readToEnd()) ?? Data()
        if start > 0, let newline = data.firstIndex(of: 0x0A) { data = data[(newline + 1)...] }
        return Data(data)
    }

    /// The first line, read in 64 KiB pieces up to 1 MiB (a long prompt is one line).
    static func firstLine(_ path: String) -> Data? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        var data = Data()
        while data.count < 1024 * 1024 {
            guard let chunk = try? handle.read(upToCount: 64 * 1024), !chunk.isEmpty else { break }
            if let newline = chunk.firstIndex(of: 0x0A) {
                data.append(chunk[..<newline])
                return data
            }
            data.append(chunk)
        }
        return data.isEmpty ? nil : data
    }

    /// Tool calls, tool failures and messages in order. Tool results that succeeded are left out.
    static func steps(_ data: Data) -> [Step] {
        var steps: [Step] = []
        let assistant = Data("\"type\":\"assistant\"".utf8)
        let user = Data("\"type\":\"user\"".utf8)
        for line in data.split(separator: 0x0A) {
            // Only conversation entries; request records and attachments are skipped before parsing.
            guard line.range(of: assistant) != nil || line.range(of: user) != nil,
                let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                ["assistant", "user"].contains(object["type"] as? String ?? ""),
                let message = object["message"] as? [String: Any]
            else { continue }
            let at = (object["timestamp"] as? String).flatMap(date)
            let uuid = object["uuid"] as? String ?? UUID().uuidString
            let role = message["role"] as? String
            guard let blocks = message["content"] as? [[String: Any]] else {
                if role == "user", let text = text(message["content"]), !text.isEmpty, steps.isEmpty == false {
                    steps.append(Step(id: uuid, kind: .result, title: "Message", detail: text, at: at))
                }
                continue
            }
            for (index, block) in blocks.enumerated() {
                let id = "\(uuid)-\(index)"
                switch block["type"] as? String {
                case "tool_use" where role == "assistant":
                    let name = block["name"] as? String ?? "Tool"
                    let input = block["input"] as? [String: Any] ?? [:]
                    steps.append(Step(id: id, kind: .tool, title: name, detail: preview(input), at: at))
                case "text" where role == "assistant":
                    let text = (block["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { steps.append(Step(id: id, kind: .text, title: nil, detail: text, at: at)) }
                case "tool_result" where block["is_error"] as? Bool == true:
                    let text = self.text(block["content"]) ?? "Failed"
                    steps.append(Step(id: id, kind: .error, title: "Failed", detail: text, at: at))
                default:
                    continue
                }
            }
        }
        return steps
    }

    /// The most telling input of a tool call.
    static func preview(_ input: [String: Any]) -> String {
        for key in ["command", "file_path", "path", "pattern", "url", "query", "description", "prompt", "skill"] {
            guard let value = input[key] as? String, !value.isEmpty else { continue }
            if key == "file_path" || key == "path" {
                let home = NSHomeDirectory()
                return value.hasPrefix(home) ? "~" + value.dropFirst(home.count) : value
            }
            return value
        }
        return ""
    }

    /// Plain text of a message content: a string, or the text blocks of an array.
    static func text(_ content: Any?) -> String? {
        if let string = content as? String { return string.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard let blocks = content as? [[String: Any]] else { return nil }
        let joined = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
        return joined.isEmpty ? nil : joined.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated(unsafe) private static let isoFractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    nonisolated(unsafe) private static let iso = ISO8601DateFormatter()

    static func date(_ raw: String) -> Date? {
        isoFractional.date(from: raw) ?? iso.date(from: raw)
    }
}
