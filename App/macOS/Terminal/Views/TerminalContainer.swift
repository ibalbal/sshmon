import AppKit
import QuartzCore
import SwiftTerm

/// Hosts an `SSHShellView` alongside `SemanticCommandGutterView`, maintains opaque solid canvas
/// padding, and coordinates per-window `TerminalWindowRenderThread` attachment & cross-window
/// `movePane` handoff via `NSWindow.macWindowRenderThreadProvider`.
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
    private weak var attachedRenderThread: TerminalWindowRenderThread?
    private var attachedSurfaceID: UInt64?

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

    var visibleSemanticMarkers: [SemanticCommandGutterView.VisibleMarker] {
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
        let nextColor = terminal.canvasBackgroundColor.cgColor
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

    func syncWindowRenderThreadBinding() {
        if terminal.surfaceHost?.managesOwnRenderThreadHandoff == true {
            if let prevThread = attachedRenderThread, let prevID = attachedSurfaceID {
                prevThread.detachPaneAsync(surfaceID: prevID)
                attachedRenderThread = nil
                attachedSurfaceID = nil
            }
            return
        }
        let nextProvider = window?.macWindowRenderThreadProvider
        let nextThread = nextProvider?.windowRenderThread
        let surface = terminal.surfaceHost?.hostedRenderSurface
        let metalLayer = terminal.surfaceHost?.hostedSurfaceView?.layer as? CAMetalLayer

        if let surface, let metalLayer, let nextThread {
            if let prevThread = attachedRenderThread, prevThread !== nextThread {
                if let prevID = attachedSurfaceID, prevID != surface.surfaceID {
                    prevThread.detachPaneAsync(surfaceID: prevID)
                    nextThread.attachPane(surface: surface, layer: metalLayer)
                } else {
                    TerminalWindowRenderThread.movePane(
                        surface: surface,
                        from: prevThread,
                        to: nextThread,
                        layer: metalLayer
                    )
                }
                attachedRenderThread = nextThread
                attachedSurfaceID = surface.surfaceID
                nextProvider?.refreshDisplayCadence(for: terminal)
                return
            }

            if attachedRenderThread === nextThread && attachedSurfaceID == surface.surfaceID {
                return
            }

            if let prevThread = attachedRenderThread, let prevID = attachedSurfaceID {
                prevThread.detachPaneAsync(surfaceID: prevID)
            }
            nextThread.attachPane(surface: surface, layer: metalLayer)
            attachedRenderThread = nextThread
            attachedSurfaceID = surface.surfaceID
            nextProvider?.refreshDisplayCadence(for: terminal)
            return
        }

        if let prevThread = attachedRenderThread, let prevID = attachedSurfaceID {
            prevThread.detachPaneAsync(surfaceID: prevID)
            attachedRenderThread = nil
            attachedSurfaceID = nil
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureBackingLayer()
        syncBackgroundColor()
        syncWindowRenderThreadBinding()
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
            syncWindowRenderThreadBinding()
            refreshSemanticCommandGutter()
            return
        }
        if terminal === next && !shouldClaimTerminal(next) {
            syncBackgroundColor()
            return
        }
        let previous = terminal
        if previous !== next {
            if let prevThread = attachedRenderThread, let prevID = attachedSurfaceID {
                prevThread.detachPaneAsync(surfaceID: prevID)
                attachedRenderThread = nil
                attachedSurfaceID = nil
            }
            if previous.superview === self {
                previous.removeFromSuperview()
            }
        }
        terminal = next
        semanticGutterView.terminal = next
        syncBackgroundColor()
        attachTerminalPreservingFocus(next)
        addSubview(semanticGutterView, positioned: .above, relativeTo: next)
        if !next.geometrySuspended {
            let targetFrame = computedTerminalFrame(for: bounds)
            if targetFrame.width >= 60, targetFrame.height >= 36, next.frame != targetFrame {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                next.frame = targetFrame
                CATransaction.commit()
            }
        }
        syncWindowRenderThreadBinding()
        refreshSemanticCommandGutter()
        needsLayout = true
    }

    func detachIfOwned() {
        if let prevThread = attachedRenderThread, let prevID = attachedSurfaceID {
            prevThread.detachPaneAsync(surfaceID: prevID)
            attachedRenderThread = nil
            attachedSurfaceID = nil
        }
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
            syncWindowRenderThreadBinding()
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
            syncWindowRenderThreadBinding()
            refreshSemanticCommandGutter()
            needsLayout = true
        }
        if window?.firstResponder !== terminal {
            _ = window?.makeFirstResponder(terminal)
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
