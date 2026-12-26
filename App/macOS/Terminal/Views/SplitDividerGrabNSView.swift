import AppKit
import Foundation
import QuartzCore
import SSHMonCore

/// Bound lifecycle of one active split-divider drag interaction.
/// Captured at `mouseDown` so switching tabs or mutating SwiftUI views mid-drag
/// always ends the originating split and panes rather than leaking `.converging`.
struct SplitDividerDragSession {
    let onDelta: (CGFloat) -> Void
    let onEnd: () -> Void
}

final class SplitDividerGrabNSView: NSView, FloatingDragExcluding {
    private struct ActiveDrag {
        let splitID: UUID
        let startScreenPoint: NSPoint
        let session: SplitDividerDragSession
    }

    var splitID: UUID = UUID()
    var axis: TerminalSplitTree.Axis = .horizontal
    var onHoverChanged: ((Bool) -> Void)?
    var onBeginDrag: (() -> SplitDividerDragSession)?
    var onDoubleClick: (() -> Void)?

    private var tracking: NSTrackingArea?
    private var activeDrag: ActiveDrag?

    var isDragging: Bool { activeDrag != nil }

    override var mouseDownCanMoveWindow: Bool { false }

    private var targetCursor: NSCursor {
        axis == .horizontal ? .resizeLeftRight : .resizeUpDown
    }

    func updateTarget(
        splitID nextSplitID: UUID,
        axis nextAxis: TerminalSplitTree.Axis,
        onHoverChanged: @escaping (Bool) -> Void,
        onBeginDrag: @escaping () -> SplitDividerDragSession,
        onDoubleClick: @escaping () -> Void
    ) {
        if let drag = activeDrag, drag.splitID != nextSplitID {
            finishActiveDrag(resetHover: true)
        }
        splitID = nextSplitID
        if axis != nextAxis {
            axis = nextAxis
            window?.invalidateCursorRects(for: self)
        }
        self.onHoverChanged = onHoverChanged
        self.onBeginDrag = onBeginDrag
        self.onDoubleClick = onDoubleClick
    }

    func finishActiveDrag(resetHover: Bool) {
        guard let drag = activeDrag else { return }
        activeDrag = nil
        drag.session.onEnd()
        if resetHover {
            onHoverChanged?(false)
            NSCursor.arrow.set()
        }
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
        if activeDrag == nil {
            onHoverChanged?(false)
            NSCursor.arrow.set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            finishActiveDrag(resetHover: false)
            onDoubleClick?()
            return
        }
        finishActiveDrag(resetHover: false)
        guard let session = onBeginDrag?() else { return }
        activeDrag = ActiveDrag(
            splitID: splitID,
            startScreenPoint: NSEvent.mouseLocation,
            session: session
        )
        targetCursor.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag = activeDrag else { return }
        let current = NSEvent.mouseLocation
        // Screen Y increases upward while SwiftUI VStack Y increases downward.
        let delta = axis == .horizontal
            ? (current.x - drag.startScreenPoint.x)
            : (drag.startScreenPoint.y - current.y)
        targetCursor.set()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        drag.session.onDelta(delta)
        window?.contentView?.layoutSubtreeIfNeeded()
        CATransaction.commit()
    }

    override func mouseUp(with event: NSEvent) {
        guard activeDrag != nil else { return }
        let local = convert(event.locationInWindow, from: nil)
        finishActiveDrag(resetHover: !bounds.contains(local))
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil {
            finishActiveDrag(resetHover: true)
            onHoverChanged?(false)
            NSCursor.arrow.set()
        }
    }
}
