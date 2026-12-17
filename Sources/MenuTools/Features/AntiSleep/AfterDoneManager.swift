import AppKit
import Foundation
import IOKit.pwr_mgt
import UserNotifications

/// Two one-shot switches for leaving agents to finish: **Sleep when done** ends Awake and Closed-lid
/// and puts the Mac to sleep once every session is done, and **Wake me when done** rings an alarm
/// (here, and on the phone through the Terax link) at the same moment.
///
/// "Done" means no session is running, and every session that needs input has waited for at least
/// `inputPatience`. The state must hold for `sleepSettle` / `wakeSettle` before anything happens, so a
/// chain of commands with a short gap between them does not count as the end.
@MainActor
final class AfterDoneManager: ObservableObject {
    /// Armed switches. Each turns itself off after it has acted.
    @Published private(set) var sleepArmed = false
    @Published private(set) var wakeArmed = false
    /// **While agents work**: no idle sleep until every session is done (held `sleepSettle`), then the
    /// Mac goes back to its normal idle sleep. Nothing is forced, unlike Sleep when done.
    @Published private(set) var awakeArmed = false
    private var awakeAssertion: IOPMAssertionID = 0
    /// True while the alarm rings. Stopped by a click on the tile, the panel opening, local input,
    /// the phone, or after `alarmLimit`.
    @Published private(set) var alarmOn = false
    private(set) var alarmSince: Date?
    /// Seconds until the armed sleep happens, once everything is done. Nil while sessions are busy.
    @Published private(set) var sleepCountdown: Int?
    /// Sessions are done but someone is using the Mac: the countdown restarts on every input,
    /// so the tile says so instead of showing a frozen "60s".
    @Published private(set) var sleepWaitsForAway = false
    @Published private(set) var wakeCountdown: Int?
    /// The alarm rings on a finish, so it waits until some session has been busy since it was armed.
    /// Armed while everything is idle, it would ring 20 s later for nothing.
    @Published private(set) var wakeSawWork = false
    /// What still holds things up, for the tiles: "2 running", "1 waiting".
    @Published private(set) var busyText: String?

    nonisolated static let inputPatience: TimeInterval = 5 * 60
    nonisolated static let sleepSettle: TimeInterval = 60
    nonisolated static let wakeSettle: TimeInterval = 20
    nonisolated static let alarmLimit: TimeInterval = 3 * 60
    nonisolated static let alarmInterval: TimeInterval = 1.6
    /// Input in the first seconds of the alarm is not someone stopping it: ending Rest mode lights
    /// the display by declaring user activity, which resets the HID idle time.
    nonisolated static let alarmInputGrace: TimeInterval = 3
    /// A phone that asked for the status this recently is listening: Terax polls every 5 s while a
    /// switch is armed and a phone holds a push subscription.
    nonisolated static let phoneWindow: TimeInterval = 20

    private unowned let app: AppState
    private let previewMode: Bool
    private var tick: DispatchSourceTimer?
    private var alarmTimer: DispatchSourceTimer?
    private let alarmPlayer = AlarmPlayer()
    /// The alarm rings only on the phone (Rest mode with a phone listening).
    private var alarmPhoneOnly = false
    /// Last status request or action from Terax's phone access.
    private var lastPhoneContact: Date?
    /// When the "done" state began. Nil while something is busy.
    private var doneSince: Date?
    /// When each input-needed session was first seen waiting, by provider-qualified id.
    private var waitingSince: [String: Date] = [:]
    /// Codex has no idle state: a process counts as running while its rollout usage changed within
    /// `inputPatience`, or it started that recently.
    private var codexActivity: [String: (usage: SessionUsage?, changed: Date)] = [:]
    private var sleeping = false

    init(app: AppState, previewMode: Bool) {
        self.app = app
        self.previewMode = previewMode
    }

    // MARK: Switches

    func toggleSleep() { setSleep(!sleepArmed) }
    func toggleWake() {
        if alarmOn {
            stopAlarm()
        } else {
            setWake(!wakeArmed)
        }
    }

    func toggleAwake() { setAwake(!awakeArmed) }

    func setAwake(_ on: Bool) {
        guard awakeArmed != on else { return }
        awakeArmed = on
        if on, !previewMode, awakeAssertion == 0 {
            IOPMAssertionCreateWithName(
                kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "MenuTools: awake while agents work" as CFString, &awakeAssertion)
        } else if !on, awakeAssertion != 0 {
            IOPMAssertionRelease(awakeAssertion)
            awakeAssertion = 0
        }
        armedChanged()
    }

    func setSleep(_ on: Bool) {
        guard sleepArmed != on else { return }
        sleepArmed = on
        armedChanged()
    }

    func setWake(_ on: Bool) {
        guard wakeArmed != on else { return }
        wakeArmed = on
        wakeSawWork = false
        if !on { stopAlarm() }
        armedChanged()
    }

    /// A phone asked through the Terax link (status or action; not the desktop's pane focus).
    func phoneContact() {
        lastPhoneContact = Date()
    }

    var phoneListening: Bool {
        lastPhoneContact.map { Date().timeIntervalSince($0) < Self.phoneWindow } ?? false
    }

    /// Panel open: whoever opened it is here, so the alarm has done its job.
    func panelOpened() {
        stopAlarm()
    }

    private func armedChanged() {
        if sleepArmed || wakeArmed || awakeArmed {
            // A 1 s tick is enough: the managers refresh every 2 s and the countdowns pass on their own.
            // Arming the second switch keeps the running "done" clock.
            guard tick == nil else {
                evaluate()
                return
            }
            let timer = DispatchSource.makeTimerSource(queue: .main)
            timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(200))
            timer.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.evaluate() }
            }
            timer.resume()
            tick = timer
            doneSince = nil
            evaluate()
        } else {
            tick?.cancel()
            tick = nil
            doneSince = nil
            waitingSince = [:]
            codexActivity = [:]
            sleepCountdown = nil
            sleepWaitsForAway = false
            wakeCountdown = nil
            busyText = nil
        }
    }

    // MARK: Done check

    private struct Row {
        var key: String
        var running: Bool
        var needsInput: Bool
    }

    private func rows(now: Date) -> [Row] {
        var rows: [Row] = []
        for s in app.claudeSessions.sessions {
            rows.append(Row(key: "claude:\(s.sessionId)", running: s.isWorking, needsInput: s.needsInput))
        }
        for s in app.cursorSessions.sessions {
            rows.append(Row(key: "cursor:\(s.id)", running: s.status == "running", needsInput: s.needsInput))
        }
        var codexSeen = Set<String>()
        for s in app.codexSessions.sessions {
            let key = "codex:\(s.id)"
            codexSeen.insert(key)
            var activity = codexActivity[key] ?? (usage: s.usage, changed: s.startedAt ?? now)
            if activity.usage != s.usage { activity = (usage: s.usage, changed: now) }
            codexActivity[key] = activity
            let running = now.timeIntervalSince(activity.changed) < Self.inputPatience
            rows.append(Row(key: key, running: running, needsInput: false))
        }
        codexActivity = codexActivity.filter { codexSeen.contains($0.key) }
        for s in app.antigravitySessions.sessions {
            rows.append(Row(key: "antigravity:\(s.id)", running: s.status == "running", needsInput: s.needsInput))
        }
        return rows
    }

    private func evaluate() {
        guard sleepArmed || wakeArmed || awakeArmed, !sleeping else { return }
        let now = Date()
        let rows = rows(now: now)
        var running = 0
        var waiting = 0
        var stuck = 0
        var seen = Set<String>()
        for row in rows {
            if row.needsInput {
                seen.insert(row.key)
                let since = waitingSince[row.key] ?? now
                waitingSince[row.key] = since
                if now.timeIntervalSince(since) >= Self.inputPatience { stuck += 1 } else { waiting += 1 }
            } else if row.running {
                running += 1
            }
        }
        waitingSince = waitingSince.filter { seen.contains($0.key) }

        let done = running == 0 && waiting == 0
        if wakeArmed, !done, !wakeSawWork { wakeSawWork = true }
        let wakeReady = wakeArmed && wakeSawWork
        if done {
            if doneSince == nil { doneSince = now }
        } else {
            doneSince = nil
        }
        let text: String? = {
            if done { return stuck > 0 ? "\(stuck) stuck" : nil }
            var parts: [String] = []
            if running > 0 { parts.append("\(running) running") }
            if waiting > 0 { parts.append("\(waiting) waiting") }
            return parts.joined(separator: " · ")
        }()
        if busyText != text { busyText = text }

        let held = doneSince.map { now.timeIntervalSince($0) } ?? 0
        // Sleep also waits for the Mac to be unattended: keyboard or mouse input in the last
        // `sleepSettle` means someone is here (it is what stops the alarm, too).
        let idle = RestModeManager.secondsSinceLocalInput()
        let sleepWait = max(Self.sleepSettle - held, Self.sleepSettle - idle)
        let sleepLeft = done && sleepArmed ? max(0, Int(sleepWait.rounded(.up))) : nil
        let wakeLeft = done && wakeReady ? max(0, Int((Self.wakeSettle - held).rounded(.up))) : nil
        if sleepCountdown != sleepLeft { sleepCountdown = sleepLeft }
        // Input in the last 3 s, not the done hold, is what keeps the countdown up; once the
        // keyboard and mouse rest, the real countdown shows.
        let waitsForAway = sleepLeft != nil && idle < held && idle < 3
        if sleepWaitsForAway != waitsForAway { sleepWaitsForAway = waitsForAway }
        if wakeCountdown != wakeLeft { wakeCountdown = wakeLeft }

        if wakeReady, done, held >= Self.wakeSettle {
            wakeArmed = false
            wakeSawWork = false
            startAlarm(stuck: stuck)
            // Only tear down when nothing stays armed: `armedChanged` would restart sleep's clock.
            if !sleepArmed { armedChanged() }
        }
        if awakeArmed, done, held >= Self.sleepSettle {
            setAwake(false)  // releases the assertion; idle sleep takes over as usual
        }
        // The alarm first: a sleeping Mac could not answer the phone's stop request.
        if sleepArmed, done, sleepWait <= 0, !alarmOn {
            sleepArmed = false
            armedChanged()
            goToSleep()
        }
    }

    // MARK: Sleep

    private func goToSleep() {
        guard !previewMode else { return }
        sleeping = true
        app.restMode.stop()
        app.antiSleep.deactivate()
        app.antiSleep.deactivateLid()
        Task { [weak self] in
            // Closed-lid restores `pmset disablesleep 0` through the helper; sleep would be refused before that.
            var waited: TimeInterval = 0
            while let self, self.app.antiSleep.sleepDisabledInEffect, waited < 5 {
                try? await Task.sleep(for: .milliseconds(200))
                waited += 0.2
            }
            guard let self else { return }
            self.sleeping = false
            Self.run("/usr/bin/pmset", ["sleepnow"])
        }
    }

    // MARK: Alarm

    private func startAlarm(stuck: Int) {
        guard !previewMode, !alarmOn else { return }
        // Rest mode with a phone listening: only the phone rings. Without one nobody would hear the
        // alarm, so Rest mode ends (display on, alerts allowed) and the Mac rings.
        if app.restMode.isOn && !phoneListening { app.restMode.stop(wakeDisplay: true) }
        alarmPhoneOnly = app.restMode.isOn
        alarmOn = true
        alarmSince = Date()
        notify(stuck: stuck)
        if !alarmPhoneOnly { alarmPlayer.start() }
        if BarkNotifier.isConfigured {
            BarkNotifier.ring(title: "Agents done", body: stuck > 0 ? "\(stuck) waiting for input" : "Nothing is running")
        }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: Self.alarmInterval, leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.alarmTick() }
        }
        timer.resume()
        alarmTimer = timer
    }

    private func alarmTick() {
        guard alarmOn, let since = alarmSince else { return }
        let elapsed = Date().timeIntervalSince(since)
        let sinceInput = RestModeManager.secondsSinceLocalInput()
        if elapsed >= Self.alarmLimit
            || sinceInput < min(Self.alarmInterval, elapsed - Self.alarmInputGrace)
        {
            stopAlarm()
            return
        }
        if !alarmPhoneOnly && !Alerts.silenced { alarmPlayer.tick(elapsed: elapsed) }
    }

    func stopAlarm() {
        guard alarmOn else { return }
        alarmTimer?.cancel()
        alarmTimer = nil
        alarmPlayer.stop()
        alarmPhoneOnly = false
        alarmOn = false
        alarmSince = nil
    }

    private func notify(stuck: Int) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        let content = UNMutableNotificationContent()
        content.title = "All sessions done"
        content.body = stuck > 0 ? "\(stuck) waiting for input over 5 min" : "Nothing is running"
        content.sound = .default
        Alerts.post(UNNotificationRequest(identifier: "afterdone.wake", content: content, trigger: nil))
    }

    nonisolated private static func run(_ path: String, _ arguments: [String]) {
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }
    }
}
