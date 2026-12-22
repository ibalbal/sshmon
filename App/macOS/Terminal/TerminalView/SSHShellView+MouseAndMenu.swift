import AppKit
import Foundation
import SSHMonCore
import SwiftTerm

extension SSHShellView {
    // MARK: - Mouse Reporting, Snapshot-Anchored Selection & Scroll Wheel

    var isRemoteMouseReportingActive: Bool {
        allowMouseReporting && (driver?.state.modes.mouseReportingEnabled ?? false)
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
        let shouldClearOwnership = momentumEnded || event.phase == .cancelled || isDiscreteWheel

        // Lock scroll destination (remote mouse vs local scrollback) at gesture start and retain
        // ownership across finger lift (`phase == .ended`) through the entire momentum phase
        // until `momentumPhase` ends or is cancelled (motion spec §5).
        if isTrackpadBegin || isDiscreteWheel {
            momentumSuppressedUntilNextTrackpadBegin = false
            activeScrollGestureTargetsRemoteMouse = isRemoteMouseReportingActive && !event.modifierFlags.contains(.option)
        }

        defer {
            if shouldClearOwnership {
                activeScrollGestureTargetsRemoteMouse = nil
            }
        }

        if isMomentum && momentumSuppressedUntilNextTrackpadBegin {
            return
        }

        let targetRemoteMouse = activeScrollGestureTargetsRemoteMouse
            ?? (isRemoteMouseReportingActive && !event.modifierFlags.contains(.option))

        if targetRemoteMouse {
            let lines = scrollAccumulator.consume(
                delta: event.scrollingDeltaY,
                precise: event.hasPreciseScrollingDeltas,
                rowHeight: Double(rowHeight),
                began: event.phase == .began
            )
            emitRemoteMouseWheel(lines: lines, with: event)
            return
        }

        // Local scrolling is disabled on alternate screen (no alternate scrollback).
        guard !isAlternateScreen else { return }

        let interactionEnded = event.phase == .ended || event.phase == .cancelled || momentumEnded
        if event.hasPreciseScrollingDeltas {
            let began = event.phase == .began || event.momentumPhase == .began
            applySmoothScroll(
                pixelDeltaY: event.scrollingDeltaY,
                began: began,
                ended: interactionEnded,
                isMomentum: isMomentum
            )
            return
        }

        let lines = scrollAccumulator.consume(
            delta: event.scrollingDeltaY,
            precise: false,
            rowHeight: Double(rowHeight),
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
        guard lines != 0, let driver else { return }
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
        if let snap = latestPresentedSnapshot, let hit = snap.hitTest(point: topDown) {
            let scale = max(1.0, snap.layout.scale)
            return (
                col: max(0, hit.column),
                row: max(0, hit.viewportRow),
                pixelX: max(0, Int((topDown.x * scale).rounded())),
                pixelY: max(0, Int((topDown.y * scale).rounded()))
            )
        }
        let layout = currentLayout
        let col = max(0, min(layout.columns - 1, Int(floor((topDown.x - layout.contentInsets.leading) / max(1.0, layout.cellMetrics.widthPoints)))))
        let row = max(0, min(layout.rows - 1, Int(floor((topDown.y - layout.contentInsets.top) / max(1.0, layout.cellMetrics.heightPoints)))))
        let scale = max(1.0, layout.scale)
        return (col, row, max(0, Int((topDown.x * scale).rounded())), max(0, Int((topDown.y * scale).rounded())))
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
