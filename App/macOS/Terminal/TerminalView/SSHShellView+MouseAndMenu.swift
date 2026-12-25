import AppKit
import Foundation
import SSHMonCore
import SwiftTerm

extension SSHShellView {
    // MARK: - Mouse Reporting, Snapshot-Anchored Selection & Scroll Wheel

    var isRemoteMouseReportingActive: Bool {
        allowMouseReporting && acceptsShellInput && (driver?.state.modes.mouseReportingEnabled ?? false)
    }

    func shouldForwardRightClickToRemote(with event: NSEvent) -> Bool {
        allowRightClickMouseReporting
            && isAlternateScreen
            && isRemoteMouseReportingActive
            && !event.modifierFlags.contains(.shift)
            && !event.modifierFlags.contains(.option)
    }

    func handleScrollWheel(with event: NSEvent) {
        let isDiscreteWheel = event.phase.isEmpty && event.momentumPhase.isEmpty
        let isTrackpadBegin = event.phase == .began || event.phase == .mayBegin
        let isMomentum = !event.momentumPhase.isEmpty
        let momentumEnded = event.momentumPhase == .ended || event.momentumPhase == .cancelled
        let interactionEnded = isDiscreteWheel || event.phase == .ended || event.phase == .cancelled || momentumEnded
        let shouldClearOwnership = momentumEnded || event.phase == .cancelled || isDiscreteWheel

        // Clear gesture ownership and fractional wheel accumulator on every fresh gesture start,
        // BEFORE zero-delta deferral so remainder from a previous gesture can never leak across gestures (P1 #3).
        if isTrackpadBegin || isDiscreteWheel {
            momentumSuppressedUntilNextTrackpadBegin = false
            activeScrollGestureDestination = nil
            scrollAccumulator.reset()
        }

        defer {
            if shouldClearOwnership {
                activeScrollGestureDestination = nil
            }
        }

        if isMomentum && momentumSuppressedUntilNextTrackpadBegin {
            if interactionEnded {
                surfaceHost?.updateInteraction(.interactiveGesture(false))
            }
            return
        }

        // Resolve directional ownership on the first meaningful movement so zero-delta `.began`
        // does not prematurely lock horizontal trackpad drags into remote mouse reporting (P1 #5).
        if activeScrollGestureDestination == nil {
            if !isRemoteMouseReportingActive || event.modifierFlags.contains(.option) {
                activeScrollGestureDestination = .localPanOrScroll
            } else {
                let absX = abs(event.scrollingDeltaX)
                let absY = abs(event.scrollingDeltaY)
                if absX <= 1e-4 && absY <= 1e-4 {
                    if interactionEnded {
                        surfaceHost?.updateInteraction(.interactiveGesture(false))
                    }
                    return
                }
                // Coordinator ruling #2: horizontal-dominant scroll stays local independent of overflow.
                activeScrollGestureDestination = (absX > absY) ? .localHorizontalPan : .remoteMouse
            }
        }

        // Re-check live authorization at the remote dispatch boundary so mid-gesture demotion
        // immediately revokes remote wheel ownership and routes remaining motion locally (P1 #4).
        var destination = activeScrollGestureDestination ?? .localPanOrScroll
        if destination == .remoteMouse && !isRemoteMouseReportingActive {
            destination = .localPanOrScroll
            activeScrollGestureDestination = .localPanOrScroll
            activeRemoteMouseButton = nil
        }

        if destination == .remoteMouse {
            let lines = scrollAccumulator.consume(
                delta: event.scrollingDeltaY,
                precise: event.hasPreciseScrollingDeltas,
                rowHeight: Double(rowHeight),
                began: event.phase == .began
            )
            emitRemoteMouseWheel(lines: lines, with: event)
            return
        }

        let cellW = max(6.0, currentLayout.cellMetrics.widthPoints)
        let rowH = Double(rowHeight)
        let deltaPtX = event.hasPreciseScrollingDeltas ? Double(event.scrollingDeltaX) : Double(event.scrollingDeltaX) * cellW
        let deltaPtY = event.hasPreciseScrollingDeltas ? Double(event.scrollingDeltaY) : Double(event.scrollingDeltaY) * rowH

        if destination == .localHorizontalPan {
            _ = applyLocalViewportPan(
                deltaPointsX: deltaPtX,
                deltaPointsY: 0,
                isTrackpadGesture: !isDiscreteWheel,
                ended: interactionEnded
            )
            return
        }

        let panResult = applyLocalViewportPan(
            deltaPointsX: deltaPtX,
            deltaPointsY: deltaPtY,
            isTrackpadGesture: !isDiscreteWheel,
            ended: interactionEnded
        )

        // Local scrollback is disabled on alternate screen (viewport panning above still works).
        guard !isAlternateScreen, abs(panResult.residualDeltaY) > 1e-4 else { return }

        if event.hasPreciseScrollingDeltas {
            let began = event.phase == .began || event.momentumPhase == .began
            applySmoothScroll(
                pixelDeltaY: panResult.residualDeltaY,
                began: began,
                ended: interactionEnded,
                isMomentum: isMomentum
            )
            return
        }

        let residualDiscrete = panResult.residualDeltaY / max(1.0, rowH)
        let lines = scrollAccumulator.consume(
            delta: residualDiscrete,
            precise: false,
            rowHeight: rowH,
            began: event.phase == .began
        )
        guard lines != 0 else { return }
        if subrowOffset != 0 {
            subrowOffset = 0
            surfaceHost?.updateSubrowOffset(0)
        }
        // Positive deltaY scrolls upward into older scrollback (`driver.scroll(.lines(-lines))`).
        driver?.scroll(.lines(-lines))
        showScrollIndicator()
        fadeScrollIndicator()
        (superview as? TerminalContainer)?.refreshSemanticCommandGutter()
        notifyViewport()
    }

    private func emitRemoteMouseWheel(lines: Int, with event: NSEvent) {
        guard isRemoteMouseReportingActive, lines != 0, let driver else { return }
        let action: TerminalMouseAction = lines > 0 ? .wheelUp : .wheelDown
        let coords = mouseCellCoordinates(for: event)
        let mods = MacTerminalEventMapper.modifiers(from: event.modifierFlags, includeOptionAsAlt: optionAsMetaKey)
        for _ in 0..<abs(lines) {
            driver.send(.mouse(TerminalMouseEvent(
                action: action,
                button: .none,
                col: coords.col,
                row: coords.row,
                modifiers: mods,
                pixelX: coords.pixelX,
                pixelY: coords.pixelY
            )))
        }
    }

    func handleMouseDown(with event: NSEvent) {
        if window?.firstResponder !== self {
            _ = window?.makeFirstResponder(self)
        }
        didBecomeFirstResponder?()
        cancelMomentumScrolling()

        let mods = event.modifierFlags.intersection([.control, .option, .command])
        if mods == [.control] && !shouldForwardRightClickToRemote(with: event) {
            if let contextMenu = menu(for: event) {
                NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
                return
            }
        }

        // Command+Click activates semantic/OSC 8 link under pointer (including soft-wrapped logical URLs).
        if mods.contains(.command), let match = resolveSemanticLinkMatch(at: event) {
            handleSemanticLinkActivation(hit: match.hit, rawLink: match.rawLink, params: [:])
            return
        }

        // Forward left click to remote app in alternate screen mouse mode unless Option is held.
        if isAlternateScreen && isRemoteMouseReportingActive && !event.modifierFlags.contains(.option) {
            activeRemoteMouseButton = .left
            emitRemoteMouseEvent(action: .press, button: .left, with: event)
            return
        }

        guard let snapshot = latestPresentedSnapshot else { return }
        let localPoint = convert(event.locationInWindow, from: nil)
        guard let hit = snapshot.hitTest(point: topDownPoint(fromViewPoint: localPoint)) else { return }

        if event.clickCount >= 3 {
            if let line = snapshot.line(forAbsoluteRow: hit.absoluteRow) {
                _ = applySnapshotLineSelection(line: line, in: snapshot)
            } else {
                selectNone()
            }
            return
        }
        if event.clickCount == 2 {
            if let line = snapshot.line(forAbsoluteRow: hit.absoluteRow) {
                _ = applySnapshotWordSelection(
                    atAbsoluteRow: hit.absoluteRow,
                    column: hit.column,
                    line: line,
                    in: snapshot
                )
            } else {
                selectNone()
            }
            return
        }

        // Shift+Single-Click extends the active selection (HEAD `SelectionService.shiftExtend` parity).
        if event.modifierFlags.contains(.shift) {
            switch applyShiftExtendedSelection(to: hit, in: snapshot) {
            case .applied, .rejected:
                return
            case .noExistingSelection:
                break
            }
        }

        dragAnchorHit = hit
        dragAnchorBindingGeneration = snapshot.bindingGeneration
        isSelectionDragging = false
        selectNone()
    }

    func handleMouseDragged(with event: NSEvent) {
        if activeRemoteMouseButton == .left {
            guard isRemoteMouseReportingActive else {
                activeRemoteMouseButton = nil
                return
            }
            if driver?.state.modes.mouseButtonMotionEnabled == true || driver?.state.modes.mouseAnyMotionEnabled == true {
                emitRemoteMouseEvent(action: .drag, button: .left, with: event)
            }
            return
        }
        guard let anchor = dragAnchorHit,
              let snapshot = latestPresentedSnapshot,
              snapshot.bindingGeneration == dragAnchorBindingGeneration else {
            return
        }
        let localPoint = convert(event.locationInWindow, from: nil)
        guard let extent = snapshot.hitTest(point: topDownPoint(fromViewPoint: localPoint)) else { return }

        if !isSelectionDragging {
            isSelectionDragging = true
            surfaceHost?.updateInteraction(.interactiveGesture(true))
        }
        let request = snapshot.makeAnchoredSelectionRequest(from: anchor, to: extent)
        if let outcome = driver?.select(request) {
            switch outcome {
            case .applied:
                recordAppliedSelection(anchor: anchor, extent: extent, in: snapshot)
                selectionDidChange?(true)
            case .rejectedBufferChanged, .rejectedTrimmed:
                dragAnchorHit = nil
                dragAnchorBindingGeneration = 0
                isSelectionDragging = false
                surfaceHost?.updateInteraction(.interactiveGesture(false))
                selectNone()
            }
        }
    }

    func handleMouseUp(with event: NSEvent) {
        if activeRemoteMouseButton == .left {
            activeRemoteMouseButton = nil
            emitRemoteMouseEvent(action: .release, button: .left, with: event)
            return
        }
        let finishedDrag = isSelectionDragging
        dragAnchorHit = nil
        dragAnchorBindingGeneration = 0
        isSelectionDragging = false
        if finishedDrag {
            surfaceHost?.updateInteraction(.interactiveGesture(false))
            autoCopySelectionIfEnabled()
        }
    }

    func handleMouseMoved(with event: NSEvent) {
        if isRemoteMouseReportingActive, driver?.state.modes.mouseAnyMotionEnabled == true, isAlternateScreen {
            emitRemoteMouseEvent(action: .move, button: .none, with: event)
        }
        updateHoveredLink(for: event)
    }

    func handleRightMouseDown(with event: NSEvent) {
        if window?.firstResponder !== self {
            _ = window?.makeFirstResponder(self)
        }
        didBecomeFirstResponder?()
        if shouldForwardRightClickToRemote(with: event) {
            activeRemoteMouseButton = .right
            emitRemoteMouseEvent(action: .press, button: .right, with: event)
            return
        }
        if let contextMenu = menu(for: event) {
            NSMenu.popUpContextMenu(contextMenu, with: event, for: self)
        }
    }

    func handleRightMouseDragged(with event: NSEvent) {
        guard activeRemoteMouseButton == .right else { return }
        guard isRemoteMouseReportingActive else {
            activeRemoteMouseButton = nil
            return
        }
        if driver?.state.modes.mouseButtonMotionEnabled == true || driver?.state.modes.mouseAnyMotionEnabled == true {
            emitRemoteMouseEvent(action: .drag, button: .right, with: event)
        }
    }

    func handleRightMouseUp(with event: NSEvent) {
        guard activeRemoteMouseButton == .right else { return }
        activeRemoteMouseButton = nil
        emitRemoteMouseEvent(action: .release, button: .right, with: event)
    }

    func handleOtherMouseDown(with event: NSEvent) {
        guard isAlternateScreen, isRemoteMouseReportingActive, !event.modifierFlags.contains(.option) else { return }
        activeRemoteMouseButton = .middle
        emitRemoteMouseEvent(action: .press, button: .middle, with: event)
    }

    func handleOtherMouseDragged(with event: NSEvent) {
        guard activeRemoteMouseButton == .middle else { return }
        guard isRemoteMouseReportingActive else {
            activeRemoteMouseButton = nil
            return
        }
        if driver?.state.modes.mouseButtonMotionEnabled == true || driver?.state.modes.mouseAnyMotionEnabled == true {
            emitRemoteMouseEvent(action: .drag, button: .middle, with: event)
        }
    }

    func handleOtherMouseUp(with event: NSEvent) {
        guard activeRemoteMouseButton == .middle else { return }
        activeRemoteMouseButton = nil
        emitRemoteMouseEvent(action: .release, button: .middle, with: event)
    }

    private func emitRemoteMouseEvent(action: TerminalMouseAction, button: TerminalMouseButton, with event: NSEvent) {
        guard isRemoteMouseReportingActive else { return }
        let coords = mouseCellCoordinates(for: event)
        let mods = MacTerminalEventMapper.modifiers(from: event.modifierFlags, includeOptionAsAlt: optionAsMetaKey)
        driver?.send(.mouse(TerminalMouseEvent(
            action: action,
            button: button,
            col: coords.col,
            row: coords.row,
            modifiers: mods,
            pixelX: coords.pixelX,
            pixelY: coords.pixelY
        )))
    }

    private func mouseCellCoordinates(for event: NSEvent) -> (col: Int, row: Int, pixelX: Int, pixelY: Int) {
        let localPoint = convert(event.locationInWindow, from: nil)
        let topDown = topDownPoint(fromViewPoint: localPoint)
        if let snap = latestPresentedSnapshot, let coords = snap.mouseCoordinates(atViewPoint: topDown) {
            return coords
        }
        let layout = currentLayout
        let gridCols = max(1, driver?.state.gridSize.cols ?? layout.columns)
        let gridRows = max(1, driver?.state.gridSize.rows ?? layout.rows)
        let cellW = max(1.0, layout.cellMetrics.widthPoints)
        let cellH = max(1.0, layout.cellMetrics.heightPoints)
        let localX = min(Double(gridCols) * cellW, max(0.0, topDown.x - layout.contentInsets.leading))
        let localY = min(Double(gridRows) * cellH, max(0.0, topDown.y - layout.contentInsets.top))
        let col = max(0, min(gridCols - 1, Int(floor(localX / cellW))))
        let row = max(0, min(gridRows - 1, Int(floor(localY / cellH))))
        let pixels = layout.sgrPixelCoordinates(forGridPoint: topDown, gridColumns: gridCols, gridRows: gridRows)
        return (col, row, pixels.pixelX, pixels.pixelY)
    }

    private func updateHoveredLink(for event: NSEvent) {
        guard let match = resolveSemanticLinkMatch(at: event) else {
            clearHoveredLinkIfNeeded()
            return
        }
        let next = TerminalHoveredLink(
            absoluteRow: match.absoluteRow,
            columns: match.hoveredColumnsOnTargetRow,
            url: match.rawLink
        )
        if next != hoveredLink {
            hoveredLink = next
            surfaceHost?.updateInteraction(.hoveredLink(next, modifierActive: commandModifierActive))
        }
    }

    func clearHoveredLinkIfNeeded() {
        guard hoveredLink != nil else { return }
        hoveredLink = nil
        surfaceHost?.updateInteraction(.hoveredLink(nil, modifierActive: commandModifierActive))
    }
}
