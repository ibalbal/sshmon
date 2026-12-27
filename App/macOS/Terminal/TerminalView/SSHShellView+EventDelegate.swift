import AppKit
import Foundation
import QuartzCore
import SSHMonCore
import SwiftTerm

/// Host-side surface contract composed by `SSHShellView` (`05C-C`) and fulfilled by
/// `MacTerminalSurfaceView` (`05C-A`, adopted via conformance in `05C-D`) or test doubles.
@MainActor
protocol MacTerminalSurfaceHosting: MacTerminalPresentationSink {
    var hostedSurfaceView: NSView? { get }
    var hostedRenderSurface: TerminalRenderSurface? { get }
    var isSurfaceBound: Bool { get }
    var latestPresentedSnapshot: TerminalPresentedSnapshot? { get }
    var reservedTopInsetPoints: Double { get }
    var eventDelegate: (any MacTerminalViewEventDelegate)? { get set }

    func bind(source: TerminalRenderSource, clearColor: TerminalLinearColor)
    func unbind()
    func setFindBarVisible(_ visible: Bool)
    func captureOffscreen(
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void
    )
}

extension MacTerminalSurfaceHosting {
    var isSurfaceBound: Bool {
        hostedRenderSurface.map { $0.currentBindingIdentity != .unbound } ?? false
    }

    var reservedTopInsetPoints: Double { 0 }

    func captureOffscreen(
        completion: @escaping @Sendable (Result<TerminalOffscreenCaptureResult?, Error>) -> Void
    ) {
        completion(.success(nil))
    }
}

extension SSHShellView {
    // MARK: - Session & Surface Binding

    func bind(
        driver: any MacTerminalSessionDriver,
        surfaceHost: (any MacTerminalSurfaceHosting)? = nil,
        clearColor: TerminalLinearColor? = nil
    ) {
        clearTransientInteractionStateForRebind()
        self.driver = driver
        if let surfaceHost {
            installSurfaceHost(surfaceHost)
        }
        let resolvedClear = clearColor ?? SSHTerminalAppearance.presentationBuilder.clearColor(for: appearanceInput)
        self.surfaceHost?.bind(source: driver.renderSource, clearColor: resolvedClear)
        recomputeLayoutAndCommitIfNeeded(force: true)
    }

    func attachSurfaceHost(
        _ surfaceHost: any MacTerminalSurfaceHosting,
        clearColor: TerminalLinearColor? = nil
    ) {
        installSurfaceHost(surfaceHost)
        if let driver {
            let resolvedClear = clearColor ?? SSHTerminalAppearance.presentationBuilder.clearColor(for: appearanceInput)
            surfaceHost.bind(source: driver.renderSource, clearColor: resolvedClear)
        }
        recomputeLayoutAndCommitIfNeeded(force: true)
    }

    func unbind() {
        clearTransientInteractionStateForRebind()
        surfaceHost?.unbind()
        driver = nil
        lastReportedFocusState = nil
    }

    /// Unbinds ONLY the rendering `TerminalRenderSurface` while preserving the live `driver`
    /// when a hosting window closes and the session remains running in background (`P2-05C.plan.md` §2.2(4)).
    func unbindSurface() {
        clearTransientInteractionStateForRebind()
        surfaceHost?.unbind()
        lastReportedFocusState = nil
    }

    /// Re-binds the rendering `TerminalRenderSurface` to the live `driver` when re-presented in a window.
    /// Offscreen rebinds (`window == nil`) attach the surface immediately and defer the single layout/config
    /// commit to `handleViewDidMoveToWindow()` so the commit always uses the target window's backing scale.
    func rebindSurfaceIfNeeded() {
        guard rebindSurfaceBindingIfNeeded(), window != nil, !geometrySuspended else { return }
        recomputeLayoutAndCommitIfNeeded(force: true)
    }

    @discardableResult
    func rebindSurfaceBindingIfNeeded() -> Bool {
        guard let driver, let surfaceHost, !surfaceHost.isSurfaceBound else { return false }
        let resolvedClear = SSHTerminalAppearance.presentationBuilder.clearColor(for: appearanceInput)
        surfaceHost.bind(source: driver.renderSource, clearColor: resolvedClear)
        return true
    }

    private func installSurfaceHost(_ nextHost: any MacTerminalSurfaceHosting) {
        if let previousView = surfaceHost?.hostedSurfaceView,
           previousView !== nextHost.hostedSurfaceView,
           previousView.superview === self {
            previousView.removeFromSuperview()
        }
        if let previousSurface = surfaceHost as? MacTerminalSurfaceView,
           previousSurface !== (nextHost as? MacTerminalSurfaceView) {
            previousSurface.defersLayoutToHost = false
        }
        surfaceHost?.eventDelegate = nil
        surfaceHost = nextHost
        lastComputedLayoutKey = nil
        lastAppliedFontDescription = nil
        if let nextSurface = nextHost as? MacTerminalSurfaceView {
            nextSurface.defersLayoutToHost = true
        }
        nextHost.eventDelegate = self
        nextHost.updateInteraction(.focus(window?.isKeyWindow == true && ownsInputResponder, at: .now))
        if let hostedView = nextHost.hostedSurfaceView, hostedView.superview !== self {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hostedView.frame = bounds
            hostedView.autoresizingMask = [.width, .height]
            addSubview(hostedView, positioned: .below, relativeTo: liveResizeHUDView)
            CATransaction.commit()
        }
    }

    private func clearTransientInteractionStateForRebind() {
        orderedInputTailToken &+= 1
        pendingOrderedInputTail = nil
        keyPressRoutes.removeAll()
        clearIMEComposition()
        cancelMomentumScrolling()
        clearLocalSelectionAnchors()
        dragAnchorHit = nil
        dragAnchorBindingGeneration = 0
        isSelectionDragging = false
        activeRemoteMouseButton = nil
        hoveredLink = nil
        cachedSemanticSnapshot = nil
        cachedSemanticRevision = 0
        currentSearchQuery = nil
        currentSearchSummary = nil
        searchGenerationCeiling = 0
        subrowOffset = 0
        scrollAccumulator.reset()
        surfaceHost?.updateSubrowOffset(0)
        surfaceHost?.updateInteraction(.hoveredLink(nil, modifierActive: false))
    }

    // MARK: - Coordinate Conversion (Top-Down Snapshot <-> AppKit NSView)

    func topDownPoint(fromViewPoint point: NSPoint) -> TerminalPoint {
        let y = isFlipped ? point.y : (bounds.height - point.y)
        return TerminalPoint(x: Double(point.x), y: Double(y))
    }

    func viewRect(fromTopDown rect: TerminalRect) -> NSRect {
        let y = isFlipped ? rect.minY : (bounds.height - rect.maxY)
        return NSRect(x: rect.minX, y: y, width: rect.width, height: rect.height)
    }

    func hitTestSnapshot(atViewPoint point: NSPoint) -> TerminalHitTestResult? {
        latestPresentedSnapshot?.hitTest(point: topDownPoint(fromViewPoint: point))
    }

    // MARK: - Appearance Application (Grouped Revisions, Zero Live Terminal)

    func applyAppearanceInput(_ input: MacTerminalAppearanceInput, forceLayout: Bool = false) {
        let layoutChanged = forceLayout
            || input.fontFamily != appearanceInput.fontFamily
            || input.effectiveFontSize != appearanceInput.effectiveFontSize
            || input.lineHeightMultiplier != appearanceInput.lineHeightMultiplier
            || input.ligaturesEnabled != appearanceInput.ligaturesEnabled
        let appearanceChangedFlag = input.themeIDLight != appearanceInput.themeIDLight
            || input.themeIDDark != appearanceInput.themeIDDark
            || input.isDarkAppearance != appearanceInput.isDarkAppearance
            || input.accessibility != appearanceInput.accessibility
        let engineOnlyChanged = input.scrollbackLines != appearanceInput.scrollbackLines
            || input.cursorStyle != appearanceInput.cursorStyle
            || input.osc52Policy != appearanceInput.osc52Policy

        appearanceInput = input
        let desiredAppearanceName: NSAppearance.Name = appliedPaletteIsDark ? .darkAqua : .aqua
        if appearance?.name != desiredAppearanceName {
            appearance = NSAppearance(named: desiredAppearanceName)
        }
        layer?.backgroundColor = canvasBackgroundColor.cgColor
        (superview as? TerminalContainer)?.syncBackgroundColor()

        if appearanceChangedFlag {
            appearanceRevision &+= 1
            let presentation = SSHTerminalAppearance.presentationBuilder.appearancePresentation(
                revision: appearanceRevision,
                input: input
            )
            surfaceHost?.updateDisplayAppearance(presentation, accessibility: input.accessibility)
        }
        if layoutChanged {
            recomputeLayoutAndCommitIfNeeded(force: true)
        } else if appearanceChangedFlag || engineOnlyChanged {
            commitCurrentEngineConfiguration()
        }
    }
}

extension SSHShellView: MacTerminalViewEventDelegate {
    // MARK: - MacTerminalViewEventDelegate (Events from SwiftTerm Surface / FindBar)

    func terminalView(_ view: NSView, didEmitInput input: MacTerminalViewInput) {
        guard let driver else { return }
        switch input {
        case .key(let event):
            emitKeyInput(event, from: nil)
        case .mouse(let event):
            driver.send(.mouse(event))
        case .focus(let focused):
            driver.send(.focus(focused))
        case .text(let text):
            emitCommittedTextInput(text)
        case .paste(let text):
            enqueuePaste(text, mode: .interactive)
        case .bytes(let data):
            guard !data.isEmpty else { return }
            dispatchInteractiveInput(.bytes(data), recordActivity: true)
        }
    }

    func terminalView(_ view: NSView, didRequestSelection action: MacTerminalSelectionAction) {
        guard let driver else { return }
        switch action {
        case .clear:
            selectNone()
        case .anchored(let request):
            if case .applied = driver.select(request) {
                selectionDidChange?(true)
            } else {
                selectNone()
            }
        case .word(let row, let col):
            guard let snapshot = latestPresentedSnapshot,
                  let line = snapshot.line(forAbsoluteRow: row) else {
                selectNone()
                return
            }
            _ = applySnapshotWordSelection(atAbsoluteRow: row, column: col, line: line, in: snapshot)
        case .line(let row):
            guard let snapshot = latestPresentedSnapshot,
                  let line = snapshot.line(forAbsoluteRow: row) else {
                selectNone()
                return
            }
            _ = applySnapshotLineSelection(line: line, in: snapshot)
        case .all:
            clearLocalSelectionAnchors()
            driver.select(.all)
            selectionDidChange?(true)
        }
    }

    func terminalView(_ view: NSView, didRequestScroll request: TerminalScrollRequest) {
        cancelMomentumScrolling()
        driver?.scroll(request)
        notifyViewport()
    }

    func terminalView(_ view: NSView, didRequestSearch query: TerminalSearchQuery?) {
        Task { @MainActor [weak self] in
            _ = await self?.performSearch(query)
        }
    }

    func terminalView(_ view: NSView, didRequestMoveSearch step: TerminalSearchStep, generation: UInt64) {
        let direction = TerminalSearchDirection(step)
        Task { @MainActor [weak self] in
            _ = await self?.navigateSearch(direction, explicitGeneration: generation)
        }
    }

    func terminalView(_ view: NSView, didUpdateIMEComposition composition: TerminalIMEComposition?) {
        surfaceHost?.updateIMEComposition(composition)
    }

    func terminalView(_ view: NSView, didChangeReservedTopInset topInset: Double) {
        guard !geometrySuspended else { return }
        recomputeLayoutAndCommitIfNeeded(force: false)
        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
    }

    func terminalView(_ view: NSView, didChangeLayout layout: TerminalLayoutSnapshot) {
        guard !geometrySuspended else { return }
        let geometryChanged = layout.drawableSize != currentLayout.drawableSize
            || abs(layout.scale - currentLayout.scale) > 1e-4
            || layout.cellMetrics != currentLayout.cellMetrics
            || layout.columns != currentLayout.columns
            || layout.rows != currentLayout.rows
            || layout.contentInsets != currentLayout.contentInsets
        guard geometryChanged else { return }
        let gridChanged = layout.columns != currentLayout.columns || layout.rows != currentLayout.rows
        lastComputedLayoutKey = nil
        lastAppliedFontDescription = nil
        currentLayout = layout
        commitCurrentEngineConfiguration()
        if gridChanged {
            notifyViewport()
        }
        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
    }
}
