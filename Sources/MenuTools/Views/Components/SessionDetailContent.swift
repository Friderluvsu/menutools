import AppKit
import SwiftUI

/// A session's drawer: the usage figures at a glance, then subagents, shells and the rest of the
/// details as sections that fold. Folded sections still show their counts.
struct SessionDetailContent: View {
    let id: String
    let fields: [SessionDetailField]
    var shells: [ClaudeBackgroundJobs.Shell] = []
    var subagents: [ClaudeSubagents.Subagent] = []

    var body: some View {
        let split = SessionDetailStats.split(fields)
        VStack(alignment: .leading, spacing: 4) {
            if !split.stats.isEmpty {
                SessionStatStrip(stats: split.stats)
            }
            if !subagents.isEmpty {
                SubagentSection(id: id, subagents: subagents)
            }
            if !shells.isEmpty {
                ShellSection(id: id, shells: shells)
            }
            let rest = split.rest.filter { !(subagents.isEmpty == false && $0.label == "Subagents") }
            if !rest.isEmpty {
                // With nothing else to unfold, the details open by themselves.
                DetailFieldsSection(id: id, fields: rest, fallback: subagents.isEmpty && shells.isEmpty)
            }
        }
    }
}

// MARK: - Stats

struct SessionStat: Identifiable, Equatable {
    let label: String
    let value: String
    var note: String?
    var id: String { label }
}

enum SessionDetailStats {
    /// Cost, tokens, context and model become tiles; name and project are already on the row.
    static func split(_ fields: [SessionDetailField]) -> (stats: [SessionStat], rest: [SessionDetailField]) {
        var stats: [SessionStat] = []
        for label in ["Cost", "Tokens", "Context", "Model"] {
            guard let field = fields.first(where: { $0.label == label }) else { continue }
            stats.append(stat(field))
        }
        let taken = Set(stats.map(\.label)).union(["Name", "Project"])
        return (stats, fields.filter { !taken.contains($0.label) })
    }

    static func stat(_ field: SessionDetailField) -> SessionStat {
        let parts = field.value.components(separatedBy: " · ")
        switch field.label {
        case "Cost":
            let value = field.value.replacingOccurrences(of: " at API rates", with: "")
            return SessionStat(label: field.label, value: value, note: "API rates")
        case "Context" where parts.count > 1:
            // "42k of 258k · 16%": the share reads fastest.
            return SessionStat(label: field.label, value: parts[parts.count - 1], note: parts[0])
        default:
            let note = parts.count > 1 ? parts.dropFirst().joined(separator: " · ") : nil
            return SessionStat(label: field.label, value: parts[0], note: note)
        }
    }
}

private struct SessionStatStrip: View {
    let stats: [SessionStat]

    var body: some View {
        HStack(spacing: 4) {
            ForEach(stats) { stat in
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: stat.label.uppercased())
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    Text(verbatim: stat.value)
                        .font(.system(size: 12, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary.opacity(0.92))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                    if let note = stat.note {
                        Text(verbatim: note)
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                .help("\(stat.label): \(stat.value)" + (stat.note.map { " (\($0))" } ?? ""))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Sections

/// A foldable block of the drawer.
struct DetailSectionBox<Trailing: View, Content: View>: View {
    let icon: String
    let title: String
    let tint: Color
    let isExpanded: Bool
    let toggle: () -> Void
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: toggle) {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 9)
                    Image(systemName: icon)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(tint)
                        .frame(width: 13)
                    Text(verbatim: title)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary.opacity(0.88))
                        .fixedSize()
                    trailing()
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .suppressesFocusRing()
            .hoverHighlight(cornerRadius: 5)
            .help(isExpanded ? "Fold \(title.lowercased())" : "Show \(title.lowercased())")
            .accessibilityLabel(isExpanded ? "Fold \(title)" : "Show \(title)")

            if isExpanded {
                content()
                    .padding(.horizontal, 4)
                    .padding(.bottom, 4)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

/// "3 running", ":5173": a small tinted count in a section header.
struct DetailPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(verbatim: text)
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(color.opacity(0.14), in: Capsule())
    }
}

/// "Show all 32" / "Show fewer" under a long list.
struct DetailShowAllButton: View {
    let total: Int
    let showsAll: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 4) {
                Image(systemName: showsAll ? "chevron.up" : "chevron.down")
                    .font(.system(size: 7.5, weight: .bold))
                Text(verbatim: showsAll ? "Show fewer" : "Show all \(total)")
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundStyle(Color.accentColor)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .suppressesFocusRing()
        .hoverHighlight(cornerRadius: 4)
    }
}

/// The remaining fields under a foldable "Details" header: where the session lives, the token
/// breakdown, short facts as tags, then any prose.
private struct DetailFieldsSection: View {
    @EnvironmentObject private var selection: SessionDetailSelection
    let id: String
    let fields: [SessionDetailField]
    let fallback: Bool

    var body: some View {
        let expanded = selection.isExpanded(.details, of: id, fallback: fallback)
        let groups = SessionDetailGroups.group(fields)
        DetailSectionBox(
            icon: "info.circle",
            title: "Details",
            tint: .secondary,
            isExpanded: expanded,
            toggle: { selection.toggle(.details, of: id, fallback: fallback) },
            trailing: {
                if !expanded, let path = groups.locations.first(where: { $0.label == "Path" }) {
                    Text(verbatim: path.value)
                        .font(.system(size: 9.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            },
            content: {
                VStack(alignment: .leading, spacing: 6) {
                    if !groups.locations.isEmpty {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(groups.locations) { DetailLocationRow(field: $0) }
                        }
                    }
                    if !groups.figures.isEmpty {
                        DetailFigureStrip(figures: groups.figures)
                    }
                    if !groups.tags.isEmpty {
                        DetailFlowLayout(spacing: 4) {
                            ForEach(groups.tags) { DetailTag(tag: $0) }
                        }
                    }
                    ForEach(groups.notes) { DetailNoteRow(field: $0) }
                }
                .padding(.horizontal, 2)
                .padding(.top, 1)
            }
        )
    }
}

enum SessionDetailGroups {
    struct Figure: Identifiable, Equatable {
        let caption: String
        let value: String
        var id: String { caption }
    }

    struct Tag: Identifiable, Equatable {
        let label: String
        let text: String
        var id: String { label }
    }

    struct Groups: Equatable {
        var locations: [SessionDetailField] = []
        var figures: [Figure] = []
        var tags: [Tag] = []
        var notes: [SessionDetailField] = []
    }

    static func group(_ fields: [SessionDetailField]) -> Groups {
        var groups = Groups()
        for field in fields {
            switch field.label {
            case "Path", "Id", "Attach":
                groups.locations.append(field)
            case "In / out", "Cache", "Tokens":
                groups.figures += figures(field)
            case "Pid":
                groups.tags.append(Tag(label: field.label, text: "pid \(field.value)"))
            case "Version":
                let text = field.value.first?.isNumber == true ? "v" + field.value : field.value
                groups.tags.append(Tag(label: field.label, text: text))
            case "Kind", "Entry", "Mode", "Files", "When":
                // Codex says "CLI" as its kind; one tag is enough.
                guard !groups.tags.contains(where: { $0.text == field.value }) else { continue }
                groups.tags.append(Tag(label: field.label, text: field.value))
            default:
                groups.notes.append(field)
            }
        }
        // The process id reads best after what kind of session it is.
        groups.tags = groups.tags.filter { $0.label != "Pid" } + groups.tags.filter { $0.label == "Pid" }
        return groups
    }

    /// "962 in · 365k out" becomes IN 962 and OUT 365k; a cache's parts are captioned as cache.
    static func figures(_ field: SessionDetailField) -> [Figure] {
        let parts = field.value.components(separatedBy: " · ")
        let prefix = field.label == "Cache" ? "Cache " : ""
        return parts.map { part in
            let words = part.split(separator: " ", maxSplits: 1).map(String.init)
            guard words.count == 2, words[0].first?.isNumber == true else {
                return Figure(caption: field.label, value: part)
            }
            let word = words[1] == "written" ? "write" : words[1]
            return Figure(caption: prefix + word, value: words[0])
        }
    }
}

/// Path or id: an icon, the value kept whole at both ends, and buttons to copy it (and reveal a path).
private struct DetailLocationRow: View {
    let field: SessionDetailField
    @State private var copied = false

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: field.label == "Path" ? "folder" : field.label == "Attach" ? "terminal" : "number")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
                .frame(width: 12)
            Text(verbatim: field.value)
                .font(.system(size: 10, weight: .medium, design: .monospaced))
                .foregroundStyle(.primary.opacity(0.85))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if field.label == "Path" {
                DetailIconButton(icon: "arrow.up.forward.app", help: "Show in Finder") {
                    let url = URL(fileURLWithPath: (field.value as NSString).expandingTildeInPath)
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
            }
            DetailIconButton(
                icon: copied ? "checkmark" : "doc.on.doc", help: "Copy \(field.label.lowercased())"
            ) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(field.value, forType: .string)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
            }
        }
        .padding(.leading, 4)
        .padding(.vertical, 1)
        .help("\(field.label): \(field.value)")
    }
}

private struct DetailIconButton: View {
    let icon: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 18, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .suppressesFocusRing()
        .hoverHighlight(cornerRadius: 4)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// Token counts side by side, captions above values.
private struct DetailFigureStrip: View {
    let figures: [SessionDetailGroups.Figure]

    var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(figures.enumerated()), id: \.element.id) { index, figure in
                if index > 0 {
                    Rectangle()
                        .fill(Color.primary.opacity(0.08))
                        .frame(width: 1)
                        .padding(.vertical, 2)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(verbatim: figure.caption.uppercased())
                        .font(.system(size: 7.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                    Text(verbatim: figure.value)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .foregroundStyle(.primary.opacity(0.85))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.vertical, 4)
        .fixedSize(horizontal: false, vertical: true)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }
}

private struct DetailTag: View {
    let tag: SessionDetailGroups.Tag

    var body: some View {
        Text(verbatim: tag.text)
            .font(.system(size: 9.5, weight: .medium, design: tag.label == "Pid" ? .monospaced : .default))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.07), in: Capsule())
            .help(tag.label)
            .contextMenu {
                Button("Copy \(tag.label)") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(tag.text, forType: .string)
                }
            }
    }
}

/// Prose such as an activity or a preview: a caption over up to two lines.
private struct DetailNoteRow: View {
    let field: SessionDetailField

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(verbatim: field.label.uppercased())
                .font(.system(size: 7.5, weight: .semibold))
                .foregroundStyle(.tertiary)
            Text(verbatim: field.value)
                .font(.system(size: 10.5, design: field.mono ? .monospaced : .default))
                .foregroundStyle(.primary.opacity(0.85))
                .lineLimit(field.middle ? 1 : 2)
                .truncationMode(field.middle ? .middle : .tail)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 4)
    }
}

/// Lays tags out left to right, wrapping onto new lines.
private struct DetailFlowLayout: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.map(\.height).reduce(0, +) + spacing * CGFloat(max(rows.count - 1, 0))
        let width = rows.map(\.width).max() ?? 0
        return CGSize(width: proposal.width ?? width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in arrange(width: bounds.width, subviews: subviews) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
            y += row.height + spacing
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            let next = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            if next > width, !row.indices.isEmpty {
                rows.append(row)
                row = Row()
            }
            row.width = row.indices.isEmpty ? size.width : row.width + spacing + size.width
            row.height = max(row.height, size.height)
            row.indices.append(index)
        }
        if !row.indices.isEmpty { rows.append(row) }
        return rows
    }
}
