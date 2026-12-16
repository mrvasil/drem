import AppKit
import SwiftUI

/// A borderless, nonactivating panel allows a continuous corner radius without
/// a popover arrow. SwiftUI owns the layout. Keep the top edge pinned as rows
/// appear or disappear, and do no sizing work while the panel is hidden.
@MainActor
final class StatusWindow: NSPanel {
    private let host: NSHostingView<StatusPanel>
    private weak var anchor: NSView?
    private var resizeScheduled = false

    init(rootView: StatusPanel) {
        host = NSHostingView(rootView: rootView)
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        level = .popUpMenu
        collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary]
        animationBehavior = .none
        title = "drem"

        let surface = NSVisualEffectView()
        surface.material = .popover
        surface.blendingMode = .behindWindow
        surface.state = .active
        surface.wantsLayer = true
        surface.layer?.cornerRadius = 32
        surface.layer?.cornerCurve = .continuous
        surface.layer?.masksToBounds = true
        surface.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor
        surface.layer?.borderWidth = 0.5
        contentView = surface
        host.rootView.sizeChanged = { [weak self] in self?.scheduleResize() }
        host.autoresizingMask = [.width, .height]
        surface.addSubview(host)
    }

    override var canBecomeKey: Bool { true }

    func show(below button: NSView) {
        anchor = button
        fitToAnchor()
        makeKeyAndOrderFront(nil)
    }

    override func cancelOperation(_ sender: Any?) { orderOut(nil) }

    override func resignKey() {
        super.resignKey()
        orderOut(nil)
    }

    private func scheduleResize() {
        guard isVisible, !resizeScheduled else { return }
        resizeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.resizeScheduled = false
            if self.isVisible { self.fitToAnchor() }
        }
    }

    private func fitToAnchor() {
        guard let anchor, let window = anchor.window, let screen = window.screen else { return }
        let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let visible = screen.visibleFrame.insetBy(dx: 6, dy: 0)
        let size = host.intrinsicContentSize
        let x = min(max(visible.minX, rect.midX - size.width / 2), visible.maxX - size.width)
        let y = min(visible.maxY, rect.minY) - 6 - ceil(size.height)
        let target = NSRect(x: round(x), y: max(visible.minY, floor(y)),
                            width: ceil(size.width), height: ceil(size.height))
        guard frame != target else { return }
        setFrame(target, display: true)
        host.frame = NSRect(origin: .zero, size: target.size)
        invalidateShadow()
    }
}
