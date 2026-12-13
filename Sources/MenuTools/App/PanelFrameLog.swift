import AppKit
import QuartzCore

/// Test hooks for driving the real panel from a script, both off unless their variable is set.
/// `MT_PANEL_TOP_LEFT="x,y"` places the panel's top-left corner there (screen points, Cocoa
/// coordinates) instead of under its menu bar icon. `MT_FRAME_LOG=<path>` appends one line per
/// late display frame while the panel is on screen: epoch seconds and how long the main thread
/// kept the frame waiting, in milliseconds. A frame is late when it arrives more than half a
/// refresh after the one it was due on.
@MainActor
enum PanelFrameLog {
    static let topLeft: NSPoint? = {
        guard let text = ProcessInfo.processInfo.environment["MT_PANEL_TOP_LEFT"] else { return nil }
        let parts = text.split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        return parts.count == 2 ? NSPoint(x: parts[0], y: parts[1]) : nil
    }()

    private static let path = ProcessInfo.processInfo.environment["MT_FRAME_LOG"]
    private static var link: CADisplayLink?
    private static var last: CFTimeInterval = 0
    private static var target = DisplayTarget()

    static func attach(to view: NSView) {
        guard path != nil, link == nil else { return }
        let link = view.displayLink(target: target, selector: #selector(DisplayTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    fileprivate static func tick(_ link: CADisplayLink) {
        defer { last = link.timestamp }
        guard last > 0, let path else { return }
        let interval = link.targetTimestamp - link.timestamp
        let gap = link.timestamp - last
        guard interval > 0, gap > interval * 1.5 else { return }
        let line = String(format: "%.3f %.1f\n", Date().timeIntervalSince1970, (gap - interval) * 1000)
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            FileManager.default.createFile(atPath: path, contents: Data(line.utf8))
        }
    }
}

private final class DisplayTarget: NSObject {
    @MainActor @objc func tick(_ link: CADisplayLink) { PanelFrameLog.tick(link) }
}
