import AppKit
import SwiftUI

/// The panel under the menu bar icon. Doesn't activate the app (the window
/// you were in keeps focus until you click into the panel), floats above
/// other windows and full-screen apps, and closes when you click elsewhere.
final class MenuBarPanel: NSPanel {
    init<Content: View>(rootView: Content) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 360, height: 480),
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        isReleasedWhenClosed = false

        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        let hosting = FittingHostingView(rootView: AnyView(rootView.frame(width: 360)))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: effect.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        contentView = effect
        self.hosting = hosting
        // The panel follows its content (a call starting, a list growing),
        // with its top edge where it is.
        hosting.onResize = { [weak self] in
            guard let self, isVisible else { return }
            fit(top: frame.maxY, midX: frame.midX)
        }
    }

    private var hosting: FittingHostingView?

    override var canBecomeKey: Bool { true }

    /// Closes when focus goes elsewhere: another app, or a click outside.
    override func resignKey() {
        super.resignKey()
        orderOut(nil)
    }

    /// Opens centered under the menu bar icon.
    func show(below iconFrame: NSRect) {
        fit(top: iconFrame.minY - 6, midX: iconFrame.midX)
        makeKeyAndOrderFront(nil)
    }

    /// The content's size, at most the screen's, hanging from `top`.
    private func fit(top: CGFloat, midX: CGFloat) {
        guard let hosting else { return }
        hosting.layoutSubtreeIfNeeded()
        var size = hosting.fittingSize
        size.width = max(size.width, 360)
        let screen = NSScreen.screens.first { $0.frame.contains(NSPoint(x: midX, y: top)) } ?? NSScreen.main
        var origin = NSPoint(x: midX - size.width / 2, y: top - size.height)
        if let visible = screen?.visibleFrame {
            size.height = min(size.height, top - visible.minY - 8)
            origin.y = top - size.height
            origin.x = min(max(origin.x, visible.minX + 8), visible.maxX - size.width - 8)
        }
        let new = NSRect(origin: origin, size: size)
        if new != frame { setFrame(new, display: true) }
    }
}

/// A hosting view that says when SwiftUI's content changes size, so the
/// panel around it can follow.
final class FittingHostingView: NSHostingView<AnyView> {
    var onResize: (() -> Void)?

    override func invalidateIntrinsicContentSize() {
        super.invalidateIntrinsicContentSize()
        DispatchQueue.main.async { [weak self] in self?.onResize?() }
    }
}

/// A teammate calls: a panel in the screen's top right corner, over
/// everything, until the call is answered, declined or over.
final class IncomingCallPanel: NSPanel {
    init<Content: View>(rootView: Content) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 96),
            styleMask: [.nonactivatingPanel, .fullSizeContentView, .borderless],
            backing: .buffered,
            defer: true
        )
        isFloatingPanel = true
        level = .statusBar
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        hidesOnDeactivate = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = true
        isReleasedWhenClosed = false

        let effect = NSVisualEffectView()
        effect.material = .hudWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 14
        effect.layer?.masksToBounds = true
        let hosting = FittingHostingView(rootView: AnyView(rootView.frame(width: 340)))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: effect.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
        ])
        contentView = effect
        self.hosting = hosting
        hosting.onResize = { [weak self] in
            guard let self, isVisible else { return }
            showInCorner()
        }
    }

    private var hosting: FittingHostingView?

    func showInCorner() {
        guard let screen = NSScreen.main, let hosting else { return }
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        let visible = screen.visibleFrame
        let new = NSRect(
            x: visible.maxX - size.width - 12, y: visible.maxY - size.height - 12,
            width: size.width, height: size.height
        )
        if new != frame { setFrame(new, display: true) }
        orderFrontRegardless()
    }
}
