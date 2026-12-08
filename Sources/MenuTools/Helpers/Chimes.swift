import AppKit
import Foundation
import UserNotifications

/// Sound packs for "needs input", "finished" and "limit warning". `system` keeps the default
/// notification sound and Glass / Tink; the others are short synthesised chimes bundled in
/// `Contents/Resources/chime-<pack>-<event>.wav` (made by `scripts/make-chimes.py`).
enum ChimePack: String, CaseIterable, Identifiable {
    case system
    case soft
    case bells
    case wood
    case air

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "System"
        case .soft: return "Soft"
        case .bells: return "Bells"
        case .wood: return "Wood"
        case .air: return "Air"
        }
    }
}

enum ChimeEvent: String, CaseIterable {
    case input
    case done
    case warning
}

@MainActor
final class ChimeSettings: ObservableObject {
    static let shared = ChimeSettings()
    private static let key = "ChimePack"

    @Published var pack: ChimePack {
        didSet {
            guard pack != oldValue else { return }
            UserDefaults.standard.set(pack.rawValue, forKey: Self.key)
        }
    }

    private init() {
        pack = UserDefaults.standard.string(forKey: Self.key).flatMap(ChimePack.init(rawValue:)) ?? .system
    }

    /// A direct click in Settings: plays even while Rest mode silences alerts.
    func preview(_ event: ChimeEvent) {
        Chimes.sound(for: event, pack: pack)?.play()
    }
}

@MainActor
enum Chimes {
    static func fileName(_ pack: ChimePack, _ event: ChimeEvent) -> String {
        "chime-\(pack.rawValue)-\(event.rawValue)"
    }

    static func notificationSound(_ event: ChimeEvent) -> UNNotificationSound {
        let pack = ChimeSettings.shared.pack
        guard pack != .system else { return .default }
        return UNNotificationSound(named: UNNotificationSoundName(fileName(pack, event) + ".wav"))
    }

    /// Goes through `Alerts`, so Rest mode keeps the Mac silent.
    static func play(_ event: ChimeEvent) {
        guard !Alerts.silenced else { return }
        sound(for: event, pack: ChimeSettings.shared.pack)?.play()
    }

    fileprivate static func sound(for event: ChimeEvent, pack: ChimePack) -> NSSound? {
        if pack == .system {
            return NSSound(named: NSSound.Name(event == .done ? "Tink" : "Glass"))
        }
        return NSSound(named: NSSound.Name(fileName(pack, event)))
    }
}
