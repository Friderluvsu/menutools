import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Settings is split into short pages so the panel always fits its content without scrolling.
enum SettingsSection: String, CaseIterable, Identifiable {
    case general = "General"
    case windows = "Windows"
    case messages = "Messages"
    case network = "Network"
    case remote = "Remote"

    var id: String { rawValue }
}

struct SettingsTabView: View {
    @ObservedObject var appState: AppState
    /// Not forwarded through AppState, so observed directly for live status rows.
    @ObservedObject private var iMessage: IMessageHelper
    @ObservedObject private var shelf = ShelfManager.shared
    @State private var isAddingCustomException: Bool = false
    @State private var customBundleId: String = ""
    @AppStorage("SettingsSection") private var section: SettingsSection = .general

    init(appState: AppState) {
        self.appState = appState
        _iMessage = ObservedObject(wrappedValue: appState.iMessage)
    }

    var body: some View {
        VStack(spacing: MacToolsTheme.sectionSpacing) {
            Picker("", selection: $section) {
                ForEach(SettingsSection.allCases) { section in
                    Text(section.rawValue).tag(section)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(.bottom, 2)

            switch section {
            case .general:
                generalCard
                shelfCard
                AILimitsSettingsCard(manager: appState.aiLimits)
                appInfoCard
            case .windows:
                permissionsCard
                windowControlsCard
            case .messages:
                messagesCard
                shortcutsCard
            case .network:
                spoofDPICard
                requirementsCard
            case .remote:
                RemoteMouseSettingsCard(manager: appState.remoteMouse)
            }
        }
        .frame(maxWidth: .infinity)
        .onAppear {
            appState.iMessage.refreshPermissions()
            appState.windowManager.refreshPermissions()
        }
    }

    // MARK: - Permissions

    private var permissionsCard: some View {
        SettingsCard(title: "Permissions", icon: "hand.raised", color: .orange) {
            PermissionRow(
                title: "Accessibility",
                isGranted: appState.windowManager.isAccessibilityGranted || appState.iMessage.isAccessibilityGranted,
                action: appState.windowManager.openAccessibilitySettings
            )
            Divider().opacity(0.35)
            PermissionRow(
                title: "Input Monitoring",
                isGranted: appState.iMessage.isInputMonitoringGranted,
                action: appState.iMessage.openInputMonitoringSettings
            )
            Divider().opacity(0.35)
            PermissionRow(
                title: "Keyboard Control",
                isGranted: appState.iMessage.isKeystrokePostingGranted,
                action: appState.iMessage.requestPermissions
            )

            HStack(spacing: 6) {
                Button("Request All") {
                    appState.windowManager.requestPermissions()
                    appState.iMessage.requestPermissions()
                }
                .buttonStyle(.borderedProminent)
                Button("Refresh") {
                    appState.windowManager.refreshPermissions()
                    appState.iMessage.refreshPermissions()
                }
                .buttonStyle(.bordered)
            }
            .controlSize(.small)
            .padding(.top, 2)
        }
    }

    // MARK: - Window controls

    private var windowControlsCard: some View {
        SettingsCard(title: "Window Controls", icon: "macwindow", color: .green) {
            SettingsRow(title: "Maximize on green click") {
                toggle(
                    get: { appState.windowManager.isMaximizeOnGreenEnabled },
                    set: { appState.windowManager.isMaximizeOnGreenEnabled = $0 })
            }

            if appState.windowManager.isMaximizeOnGreenEnabled {
                SettingsRow(title: "Smooth animation", isSecondary: true) {
                    toggle(
                        get: { appState.windowManager.isAnimateResizeEnabled },
                        set: { appState.windowManager.isAnimateResizeEnabled = $0 })
                }
                .padding(.leading, 12)
            }

            Divider().opacity(0.35)

            SettingsRow(title: "Quit on red click") {
                toggle(
                    get: { appState.windowManager.isQuitOnCloseEnabled },
                    set: { appState.windowManager.isQuitOnCloseEnabled = $0 })
            }

            if appState.windowManager.isQuitOnCloseEnabled {
                SettingsRow(title: "Quit mode", isSecondary: true) {
                    Picker(
                        "",
                        selection: Binding(
                            get: { appState.windowManager.quitOnCloseMode },
                            set: { appState.windowManager.quitOnCloseMode = $0 })
                    ) {
                        ForEach(QuitOnCloseMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(width: 130)
                }
                .padding(.leading, 12)
            }

            Divider().opacity(0.35)

            DiagnosticRow(
                label: "Listener",
                value: appState.windowManager.isEventTapActive
                    ? "Running"
                    : (appState.windowManager.isAccessibilityGranted ? "Off" : "No access"),
                isHealthy: appState.windowManager.isEventTapActive)

            if !appState.windowManager.isAccessibilityGranted
                && (appState.windowManager.isMaximizeOnGreenEnabled || appState.windowManager.isQuitOnCloseEnabled)
            {
                HStack {
                    Text("Needs Accessibility")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Grant") { appState.windowManager.requestPermissions() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }

            Divider().opacity(0.35)

            excludedApps
        }
    }

    private var excludedApps: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Excluded apps")
                    .font(.system(size: 11, weight: .medium))
                Spacer()
                Menu {
                    let runningApps = appState.windowManager.getRunningGUIApps()
                    if runningApps.isEmpty {
                        Text("No other running apps")
                    } else {
                        ForEach(runningApps, id: \.bundleId) { app in
                            Button(app.name) {
                                appState.windowManager.addException(bundleId: app.bundleId, name: app.name)
                            }
                        }
                    }
                    Divider()
                    Button("Custom identifier…") {
                        isAddingCustomException.toggle()
                    }
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .menuStyle(.button)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
            }

            if isAddingCustomException {
                HStack(spacing: 6) {
                    TextField("com.example.app", text: $customBundleId)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                    Button("Add") {
                        let id = customBundleId.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !id.isEmpty {
                            appState.windowManager.addException(bundleId: id, name: id)
                            customBundleId = ""
                            isAddingCustomException = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(customBundleId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .controlSize(.small)
                }
            }

            if appState.windowManager.exceptions.isEmpty {
                Text("None")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                VStack(spacing: 4) {
                    ForEach(appState.windowManager.exceptions) { exception in
                        HStack(spacing: 6) {
                            Text(exception.name)
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                            Text(exception.id)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 4)
                            Button {
                                appState.windowManager.removeException(bundleId: exception.id)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                    }
                }
            }
        }
    }

    // MARK: - Messages

    private var messagesCard: some View {
        SettingsCard(title: "Messages", icon: "message", color: .blue) {
            SettingsRow(title: "Navigation shortcuts") {
                toggle(
                    get: { appState.iMessage.isEnabled },
                    set: { appState.iMessage.isEnabled = $0 })
            }

            Divider().opacity(0.35)

            DiagnosticRow(
                label: "Listener",
                value: appState.iMessage.isEventTapActive ? "Running" : "Stopped",
                isHealthy: appState.iMessage.isEventTapActive)
            DiagnosticRow(
                label: "Status",
                value: appState.iMessage.permissionSummary,
                isHealthy: appState.iMessage.isEventTapActive)
            if let lastShortcut = appState.iMessage.lastShortcut {
                DiagnosticRow(label: "Last event", value: lastShortcut, isHealthy: true)
            }

            if let errorMessage = appState.iMessage.errorMessage {
                Text(errorMessage)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button("Test Prev") { appState.iMessage.testPreviousInMessages() }
                Button("Test Next") { appState.iMessage.testNextInMessages() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    // MARK: - SpoofDPI

    private var spoofDPICard: some View {
        SettingsCard(title: "SpoofDPI", icon: "bolt.horizontal", color: .cyan) {
            SettingsRow(title: "Port") {
                Stepper(
                    value: Binding(
                        get: { appState.network.spoofPort },
                        set: { appState.network.spoofPort = min(max($0, 1024), 65535) }
                    ),
                    in: 1024...65535
                ) {
                    Text(String(appState.network.spoofPort))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                }
                .controlSize(.small)
                .disabled(appState.network.isSpoofDPIRunning)
            }

            Divider().opacity(0.35)

            SettingsRow(title: "DNS") {
                Picker(
                    "",
                    selection: Binding(
                        get: { appState.network.spoofDNSMode },
                        set: { appState.network.spoofDNSMode = $0 })
                ) {
                    ForEach(SpoofDNSMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 100)
                .disabled(appState.network.isSpoofDPIRunning)
            }

            SettingsRow(title: "System proxy") {
                toggle(
                    get: { appState.network.configureSystemProxy },
                    set: { appState.network.configureSystemProxy = $0 })
                    .disabled(appState.network.isSpoofDPIRunning)
            }

            Divider().opacity(0.35)

            HStack(spacing: 7) {
                Circle()
                    .fill(appState.network.isSpoofDPIRunning ? Color.green : Color.secondary.opacity(0.45))
                    .frame(width: 7, height: 7)
                Text(appState.network.isSpoofDPIRunning ? appState.network.spoofEndpoint : "Stopped")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
            }

            if let error = appState.network.errorMessage {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Requirements

    private var requirementsCard: some View {
        SettingsCard(title: "Requirements", icon: "checklist", color: .green) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 2) {
                GridRow {
                    RequirementRow(
                        title: "FFmpeg", isAvailable: ffmpegIsAvailable, help: appState.converter.ffmpegPath)
                    RequirementRow(
                        title: "SpoofDPI",
                        isAvailable: appState.network.isSpoofDPIAvailable,
                        help: appState.network.spoofDPIPath)
                }
                GridRow {
                    RequirementRow(title: "macOS 14.0+", isAvailable: true)
                    RequirementRow(title: "VanyaVPN", isAvailable: true, isOptional: true)
                }
            }
        }
    }

    // MARK: - General

    private var generalCard: some View {
        SettingsCard(title: "General", icon: "gearshape", color: .secondary) {
            SettingsRow(title: "Menu bar icon") {
                Picker(
                    "",
                    selection: Binding(
                        get: { appState.menuBarIconStyle },
                        set: { appState.menuBarIconStyle = $0 })
                ) {
                    ForEach(MenuBarIconStyle.allCases) { style in
                        Label(style.rawValue, systemImage: style.symbolName).tag(style)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 190)
            }

            Divider().opacity(0.35)

            SettingsRow(title: "Menu bar label") {
                Picker(
                    "",
                    selection: Binding(
                        get: { appState.statusDisplayMode },
                        set: { appState.setStatusDisplayMode($0) })
                ) {
                    ForEach(StatusItemDisplayMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 190)
            }

            Divider().opacity(0.35)

            SettingsRow(title: "Universal Control auto-enable") {
                toggle(
                    get: { appState.universalControl.isAutoEnableEnabled },
                    set: { appState.universalControl.isAutoEnableEnabled = $0 })
            }

            SettingsRow(title: "Launch at login") {
                toggle(
                    get: { appState.launchAtLogin },
                    set: { _ in appState.toggleLaunchAtLogin() })
            }
        }
    }

    // MARK: - Shelf

    private var shelfCard: some View {
        SettingsCard(title: "Shelf", icon: "tray.full", color: .secondary) {
            SettingsRow(title: "Enabled") {
                toggle(get: { shelf.isEnabled }, set: { shelf.isEnabled = $0 })
            }
            SettingsRow(title: "Show on file drag", isSecondary: true) {
                toggle(get: { shelf.showOnDrag }, set: { shelf.showOnDrag = $0 })
                    .disabled(!shelf.isEnabled)
            }
            .padding(.leading, 12)
        }
    }

    // MARK: - Shortcuts & info

    private var shortcutsCard: some View {
        SettingsCard(title: "Shortcuts", icon: "keyboard", color: .purple) {
            ShortcutRow(shortcut: "⌥⌘V", description: "Clipboard")
            ShortcutRow(shortcut: "↑ ↓", description: "Previous / next chat")
            ShortcutRow(shortcut: "⌥⌫", description: "Delete chat")
            ShortcutRow(shortcut: "Green click", description: "Maximize")
            ShortcutRow(shortcut: "Red click", description: "Close / quit")
        }
    }

    private var appInfoCard: some View {
        MacToolsCard(padding: 8) {
            HStack {
                Text("MenuTools 1.0")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .tint(.red)
            }
        }
    }

    // MARK: - Helpers

    private var ffmpegIsAvailable: Bool {
        guard let path = appState.converter.ffmpegPath else { return false }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    private func toggle(get: @escaping () -> Bool, set: @escaping (Bool) -> Void) -> some View {
        Toggle("", isOn: Binding(get: get, set: set))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
    }
}

// MARK: - AI Limits

private struct AILimitsSettingsCard: View {
    @ObservedObject var manager: AILimitsManager
    @AppStorage(ClaudeLoginRenewer.enabledKey) private var claudeAutoRenew = true

    var body: some View {
        SettingsCard(title: "AI Limits", icon: "sparkles", color: .secondary) {
            ForEach(Array(AIProvider.allCases.enumerated()), id: \.element) { index, provider in
                if index > 0 { Divider().opacity(0.35) }
                SettingsRow(title: provider.displayName) {
                    Toggle(
                        "",
                        isOn: Binding(
                            get: { manager.enabledProviders.contains(provider) },
                            set: { manager.setEnabled(provider, $0) })
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
                if provider == .claude {
                    // Expired login: a tiny headless `claude` call lets Claude Code refresh its own token.
                    SettingsRow(title: "Auto-renew login", isSecondary: true) {
                        Toggle("", isOn: $claudeAutoRenew)
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(!manager.enabledProviders.contains(.claude))
                    }
                    .padding(.leading, 12)
                    .help("Runs one tiny claude request to refresh its login")
                }
            }
        }
    }
}

// MARK: - Remote Mouse

private struct RemoteMouseSettingsCard: View {
    @ObservedObject var manager: RemoteMouseManager
    @State private var copied = false

    var body: some View {
        SettingsCard(title: "Phone Mouse", icon: "hand.point.up.left", color: .secondary) {
            SettingsRow(title: "Enabled") {
                Toggle("", isOn: $manager.isEnabled).labelsHidden().toggleStyle(.switch).controlSize(.small)
            }

            if !manager.canPostEvents {
                Divider().opacity(0.35)
                PermissionRow(title: "Accessibility", isGranted: false, action: manager.requestAccess)
            }

            if manager.isEnabled, let url = manager.url {
                Divider().opacity(0.35)
                HStack(alignment: .top, spacing: 10) {
                    if let image = Self.qrImage(url) {
                        Image(nsImage: image)
                            .interpolation(.none)
                            .resizable()
                            .frame(width: 112, height: 112)
                            .padding(5)
                            .background(Color.white, in: RoundedRectangle(cornerRadius: 6))
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(manager.clientCount > 0 ? Color.green : Color.secondary.opacity(0.45))
                                .frame(width: 7, height: 7)
                            Text(manager.clientCount > 0 ? "\(manager.clientCount) connected" : "Scan with phone")
                                .font(.system(size: 11)).foregroundStyle(.secondary)
                        }
                        Button(copied ? "Copied" : "Copy link") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(url, forType: .string)
                            copied = true
                        }
                        Button("New link") { manager.regenerateToken() }
                            .help("Old QR stops working")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Spacer(minLength: 0)
                }
            } else if manager.isStarting {
                Text("Starting…").font(.system(size: 11)).foregroundStyle(.secondary)
            }

            if let error = manager.errorMessage {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onAppear { manager.refreshPermission() }
    }

    private static func qrImage(_ text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

// MARK: - Building blocks

/// Card with a readable header; every settings section uses this so spacing and type stay consistent.
private struct SettingsCard<Content: View>: View {
    let title: String
    let icon: String
    let color: Color
    @ViewBuilder let content: Content

    var body: some View {
        MacToolsCard(padding: 8) {
            VStack(alignment: .leading, spacing: 5) {
                Label(title, systemImage: icon)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(color)
                content
            }
        }
    }
}

/// Single row: title on the left, control on the right.
private struct SettingsRow<Trailing: View>: View {
    let title: String
    var isSecondary = false
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.system(size: 11.5, weight: isSecondary ? .regular : .medium))
                .foregroundStyle(isSecondary ? .secondary : .primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            trailing
        }
        .frame(minHeight: 22)
    }
}

private struct PermissionRow: View {
    let title: String
    let isGranted: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isGranted ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(isGranted ? .green : .orange)
                .font(.system(size: 13))
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
            Spacer(minLength: 6)
            if isGranted {
                Text("Granted")
                    .font(.system(size: 11))
                    .foregroundStyle(.green)
            } else {
                Button("Open", action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .frame(minHeight: 24)
    }
}

private struct DiagnosticRow: View {
    let label: String
    let value: String
    let isHealthy: Bool

    var body: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(isHealthy ? Color.green : Color.orange)
                .frame(width: 7, height: 7)
            Text(label)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(isHealthy ? Color.primary : Color.orange)
                .lineLimit(1)
        }
        .frame(minHeight: 22)
    }
}

private struct RequirementRow: View {
    let title: String
    let isAvailable: Bool
    var isOptional = false
    var help: String? = nil

    var body: some View {
        HStack(spacing: 8) {
            Image(
                systemName: isAvailable
                    ? "checkmark.circle.fill" : (isOptional ? "minus.circle.fill" : "xmark.circle.fill")
            )
            .font(.system(size: 13))
            .foregroundStyle(isAvailable ? .green : (isOptional ? .secondary : .red))
            Text(title)
                .font(.system(size: 11.5, weight: .medium))
            Spacer(minLength: 0)
        }
        .frame(minHeight: 22)
        .help(help ?? "")
    }
}

private struct ShortcutRow: View {
    let shortcut: String
    let description: String

    var body: some View {
        HStack(spacing: 8) {
            Text(shortcut)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .padding(.horizontal, 7)
                .frame(minWidth: 62, minHeight: 20)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 5))
            Text(description)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
            Spacer(minLength: 0)
        }
    }
}
