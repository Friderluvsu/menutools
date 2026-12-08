import AppKit
import SwiftUI

/// The subagents in a Claude row's details: a header with the counts, unfolding into compact rows,
/// running ones first. Long lists show the first few until asked for all.
struct SubagentSection: View {
    @EnvironmentObject private var selection: SessionDetailSelection
    let id: String
    let subagents: [ClaudeSubagents.Subagent]

    static let shownAtFirst = 6

    var body: some View {
        let expanded = selection.isExpanded(.subagents, of: id, fallback: false)
        let running = subagents.filter(\.isRunning).count
        let ended = subagents.count - running
        DetailSectionBox(
            icon: "arrow.triangle.branch",
            title: "Subagents",
            tint: SessionStatusTone.running.color,
            isExpanded: expanded,
            toggle: { selection.toggle(.subagents, of: id, fallback: false) },
            trailing: {
                if running > 0 { DetailPill(text: "\(running) running", color: SessionStatusTone.running.color) }
                if ended > 0 { DetailPill(text: "\(ended) ended", color: .secondary) }
            },
            content: { rows }
        )
    }

    private var rows: some View {
        let showsAll = selection.showsAll(.subagents, of: id)
        let visible = showsAll ? subagents : Array(subagents.prefix(Self.shownAtFirst))
        let running = visible.filter(\.isRunning)
        let ended = visible.filter { !$0.isRunning }
        // The model is worth a tag only when the subagents differ in it.
        let showsModel = Set(subagents.compactMap(\.modelLabel)).count > 1
        return TimelineView(.periodic(from: .now, by: 15)) { context in
            VStack(alignment: .leading, spacing: 1) {
                if let kinds = Self.kinds(subagents) {
                    Text(verbatim: kinds)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .padding(.horizontal, 5)
                        .padding(.bottom, 2)
                }
                ForEach(running) { SubagentRow(agent: $0, now: context.date, showsModel: showsModel) }
                if !ended.isEmpty {
                    if !running.isEmpty {
                        Text(verbatim: "ENDED")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 5)
                            .padding(.top, 4)
                    }
                    ForEach(ended) { SubagentRow(agent: $0, now: context.date, showsModel: showsModel) }
                }
                if subagents.count > Self.shownAtFirst {
                    DetailShowAllButton(total: subagents.count, showsAll: showsAll) {
                        selection.toggleShowsAll(.subagents, of: id)
                    }
                }
            }
        }
    }

    /// "20 general-purpose · 12 Explore" when a long list mixes kinds.
    static func kinds(_ subagents: [ClaudeSubagents.Subagent]) -> String? {
        guard subagents.count > 3 else { return nil }
        var counts: [String: Int] = [:]
        for agent in subagents { counts[agent.type, default: 0] += 1 }
        guard counts.count > 1 else { return nil }
        return counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { "\($0.value) \($0.key)" }
            .joined(separator: " · ")
    }
}

/// One subagent on two lines: its task and time, then its kind and latest step. Click for its steps.
private struct SubagentRow: View {
    let agent: ClaudeSubagents.Subagent
    let now: Date
    let showsModel: Bool

    var body: some View {
        Button {
            SubagentWindows.show(agent)
        } label: {
            HStack(alignment: .top, spacing: 6) {
                stateIcon
                    .frame(width: 10)
                    .padding(.top, 3)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(verbatim: title)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.primary.opacity(agent.isRunning ? 0.95 : 0.65))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Text(verbatim: SubagentFormat.when(agent, now: now))
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text(verbatim: tag)
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize()
                            .padding(.horizontal, 4)
                            .padding(.vertical, 0.5)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                        if let activity = agent.activity, !activity.isEmpty {
                            Text(verbatim: activity)
                                .font(.system(size: 9.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .suppressesFocusRing()
        .hoverHighlight(cornerRadius: 4)
        .help(help)
        .contextMenu {
            Button("Show Steps") { SubagentWindows.show(agent) }
            Button("Show Transcript in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: agent.transcriptPath)])
            }
            Divider()
            Button("Copy Task") { copy(title) }
            if let activity = agent.activity { Button("Copy Latest Step") { copy(activity) } }
            Button("Copy Id") { copy(agent.id) }
        }
    }

    private var title: String { agent.description.isEmpty ? agent.type : agent.description }

    /// "Explore", or "general · Fable" when the subagents run on different models.
    private var tag: String {
        let type = agent.type == "general-purpose" ? "general" : agent.type
        return [type, showsModel ? agent.modelLabel : nil].compactMap { $0 }.joined(separator: " · ")
    }

    private var help: String {
        var lines = [title, SubagentFormat.meta(agent)]
        if let activity = agent.activity { lines.append("Latest: " + activity) }
        lines.append("Click to show its prompt and steps")
        return lines.joined(separator: "\n")
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @ViewBuilder private var stateIcon: some View {
        switch agent.state {
        case .running:
            Circle()
                .fill(SessionStatusTone.running.color)
                .frame(width: 6, height: 6)
                .padding(.top, 1)
        case .finished:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 9))
                .foregroundStyle(SessionStatusTone.ended.color)
        case .stopped:
            Image(systemName: "stop.circle.fill")
                .font(.system(size: 9))
                .foregroundStyle(.secondary)
        }
    }
}

enum SubagentFormat {
    /// "Explore · Opus 5.5 · background".
    static func meta(_ agent: ClaudeSubagents.Subagent) -> String {
        [agent.type, agent.modelLabel, agent.background ? "background" : nil].compactMap { $0 }
            .joined(separator: " · ")
    }

    /// Running: how long it has run ("4m"). Ended: "done 2m ago", "stopped 1h ago".
    static func when(_ agent: ClaudeSubagents.Subagent, now: Date) -> String {
        switch agent.state {
        case .running:
            return duration(now.timeIntervalSince(agent.startedAt ?? agent.lastActivity))
        case .finished:
            return "done " + ago(agent.lastActivity, now: now)
        case .stopped:
            return "stopped " + ago(agent.lastActivity, now: now)
        }
    }

    static func duration(_ interval: TimeInterval) -> String {
        let seconds = Int(max(0, interval))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3_600 { return "\(seconds / 60)m" }
        return "\(seconds / 3_600)h \(seconds % 3_600 / 60)m"
    }

    static func ago(_ date: Date, now: Date) -> String {
        let seconds = Int(max(0, now.timeIntervalSince(date)))
        return seconds < 45 ? "just now" : duration(TimeInterval(seconds)) + " ago"
    }
}

/// One window per subagent transcript, reused when the same subagent is opened again.
@MainActor
enum SubagentWindows {
    private static var windows: [String: NSWindow] = [:]
    private static var observers: [String: NSObjectProtocol] = [:]

    static func show(_ agent: ClaudeSubagents.Subagent) {
        let path = agent.transcriptPath
        NSApp.activate(ignoringOtherApps: true)
        if let window = windows[path] {
            window.makeKeyAndOrderFront(nil)
            return
        }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 560),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = (agent.description.isEmpty ? agent.type : agent.description) + " · subagent"
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 380, height: 260)
        window.contentView = NSHostingView(rootView: SubagentStepsView(agent: agent))
        window.center()
        windows[path] = window
        observers[path] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                // Dropping the view stops its polling.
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

/// The subagent's prompt and its latest steps (the last 256 KiB of its transcript), re-read every
/// two seconds while the window is open and the file changed.
private struct SubagentStepsView: View {
    let agent: ClaudeSubagents.Subagent
    @State private var prompt: String?
    @State private var steps: [ClaudeTranscript.Step] = []
    @State private var stamp: ShellOutputTail.Stamp?
    @State private var showsPrompt = false

    private let tick = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        if steps.isEmpty {
                            Text("No steps yet.")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        ForEach(steps) { step in
                            StepRow(step: step)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(10)
                }
                .onChange(of: steps) { proxy.scrollTo("end", anchor: .bottom) }
                .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            }
        }
        .frame(minWidth: 380, minHeight: 260)
        .onAppear(perform: load)
        .onReceive(tick) { _ in reload() }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: agent.description.isEmpty ? agent.type : agent.description)
                .font(.system(size: 13, weight: .semibold))
                .textSelection(.enabled)
            HStack(spacing: 8) {
                Text(verbatim: SubagentFormat.meta(agent) + updated)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                Spacer()
                if prompt != nil {
                    Button(showsPrompt ? "Hide prompt" : "Prompt") { showsPrompt.toggle() }
                        .controlSize(.small)
                }
                Button("Show in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: agent.transcriptPath)])
                }
                .controlSize(.small)
            }
            if showsPrompt, let prompt {
                ScrollView {
                    Text(verbatim: prompt)
                        .font(.system(size: 11))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(maxHeight: 180)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
        }
        .padding(10)
    }

    private var updated: String {
        guard let stamp else { return "" }
        return " · updated " + SubagentFormat.ago(Date(timeIntervalSince1970: stamp.modified), now: Date())
    }

    private func load() {
        if let line = ClaudeTranscript.firstLine(agent.transcriptPath),
            let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
            let message = object["message"] as? [String: Any]
        {
            prompt = ClaudeTranscript.text(message["content"]).map { String($0.prefix(20_000)) }
        }
        reload()
    }

    private func reload() {
        let next = ShellOutputTail.stamp(agent.transcriptPath)
        guard next != stamp else { return }
        stamp = next
        steps = Array(ClaudeTranscript.steps(ClaudeTranscript.tail(agent.transcriptPath, bytes: 256 * 1024)).suffix(300))
    }
}

private struct StepRow: View {
    let step: ClaudeTranscript.Step

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(verbatim: step.at.map { Self.time.string(from: $0) } ?? "")
                .font(.system(size: 9.5, design: .monospaced))
                .foregroundStyle(.tertiary)
                .frame(width: 52, alignment: .leading)
                .padding(.top, 1)
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 14)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                if let title = step.title {
                    Text(verbatim: title)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(tint)
                }
                if !step.detail.isEmpty {
                    Text(verbatim: String(step.detail.prefix(4_000)))
                        .font(.system(size: 11, design: step.kind == .text ? .default : .monospaced))
                        .foregroundStyle(.primary.opacity(step.kind == .text ? 0.92 : 0.8))
                        .lineLimit(step.kind == .text ? 12 : 4)
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var icon: String {
        switch step.kind {
        case .tool: return step.title == "Bash" ? "terminal" : "wrench.and.screwdriver"
        case .text: return "text.bubble"
        case .result: return "arrow.down.message"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private var tint: Color {
        switch step.kind {
        case .tool: return .accentColor
        case .text: return .primary
        case .result: return .secondary
        case .error: return .red
        }
    }

    private static let time: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}
