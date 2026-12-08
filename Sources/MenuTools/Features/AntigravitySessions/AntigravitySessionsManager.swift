import Foundation
import SwiftUI

/// Live Antigravity conversations. Reads the IDE's and the agy CLI's `conversation_summaries.db` while either runs.
@MainActor
final class AntigravitySessionsManager: ObservableObject {
    @Published private(set) var sessions: [AntigravitySession] = []
    @Published private(set) var ended: [AntigravityEndedSession] = []
    /// Chats still open in agy whose last turn finished and that are not checked yet, keyed by
    /// conversation id. Their live row shows Done. Cleared when checked, when the chat runs again or
    /// when it is no longer open.
    @Published private(set) var finished: [String: AntigravityFinish] = [:]

    private let previewMode: Bool
    private var timer: Timer?
    private var tracking: [String: AntigravityFact] = [:]
    private var panelOpen = false
    /// Conversation ids we already announced as needing input. Cleared when that chat is seen not waiting.
    private var awaitingInput: Set<String> = []
    private var pollInterval: TimeInterval = 15
    private var loading = false
    private var refreshAgain = false
    private var loadGeneration = 0
    /// When MenuTools first saw each tracked chat running in its current run. In memory only.
    private var runStarted: [String: Date] = [:]
    /// Recent Terax `paneSeen` reports, newest per shell, kept `TeraxPaneSeen.memory`. In memory only.
    private var seenShells: [pid_t: Date] = [:]
    /// Every scan runs here, the synchronous ones too: the scan keeps static caches.
    private static let scanQueue = DispatchQueue(label: "MenuTools.AntigravityScan", qos: .utility)

    private static let fastInterval: TimeInterval = 2
    private static let idleInterval: TimeInterval = 15

    var hasUnseenEnded: Bool { !finished.isEmpty || ended.contains { !$0.seen } }

    /// The live row is a Done row: its last turn finished unchecked and it is at rest.
    func isDone(_ session: AntigravitySession) -> Bool {
        finished[session.id] != nil && !session.needsInput && session.status != "running"
    }

    init(previewMode: Bool = false) {
        self.previewMode = previewMode
        if previewMode {
            sessions = AntigravitySession.samples
            ended = [.sample]
            return
        }
        load()
        SessionNotifier.ensurePermission()
        refresh()
        reschedule()
    }

    func startMonitoring() {
        guard !previewMode else { return }
        panelOpen = true
        refresh(inBackground: true)
        reschedule()
    }

    /// Re-reads now, for a Terax refresh. Changes nothing the panel shows as seen.
    func refreshNow() {
        guard !previewMode else { return }
        refresh()
    }

    func stopMonitoring() {
        guard !previewMode else { return }
        panelOpen = false
        reschedule()
    }

    func dismiss(_ id: String) {
        guard ended.contains(where: { $0.id == id }) else { return }
        ended.removeAll { $0.id == id }
        save()
        NotificationCenter.default.post(name: .sessionMenuMarksChanged, object: nil)
    }

    /// Brings forward the terminal or window of this chat. Checks its finish.
    func reveal(_ session: AntigravitySession) {
        defer { check(session.id) }
        let state: TeraxReveal.State? = session.needsInput ? .input : isDone(session) ? .done : nil
        if let pid = session.pid, TeraxReveal.reveal(pid: pid, state: state) {
            return
        }
        AppWindowFocus.reveal(
            named: ["Antigravity IDE", "Antigravity"],
            bundles: ["Antigravity IDE.app", "Antigravity.app"],
            project: session.project, cwd: session.cwd)
    }

    func revealEnded(_ item: AntigravityEndedSession) {
        AppWindowFocus.reveal(
            named: ["Antigravity IDE", "Antigravity"],
            bundles: ["Antigravity IDE.app", "Antigravity.app"],
            project: item.project, cwd: item.cwd)
        check(item.id)
    }

    private func reschedule() {
        let interval = panelOpen || ProcessLookup.isLiveAntigravity() ? Self.fastInterval : Self.idleInterval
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

    /// Timer ticks and the panel opening read the database off the main thread (up to 30 ms, which
    /// stalled the panel's page fades). Launch and a Terax refresh read synchronously.
    private func refresh(inBackground: Bool = false) {
        guard inBackground else {
            loadGeneration += 1
            apply(Self.scanQueue.sync { AntigravitySessionFiles.scan() })
            return
        }
        guard !loading else {
            refreshAgain = true
            return
        }
        loading = true
        let generation = loadGeneration
        Self.scanQueue.async { [weak self] in
            let scan = AntigravitySessionFiles.scan()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    self.loading = false
                    // A synchronous read landed meanwhile: this snapshot is older than it.
                    if generation == self.loadGeneration { self.apply(scan) }
                    if self.refreshAgain {
                        self.refreshAgain = false
                        self.refresh(inBackground: true)
                    }
                }
            }
        }
    }

    private func apply(_ scan: (appRunning: Bool, live: [AntigravitySession]?, facts: [AntigravityFact]?)) {
        defer { NotificationCenter.default.post(name: .sessionMenuMarksChanged, object: nil) }
        // A failed read must not wipe the live rows. That left only the previous Ended row while a question was open.
        guard let live = scan.live, let facts = scan.facts else {
            reschedule()
            return
        }
        if live != sessions { sessions = live }
        guard scan.appRunning else {
            // No agy and no IDE: no chat is open, so no Done row is left to show.
            if !finished.isEmpty {
                finished = [:]
                save()
            }
            reschedule()
            return
        }
        let byID = Dictionary(facts.map { ($0.id, $0) }, uniquingKeysWith: { first, second in
            if first.running != second.running { return first.running ? first : second }
            return first.name.isEmpty ? second : first
        })
        var changed = false
        // Same conversation id resumed after an Ended row: drop the stale Ended so the card is not duplicated.
        // An open agy whose conversation is at rest is listed as idle; it does not count as resumed.
        let liveIDs = Set(live.filter { $0.status != "idle" }.map(\.id))
        if ended.contains(where: { liveIDs.contains($0.id) }) {
            ended.removeAll { liveIDs.contains($0.id) }
            changed = true
        }
        let openIDs = Set(live.map(\.id))
        var nextFinished = AntigravityFinish.kept(self.finished, open: openIDs, running: liveIDs)
        let now = Date()
        if !seenShells.isEmpty { seenShells = TeraxPaneSeen.pruned(seenShells, now: now) }
        var finished: [AntigravityEndedSession] = []
        var finishedOpen: [AntigravityEndedSession] = []
        for (id, tracked) in tracking {
            guard let fact = byID[id] else { continue }
            let isRunning = fact.running || liveIDs.contains(id)
            if isRunning {
                if runStarted[id] == nil { runStarted[id] = now }
                if fact != tracked {
                    var updated = fact
                    updated.running = true
                    tracking[id] = updated
                    changed = true
                }
            } else {
                tracking.removeValue(forKey: id)
                let runStart = runStarted.removeValue(forKey: id)
                changed = true
                guard !ended.contains(where: { $0.id == id }) else { continue }
                let item = AntigravityEndedSession(
                    id: id,
                    name: fact.name.isEmpty ? tracked.name : fact.name,
                    project: fact.project,
                    cwd: fact.cwd.isEmpty ? tracked.cwd : fact.cwd,
                    subtitle: fact.subtitle.isEmpty ? tracked.subtitle : fact.subtitle,
                    endedAt: now,
                    seen: false
                )
                // Still open in agy: its own row turns Done until checked, as Claude's does. A turn
                // Terax already reported seen is born checked and nobody needs telling.
                if openIDs.contains(id) {
                    let seen = TeraxPaneSeen.bornChecked(
                        pid: live.first { $0.id == id }?.pid, runStart: runStart, seen: seenShells, now: now,
                        descends: { ProcessLookup.descends($0, from: $1) })
                    guard !seen else { continue }
                    nextFinished[id] = AntigravityFinish(finishedAt: item.endedAt)
                    finishedOpen.append(item)
                } else {
                    finished.append(item)
                }
            }
        }
        for session in live where session.status != "idle" {
            let baseFact = byID[session.id] ?? AntigravityFact(
                id: session.id, name: session.name, project: session.project,
                cwd: session.cwd, subtitle: session.subtitle, running: true
            )
            var activeFact = baseFact
            activeFact.running = true
            if runStarted[session.id] == nil { runStarted[session.id] = now }
            if tracking[session.id] != activeFact {
                tracking[session.id] = activeFact
                changed = true
            }
        }
        if !finished.isEmpty {
            ended.append(contentsOf: finished)
            changed = true
        }
        if nextFinished != self.finished {
            self.finished = nextFinished
            changed = true
        }
        runStarted = runStarted.filter { tracking[$0.key] != nil }
        if !finished.isEmpty || !finishedOpen.isEmpty {
            SessionNotifier.ensurePermission()
            for item in finished + finishedOpen { notify(item) }
        }
        if absorbInput(live) { changed = true }
        if changed { save() }
        reschedule()
    }

    /// The user dealt with this finish (its click, its ✓, its notification, its Terax pane focused).
    /// A Done live row goes back to idle; an ended row turns grey and folds away with the quiet rows,
    /// and dismissing removes it.
    func check(_ id: String) {
        guard !previewMode else { return }
        var changed = finished.removeValue(forKey: id) != nil
        if let index = ended.firstIndex(where: { $0.id == id && !$0.seen }) {
            ended[index].seen = true
            changed = true
        }
        guard changed else { return }
        save()
        NotificationCenter.default.post(name: .sessionMenuMarksChanged, object: nil)
    }

    func checkAll() {
        guard !previewMode, hasUnseenEnded else { return }
        finished = [:]
        for index in ended.indices { ended[index].seen = true }
        save()
        NotificationCenter.default.post(name: .sessionMenuMarksChanged, object: nil)
    }

    /// Terax focused the pane whose shell is `shell`: every Done chat whose agy runs under it is
    /// checked. Returns how many were.
    @discardableResult
    func check(underShell shell: pid_t, parent: (pid_t) -> pid_t? = ProcessLookup.parentPid) -> Int {
        guard !previewMode else { return 0 }
        let ids = sessions.filter {
            finished[$0.id] != nil && TeraxPaneSeen.runs($0.pid, under: shell, parent: parent)
        }
        .map(\.id)
        guard !ids.isEmpty else { return 0 }
        for id in ids { finished[id] = nil }
        save()
        NotificationCenter.default.post(name: .sessionMenuMarksChanged, object: nil)
        return ids.count
    }

    /// Terax saw the finished turn in the pane whose shell is `shell`: checks the Done chats under it
    /// and remembers the report, so a turn already running by `time` that finishes after it is born
    /// checked. Returns how many were checked now.
    @discardableResult
    func seen(underShell shell: pid_t, at time: Date) -> Int {
        guard !previewMode else { return 0 }
        seenShells = TeraxPaneSeen.remember(seenShells, shell: shell, at: time)
        return check(underShell: shell)
    }

    /// From a "finished" notification click: the open chat's own row when it is Done, else its
    /// ended row.
    func revealEnded(id: String) {
        if finished[id] != nil, let session = sessions.first(where: { $0.id == id }) {
            reveal(session)
        } else if let item = ended.first(where: { $0.id == id }) {
            revealEnded(item)
        } else {
            check(id)
        }
    }

    /// Returns true when the set of waiting chats changed. Does not save.
    private func absorbInput(_ live: [AntigravitySession]) -> Bool {
        let waiting = live.filter(\.needsInput)
        let ids = Set(waiting.map(\.id))
        guard awaitingInput != ids else { return false }
        let fresh = waiting.filter { !awaitingInput.contains($0.id) }
        awaitingInput = ids
        if !fresh.isEmpty {
            SessionNotifier.ensurePermission()
            for item in fresh { notifyInput(item) }
        }
        return true
    }

    private func notifyInput(_ item: AntigravitySession) {
        SessionNotifier.post(
            title: "Antigravity needs input", name: item.name, project: item.project, identifier: "agy-input-\(item.id)", event: .input)
    }

    private func notify(_ item: AntigravityEndedSession) {
        SessionNotifier.post(
            title: "Antigravity finished", name: item.name, project: item.project, identifier: "agy-ended-\(item.id)",
            session: "agy:\(item.id)")
    }

    private static var storeURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MenuTools", isDirectory: true)
            .appendingPathComponent("antigravity-session-watch.json")
    }

    private func load() {
        guard let data = try? Data(contentsOf: Self.storeURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let file = try? decoder.decode(WatchFile.self, from: data) else { return }
        tracking = Dictionary(file.tracking.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        ended = file.ended
        awaitingInput = Set(file.awaitingInput)
        finished = file.finished
    }

    private func save() {
        let file = WatchFile(
            tracking: Array(tracking.values), ended: ended, awaitingInput: Array(awaitingInput), finished: finished)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        guard let data = try? encoder.encode(file) else { return }
        let url = Self.storeURL
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

private struct WatchFile: Codable {
    var tracking: [AntigravityFact]
    var ended: [AntigravityEndedSession]
    var awaitingInput: [String]
    var finished: [String: AntigravityFinish]

    init(
        tracking: [AntigravityFact], ended: [AntigravityEndedSession], awaitingInput: [String],
        finished: [String: AntigravityFinish]
    ) {
        self.tracking = tracking
        self.ended = ended
        self.awaitingInput = awaitingInput
        self.finished = finished
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tracking = try container.decode([AntigravityFact].self, forKey: .tracking)
        ended = try container.decode([AntigravityEndedSession].self, forKey: .ended)
        awaitingInput = try container.decodeIfPresent([String].self, forKey: .awaitingInput) ?? []
        finished = try container.decodeIfPresent([String: AntigravityFinish].self, forKey: .finished) ?? [:]
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(tracking, forKey: .tracking)
        try container.encode(ended, forKey: .ended)
        try container.encode(awaitingInput, forKey: .awaitingInput)
        try container.encode(finished, forKey: .finished)
    }

    private enum CodingKeys: String, CodingKey {
        case tracking, ended, awaitingInput, finished
    }
}

/// A chat still open in agy whose last turn finished, not checked yet.
struct AntigravityFinish: Codable, Equatable, Sendable {
    var finishedAt: Date

    /// Done marks that still stand: the chat is open and has not started a new turn.
    static func kept(
        _ finished: [String: AntigravityFinish], open: Set<String>, running: Set<String>
    ) -> [String: AntigravityFinish] {
        finished.filter { open.contains($0.key) && !running.contains($0.key) }
    }
}
