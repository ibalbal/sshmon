import AppKit

@MainActor
final class DockPanel: FloatingMonitorPanel {
    var onEscape: (() -> Void)?
    var onStep: ((Int) -> Void)?
    var onOpen: (() -> Void)?
    var allowsScrollSwitching: (() -> Bool)?
    private var scrollAccumulator: CGFloat = 0
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) {
        if firstResponder is any FloatingDragExcluding { return }
        onEscape?()
    }
    override func scrollWheel(with event: NSEvent) {
        guard allowsScrollSwitching?() == true else {
            super.scrollWheel(with: event)
            return
        }
        if event.phase == .began || event.momentumPhase == .began {
            scrollAccumulator = 0
        }
        guard event.momentumPhase.isEmpty else { return }
        let delta = abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX) ? event.scrollingDeltaY : event.scrollingDeltaX
        let threshold: CGFloat = event.hasPreciseScrollingDeltas ? 22 : 1
        scrollAccumulator += delta
        if scrollAccumulator <= -threshold {
            scrollAccumulator = 0
            onStep?(1)
        } else if scrollAccumulator >= threshold {
            scrollAccumulator = 0
            onStep?(-1)
        }
    }
    override func keyDown(with event: NSEvent) {
        if !(firstResponder is NSTextView), !(firstResponder is any FloatingDragExcluding), event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            if event.keyCode == 123 || event.keyCode == 126 { onStep?(-1); return }
            if event.keyCode == 124 || event.keyCode == 125 { onStep?(1); return }
            if event.keyCode == 36 { onOpen?(); return }
        }
        super.keyDown(with: event)
    }
}
