import Foundation

/// Single platform-independent owner of iOS viewport scaling, pinch-anchor clamping,
/// scaled teardrop selection handle layout (visual vs >=44pt touch target),
/// coherent grid-to-view insertion-point reveal, and outer paging arbitration.
///
/// Kept free of UIKit imports so `SwiftTermTests` verifies every invariant on macOS as well
/// as on iOS Simulator without duplicating formulas across view, bridge, and tests.
public enum MobileTerminalViewportGeometry {
    /// Auto-fit readable minimum font size floor on iOS (`9.0 pt`).
    public static let defaultMinReadableFontPointSize: Double = 9.0
    /// Lower bound for manual pinch overview scaling (`5.0 pt`).
    public static let minManualViewportFontPointSize: Double = 5.0
    /// Pinch scale delta above which simultaneous two-finger pan yields to pinch zoom.
    public static let pinchYieldScaleDelta: Double = 0.08
    /// Apple HIG minimum touch target dimension on iOS (`44×44 pt`).
    public static let minTouchTargetPoints: Double = 44.0

    public struct AnchoredPinchResult: Equatable, Sendable {
        public let manualScale: Double
        public let transform: TerminalViewportTransform

        public init(manualScale: Double, transform: TerminalViewportTransform) {
            self.manualScale = manualScale
            self.transform = transform
        }
    }

    /// Separates scaled visual stem/knob geometry from the `>= 44×44 pt` Apple HIG touch target
    /// so small scaled rows render a proportional stem while remaining effortless to grab.
    public struct SelectionHandleLayout: Equatable, Sendable {
        /// Touch hit-test frame in view points (strictly `>= 44×44 pt`).
        public let touchFrame: TerminalRect
        /// Visual knob center in view points (strictly inside `touchFrame`).
        public let knobCenter: TerminalPoint
        /// Visual knob radius in view points.
        public let knobRadius: Double
        /// Visual stem rect in view points matching scaled row height.
        public let stemRect: TerminalRect

        public init(
            touchFrame: TerminalRect,
            knobCenter: TerminalPoint,
            knobRadius: Double,
            stemRect: TerminalRect
        ) {
            self.touchFrame = touchFrame
            self.knobCenter = knobCenter
            self.knobRadius = knobRadius
            self.stemRect = stemRect
        }

        /// Stem rect converted into `touchFrame`-local coordinates for `UIView.draw(_:)`.
        public var localStemRect: TerminalRect {
            TerminalRect(
                x: stemRect.x - touchFrame.x,
                y: stemRect.y - touchFrame.y,
                width: stemRect.width,
                height: stemRect.height
            )
        }

        /// Knob center converted into `touchFrame`-local coordinates for `UIView.draw(_:)`.
        public var localKnobCenter: TerminalPoint {
            TerminalPoint(x: knobCenter.x - touchFrame.x, y: knobCenter.y - touchFrame.y)
        }
    }

    public static func minViewportScale(
        forFontPointSize fontPointSize: Double,
        minReadableFontPointSize: Double = defaultMinReadableFontPointSize
    ) -> Double {
        let safeFont = max(1.0, fontPointSize.isFinite ? fontPointSize : 13.0)
        let safeMin = max(1.0, minReadableFontPointSize.isFinite ? minReadableFontPointSize : defaultMinReadableFontPointSize)
        return min(1.0, max(1e-4, safeMin / safeFont))
    }

    public static func minManualViewportScale(forFontPointSize fontPointSize: Double) -> Double {
        let safeFont = max(1.0, fontPointSize.isFinite ? fontPointSize : 13.0)
        return min(1.0, max(1e-4, minManualViewportFontPointSize / safeFont))
    }

    /// Normalizes a manual display scale override against the current effective font size so
    /// keyboard font shrinks (`Cmd−`), Dynamic Type, or theme/font changes never drop below `5.0 pt`.
    public static func normalizeManualViewportScale(
        _ manualScale: Double?,
        fontPointSize: Double
    ) -> Double? {
        guard let manualScale, manualScale.isFinite, manualScale > 0 else { return nil }
        let floor = minManualViewportScale(forFontPointSize: fontPointSize)
        return min(1.0, max(floor, manualScale))
    }

    /// Computes manual pinch display scale clamped to `[5pt / fontPt, 1.0]` and anchor-preserving
    /// `panOffset` (preserved inside `[0, maxPan]`, clamped outside, zeroed once content fits).
    public static func anchoredPinch(
        startEffectiveScale: Double,
        startGridAnchor: TerminalPoint,
        anchorPoint: TerminalPoint,
        pinchScale: Double,
        fontPointSize: Double,
        gridCols: Int,
        gridRows: Int,
        cellWidthPoints: Double,
        cellHeightPoints: Double,
        viewportBoundsPoints: TerminalRect,
        contentInsets: TerminalEdgeInsets,
        minViewportScale: Double
    ) -> AnchoredPinchResult {
        let safeStart = min(1.0, max(1e-4, startEffectiveScale.isFinite ? startEffectiveScale : 1.0))
        let safePinch = (pinchScale.isFinite && pinchScale > 0) ? pinchScale : 1.0
        let floorScale = minManualViewportScale(forFontPointSize: fontPointSize)
        let targetScale = min(1.0, max(floorScale, safeStart * safePinch))

        let ax = contentInsets.leading
        let ay = contentInsets.top
        let desiredPanX = ax + (startGridAnchor.x - ax) * targetScale - anchorPoint.x
        let desiredPanY = ay + (startGridAnchor.y - ay) * targetScale - anchorPoint.y

        let transform = TerminalViewportTransform.compute(
            gridCols: gridCols,
            gridRows: gridRows,
            cellWidthPoints: cellWidthPoints,
            cellHeightPoints: cellHeightPoints,
            viewportBoundsPoints: viewportBoundsPoints,
            contentInsets: contentInsets,
            minViewportScale: minViewportScale,
            manualViewportScale: targetScale,
            requestedPanOffset: TerminalPoint(x: desiredPanX, y: desiredPanY)
        )
        return AnchoredPinchResult(manualScale: transform.scale, transform: transform)
    }

    public static func shouldYieldTwoFingerPanToPinch(pinchScale: Double) -> Bool {
        let lowerBound = 1.0 - pinchYieldScaleDelta
        let upperBound = 1.0 + pinchYieldScaleDelta
        return pinchScale.isFinite && (pinchScale < lowerBound || pinchScale > upperBound)
    }

    /// Reports whether outer `TabView(.page)` horizontal paging may claim a horizontal drag:
    /// always `false` during two-finger pan or mid-canvas horizontal pan; `true` only when
    /// already at a horizontal edge and dragging outward past that edge.
    public static func shouldAllowOuterHorizontalPaging(
        transform: TerminalViewportTransform,
        isTwoFingerPanning: Bool,
        translationX: Double,
        velocityX: Double
    ) -> Bool {
        guard !isTwoFingerPanning, transform.canPanHorizontally else { return false }
        let dirX = abs(translationX) > 1.0 ? translationX : velocityX
        if dirX > 0 { return transform.panOffset.x <= 0.5 }
        if dirX < 0 { return transform.panOffset.x >= transform.maxPanOffset.x - 0.5 }
        return false
    }

    /// Reports whether the outer paging container should disable its own scroll gesture outright
    /// (during two-finger pan or while positioned strictly between horizontal canvas edges).
    public static func blocksOuterHorizontalPaging(
        transform: TerminalViewportTransform,
        isTwoFingerPanning: Bool
    ) -> Bool {
        if isTwoFingerPanning { return true }
        guard transform.canPanHorizontally else { return false }
        return transform.panOffset.x > 0.5 && transform.panOffset.x < transform.maxPanOffset.x - 0.5
    }

    /// Computes both scaled visual geometry (`stemRect` matching `rect.height`, proportional `knobRadius`)
    /// and `>= 44×44 pt` Apple HIG `touchFrame` for start and end teardrop handles.
    public static func selectionHandleLayouts(
        startRect: TerminalRect?,
        endRect: TerminalRect?
    ) -> (start: SelectionHandleLayout?, end: SelectionHandleLayout?) {
        let stemWidth = 2.2
        let startLayout: SelectionHandleLayout? = startRect.flatMap { s in
            guard !s.isEmpty else { return nil }
            let scaledH = max(1.0, s.height)
            let knobR = min(5.5, max(3.0, scaledH * 0.3 + 2.0))
            let stem = TerminalRect(x: s.minX - stemWidth * 0.5, y: s.minY, width: stemWidth, height: scaledH)
            let knobCenter = TerminalPoint(x: s.minX, y: s.minY - knobR)
            let visualTop = knobCenter.y - knobR
            let visualBottom = s.maxY
            let visualH = max(1.0, visualBottom - visualTop)
            let touchH = max(minTouchTargetPoints, visualH + 12.0)
            let touchY = (visualTop + visualBottom) * 0.5 - touchH * 0.5
            let touchFrame = TerminalRect(
                x: s.minX - minTouchTargetPoints * 0.5,
                y: touchY,
                width: minTouchTargetPoints,
                height: touchH
            )
            return SelectionHandleLayout(
                touchFrame: touchFrame, knobCenter: knobCenter, knobRadius: knobR, stemRect: stem
            )
        }

        let endLayout: SelectionHandleLayout? = endRect.flatMap { e in
            guard !e.isEmpty else { return nil }
            let scaledH = max(1.0, e.height)
            let knobR = min(5.5, max(3.0, scaledH * 0.3 + 2.0))
            let stem = TerminalRect(x: e.maxX - stemWidth * 0.5, y: e.minY, width: stemWidth, height: scaledH)
            let knobCenter = TerminalPoint(x: e.maxX, y: e.maxY + knobR)
            let visualTop = e.minY
            let visualBottom = knobCenter.y + knobR
            let visualH = max(1.0, visualBottom - visualTop)
            let touchH = max(minTouchTargetPoints, visualH + 12.0)
            let touchY = (visualTop + visualBottom) * 0.5 - touchH * 0.5
            let touchFrame = TerminalRect(
                x: e.maxX - minTouchTargetPoints * 0.5,
                y: touchY,
                width: minTouchTargetPoints,
                height: touchH
            )
            return SelectionHandleLayout(
                touchFrame: touchFrame, knobCenter: knobCenter, knobRadius: knobR, stemRect: stem
            )
        }

        return (startLayout, endLayout)
    }

    /// Returns the unclipped grid-space cell rect of the logical cursor (`inputAnchor`), immune to
    /// IME preedit pill clamping and independent of the snapshot's viewport pan generation.
    public static func logicalInsertionGridRect(in snapshot: TerminalPresentedSnapshot) -> TerminalRect? {
        let cols = max(1, snapshot.layout.columns)
        let rows = max(1, snapshot.layout.rows)
        let anchorCol: Int
        let anchorRow: Int
        if snapshot.inputAnchor.isPendingWrap {
            anchorCol = 0
            anchorRow = min(max(0, rows - 1), snapshot.inputAnchor.viewportRow + 1)
        } else {
            anchorCol = max(0, min(cols - 1, snapshot.inputAnchor.col))
            anchorRow = snapshot.inputAnchor.viewportRow
        }
        if let line = snapshot.line(forViewportRow: anchorRow) {
            return line.lineTransform.gridCellRectPoints(column: anchorCol, columnSpan: 1, layout: snapshot.layout)
        }
        if anchorRow >= 0 && anchorRow < rows {
            let transform = TerminalPresentedLineTransform.make(
                viewportRow: anchorRow,
                renderMode: .single,
                layout: snapshot.layout,
                clipRect: snapshot.clipRect
            )
            return transform.gridCellRectPoints(column: anchorCol, columnSpan: 1, layout: snapshot.layout)
        }
        if let fallback = snapshot.insertionPointRect {
            return snapshot.layout.viewportTransform.viewToGrid(fallback)
        }
        return nil
    }

    /// Compares logical insertion-point coordinates and pending-wrap state while ignoring cursor
    /// visibility (`isCursorVisible`), so TUI hide -> present -> move+show -> present redraws do
    /// not prematurely consume a pending post-input reveal.
    public static func hasLogicalInsertionAnchorMoved(
        from baseline: TerminalInputAnchor?,
        to current: TerminalInputAnchor
    ) -> Bool {
        guard let baseline else { return true }
        return baseline.col != current.col
            || baseline.bufferRow != current.bufferRow
            || baseline.viewportRow != current.viewportRow
            || baseline.isPendingWrap != current.isPendingWrap
    }

    /// Projects the logical cursor from `snapshot` using `currentLayout` metrics, `currentClipRect`,
    /// and `currentTransform` (single coherent geometry generation — immune to stale snapshot
    /// width/height, font metrics, DECDWL/DECDHL double-width lines, or IME preedit clamping)
    /// and computes the idempotent minimal clamped `panOffset`.
    public static func panOffsetToRevealLogicalInsertionPoint(
        in snapshot: TerminalPresentedSnapshot,
        currentLayout: TerminalLayoutSnapshot,
        currentClipRect: TerminalRect,
        currentTransform: TerminalViewportTransform,
        gridCols: Int? = nil,
        gridRows: Int? = nil
    ) -> TerminalPoint {
        guard currentTransform.canPan else { return currentTransform.panOffset }
        let cols = max(1, gridCols ?? currentLayout.columns)
        let rows = max(1, gridRows ?? currentLayout.rows)
        let anchorCol: Int
        let anchorRow: Int
        if snapshot.inputAnchor.isPendingWrap {
            anchorCol = 0
            anchorRow = min(max(0, rows - 1), snapshot.inputAnchor.viewportRow + 1)
        } else {
            anchorCol = max(0, min(cols - 1, snapshot.inputAnchor.col))
            anchorRow = snapshot.inputAnchor.viewportRow
        }

        let effectiveClip = currentClipRect.isEmpty ? currentTransform.usableContentRectPoints : currentClipRect
        let gridRect: TerminalRect
        if anchorRow >= 0 && anchorRow < rows {
            let renderMode = snapshot.line(forViewportRow: anchorRow)?.lineTransform.renderMode ?? .single
            let lineTransform = TerminalPresentedLineTransform.make(
                viewportRow: anchorRow,
                renderMode: renderMode,
                layout: currentLayout,
                clipRect: effectiveClip
            )
            gridRect = lineTransform.gridCellRectPoints(column: anchorCol, columnSpan: 1, layout: currentLayout)
        } else if let fallback = logicalInsertionGridRect(in: snapshot) {
            gridRect = fallback
        } else {
            return currentTransform.panOffset
        }

        let projectedViewRect = currentTransform.gridToView(gridRect)
        return panOffsetToRevealRect(projectedViewRect, inside: effectiveClip, currentTransform: currentTransform)
    }

    /// Computes the minimal clamped `panOffset` bringing view-space `targetRect` inside `clipRect`.
    public static func panOffsetToRevealRect(
        _ targetRect: TerminalRect,
        inside clipRect: TerminalRect,
        currentTransform: TerminalViewportTransform
    ) -> TerminalPoint {
        guard currentTransform.canPan, !clipRect.isEmpty, !targetRect.isEmpty else {
            return currentTransform.panOffset
        }
        let marginX = min(12.0, clipRect.width * 0.1)
        let marginY = min(8.0, clipRect.height * 0.1)
        var panX = currentTransform.panOffset.x
        var panY = currentTransform.panOffset.y

        if currentTransform.canPanHorizontally {
            if targetRect.minX < clipRect.minX + marginX {
                panX -= (clipRect.minX + marginX - targetRect.minX)
            } else if targetRect.maxX > clipRect.maxX - marginX {
                panX += (targetRect.maxX - (clipRect.maxX - marginX))
            }
            panX = min(currentTransform.maxPanOffset.x, max(0.0, panX))
        }

        if currentTransform.canPanVertically {
            if targetRect.minY < clipRect.minY + marginY {
                panY -= (clipRect.minY + marginY - targetRect.minY)
            } else if targetRect.maxY > clipRect.maxY - marginY {
                panY += (targetRect.maxY - (clipRect.maxY - marginY))
            }
            panY = min(currentTransform.maxPanOffset.y, max(0.0, panY))
        }

        return TerminalPoint(x: panX, y: panY)
    }
}
