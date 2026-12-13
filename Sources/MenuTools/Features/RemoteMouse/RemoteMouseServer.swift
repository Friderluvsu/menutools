import CoreGraphics
import CryptoKit
import Foundation
import Network

/// One-port HTTP + WebSocket server on 127.0.0.1: `GET /<token>` serves the touchpad page, `/<token>/ws` carries input.
/// Everything runs on `queue`; the token in the path is the only credential.
final class RemoteMouseServer: @unchecked Sendable {
    let port: UInt16
    private var token: String
    private let queue = DispatchQueue(label: "MenuTools.RemoteMouse", qos: .userInteractive)
    private let injector = MouseInjector()
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]

    /// Number of connected touchpads. Called on the server queue.
    var onClientsChanged: (@Sendable (Int) -> Void)?
    var onFailure: (@Sendable (String) -> Void)?

    private final class Client {
        let connection: NWConnection
        var buffer: [UInt8] = []
        var isWebSocket = false
        init(_ connection: NWConnection) { self.connection = connection }
    }

    init(port: UInt16, token: String) {
        self.port = port
        self.token = token
    }

    func start() throws {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        params.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        // Loopback only: phones reach it through the cloudflared tunnel, never the LAN directly.
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
        let listener = try NWListener(using: params)
        listener.stateUpdateHandler = { [weak self] state in
            if case .failed(let error) = state {
                self?.onFailure?(error.localizedDescription)
                self?.stopOnQueue()
            }
        }
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        listener.start(queue: queue)
        self.listener = listener
    }

    func stop() {
        queue.async { [self] in stopOnQueue() }
    }

    /// Swaps the secret and disconnects touchpads that used the old one.
    func setToken(_ newToken: String) {
        queue.async { [self] in
            token = newToken
            for (id, client) in clients where client.isWebSocket { drop(id) }
        }
    }

    private func stopOnQueue() {
        listener?.cancel()
        listener = nil
        for client in clients.values { client.connection.cancel() }
        clients.removeAll()
        injector.releaseButtons()
        onClientsChanged?(0)
    }

    // MARK: - Connections

    private func accept(_ connection: NWConnection) {
        let client = Client(connection)
        let id = ObjectIdentifier(client)
        clients[id] = client
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.drop(id)
            default: break
            }
        }
        connection.start(queue: queue)
        receive(client)
    }

    private func drop(_ id: ObjectIdentifier) {
        guard let client = clients.removeValue(forKey: id) else { return }
        client.connection.cancel()
        if client.isWebSocket {
            injector.releaseButtons()
            notifyCount()
        }
    }

    private func close(_ client: Client) { drop(ObjectIdentifier(client)) }

    private func notifyCount() {
        onClientsChanged?(clients.values.filter(\.isWebSocket).count)
    }

    private func receive(_ client: Client) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) {
            [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                client.buffer.append(contentsOf: data)
                self.process(client)
            }
            if isComplete || error != nil {
                self.close(client)
            } else if self.clients[ObjectIdentifier(client)] != nil {
                self.receive(client)
            }
        }
    }

    private func process(_ client: Client) {
        if !client.isWebSocket {
            guard let end = Self.headerEnd(client.buffer) else {
                if client.buffer.count > 8192 { close(client) }
                return
            }
            let head = String(decoding: client.buffer[..<end], as: UTF8.self)
            client.buffer.removeFirst(end + 4)
            handleHTTP(head, client)
            guard client.isWebSocket else { return }
        }
        parseFrames(client)
    }

    private static func headerEnd(_ bytes: [UInt8]) -> Int? {
        guard bytes.count >= 4 else { return nil }
        for i in 0...(bytes.count - 4)
        where bytes[i] == 13 && bytes[i + 1] == 10 && bytes[i + 2] == 13 && bytes[i + 3] == 10 {
            return i
        }
        return nil
    }

    // MARK: - HTTP

    private func handleHTTP(_ head: String, _ client: Client) {
        let lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.first?.split(separator: " ") ?? []
        guard requestLine.count >= 2, requestLine[0] == "GET" else {
            return respond(client, status: "405 Method Not Allowed")
        }
        let path = requestLine[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
            .first.map(String.init) ?? ""
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...]
                .trimmingCharacters(in: .whitespaces)
        }

        switch path {
        case "/\(token)", "/\(token)/":
            respond(client, status: "200 OK", type: "text/html; charset=utf-8", body: Data(RemoteMousePage.html.utf8))
        case "/\(token)/ws":
            guard let key = headers["sec-websocket-key"] else { return respond(client, status: "400 Bad Request") }
            let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
            let reply =
                "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                + "Sec-WebSocket-Accept: \(Data(digest).base64EncodedString())\r\n\r\n"
            client.connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in })
            client.isWebSocket = true
            notifyCount()
        default:
            respond(client, status: "404 Not Found")
        }
    }

    private func respond(_ client: Client, status: String, type: String = "text/plain", body: Data = Data()) {
        let head =
            "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n"
            + "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
        client.connection.send(
            content: Data(head.utf8) + body, isComplete: true,
            completion: .contentProcessed { [weak self] _ in self?.close(client) })
    }

    // MARK: - WebSocket

    private func parseFrames(_ client: Client) {
        var buf = client.buffer
        while buf.count >= 2 {
            let opcode = buf[0] & 0x0F
            // Browsers always mask client frames; anything else is not our page.
            guard buf[1] & 0x80 != 0 else { return close(client) }
            var length = Int(buf[1] & 0x7F)
            var offset = 2
            if length == 126 {
                guard buf.count >= 4 else { break }
                length = Int(buf[2]) << 8 | Int(buf[3])
                offset = 4
            } else if length == 127 {
                return close(client)
            }
            guard length <= 4096 else { return close(client) }
            guard buf.count >= offset + 4 + length else { break }
            let mask = Array(buf[offset..<(offset + 4)])
            var payload = Array(buf[(offset + 4)..<(offset + 4 + length)])
            for i in payload.indices { payload[i] ^= mask[i % 4] }
            buf.removeFirst(offset + 4 + length)

            switch opcode {
            case 0x1: injector.handle(String(decoding: payload, as: UTF8.self))
            case 0x8: return close(client)
            case 0x9: sendFrame(opcode: 0xA, payload: payload, to: client)
            default: break
            }
        }
        client.buffer = buf
    }

    private func sendFrame(opcode: UInt8, payload: [UInt8], to client: Client) {
        guard payload.count < 126 else { return }
        let frame = [0x80 | opcode, UInt8(payload.count)] + payload
        client.connection.send(content: Data(frame), completion: .contentProcessed { _ in })
    }
}

/// Turns touchpad commands into synthetic mouse events. Needs Accessibility (post-event) access.
/// Commands: `m dx dy` move, `s dx dy` scroll (px), `c l|r` click, `d` / `u` left button down / up.
final class MouseInjector {
    private let source = CGEventSource(stateID: .hidSystemState)
    private var isLeftDown = false
    private var lastClickTime: TimeInterval = 0
    private var clickCount = 0

    func handle(_ text: String) {
        let parts = text.split(separator: " ")
        guard let command = parts.first else { return }
        let a = parts.count > 1 ? Double(parts[1]) ?? 0 : 0
        let b = parts.count > 2 ? Double(parts[2]) ?? 0 : 0
        switch command {
        case "m": move(dx: a, dy: b)
        case "s": scroll(dx: a, dy: b)
        case "c": click(right: parts.count > 1 && parts[1] == "r")
        case "d": setLeft(down: true)
        case "u": setLeft(down: false)
        default: break
        }
    }

    func releaseButtons() {
        if isLeftDown { setLeft(down: false) }
    }

    private var location: CGPoint { CGEvent(source: nil)?.location ?? .zero }

    private func post(_ type: CGEventType, at point: CGPoint, button: CGMouseButton, clicks: Int64 = 1) {
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
        event?.setIntegerValueField(.mouseEventClickState, value: clicks)
        event?.post(tap: .cghidEventTap)
    }

    private func move(dx: Double, dy: Double) {
        let old = location
        let point = Self.clamp(CGPoint(x: old.x + dx, y: old.y + dy), fallback: old)
        post(isLeftDown ? .leftMouseDragged : .mouseMoved, at: point, button: .left)
    }

    private func scroll(dx: Double, dy: Double) {
        CGEvent(
            scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2,
            wheel1: Int32(dy.rounded()), wheel2: Int32(dx.rounded()), wheel3: 0)?
            .post(tap: .cghidEventTap)
    }

    private func click(right: Bool) {
        let point = location
        if right {
            post(.rightMouseDown, at: point, button: .right)
            post(.rightMouseUp, at: point, button: .right)
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        clickCount = now - lastClickTime < 0.45 ? min(clickCount + 1, 3) : 1
        lastClickTime = now
        post(.leftMouseDown, at: point, button: .left, clicks: Int64(clickCount))
        post(.leftMouseUp, at: point, button: .left, clicks: Int64(clickCount))
    }

    private func setLeft(down: Bool) {
        guard down != isLeftDown else { return }
        isLeftDown = down
        lastClickTime = 0
        post(down ? .leftMouseDown : .leftMouseUp, at: location, button: .left)
    }

    /// Keeps the cursor on a display; a point between displays snaps back onto the one it left.
    private static func clamp(_ point: CGPoint, fallback: CGPoint) -> CGPoint {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        CGGetActiveDisplayList(16, &ids, &count)
        let rects = ids.prefix(Int(count)).map { CGDisplayBounds($0) }
        if rects.contains(where: { $0.contains(point) }) { return point }
        guard let rect = rects.first(where: { $0.contains(fallback) }) ?? rects.first else { return point }
        return CGPoint(x: min(max(point.x, rect.minX), rect.maxX - 1), y: min(max(point.y, rect.minY), rect.maxY - 1))
    }
}
