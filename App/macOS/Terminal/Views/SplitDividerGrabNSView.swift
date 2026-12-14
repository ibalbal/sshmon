import AppKit
import Foundation
import QuartzCore
import SSHMonCore

final class SplitDividerGrabNSView: NSView, FloatingDragExcluding {
    var axis: TerminalSplitTree.Axis = .horizontal
    var onHoverChanged: ((Bool) -> Void)?
    var onDragStart: (() -> Void)?
    var onDragDelta: ((CGFloat) -> Void)?
    var onDragEnd: (() -> Void)?
    var onDoubleClick: (() -> Void)?

    private var tracking: NSTrackingArea?
    private var startScreenPoint: NSPoint?

    var isDragging: Bool { startScreenPoint != nil }

    override var mouseDownCanMoveWindow: Bool { false }

    private var targetCursor: NSCursor {
        axis == .horizontal ? .resizeLeftRight : .resizeUpDown
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: targetCursor)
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
        targetCursor.set()
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        onHoverChanged?(true)
        targetCursor.set()
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if startScreenPoint == nil {
            onHoverChanged?(false)
            NSCursor.arrow.set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            startScreenPoint = nil
            onDoubleClick?()
            return
        }
        startScreenPoint = NSEvent.mouseLocation
        targetCursor.set()
        onDragStart?()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = startScreenPoint else { return }
        let current = NSEvent.mouseLocation
        // Screen Y increases upward while SwiftUI VStack Y increases downward.
        let delta = axis == .horizontal ? (current.x - start.x) : (start.y - current.y)
        targetCursor.set()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        onDragDelta?(delta)
        window?.contentView?.layoutSubtreeIfNeeded()
        CATransaction.commit()
    }

    override func mouseUp(with event: NSEvent) {
        guard startScreenPoint != nil else { return }
        startScreenPoint = nil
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
            if startScreenPoint != nil {
                startScreenPoint = nil
                onDragEnd?()
            }
            onHoverChanged?(false)
            NSCursor.arrow.set()
        }
    }
}
