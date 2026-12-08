import AppKit
@preconcurrency import ApplicationServices
import Combine
import CoreGraphics
import Foundation

// MARK: - Model

/// One window slot of a layout: a rectangle in units of the screen's visible area (0…1, origin
/// top-left) and the app whose window goes there.
struct LayoutZone: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var x: Double
    var y: Double
    var w: Double
    var h: Double
    var bundleID: String?
    var appName: String?

    var unit: CGRect { CGRect(x: x, y: y, width: w, height: h) }

    init(_ unit: CGRect, bundleID: String? = nil, appName: String? = nil) {
        x = unit.minX
        y = unit.minY
        w = unit.width
        h = unit.height
        self.bundleID = bundleID
        self.appName = appName
    }

    /// The zone's rectangle inside `area` (any coordinate space with a top-left origin).
    func rect(in area: CGRect) -> CGRect {
        CGRect(
            x: (area.minX + area.width * x).rounded(), y: (area.minY + area.height * y).rounded(),
            width: (area.width * w).rounded(), height: (area.height * h).rounded())
    }
}

struct WindowLayoutPreset: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var zones: [LayoutZone]
}

/// Ready-made splits for the editor.
enum LayoutTemplate: String, CaseIterable, Identifiable {
    case halves, leftThird, rightThird, thirds, mainSide, grid, full

    var id: String { rawValue }

    var title: String {
        switch self {
        case .halves: return "½ + ½"
        case .leftThird: return "⅓ + ⅔"
        case .rightThird: return "⅔ + ⅓"
        case .thirds: return "⅓ + ⅓ + ⅓"
        case .mainSide: return "½ + two"
        case .grid: return "2 × 2"
        case .full: return "Full"
        }
    }

    var units: [CGRect] {
        let third = 1.0 / 3.0
        switch self {
        case .halves:
            return [CGRect(x: 0, y: 0, width: 0.5, height: 1), CGRect(x: 0.5, y: 0, width: 0.5, height: 1)]
        case .leftThird:
            return [CGRect(x: 0, y: 0, width: third, height: 1), CGRect(x: third, y: 0, width: 2 * third, height: 1)]
        case .rightThird:
            return [
                CGRect(x: 0, y: 0, width: 2 * third, height: 1), CGRect(x: 2 * third, y: 0, width: third, height: 1),
            ]
        case .thirds:
            return (0..<3).map { CGRect(x: Double($0) * third, y: 0, width: third, height: 1) }
        case .mainSide:
            return [
                CGRect(x: 0, y: 0, width: 0.5, height: 1), CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5),
                CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5),
            ]
        case .grid:
            return [
                CGRect(x: 0, y: 0, width: 0.5, height: 0.5), CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5),
                CGRect(x: 0, y: 0.5, width: 0.5, height: 0.5), CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5),
            ]
        case .full:
            return [CGRect(x: 0, y: 0, width: 1, height: 1)]
        }
    }
}

/// The window a zone click would move: the focused window of the app used before MenuTools.
struct LayoutCurrentWindow: Equatable {
    var bundleID: String
    var name: String
    var pid: pid_t
    /// Where it is now, in units of the screen's visible area. Nil when it could not be read.
    var unit: CGRect?
}

// MARK: - Manager

/// Window layouts: an editor draft (zones with apps), saved presets, and the engine that puts
/// each app's window into its zone, launching apps that are not running. Needs Accessibility.
/// Nothing here polls: the only standing cost is one app-activation observer.
@MainActor
final class WindowLayoutManager: ObservableObject {
    static let shared = WindowLayoutManager()

    private static let presetsKey = "WindowLayoutPresets"
    /// How long a launched app gets to show its first window.
    nonisolated private static let launchTimeout: TimeInterval = 12
    nonisolated private static let queue = DispatchQueue(label: "MenuTools.WindowLayout", qos: .userInitiated)

    @Published private(set) var presets: [WindowLayoutPreset]
    @Published private(set) var draft: [LayoutZone]
    @Published private(set) var template: LayoutTemplate? = .leftThird
    @Published private(set) var current: LayoutCurrentWindow?
    /// The preset being applied (`draftID` for the editor's Apply).
    @Published private(set) var applying: UUID?
    /// Short result of the last action, e.g. "No window: Notes". Nil when all went well.
    @Published private(set) var status: String?

    static let draftID = UUID()

    /// Last frontmost app that is not MenuTools.
    private var lastApp: NSRunningApplication?
    private var activationObserver: NSObjectProtocol?

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.presetsKey),
            let saved = try? JSONDecoder().decode([WindowLayoutPreset].self, from: data)
        {
            presets = saved
        } else {
            presets = []
        }
        draft = LayoutTemplate.leftThird.units.map { LayoutZone($0) }

        let own = Bundle.main.bundleIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier != own { lastApp = front }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self, let app, app.bundleIdentifier != own, app.activationPolicy == .regular else { return }
                self.lastApp = app
            }
        }
    }

    // MARK: Editor

    /// Applies a split. Apps already assigned stay with their slot number.
    func setTemplate(_ next: LayoutTemplate) {
        let old = draft
        draft = next.units.enumerated().map { index, unit in
            LayoutZone(
                unit, bundleID: index < old.count ? old[index].bundleID : nil,
                appName: index < old.count ? old[index].appName : nil)
        }
        template = next
        status = nil
    }

    func assign(zone id: UUID, bundleID: String?, name: String?) {
        guard let index = draft.firstIndex(where: { $0.id == id }) else { return }
        guard draft[index].bundleID != bundleID else { return }
        draft[index].bundleID = bundleID
        draft[index].appName = name
        status = nil
    }

    func removeZone(_ id: UUID) {
        guard draft.count > 1 else { return }
        draft.removeAll { $0.id == id }
        template = nil
    }

    /// Loads a preset into the editor (new zone ids, so saving again makes a copy).
    func edit(_ preset: WindowLayoutPreset) {
        draft = preset.zones.map { LayoutZone($0.unit, bundleID: $0.bundleID, appName: $0.appName) }
        template = LayoutTemplate.allCases.first { $0.units == preset.zones.map(\.unit) }
        status = nil
    }

    /// Fills the editor from the windows on the screen under the pointer, front to back.
    func captureScreen() {
        let area = Self.visibleArea()
        let zones = Self.capture(area: area)
        guard !zones.isEmpty else {
            status = "No windows found"
            return
        }
        draft = zones
        template = LayoutTemplate.allCases.first { $0.units == zones.map(\.unit) }
        status = nil
    }

    var draftHasApps: Bool { draft.contains { $0.bundleID != nil } }

    /// "Telegram + Chrome" from the draft's apps.
    var suggestedName: String {
        var names: [String] = []
        for zone in draft {
            if let name = zone.appName, !names.contains(name) { names.append(name) }
        }
        return names.isEmpty ? "Layout" : names.joined(separator: " + ")
    }

    // MARK: Presets

    func saveDraft(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let zones = draft.filter { $0.bundleID != nil }
        guard !zones.isEmpty else {
            status = "Pick an app first"
            return
        }
        let preset = WindowLayoutPreset(name: trimmed.isEmpty ? suggestedName : trimmed, zones: zones)
        // Same name replaces: saving again after an edit updates the preset.
        if let index = presets.firstIndex(where: { $0.name == preset.name }) {
            presets[index] = preset
        } else {
            presets.append(preset)
        }
        persist()
        status = nil
    }

    func delete(_ id: UUID) {
        guard presets.contains(where: { $0.id == id }) else { return }
        presets.removeAll { $0.id == id }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(presets) {
            UserDefaults.standard.set(data, forKey: Self.presetsKey)
        }
    }

    // MARK: Current window

    /// Reads where the previous app's focused window is (off the main thread). Called when the
    /// page appears; nothing keeps it fresh after that.
    func refreshCurrent() {
        guard let app = lastApp, !app.isTerminated, let bundleID = app.bundleIdentifier else {
            if current != nil { current = nil }
            return
        }
        let pid = app.processIdentifier
        let name = app.localizedName ?? bundleID
        let area = Self.visibleArea()
        let trusted = AXIsProcessTrusted()
        Self.queue.async {
            var unit: CGRect?
            if trusted, let window = Self.focusedWindow(pid: pid), let frame = Self.frame(of: window),
                area.width > 0, area.height > 0
            {
                unit = CGRect(
                    x: (frame.minX - area.minX) / area.width, y: (frame.minY - area.minY) / area.height,
                    width: frame.width / area.width, height: frame.height / area.height)
            }
            let next = LayoutCurrentWindow(bundleID: bundleID, name: name, pid: pid, unit: unit)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { if self.current != next { self.current = next } }
            }
        }
    }

    /// Moves the previous app's focused window into `unit` without changing focus.
    func moveCurrent(to unit: CGRect) {
        guard requireAccess(), let target = current else { return }
        let rect = LayoutZone(unit).rect(in: Self.visibleArea())
        Self.queue.async {
            let moved: Bool
            if let window = Self.focusedWindow(pid: target.pid) {
                Self.leaveFullScreen(window)
                Self.setFrame(window, rect)
                moved = true
            } else {
                moved = false
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if moved {
                        if self.current?.pid == target.pid { self.current?.unit = unit }
                        self.status = nil
                    } else {
                        self.status = "No window: \(target.name)"
                    }
                }
            }
        }
    }

    // MARK: Apply

    func applyDraft() {
        apply(zones: draft, id: Self.draftID)
    }

    func apply(_ preset: WindowLayoutPreset) {
        apply(zones: preset.zones, id: preset.id)
    }

    private func requireAccess() -> Bool {
        if AXIsProcessTrusted() { return true }
        status = "Needs Accessibility"
        return false
    }

    private struct Placement: Sendable {
        let bundleID: String
        let name: String
        let rect: CGRect
        /// 0 for an app's first zone, 1 for its second window, and so on.
        let windowIndex: Int
        var launched: Bool
    }

    private func apply(zones: [LayoutZone], id: UUID) {
        guard applying == nil, requireAccess() else { return }
        let area = Self.visibleArea()
        var seen: [String: Int] = [:]
        var placements: [Placement] = zones.compactMap { zone in
            guard let bundleID = zone.bundleID else { return nil }
            let index = seen[bundleID, default: 0]
            seen[bundleID] = index + 1
            return Placement(
                bundleID: bundleID, name: zone.appName ?? bundleID, rect: zone.rect(in: area), windowIndex: index,
                launched: false)
        }
        guard !placements.isEmpty else {
            status = "Pick an app first"
            return
        }
        applying = id
        status = nil

        Task { @MainActor in
            // Launch what is not running. All launches start together; the placing below waits.
            var notInstalled: [String] = []
            var launched = Set<String>()
            for bundleID in seen.keys where Self.runningApp(bundleID) == nil {
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
                    notInstalled.append(placements.first { $0.bundleID == bundleID }?.name ?? bundleID)
                    continue
                }
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.activates = false
                _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
                launched.insert(bundleID)
            }
            placements.removeAll { Self.runningApp($0.bundleID) == nil && !launched.contains($0.bundleID) }
            for index in placements.indices where launched.contains(placements[index].bundleID) {
                placements[index].launched = true
            }

            let work = placements
            let failed: [String] = await withCheckedContinuation { continuation in
                Self.queue.async { continuation.resume(returning: Self.place(work)) }
            }

            var problems: [String] = []
            if !notInstalled.isEmpty { problems.append("Not installed: " + notInstalled.joined(separator: ", ")) }
            if !failed.isEmpty { problems.append("No window: " + failed.joined(separator: ", ")) }
            self.status = problems.isEmpty ? nil : problems.joined(separator: " · ")
            self.applying = nil
        }
    }

    // MARK: Engine (background queue)

    nonisolated private static func runningApp(_ bundleID: String) -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated }
    }

    /// Places every window, then brings the apps forward so the first zone's app ends up in front.
    /// Returns the names of apps that never showed a window.
    nonisolated private static func place(_ placements: [Placement]) -> [String] {
        var failed: [String] = []
        var placed: [(app: NSRunningApplication, window: AXUIElement, placement: Placement)] = []
        var reopened = Set<String>()

        for placement in placements {
            let deadline = Date().addingTimeInterval(placement.launched ? launchTimeout : 4)
            var found: (NSRunningApplication, AXUIElement)?
            var waited: TimeInterval = 0
            while found == nil, Date() < deadline {
                if let app = runningApp(placement.bundleID) {
                    if app.isHidden { app.unhide() }
                    let windows = standardWindows(pid: app.processIdentifier)
                    if placement.windowIndex < windows.count {
                        found = (app, windows[placement.windowIndex])
                        break
                    }
                    // Running with no window (all closed): a second open makes most apps show one.
                    if windows.isEmpty, !placement.launched, waited >= 0.3, reopened.insert(placement.bundleID).inserted {
                        reopen(app)
                    }
                    // A second zone for an app with one window has nothing to wait for.
                    if !windows.isEmpty, placement.windowIndex >= windows.count, waited >= 1 { break }
                }
                Thread.sleep(forTimeInterval: 0.15)
                waited += 0.15
            }
            guard let (app, window) = found else {
                if !failed.contains(placement.name) { failed.append(placement.name) }
                continue
            }
            setBool(window, kAXMinimizedAttribute, false)
            leaveFullScreen(window)
            setFrame(window, placement.rect)
            placed.append((app, window, placement))
        }

        // A just-launched app often restores its own saved frame a moment after the first window.
        if placed.contains(where: { $0.placement.launched }) {
            Thread.sleep(forTimeInterval: 0.6)
            for item in placed where item.placement.launched { setFrame(item.window, item.placement.rect) }
        }

        // Back to front, so the first zone's app is frontmost at the end.
        for item in placed.reversed() {
            AXUIElementPerformAction(item.window, kAXRaiseAction as CFString)
            let appElement = AXUIElementCreateApplication(item.app.processIdentifier)
            AXUIElementSetAttributeValue(appElement, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            Thread.sleep(forTimeInterval: 0.05)
        }
        return failed
    }

    nonisolated private static func reopen(_ app: NSRunningApplication) {
        guard let url = app.bundleURL else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: configuration, completionHandler: nil)
    }

    /// The app's normal windows, front to back. Falls back to any window of a usable size for apps
    /// that do not report the standard subrole.
    nonisolated private static func standardWindows(pid: pid_t) -> [AXUIElement] {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 1)
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(appElement, kAXWindowsAttribute as CFString, &value) == .success,
            let windows = value as? [AXUIElement]
        else { return [] }
        let standard = windows.filter { string($0, kAXSubroleAttribute) == (kAXStandardWindowSubrole as String) }
        if !standard.isEmpty { return standard }
        return windows.filter {
            guard let frame = frame(of: $0) else { return false }
            return frame.width > 200 && frame.height > 120
        }
    }

    nonisolated private static func focusedWindow(pid: pid_t) -> AXUIElement? {
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 1)
        for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var value: AnyObject?
            if AXUIElementCopyAttributeValue(appElement, attribute as CFString, &value) == .success, let value,
                CFGetTypeID(value) == AXUIElementGetTypeID()
            {
                return (value as! AXUIElement)
            }
        }
        return standardWindows(pid: pid).first
    }

    nonisolated private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    nonisolated private static func setBool(_ element: AXUIElement, _ attribute: String, _ flag: Bool) {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
            let now = value as? Bool, now != flag
        else { return }
        AXUIElementSetAttributeValue(element, attribute as CFString, flag ? kCFBooleanTrue : kCFBooleanFalse)
    }

    /// A window in its own full-screen Space cannot be moved; take it out and let the animation end.
    nonisolated private static func leaveFullScreen(_ window: AXUIElement) {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &value) == .success,
            (value as? Bool) == true
        else { return }
        AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanFalse)
        Thread.sleep(forTimeInterval: 1.0)
    }

    nonisolated private static func frame(of window: AXUIElement) -> CGRect? {
        var positionValue: AnyObject?
        var sizeValue: AnyObject?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &positionValue) == .success,
            AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeValue) == .success,
            let positionValue, let sizeValue,
            CFGetTypeID(positionValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID()
        else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &origin),
            AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// Position, size, position: the first move gets the window onto the target screen so the size
    /// is not clamped by the old one, and the last corrects a position the resize shifted.
    nonisolated private static func setFrame(_ window: AXUIElement, _ rect: CGRect) {
        var position = rect.origin
        var size = rect.size
        guard let positionValue = AXValueCreate(.cgPoint, &position), let sizeValue = AXValueCreate(.cgSize, &size)
        else { return }
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, positionValue)
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, positionValue)
    }

    // MARK: Screen

    /// Visible area (no menu bar, no Dock) of the screen under the pointer, in Accessibility
    /// coordinates: origin at the top-left of the primary screen.
    static func visibleArea() -> CGRect {
        let mouse = NSEvent.mouseLocation
        let screen =
            NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen, let primary = NSScreen.screens.first else {
            return CGRect(x: 0, y: 0, width: 1440, height: 900)
        }
        let visible = screen.visibleFrame
        return CGRect(
            x: visible.minX, y: primary.frame.height - visible.maxY, width: visible.width, height: visible.height)
    }

    /// Width ÷ height of that area, for the editor's small screen.
    static var screenAspect: CGFloat {
        let area = visibleArea()
        return area.height > 0 ? area.width / area.height : 1.6
    }

    // MARK: Capture

    /// On-screen windows of regular apps inside `area`, front to back, as zones. Edges within 3%
    /// of a twelfth of the screen snap to it, and a window hidden behind the ones in front is
    /// left out. Window bounds come from the window server: no Accessibility, no window titles.
    private static func capture(area: CGRect) -> [LayoutZone] {
        guard area.width > 0, area.height > 0,
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]]
        else { return [] }
        let own = ProcessInfo.processInfo.processIdentifier
        var zones: [LayoutZone] = []
        var apps: [pid_t: NSRunningApplication?] = [:]

        for info in list {
            guard zones.count < 6,
                (info[kCGWindowLayer as String] as? Int) == 0,
                let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != own,
                let boundsInfo = info[kCGWindowBounds as String] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary),
                bounds.width >= 200, bounds.height >= 120,
                area.contains(CGPoint(x: bounds.midX, y: bounds.midY))
            else { continue }
            if apps[pid] == nil { apps[pid] = .some(NSRunningApplication(processIdentifier: pid)) }
            guard let app = apps[pid] ?? nil, app.activationPolicy == .regular, let bundleID = app.bundleIdentifier
            else { continue }

            let clipped = bounds.intersection(area)
            let unit = CGRect(
                x: snap((clipped.minX - area.minX) / area.width), y: snap((clipped.minY - area.minY) / area.height),
                width: 0, height: 0
            ).union(
                CGRect(
                    x: snap((clipped.maxX - area.minX) / area.width),
                    y: snap((clipped.maxY - area.minY) / area.height), width: 0, height: 0))
            guard unit.width >= 0.08, unit.height >= 0.08 else { continue }
            guard !isCovered(unit, by: zones.map(\.unit)) else { continue }
            zones.append(LayoutZone(unit, bundleID: bundleID, appName: app.localizedName ?? bundleID))
        }
        return zones
    }

    private static func snap(_ value: Double) -> Double {
        let clamped = min(max(value, 0), 1)
        let grid = (clamped * 12).rounded() / 12
        return abs(grid - clamped) <= 0.03 ? grid : clamped
    }

    /// True when at least 85% of `unit` lies under the rectangles in front (sampled on a grid).
    private static func isCovered(_ unit: CGRect, by front: [CGRect]) -> Bool {
        guard !front.isEmpty else { return false }
        var hidden = 0
        let steps = 12
        for row in 0..<steps {
            for column in 0..<steps {
                let point = CGPoint(
                    x: unit.minX + unit.width * (Double(column) + 0.5) / Double(steps),
                    y: unit.minY + unit.height * (Double(row) + 0.5) / Double(steps))
                if front.contains(where: { $0.contains(point) }) { hidden += 1 }
            }
        }
        return Double(hidden) >= Double(steps * steps) * 0.85
    }
}

// MARK: - App icons

/// Finder icons by bundle id, looked up once each.
@MainActor
enum LayoutAppIcon {
    private static var cache: [String: NSImage] = [:]

    static func image(_ bundleID: String) -> NSImage? {
        if let cached = cache[bundleID] { return cached }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        cache[bundleID] = icon
        return icon
    }
}
