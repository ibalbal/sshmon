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

        let twoFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoFingerPan(_:)))
        twoFingerPan.minimumNumberOfTouches = 2
        twoFingerPan.maximumNumberOfTouches = 2
        twoFingerPan.delegate = self
        addGestureRecognizer(twoFingerPan)
        twoFingerPanGesture = twoFingerPan

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)
        pinchGesture = pinch

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.34
        longPress.delegate = self
        addGestureRecognizer(longPress)
    }

    // MARK: - UIGestureRecognizerDelegate (Decouples Horizontal Drags from TabView(.page))

    override open func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === twoFingerPanGesture {
            return viewportTransform.canPan
        }
        if gestureRecognizer === canvasPanGesture, let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let tf = viewportTransform
            if tf.canPanHorizontally {
                let translation = pan.translation(in: self)
                let velocity = pan.velocity(in: self)
                let isHorizontal = abs(translation.x) > abs(translation.y)
                    || (abs(translation.x) < 1.0 && abs(velocity.x) > abs(velocity.y))
                if isHorizontal && shouldAllowOuterHorizontalPaging(
                    translationX: Double(translation.x),
                    velocityX: Double(velocity.x)
                ) {
                    return false
                }
            }
            return true
        }
        return super.gestureRecognizerShouldBegin(gestureRecognizer)
    }

    public func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        (gestureRecognizer === twoFingerPanGesture && otherGestureRecognizer === pinchGesture)
            || (gestureRecognizer === pinchGesture && otherGestureRecognizer === twoFingerPanGesture)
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

        if isRemoteMouseReportingActive,
           let coords = presentedSnapshot?.mouseCoordinates(atViewPoint: TerminalPoint(x: Double(pt.x), y: Double(pt.y))) {
            eventReceiver?.hostView(
                self,
                didReceiveMouse: TerminalMouseEvent(
                    action: .press, button: .left, col: coords.col, row: coords.row,
                    pixelX: coords.pixelX, pixelY: coords.pixelY
                )
            )
            eventReceiver?.hostView(
                self,
                didReceiveMouse: TerminalMouseEvent(
                    action: .release, button: .left, col: coords.col, row: coords.row,
                    pixelX: coords.pixelX, pixelY: coords.pixelY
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

    // MARK: - Single-Finger & Dedicated Two-Finger Canvas Pan

    @objc private func handleCanvasPan(_ gesture: UIPanGestureRecognizer) {
        guard let phase = gesturePhase(from: gesture.state) else { return }
        let consumed = handleCanvasPanStep(
            translation: gesture.translation(in: self),
            velocity: gesture.velocity(in: self),
            location: gesture.location(in: self),
            phase: phase
        )
        if consumed { gesture.setTranslation(.zero, in: self) }
    }

    @discardableResult
    public func handleCanvasPanStep(
        translation: CGPoint,
        velocity: CGPoint,
        location pt: CGPoint,
        phase: MobileTerminalGesturePhase
    ) -> Bool {
        switch phase {
        case .began:
            stopKineticScroll()
            dismissEditMenu()
            clearPendingRevealAfterInput()
            canvasPanMode = .undecided
            alternateScreenPanResidualPoints = 0
            activeDragAnchorHit = nil
            isTouchGestureActive = true
            syncInteractiveGestureActiveState()
            return false

        case .changed:
            if canvasPanMode == .undecided {
                if hypot(translation.x, translation.y) < 4.0 { return false }
                let tf = viewportTransform
                if isRemoteMouseReportingActive
                    && interactionContext.isMouseButtonMotionEnabled
                    && interactionContext.isAlternateScreen
                    && abs(translation.x) > abs(translation.y) {
                    canvasPanMode = .tuiMouseDrag
                    let startPt = CGPoint(x: pt.x - translation.x, y: pt.y - translation.y)
                    emitMouseEvent(action: .press, at: startPt)
                } else if tf.canPanHorizontally && abs(translation.x) > abs(translation.y) {
                    canvasPanMode = .viewportPan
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
            case .viewportPan:
                _ = adjustViewportPanOffset(deltaX: Double(-translation.x), deltaY: Double(-translation.y))
                return true
            case .verticalScroll:
                let dy = translation.y
                let consumedY = adjustViewportPanOffset(deltaX: 0, deltaY: Double(-dy)).y
                let residualDy = dy + CGFloat(consumedY)
                if abs(residualDy) > 0.05 {
                    if interactionContext.isAlternateScreen {
                        handleAlternateScreenVerticalScroll(deltaPoints: residualDy, at: pt)
                    } else {
                        _ = scrollByPixelDelta(residualDy)
                    }
                }
                return true
            case .horizontalSelection:
                if let anchor = activeDragAnchorHit, let extent = hitTestPresentedSnapshot(at: pt) {
                    _ = submitAnchoredSelection(from: anchor, to: extent)
                }
                return false
            case .tuiMouseDrag:
                emitMouseEvent(action: .drag, at: pt)
                return false
            case .undecided:
                return false
            }

        case .ended:
            isTouchGestureActive = false
            switch canvasPanMode {
            case .viewportPan:
                if hypot(velocity.x, velocity.y) > 45.0 {
                    startKineticViewportPan(initialVelocityPointsPerSec: velocity)
                }
            case .verticalScroll:
                let vy = velocity.y
                let tf = viewportTransform
                let canContinuePanY = tf.canPanVertically
                    && ((vy > 0 && tf.panOffset.y > 0.5) || (vy < 0 && tf.panOffset.y < tf.maxPanOffset.y - 0.5))
                if canContinuePanY && abs(vy) > 45.0 {
                    startKineticViewportPan(initialVelocityPointsPerSec: CGPoint(x: 0, y: vy))
                } else if !interactionContext.isAlternateScreen && abs(vy) > 45.0 {
                    startKineticScroll(initialVelocityPointsPerSec: vy)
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
            return false

        case .cancelled:
            isTouchGestureActive = false
            if canvasPanMode == .tuiMouseDrag { emitMouseEvent(action: .release, at: pt) }
            canvasPanMode = .undecided
            activeDragAnchorHit = nil
            alternateScreenPanResidualPoints = 0
            syncInteractiveGestureActiveState()
            return false
        }
    }

    func handleAlternateScreenVerticalScroll(deltaPoints dy: CGFloat, at point: CGPoint) {
        guard interactionContext.isWritable, !interactionContext.isHistoryOnly else { return }
        let stepHeight = effectiveCellHeightPoints
        alternateScreenPanResidualPoints += dy
        let steps = Int(alternateScreenPanResidualPoints / stepHeight)
        guard steps != 0 else { return }
        alternateScreenPanResidualPoints -= CGFloat(steps) * stepHeight

        let count = min(8, abs(steps))
        if isRemoteMouseReportingActive {
            let action: TerminalMouseAction = steps > 0 ? .wheelUp : .wheelDown
            for _ in 0..<count { emitMouseEvent(action: action, button: .none, at: point) }
        } else {
            // Scroll-generated alternate-screen navigation must NOT trigger keyboard cursor reveal
            // or overwrite the user's horizontal browsing panOffset.
            let key: TerminalFunctionalKey = steps > 0 ? .up : .down
            for _ in 0..<count { emitKey(TerminalKeyEvent(key: .functional(key)), revealCursor: false) }
        }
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
        var vy: CGFloat = 0
        if point.y < edgeZone {
            vy = 280.0 * min(1.0, (edgeZone - point.y) / edgeZone)
        } else if point.y > bounds.height - edgeZone {
            vy = -280.0 * min(1.0, (point.y - (bounds.height - edgeZone)) / edgeZone)
        }
        var panVx: CGFloat = 0
        if viewportTransform.canPanHorizontally {
            if point.x < edgeZone {
                panVx = -280.0 * min(1.0, (edgeZone - point.x) / edgeZone)
            } else if point.x > bounds.width - edgeZone {
                panVx = 280.0 * min(1.0, (point.x - (bounds.width - edgeZone)) / edgeZone)
            }
        }
        let active = abs(vy) > 1.0 || abs(panVx) > 1.0
        updateSelectionEdgeAutoScroll(
            velocityPointsPerSec: vy,
            horizontalPanVelocityPointsPerSec: panVx,
            fingerPoint: active ? point : nil
        )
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
        guard isRemoteMouseReportingActive,
              let coords = presentedSnapshot?.mouseCoordinates(atViewPoint: TerminalPoint(x: Double(point.x), y: Double(point.y))) else {
            return
        }
        eventReceiver?.hostView(
            self,
            didReceiveMouse: TerminalMouseEvent(
                action: action, button: button, col: coords.col, row: coords.row,
                pixelX: coords.pixelX, pixelY: coords.pixelY
            )
        )
    }
}
#endif
