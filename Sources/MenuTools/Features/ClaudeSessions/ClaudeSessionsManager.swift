import AppKit
import Foundation
import SwiftUI
import UserNotifications

/// Live Claude Code sessions. The directory watcher and timer stay on after launch so a waiting chat can mark the menu bar with the panel closed.
@MainActor
final class ClaudeSessionsManager: ObservableObject {
    @Published private(set) var sessions: [ClaudeSession] = []
    /// Live sessions whose last run finished (Running → Idle) and that are not checked yet, keyed by
    /// session id (pid). Cleared when the row is checked, the session starts working again or its
    /// process exits.
    @Published private(set) var finished: [String: ClaudeFinish] = [:]
    /// Sessions idle inside the hold after a run that worked: not a finish yet, so every view keeps
    /// them running until the finish lands (or the hold ends without one), never idle in between.
    @Published private(set) var settling: Set<String> = []
    /// Tokens and estimated cost per live session (keyed by pid), summed from its transcript on
    /// background ticks. Empty until the first background read.
    @Published private(set) var usage: [String: SessionUsage] = [:]

    var hasUnseenFinished: Bool { !finished.isEmpty }

    private let previewMode: Bool
    private var timer: Timer?
    private var watchSource: DispatchSourceFileSystemObject?
    private var askedPermission = false
    private var panelOpen = false
    private var pollInterval: TimeInterval = 15
    /// Pids we already announced as needing input. Dropped when that process is seen not waiting.
    private var awaitingInput: Set<String> = []
    /// When each session's current run started (working or waiting on the user mid-run).
    private var runningSince: [String: Date] = [:]
    /// First read that saw the session idle after a run. A finish needs the idle to hold.
    private var idleSince: [String: Date] = [:]
    /// Runs in which the main loop or a subagent actually worked. A permission prompt that is
    /// rejected (waiting, then idle) is not a finished run.
    private var workedRuns: Set<String> = []
    /// Runs restored from disk at launch: MenuTools was not running for part of them, so their
    /// length is unknown.
    private var restoredRuns: Set<String> = []
    private var loading = false
    private var refreshAgain = false
    /// Bumped by every synchronous load, so an older background load that lands later is dropped.
    private var loadGeneration = 0
    private var usageLoading = false
    /// Recent Terax `paneSeen` reports, newest per shell, kept `TeraxPaneSeen.memory`. In memory only.
    private var seenShells: [pid_t: Date] = [:]
    /// The process start each pid's state belongs to (epoch seconds). Ids are pids, so a later
    /// Claude with a reused pid must not inherit a saved Done, wait or run.
    private var starts: [String: Double] = [:]
    private var loadedOnce = false

    /// A run shorter than this is marked Done but not announced (quick replies).
    private static let minimumRun: TimeInterval = 10
    /// Idle must hold this long, so a brief idle between steps is not a finish.
    private static let idleHold: TimeInterval = 3

    private static let fastInterval: TimeInterval = 2
    private static let idleInterval: TimeInterval = 15

    init(previewMode: Bool = false) {
        self.previewMode = previewMode
        if previewMode {
            sessions = ClaudeSession.samples
            if let last = sessions.last(where: { !$0.isWorking && !$0.needsInput }) {
                finished[last.id] = ClaudeFinish(finishedAt: Date().addingTimeInterval(-90), ranFor: 240, seen: false)
            }
            if let first = sessions.first { usage[first.id] = .claudeSample }
            if let busy = sessions.first(where: { !$0.subagents.isEmpty }) { usage[busy.id] = .claudeSample }
            return
        }
        loadInputWatch()
        refresh()
    }

    /// Panel opened. The watch is already running; this only speeds the timer.
    func startMonitoring() {
        guard !previewMode else { return }
        panelOpen = true
        // Only the very first read is synchronous (the first layout needs rows); later opens show
        // the last read at once and refresh off the main thread.
        refresh(inBackground: loadedOnce)
    }

    /// Re-reads the session files now, for a Terax refresh. Changes nothing the panel shows as seen.
    func refreshNow() {
        guard !previewMode else { return }
        refresh()
    }

    /// The same read, off the main thread, for a Terax `refresh` that awaits it.
    func refreshNowInBackground() async {
        guard !previewMode else { return }
        loadGeneration += 1
        let generation = loadGeneration
        let loaded = await Task.detached(priority: .userInitiated) { ClaudeSessionFiles.load() }.value
        // A newer synchronous read landed meanwhile; it already holds this or later state.
        guard generation == loadGeneration else { return }
        apply(loaded)
    }

    /// Panel closed. The watcher and a slower timer stay, so a later wait still reaches the menu bar.
    func stopMonitoring() {
        guard !previewMode else { return }
        panelOpen = false
        reschedule()
    }

    /// The user dealt with this finish (row click, its ✓, its notification, its Terax pane focused).
    /// The row goes back to Idle and folds away with the other quiet rows.
    func check(_ id: String) {
        guard !previewMode, finished.removeValue(forKey: id) != nil else { return }
        saveInputWatch()
        NotificationCenter.default.post(name: .sessionMenuMarksChanged, object: nil)
    }

    func checkAll() {
        guard !previewMode, !finished.isEmpty else { return }
        finished = [:]
        saveInputWatch()
        NotificationCenter.default.post(name: .sessionMenuMarksChanged, object: nil)
    }

    /// Terax focused the pane whose shell is `shell`: every unchecked finish running under it is checked.
    /// Returns how many were.
    @discardableResult
    func check(underShell shell: pid_t, parent: (pid_t) -> pid_t? = ProcessLookup.parentPid) -> Int {
        guard !previewMode else { return 0 }
        let ids = sessions.filter {
            finished[$0.id] != nil && TeraxPaneSeen.runs($0.pid, under: shell, parent: parent)
        }
        .map(\.id)
        guard !ids.isEmpty else { return 0 }
        for id in ids { finished[id] = nil }
        saveInputWatch()
        NotificationCenter.default.post(name: .sessionMenuMarksChanged, object: nil)
        return ids.count
    }

    /// Terax saw the finished turn in the pane whose shell is `shell`: checks the finishes under it
    /// and remembers the report, so a finish registered after it for a run already going by `time`
    /// is born checked. Returns how many were checked now.
    @discardableResult
    func seen(underShell shell: pid_t, at time: Date) -> Int {
        guard !previewMode else { return 0 }
        seenShells = TeraxPaneSeen.remember(seenShells, shell: shell, at: time)
        return check(underShell: shell)
    }

    /// Brings forward the terminal (or other app) that owns this Claude process. Checks its finish.
    /// Working as every view shows it: generating, or idle inside the hold that decides a finish.
    /// When the session's current run began (working, or waiting on the user mid-run).
    func runStart(_ id: String) -> Date? {
        runningSince[id]
    }

    func shownWorking(_ session: ClaudeSession) -> Bool {
        session.isWorking || settling.contains(session.id)
    }

    func reveal(_ session: ClaudeSession) {
        let state: TeraxReveal.State =
            session.needsInput
            ? .input : shownWorking(session) ? .running : finished[session.id] != nil ? .done : .idle
        if session.isBackground {
            ClaudeBackgroundAttach.open(session, state: state)
        } else {
            AppWindowFocus.revealTerminal(for: session.pid, state: state)
        }
        check(session.id)
    }

    /// From a "Claude finished" notification click.
    func revealFinished(id: String) {
        if let session = sessions.first(where: { $0.id == id }) {
            reveal(session)
        } else {
            check(id)
        }
    }

    private func reschedule() {
        let interval = panelOpen || !sessions.isEmpty ? Self.fastInterval : Self.idleInterval
        guard timer == nil || pollInterval != interval else { return }
        pollInterval = interval
        timer?.invalidate()
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh(inBackground: true) }
        }
        timer.tolerance = interval == Self.fastInterval ? 0.5 : interval * 0.3
        // `.common` still fires while another app is tracking the mouse. `.default` does not.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Timer and watcher ticks read the session files off the main thread (process checks, subagent
    /// metas). Launch and panel open read synchronously, so the first layout already has the rows.
    private func refresh(inBackground: Bool = false) {
        guard inBackground else {
            loadGeneration += 1
            apply(ClaudeSessionFiles.load())
            return
        }
        guard !loading else {
            refreshAgain = true
            return
        }
        loading = true
        let generation = loadGeneration
        Task.detached(priority: .utility) { [weak self] in
            let loaded = ClaudeSessionFiles.load()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.loading = false
                // A synchronous read (Terax refresh) landed meanwhile: this snapshot is older than it.
                if generation == self.loadGeneration {
                    self.apply(loaded)
                    self.refreshUsage(for: loaded)
                }
                if self.refreshAgain {
                    self.refreshAgain = false
                    self.refresh(inBackground: true)
                }
            }
        }
    }

    /// Transcript bytes added since the last tick, on its own task so a first pass over a large
    /// transcript never holds up a status change or a "needs input" notification.
    private func refreshUsage(for sessions: [ClaudeSession]) {
        guard !usageLoading else { return }
        usageLoading = true
        Task.detached(priority: .utility) { [weak self] in
            let usage = ClaudeTranscriptUsage.shared.usage(for: sessions)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.usageLoading = false
                if usage != self.usage { self.usage = usage }
            }
        }
    }

    private func apply(_ loaded: [ClaudeSession]) {
        defer { NotificationCenter.default.post(name: .sessionMenuMarksChanged, object: nil) }
        loadedOnce = true
        let reused = forgetReusedPids(loaded)
        if loaded != sessions { sessions = loaded }
        let inputChanged = absorbInput(loaded)
        if absorbRuns(loaded) || inputChanged || reused { saveInputWatch() }
        startWatcherIfNeeded()
        reschedule()
    }

    /// State kept for a pid whose process changed (another Claude got the pid) is dropped. Returns
    /// whether the saved start list changed.
    private func forgetReusedPids(_ live: [ClaudeSession]) -> Bool {
        var changed = false
        for session in live {
            guard let started = session.startedAt?.timeIntervalSince1970 else { continue }
            let id = session.id
            if let known = starts[id], abs(known - started) > 2 {
                finished[id] = nil
                awaitingInput.remove(id)
                runningSince[id] = nil
                idleSince[id] = nil
                workedRuns.remove(id)
                restoredRuns.remove(id)
            }
            if starts[id] != started {
                starts[id] = started
                changed = true
            }
        }
        let liveIDs = Set(live.map(\.id))
        if starts.keys.contains(where: { !liveIDs.contains($0) }) {
            starts = starts.filter { liveIDs.contains($0.key) }
            changed = true
        }
        return changed
    }

    private func absorbInput(_ live: [ClaudeSession]) -> Bool {
        let waiting = live.filter(\.needsInput)
        let ids = Set(waiting.map(\.id))
        guard awaitingInput != ids else { return false }
        let fresh = waiting.filter { !awaitingInput.contains($0.id) }
        awaitingInput = ids
        if !fresh.isEmpty {
            ensureNotificationPermission()
            for item in fresh { notifyInput(item) }
        }
        return true
    }

    /// Running → Idle after a real run is a finish: Done row, notification, menu bar blue.
    private func absorbRuns(_ live: [ClaudeSession]) -> Bool {
        let now = Date()
        let liveIDs = Set(live.map(\.id))
        var changed = false
        var nextFinished = finished.filter { liveIDs.contains($0.key) }
        if nextFinished.count != finished.count { changed = true }
        runningSince = runningSince.filter { liveIDs.contains($0.key) }
        workedRuns.formIntersection(liveIDs)
        restoredRuns.formIntersection(liveIDs)
        idleSince = idleSince.filter { liveIDs.contains($0.key) }
        if !seenShells.isEmpty { seenShells = TeraxPaneSeen.pruned(seenShells, now: now) }
        var fresh: [(ClaudeSession, ClaudeFinish)] = []
        for session in live {
            let id = session.id
            // A saved start from before this process started belongs to an earlier process with the
            // same pid; it would report a run of hours.
            if let start = runningSince[id], let started = session.startedAt, start < started {
                runningSince[id] = nil
                restoredRuns.remove(id)
                workedRuns.remove(id)
                changed = true
            }
            if session.isWorking || session.needsInput {
                // Still inside a run (a permission prompt is part of it). A new run clears Done.
                if runningSince[id] == nil {
                    runningSince[id] = now
                    restoredRuns.remove(id)
                    changed = true
                }
                if session.isWorking { workedRuns.insert(id) }
                idleSince[id] = nil
                if nextFinished.removeValue(forKey: id) != nil {
                    changed = true
                }
                continue
            }
            // Stopped with Ctrl-Z: not working and not finished; the run goes on after `fg`.
            if session.suspended {
                idleSince[id] = nil
                continue
            }
            guard let start = runningSince[id] else { continue }
            let idleStart = idleSince[id] ?? now
            if idleSince[id] == nil { idleSince[id] = now }
            guard now.timeIntervalSince(idleStart) >= Self.idleHold else { continue }
            runningSince[id] = nil
            idleSince[id] = nil
            changed = true
            let restored = restoredRuns.remove(id) != nil
            // A restored run may have worked before the relaunch; otherwise only real work counts.
            guard workedRuns.remove(id) != nil || restored else { continue }
            let ranFor = idleStart.timeIntervalSince(start)
            // Terax already reported this turn seen (it often does before the idle hold ends).
            let seen = TeraxPaneSeen.bornChecked(
                pid: session.pid, runStart: start, idleStart: idleStart, seen: seenShells, now: now,
                descends: { ProcessLookup.descends($0, from: $1) })
            if seen { continue }
            let finish = ClaudeFinish(finishedAt: idleStart, ranFor: restored ? -1 : ranFor, seen: false)
            nextFinished[id] = finish
            if restored || ranFor >= Self.minimumRun { fresh.append((session, finish)) }
        }
        if nextFinished != finished { finished = nextFinished }
        let nextSettling = Set(idleSince.keys.filter { runningSince[$0] != nil && workedRuns.contains($0) })
        if nextSettling != settling { settling = nextSettling }
        if !fresh.isEmpty {
            ensureNotificationPermission()
            for (session, finish) in fresh { notifyFinished(session, finish) }
        }
        return changed
    }

    private func notifyFinished(_ item: ClaudeSession, _ finish: ClaudeFinish) {
        let content = UNMutableNotificationContent()
        content.title = "Claude finished"
        let project = item.project
        let place = project.isEmpty || project == "—" ? item.name : "\(item.name) · \(project)"
        content.body = finish.ranFor < 0 ? place : "\(place) · ran \(ClaudeFinish.duration(finish.ranFor))"
        content.sound = Chimes.notificationSound(.done)
        content.userInfo = [SessionNotificationRouter.sessionKey: "claude:\(item.id)"]
        let request = UNNotificationRequest(
            identifier: "claude-finished-\(item.id)-\(Int(finish.finishedAt.timeIntervalSince1970))",
            content: content, trigger: nil)
        Alerts.post(request)
    }

    private func ensureNotificationPermission() {
        guard !askedPermission else { return }
        askedPermission = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private func notifyInput(_ item: ClaudeSession) {
        let content = UNMutableNotificationContent()
        content.title = "Claude needs input"
        let project = item.project
        content.body = project.isEmpty || project == "—" ? item.name : "\(item.name) · \(project)"
        content.sound = Chimes.notificationSound(.input)
        let request = UNNotificationRequest(identifier: "claude-input-\(item.id)", content: content, trigger: nil)
        Alerts.post(request)
    }

    private static var storeURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MenuTools", isDirectory: true)
            .appendingPathComponent("claude-session-watch.json")
    }

    private func loadInputWatch() {
        guard let data = try? Data(contentsOf: Self.storeURL),
            let file = try? JSONDecoder().decode(InputWatch.self, from: data)
        else { return }
        awaitingInput = Set(file.awaitingInput)
        // Runs saved more than 12 h ago are not resumed: MenuTools was likely closed through the end.
        runningSince = (file.runningSince ?? [:]).filter { Date().timeIntervalSince($0.value) < 12 * 3600 }
        restoredRuns = Set(runningSince.keys)
        // A finish saved as seen predates checking: the panel had shown it, so it counts as checked.
        finished = (file.finished ?? [:]).filter { !$0.value.seen }
        starts = file.starts ?? [:]
    }

    private func saveInputWatch() {
        let file = InputWatch(
            awaitingInput: Array(awaitingInput), runningSince: runningSince, finished: finished, starts: starts)
        guard let data = try? JSONEncoder().encode(file) else { return }
        let url = Self.storeURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }

    private func startWatcherIfNeeded() {
        guard watchSource == nil else { return }
        let fd = open(ClaudeSessionFiles.directory.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // `.delete` is the directory itself going away. A session file appearing only sets `.write`.
                if source.data.contains(.delete) {
                    self.watchSource?.cancel()
                    self.watchSource = nil
                }
                self.refresh(inBackground: true)
            }
        }
        source.setCancelHandler { close(fd) }
        watchSource = source
        source.resume()
    }
}

/// Saved so a relaunch mid-run still notices the finish, and an unseen Done stays unseen.
private struct InputWatch: Codable {
    var awaitingInput: [String]
    var runningSince: [String: Date]?
    var finished: [String: ClaudeFinish]?
    var starts: [String: Double]?
}

/// A live session's last run finished, not checked yet.
struct ClaudeFinish: Codable, Equatable, Sendable {
    var finishedAt: Date
    var ranFor: TimeInterval
    /// Always false now: a checked finish is removed. Kept so older watch files decode, where true
    /// meant the panel had shown it.
    var seen: Bool

    /// "45s", "12m", "1h 05m".
    static func duration(_ seconds: TimeInterval) -> String {
        let whole = Int(seconds)
        if whole < 60 { return "\(whole)s" }
        if whole < 3600 { return "\(whole / 60)m" }
        return String(format: "%dh %02dm", whole / 3600, (whole % 3600) / 60)
    }
}
