import Foundation

/// `--terax-link-diagnose`: runs the link on a temporary socket with preview state and checks the
/// replies a client gets. Validation only; no action is performed, so power settings never change.
@MainActor
enum TeraxLinkDiagnose {
    static func run() -> Bool {
        let path = NSTemporaryDirectory() + "menutools-link-\(getpid()).sock"
        let app = AppState(previewMode: true)
        let service = TeraxLinkService(app: app)
        let server = TeraxLinkServer(path: path) { line in await service.handle(line) }
        do {
            try server.start()
        } catch {
            print("start: FAIL \(error)")
            return false
        }

        let idle = RestModeManager.secondsSinceLocalInput()
        let idleReadable = idle.isFinite && idle >= 0
        print("local input idle time readable: \(idleReadable ? "ok" : "FAIL") (\(Int(idle)) s)")
        var info = stat()
        let privateMode = stat(path, &info) == 0 && info.st_mode & 0o777 == 0o600
        print("socket mode 0600: \(privateMode ? "ok" : "FAIL")")
        let rulesPassed = rules()
        var passed = true
        var finished = false
        Task.detached {
            let checks: [(String, Data, (String) -> Bool)] = [
                (
                    "status", Data(#"{"method":"status"}"#.utf8),
                    { $0.contains(#""ok":true"#) && $0.contains(#""version":1"#) && $0.contains(#""power""#) }
                ),
                (
                    "refresh", Data(#"{"method":"status","params":{"refresh":true}}"#.utf8),
                    { $0.contains(#""refreshed":true"#) && $0.contains(#""updatedAt""#) }
                ),
                ("malformed", Data("not json".utf8), { $0.contains("invalid request") }),
                ("unknown method", Data(#"{"method":"shell"}"#.utf8), { $0.contains("unknown method") }),
                (
                    "unknown action", Data(#"{"method":"action","params":{"name":"reboot","on":true}}"#.utf8),
                    { $0.contains("unknown action") }
                ),
                (
                    "bad duration", Data(#"{"method":"action","params":{"name":"awake","on":true,"minutes":7}}"#.utf8),
                    { $0.contains("unsupported duration") }
                ),
                (
                    "missing on", Data(#"{"method":"action","params":{"name":"rest"}}"#.utf8),
                    { $0.contains("missing on") }
                ),
                (
                    "alarm start refused", Data(#"{"method":"action","params":{"name":"alarm","on":true}}"#.utf8),
                    { $0.contains("alarm can only be stopped") }
                ),
                (
                    "sleep when done", Data(#"{"method":"action","params":{"name":"sleepWhenDone","on":true}}"#.utf8),
                    { $0.contains(#""afterDone":{"#) && $0.contains(#""sleep":true"#) }
                ),
                (
                    "sleep when done off",
                    Data(#"{"method":"action","params":{"name":"sleepWhenDone","on":false}}"#.utf8),
                    { $0.contains(#""sleep":false"#) }
                ),
                (
                    "pane seen", Data(#"{"method":"action","params":{"name":"paneSeen","pid":999999}}"#.utf8),
                    { $0.contains(#""ok":true"#) }
                ),
                (
                    "pane seen without pid", Data(#"{"method":"action","params":{"name":"paneSeen"}}"#.utf8),
                    { $0.contains("missing pid") }
                ),
                (
                    "pane focused removed",
                    Data(#"{"method":"action","params":{"name":"paneFocused","pid":999999}}"#.utf8),
                    { $0.contains("unknown action") }
                ),
                (
                    "too large", Data(repeating: 0x20, count: TeraxLinkProtocol.maxRequestBytes + 10),
                    { $0.contains("request too large") }
                ),
            ]
            var allPassed = true
            for (name, body, expect) in checks {
                let reply = Self.request(path, body)
                let ok = reply.map(expect) ?? false
                allPassed = allPassed && ok
                print("\(name): \(ok ? "ok" : "FAIL") \(reply.map { String($0.prefix(120)) } ?? "no reply")")
            }
            let busy = TeraxLinkServer.isServing(path)
            print("second instance refused: \(busy ? "ok" : "FAIL")")
            let result = allPassed && busy
            await MainActor.run {
                passed = result
                finished = true
            }
        }
        while !finished { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        server.stop()
        let removed = !FileManager.default.fileExists(atPath: path)
        print("socket removed on stop: \(removed ? "ok" : "FAIL")")
        return passed && removed && privateMode && idleReadable && rulesPassed
    }

    /// Pure rules behind `paneSeen`: parsing, phone contact, which processes a pane holds, which
    /// finishes a remembered report checks at birth, and which Antigravity Done marks survive a scan.
    private static func rules() -> Bool {
        func parse(_ json: String) -> TeraxLinkProtocol.Request? {
            try? TeraxLinkProtocol.parse(Data(json.utf8)).get()
        }
        // Shell 500 runs 600 (claude) which runs 700; 800 is elsewhere under launchd.
        let parents: [pid_t: pid_t] = [700: 600, 600: 500, 500: 1, 800: 1]
        let parent: (pid_t) -> pid_t? = { parents[$0] }
        let descends: (pid_t, pid_t) -> Bool = { ProcessLookup.descends($0, from: $1, parent: parent) }
        let t = Date(timeIntervalSince1970: 1_000_000)
        func born(_ pid: pid_t?, runStart: Date?, seen: [pid_t: Date], now: Date) -> Bool {
            TeraxPaneSeen.bornChecked(pid: pid, runStart: runStart, seen: seen, now: now, descends: descends)
        }
        // Seen at t; the finish is registered 5 s later.
        let seen: [pid_t: Date] = [500: t]
        let registered = t.addingTimeInterval(5)
        var many: [pid_t: Date] = [:]
        for shell in pid_t(2)...pid_t(100) {
            many = TeraxPaneSeen.remember(many, shell: shell, at: t.addingTimeInterval(Double(shell)))
        }
        let refreshed = TeraxPaneSeen.remember([500: t], shell: 500, at: t.addingTimeInterval(-10))
        let finish = AntigravityFinish(finishedAt: Date(timeIntervalSince1970: 0))
        let kept = AntigravityFinish.kept(
            ["open": finish, "running": finish, "closed": finish], open: ["open", "running"], running: ["running"])
        let checks: [(String, Bool)] = [
            (
                "parse pane seen",
                parse(#"{"method":"action","params":{"name":"paneSeen","pid":42}}"#) == .action(.paneSeen(pid: 42))
            ),
            ("pane seen refuses pid 1", parse(#"{"method":"action","params":{"name":"paneSeen","pid":1}}"#) == nil),
            ("pane seen is not phone contact", !TeraxLinkProtocol.Action.paneSeen(pid: 42).isPhoneContact),
            ("lock is phone contact", TeraxLinkProtocol.Action.lock.isPhoneContact),
            ("pane holds a grandchild", TeraxPaneSeen.runs(700, under: 500, parent: parent)),
            ("pane skips other trees", !TeraxPaneSeen.runs(800, under: 500, parent: parent)),
            ("no pid is in no pane", !TeraxPaneSeen.runs(nil, under: 500, parent: parent)),
            ("launchd is never a pane", !TeraxPaneSeen.runs(700, under: 1, parent: parent)),
            (
                "seen before registration, run started earlier: born checked",
                born(700, runStart: t.addingTimeInterval(-30), seen: seen, now: registered)
            ),
            ("run started at the seen: born checked", born(700, runStart: t, seen: seen, now: registered)),
            (
                "run started after the seen: not born checked",
                !born(700, runStart: t.addingTimeInterval(1), seen: seen, now: registered)
            ),
            (
                "seen older than 60 s ignored",
                !born(700, runStart: t.addingTimeInterval(-30), seen: seen, now: t.addingTimeInterval(61))
            ),
            (
                "seen for another shell ignored",
                !born(700, runStart: t.addingTimeInterval(-30), seen: [800: t], now: registered)
            ),
            (
                "process in another pane ignored",
                !born(800, runStart: t.addingTimeInterval(-30), seen: seen, now: registered)
            ),
            ("unknown run start not born checked", !born(700, runStart: nil, seen: seen, now: registered)),
            (
                "seen just before the idle: born checked",
                TeraxPaneSeen.bornChecked(
                    pid: 700, runStart: t.addingTimeInterval(-60), idleStart: t.addingTimeInterval(3), seen: seen,
                    now: registered, descends: descends)
            ),
            (
                "seen mid-run, idle 30 s later: not born checked",
                !TeraxPaneSeen.bornChecked(
                    pid: 700, runStart: t.addingTimeInterval(-60), idleStart: t.addingTimeInterval(30), seen: seen,
                    now: t.addingTimeInterval(33), descends: descends)
            ),
            (
                "remembered seens pruned after 60 s",
                TeraxPaneSeen.pruned(seen, now: t.addingTimeInterval(61)).isEmpty
                    && TeraxPaneSeen.pruned(seen, now: t.addingTimeInterval(60)) == seen
            ),
            (
                "remembered seens bounded, newest kept",
                many.count == TeraxPaneSeen.capacity && many[100] != nil && many[2] == nil
            ),
            ("newest seen per shell wins", refreshed[500] == t),
            ("agy Done kept only while open and at rest", kept.keys.sorted() == ["open"]),
        ]
        var passed = true
        for (name, ok) in checks {
            passed = passed && ok
            print("\(name): \(ok ? "ok" : "FAIL")")
        }
        return passed
    }

    nonisolated private static func request(_ path: String, _ body: Data) -> String? {
        var address = sockaddr_un()
        let bytes = Array(path.utf8)
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else { return nil }
        var payload = body
        payload.append(0x0A)
        TeraxLinkServer.writeAll(fd, payload)
        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = read(fd, &buffer, buffer.count)
            guard count > 0 else { break }
            reply.append(contentsOf: buffer[0..<count])
        }
        return String(data: reply, encoding: .utf8)
    }
}
