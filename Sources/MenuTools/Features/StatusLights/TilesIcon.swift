import AppKit
import SwiftUI

/// The animated "Tiles" icon (Settings → Menu bar icon / Panel icon → Animated): four rounded tiles,
/// the dashboard in miniature, one of them filled. Opening the panel pops them out one after
/// another; a session changing state moves the filled tile on (clockwise). Core Animation only:
/// nothing runs between those moments.
enum TilesIcon {
    /// Clockwise order of the tile indexes (0 top-left, 1 top-right, 2 bottom-left, 3 bottom-right).
    static let hopOrder = [0, 1, 3, 2]
    /// Shared so the panel header shows the same filled tile as the menu bar.
    @MainActor static var lit = 0

    @MainActor static func advance() -> Int {
        let at = hopOrder.firstIndex(of: lit) ?? 0
        lit = hopOrder[(at + 1) % hopOrder.count]
        return lit
    }

    /// Tile rects in a square of `side` points, unflipped (y up), index order as above.
    static func rects(side: CGFloat) -> [CGRect] {
        let inset = side * 0.0625
        let gap = side * 0.09
        let tile = (side - inset * 2 - gap) / 2
        let low = inset, high = inset + tile + gap
        return [
            CGRect(x: low, y: high, width: tile, height: tile), CGRect(x: high, y: high, width: tile, height: tile),
            CGRect(x: low, y: low, width: tile, height: tile), CGRect(x: high, y: low, width: tile, height: tile),
        ]
    }

    static func cornerRadius(side: CGFloat) -> CGFloat { side * 0.11 }
    static func lineWidth(side: CGFloat) -> CGFloat { max(1, side * 0.088) }

    /// Static template image for menus (the Settings picker).
    static func templateImage(side: CGFloat = 16) -> NSImage {
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            let width = lineWidth(side: side)
            for (index, rect) in rects(side: side).enumerated() {
                let path = NSBezierPath(
                    roundedRect: rect.insetBy(dx: width / 2, dy: width / 2), xRadius: cornerRadius(side: side),
                    yRadius: cornerRadius(side: side))
                path.lineWidth = width
                NSColor.black.set()
                if index == 0 { path.fill() }
                path.stroke()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// Menu bar view of the Tiles icon, laid over a transparent placeholder image in the status button
/// (`ZeroBlinkStatusBarButton.layout` keeps it on the image slot).
final class TilesIconView: NSView {
    static let side: CGFloat = 16
    static let canvas = NSSize(width: side, height: side)

    private var tiles: [CAShapeLayer] = []
    private let dot = CAShapeLayer()
    private var isDark = true
    private var lit = 0

    override var isFlipped: Bool { false }

    init() {
        super.init(frame: NSRect(origin: .zero, size: Self.canvas))
        wantsLayer = true
        layer?.masksToBounds = false
        autoresizingMask = []
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Clicks, drags and hover go to the status button underneath.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        withoutActions {
            tiles.forEach { $0.contentsScale = scale }
            dot.contentsScale = scale
        }
    }

    private func build() {
        let side = Self.side
        let width = TilesIcon.lineWidth(side: side)
        let radius = TilesIcon.cornerRadius(side: side)
        lit = MainActor.assumeIsolated { TilesIcon.lit }
        for rect in TilesIcon.rects(side: side) {
            let tile = CAShapeLayer()
            tile.frame = rect
            tile.path = CGPath(
                roundedRect: CGRect(origin: .zero, size: rect.size).insetBy(dx: width / 2, dy: width / 2),
                cornerWidth: radius, cornerHeight: radius, transform: nil)
            tile.lineWidth = width
            layer?.addSublayer(tile)
            tiles.append(tile)
        }
        // Session alert, as on the static icons: orange, top right.
        dot.frame = CGRect(x: side - 3, y: side - 4, width: 5, height: 5)
        dot.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: 5, height: 5), transform: nil)
        dot.fillColor = NSColor.systemOrange.cgColor
        dot.isHidden = true
        layer?.addSublayer(dot)
        paint()
    }

    private var ink: CGColor { (isDark ? NSColor.white : NSColor.black).cgColor }

    private func paint() {
        withoutActions {
            for (index, tile) in tiles.enumerated() {
                tile.strokeColor = ink
                tile.fillColor = index == lit ? ink : NSColor.clear.cgColor
            }
        }
    }

    func setDark(_ dark: Bool) {
        guard dark != isDark else { return }
        isDark = dark
        paint()
    }

    func setAlert(_ on: Bool) {
        guard dot.isHidden == on else { return }
        withoutActions { dot.isHidden = !on }
    }

    /// Panel opened: each tile shrinks and springs back, 70 ms after the one before.
    func playOpen() {
        let now = CACurrentMediaTime()
        for (order, index) in TilesIcon.hopOrder.enumerated() {
            let pop = CAKeyframeAnimation(keyPath: "transform.scale")
            pop.values = [1, 0.5, 1.14, 0.96, 1]
            pop.keyTimes = [0, 0.2, 0.58, 0.82, 1]
            pop.timingFunctions = [
                CAMediaTimingFunction(name: .easeOut), CAMediaTimingFunction(name: .easeOut),
                CAMediaTimingFunction(name: .easeInEaseOut), CAMediaTimingFunction(name: .easeInEaseOut),
            ]
            pop.duration = 0.62
            pop.beginTime = now + Double(order) * 0.07
            pop.fillMode = .backwards
            tiles[index].add(pop, forKey: "open")
        }
    }

    /// The filled tile moves to `index`: the old one empties, the new one fills with a small pop.
    func hop(to index: Int, animated: Bool) {
        guard index != lit, tiles.indices.contains(index) else { return }
        let old = lit
        lit = index
        paint()
        guard animated else { return }
        for (tile, from, to) in [(tiles[old], ink, NSColor.clear.cgColor), (tiles[index], NSColor.clear.cgColor, ink)] {
            let fade = CABasicAnimation(keyPath: "fillColor")
            fade.fromValue = from
            fade.toValue = to
            fade.duration = 0.26
            tile.add(fade, forKey: "fill")
        }
        let pop = CAKeyframeAnimation(keyPath: "transform.scale")
        pop.values = [1, 1.2, 0.95, 1]
        pop.keyTimes = [0, 0.35, 0.7, 1]
        pop.duration = 0.45
        tiles[index].add(pop, forKey: "hop")
    }

    private func withoutActions(_ body: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        body()
        CATransaction.commit()
    }
}

/// Panel header view of the Tiles icon, in the inherited foreground style. `openToken` changes on
/// every panel open and plays the pop.
struct TilesGlyph: View {
    var side: CGFloat = 12
    let openToken: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scales: [CGFloat] = [1, 1, 1, 1]
    @State private var lit = 0

    var body: some View {
        let width = TilesIcon.lineWidth(side: side)
        let radius = TilesIcon.cornerRadius(side: side)
        ZStack(alignment: .topLeading) {
            ForEach(Array(TilesIcon.rects(side: side).enumerated()), id: \.offset) { index, rect in
                let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
                    .inset(by: width / 2)
                ZStack {
                    shape.fill(index == lit ? AnyShapeStyle(.foreground) : AnyShapeStyle(Color.clear))
                    shape.stroke(lineWidth: width)
                }
                .frame(width: rect.width, height: rect.height)
                .scaleEffect(scales[index])
                // Unflipped rects: SwiftUI's y grows downwards.
                .offset(x: rect.minX, y: side - rect.maxY)
            }
        }
        .frame(width: side, height: side, alignment: .topLeading)
        .onAppear { lit = TilesIcon.lit }
        .onChange(of: openToken) { play() }
    }

    private func play() {
        lit = TilesIcon.lit
        guard !reduceMotion else { return }
        for (order, index) in TilesIcon.hopOrder.enumerated() {
            let delay = Double(order) * 0.07
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                withAnimation(.easeOut(duration: 0.12)) { scales[index] = 0.5 }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.12) {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.45)) { scales[index] = 1 }
            }
        }
    }
}
