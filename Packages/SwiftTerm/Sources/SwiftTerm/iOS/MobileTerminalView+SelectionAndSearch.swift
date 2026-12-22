#if os(iOS) || os(visionOS)
import CoreGraphics
import UIKit

// MARK: - Gestures, TabView(.page) Decoupling, Anchored Selection & Pinch Zoom

extension MobileTerminalView: UIGestureRecognizerDelegate {
    func setupGestures() {
        // Zero artificial tap delay (interaction-motion.md §3): single tap never waits on double tap.
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        tap.delegate = self
        addGestureRecognizer(tap)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        doubleTap.delegate = self
        addGestureRecognizer(doubleTap)

        let tripleTap = UITapGestureRecognizer(target: self, action: #selector(handleTripleTap(_:)))
        tripleTap.numberOfTapsRequired = 3
        tripleTap.delegate = self
        addGestureRecognizer(tripleTap)

        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleCanvasPan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.delegate = self
        addGestureRecognizer(pan)
        canvasPanGesture = pan

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.34
        longPress.delegate = self
        addGestureRecognizer(longPress)
    }

    // MARK: - UIGestureRecognizerDelegate (Decouples Horizontal Drags from TabView(.page))

    override open func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === canvasPanGesture { return true }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        let ownsTerminalTouch = (gestureRecognizer.view === self)
            || (gestureRecognizer.view === startSelectionHandle)
            || (gestureRecognizer.view === endSelectionHandle)
        guard ownsTerminalTouch else { return false }
        if let otherView = otherGestureRecognizer.view,
           otherView !== self,
           isDescendant(of: otherView),
           otherGestureRecognizer is UIPanGestureRecognizer {
            return true
        }
        return false
    }

    // MARK: - Tap, Double-Tap Word, Triple-Tap Line

    @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
        stopKineticScroll()
        let pt = gesture.location(in: self)

        if presentedSnapshot?.selection != nil || activeDragAnchorHit != nil {
            activeDragAnchorHit = nil
            dismissEditMenu()
            eventReceiver?.hostView(self, didRequestSelection: .clear)
            return
        }

        if interactionContext.isMouseReportingEnabled,
           !interactionContext.isHistoryOnly,
           let hit = hitTestPresentedSnapshot(at: pt) {
            let (px, py) = physicalPixels(for: pt)
            let row = max(0, hit.viewportRow)
            eventReceiver?.hostView(
                self,
                didReceiveMouse: TerminalMouseEvent(
                    action: .press, button: .left, col: hit.column, row: row, pixelX: px, pixelY: py
                )
            )
            eventReceiver?.hostView(
                self,
                didReceiveMouse: TerminalMouseEvent(
                    action: .release, button: .left, col: hit.column, row: row, pixelX: px, pixelY: py
                )
            )
        }

        if !isFirstResponder && canBecomeFirstResponder {
            _ = becomeFirstResponder()
        }
    }

    @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
        stopKineticScroll()
        let pt = gesture.location(in: self)
        guard let hit = hitTestPresentedSnapshot(at: pt) else { return }
        eventReceiver?.hostView(self, didRequestSelection: .word(absoluteRow: hit.absoluteRow, column: hit.column))
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        presentEditMenu(near: pt)
    }

    @objc private func handleTripleTap(_ gesture: UITapGestureRecognizer) {
        stopKineticScroll()
        let pt = gesture.location(in: self)
        guard let hit = hitTestPresentedSnapshot(at: pt) else { return }
        eventReceiver?.hostView(self, didRequestSelection: .line(absoluteRow: hit.absoluteRow))
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        presentEditMenu(near: pt)
    }

    // MARK: - Single-Finger Canvas Pan (Mutually Exclusive Mode Per Gesture)

    @objc private func handleCanvasPan(_ gesture: UIPanGestureRecognizer) {
        let pt = gesture.location(in: self)
        switch gesture.state {
        case .began:
            stopKineticScroll()
            dismissEditMenu()
            canvasPanMode = .undecided
            alternateScreenPanResidualPoints = 0
            activeDragAnchorHit = nil
            isTouchGestureActive = true
            syncInteractiveGestureActiveState()

        case .changed:
            let translation = gesture.translation(in: self)
            if canvasPanMode == .undecided {
                if hypot(translation.x, translation.y) < 4.0 { return }
                if interactionContext.isMouseReportingEnabled
                    && interactionContext.isMouseButtonMotionEnabled
                    && interactionContext.isAlternateScreen
                    && !interactionContext.isHistoryOnly
                    && abs(translation.x) > abs(translation.y) {
                    canvasPanMode = .tuiMouseDrag
                    let startPt = CGPoint(x: pt.x - translation.x, y: pt.y - translation.y)
                    emitMouseEvent(action: .press, at: startPt)
                } else if abs(translation.y) >= abs(translation.x) * 0.85 {
                    canvasPanMode = .verticalScroll
                } else {
                    canvasPanMode = .horizontalSelection
                    let startPt = CGPoint(x: pt.x - translation.x, y: pt.y - translation.y)
                    if let anchor = hitTestPresentedSnapshot(at: startPt) {
                        activeDragAnchorHit = anchor
                        _ = submitAnchoredSelection(from: anchor, to: anchor)
                        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                    }
                }
            }

            switch canvasPanMode {
            case .verticalScroll:
                let dy = translation.y
                gesture.setTranslation(.zero, in: self)
                if interactionContext.isAlternateScreen {
                    handleAlternateScreenVerticalScroll(deltaPoints: dy, at: pt)
                } else {
                    _ = scrollByPixelDelta(dy)
                }
            case .horizontalSelection:
                if let anchor = activeDragAnchorHit, let extent = hitTestPresentedSnapshot(at: pt) {
                    _ = submitAnchoredSelection(from: anchor, to: extent)
                }
            case .tuiMouseDrag:
                emitMouseEvent(action: .drag, at: pt)
            case .undecided:
                break
            }

        case .ended:
            isTouchGestureActive = false
            switch canvasPanMode {
            case .verticalScroll:
                if !interactionContext.isAlternateScreen {
                    let vy = gesture.velocity(in: self).y
                    if abs(vy) > 45.0 { startKineticScroll(initialVelocityPointsPerSec: vy) }
                }
            case .horizontalSelection:
                layoutSelectionHandles()
                if presentedSnapshot?.selection != nil { presentEditMenuForSelection() }
            case .tuiMouseDrag:
                emitMouseEvent(action: .release, at: pt)
            case .undecided:
                break
            }
            canvasPanMode = .undecided
            activeDragAnchorHit = nil
            alternateScreenPanResidualPoints = 0
            syncInteractiveGestureActiveState()

        default:
            isTouchGestureActive = false
            if canvasPanMode == .tuiMouseDrag { emitMouseEvent(action: .release, at: pt) }
            canvasPanMode = .undecided
            activeDragAnchorHit = nil
            alternateScreenPanResidualPoints = 0
            syncInteractiveGestureActiveState()
        }
    }

    func handleAlternateScreenVerticalScroll(deltaPoints dy: CGFloat, at point: CGPoint) {
        guard !interactionContext.isHistoryOnly else { return }
        let stepHeight = effectiveCellHeightPoints
        alternateScreenPanResidualPoints += dy
        let steps = Int(alternateScreenPanResidualPoints / stepHeight)
        guard steps != 0 else { return }
        alternateScreenPanResidualPoints -= CGFloat(steps) * stepHeight

        let count = min(8, abs(steps))
        if interactionContext.isMouseReportingEnabled {
            let action: TerminalMouseAction = steps > 0 ? .wheelUp : .wheelDown
            for _ in 0..<count { emitMouseEvent(action: action, button: .none, at: point) }
        } else {
            let key: TerminalFunctionalKey = steps > 0 ? .up : .down
            for _ in 0..<count { emitKey(TerminalKeyEvent(key: .functional(key))) }
        }
    }

    // MARK: - Two-Finger Pinch Zoom (Anchored to Character Under Gesture, Zero Rebound)

    @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
        let phase: MobileTerminalGesturePhase
        switch gesture.state {
        case .began: phase = .began
        case .changed: phase = .changed
        case .ended: phase = .ended
        case .cancelled, .failed: phase = .cancelled
        default: return
        }
        dispatchPinch(scale: Double(gesture.scale), location: gesture.location(in: self), phase: phase)
    }

    func dispatchPinch(scale: Double, location: CGPoint, phase: MobileTerminalGesturePhase) {
        switch phase {
        case .began:
            stopKineticScroll()
            dismissEditMenu()
            isTouchGestureActive = true
            syncInteractiveGestureActiveState()
            if let hit = hitTestPresentedSnapshot(at: location) {
                pinchAnchorHit = hit
                pinchFallbackAnchorPoint = centerPoint(of: hit.cellRect)
            } else {
                pinchAnchorHit = nil
                pinchFallbackAnchorPoint = TerminalPoint(x: Double(location.x), y: Double(location.y))
            }
            eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: pinchFallbackAnchorPoint, phase: .began)

        case .changed:
            let anchor = resolveCurrentPinchAnchorPoint(fallbackLocation: location)
            eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: anchor, phase: .changed)

        case .ended, .cancelled:
            let anchor = resolveCurrentPinchAnchorPoint(fallbackLocation: location)
            eventReceiver?.hostView(self, didChangePinchScale: scale, anchorPoint: anchor, phase: phase)
            pinchAnchorHit = nil
            isTouchGestureActive = false
            syncInteractiveGestureActiveState()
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

    // MARK: - Long-Press Selection & Anchored Submission

    @objc private func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        let pt = gesture.location(in: self)
        switch gesture.state {
        case .began:
            stopKineticScroll()
            dismissEditMenu()
            isTouchGestureActive = true
            syncInteractiveGestureActiveState()
            guard let hit = hitTestPresentedSnapshot(at: pt) else { return }
            activeDragAnchorHit = hit
            eventReceiver?.hostView(self, didRequestSelection: .word(absoluteRow: hit.absoluteRow, column: hit.column))
            UIImpactFeedbackGenerator(style: .light).impactOccurred()

        case .changed:
            guard let anchor = activeDragAnchorHit else { return }
            if let extent = hitTestPresentedSnapshot(at: pt) {
                _ = submitAnchoredSelection(from: anchor, to: extent)
            }
            updateEdgeAutoScrollForFinger(at: pt)

        case .ended, .cancelled, .failed:
            updateSelectionEdgeAutoScroll(velocityPointsPerSec: 0, fingerPoint: nil)
            activeDragAnchorHit = nil
            isTouchGestureActive = false
            syncInteractiveGestureActiveState()
            layoutSelectionHandles()
            if presentedSnapshot?.selection != nil { presentEditMenuForSelection() }

        default:
            break
        }
    }

    func updateEdgeAutoScrollForFinger(at point: CGPoint) {
        let edgeZone: CGFloat = 34.0
        if point.y < edgeZone {
            let ratio = min(1.0, (edgeZone - point.y) / edgeZone)
            updateSelectionEdgeAutoScroll(velocityPointsPerSec: 280.0 * ratio, fingerPoint: point)
        } else if point.y > bounds.height - edgeZone {
            let ratio = min(1.0, (point.y - (bounds.height - edgeZone)) / edgeZone)
            updateSelectionEdgeAutoScroll(velocityPointsPerSec: -280.0 * ratio, fingerPoint: point)
        } else {
            updateSelectionEdgeAutoScroll(velocityPointsPerSec: 0, fingerPoint: nil)
        }
    }

    func extendSelectionAtCurrentAutoScrollPosition() {
        guard let fingerPt = lastEdgeAutoScrollPoint,
              let extent = hitTestPresentedSnapshot(at: fingerPt) else { return }
        if let fixed = draggingHandleFixedHit {
            _ = submitAnchoredSelection(from: fixed, to: extent)
        } else if let anchor = activeDragAnchorHit {
            _ = submitAnchoredSelection(from: anchor, to: extent)
        }
    }

    @discardableResult
    func submitAnchoredSelection(
        from anchor: TerminalHitTestResult,
        to extent: TerminalHitTestResult
    ) -> TerminalAnchoredSelectionOutcome {
        guard let snapshot = presentedSnapshot else { return .rejectedBufferChanged }
        let request = snapshot.makeAnchoredSelectionRequest(from: anchor, to: extent)
        let outcome = eventReceiver?.hostView(self, didRequestAnchoredSelection: request) ?? .rejectedBufferChanged
        switch outcome {
        case .applied:
            layoutSelectionHandles()
        case .rejectedTrimmed, .rejectedBufferChanged:
            // §13.2: never clamp trimmed or stale anchors to row 0; cancel drag cleanly.
            activeDragAnchorHit = nil
            draggingHandleFixedHit = nil
            draggingHandleIsStart = nil
            updateSelectionEdgeAutoScroll(velocityPointsPerSec: 0, fingerPoint: nil)
            startSelectionHandle.isHidden = true
            endSelectionHandle.isHidden = true
            dismissEditMenu()
            eventReceiver?.hostView(self, didRequestSelection: .clear)
        }
        return outcome
    }

    // MARK: - Snapshot Hit-Test & Mouse Coordinates

    func hitTestPresentedSnapshot(at point: CGPoint) -> TerminalHitTestResult? {
        presentedSnapshot?.hitTest(point: TerminalPoint(x: Double(point.x), y: Double(point.y)))
    }

    private func emitMouseEvent(
        action: TerminalMouseAction,
        button: TerminalMouseButton = .left,
        at point: CGPoint
    ) {
        guard let hit = hitTestPresentedSnapshot(at: point) else { return }
        let (px, py) = physicalPixels(for: point)
        eventReceiver?.hostView(
            self,
            didReceiveMouse: TerminalMouseEvent(
                action: action, button: button, col: hit.column, row: max(0, hit.viewportRow),
                pixelX: px, pixelY: py
            )
        )
    }

    private func physicalPixels(for point: CGPoint) -> (Int, Int) {
        let scale = presentedSnapshot?.layout.scale ?? visibilityState.scale
        return (
            max(0, Int((Double(point.x) * scale).rounded())),
            max(0, Int((Double(point.y) * scale).rounded()))
        )
    }
}
#endif
