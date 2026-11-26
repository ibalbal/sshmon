import AppKit
import QuartzCore
import SwiftTerm

final class TerminalContainer: NSView, FloatingDragExcluding {
    private static let horizontalInset: CGFloat = 12
    private static let compactHorizontalInset: CGFloat = 6
    private static let verticalInset: CGFloat = 4
    private var terminal: SSHShellView

    init(terminal: SSHShellView) {
        self.terminal = terminal
        super.init(frame: terminal.frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layerContentsPlacement = .topLeft
        layer?.masksToBounds = true
        syncBackgroundColor()
        addSubview(terminal)
    }

    required init?(coder: NSCoder) { nil }
    override var mouseDownCanMoveWindow: Bool { false }

    func syncBackgroundColor() {
        layer?.actions = [
            "bounds": NSNull(),
            "position": NSNull(),
            "backgroundColor": NSNull(),
            "sublayers": NSNull()
        ]
        layer?.backgroundColor = terminal.nativeBackgroundColor.cgColor
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncBackgroundColor()
    }

    func install(terminal next: SSHShellView) {
        syncBackgroundColor()
        guard terminal !== next else { return }
        terminal.removeFromSuperview()
        terminal = next
        syncBackgroundColor()
        addSubview(next)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        syncBackgroundColor()
        guard !terminal.geometrySuspended else { return }
        let dx = bounds.width >= 224 ? Self.horizontalInset : Self.compactHorizontalInset
        let insetBounds = bounds.insetBy(dx: dx, dy: Self.verticalInset)
        let targetFrame = (insetBounds.width >= 60 && insetBounds.height >= 36) ? insetBounds : bounds
        if targetFrame.width >= 60, targetFrame.height >= 36, terminal.frame != targetFrame {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            terminal.frame = targetFrame
            CATransaction.commit()
            if inLiveResize || terminal.inLiveResize || terminal.isInteractiveDividerResizing {
                terminal.displayIfNeeded()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        if window?.firstResponder !== terminal {
            window?.makeFirstResponder(terminal)
        }
        terminal.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        terminal.rightMouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        terminal.menu(for: event)
    }
}
