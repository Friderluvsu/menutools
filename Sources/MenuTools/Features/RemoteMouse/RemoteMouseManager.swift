import ApplicationServices
import Foundation

/// Phone-as-touchpad. One path for every network: the server listens on loopback only and a
/// Cloudflare quick tunnel (`cloudflared`, no account) gives the phone an https link.
@MainActor
final class RemoteMouseManager: ObservableObject {
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Keys.enabled)
            isEnabled ? start() : stop()
        }
    }
    @Published private(set) var clientCount = 0
    /// Full link with the secret, nil until the tunnel is up.
    @Published private(set) var url: String?
    @Published private(set) var isStarting = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var canPostEvents = CGPreflightPostEventAccess()

    let port: UInt16 = 8765
    private var token: String
    private var server: RemoteMouseServer?
    private var tunnel: Process?
    private var tunnelURL: String? { didSet { url = tunnelURL.map { "\($0)/\(token)" } } }

    private enum Keys {
        static let enabled = "RemoteMouse.Enabled"
        static let token = "RemoteMouse.Token"
    }

    init() {
        isEnabled = UserDefaults.standard.bool(forKey: Keys.enabled)
        token = UserDefaults.standard.string(forKey: Keys.token) ?? ""
        if token.isEmpty { regenerateToken() }
        if isEnabled { start() }
    }

    func start() {
        guard server == nil else { return }
        errorMessage = nil
        guard let path = Shell.which("cloudflared") else {
            errorMessage = "Needs cloudflared: brew install cloudflared"
            return
        }
        let server = RemoteMouseServer(port: port, token: token)
        server.onClientsChanged = { [weak self] count in Task { @MainActor in self?.clientCount = count } }
        server.onFailure = { [weak self] message in
            Task { @MainActor in self?.fail("Port 8765: \(message)") }
        }
        do {
            try server.start()
            self.server = server
        } catch {
            return fail(error.localizedDescription)
        }
        startTunnel(path)
    }

    func stop() {
        server?.stop()
        server = nil
        let process = tunnel
        tunnel = nil
        process?.terminate()
        tunnelURL = nil
        isStarting = false
        clientCount = 0
    }

    /// New secret link: every phone has to rescan.
    func regenerateToken() {
        let chars = Array("abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        token = String((0..<16).map { _ in chars.randomElement()! })
        UserDefaults.standard.set(token, forKey: Keys.token)
        server?.setToken(token)
        url = tunnelURL.map { "\($0)/\(token)" }
    }

    func requestAccess() {
        _ = CGRequestPostEventAccess()
        canPostEvents = CGPreflightPostEventAccess()
    }

    func refreshPermission() { canPostEvents = CGPreflightPostEventAccess() }

    private func fail(_ message: String) {
        stop()
        errorMessage = message
    }

    private func startTunnel(_ path: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = ["tunnel", "--no-autoupdate", "--url", "http://127.0.0.1:\(port)"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            let text = String(decoding: data, as: UTF8.self)
            guard
                let range = text.range(
                    of: #"https://(?!api\.)[a-z0-9-]+\.trycloudflare\.com"#, options: .regularExpression)
            else { return }
            let found = String(text[range])
            Task { @MainActor in
                guard let self, self.tunnel === process else { return }
                self.tunnelURL = found
                self.isStarting = false
            }
        }
        process.terminationHandler = { [weak self] finished in
            Task { @MainActor in
                guard let self, self.tunnel === finished else { return }
                self.fail("Tunnel stopped")
            }
        }
        do {
            try process.run()
            tunnel = process
            isStarting = true
        } catch {
            fail("cloudflared: \(error.localizedDescription)")
        }
    }
}
