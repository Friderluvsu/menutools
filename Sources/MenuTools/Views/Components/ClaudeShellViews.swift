import AppKit
import SwiftUI

/// Command shells of a Claude row: a terminal icon with the count, plus the ports when any listen.
/// Green while one of them is a command Claude waits on; grey when only servers, watchers or
/// detached processes are left.
struct ShellsChip: View {
    let shells: [ClaudeBackgroundJobs.Shell]
    let onOpen: () -> Void

    var body: some View {
        let now = Date()
        let color = shells.contains { $0.countsAsJob(now: now) } ? SessionStatusTone.running.color : Color.secondary
        let ports = shells.flatMap(\.ports)
        Button(action: onOpen) {
            HStack(spacing: 3) {
                Image(systemName: "terminal")
                    .font(.system(size: 8.5, weight: .bold))
                Text(verbatim: "\(shells.count)")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                if let first = ports.first {
                    Text(verbatim: ports.count > 1 ? ":\(first) +\(ports.count - 1)" : ":\(first)")
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .opacity(0.85)
                }
            }
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.14), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .suppressesFocusRing()
        .help(help)
        .accessibilityLabel("\(shells.count) shells. Show them")
    }

    private var help: String {
        let lines = shells.map { shell in
            let ports = shell.portsText.map { "  " + $0 } ?? ""
            return "$ " + String(shell.displayCommand.prefix(80)) + ports
        }
        return (lines + ["Click to show the shells"]).joined(separator: "\n")
    }
}

/// The shells in a row's details: a header with what runs and the ports, unfolding into one row per
/// shell. Click a row for its output.
struct ShellSection: View {
    @EnvironmentObject private var selection: SessionDetailSelection
    let id: String
    let shells: [ClaudeBackgroundJobs.Shell]

    static let shownAtFirst = 4

    var body: some View {
        let expanded = selection.isExpanded(.shells, of: id, fallback: false)
        let now = Date()
        let jobs = shells.filter { $0.countsAsJob(now: now) }.count
        let ports = shells.flatMap(\.ports)
        DetailSectionBox(
            icon: "terminal",
            title: shells.count == 1 ? "Shell" : "Shells",
            tint: jobs > 0 ? SessionStatusTone.running.color : .secondary,
            isExpanded: expanded,
            toggle: { selection.toggle(.shells, of: id, fallback: false) },
            trailing: {
                if jobs > 0 { DetailPill(text: "\(jobs) running", color: SessionStatusTone.running.color) }
                ForEach(ports.prefix(2), id: \.self) { port in
                    DetailPill(text: ":\(port)", color: .accentColor)
                }
                if ports.count > 2 { DetailPill(text: "+\(ports.count - 2)", color: .accentColor) }
                if !expanded, jobs == 0, ports.isEmpty, let first = shells.first {
                    Text(verbatim: first.displayCommand)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            },
            content: { rows }
        )
    }

    private var rows: some View {
        let showsAll = selection.showsAll(.shells, of: id)
        let visible = showsAll ? shells : Array(shells.prefix(Self.shownAtFirst))
        // Ages read in seconds for the first minute, then in minutes.
        let young = visible.contains { ($0.startedAt.map { -$0.timeIntervalSinceNow } ?? .infinity) < 60 }
        return TimelineView(.periodic(from: .now, by: young ? 1 : 5)) { context in
            VStack(alignment: .leading, spacing: 1) {
                ForEach(visible) { ShellRow(shell: $0, now: context.date) }
                if shells.count > Self.shownAtFirst {
                    DetailShowAllButton(total: shells.count, showsAll: showsAll) {
                        selection.toggleShowsAll(.shells, of: id)
                    }
                }
            }
        }
    }
}

/// The command, then what runs it and for how long; open buttons for its ports.
private struct ShellRow: View {
    let shell: ClaudeBackgroundJobs.Shell
    let now: Date

    var body: some View {
        HStack(alignment: .center, spacing: 4) {
            Button(action: openOutput) {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: shell.isServer ? "network" : "circle.fill")
                        .font(.system(size: shell.isServer ? 9 : 5.5, weight: .semibold))
                        .foregroundStyle(
                            shell.isServer
                                ? Color.accentColor
                                : shell.countsAsJob(now: now) ? SessionStatusTone.running.color : Color.secondary
                        )
                        .frame(width: 10, height: 12)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: shell.displayCommand)
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.primary.opacity(0.9))
                            .lineLimit(2)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(verbatim: meta)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 3)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .suppressesFocusRing()
            .help(help)

            ForEach(shell.ports.prefix(2), id: \.self) { port in
                Button {
                    ShellActions.openPort(port)
                } label: {
                    HStack(spacing: 2) {
                        Image(systemName: "safari")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text(verbatim: ":\(port)")
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.accentColor.opacity(0.12), in: Capsule())
                    .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .suppressesFocusRing()
                .fixedSize()
                .help("Open http://localhost:\(port)")
            }
            .padding(.trailing, 4)
        }
        .hoverHighlight(cornerRadius: 4)
        .contextMenu {
            if shell.outputPath != nil { Button("Show Output") { openOutput() } }
            ForEach(shell.ports, id: \.self) { port in
                Button("Open localhost:\(port)") { ShellActions.openPort(port) }
            }
            Divider()
            Button("Copy Command") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(shell.command, forType: .string)
            }
            if let path = shell.outputPath {
                Button("Show Output File in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
            }
        }
    }

    private var meta: String {
        [
            shell.program, shell.age(now: now), shell.detached ? "detached" : nil,
            !shell.isServer && shell.isWatcher ? "watching" : nil,
        ].compactMap { $0 }
            .joined(separator: " · ")
    }

    private var help: String {
        let action = shell.outputPath != nil ? "Click to view what it prints" : "Its output is not in a file"
        var note = shell.detached ? "\nIts shell has exited; it keeps running on its own" : ""
        if !shell.isServer, !shell.countsAsJob(now: now) {
            note += "\nClaude is not waiting for it to end"
        }
        return "$ " + shell.command + note + "\n" + action
    }

    private func openOutput() {
        ShellOutputWindows.show(shell)
    }
}

enum ShellActions {
    @MainActor static func openPort(_ port: Int) {
        guard (1...65_535).contains(port), let url = URL(string: "http://localhost:\(port)") else { return }
        NSWorkspace.shared.open(url)
    }
}

/// One window per output file, reused when the same shell is opened again.
@MainActor
enum ShellOutputWindows {
    private static var windows: [String: NSWindow] = [:]
    private static var observers: [String: NSObjectProtocol] = [:]

    static func show(_ shell: ClaudeBackgroundJobs.Shell) {
        guard let path = shell.outputPath else { return }
        NSApp.activate(ignoringOtherApps: true)
        if let window = windows[path] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 440),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = shell.program.map { "\($0) · Claude shell" } ?? "Claude shell"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 360, height: 200)
        window.contentView = NSHostingView(rootView: ShellOutputView(shell: shell, path: path))
        window.center()
        windows[path] = window
        observers[path] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                // Dropping the view stops its file polling.
                windows[path]?.contentView = nil
                windows[path] = nil
                if let observer = observers.removeValue(forKey: path) {
                    NotificationCenter.default.removeObserver(observer)
                }
            }
        }
        window.makeKeyAndOrderFront(nil)
    }
}

/// The tail of a shell's output file, re-read every second while the window is open.
private struct ShellOutputView: View {
    let shell: ClaudeBackgroundJobs.Shell
    let path: String
    @State private var text = ""
    @State private var stamp: ShellOutputTail.Stamp?
    @State private var missing = false

    private let tick = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    Text(verbatim: text.isEmpty ? (missing ? "The output file is gone." : "No output yet.") : text)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(text.isEmpty ? .secondary : .primary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                    Color.clear.frame(height: 1).id("end")
                }
                .onChange(of: text) { proxy.scrollTo("end", anchor: .bottom) }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
        .frame(minWidth: 360, minHeight: 200)
        .onAppear(perform: reload)
        .onReceive(tick) { _ in reload() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: "$ " + shell.command)
                .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                .lineLimit(4)
                .textSelection(.enabled)
            HStack(spacing: 8) {
                Text(
                    verbatim: [shell.program, shell.portsText, "pid \(shell.pid)"].compactMap { $0 }.joined(
                        separator: " · ")
                )
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
                Spacer()
                ForEach(shell.ports, id: \.self) { port in
                    Button(String(":\(port)"), systemImage: "safari") { ShellActions.openPort(port) }
                        .controlSize(.small)
                }
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
                .controlSize(.small)
            }
        }
        .padding(10)
    }

    private func reload() {
        let next = ShellOutputTail.stamp(path)
        missing = next == nil
        guard next != stamp else { return }
        stamp = next
        text = ShellOutputTail.read(path)
    }
}

/// Reads the end of an output file as plain text: colour codes removed, carriage-return redraws collapsed.
enum ShellOutputTail {
    struct Stamp: Equatable {
        let size: Int64
        let modified: TimeInterval
    }

    static let limit = 64 * 1024

    static func stamp(_ path: String) -> Stamp? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let modified = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
        return Stamp(size: Int64(info.st_size), modified: modified)
    }

    static func read(_ path: String) -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(limit) ? size - UInt64(limit) : 0
        try? handle.seek(toOffset: start)
        let data = (try? handle.readToEnd()) ?? Data()
        var text = String(decoding: data, as: UTF8.self)
        if start > 0, let newline = text.firstIndex(of: "\n") {
            text = String(text[text.index(after: newline)...])
        }
        return clean(text)
    }

    static func clean(_ raw: String) -> String {
        let plain = raw.replacingOccurrences(
            of: "\u{1B}(\\[[0-?]*[ -/]*[@-~]|\\][^\u{07}\u{1B}]*(\u{07}|\u{1B}\\\\)|[@-Z\\\\-_])",
            with: "", options: .regularExpression)
        return plain.replacingOccurrences(of: "\r\n", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in line.split(separator: "\r").last.map(String.init) ?? "" }
            .joined(separator: "\n")
    }
}
