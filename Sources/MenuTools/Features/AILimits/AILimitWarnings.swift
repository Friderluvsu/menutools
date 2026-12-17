import Foundation
import UserNotifications

/// Announces a provider's limit window at 80% and 95%. State is per window (provider + label):
/// the highest level already announced and the window's reset time. Saved in UserDefaults
/// `AILimitWarningsState`, so a relaunch does not repeat a warning.
struct AILimitWarningState: Codable, Equatable {
    var level: Int
    var resetsAt: Double?
}

@MainActor
final class AILimitWarnings {
    static let thresholds = [80, 95]
    private static let stateKey = "AILimitWarningsState"
    /// Reset times drift by seconds between fetches; a later window is at least this far ahead.
    private static let resetTolerance: TimeInterval = 600

    private var state: [String: AILimitWarningState]

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.stateKey),
            let saved = try? JSONDecoder().decode([String: AILimitWarningState].self, from: data)
        {
            state = saved
        } else {
            state = [:]
        }
    }

    /// Call after a successful fresh fetch of an enabled provider.
    func check(_ usage: AIProviderUsage, now: Date = .now) {
        var changed = false
        for window in usage.windows {
            let key = "\(usage.provider.rawValue)|\(window.label)"
            let percent = window.usedFraction * 100
            let resets = window.resetsAt?.timeIntervalSince1970

            if var saved = state[key] {
                // Rollover: the window's reset moved to a later one, or has passed.
                if let old = saved.resetsAt, let new = resets, new > old + Self.resetTolerance {
                    state[key] = nil
                    changed = true
                } else if let old = saved.resetsAt, old <= now.timeIntervalSince1970 {
                    state[key] = nil
                    changed = true
                } else if percent < Double(Self.thresholds[0]) {
                    state[key] = nil
                    changed = true
                } else if saved.resetsAt != resets, resets != nil {
                    saved.resetsAt = resets
                    state[key] = saved
                    changed = true
                }
            }

            let stored = state[key]?.level ?? 0
            guard let level = Self.thresholds.last(where: { percent >= Double($0) }), level > stored else { continue }
            state[key] = AILimitWarningState(level: level, resetsAt: resets)
            changed = true
            post(usage.provider, window, percent: percent, level: level, now: now)
        }
        if changed, let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: Self.stateKey)
        }
    }

    private func post(_ provider: AIProvider, _ window: AIUsageWindow, percent: Double, level: Int, now: Date) {
        SessionNotifier.ensurePermission()
        let content = UNMutableNotificationContent()
        content.title = "\(provider.displayName) \(window.label) limit at \(Int(percent.rounded()))%"
        if let reset = window.resetsAt, reset > now {
            content.body = "Resets in \(AIResetFormatter.short(until: reset, now: now))"
        }
        content.sound = Chimes.notificationSound(.warning)
        let slug = window.label.lowercased().filter { $0.isLetter || $0.isNumber }
        Alerts.post(
            UNNotificationRequest(
                identifier: "ai-limit-\(provider.rawValue)-\(slug)-\(level)", content: content, trigger: nil))
    }
}
