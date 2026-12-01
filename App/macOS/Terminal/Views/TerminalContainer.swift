import AppKit
import QuartzCore
import SwiftTerm

final class TerminalContainer: NSView, FloatingDragExcluding {
    private static let horizontalInset: CGFloat = 12
    private static let compactHorizontalInset: CGFloat = 6
    private static let verticalInset: CGFloat = 4
    private static let disabledLayerActions: [String: any CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "contents": NSNull(),
        "backgroundColor": NSNull(),
        "sublayers": NSNull(),
        "contentsScale": NSNull()
    ]

    private var terminal: SSHShellView
    private var lastSyncedBackgroundColor: CGColor?

    init(terminal: SSHShellView) {
        self.terminal = terminal
        super.init(frame: terminal.frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layerContentsPlacement = .topLeft
        configureBackingLayer()
        syncBackgroundColor()
        attachTerminalPreservingFocus(terminal)
    }

    required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    private func configureBackingLayer() {
        layer?.masksToBounds = true
        layer?.isOpaque = true
        layer?.actions = Self.disabledLayerActions
    }

    func syncBackgroundColor() {
        if layer?.actions == nil {
            configureBackingLayer()
        } else {
            layer?.isOpaque = true
        }
        let nextColor = terminal.nativeBackgroundColor.cgColor
        if lastSyncedBackgroundColor != nextColor {
            lastSyncedBackgroundColor = nextColor
            layer?.backgroundColor = nextColor
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureBackingLayer()
        syncBackgroundColor()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        terminal.handleBackingPropertiesChanged()
    }

    func install(terminal next: SSHShellView) {
        if terminal === next && next.superview === self {
            syncBackgroundColor()
            return
        }
        let previous = terminal
        if previous !== next && previous.superview === self {
            previous.removeFromSuperview()
        }
        terminal = next
        syncBackgroundColor()
        attachTerminalPreservingFocus(next)
        if !next.geometrySuspended {
            let targetFrame = computedTerminalFrame(for: bounds)
            if targetFrame.width >= 60, targetFrame.height >= 36, next.frame != targetFrame {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                next.frame = targetFrame
                CATransaction.commit()
            }
        }
        needsLayout = true
    }

    func detachIfOwned() {
        if terminal.superview === self {
            terminal.removeFromSuperview()
        }
    }

    private func attachTerminalPreservingFocus(_ target: SSHShellView) {
        guard target.superview !== self else { return }
        let priorWindow = target.window
        let hadResponder = (priorWindow != nil) && (priorWindow?.firstResponder === target)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        addSubview(target)
        CATransaction.commit()
        if hadResponder {
            if let currentWindow = window, currentWindow.isVisible {
                if currentWindow.firstResponder !== target {
                    _ = currentWindow.makeFirstResponder(target)
                }
            } else {
                target.requestFocusWhenAttached()
            }
        }
    }

    private func computedTerminalFrame(for containerBounds: CGRect) -> CGRect {
        let dx = containerBounds.width >= 224 ? Self.horizontalInset : Self.compactHorizontalInset
        let insetBounds = containerBounds.insetBy(dx: dx, dy: Self.verticalInset)
        return (insetBounds.width >= 60 && insetBounds.height >= 36) ? insetBounds : containerBounds
    }

    override func layout() {
        super.layout()
        syncBackgroundColor()
        if terminal.superview !== self {
            attachTerminalPreservingFocus(terminal)
        }
        guard !terminal.geometrySuspended else { return }
        let targetFrame = computedTerminalFrame(for: bounds)
        if targetFrame.width >= 60, targetFrame.height >= 36, terminal.frame != targetFrame {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            terminal.frame = targetFrame
            CATransaction.commit()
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
