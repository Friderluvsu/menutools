import AppKit
import Foundation

/// A background session (`claude --bg`) runs under Claude's own daemon, not in a terminal. Opening it
/// shows the terminal where `claude attach` already runs for it, or opens a new Terminal window
/// that attaches.
enum ClaudeBackgroundAttach {
    /// The id `claude attach` takes: the job id, else the session id. Only `[A-Za-z0-9-]`, since it
    /// goes into a script.
    static func attachID(jobId: String?, sessionId: String) -> String? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-"))
        for candidate in [jobId, sessionId] {
            guard let candidate, !candidate.isEmpty, candidate.count <= 64,
                candidate.unicodeScalars.allSatisfy({ allowed.contains($0) && $0.isASCII })
            else { continue }
            return candidate
        }
        return nil
    }

    /// `claude attach <x>` names this session: its job id, session id (or a prefix of it), or name.
    static func attaches(_ args: [String], jobId: String?, sessionId: String, name: String) -> Bool {
        guard let index = args.firstIndex(of: "attach"), index > 0, index + 1 < args.count,
            (args[index - 1] as NSString).lastPathComponent.lowercased().hasPrefix("claude")
                || args[index - 1].contains("/claude/versions/")
        else { return false }
        let target = args[index + 1]
        guard !target.isEmpty else { return false }
        if target == jobId || target == name { return true }
        return target.count >= 8 && sessionId.hasPrefix(target)
    }

    @MainActor
    static func open(_ session: ClaudeSession, state: TeraxReveal.State) {
        Task.detached(priority: .userInitiated) {
            let attached = ClaudeBackgroundJobs.processes {
                attaches($0, jobId: session.jobId, sessionId: session.sessionId, name: session.name)
            }.first
            await MainActor.run {
                if let attached {
                    AppWindowFocus.revealTerminal(for: attached, state: state)
                } else {
                    openNewTerminal(session)
                }
            }
        }
    }

    @MainActor
    private static func openNewTerminal(_ session: ClaudeSession) {
        guard let id = attachID(jobId: session.jobId, sessionId: session.sessionId) else { return }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MenuTools/attach", isDirectory: true)
        let script = dir.appendingPathComponent("claude-attach-\(id).command")
        // An interactive login shell, so `claude` resolves on the PATH the user's terminal has.
        let text = "#!/bin/zsh -il\nexec claude attach \(id)\n"
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try text.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        } catch {
            return
        }
        NSWorkspace.shared.open(script)
    }
}
