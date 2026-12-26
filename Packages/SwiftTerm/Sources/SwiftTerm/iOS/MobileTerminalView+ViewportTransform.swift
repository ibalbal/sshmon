#if os(iOS) || os(visionOS)
import CoreGraphics
import Foundation
import UIKit

// MARK: - iOS Viewport Transform, Multitouch Arbitration & Coherent Cursor Reveal

extension MobileTerminalView {
    /// True strictly when remote mouse reporting is enabled AND this session is writable
    /// (read-only observers and history archives always keep touch drags local).
    public var isRemoteMouseReportingActive: Bool {
        interactionContext.isMouseReportingEnabled
            && interactionContext.isWritable
            && !interactionContext.isHistoryOnly
    }

    public var minReadableFontPointSize: Double {
        get { _minReadableFontPointSize }
        set {
            let clamped = max(
                1.0,
                newValue.isFinite ? newValue : MobileTerminalViewportGeometry.defaultMinReadableFontPointSize
            )
            guard abs(_minReadableFontPointSize - clamped) > 1e-4 else { return }
            _minReadableFontPointSize = clamped
            notifyViewportTransformIfNeeded()
        }
    }

    public var manualViewportScale: Double? {
        lastAppliedTransform.manualViewportScale
    }

    /// Live uniform scale and 2D pan transform derived strictly from one coherent geometry
    /// generation (`lastAppliedLayout` + `lastAppliedTransform` + authoritative grid dimensions),
    /// never mixing a stale `presentedSnapshot` cell metric with a newer applied transform.
    public var viewportTransform: TerminalViewportTransform {
        let coherentLayout = lastAppliedLayout ?? presentedSnapshot?.layout
        let scale = max(1.0, coherentLayout?.scale ?? visibilityState.scale)
        let drawable: TerminalPixelSize = {
            if !lastAppliedTransform.drawableSize.isEmpty { return lastAppliedTransform.drawableSize }
            if let coherentLayout, !coherentLayout.drawableSize.isEmpty { return coherentLayout.drawableSize }
            return visibilityState.drawableSize
        }()
        guard !drawable.isEmpty else { return .identity }

        let metrics = coherentLayout?.cellMetrics ?? lastComputedCellMetrics
        let gridCols = max(1, interactionContext.authoritativeColumns ?? coherentLayout?.columns ?? 1)
        let gridRows = max(1, interactionContext.authoritativeRows ?? coherentLayout?.rows ?? 1)
        let insets = lastAppliedTransform.contentInsets
        let boundsRect = TerminalRect(
            x: 0,
            y: 0,
            width: Double(drawable.width) / scale,
            height: Double(drawable.height) / scale
        )
        let minScale = lastAppliedTransform.minViewportScale > 0
            ? lastAppliedTransform.minViewportScale
            : MobileTerminalViewportGeometry.minViewportScale(
                forFontPointSize: lastAppliedFontPointSize,
                minReadableFontPointSize: _minReadableFontPointSize
            )
        let normalizedManual = MobileTerminalViewportGeometry.normalizeManualViewportScale(
            lastAppliedTransform.manualViewportScale,
            fontPointSize: lastAppliedFontPointSize
        )
        return TerminalViewportTransform.compute(
            gridCols: gridCols,
            gridRows: gridRows,
            cellWidthPoints: metrics.widthPoints,
            cellHeightPoints: metrics.heightPoints,
            viewportBoundsPoints: boundsRect,
            contentInsets: insets,
            minViewportScale: minScale,
            manualViewportScale: normalizedManual,
            requestedPanOffset: lastAppliedTransform.panOffset,
            scalePolicy: lastAppliedTransform.viewportScalePolicy
        )
    }

    var shouldUseViewportScalePinch: Bool {
        guard !interactionContext.isHistoryOnly else { return false }
        let tf = viewportTransform
        return tf.isScaled || tf.canPan || manualViewportScale != nil || !interactionContext.isWritable
    }

    public func resetViewportZoom() {
        stopKineticScroll()
        clearPendingRevealAfterInput()
        eventReceiver?.hostViewDidRequestResetViewportZoom(self)
        notifyViewportTransformIfNeeded()
    }

    public func revealInsertionPointAfterAcceptedInput() {
        requestInsertionPointRevealForUserInput()
    }

    public func shouldAllowOuterHorizontalPaging(translationX: Double, velocityX: Double) -> Bool {
        MobileTerminalViewportGeometry.shouldAllowOuterHorizontalPaging(
            transform: viewportTransform,
            isTwoFingerPanning: isTwoFingerViewportPanActive,
            translationX: translationX,
            velocityX: velocityX
        )
    }

    /// Accumulates an incremental 2D viewport pan delta in view points, clamps to `[0, maxPanOffset]`,
    /// routes the target pan offset to the single presentation owner (`eventReceiver`), and returns
    /// the actually consumed `(dx, dy)` in pan-offset points.
    @discardableResult
    public func adjustViewportPanOffset(deltaX: Double, deltaY: Double) -> TerminalPoint {
        let tf = viewportTransform
        let current = tf.panOffset
        let safeDX = deltaX.isFinite ? deltaX : 0.0
        let safeDY = deltaY.isFinite ? deltaY : 0.0

        let targetX = tf.canPanHorizontally
            ? min(tf.maxPanOffset.x, max(0.0, current.x + safeDX))
            : current.x
        let targetY = tf.canPanVertically
            ? min(tf.maxPanOffset.y, max(0.0, current.y + safeDY))
            : current.y

        let consumed = TerminalPoint(x: targetX - current.x, y: targetY - current.y)
        guard abs(consumed.x) > 1e-4 || abs(consumed.y) > 1e-4 else { return .zero }

        let target = TerminalPoint(x: targetX, y: targetY)
        if let receiver = eventReceiver {
            receiver.hostView(self, didRequestViewportPan: target)
        } else {
            lastAppliedTransform.panOffset = target
        }
        notifyViewportTransformIfNeeded()
        layoutSelectionHandles()
        return consumed
    }

    /// Reveals the logical cursor immediately (coherent & idempotent across repeated calls, viewport
    /// shrinks, and font changes before the next Metal draw) and arms post-presentation reveal.
    func requestInsertionPointRevealForUserInput(expectsRemoteCursorMove: Bool = true) {
        guard interactionContext.isWritable, !interactionContext.isHistoryOnly else { return }
        revealBaselineAnchor = presentedSnapshot?.inputAnchor
        revealBaselineSceneRevision = presentedSnapshot?.sceneRevision
        pendingRevealAfterInput = true
        pendingRevealExpectsCursorMove = expectsRemoteCursorMove
        ensureInsertionPointVisible()
    }

    func clearPendingRevealAfterInput() {
        pendingRevealAfterInput = false
        pendingRevealExpectsCursorMove = false
        revealBaselineAnchor = nil
        revealBaselineSceneRevision = nil
    }

    /// Resolves the logical cursor against the CURRENT coherent layout (`lastAppliedLayout`),
    /// CURRENT effective clip rect, and CURRENT live `viewportTransform`, ensuring repeated calls
    /// and pre-presentation viewport/font changes never overshoot or read stale bounds.
    func ensureInsertionPointVisible() {
        guard let snapshot = presentedSnapshot else { return }
        let tf = viewportTransform
        guard tf.canPan else { return }
        let currentLayout = lastAppliedLayout ?? snapshot.layout
        let currentClipRect = currentLayout.effectiveClipRect(transformClip: lastAppliedTransform.clipRect)
        let gridCols = max(1, interactionContext.authoritativeColumns ?? currentLayout.columns)
        let gridRows = max(1, interactionContext.authoritativeRows ?? currentLayout.rows)
        let nextPan = MobileTerminalViewportGeometry.panOffsetToRevealLogicalInsertionPoint(
            in: snapshot,
            currentLayout: currentLayout,
            currentClipRect: currentClipRect,
            currentTransform: tf,
            gridCols: gridCols,
            gridRows: gridRows
        )
        let dx = nextPan.x - tf.panOffset.x
        let dy = nextPan.y - tf.panOffset.y
        if abs(dx) > 0.5 || abs(dy) > 0.5 {
            _ = adjustViewportPanOffset(deltaX: dx, deltaY: dy)
        }
    }

    func handlePresentedSnapshotDidUpdate() {
        if pendingRevealAfterInput, let snapshot = presentedSnapshot {
            let anchorMoved = MobileTerminalViewportGeometry.hasLogicalInsertionAnchorMoved(
                from: revealBaselineAnchor,
                to: snapshot.inputAnchor
            )
            let layoutCaughtUp = (lastAppliedLayout == nil)
                || (snapshot.layout.revision >= (lastAppliedLayout?.revision ?? 0))
            let sceneAdvanced = revealBaselineSceneRevision == nil
                || snapshot.sceneRevision != revealBaselineSceneRevision
            if anchorMoved || (layoutCaughtUp && sceneAdvanced) {
                ensureInsertionPointVisible()
                if anchorMoved || (!pendingRevealExpectsCursorMove && layoutCaughtUp) {
                    clearPendingRevealAfterInput()
                } else {
                    revealBaselineSceneRevision = snapshot.sceneRevision
                }
            }
        }
        layoutSelectionHandles()
        notifyViewportTransformIfNeeded()
    }

    func resetSessionScopedViewportTransform() {
        clearPendingRevealAfterInput()
        let hadOverride = lastAppliedTransform.manualViewportScale != nil || lastAppliedTransform.panOffset != .zero
        lastAppliedTransform.panOffset = .zero
        lastAppliedTransform.manualViewportScale = nil
        if hadOverride {
            eventReceiver?.hostViewDidRequestResetViewportZoom(self)
        }
    }

    func notifyViewportTransformIfNeeded() {
        let next = viewportTransform
        guard next != lastReportedViewportTransform else { return }
        lastReportedViewportTransform = next
        eventReceiver?.hostView(self, didChangeViewportTransform: next)
    }

    func notifyTwoFingerViewportPanActive(_ isActive: Bool) {
        guard isActive != isTwoFingerViewportPanReported else { return }
        isTwoFingerViewportPanReported = isActive
        eventReceiver?.hostView(self, didChangeTwoFingerViewportPanActive: isActive)
    }

    func syncInteractiveGestureActiveState() {
        let active = isTouchGestureActive
            || isPinchGestureActive
            || isTwoFingerViewportPanActive
            || abs(scrollVelocityPointsPerSec) > 1.0
            || hypot(viewportPanVelocityPointsPerSec.x, viewportPanVelocityPointsPerSec.y) > 1.0
            || abs(selectionEdgeAutoScrollVelocity) > 1.0
            || abs(selectionEdgeAutoPanVelocityX) > 1.0
        guard active != isInteractiveGestureReported else { return }
        isInteractiveGestureReported = active
        eventReceiver?.hostView(self, didChangeInteractiveGestureActive: active)
    }

    func resetTransientSelectionInteraction() {
        activeDragAnchorHit = nil
        draggingHandleFixedHit = nil
        draggingHandleIsStart = nil
        pinchAnchorHit = nil
        isViewportScalePinchActive = false
        canvasPanMode = .undecided
        isTouchGestureActive = false
        isPinchGestureActive = false
        isTwoFingerViewportPanActive = false
        multitouchOwner = .none
        hasForwardedPinchToBridge = false
        notifyTwoFingerViewportPanActive(false)
        dismissEditMenu()
        syncInteractiveGestureActiveState()
    }

    private func resetMultitouchOwnershipIfIdle() {
        if !isPinchGestureActive && !isTwoFingerViewportPanActive {
            multitouchOwner = .none
        }
    }

    // MARK: - Dedicated Two-Finger Pan & Pinch Zoom Handlers (Single Ownership, Zero Rebound)

    @objc func handleTwoFingerPan(_ gesture: UIPanGestureRecognizer) {
        guard let phase = gesturePhase(from: gesture.state) else { return }
        let livePinchScale: Double = {
            guard let pinch = pinchGesture,
                  pinch.state == .began || pinch.state == .changed else { return 1.0 }
            return Double(pinch.scale)
        }()
        let consumed = handleTwoFingerPanStep(
            translation: gesture.translation(in: self),
            velocity: gesture.velocity(in: self),
            pinchScale: livePinchScale,
            phase: phase
        )
        if consumed { gesture.setTranslation(.zero, in: self) }
    }

    @discardableResult
    public func handleTwoFingerPanStep(
        translation: CGPoint,
        velocity: CGPoint,
        pinchScale: Double,
        phase: MobileTerminalGesturePhase
    ) -> Bool {
        switch phase {
        case .began:
            stopKineticScroll()
            dismissEditMenu()
            clearPendingRevealAfterInput()
            isTwoFingerViewportPanActive = true
            if multitouchOwner == .none {
                multitouchOwner = .twoFingerPan
            }
            notifyTwoFingerViewportPanActive(true)
            syncInteractiveGestureActiveState()
            return false

        case .changed:
            if MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: pinchScale) {
                multitouchOwner = .pinch
                return true
            }
            if multitouchOwner == .pinch {
                return true
            }
            multitouchOwner = .twoFingerPan
            _ = adjustViewportPanOffset(deltaX: Double(-translation.x), deltaY: Double(-translation.y))
            return true

        case .ended:
            let suppressedByPinch = (multitouchOwner == .pinch)
                || MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: pinchScale)
            isTwoFingerViewportPanActive = false
            notifyTwoFingerViewportPanActive(false)
            resetMultitouchOwnershipIfIdle()
            if !suppressedByPinch && hypot(velocity.x, velocity.y) > 45.0 {
                startKineticViewportPan(initialVelocityPointsPerSec: velocity)
            }
            syncInteractiveGestureActiveState()
            return false

        case .cancelled:
            isTwoFingerViewportPanActive = false
            notifyTwoFingerViewportPanActive(false)
            resetMultitouchOwnershipIfIdle()
            syncInteractiveGestureActiveState()
            return false
        }
    }

    @objc func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        guard let phase = gesturePhase(from: gesture.state) else { return }
        handlePinchStep(scale: Double(gesture.scale), location: gesture.location(in: self), phase: phase)
    }

    public func handlePinchStep(scale: Double, location: CGPoint, phase: MobileTerminalGesturePhase) {
        dispatchPinch(scale: scale, location: location, phase: phase)
    }

    func dispatchPinch(scale: Double, location: CGPoint, phase: MobileTerminalGesturePhase) {
        let viewPoint = TerminalPoint(x: Double(location.x), y: Double(location.y))
        switch phase {
        case .began:
            stopKineticScroll()
            dismissEditMenu()
            clearPendingRevealAfterInput()
            isPinchGestureActive = true
            isViewportScalePinchActive = shouldUseViewportScalePinch
            hasForwardedPinchToBridge = false
            syncInteractiveGestureActiveState()
            if isViewportScalePinchActive {
                pinchAnchorHit = nil
                pinchFallbackAnchorPoint = viewPoint
            } else if let hit = hitTestPresentedSnapshot(at: location) {
                pinchAnchorHit = hit
                pinchFallbackAnchorPoint = centerPoint(of: hit.cellRect)
            } else {
                pinchAnchorHit = nil
                pinchFallbackAnchorPoint = viewPoint
            }
            if !isViewportScalePinchActive || !viewportTransform.canPan {
                multitouchOwner = .pinch
                hasForwardedPinchToBridge = true
                eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: pinchFallbackAnchorPoint, phase: .began)
            }

        case .changed:
            if multitouchOwner != .pinch {
                guard MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: scale) else {
                    if isViewportScalePinchActive {
                        pinchFallbackAnchorPoint = viewPoint
                    }
                    return
                }
                multitouchOwner = .pinch
            }
            if !hasForwardedPinchToBridge {
                hasForwardedPinchToBridge = true
                eventReceiver?.hostView(self, didChangePinchScale: 1.0, anchorPoint: pinchFallbackAnchorPoint, phase: .began)
            }
            let anchor = isViewportScalePinchActive ? viewPoint : resolveCurrentPinchAnchorPoint(fallbackLocation: location)
            eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: anchor, phase: .changed)

        case .ended, .cancelled:
            if hasForwardedPinchToBridge {
                let anchor = isViewportScalePinchActive ? viewPoint : resolveCurrentPinchAnchorPoint(fallbackLocation: location)
                eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: anchor, phase: phase)
            }
            hasForwardedPinchToBridge = false
            pinchAnchorHit = nil
            isViewportScalePinchActive = false
            isPinchGestureActive = false
            resetMultitouchOwnershipIfIdle()
            syncInteractiveGestureActiveState()
        }
    }

    func gesturePhase(from state: UIGestureRecognizer.State) -> MobileTerminalGesturePhase? {
        switch state {
        case .began: return .began
        case .changed: return .changed
        case .ended: return .ended
        case .cancelled, .failed: return .cancelled
        default: return nil
        }
    }

    private func resolveCurrentPinchAnchorPoint(fallbackLocation: CGPoint) -> TerminalPoint {
        if let anchorHit = pinchAnchorHit,
           let snapshot = presentedSnapshot,
           let liveLine = snapshot.line(forHistoryRow: anchorHit.historyRow) {
            let rect = liveLine.cellRectPoints(
                column: anchorHit.column, columnSpan: anchorHit.columnSpan, layout: snapshot.layout
            )
            return centerPoint(of: rect)
        }
        if pinchAnchorHit != nil { return pinchFallbackAnchorPoint }
        return TerminalPoint(x: Double(fallbackLocation.x), y: Double(fallbackLocation.y))
    }

    private func centerPoint(of rect: TerminalRect) -> TerminalPoint {
        TerminalPoint(x: rect.minX + rect.width * 0.5, y: rect.minY + rect.height * 0.5)
    }
}

final class WeakMobileViewBox: @unchecked Sendable {
    @MainActor weak var view: MobileTerminalView?
    @MainActor init(view: MobileTerminalView) { self.view = view }
}
#endif
