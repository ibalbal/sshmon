import Foundation
import SSHMonCore
import SwiftTerm
import UIKit

// MARK: - Single Canonical iOS Viewport Scaling, Anchored Manual Pinch, Pan & Zoom Reset

extension MobileTerminalSessionCoreBridge {
    /// Single canonical reconciliation of `presentation.transform` across layout changes, font/Dynamic Type
    /// adjustments (`Cmd−` / `Cmd+`), rotation, and authoritative `.outputSize` updates.
    ///
    /// Guarantees:
    /// - Automatic fit floor matches `hostView.minReadableFontPointSize` (`9.0 pt`).
    /// - Manual scale overrides always normalize to `[5.0 / effectiveFont, 1.0]` (never dropping below `5.0 pt`).
    /// - Automatically clears manual scale & pan once the grid fits 1:1 inside the viewport.
    /// - Clamps `panOffset` to `[0, maxPanOffset]` for the resulting scale & grid.
    @discardableResult
    func reconcileCanonicalViewportTransform(
        layout: TerminalLayoutSnapshot,
        effectiveFont: CGFloat,
        subrowOffset: Double,
        gridSize: TerminalSize,
        owner: MobileTerminalSessionController,
        applyPresentationIfChanged: Bool
    ) -> Bool {
        guard !layout.drawableSize.isEmpty else { return false }
        let minScale = MobileTerminalViewportGeometry.minViewportScale(
            forFontPointSize: Double(effectiveFont),
            minReadableFontPointSize: owner.hostView.minReadableFontPointSize
        )
        let insets = layout.contentInsets
        let autoFit = TerminalViewportTransform.compute(
            gridCols: gridSize.cols,
            gridRows: gridSize.rows,
            cellWidthPoints: layout.cellMetrics.widthPoints,
            cellHeightPoints: layout.cellMetrics.heightPoints,
            viewportBoundsPoints: layout.viewportBoundsPoints,
            contentInsets: insets,
            minViewportScale: minScale,
            manualViewportScale: nil,
            requestedPanOffset: .zero
        )
        let nextManualScale: Double? = (!autoFit.isScaled && !autoFit.canPan)
            ? nil
            : MobileTerminalViewportGeometry.normalizeManualViewportScale(
                presentation.transform.manualViewportScale,
                fontPointSize: Double(effectiveFont)
            )
        let clamped = TerminalViewportTransform.compute(
            gridCols: gridSize.cols,
            gridRows: gridSize.rows,
            cellWidthPoints: layout.cellMetrics.widthPoints,
            cellHeightPoints: layout.cellMetrics.heightPoints,
            viewportBoundsPoints: layout.viewportBoundsPoints,
            contentInsets: insets,
            minViewportScale: minScale,
            manualViewportScale: nextManualScale,
            requestedPanOffset: presentation.transform.panOffset
        )

        let changed = presentation.transform.drawableSize != layout.drawableSize
            || presentation.transform.contentInsets != insets
            || abs(presentation.transform.minViewportScale - minScale) > 1e-4
            || presentation.transform.manualViewportScale != nextManualScale
            || presentation.transform.panOffset != clamped.panOffset
            || abs(presentation.transform.subrowOffset - subrowOffset) > 1e-4

        if changed {
            transformRevision &+= 1
            presentation.transform = TerminalTransformPresentation(
                transformRevision: transformRevision,
                drawableSize: layout.drawableSize,
                subrowOffset: subrowOffset,
                contentInsets: insets,
                clipRect: presentation.transform.clipRect,
                minViewportScale: minScale,
                manualViewportScale: nextManualScale,
                panOffset: clamped.panOffset
            )
            if applyPresentationIfChanged {
                owner.hostView.applyPresentation(presentation)
            }
        }
        if applyPresentationIfChanged {
            owner.updateViewportTransform(
                owner.hostView.viewportTransform,
                isManualScaleActive: presentation.transform.manualViewportScale != nil
            )
        }
        return changed
    }

    func revealInsertionPointAfterConfirmedInput() {
        owner?.hostView.revealInsertionPointAfterAcceptedInput()
    }

    func resetViewportZoom() {
        guard let owner else { return }
        pinchSession = nil
        owner.hostView.cancelScrollInertiaAndResetSubrowOffset()
        if presentation.transform.manualViewportScale != nil
            || presentation.transform.panOffset != .zero
            || presentation.transform.subrowOffset != 0 {
            transformRevision &+= 1
            presentation.transform.transformRevision = transformRevision
            presentation.transform.manualViewportScale = nil
            presentation.transform.panOffset = .zero
            presentation.transform.subrowOffset = 0
            owner.hostView.applyPresentation(presentation)
        }
        owner.updateViewportTransform(owner.hostView.viewportTransform, isManualScaleActive: false)
    }

    func panToVerticalBottomIfNeeded() {
        guard let owner else { return }
        let tf = owner.hostView.viewportTransform
        guard tf.canPanVertically, abs(tf.panOffset.y - tf.maxPanOffset.y) > 0.5 else { return }
        applyViewportTransformUpdate(
            manualViewportScale: presentation.transform.manualViewportScale,
            panOffset: TerminalPoint(x: tf.panOffset.x, y: tf.maxPanOffset.y),
            owner: owner
        )
    }

    func applyViewportTransformUpdate(
        manualViewportScale: Double?,
        panOffset: TerminalPoint,
        owner: MobileTerminalSessionController
    ) {
        let normalizedScale = MobileTerminalViewportGeometry.normalizeManualViewportScale(
            manualViewportScale,
            fontPointSize: Double(owner.effectiveFontSize)
        )
        let safePan = TerminalPoint(
            x: panOffset.x.isFinite ? max(0, panOffset.x) : 0,
            y: panOffset.y.isFinite ? max(0, panOffset.y) : 0
        )
        if presentation.transform.manualViewportScale != normalizedScale
            || presentation.transform.panOffset != safePan {
            transformRevision &+= 1
            presentation.transform.transformRevision = transformRevision
            presentation.transform.manualViewportScale = normalizedScale
            presentation.transform.panOffset = safePan
            owner.hostView.applyPresentation(presentation)
        }
        owner.updateViewportTransform(
            owner.hostView.viewportTransform,
            isManualScaleActive: presentation.transform.manualViewportScale != nil
        )
    }

    func hostView(
        _ view: any MobileTerminalHostView,
        didChangePinchScale scale: Double,
        anchorPoint: TerminalPoint,
        phase: MobileTerminalGesturePhase
    ) {
        _ = view
        guard let owner else { return }
        switch phase {
        case .began:
            let currentTF = owner.hostView.viewportTransform
            let useViewportScale = !owner.state.isHistoryOnly && (
                currentTF.isScaled
                    || currentTF.canPan
                    || presentation.transform.manualViewportScale != nil
                    || !owner.state.canWrite
                    || owner.isShareCollabLocked
            )
            if useViewportScale {
                pinchSession = .viewportScale(
                    startManualScale: presentation.transform.manualViewportScale,
                    startEffectiveScale: currentTF.scale,
                    startPanOffset: currentTF.panOffset,
                    startGridAnchor: currentTF.viewToGrid(anchorPoint)
                )
            } else {
                pinchSession = .fontSize(
                    startEffectiveFontSize: owner.effectiveFontSize,
                    startTemporaryOffset: owner.temporaryFontSizeOffset
                )
            }

        case .changed:
            guard scale.isFinite, scale > 0 else { return }
            switch pinchSession {
            case .viewportScale(_, let startEffectiveScale, _, let startGridAnchor):
                let result = MobileTerminalViewportGeometry.anchoredPinch(
                    startEffectiveScale: startEffectiveScale,
                    startGridAnchor: startGridAnchor,
                    anchorPoint: anchorPoint,
                    pinchScale: scale,
                    fontPointSize: Double(owner.effectiveFontSize),
                    gridCols: owner.remoteGridSize.cols,
                    gridRows: owner.remoteGridSize.rows,
                    cellWidthPoints: currentLayoutSnapshot.cellMetrics.widthPoints,
                    cellHeightPoints: currentLayoutSnapshot.cellMetrics.heightPoints,
                    viewportBoundsPoints: currentLayoutSnapshot.viewportBoundsPoints,
                    contentInsets: presentation.transform.contentInsets,
                    minViewportScale: presentation.transform.minViewportScale
                )
                applyViewportTransformUpdate(
                    manualViewportScale: result.manualScale,
                    panOffset: result.transform.panOffset,
                    owner: owner
                )
            case .fontSize(let startEffectiveFontSize, _):
                owner.applyPinchTargetFontSize(
                    MobileTerminalAppearancePolicy.clampDisplayFontSize(startEffectiveFontSize * CGFloat(scale))
                )
            case nil:
                let startFont = owner.effectiveFontSize
                pinchSession = .fontSize(
                    startEffectiveFontSize: startFont,
                    startTemporaryOffset: owner.temporaryFontSizeOffset
                )
                owner.applyPinchTargetFontSize(
                    MobileTerminalAppearancePolicy.clampDisplayFontSize(startFont * CGFloat(scale))
                )
            }

        case .ended:
            let endedSession = pinchSession
            pinchSession = nil
            if case .fontSize = endedSession {
                owner.syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: false)
            }

        case .cancelled:
            let cancelledSession = pinchSession
            pinchSession = nil
            switch cancelledSession {
            case .viewportScale(let startManualScale, _, let startPanOffset, _):
                applyViewportTransformUpdate(
                    manualViewportScale: startManualScale,
                    panOffset: startPanOffset,
                    owner: owner
                )
            case .fontSize(_, let startTemporaryOffset):
                owner.restoreTemporaryFontSizeOffset(startTemporaryOffset)
                owner.syncPresentationAndEngineConfiguration(emitHUDIfFontChanged: false)
            case nil:
                break
            }
        }
    }

    func hostView(_ view: any MobileTerminalHostView, didChangeViewportTransform transform: TerminalViewportTransform) {
        _ = view
        owner?.updateViewportTransform(
            transform,
            isManualScaleActive: presentation.transform.manualViewportScale != nil
        )
    }

    func hostView(_ view: any MobileTerminalHostView, didRequestViewportPan panOffset: TerminalPoint) {
        _ = view
        guard let owner else { return }
        let tf = owner.hostView.viewportTransform
        let clamped = TerminalPoint(
            x: tf.canPanHorizontally ? min(tf.maxPanOffset.x, max(0, panOffset.x)) : 0,
            y: tf.canPanVertically ? min(tf.maxPanOffset.y, max(0, panOffset.y)) : 0
        )
        applyViewportTransformUpdate(
            manualViewportScale: presentation.transform.manualViewportScale,
            panOffset: clamped,
            owner: owner
        )
    }

    func hostViewDidRequestResetViewportZoom(_ view: any MobileTerminalHostView) {
        _ = view
        resetViewportZoom()
    }

    func hostView(_ view: any MobileTerminalHostView, didChangeTwoFingerViewportPanActive isActive: Bool) {
        _ = view
        owner?.updateTwoFingerViewportPanActive(isActive)
    }
}
