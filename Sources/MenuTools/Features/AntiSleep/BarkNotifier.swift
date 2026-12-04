import Foundation
import Security

/// Rings the iPhone through Bark (free iOS app): a critical alert, which sounds through Silent and
/// Focus, with `call=1` repeating the ringtone for about 30 s. The device key (or the full
/// `https://server/key` link Bark shows) is kept in our own Keychain item, never in UserDefaults.
enum BarkNotifier {
    private static let service = "com.frider.MenuTools.bark"
    private static let account = "device"

    static var isConfigured: Bool { endpoint != nil }

    /// Saves the pasted key or link; empty removes it.
    static func save(_ raw: String) {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        guard !value.isEmpty else { return }
        var add = query
        add[kSecValueData as String] = Data(value.utf8)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    private static func load() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let data = result as? Data
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Server and key. A bare key uses the public server; a link keeps its own (self-hosted) server.
    private static var endpoint: (server: URL, key: String)? {
        guard let raw = load(), !raw.isEmpty else { return nil }
        if raw.contains("://"), let url = URL(string: raw), let host = url.host,
            let key = url.pathComponents.first(where: { $0 != "/" })
        {
            var parts = URLComponents()
            parts.scheme = url.scheme
            parts.host = host
            parts.port = url.port
            guard let server = parts.url else { return nil }
            return (server, key)
        }
        guard raw.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        return (URL(string: "https://api.day.app")!, raw)
    }

    /// Sends one ringing alert. The completion gets nil on success or a short reason.
    static func ring(title: String, body: String, completion: (@Sendable (String?) -> Void)? = nil) {
        guard let endpoint else {
            completion?("No Bark key")
            return
        }
        var url = endpoint.server.appendingPathComponent(endpoint.key)
        url.appendPathComponent(title)
        url.appendPathComponent(body)
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: false)
        parts?.queryItems = [
            URLQueryItem(name: "level", value: "critical"),
            URLQueryItem(name: "volume", value: "8"),
            URLQueryItem(name: "call", value: "1"),
            URLQueryItem(name: "group", value: "MenuTools"),
        ]
        guard let request = parts?.url.map({ URLRequest(url: $0, timeoutInterval: 10) }) else {
            completion?("Bad Bark link")
            return
        }
        URLSession.shared.dataTask(with: request) { _, response, error in
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            if error != nil {
                completion?("Bark unreachable")
            } else if status != 200 {
                completion?("Bark error \(status)")
            } else {
                completion?(nil)
            }
        }.resume()
    }
}
