import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Settings → Windows → Layouts: a small screen showing the zones, a row of splits, and saved
/// presets. A zone click picks its app or moves the current window there.
struct WindowLayoutsPage: View {
    @ObservedObject var windowManager: WindowManager
    @ObservedObject private var layouts = WindowLayoutManager.shared
    @Environment(\.appTheme) private var theme
    @State private var name = ""

    var body: some View {
        VStack(spacing: MacToolsTheme.sectionSpacing) {
            SettingsCard(title: "Layout", icon: "rectangle.split.3x1", color: .blue) {
                LayoutScreen(layouts: layouts)
                    .padding(.top, 2)

                HStack(spacing: 3) {
                    ForEach(LayoutTemplate.allCases) { template in
                        Button {
                            layouts.setTemplate(template)
                        } label: {
                            LayoutGlyph(units: template.units, lit: layouts.template == template)
                                .frame(width: 26, height: 17)
                                .frame(maxWidth: .infinity, minHeight: 26)
                                .background(
                                    layouts.template == template ? theme.accent.opacity(0.15) : theme.controlFill,
                                    in: RoundedRectangle(cornerRadius: theme.radius(6), style: .continuous)
                                )
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .suppressesFocusRing()
                        .help(template.title)
                    }
                    Button {
                        layouts.captureScreen()
                    } label: {
                        Image(systemName: "camera.viewfinder")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 26)
                            .background(
                                theme.controlFill,
                                in: RoundedRectangle(cornerRadius: theme.radius(6), style: .continuous)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .suppressesFocusRing()
                    .help("Copy the windows on screen now")
                }

                HStack(spacing: 6) {
                    TextField(layouts.suggestedName, text: $name)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11))
                        .controlSize(.small)
                        .onSubmit(save)
                    Button("Apply") { layouts.applyDraft() }
                        .buttonStyle(.bordered)
                        .disabled(!layouts.draftHasApps || layouts.applying != nil)
                    Button("Save", action: save)
                        .buttonStyle(.borderedProminent)
                        .disabled(!layouts.draftHasApps)
                }
                .controlSize(.small)

                statusLine
            }

            SettingsCard(title: "Presets", icon: "square.grid.2x2", color: .purple) {
                if layouts.presets.isEmpty {
                    Text("Saved layouts show here")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .frame(minHeight: 22)
                } else {
                    VStack(spacing: 3) {
                        ForEach(layouts.presets) { preset in
                            LayoutPresetRow(preset: preset, layouts: layouts)
                        }
                    }
                }
            }
        }
        .onAppear { layouts.refreshCurrent() }
    }

    @ViewBuilder
    private var statusLine: some View {
        if !windowManager.isAccessibilityGranted {
            HStack {
                Text("Needs Accessibility")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                Spacer()
                Button("Grant") { windowManager.requestPermissions() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        } else {
            Text(layouts.status ?? (layouts.applying != nil ? "Arranging…" : "Click a zone to pick its app"))
                .font(.system(size: 10.5))
                .foregroundStyle(layouts.status == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(Color.orange))
                .lineLimit(2)
                .frame(maxWidth: .infinity, minHeight: 14, alignment: .leading)
        }
    }

    private func save() {
        layouts.saveDraft(name: name)
        if layouts.status == nil { name = "" }
    }
}

// MARK: - Small screen

/// The screen's visible area in miniature: one tile per zone with its app icon, and a dashed
/// outline for the current window, which jumps to the hovered zone to show where a click sends it.
private struct LayoutScreen: View {
    @ObservedObject var layouts: WindowLayoutManager
    @Environment(\.appTheme) private var theme
    @State private var hovered: UUID?
    @State private var aspect = WindowLayoutManager.screenAspect

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: theme.radius(8), style: .continuous)
                    .fill(theme.tileFill)
                RoundedRectangle(cornerRadius: theme.radius(8), style: .continuous)
                    .strokeBorder(theme.cardStroke, lineWidth: 1)

                // Back to front, like the windows will be.
                ForEach(Array(layouts.draft.reversed())) { zone in
                    zoneTile(zone, in: size)
                }

                if let ghost = ghostUnit {
                    let rect = frame(ghost, in: size)
                    RoundedRectangle(cornerRadius: theme.radius(5), style: .continuous)
                        .strokeBorder(
                            Color.primary.opacity(0.75), style: StrokeStyle(lineWidth: 1.2, dash: [4, 3])
                        )
                        .overlay(alignment: .topLeading) {
                            if let current = layouts.current, let icon = LayoutAppIcon.image(current.bundleID) {
                                Image(nsImage: icon)
                                    .resizable()
                                    .frame(width: 13, height: 13)
                                    .padding(3)
                            }
                        }
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                        .allowsHitTesting(false)
                        .animation(.easeOut(duration: 0.18), value: ghost)
                }
            }
        }
        .aspectRatio(min(max(aspect, 1.2), 2.4), contentMode: .fit)
        .onAppear { aspect = WindowLayoutManager.screenAspect }
    }

    /// The hovered zone while pointing at one, otherwise where the current window is now.
    private var ghostUnit: CGRect? {
        guard layouts.current != nil else { return nil }
        if let hovered, let zone = layouts.draft.first(where: { $0.id == hovered }) { return zone.unit }
        guard let unit = layouts.current?.unit else { return nil }
        let clipped = unit.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        return clipped.isNull || clipped.width < 0.05 || clipped.height < 0.05 ? nil : clipped
    }

    private func frame(_ unit: CGRect, in size: CGSize) -> CGRect {
        CGRect(
            x: unit.minX * size.width, y: unit.minY * size.height, width: unit.width * size.width,
            height: unit.height * size.height
        ).insetBy(dx: 2, dy: 2)
    }

    private func zoneTile(_ zone: LayoutZone, in size: CGSize) -> some View {
        let rect = frame(zone.unit, in: size)
        let isHovered = hovered == zone.id
        let side = min(30, max(14, min(rect.width, rect.height) * 0.42))
        return RoundedRectangle(cornerRadius: theme.radius(5), style: .continuous)
            .fill(theme.accent.opacity(isHovered ? 0.32 : (zone.bundleID == nil ? 0.1 : 0.2)))
            .overlay(
                RoundedRectangle(cornerRadius: theme.radius(5), style: .continuous)
                    .strokeBorder(theme.accent.opacity(isHovered ? 0.8 : 0.4), lineWidth: 1)
            )
            .overlay {
                VStack(spacing: 3) {
                    if let bundleID = zone.bundleID {
                        if let icon = LayoutAppIcon.image(bundleID) {
                            Image(nsImage: icon)
                                .resizable()
                                .frame(width: side, height: side)
                        } else {
                            Image(systemName: "app.dashed")
                                .font(.system(size: side * 0.7))
                                .foregroundStyle(.secondary)
                        }
                        if rect.height > 62, rect.width > 44 {
                            Text(zone.appName ?? "")
                                .font(.system(size: 9.5, weight: .medium))
                                .lineLimit(1)
                                .padding(.horizontal, 3)
                        }
                    } else {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(width: rect.width, height: rect.height)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside {
                    hovered = zone.id
                } else if hovered == zone.id {
                    hovered = nil
                }
            }
            .onTapGesture { LayoutZoneMenu.show(zone: zone, layouts: layouts) }
            .offset(x: rect.minX, y: rect.minY)
            .help(zone.appName ?? "Pick an app")
    }
}

/// A layout drawn as small tiles; used for the split buttons and the preset rows.
struct LayoutGlyph: View {
    let units: [CGRect]
    var lit = false
    @Environment(\.appTheme) private var theme

    var body: some View {
        Canvas { context, size in
            let color = lit ? theme.accent : Color.secondary
            for unit in units.reversed() {
                let rect = CGRect(
                    x: unit.minX * size.width, y: unit.minY * size.height, width: unit.width * size.width,
                    height: unit.height * size.height
                ).insetBy(dx: 0.9, dy: 0.9)
                let path = Path(roundedRect: rect, cornerRadius: 2)
                context.fill(path, with: .color(color.opacity(lit ? 0.35 : 0.22)))
                context.stroke(path, with: .color(color.opacity(0.9)), lineWidth: 1)
            }
        }
    }
}

// MARK: - Preset row

private struct LayoutPresetRow: View {
    let preset: WindowLayoutPreset
    @ObservedObject var layouts: WindowLayoutManager
    @Environment(\.appTheme) private var theme
    @State private var isHovered = false

    var body: some View {
        let busy = layouts.applying == preset.id
        HStack(spacing: 7) {
            LayoutGlyph(units: preset.zones.map(\.unit), lit: busy)
                .frame(width: 26, height: 17)
            HStack(spacing: -3) {
                ForEach(Array(appIDs.prefix(4)), id: \.self) { bundleID in
                    if let icon = LayoutAppIcon.image(bundleID) {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 16, height: 16)
                    }
                }
            }
            Text(preset.name)
                .font(.system(size: 11.5, weight: .medium))
                .lineLimit(1)
            Spacer(minLength: 4)
            if busy {
                ProgressView().controlSize(.mini)
            } else if isHovered {
                iconButton("slider.horizontal.3", help: "Edit") { layouts.edit(preset) }
                iconButton("xmark", help: "Delete") { layouts.delete(preset.id) }
            }
        }
        .padding(.horizontal, 7)
        .frame(height: 28)
        .background(
            isHovered ? theme.hoverFill : theme.tileFill,
            in: RoundedRectangle(cornerRadius: theme.radius(7), style: .continuous)
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture { layouts.apply(preset) }
        .help("Arrange these apps")
    }

    private var appIDs: [String] {
        var seen: [String] = []
        for zone in preset.zones {
            if let id = zone.bundleID, !seen.contains(id) { seen.append(id) }
        }
        return seen
    }

    private func iconButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .background(theme.controlFill, in: RoundedRectangle(cornerRadius: theme.radius(4), style: .continuous))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .suppressesFocusRing()
        .help(help)
    }
}

// MARK: - Dashboard strip

/// Saved layouts as one-click tiles on the dashboard. Hidden while there are none.
struct LayoutPresetsStrip: View {
    @ObservedObject private var layouts = WindowLayoutManager.shared
    @Environment(\.appTheme) private var theme

    private let columns = Array(repeating: GridItem(.flexible(), spacing: MacToolsTheme.sectionSpacing), count: 3)

    var body: some View {
        if !layouts.presets.isEmpty {
            LazyVGrid(columns: columns, spacing: MacToolsTheme.sectionSpacing) {
                ForEach(layouts.presets) { preset in
                    let busy = layouts.applying == preset.id
                    Button {
                        layouts.apply(preset)
                    } label: {
                        HStack(spacing: 5) {
                            if busy {
                                ProgressView().controlSize(.mini).frame(width: 20, height: 13)
                            } else {
                                LayoutGlyph(units: preset.zones.map(\.unit))
                                    .frame(width: 20, height: 13)
                            }
                            Text(preset.name)
                                .font(.system(size: 9.5, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .frame(maxWidth: .infinity, minHeight: 28, maxHeight: 28)
                        .background(
                            theme.cardFill, in: RoundedRectangle(cornerRadius: theme.radius(8), style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: theme.radius(8), style: .continuous)
                                .strokeBorder(theme.cardStroke, lineWidth: theme.strokeWidth)
                        )
                        .contentShape(Rectangle())
                        .hoverHighlight(cornerRadius: 8)
                    }
                    .buttonStyle(.plain)
                    .suppressesFocusRing()
                    .help("Arrange: \(preset.name)")
                }
            }
        }
    }
}

// MARK: - Zone menu

/// Menu under the pointer for one zone: move the current window there, pick the zone's app
/// (running apps, or any app through the file chooser), clear it or remove the zone.
@MainActor
private enum LayoutZoneMenu {
    private final class Item: NSMenuItem {
        var onPick: (() -> Void)?
        @objc func pick() { onPick?() }
    }

    private static func item(_ title: String, image: NSImage? = nil, checked: Bool = false, _ action: @escaping () -> Void)
        -> NSMenuItem
    {
        let item = Item(title: title, action: #selector(Item.pick), keyEquivalent: "")
        item.target = item
        item.onPick = action
        item.state = checked ? .on : .off
        if let image {
            let small = image.copy() as? NSImage
            small?.size = NSSize(width: 16, height: 16)
            item.image = small
        }
        return item
    }

    static func show(zone: LayoutZone, layouts: WindowLayoutManager) {
        let menu = NSMenu()
        menu.autoenablesItems = false

        if let current = layouts.current {
            menu.addItem(
                item("Move \(current.name) here", image: LayoutAppIcon.image(current.bundleID)) {
                    layouts.moveCurrent(to: zone.unit)
                })
            menu.addItem(.separator())
        }

        let own = Bundle.main.bundleIdentifier
        var seen = Set<String>()
        let running = NSWorkspace.shared.runningApplications.compactMap { app -> (id: String, name: String)? in
            guard app.activationPolicy == .regular, let id = app.bundleIdentifier, id != own, seen.insert(id).inserted
            else { return nil }
            return (id, app.localizedName ?? id)
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }

        for app in running {
            menu.addItem(
                item(app.name, image: LayoutAppIcon.image(app.id), checked: zone.bundleID == app.id) {
                    layouts.assign(zone: zone.id, bundleID: app.id, name: app.name)
                })
        }
        // An assigned app that is not running still shows, checked.
        if let id = zone.bundleID, !seen.contains(id) {
            menu.addItem(item(zone.appName ?? id, image: LayoutAppIcon.image(id), checked: true) {})
        }
        menu.addItem(.separator())
        menu.addItem(
            item("Other app…") {
                // After the menu has closed: the chooser takes focus and hides the panel.
                DispatchQueue.main.async { MainActor.assumeIsolated { chooseApp(zone: zone, layouts: layouts) } }
            })
        if zone.bundleID != nil {
            menu.addItem(item("Clear") { layouts.assign(zone: zone.id, bundleID: nil, name: nil) })
        }
        if layouts.draft.count > 1 {
            menu.addItem(item("Remove zone") { layouts.removeZone(zone.id) })
        }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    private static func chooseApp(zone: LayoutZone, layouts: WindowLayoutManager) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        let picked = panel.runModal() == .OK ? panel.url : nil
        AppDelegate.sharedInstance?.reopenPanelIfHidden()
        guard let picked, let bundle = Bundle(url: picked), let id = bundle.bundleIdentifier else { return }
        let name =
            (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
            ?? picked.deletingPathExtension().lastPathComponent
        layouts.assign(zone: zone.id, bundleID: id, name: name)
    }
}
