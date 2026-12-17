import AppKit
import SwiftUI

/// Hosts a page in its own SwiftUI graph inside the panel. A page kept mounted while hidden (Settings,
/// so the gear click is a fade only) otherwise joins every update of the panel's graph, and each click
/// and animation frame elsewhere paid for it: measured 2-3 times the stall with Settings in the graph.
/// The content is built once; it updates from the objects it observes, never from this view's parent.
struct IsolatedHost<Content: View>: NSViewRepresentable {
    let interactive: Bool
    let content: () -> Content

    init(interactive: Bool, @ViewBuilder content: @escaping () -> Content) {
        self.interactive = interactive
        self.content = content
    }

    func makeNSView(context: Context) -> IsolatedHostingView<ThemeHost<Content>> {
        let view = IsolatedHostingView(rootView: ThemeHost(content: content))
        view.sizingOptions = [.intrinsicContentSize]
        view.interactive = interactive
        return view
    }

    func updateNSView(_ view: IsolatedHostingView<ThemeHost<Content>>, context: Context) {
        if view.interactive != interactive { view.interactive = interactive }
    }
}

final class IsolatedHostingView<Content: View>: NSHostingView<Content> {
    /// Off while the page is hidden: no clicks and no accessibility elements reach it.
    var interactive = true

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        interactive ? super.hitTest(point) : nil
    }

    override func accessibilityChildren() -> [Any]? {
        interactive ? super.accessibilityChildren() : []
    }

    override func isAccessibilityHidden() -> Bool { !interactive }
}
