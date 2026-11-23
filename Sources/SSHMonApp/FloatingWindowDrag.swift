import AppKit
import SwiftUI
import SSHMonCore

/// Native input surfaces must receive mouse sequences before window dragging.
protocol FloatingDragExcluding: AnyObject {}

@MainActor
func floatingHostingView<Content: View>(rootView: Content, drag: ((Bool) -> Void)? = nil) -> NSHostingView<Content> {
    let hosting = FloatingHostingView(rootView: rootView)
    hosting.dragHandler = drag
    return hosting
}

private final class FloatingHostingView<Content: View>: NSHostingView<Content> {
    var dragHandler: ((Bool) -> Void)?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        (window as? FloatingMonitorPanel)?.onFloatingDrag = dragHandler
    }
}

/// Own the mouse sequence before SwiftUI Buttons start tracking it. A click is
/// replayed unchanged; a drag never reaches the Button and cannot activate it.
/// Editing controls, menus, right-clicks, scrolling and resize edges pass through.
@MainActor
class FloatingMonitorPanel: NSPanel {
    var onFloatingDrag: ((Bool) -> Void)?
    var onInputFocusChanged: ((Bool) -> Void)?
    private var pendingDown: NSEvent?
    private var replayDownNumber: Int?
    private var interaction = FloatingDragInteraction()

    override func sendEvent(_ event: NSEvent) {
        defer { onInputFocusChanged?(isKeyWindow && firstResponder is any FloatingDragExcluding) }
        switch event.type {
        case .keyDown:
            if event.keyCode == 48,
               event.modifierFlags.intersection([.command, .control]).isEmpty,
               let shell = firstResponder as? SSHShellView {
                shell.keyDown(with: event)
                return
            }
            super.sendEvent(event)
        case .leftMouseDown:
            if level == .normal && !NSApp.isActive {
                NSApp.activate(ignoringOtherApps: true)
                makeKeyAndOrderFront(nil)
            }
            if let replay = replayDownNumber {
                replayDownNumber = nil
                if replay == event.eventNumber { super.sendEvent(event); return }
            }
            guard canDrag(from: event) else { super.sendEvent(event); return }
            pendingDown = event
            interaction.begin(screenPoint: convertPoint(toScreen: event.locationInWindow), windowOrigin: frame.origin)
        case .leftMouseDragged:
            guard pendingDown != nil else { super.sendEvent(event); return }
            let wasMoving = interaction.moving
            if let origin = interaction.update(screenPoint: convertPoint(toScreen: event.locationInWindow)) {
                if !wasMoving { onFloatingDrag?(true) }
                setFrameOrigin(origin)
            }
        case .leftMouseUp:
            guard let down = pendingDown else { super.sendEvent(event); return }
            pendingDown = nil
            if interaction.finish() {
                setFrame(PanelLayout.reachableFrame(frame, visibleFrames: NSScreen.screens.map(\.visibleFrame)), display: true)
                onFloatingDrag?(false)
            } else {
                // Replay through NSApplication so currentEvent is the down while
                // native controls track it. Queue up first, then down at the front.
                replayDownNumber = down.eventNumber
                NSApp.postEvent(event, atStart: true)
                NSApp.postEvent(down, atStart: true)
            }
        default: super.sendEvent(event)
        }
    }

    private func canDrag(from event: NSEvent) -> Bool {
        guard event.clickCount == 1, !ignoresMouseEvents,
              event.modifierFlags.intersection([.control, .command, .option]).isEmpty,
              let contentView else { return false }
        let p = event.locationInWindow
        if styleMask.contains(.resizable),
           p.x < 5 || p.y < 5 || p.x > contentView.bounds.width - 5 || p.y > contentView.bounds.height - 5 { return false }
        var hit = contentView.hitTest(contentView.convert(p, from: nil))
        while let candidate = hit {
            if candidate is any FloatingDragExcluding || candidate is NSTextView || candidate is NSControl || candidate is NSSlider
                || candidate is NSStepper || candidate is NSScroller || candidate is NSPopUpButton
                || candidate is NSComboBox || candidate is NSDatePicker { return false }
            if candidate === contentView { break }
            hit = candidate.superview
        }
        return true
    }
}

struct FloatingDragHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> HandleView { HandleView() }
    func updateNSView(_ view: HandleView, context: Context) {}
    final class HandleView: NSView {
        override func resetCursorRects() { addCursorRect(bounds, cursor: .openHand) }
        override func draw(_ dirtyRect: NSRect) {
            NSColor.secondaryLabelColor.withAlphaComponent(0.65).setFill()
            for x in [bounds.midX - 2, bounds.midX + 2] {
                for y in [bounds.midY - 4, bounds.midY, bounds.midY + 4] {
                    NSBezierPath(ovalIn: NSRect(x: x - 0.75, y: y - 0.75, width: 1.5, height: 1.5)).fill()
                }
            }
        }
    }
}
