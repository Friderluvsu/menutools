import Foundation

/// Checks for the pure rules behind Claude rows, run by `--claude-jobs-diagnose`.
enum ClaudeSessionRules {
    static func check() -> [(String, Bool)] {
        let strip = ClaudeBackgroundJobs.withoutTrailingRedirects
        let watch = ClaudeBackgroundJobs.isWatchCommand
        let t = Date(timeIntervalSince1970: 1_000_000)
        let bash = ClaudeSubagents.PendingCall(tool: "Bash", at: t)
        let job = "7b0aad1e"
        let sid = "1550d75c-b83e-4d23-98e4-c4f76cd32ca0"
        func attaches(_ args: [String]) -> Bool {
            ClaudeBackgroundAttach.attaches(args, jobId: job, sessionId: sid, name: "Next ticket")
        }
        return [
            ("redirects stripped", strip("sleep 900 > /tmp/out.txt 2>&1") == "sleep 900"),
            ("append and &> stripped", strip("npm run dev &>> log.txt") == "npm run dev"),
            ("middle redirect kept", strip("cat < in.txt | wc -l") == "cat < in.txt | wc -l"),
            ("only a redirect kept", strip("> out.txt") == "> out.txt"),
            ("quoted target kept", strip("echo 'a > b'") == "echo 'a > b'"),
            ("plain command kept", strip("python3 -m http.server 8000") == "python3 -m http.server 8000"),
            ("tsc -w watches", watch("npx tsc -w -p .")),
            ("tail -f watches", watch("tail -f /dev/null > out.txt 2>&1")),
            ("compose up watches", watch("docker compose up")),
            ("compose up -d does not", !watch("docker compose up -d")),
            ("sleep does not watch", !watch("sleep 900")),
            ("cargo test does not watch", !watch("cargo test --locked")),
            (
                "procStart parsed as UTC",
                ClaudeSessionFiles.procStartDateForCheck("Wed Dec  9 17:41:04 2026")
                    == ISO8601DateFormatter().date(from: "2026-12-09T17:41:04Z")
            ),
            ("non-Bash call holds", ClaudeSubagents.holds(.init(tool: "WebFetch", at: t), shellStarts: [])),
            ("Bash call with its shell holds", ClaudeSubagents.holds(bash, shellStarts: [t.addingTimeInterval(1)])),
            ("Bash call without a shell does not", !ClaudeSubagents.holds(bash, shellStarts: [])),
            (
                "Bash call with an older shell does not",
                !ClaudeSubagents.holds(bash, shellStarts: [t.addingTimeInterval(-60)])
            ),
            (
                "pending tool_use read",
                ClaudeSubagents.pendingCall([
                    "type": "assistant", "timestamp": "2026-12-09T17:41:04.000Z",
                    "message": ["content": [["type": "text"], ["type": "tool_use", "name": "Bash"]]],
                ])?.tool == "Bash"
            ),
            (
                "tool_result is not pending",
                ClaudeSubagents.pendingCall(["type": "user", "message": ["content": [["type": "tool_result"]]]]) == nil
            ),
            ("attach by job id", attaches(["claude", "attach", job])),
            ("attach by id prefix", attaches(["/usr/local/bin/claude", "attach", "1550d75c"])),
            ("attach by name", attaches(["claude", "attach", "Next ticket"])),
            ("attach other id ignored", !attaches(["claude", "attach", "deadbeef"])),
            ("not attach ignored", !attaches(["git", "attach", job])),
            ("attach id is the job id", ClaudeBackgroundAttach.attachID(jobId: job, sessionId: sid) == job),
            ("unsafe job id falls back", ClaudeBackgroundAttach.attachID(jobId: "x; rm -rf ~", sessionId: sid) == sid),
        ]
    }
}
