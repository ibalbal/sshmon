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
    private let semanticGutterView = SemanticCommandGutterView(frame: .zero)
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
        semanticGutterView.terminal = terminal
        addSubview(semanticGutterView, positioned: .above, relativeTo: terminal)
    }

    required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    var visibleSemanticMarkersForTesting: [SemanticCommandGutterView.VisibleMarker] {
        semanticGutterView.visibleMarkers
    }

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

    func refreshSemanticCommandGutter() {
        if semanticGutterView.frame != bounds {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            semanticGutterView.frame = bounds
            CATransaction.commit()
        }
        semanticGutterView.terminal = terminal
        semanticGutterView.refresh(terminalFrame: terminal.frame)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureBackingLayer()
        syncBackgroundColor()
        refreshSemanticCommandGutter()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        terminal.handleBackingPropertiesChanged()
        refreshSemanticCommandGutter()
    }

    func install(terminal next: SSHShellView) {
        if terminal === next && next.superview === self {
            syncBackgroundColor()
            refreshSemanticCommandGutter()
            return
        }
        if terminal === next && !shouldClaimTerminal(next) {
            syncBackgroundColor()
            return
        }
        let previous = terminal
        if previous !== next && previous.superview === self {
            previous.removeFromSuperview()
        }
        terminal = next
        semanticGutterView.terminal = next
        syncBackgroundColor()
        attachTerminalPreservingFocus(next)
        if semanticGutterView.superview !== self {
            addSubview(semanticGutterView, positioned: .above, relativeTo: next)
        } else {
            addSubview(semanticGutterView, positioned: .above, relativeTo: next)
        }
        if !next.geometrySuspended {
            let targetFrame = computedTerminalFrame(for: bounds)
            if targetFrame.width >= 60, targetFrame.height >= 36, next.frame != targetFrame {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                next.frame = targetFrame
                CATransaction.commit()
            }
        }
        refreshSemanticCommandGutter()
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
        addSubview(target, positioned: .below, relativeTo: semanticGutterView.superview === self ? semanticGutterView : nil)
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

    /// Prevents infinite AppKit display-cycle reparenting loops when two visible windows
    /// (for example `WorkspaceWindowController` and `WorkbenchWindowController`) host the same
    /// `SSHTerminalSession` simultaneously.
    func shouldClaimTerminal(_ target: SSHShellView) -> Bool {
        guard target.superview !== self else { return false }
        guard let currentSuperview = target.superview else { return true }
        guard let currentWindow = currentSuperview.window, currentWindow.isVisible else { return true }
        if currentSuperview.isHiddenOrHasHiddenAncestor { return true }
        guard let myWindow = window, myWindow.isVisible, !isHiddenOrHasHiddenAncestor else { return false }
        if currentWindow === myWindow { return false }
        return myWindow.isKeyWindow && !currentWindow.isKeyWindow
    }

    static func requestReclaimIfNeeded(in root: NSView?) {
        guard let root else { return }
        if let container = root as? TerminalContainer {
            if container.shouldClaimTerminal(container.terminal) {
                container.needsLayout = true
            }
            return
        }
        for subview in root.subviews {
            requestReclaimIfNeeded(in: subview)
        }
    }

    override func layout() {
        super.layout()
        syncBackgroundColor()
        if shouldClaimTerminal(terminal) {
            attachTerminalPreservingFocus(terminal)
        }
        let ownsTerminal = (terminal.superview === self)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if semanticGutterView.frame != bounds {
            semanticGutterView.frame = bounds
        }
        if ownsTerminal, !terminal.geometrySuspended {
            let targetFrame = computedTerminalFrame(for: bounds)
            if targetFrame.width >= 60, targetFrame.height >= 36, terminal.frame != targetFrame {
                terminal.frame = targetFrame
            }
        }
        CATransaction.commit()
        if ownsTerminal {
            refreshSemanticCommandGutter()
        }
    }

    override func mouseDown(with event: NSEvent) {
        if terminal.superview !== self {
            attachTerminalPreservingFocus(terminal)
            if !terminal.geometrySuspended {
                let targetFrame = computedTerminalFrame(for: bounds)
                if targetFrame.width >= 60, targetFrame.height >= 36, terminal.frame != targetFrame {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    terminal.frame = targetFrame
                    CATransaction.commit()
                }
            }
            refreshSemanticCommandGutter()
            needsLayout = true
        }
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
