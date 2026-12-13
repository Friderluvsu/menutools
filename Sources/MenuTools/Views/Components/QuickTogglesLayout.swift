import SwiftUI

/// One quick toggle tile on the dashboard (Settings → Look → Quick toggles).
enum QuickToggleTile: String, CaseIterable, Identifiable {
    // Tiles (Z): one tile per switch.
    case awake, lid, lowPower, vpn, spoof, rest, sleepDone, wakeDone, agentsAwake
    // Menus (F): Awake / While agents work / Lid / Rest and Sleep / Alarm when done share a tile.
    case awakeMenu, whenDoneMenu

    var id: String { rawValue }

    var title: String {
        switch self {
        case .awake: return "Awake"
        case .lid: return "Lid"
        case .lowPower: return "Low Power"
        case .vpn: return "VPN"
        case .spoof: return "SpoofDPI"
        case .rest: return "Rest"
        case .sleepDone: return "Sleep done"
        case .wakeDone: return "Wake done"
        case .agentsAwake: return "Till done"
        case .awakeMenu: return "Awake ▾"
        case .whenDoneMenu: return "When done ▾"
        }
    }

    var help: String {
        switch self {
        case .sleepDone: return "Sleep when done"
        case .wakeDone: return "Wake me when done"
        case .agentsAwake: return "Awake while agents work"
        case .awakeMenu: return "Awake, while agents work, Lid closed, Rest"
        case .whenDoneMenu: return "Sleep or alarm when done"
        default: return title
        }
    }

    var symbol: String {
        switch self {
        case .awake, .awakeMenu: return "cup.and.saucer"
        case .lid: return "laptopcomputer"
        case .lowPower: return "leaf"
        case .vpn: return "shield"
        case .spoof: return "bolt.horizontal"
        case .rest: return "moon.stars"
        case .sleepDone: return "moon.zzz"
        case .wakeDone, .whenDoneMenu: return "bell"
        case .agentsAwake: return "hourglass"
        }
    }
}

/// Tiles (Z): a tile per switch, rows of five. Menus (F): five tiles, two of them open a menu.
enum QuickTogglesStyle: String, CaseIterable, Identifiable {
    case tiles
    case menus

    var id: String { rawValue }

    var title: String {
        switch self {
        case .tiles: return "Tiles (Z)"
        case .menus: return "Menus (F)"
        }
    }

    /// Every tile of this style, in the default order.
    var tiles: [QuickToggleTile] {
        switch self {
        case .tiles: return [.awake, .lid, .lowPower, .vpn, .spoof, .rest, .sleepDone, .wakeDone, .agentsAwake]
        case .menus: return [.awakeMenu, .lowPower, .vpn, .spoof, .whenDoneMenu]
        }
    }

    /// Hidden until the user shows them (Tiles keeps the old 5 + 3 layout).
    var defaultHidden: Set<QuickToggleTile> {
        self == .tiles ? [.agentsAwake] : []
    }
}

/// Style, plus order and hidden tiles per style, in UserDefaults (`QuickTogglesStyle`,
/// `QuickTogglesOrder.<style>`, `QuickTogglesHidden.<style>`). Publishes only on change.
@MainActor
final class QuickTogglesStore: ObservableObject {
    static let shared = QuickTogglesStore()
    static let rowLength = 5

    private enum Keys {
        static let style = "QuickTogglesStyle"
        static func order(_ style: QuickTogglesStyle) -> String { "QuickTogglesOrder.\(style.rawValue)" }
        static func hidden(_ style: QuickTogglesStyle) -> String { "QuickTogglesHidden.\(style.rawValue)" }
    }

    @Published private(set) var style: QuickTogglesStyle
    @Published private(set) var orders: [QuickTogglesStyle: [QuickToggleTile]] = [:]
    @Published private(set) var hiddenSets: [QuickTogglesStyle: Set<QuickToggleTile>] = [:]

    var order: [QuickToggleTile] { orders[style] ?? style.tiles }
    var hidden: Set<QuickToggleTile> { hiddenSets[style] ?? style.defaultHidden }
    var visible: [QuickToggleTile] { order.filter { !hidden.contains($0) } }

    /// Visible tiles in rows of five, as the dashboard lays them out.
    var rows: [[QuickToggleTile]] {
        stride(from: 0, to: visible.count, by: Self.rowLength).map {
            Array(visible[$0..<min($0 + Self.rowLength, visible.count)])
        }
    }

    var isDefault: Bool { order == style.tiles && hidden == style.defaultHidden }

    private init() {
        let defaults = UserDefaults.standard
        style = defaults.string(forKey: Keys.style).flatMap(QuickTogglesStyle.init(rawValue:)) ?? .tiles
        for style in QuickTogglesStyle.allCases {
            let all = style.tiles
            if let saved = defaults.stringArray(forKey: Keys.order(style)) {
                // Keep the saved order, drop unknown ids, append tiles added in later versions.
                var order = saved.compactMap(QuickToggleTile.init(rawValue:)).filter { all.contains($0) }
                order = order.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
                orders[style] = order + all.filter { !order.contains($0) }
            }
            if let saved = defaults.stringArray(forKey: Keys.hidden(style)) {
                hiddenSets[style] = Set(saved.compactMap(QuickToggleTile.init(rawValue:)).filter { all.contains($0) })
            }
        }
    }

    func setStyle(_ next: QuickTogglesStyle) {
        guard next != style else { return }
        style = next
        UserDefaults.standard.set(next.rawValue, forKey: Keys.style)
    }

    /// Moves a tile to `index` in the full order (hidden tiles included).
    func move(_ tile: QuickToggleTile, to index: Int) {
        var next = order
        guard let from = next.firstIndex(of: tile) else { return }
        next.remove(at: from)
        next.insert(tile, at: min(max(index, 0), next.count))
        guard next != order else { return }
        orders[style] = next
        UserDefaults.standard.set(next.map(\.rawValue), forKey: Keys.order(style))
    }

    func toggleHidden(_ tile: QuickToggleTile) {
        var next = hidden
        if next.contains(tile) { next.remove(tile) } else { next.insert(tile) }
        hiddenSets[style] = next
        UserDefaults.standard.set(next.map(\.rawValue).sorted(), forKey: Keys.hidden(style))
    }

    /// Default order and hidden tiles for the current style; the other style keeps its own.
    func reset() {
        orders[style] = nil
        hiddenSets[style] = nil
        UserDefaults.standard.removeObject(forKey: Keys.order(style))
        UserDefaults.standard.removeObject(forKey: Keys.hidden(style))
    }
}

// MARK: - Settings card

/// Style chips, then the tiles in dashboard order, five per row. Drag a tile to move it; click it to
/// hide or show it. Like the Layout card, the drag is a local gesture committed on release.
struct QuickTogglesCard: View {
    @ObservedObject private var store = QuickTogglesStore.shared
    @Environment(\.appTheme) private var theme
    @State private var dragging: QuickToggleTile?
    @State private var dragOffset: CGSize = .zero

    private let tileHeight: CGFloat = 32
    private let gap: CGFloat = 4

    var body: some View {
        MacToolsCard(padding: 8) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Label("Quick toggles", systemImage: "switch.2")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    ForEach(QuickTogglesStyle.allCases) { style in
                        styleChip(style)
                    }
                    Button("Reset") {
                        withAnimation(.easeOut(duration: 0.2)) { store.reset() }
                    }
                    .controlSize(.small)
                    .disabled(store.isDefault)
                    .padding(.leading, 4)
                }
                grid
                Text("Drag to reorder · click hides a tile")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .onDisappear {
                        // A drag cut off by the panel closing never gets onEnded.
                        dragging = nil
                        dragOffset = .zero
                    }
            }
        }
    }

    private func styleChip(_ style: QuickTogglesStyle) -> some View {
        let isOn = store.style == style
        return Button {
            withAnimation(.easeOut(duration: 0.2)) { store.setStyle(style) }
        } label: {
            Text(style.title)
                .font(.system(size: 10.5, weight: .medium))
                .lineLimit(1)
                .foregroundStyle(isOn ? AnyShapeStyle(theme.accent) : AnyShapeStyle(.tertiary))
                .padding(.horizontal, 6)
                .frame(height: 20)
                .background(
                    isOn ? theme.accent.opacity(0.15) : Color.primary.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .suppressesFocusRing()
        .help(style == .tiles ? "One tile per switch" : "Grouped tiles with a menu")
    }

    // MARK: Grid

    private var rowCount: Int { max(1, (store.order.count + QuickTogglesStore.rowLength - 1) / QuickTogglesStore.rowLength) }

    private var grid: some View {
        GeometryReader { proxy in
            let columns = CGFloat(QuickTogglesStore.rowLength)
            let width = (proxy.size.width - gap * (columns - 1)) / columns
            let shown = displayedOrder(width: width)
            ZStack(alignment: .topLeading) {
                ForEach(store.order) { tile in
                    let index = shown.firstIndex(of: tile) ?? 0
                    let origin = cellOrigin(index, width: width)
                    let isDragged = dragging == tile
                    tileView(tile, isDragged: isDragged)
                        .frame(width: width, height: tileHeight)
                        .offset(
                            x: isDragged ? cellOrigin(startIndex(tile), width: width).x + dragOffset.width : origin.x,
                            y: isDragged ? cellOrigin(startIndex(tile), width: width).y + dragOffset.height : origin.y
                        )
                        .zIndex(isDragged ? 1 : 0)
                        .gesture(drag(tile, width: width))
                        .simultaneousGesture(
                            TapGesture().onEnded {
                                withAnimation(.easeOut(duration: 0.15)) { store.toggleHidden(tile) }
                            })
                }
            }
        }
        .frame(height: CGFloat(rowCount) * tileHeight + CGFloat(rowCount - 1) * gap)
    }

    private func cellOrigin(_ index: Int, width: CGFloat) -> CGPoint {
        let row = index / QuickTogglesStore.rowLength
        let column = index % QuickTogglesStore.rowLength
        return CGPoint(x: CGFloat(column) * (width + gap), y: CGFloat(row) * (tileHeight + gap))
    }

    private func startIndex(_ tile: QuickToggleTile) -> Int { store.order.firstIndex(of: tile) ?? 0 }

    /// Cell under the dragged tile's centre, clamped to the tiles there are.
    private func dropIndex(width: CGFloat) -> Int? {
        guard let dragging else { return nil }
        let start = cellOrigin(startIndex(dragging), width: width)
        let x = start.x + dragOffset.width + width / 2
        let y = start.y + dragOffset.height + tileHeight / 2
        let column = min(max(Int(x / (width + gap)), 0), QuickTogglesStore.rowLength - 1)
        let row = min(max(Int(y / (tileHeight + gap)), 0), rowCount - 1)
        return min(row * QuickTogglesStore.rowLength + column, store.order.count - 1)
    }

    /// The order as it would be if the drag ended now; the other tiles slide to make room.
    private func displayedOrder(width: CGFloat) -> [QuickToggleTile] {
        guard let dragging, let target = dropIndex(width: width) else { return store.order }
        var order = store.order.filter { $0 != dragging }
        order.insert(dragging, at: min(target, order.count))
        return order
    }

    private func drag(_ tile: QuickToggleTile, width: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { value in
                if dragging != tile {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { dragging = tile }
                }
                withAnimation(.interactiveSpring(response: 0.22, dampingFraction: 0.86)) {
                    dragOffset = value.translation
                }
            }
            .onEnded { _ in
                let target = dropIndex(width: width)
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    if let target { store.move(tile, to: target) }
                    dragging = nil
                    dragOffset = .zero
                }
            }
    }

    private func tileView(_ tile: QuickToggleTile, isDragged: Bool) -> some View {
        let isHidden = store.hidden.contains(tile)
        return VStack(spacing: 2) {
            Image(systemName: isHidden ? "eye.slash" : tile.symbol)
                .font(.system(size: 10.5))
            Text(tile.title)
                .font(.system(size: 8.5, weight: .medium))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .strikethrough(isHidden, color: .secondary)
        }
        .foregroundStyle(isHidden ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            isDragged ? theme.accent.opacity(0.16) : theme.tileFill,
            in: RoundedRectangle(cornerRadius: theme.radius(6), style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: theme.radius(6), style: .continuous)
                .strokeBorder(isDragged ? theme.accent.opacity(0.5) : .clear, lineWidth: 1)
        )
        .shadow(color: .black.opacity(isDragged ? 0.35 : 0), radius: 6, y: 2)
        .scaleEffect(isDragged ? 1.04 : 1)
        .contentShape(Rectangle())
        .help(isHidden ? "\(tile.help) · hidden, click to show" : "\(tile.help) · click to hide")
    }
}
