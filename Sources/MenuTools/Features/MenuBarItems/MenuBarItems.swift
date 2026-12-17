import AppKit
import Combine

/// Things shown beside the menu bar icon (Settings → General → Menu bar). Stats are monochrome SF
/// Symbols in the menu bar's text colour with a value. Switches are drawn filled in their quick-tile
/// colour while on; while off they are hidden ("Only on", the default) or an outline in the text colour.
enum MenuBarItem: String, CaseIterable, Identifiable {
    case awake
    case lid
    case rest
    case lowPower
    case sleepDone
    case wakeDone
    case vpn
    case spoof
    case cpu
    case temperature
    case memory
    case network

    var id: String { rawValue }

    var title: String {
        switch self {
        case .awake: return "Awake"
        case .lid: return "Closed-lid"
        case .rest: return "Rest"
        case .lowPower: return "Low Power"
        case .sleepDone: return "Sleep when done"
        case .wakeDone: return "Wake me when done"
        case .vpn: return "VPN"
        case .spoof: return "SpoofDPI"
        case .cpu: return "CPU"
        case .temperature: return "Temperature"
        case .memory: return "Memory"
        case .network: return "Download speed"
        }
    }

    /// Settings chip symbol.
    var symbol: String {
        switch self {
        case .awake: return "cup.and.saucer"
        case .lid: return "laptopcomputer"
        case .rest: return "moon.stars"
        case .lowPower: return "leaf"
        case .sleepDone: return "moon.zzz"
        case .wakeDone: return "bell"
        case .vpn: return "lock.shield"
        case .spoof: return "bolt.horizontal"
        case .cpu: return "cpu"
        case .temperature: return "thermometer.medium"
        case .memory: return "memorychip"
        case .network: return "arrow.down"
        }
    }

    /// Values that come from the system monitor's 2 s sampler.
    var isStat: Bool { [.cpu, .temperature, .memory, .network].contains(self) }
    var isNetworkBypass: Bool { self == .vpn || self == .spoof }
    /// On / off things (everything but the stats).
    var isSwitch: Bool { !isStat }

    /// The quick tile's colour, used for the symbol while the switch is on.
    var color: NSColor? {
        switch self {
        case .awake: return .systemOrange
        case .lid: return .systemIndigo
        case .rest: return .systemTeal
        case .lowPower: return .systemYellow
        case .sleepDone: return .systemPurple
        case .wakeDone: return .systemPink
        case .vpn: return .systemGreen
        case .spoof: return .systemCyan
        case .cpu, .temperature, .memory, .network: return nil
        }
    }

    static var switches: [MenuBarItem] { allCases.filter(\.isSwitch) }
    static var stats: [MenuBarItem] { allCases.filter(\.isStat) }
}

/// One piece of the menu bar title.
struct MenuBarSegment: Equatable {
    var symbol: String
    /// false draws the symbol dimmed (used where the symbol has no filled form).
    var strong = true
    var text: String?
    /// Drawn in this colour instead of the menu bar's text colour (a switch that is on).
    var color: NSColor?
}

/// Which items are on, in the fixed order of `MenuBarItem.allCases` (UserDefaults `MenuBarItems`).
@MainActor
final class MenuBarItemsStore: ObservableObject {
    static let shared = MenuBarItemsStore()
    private static let key = "MenuBarItems"
    private static let onlyOnKey = "MenuBarItemsOnlyOn"
    /// Set once the switches added after the first release (Rest, Low Power, Sleep / Wake when done)
    /// have been turned on for an existing selection.
    private static let addedSwitchesKey = "MenuBarItemsAddedAfterDone"
    private static let addedSwitches: [MenuBarItem] = [.rest, .lowPower, .sleepDone, .wakeDone]

    @Published private(set) var items: Set<MenuBarItem>
    /// Switches show only while on (default). Off draws them as outlines the whole time.
    @Published var onlyOn: Bool {
        didSet { UserDefaults.standard.set(onlyOn, forKey: Self.onlyOnKey) }
    }

    private init() {
        let defaults = UserDefaults.standard
        var chosen: Set<MenuBarItem>
        if let saved = defaults.stringArray(forKey: Self.key) {
            chosen = Set(saved.compactMap(MenuBarItem.init(rawValue:)))
        } else {
            // Older builds had one "Menu bar label" choice. A new install shows every switch while on.
            switch defaults.string(forKey: "StatusDisplayMode") {
            case "Icon + Anti-Sleep Timer": chosen = [.awake]
            case "Icon + VPN / Spoof Status": chosen = [.vpn, .spoof]
            case nil: chosen = Set(MenuBarItem.switches)
            default: chosen = []
            }
        }
        let addSwitches = !defaults.bool(forKey: Self.addedSwitchesKey)
        // Hidden while off, so turning them on for an existing selection adds nothing until armed.
        if addSwitches { chosen.formUnion(Self.addedSwitches) }
        items = chosen
        onlyOn = defaults.object(forKey: Self.onlyOnKey) as? Bool ?? true
        if addSwitches {
            defaults.set(true, forKey: Self.addedSwitchesKey)
            save()
        }
    }

    private func save() {
        UserDefaults.standard.set(MenuBarItem.allCases.filter(items.contains).map(\.rawValue), forKey: Self.key)
    }

    func toggle(_ item: MenuBarItem) {
        if items.contains(item) { items.remove(item) } else { items.insert(item) }
        save()
    }

    var ordered: [MenuBarItem] { MenuBarItem.allCases.filter(items.contains) }
    var needsStats: Bool { items.contains { $0.isStat } }
    var needsNetworkBypass: Bool { items.contains { $0.isNetworkBypass } }
}

extension AppState {
    /// Whether a switch item is on (armed, connected, running). Stats are always "on".
    func menuBarItemIsOn(_ item: MenuBarItem) -> Bool {
        switch item {
        case .awake: return antiSleep.awakeOn
        case .lid: return antiSleep.lidOn
        case .rest: return restMode.isOn
        case .lowPower: return battery.isLowPowerMode
        case .sleepDone: return afterDone.sleepArmed
        case .wakeDone: return afterDone.wakeArmed || afterDone.alarmOn
        case .vpn: return network.isVPNConnected
        case .spoof: return network.isSpoofDPIRunning
        case .cpu, .temperature, .memory, .network: return true
        }
    }

    /// The menu bar title pieces for the chosen items. With `onlyOn`, switches that are off are left out.
    func menuBarSegments(_ items: [MenuBarItem], onlyOn: Bool) -> [MenuBarSegment] {
        let stats = systemMonitor.menuBarStats
        return items.compactMap { item in
            let on = menuBarItemIsOn(item)
            if item.isSwitch && !on && onlyOn { return nil }
            let color = on ? item.color : nil
            switch item {
            case .awake:
                return MenuBarSegment(
                    symbol: on ? "cup.and.saucer.fill" : "cup.and.saucer",
                    text: on ? countdown(antiSleep.statusText) : nil, color: color)
            case .lid:
                return MenuBarSegment(
                    symbol: "laptopcomputer", strong: on,
                    text: on ? countdown(antiSleep.lidStatusText) : nil, color: color)
            case .rest:
                return MenuBarSegment(symbol: on ? "moon.stars.fill" : "moon.stars", color: color)
            case .lowPower:
                return MenuBarSegment(symbol: on ? "leaf.fill" : "leaf", color: color)
            case .sleepDone:
                return MenuBarSegment(symbol: on ? "moon.zzz.fill" : "moon.zzz", color: color)
            case .wakeDone:
                let symbol = afterDone.alarmOn ? "bell.and.waves.left.and.right.fill" : on ? "bell.fill" : "bell"
                return MenuBarSegment(symbol: symbol, color: color)
            case .vpn:
                return MenuBarSegment(symbol: on ? "lock.shield.fill" : "lock.shield", color: color)
            case .spoof:
                return MenuBarSegment(symbol: on ? "bolt.horizontal.fill" : "bolt.horizontal", color: color)
            case .cpu:
                return MenuBarSegment(symbol: "cpu", text: Self.fixed("\(Int(stats.cpu.rounded()))%", width: 4))
            case .temperature:
                return MenuBarSegment(
                    symbol: "thermometer.medium",
                    text: Self.fixed(stats.temperature.map { "\(Int($0.rounded()))°" } ?? "–", width: 4))
            case .memory:
                return MenuBarSegment(symbol: "memorychip", text: Self.fixed("\(Int(stats.memory.rounded()))%", width: 4))
            case .network:
                return MenuBarSegment(symbol: "arrow.down", text: Self.fixed(Self.speed(stats.downKBps), width: 4))
            }
        }
    }

    /// Only a running countdown is written; an open-ended session is shown by the filled symbol.
    private func countdown(_ text: String) -> String? {
        text == "On" || text == "OFF" ? nil : text
    }

    /// Left-padded with figure spaces (digit width), so "9%" → "10%" does not resize the status item
    /// and shift every menu bar item to its left.
    private static func fixed(_ text: String, width: Int) -> String {
        String(repeating: "\u{2007}", count: max(0, width - text.count)) + text
    }

    private static func speed(_ kbps: Double) -> String {
        if kbps >= 1024 * 10 { return String(format: "%.0fM", kbps / 1024) }
        if kbps >= 1024 { return String(format: "%.1fM", kbps / 1024) }
        return String(format: "%.0fK", kbps)
    }
}

enum MenuBarTitleRenderer {
    /// Symbols and values as one attributed title. Symbols are drawn in `labelColor` (or the segment's
    /// colour) at draw time, so they follow a dark or light menu bar.
    static func title(_ segments: [MenuBarSegment], font: NSFont) -> NSAttributedString {
        let text = NSMutableAttributedString()
        let digits = NSFont.monospacedDigitSystemFont(ofSize: font.pointSize, weight: .regular)
        let config = NSImage.SymbolConfiguration(pointSize: font.pointSize - 1, weight: .medium)
        for segment in segments {
            text.append(NSAttributedString(string: text.length == 0 ? " " : "  ", attributes: [.font: font]))
            if let glyph = NSImage(systemSymbolName: segment.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            {
                let alpha: CGFloat = segment.strong ? 1 : 0.45
                let tint = segment.color ?? NSColor.labelColor.withAlphaComponent(alpha)
                let icon = NSImage(size: glyph.size, flipped: false) { rect in
                    glyph.draw(in: rect)
                    tint.set()
                    rect.fill(using: .sourceAtop)
                    return true
                }
                let attachment = NSTextAttachment()
                attachment.image = icon
                attachment.bounds = CGRect(
                    x: 0, y: (font.capHeight - glyph.size.height) / 2, width: glyph.size.width,
                    height: glyph.size.height)
                text.append(NSAttributedString(attachment: attachment))
            }
            if let value = segment.text {
                text.append(
                    NSAttributedString(
                        string: " " + value, attributes: [.font: digits, .foregroundColor: NSColor.labelColor]))
            }
        }
        return text
    }
}
