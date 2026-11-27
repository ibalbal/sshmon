import AppKit
import QuartzCore

final class DividerGrabNSView: NSView, FloatingDragExcluding {
    var onHoverChanged: ((Bool) -> Void)?
    var onDragStart: (() -> Void)?
    var onDragDelta: ((CGFloat) -> Void)?
    var onDragEnd: (() -> Void)?
    var onDoubleClick: (() -> Void)?

    private var tracking: NSTrackingArea?
    private var startScreenX: CGFloat?

    var isDragging: Bool { startScreenX != nil }

    override var mouseDownCanMoveWindow: Bool { false }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .resizeLeftRight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.inVisibleRect, .mouseEnteredAndExited, .cursorUpdate, .activeAlways],
            owner: self
        )
        addTrackingArea(area)
        tracking = area
    }

    override func cursorUpdate(with event: NSEvent) {
        NSCursor.resizeLeftRight.set()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
        NSCursor.resizeLeftRight.set()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if startScreenX == nil {
            onHoverChanged?(false)
            NSCursor.arrow.set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            startScreenX = nil
            onDoubleClick?()
            return
        }
        startScreenX = NSEvent.mouseLocation.x
        NSCursor.resizeLeftRight.set()
        onDragStart?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let startX = startScreenX else { return }
        let delta = NSEvent.mouseLocation.x - startX
        NSCursor.resizeLeftRight.set()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        onDragDelta?(delta)
        window?.contentView?.layoutSubtreeIfNeeded()
        CATransaction.commit()
    }

    override func mouseUp(with event: NSEvent) {
        guard startScreenX != nil else { return }
        startScreenX = nil
        onDragEnd?()
        let local = convert(event.locationInWindow, from: nil)
        if !bounds.contains(local) {
            onHoverChanged?(false)
            NSCursor.arrow.set()
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            if startScreenX != nil {
                startScreenX = nil
                onDragEnd?()
            }
            onHoverChanged?(false)
            NSCursor.arrow.set()
        }
    }
}
