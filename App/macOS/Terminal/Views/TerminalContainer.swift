import AppKit
import QuartzCore
import SwiftTerm

/// Hosts an `SSHShellView` alongside `SemanticCommandGutterView` and maintains opaque solid canvas
/// padding. Render-thread handoff is owned exclusively by `MacTerminalSurfaceView`.
///
/// Target registration (`terminal`) is kept strictly separate from live ownership/mounting:
/// - `init(terminal:)` registers the desired target without mounting at zero bounds so a newly
///   created container never attaches a shell at a stale frame before layout.
/// - While offscreen (`window == nil`), this container holds a single geometry transition on its
///   mounted terminal (`offscreenHeldTerminal`) so repeated offscreen resizes and layouts update
///   frame geometry without emitting premature main-screen-scale configuration commits; the hold
///   releases in `viewWillMove(toWindow:)` (pre-order, before child `viewDidMoveToWindow()`) or
///   `willRemoveSubview(_:)` so the first live commit uses the target window's true backing scale.
/// - All mount/reclaim entry points (`setFrameSize`, `viewDidMoveToWindow`, `install`, `layout`,
///   and `mouseDown`) flow through one zero-flag `mountTargetIfReady()` owner that enforces
///   minimum mountable bounds, multi-window `shouldClaimTerminal(_:)` ownership, detach-before-
///   resize, frame-before-`addSubview`, responder preservation, and `geometrySuspended`.
final class TerminalContainer: NSView, FloatingDragExcluding {
    private static let horizontalInset: CGFloat = 12
    private static let compactHorizontalInset: CGFloat = 6
    private static let verticalInset: CGFloat = 4
    private static let minTerminalWidth: CGFloat = 60
    private static let minTerminalHeight: CGFloat = 36
    private static let disabledLayerActions: [String: any CAAction] = [
        "bounds": NSNull(),
        "position": NSNull(),
        "contents": NSNull(),
        "backgroundColor": NSNull(),
        "sublayers": NSNull(),
        "contentsScale": NSNull()
    ]

    private var terminal: SSHShellView
    private weak var offscreenHeldTerminal: SSHShellView?
    private let semanticGutterView = SemanticCommandGutterView(frame: .zero)
    private var lastSyncedBackgroundColor: CGColor?

    init(terminal: SSHShellView) {
        self.terminal = terminal
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layerContentsPlacement = .topLeft
        configureBackingLayer()
        semanticGutterView.terminal = terminal
        syncBackgroundColor()
    }

    required init?(coder: NSCoder) { nil }
    override var isOpaque: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    var visibleSemanticMarkers: [SemanticCommandGutterView.VisibleMarker] {
        semanticGutterView.visibleMarkers
    }

    private var hasMountableBounds: Bool {
        let candidate = computedTerminalFrame(for: bounds)
        return candidate.width >= Self.minTerminalWidth && candidate.height >= Self.minTerminalHeight
    }

    private func isExternallyGeometrySuspended(_ target: SSHShellView) -> Bool {
        let ownedHolds = (offscreenHeldTerminal === target) ? 1 : 0
        return target.geometryHolds > ownedHolds
    }

    private func acquireOffscreenGeometryHoldIfNeeded(for target: SSHShellView) {
        guard window == nil, target.superview === self else { return }
        if offscreenHeldTerminal === target { return }
        releaseOffscreenGeometryHold()
        target.beginGeometryTransition()
        offscreenHeldTerminal = target
    }

    private func releaseOffscreenGeometryHold() {
        guard let held = offscreenHeldTerminal else { return }
        offscreenHeldTerminal = nil
        held.endGeometryTransition()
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

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        mountTargetIfReady()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow != nil {
            releaseOffscreenGeometryHold()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureBackingLayer()
        syncBackgroundColor()
        if window == nil {
            acquireOffscreenGeometryHoldIfNeeded(for: terminal)
        }
        mountTargetIfReady()
        refreshSemanticCommandGutter()
    }

    override func willRemoveSubview(_ subview: NSView) {
        super.willRemoveSubview(subview)
        if subview === offscreenHeldTerminal {
            releaseOffscreenGeometryHold()
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        if terminal.superview === self {
            terminal.handleBackingPropertiesChanged()
        }
        refreshSemanticCommandGutter()
    }

    /// Registers `next` as this container's target terminal and mounts it when bounds and
    /// multi-window ownership permit. Never steals a terminal owned by another visible key window.
    func install(terminal next: SSHShellView) {
        let terminalChanged = (terminal !== next)
        let wasMounted = (next.superview === self)
        let priorFrame = next.frame
        if terminalChanged {
            if terminal.superview === self {
                terminal.removeFromSuperview()
            }
            terminal = next
            semanticGutterView.terminal = next
            syncBackgroundColor()
        }
        mountTargetIfReady()
        let isMountedNow = (terminal.superview === self)
        if terminalChanged || wasMounted != isMountedNow || terminal.frame != priorFrame {
            needsLayout = true
        }
    }

    func detachIfOwned() {
        if terminal.superview === self {
            terminal.removeFromSuperview()
        }
    }

    /// Single unified mount/reclaim owner for `setFrameSize`, `viewDidMoveToWindow`, `install`,
    /// `layout`, and `mouseDown`.
    private func mountTargetIfReady() {
        let target = terminal
        syncBackgroundColor()

        if target.superview === self {
            semanticGutterView.terminal = target
            if window == nil {
                acquireOffscreenGeometryHoldIfNeeded(for: target)
            }
            applyTerminalFrameIfAllowed(target)
            ensureSemanticGutterOrder(above: target)
            refreshSemanticCommandGutter()
            return
        }

        guard hasMountableBounds else { return }
        guard shouldClaimTerminal(target) else { return }

        let priorWindow = target.window
        let hadResponder = (priorWindow != nil) && (priorWindow?.firstResponder === target)

        semanticGutterView.terminal = target

        // Detach before checking remaining external geometry suspension and assigning the
        // destination frame so any prior offscreen container's `willRemoveSubview(_:)` releases
        // its hold first and the view never commits layout using an old window's backing scale.
        if target.superview != nil {
            target.removeFromSuperview()
        }
        let externallySuspended = isExternallyGeometrySuspended(target)
        let targetFrame = resolvedTargetTerminalFrame(for: target, externallySuspended: externallySuspended)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let targetFrame {
            target.beginGeometryTransition()
            target.frame = targetFrame
            target.endGeometryTransition()
        }
        addSubview(
            target,
            positioned: .below,
            relativeTo: semanticGutterView.superview === self ? semanticGutterView : nil
        )
        ensureSemanticGutterOrder(above: target)
        CATransaction.commit()

        if window == nil {
            acquireOffscreenGeometryHoldIfNeeded(for: target)
        }

        if hadResponder && target.isCanvasInteractive {
            if let currentWindow = window, currentWindow.isVisible {
                if currentWindow.firstResponder !== target {
                    _ = currentWindow.makeFirstResponder(target)
                }
            } else {
                target.requestFocusWhenAttached()
            }
        }
        refreshSemanticCommandGutter()
    }

    private func resolvedTargetTerminalFrame(
        for target: SSHShellView,
        externallySuspended: Bool
    ) -> CGRect? {
        guard !externallySuspended else { return nil }
        let candidate = computedTerminalFrame(for: bounds)
        guard candidate.width >= Self.minTerminalWidth,
              candidate.height >= Self.minTerminalHeight,
              target.frame != candidate else {
            return nil
        }
        return candidate
    }

    private func applyTerminalFrameIfAllowed(_ target: SSHShellView) {
        guard target.superview === self,
              let targetFrame = resolvedTargetTerminalFrame(
                  for: target,
                  externallySuspended: isExternallyGeometrySuspended(target)
              ) else {
            return
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        target.frame = targetFrame
        CATransaction.commit()
    }

    private func ensureSemanticGutterOrder(above target: SSHShellView) {
        if semanticGutterView.superview !== self {
            addSubview(semanticGutterView, positioned: .above, relativeTo: target)
        } else if subviews.last !== semanticGutterView {
            addSubview(semanticGutterView, positioned: .above, relativeTo: target)
        }
    }

    private func computedTerminalFrame(for containerBounds: CGRect) -> CGRect {
        let dx = containerBounds.width >= 224 ? Self.horizontalInset : Self.compactHorizontalInset
        let insetBounds = containerBounds.insetBy(dx: dx, dy: Self.verticalInset)
        return (insetBounds.width >= Self.minTerminalWidth && insetBounds.height >= Self.minTerminalHeight)
            ? insetBounds
            : containerBounds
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
        if semanticGutterView.frame != bounds {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            semanticGutterView.frame = bounds
            CATransaction.commit()
        }
        mountTargetIfReady()
    }

    override func mouseDown(with event: NSEvent) {
        if terminal.superview !== self {
            mountTargetIfReady()
            needsLayout = true
        }
        guard terminal.superview === self else { return }
        if terminal.isCanvasInteractive, window?.firstResponder !== terminal {
            _ = window?.makeFirstResponder(terminal)
        }
        terminal.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard terminal.superview === self else { return }
        terminal.rightMouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard terminal.superview === self else { return nil }
        return terminal.menu(for: event)
    }
}
