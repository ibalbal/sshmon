import Foundation
import XCTest
@testable import SwiftTerm

final class MobileTerminalViewportGeometryTests: XCTestCase {
    func testAutoFitReadableFontFloor9ptAndSmallGridTopLeftAlignment() {
        let insets = TerminalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        let bounds = TerminalRect(x: 0, y: 0, width: 390, height: 300)
        let fontPt = 13.0
        let minScale = MobileTerminalViewportGeometry.minViewportScale(forFontPointSize: fontPt)
        XCTAssertEqual(minScale, 9.0 / 13.0, accuracy: 1e-6)

        // 160x48 desktop session on a 390pt iPhone shrinks to the 9pt readable floor and enables 2D pan.
        let oversized = TerminalViewportTransform.compute(
            gridCols: 160,
            gridRows: 48,
            cellWidthPoints: 7.8,
            cellHeightPoints: 16.0,
            viewportBoundsPoints: bounds,
            contentInsets: insets,
            minViewportScale: minScale
        )
        XCTAssertEqual(oversized.scale, 9.0 / 13.0, accuracy: 1e-6)
        XCTAssertTrue(oversized.isScaled)
        XCTAssertTrue(oversized.canPanHorizontally)
        XCTAssertTrue(oversized.canPanVertically)
        XCTAssertEqual(oversized.panOffset, .zero)

        // 40x12 small grid fits completely: 1:1 top-left aligned, zero panning.
        let small = TerminalViewportTransform.compute(
            gridCols: 40,
            gridRows: 12,
            cellWidthPoints: 7.8,
            cellHeightPoints: 16.0,
            viewportBoundsPoints: bounds,
            contentInsets: insets,
            minViewportScale: minScale
        )
        XCTAssertEqual(small.scale, 1.0, accuracy: 1e-6)
        XCTAssertFalse(small.isScaled)
        XCTAssertFalse(small.canPan)
        XCTAssertEqual(small.panOffset, .zero)
        XCTAssertEqual(small.gridToView(TerminalPoint(x: 6, y: 6)), TerminalPoint(x: 6, y: 6))
    }

    func testAnchoredPinchManualScaleDownTo5ptClampZeroWhenFitAndYieldThreshold() {
        let insets = TerminalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        let bounds = TerminalRect(x: 0, y: 0, width: 390, height: 300)
        let fontPt = 13.0
        let minAuto = MobileTerminalViewportGeometry.minViewportScale(forFontPointSize: fontPt)
        let minManual = MobileTerminalViewportGeometry.minManualViewportScale(forFontPointSize: fontPt)
        XCTAssertEqual(minManual, 5.0 / 13.0, accuracy: 1e-6)

        let start = TerminalViewportTransform.compute(
            gridCols: 160,
            gridRows: 48,
            cellWidthPoints: 7.8,
            cellHeightPoints: 16.0,
            viewportBoundsPoints: bounds,
            contentInsets: insets,
            minViewportScale: minAuto,
            requestedPanOffset: TerminalPoint(x: 200, y: 120)
        )
        let anchor = TerminalPoint(x: 195, y: 150)
        let startGridAnchor = start.viewToGrid(anchor)

        // Pinch in to 0.75x of auto-fit (~0.519 < autoFit 0.692): anchor stays invariant inside [0, maxPan].
        let overview = MobileTerminalViewportGeometry.anchoredPinch(
            startEffectiveScale: start.scale,
            startGridAnchor: startGridAnchor,
            anchorPoint: anchor,
            pinchScale: 0.75,
            fontPointSize: fontPt,
            gridCols: 160,
            gridRows: 48,
            cellWidthPoints: 7.8,
            cellHeightPoints: 16.0,
            viewportBoundsPoints: bounds,
            contentInsets: insets,
            minViewportScale: minAuto
        )
        XCTAssertLessThan(overview.manualScale, minAuto)
        XCTAssertGreaterThan(overview.manualScale, minManual)
        let mappedAnchor = overview.transform.gridToView(startGridAnchor)
        XCTAssertEqual(mappedAnchor.x, anchor.x, accuracy: 1e-4)
        XCTAssertEqual(mappedAnchor.y, anchor.y, accuracy: 1e-4)

        // Aggressive pinch in clamps cleanly to 5pt floor and clamps pan within [0, maxPan].
        let floored = MobileTerminalViewportGeometry.anchoredPinch(
            startEffectiveScale: start.scale,
            startGridAnchor: startGridAnchor,
            anchorPoint: TerminalPoint(x: 10, y: 10),
            pinchScale: 0.1,
            fontPointSize: fontPt,
            gridCols: 160,
            gridRows: 48,
            cellWidthPoints: 7.8,
            cellHeightPoints: 16.0,
            viewportBoundsPoints: bounds,
            contentInsets: insets,
            minViewportScale: minAuto
        )
        XCTAssertEqual(floored.manualScale, minManual, accuracy: 1e-6)
        XCTAssertGreaterThanOrEqual(floored.transform.panOffset.x, 0)
        XCTAssertLessThanOrEqual(floored.transform.panOffset.x, floored.transform.maxPanOffset.x)

        // Shrinking a 56x14 grid below fit zeroes panOffset (top-left aligned).
        let fitted = MobileTerminalViewportGeometry.anchoredPinch(
            startEffectiveScale: 0.9,
            startGridAnchor: TerminalPoint(x: 200, y: 100),
            anchorPoint: TerminalPoint(x: 150, y: 100),
            pinchScale: 0.6,
            fontPointSize: fontPt,
            gridCols: 56,
            gridRows: 14,
            cellWidthPoints: 7.8,
            cellHeightPoints: 16.0,
            viewportBoundsPoints: bounds,
            contentInsets: insets,
            minViewportScale: minAuto
        )
        XCTAssertEqual(fitted.transform.maxPanOffset, .zero)
        XCTAssertEqual(fitted.transform.panOffset, .zero)

        // Two-finger pan yield threshold strictly matches closed interval [0.92, 1.08] without float drift.
        XCTAssertFalse(MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: 1.08))
        XCTAssertFalse(MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: 0.92))
        XCTAssertFalse(MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: 1.07))
        XCTAssertFalse(MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: 0.93))
        XCTAssertTrue(MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: 1.0801))
        XCTAssertTrue(MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: 0.9199))
        XCTAssertTrue(MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: 1.09))
        XCTAssertTrue(MobileTerminalViewportGeometry.shouldYieldTwoFingerPanToPinch(pinchScale: 0.91))
    }

    func testOuterHorizontalPagingArbitrationForEdgesMidCanvasAndTwoFingerPan() {
        let mid = TerminalViewportTransform(
            scale: 0.7,
            panOffset: TerminalPoint(x: 120, y: 0),
            maxPanOffset: TerminalPoint(x: 400, y: 100)
        )
        XCTAssertTrue(MobileTerminalViewportGeometry.blocksOuterHorizontalPaging(transform: mid, isTwoFingerPanning: false))
        XCTAssertFalse(MobileTerminalViewportGeometry.shouldAllowOuterHorizontalPaging(transform: mid, isTwoFingerPanning: false, translationX: 40, velocityX: 200))
        XCTAssertFalse(MobileTerminalViewportGeometry.shouldAllowOuterHorizontalPaging(transform: mid, isTwoFingerPanning: false, translationX: -40, velocityX: -200))

        let leftEdge = TerminalViewportTransform(
            scale: 0.7,
            panOffset: TerminalPoint(x: 0, y: 0),
            maxPanOffset: TerminalPoint(x: 400, y: 100)
        )
        XCTAssertFalse(MobileTerminalViewportGeometry.blocksOuterHorizontalPaging(transform: leftEdge, isTwoFingerPanning: false))
        XCTAssertTrue(MobileTerminalViewportGeometry.shouldAllowOuterHorizontalPaging(transform: leftEdge, isTwoFingerPanning: false, translationX: 30, velocityX: 150))
        XCTAssertFalse(MobileTerminalViewportGeometry.shouldAllowOuterHorizontalPaging(transform: leftEdge, isTwoFingerPanning: false, translationX: -30, velocityX: -150))
        // Two-finger pan NEVER releases outer paging even at the left edge.
        XCTAssertTrue(MobileTerminalViewportGeometry.blocksOuterHorizontalPaging(transform: leftEdge, isTwoFingerPanning: true))
        XCTAssertFalse(MobileTerminalViewportGeometry.shouldAllowOuterHorizontalPaging(transform: leftEdge, isTwoFingerPanning: true, translationX: 30, velocityX: 150))

        let rightEdge = TerminalViewportTransform(
            scale: 0.7,
            panOffset: TerminalPoint(x: 400, y: 0),
            maxPanOffset: TerminalPoint(x: 400, y: 100)
        )
        XCTAssertTrue(MobileTerminalViewportGeometry.shouldAllowOuterHorizontalPaging(transform: rightEdge, isTwoFingerPanning: false, translationX: -30, velocityX: -150))
        XCTAssertFalse(MobileTerminalViewportGeometry.shouldAllowOuterHorizontalPaging(transform: rightEdge, isTwoFingerPanning: false, translationX: 30, velocityX: 150))
    }

    func testTeardropSelectionHandlesTrackScaledRowHeightAndKeep44ptTarget() throws {
        let model = TerminalRowModel()
        var presentation = TerminalRenderFixtureBuilder.makePresentation(
            cols: 48, rows: 24, scale: 3.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0
        )
        presentation.transform.drawableSize = TerminalPixelSize(width: 1170, height: 900)
        presentation.transform.contentInsets = TerminalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        presentation.transform.manualViewportScale = 0.5
        presentation.transform.panOffset = TerminalPoint(x: 120, y: 20)

        let lineText = String(repeating: "A", count: 160)
        let frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: [String](repeating: lineText, count: 48),
            cols: 160,
            rows: 48,
            selection: TerminalSelectionRange(startRow: 6, startCol: 40, endRow: 6, endCol: 55)
        )
        let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let snapshot = scene.presentedSnapshot
        let rects = try XCTUnwrap(snapshot.selectionHandleRects())

        // Scaled row height is 16 * 0.5 = 8pt (half of unscaled cellMetrics.heightPoints = 16pt).
        XCTAssertEqual(rects.start.height, 8.0, accuracy: 0.5)
        XCTAssertEqual(rects.end.height, 8.0, accuracy: 0.5)

        let layouts = MobileTerminalViewportGeometry.selectionHandleLayouts(startRect: rects.start, endRect: rects.end)
        let startHandle = try XCTUnwrap(layouts.start)
        let endHandle = try XCTUnwrap(layouts.end)

        XCTAssertGreaterThanOrEqual(startHandle.touchFrame.width, 44.0)
        XCTAssertGreaterThanOrEqual(startHandle.touchFrame.height, 44.0)
        XCTAssertGreaterThanOrEqual(endHandle.touchFrame.width, 44.0)
        XCTAssertGreaterThanOrEqual(endHandle.touchFrame.height, 44.0)
        // Visual stem strictly tracks scaled row height (8pt at 0.5x, NOT 44pt touch frame height).
        XCTAssertEqual(startHandle.stemRect.height, rects.start.height, accuracy: 0.5)
        XCTAssertEqual(endHandle.stemRect.height, rects.end.height, accuracy: 0.5)
        XCTAssertEqual(startHandle.stemRect.minY, rects.start.minY, accuracy: 0.5)
        XCTAssertEqual(startHandle.stemRect.maxY, rects.start.maxY, accuracy: 0.5)
        XCTAssertEqual(endHandle.stemRect.minY, rects.end.minY, accuracy: 0.5)
        XCTAssertEqual(endHandle.stemRect.maxY, rects.end.maxY, accuracy: 0.5)
        // Both knob and stem sit strictly inside the >= 44pt touch target.
        XCTAssertGreaterThanOrEqual(startHandle.localKnobCenter.y - startHandle.knobRadius, 0)
        XCTAssertLessThanOrEqual(startHandle.localStemRect.maxY, startHandle.touchFrame.height + 0.1)
        XCTAssertGreaterThanOrEqual(endHandle.localStemRect.minY, 0)
        XCTAssertLessThanOrEqual(endHandle.localKnobCenter.y + endHandle.knobRadius, endHandle.touchFrame.height + 0.1)
    }

    func testPanOffsetToRevealInsertionPointIsCoherentIdempotentAndManualFloorNormalized() throws {
        // P1 #2: Cmd- font shrink from 16pt -> 12pt normalizes manual scale to preserve 5pt floor.
        let minAt16 = MobileTerminalViewportGeometry.minManualViewportScale(forFontPointSize: 16.0)
        XCTAssertEqual(minAt16, 5.0 / 16.0, accuracy: 1e-6)
        let normalizedAt12 = try XCTUnwrap(
            MobileTerminalViewportGeometry.normalizeManualViewportScale(minAt16, fontPointSize: 12.0)
        )
        XCTAssertEqual(normalizedAt12 * 12.0, 5.0, accuracy: 1e-4)

        let model = TerminalRowModel()
        let ime = TerminalIMEComposition(text: "测试", selectedUTF16Range: 0..<2, insertionUTF16Offset: 2)
        var presentation = TerminalRenderFixtureBuilder.makePresentation(
            cols: 48, rows: 24, scale: 3.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0, ime: ime
        )
        presentation.transform.drawableSize = TerminalPixelSize(width: 1170, height: 900)
        presentation.transform.contentInsets = TerminalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        presentation.transform.minViewportScale = 9.0 / 13.0
        presentation.transform.panOffset = .zero

        let anchor = TerminalInputAnchor(col: 150, bufferRow: 30, viewportRow: 30, isPendingWrap: false, isCursorVisible: true)
        let frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: [String](repeating: String(repeating: "x", count: 160), count: 48),
            cols: 160,
            rows: 48,
            cursor: TerminalFrameCursor(col: 150, row: 30),
            inputAnchor: anchor
        )
        let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let snapshot = scene.presentedSnapshot

        let firstPan = MobileTerminalViewportGeometry.panOffsetToRevealLogicalInsertionPoint(
            in: snapshot,
            currentLayout: snapshot.layout,
            currentClipRect: snapshot.clipRect,
            currentTransform: snapshot.layout.viewportTransform,
            gridCols: 160,
            gridRows: 48
        )
        XCTAssertGreaterThan(firstPan.x, 0)
        XCTAssertGreaterThan(firstPan.y, 0)

        // P1 #5: Repeating reveal against the SAME stale snapshot with updated live transform is 100% idempotent (zero overshoot).
        let liveTransformAfterFirst = TerminalViewportTransform.compute(
            gridCols: 160, gridRows: 48, cellWidthPoints: 8.0, cellHeightPoints: 16.0,
            viewportBoundsPoints: snapshot.layout.viewportBoundsPoints,
            contentInsets: presentation.transform.contentInsets,
            minViewportScale: 9.0 / 13.0, manualViewportScale: nil, requestedPanOffset: firstPan
        )
        let secondPan = MobileTerminalViewportGeometry.panOffsetToRevealLogicalInsertionPoint(
            in: snapshot,
            currentLayout: snapshot.layout,
            currentClipRect: snapshot.clipRect,
            currentTransform: liveTransformAfterFirst,
            gridCols: 160,
            gridRows: 48
        )
        XCTAssertEqual(secondPan.x, firstPan.x, accuracy: 0.5)
        XCTAssertEqual(secondPan.y, firstPan.y, accuracy: 0.5)

        // P1 #3: Cross-layout shrink (780pt -> 390pt) and font metric increase (8x16 -> 11x22) BEFORE next GPU frame
        // resolve the logical cursor against current layout & clipRect rather than stale snapshot bounds.
        var widePres = TerminalRenderFixtureBuilder.makePresentation(
            cols: 96, rows: 24, scale: 3.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0
        )
        widePres.transform.drawableSize = TerminalPixelSize(width: 2340, height: 900) // 780x300 pt
        widePres.transform.contentInsets = TerminalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)
        widePres.transform.minViewportScale = 9.0 / 13.0
        let col90Anchor = TerminalInputAnchor(col: 90, bufferRow: 2, viewportRow: 2, isPendingWrap: false, isCursorVisible: true)
        let col90Frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: [String](repeating: String(repeating: "x", count: 120), count: 24),
            cols: 120, rows: 24, cursor: TerminalFrameCursor(col: 90, row: 2), inputAnchor: col90Anchor
        )
        let wideSnap = model.buildScene(frame: col90Frame, presentation: widePres, sessionID: 1, bindingGeneration: 1, sceneRevision: 10).presentedSnapshot
        let shrunkLayout = TerminalLayoutSnapshot(
            revision: 11, drawableSize: TerminalPixelSize(width: 1170, height: 900), scale: 3.0,
            cellMetrics: wideSnap.layout.cellMetrics, columns: 48, rows: 18,
            contentInsets: widePres.transform.contentInsets, subrowOffset: 0
        )
        let shrunkTF = TerminalViewportTransform.compute(
            gridCols: 120, gridRows: 24, cellWidthPoints: 8.0, cellHeightPoints: 16.0,
            viewportBoundsPoints: shrunkLayout.viewportBoundsPoints, contentInsets: shrunkLayout.contentInsets,
            minViewportScale: 9.0 / 13.0, manualViewportScale: nil, requestedPanOffset: .zero
        )
        let shrunkPan = MobileTerminalViewportGeometry.panOffsetToRevealLogicalInsertionPoint(
            in: wideSnap, currentLayout: shrunkLayout,
            currentClipRect: shrunkLayout.effectiveClipRect(transformClip: nil),
            currentTransform: shrunkTF, gridCols: 120, gridRows: 24
        )
        XCTAssertGreaterThan(shrunkPan.x, 0)

        let biggerMetrics = TerminalCellMetrics(
            widthPoints: 12.0, heightPoints: 22.0, scale: 3.0,
            baselinePoints: 17.0, underlineThicknessPoints: 1.0, underlineOffsetPoints: 2.0
        )
        let biggerFontLayout = TerminalLayoutSnapshot(
            revision: 12, drawableSize: TerminalPixelSize(width: 1170, height: 900), scale: 3.0,
            cellMetrics: biggerMetrics, columns: 31, rows: 13,
            contentInsets: widePres.transform.contentInsets, subrowOffset: 0
        )
        let biggerFontTF = TerminalViewportTransform.compute(
            gridCols: 120, gridRows: 24, cellWidthPoints: 12.0, cellHeightPoints: 22.0,
            viewportBoundsPoints: biggerFontLayout.viewportBoundsPoints, contentInsets: biggerFontLayout.contentInsets,
            minViewportScale: 9.0 / 18.0, manualViewportScale: nil, requestedPanOffset: .zero
        )
        let biggerFontPan = MobileTerminalViewportGeometry.panOffsetToRevealLogicalInsertionPoint(
            in: wideSnap, currentLayout: biggerFontLayout,
            currentClipRect: biggerFontLayout.effectiveClipRect(transformClip: nil),
            currentTransform: biggerFontTF, gridCols: 120, gridRows: 24
        )
        XCTAssertGreaterThan(biggerFontPan.x, shrunkPan.x)

        // Rebuild scene at revealed panOffset: logical cursor & IME caret sit inside clipRect and col 150 hit-tests cleanly.
        presentation.transform.transformRevision = 2
        presentation.transform.panOffset = firstPan
        let revealed = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        let revealedGrid = try XCTUnwrap(MobileTerminalViewportGeometry.logicalInsertionGridRect(in: revealed.presentedSnapshot))
        let revealedCursor = revealed.presentedSnapshot.layout.viewportTransform.gridToView(revealedGrid)
        let revealedCaret = try XCTUnwrap(revealed.presentedSnapshot.preeditGeometry?.insertionCaretRect)
        XCTAssertLessThanOrEqual(revealedCursor.maxX, revealed.presentedSnapshot.clipRect.maxX + 0.5)
        XCTAssertLessThanOrEqual(revealedCursor.maxY, revealed.presentedSnapshot.clipRect.maxY + 0.5)
        XCTAssertLessThanOrEqual(revealedCaret.maxX, revealed.presentedSnapshot.clipRect.maxX + 0.5)
        XCTAssertLessThanOrEqual(revealedCaret.maxY, revealed.presentedSnapshot.clipRect.maxY + 0.5)

        let col150Rect = try XCTUnwrap(revealed.presentedSnapshot.characterRect(absoluteRow: 30, column: 150))
        let hit = try XCTUnwrap(revealed.presentedSnapshot.hitTest(point: TerminalPoint(x: col150Rect.minX + 1.0, y: col150Rect.minY + 1.0)))
        XCTAssertEqual(hit.column, 150)
        XCTAssertEqual(hit.absoluteRow, 30)
    }

    func testCrossLayoutHeightShrinkDECDWLFontChangeAndLogicalAnchorMovement() {
        let model = TerminalRowModel()
        let insets = TerminalEdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6)

        // 1. Height-only shrink (600pt -> 300pt) with UNCHANGED cellMetrics and contentInsets:
        //    must recompute vertical row origin from currentLayout rather than reusing tallSnap's rowOriginYPixels.
        var tallPres = TerminalRenderFixtureBuilder.makePresentation(
            cols: 48, rows: 36, scale: 3.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0
        )
        tallPres.transform.drawableSize = TerminalPixelSize(width: 1170, height: 1800) // 390x600 pt
        tallPres.transform.contentInsets = insets
        tallPres.transform.minViewportScale = 9.0 / 13.0
        let row35Anchor = TerminalInputAnchor(col: 10, bufferRow: 35, viewportRow: 35, isPendingWrap: false, isCursorVisible: true)
        let tallFrame = TerminalRenderFixtureBuilder.makeFrame(
            lines: [String](repeating: String(repeating: "x", count: 160), count: 48),
            cols: 160, rows: 48, cursor: TerminalFrameCursor(col: 10, row: 35), inputAnchor: row35Anchor
        )
        let tallSnap = model.buildScene(frame: tallFrame, presentation: tallPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 1).presentedSnapshot
        XCTAssertEqual(
            MobileTerminalViewportGeometry.panOffsetToRevealLogicalInsertionPoint(
                in: tallSnap, currentLayout: tallSnap.layout,
                currentClipRect: tallSnap.clipRect, currentTransform: tallSnap.layout.viewportTransform,
                gridCols: 160, gridRows: 48
            ).y,
            0.0,
            accuracy: 0.5
        )

        let shortLayout = TerminalLayoutSnapshot(
            revision: 2, drawableSize: TerminalPixelSize(width: 1170, height: 900), scale: 3.0,
            cellMetrics: tallSnap.layout.cellMetrics, columns: 48, rows: 18,
            contentInsets: insets, subrowOffset: 0
        )
        let shortClip = shortLayout.effectiveClipRect(transformClip: nil)
        let shortTF = TerminalViewportTransform.compute(
            gridCols: 160, gridRows: 48, cellWidthPoints: 8.0, cellHeightPoints: 16.0,
            viewportBoundsPoints: shortLayout.viewportBoundsPoints, contentInsets: insets,
            minViewportScale: 9.0 / 13.0, manualViewportScale: nil, requestedPanOffset: .zero
        )
        let shortPan = MobileTerminalViewportGeometry.panOffsetToRevealLogicalInsertionPoint(
            in: tallSnap, currentLayout: shortLayout, currentClipRect: shortClip,
            currentTransform: shortTF, gridCols: 160, gridRows: 48
        )
        XCTAssertGreaterThan(shortPan.y, 100.0)
        let shortRevealedTF = TerminalViewportTransform.compute(
            gridCols: 160, gridRows: 48, cellWidthPoints: 8.0, cellHeightPoints: 16.0,
            viewportBoundsPoints: shortLayout.viewportBoundsPoints, contentInsets: insets,
            minViewportScale: 9.0 / 13.0, manualViewportScale: nil, requestedPanOffset: shortPan
        )
        let row35ViewRect = shortRevealedTF.gridToView(shortLayout.cellRectPoints(viewportRow: 35, column: 10, columnSpan: 1))
        XCTAssertLessThanOrEqual(row35ViewRect.maxY, shortClip.maxY + 0.5)

        // 2. DECDWL double-width line across a font metric change (8x16 -> 12x22):
        //    col 40 fits inside 390pt when single-width (pan.x == 0), but overflows when double-width (pan.x > 100).
        var decPres = TerminalRenderFixtureBuilder.makePresentation(
            cols: 48, rows: 18, scale: 3.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0
        )
        decPres.transform.drawableSize = TerminalPixelSize(width: 1170, height: 900)
        decPres.transform.contentInsets = insets
        decPres.transform.minViewportScale = 9.0 / 13.0
        let col40Anchor = TerminalInputAnchor(col: 40, bufferRow: 2, viewportRow: 2, isPendingWrap: false, isCursorVisible: true)
        let singleFrame = TerminalRenderFixtureBuilder.makeFrame(
            lines: [String](repeating: String(repeating: "w", count: 120), count: 24),
            cols: 120, rows: 24, cursor: TerminalFrameCursor(col: 40, row: 2), inputAnchor: col40Anchor
        )
        var doubleFrame = singleFrame
        doubleFrame.lines[2].renderMode = .doubleWidth
        let singleSnap = model.buildScene(frame: singleFrame, presentation: decPres, sessionID: 2, bindingGeneration: 1, sceneRevision: 1).presentedSnapshot
        let doubleSnap = model.buildScene(frame: doubleFrame, presentation: decPres, sessionID: 3, bindingGeneration: 1, sceneRevision: 1).presentedSnapshot

        let largerMetrics = TerminalCellMetrics(
            widthPoints: 12.0, heightPoints: 22.0, scale: 3.0,
            baselinePoints: 17.0, underlineThicknessPoints: 1.0, underlineOffsetPoints: 2.0
        )
        let largerLayout = TerminalLayoutSnapshot(
            revision: 3, drawableSize: TerminalPixelSize(width: 1170, height: 900), scale: 3.0,
            cellMetrics: largerMetrics, columns: 31, rows: 13, contentInsets: insets, subrowOffset: 0
        )
        let largerClip = largerLayout.effectiveClipRect(transformClip: nil)
        let largerTF = TerminalViewportTransform.compute(
            gridCols: 120, gridRows: 24, cellWidthPoints: 12.0, cellHeightPoints: 22.0,
            viewportBoundsPoints: largerLayout.viewportBoundsPoints, contentInsets: insets,
            minViewportScale: 9.0 / 18.0, manualViewportScale: nil, requestedPanOffset: .zero
        )
        let singlePan = MobileTerminalViewportGeometry.panOffsetToRevealLogicalInsertionPoint(
            in: singleSnap, currentLayout: largerLayout, currentClipRect: largerClip,
            currentTransform: largerTF, gridCols: 120, gridRows: 24
        )
        let doublePan = MobileTerminalViewportGeometry.panOffsetToRevealLogicalInsertionPoint(
            in: doubleSnap, currentLayout: largerLayout, currentClipRect: largerClip,
            currentTransform: largerTF, gridCols: 120, gridRows: 24
        )
        XCTAssertEqual(singlePan.x, 0.0, accuracy: 0.5)
        XCTAssertGreaterThan(doublePan.x, 100.0)

        // 3. Logical insertion-anchor movement ignores cursor visibility toggles.
        let visible = TerminalInputAnchor(col: 10, bufferRow: 2, viewportRow: 2, isPendingWrap: false, isCursorVisible: true)
        let hiddenSamePos = TerminalInputAnchor(col: 10, bufferRow: 2, viewportRow: 2, isPendingWrap: false, isCursorVisible: false)
        let hiddenMoved = TerminalInputAnchor(col: 149, bufferRow: 29, viewportRow: 29, isPendingWrap: false, isCursorVisible: false)
        let pendingWrapSameCol = TerminalInputAnchor(col: 10, bufferRow: 2, viewportRow: 2, isPendingWrap: true, isCursorVisible: true)
        XCTAssertTrue(MobileTerminalViewportGeometry.hasLogicalInsertionAnchorMoved(from: nil, to: visible))
        XCTAssertFalse(MobileTerminalViewportGeometry.hasLogicalInsertionAnchorMoved(from: visible, to: hiddenSamePos))
        XCTAssertFalse(MobileTerminalViewportGeometry.hasLogicalInsertionAnchorMoved(from: hiddenSamePos, to: visible))
        XCTAssertTrue(MobileTerminalViewportGeometry.hasLogicalInsertionAnchorMoved(from: visible, to: hiddenMoved))
        XCTAssertTrue(MobileTerminalViewportGeometry.hasLogicalInsertionAnchorMoved(from: visible, to: pendingWrapSameCol))
    }
}
