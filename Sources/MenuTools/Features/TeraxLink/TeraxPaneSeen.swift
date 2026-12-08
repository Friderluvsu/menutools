import Foundation

/// Terax's `paneSeen`: the user saw the finished turn in the pane whose shell is that pid. Terax often
/// says so before MenuTools has registered the finish (Claude needs 3 s of idle plus a poll), so each
/// session manager keeps recent reports in memory, newest per shell, and a finish that matches one is
/// born checked. Pure; no AppKit.
enum TeraxPaneSeen {
    /// A report older than this no longer checks a finish registered after it.
    static let memory: TimeInterval = 60
    /// Shells remembered at once; the oldest report goes first.
    static let capacity = 32

    /// Reports still inside `memory`, at most `capacity`.
    static func pruned(_ seen: [pid_t: Date], now: Date) -> [pid_t: Date] {
        let fresh = seen.filter { now.timeIntervalSince($0.value) <= memory }
        guard fresh.count > capacity else { return fresh }
        let newest = fresh.sorted { $0.value > $1.value }.prefix(capacity)
        return Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
    }

    /// Adds the report for `shell` at `time` (the newest per shell wins) and drops stale ones.
    static func remember(_ seen: [pid_t: Date], shell: pid_t, at time: Date) -> [pid_t: Date] {
        var next = seen
        next[shell] = max(time, seen[shell] ?? .distantPast)
        return pruned(next, now: time)
    }

    /// A finish about to be registered for the agent process `pid`, whose run started at `runStart`,
    /// was already seen: a remembered report for a shell the process runs under, no older than
    /// `memory`, at or after the run's start. A run that started after the report is not covered.
    static func bornChecked(
        pid: pid_t?, runStart: Date?, seen: [pid_t: Date], now: Date, descends: (pid_t, pid_t) -> Bool
    ) -> Bool {
        guard let pid, let runStart else { return false }
        return seen.contains { shell, time in
            now.timeIntervalSince(time) <= memory && runStart <= time && descends(pid, shell)
        }
    }

    /// The agent process `pid` runs in the pane whose shell is `shell` (16 parents at most).
    nonisolated static func runs(
        _ pid: pid_t?, under shell: pid_t, parent: (pid_t) -> pid_t? = ProcessLookup.parentPid
    ) -> Bool {
        guard let pid else { return false }
        return ProcessLookup.descends(pid, from: shell, parent: parent)
    }
}
