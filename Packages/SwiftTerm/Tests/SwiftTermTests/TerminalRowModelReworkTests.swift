import XCTest
@testable import SwiftTerm

final class TerminalRowModelReworkTests: XCTestCase {
    // MARK: - S3: Unified Geometry Mapping (DEC Double-Width/Height, Tail, Overscan, 1x/2x <= 1px)

    func testUnifiedGeometryDECDoubleWidthTailOverscanAndCrossScaleParity() throws {
        let model = TerminalRowModel()
        for scale in [1.0, 2.0] {
            var presentation = TerminalRenderFixtureBuilder.makePresentation(
                cols: 12,
                rows: 4,
                scale: scale,
                cellWidthPoints: 8.3,
                cellHeightPoints: 16.7,
                layoutRevision: UInt64(scale * 100),
                subrowOffset: 3.5
            )
            presentation.transform.contentInsets = TerminalEdgeInsets(top: 5.0, leading: 7.0, bottom: 3.0, trailing: 4.0)
            // Ensure drawable accommodates grid + insets so 12x4 renders unscaled at 1:1.
            let paddedDrawable = TerminalPixelSize(
                width: Int(((12.0 * 8.3 + 11.0) * scale).rounded()),
                height: Int(((4.0 * 16.7 + 8.0) * scale).rounded())
            )
            presentation.layout.layout.drawableSize = paddedDrawable
            presentation.transform.drawableSize = paddedDrawable
            // Keep custom clip wide enough to include tail col 11 (`7.0 + 12 * 8.3 = 106.6`) while testing non-zero origin & bottom clipping.
            let customClip = TerminalRect(x: 4.0, y: 2.0, width: 104.0, height: 64.0)
            presentation.transform.clipRect = customClip

            var frame = TerminalRenderFixtureBuilder.makeFrame(
                lines: ["overscanTop", "ABCDEFGHIJKL", "DOUBLE", "TOP_DH", "BOT_DH", "overscanBot"],
                cols: 12,
                rows: 4,
                firstLineAbsoluteIndex: 9,
                scrollTopLine: 10,
                scrollBottomLine: 10,
                cursor: TerminalFrameCursor(col: 2, row: 1),
                inputAnchor: TerminalInputAnchor(col: 2, bufferRow: 11, viewportRow: 1, isPendingWrap: false, isCursorVisible: true),
                selection: TerminalSelectionRange(startRow: 11, startCol: 1, endRow: 11, endCol: 4)
            )
            frame.lines[2].renderMode = .doubleWidth
            frame.lines[3].renderMode = .doubledTop
            frame.lines[4].renderMode = .doubledDown
            frame.lines[2].hyperlinks = [1: "https://dec.example", 2: "https://dec.example"]

            let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: UInt64(scale))
            let snapshot = scene.presentedSnapshot
            let drawableH = Double(scene.layout.drawableSize.height)

            // 1. Verify DEC double-width cell geometry matches GPU cursor quad within <= 1 physical pixel!
            let cursor = try XCTUnwrap(scene.cursor)
            let charRect = try XCTUnwrap(snapshot.characterRect(absoluteRow: 11, column: 2))
            XCTAssertEqual(cursor.cursorRectPoints, charRect)
            XCTAssertEqual(charRect.width, 8.3 * 2.0, accuracy: 0.6, "DEC double-width cell must be 2x column width")

            let q = try XCTUnwrap(cursor.quads.first)
            let expectedX0Px = charRect.minX * scale
            let expectedX1Px = charRect.maxX * scale
            let expectedY0Px = drawableH - charRect.maxY * scale
            let expectedY1Px = drawableH - charRect.minY * scale
            XCTAssertEqual(Double(q.x0), expectedX0Px, accuracy: 1.0, "1x/2x drawing vs hit-test X0 error must be <= 1 px")
            XCTAssertEqual(Double(q.x1), expectedX1Px, accuracy: 1.0, "1x/2x drawing vs hit-test X1 error must be <= 1 px")
            XCTAssertEqual(Double(q.y0), expectedY0Px, accuracy: 1.0, "1x/2x drawing vs hit-test Y0 error must be <= 1 px")
            XCTAssertEqual(Double(q.y1), expectedY1Px, accuracy: 1.0, "1x/2x drawing vs hit-test Y1 error must be <= 1 px")

            // 2. Hit-test round-trip on normal tail columns, DEC double-width, and doubledTop/doubledDown.
            let tailRect = try XCTUnwrap(snapshot.characterRect(absoluteRow: 10, column: 11))
            let tailHit = try XCTUnwrap(snapshot.hitTest(point: TerminalPoint(x: tailRect.minX + 1.0, y: tailRect.minY + 2.0)))
            XCTAssertEqual(tailHit.absoluteRow, 10)
            XCTAssertEqual(tailHit.column, 11)

            let decHit = try XCTUnwrap(snapshot.hitTest(point: TerminalPoint(x: charRect.minX + charRect.width * 0.5, y: charRect.minY + 2.0)))
            XCTAssertEqual(decHit.absoluteRow, 11)
            XCTAssertEqual(decHit.column, 2)
            XCTAssertEqual(decHit.hyperlink, "https://dec.example")

            // Reverse drag across DEC double-width cols 3 -> 1 normalizes cleanly.
            let col3Rect = try XCTUnwrap(snapshot.characterRect(absoluteRow: 11, column: 3))
            let col1Rect = try XCTUnwrap(snapshot.characterRect(absoluteRow: 11, column: 1))
            let hit3 = try XCTUnwrap(snapshot.hitTest(point: TerminalPoint(x: col3Rect.minX + 2, y: col3Rect.minY + 2)))
            let hit1 = try XCTUnwrap(snapshot.hitTest(point: TerminalPoint(x: col1Rect.minX + 2, y: col1Rect.minY + 2)))
            let revReq = snapshot.makeAnchoredSelectionRequest(from: hit3, to: hit1)
            XCTAssertTrue(revReq.isReverseDrag)
            XCTAssertEqual(revReq.startCol, 1)
            XCTAssertEqual(revReq.endCol, 4)

            // 3. Overscan lines exist in snapshot with unified lineTransform; handles, links, and a11y obey clipRect.
            XCTAssertNotNil(snapshot.characterRect(absoluteRow: 9, column: 0), "Top overscan row must map cleanly")
            XCTAssertNotNil(snapshot.characterRect(absoluteRow: 14, column: 0), "Bottom overscan row must map cleanly")

            let handles = try XCTUnwrap(snapshot.selectionHandleRects())
            XCTAssertLessThan(handles.start.minX, handles.end.maxX)
            XCTAssertGreaterThanOrEqual(handles.start.minX, snapshot.clipRect.minX - 0.5)
            XCTAssertLessThanOrEqual(handles.end.maxX, snapshot.clipRect.maxX + 0.5)

            let link = try XCTUnwrap(snapshot.hyperlinkRects(atAbsoluteRow: 11, column: 2))
            XCTAssertEqual(link.url, "https://dec.example")
            XCTAssertEqual(link.rects.count, 1)
            XCTAssertGreaterThan(link.rects[0].width, 8.3 * 2.0, "2 double-width cells span > 2x single cell width")

            let a11yFrame = try XCTUnwrap(snapshot.accessibilityLineFrame(forAbsoluteRow: 11))
            XCTAssertGreaterThanOrEqual(a11yFrame.minX, snapshot.clipRect.minX - 0.5)
            XCTAssertLessThanOrEqual(a11yFrame.maxX, snapshot.clipRect.maxX + 0.5)
        }
    }

    func testIMEBottomLineWrapAndPendingWrapStayStrictlyInsideViewportClip() throws {
        let model = TerminalRowModel()
        let ime = TerminalIMEComposition(text: "中文包装ABC", selectedUTF16Range: 0..<2, insertionUTF16Offset: 7)
        let presentation = TerminalRenderFixtureBuilder.makePresentation(
            cols: 10, rows: 4, scale: 2.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0, ime: ime
        )

        // 1. Bottom viewport row (row 3) near right edge (col 8): wraps onto a second line that must shift up inside viewport!
        let bottomWrapAnchor = TerminalInputAnchor(col: 8, bufferRow: 3, viewportRow: 3, isPendingWrap: false, isCursorVisible: true)
        let frame1 = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["r0", "r1", "r2", "01234567"], cols: 10, rows: 4, cursor: nil, inputAnchor: bottomWrapAnchor
        )
        let scene1 = model.buildScene(frame: frame1, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let clip = scene1.presentedSnapshot.clipRect
        let geom1 = try XCTUnwrap(scene1.presentedSnapshot.preeditGeometry)
        XCTAssertGreaterThanOrEqual(geom1.pillRect.minY, clip.minY - 0.5)
        XCTAssertLessThanOrEqual(geom1.pillRect.maxY, clip.maxY + 0.5, "Wrapped bottom-line IME pill must NEVER clip outside viewport")
        XCTAssertLessThanOrEqual(geom1.insertionCaretRect.maxY, clip.maxY + 0.5)
        XCTAssertLessThanOrEqual(geom1.insertionCaretRect.maxX, clip.maxX + 0.5)
        for seg in geom1.segments {
            XCTAssertGreaterThanOrEqual(seg.rect.minY, clip.minY - 0.5)
            XCTAssertLessThanOrEqual(seg.rect.maxY, clip.maxY + 0.5)
        }

        // 2. Bottom viewport row with `isPendingWrap == true`: must stay inside viewport instead of landing at row 4!
        let pendingAnchor = TerminalInputAnchor(col: 9, bufferRow: 3, viewportRow: 3, isPendingWrap: true, isCursorVisible: true)
        let frame2 = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["r0", "r1", "r2", "0123456789"], cols: 10, rows: 4, cursor: nil, inputAnchor: pendingAnchor
        )
        let scene2 = model.buildScene(frame: frame2, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        let geom2 = try XCTUnwrap(scene2.presentedSnapshot.preeditGeometry)
        XCTAssertLessThanOrEqual(geom2.pillRect.maxY, clip.maxY + 0.5, "Pending-wrap IME on bottom row must NEVER land below viewport")
        XCTAssertLessThanOrEqual(geom2.insertionCaretRect.maxY, clip.maxY + 0.5)
    }

    // MARK: - S4: Explicit OSC Colors Equal to Default/Theme RGB Honored Even Under increasedContrast

    func testExplicitOSCColorsMatchingDefaultRGBHonoredVerbatimUnderLightThemeAndIncreasedContrast() {
        var presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 12, rows: 2, scale: 2.0)
        presentation.appearance.defaultBackground = TerminalFrameColor(red8: 250, green8: 250, blue8: 245) // Light theme bg
        presentation.appearance.defaultForeground = TerminalFrameColor(red8: 120, green8: 120, blue8: 125) // Low-contrast gray
        presentation.appearance.cursorColor = TerminalFrameColor(red8: 0, green8: 120, blue8: 255)
        presentation.accessibility.increasedContrast = true

        // Default source -> resolves to Light theme + increasedContrast boost (>= 7.0:1 contrast).
        let defaultPalette = TerminalFramePalette.default
        let defaultResolver = TerminalColorResolver(
            palette: defaultPalette,
            appearance: presentation.appearance,
            accessibility: presentation.accessibility,
            reverseVideo: false
        )
        let lightBg = MetalColorSpace.linearColor(from: presentation.appearance.defaultBackground, alpha: 1.0)
        let rawLightFg = MetalColorSpace.linearColor(from: presentation.appearance.defaultForeground, alpha: 1.0)
        XCTAssertEqual(defaultResolver.effectiveDefaultBackground, lightBg)
        XCTAssertNotEqual(defaultResolver.effectiveDefaultForeground, rawLightFg, "increasedContrast must boost low-contrast default fg")
        XCTAssertGreaterThanOrEqual(MetalColorSpace.contrastRatio(defaultResolver.effectiveDefaultForeground, lightBg), 7.0)

        // Explicit OSC 10/11/12 set to EXACT `TerminalFrameColor.defaultForeground` / `.defaultBackground` / theme cursor:
        // MUST render verbatim without falling back to Light theme AND without increasedContrast rewriting!
        var explicitPalette = TerminalFramePalette.default
        explicitPalette.revision = 2
        explicitPalette.foreground = .defaultForeground
        explicitPalette.background = .defaultBackground
        explicitPalette.cursor = presentation.appearance.cursorColor
        explicitPalette.foregroundSource = .explicit
        explicitPalette.backgroundSource = .explicit
        explicitPalette.cursorSource = .explicit

        let explicitResolver = TerminalColorResolver(
            palette: explicitPalette,
            appearance: presentation.appearance,
            accessibility: presentation.accessibility,
            reverseVideo: false
        )
        XCTAssertEqual(
            explicitResolver.effectiveDefaultForeground,
            MetalColorSpace.linearColor(from: .defaultForeground, alpha: 1.0),
            "Explicit OSC 10 matching defaultForeground sentinel must NOT be rewritten by Light theme or increasedContrast"
        )
        XCTAssertEqual(
            explicitResolver.effectiveDefaultBackground,
            MetalColorSpace.linearColor(from: .defaultBackground, alpha: 1.0),
            "Explicit OSC 11 matching #000000 sentinel must NOT fall back to Light theme background"
        )
        XCTAssertEqual(
            explicitResolver.cursorColor,
            MetalColorSpace.linearColor(from: presentation.appearance.cursorColor, alpha: 1.0),
            "Explicit OSC 12 must render verbatim even when matching appearance cursorColor"
        )

        // Explicit OSC 10 set to exact low-contrast theme foreground RGB must ALSO bypass increasedContrast!
        var explicitThemeFgPalette = TerminalFramePalette.default
        explicitThemeFgPalette.revision = 3
        explicitThemeFgPalette.foreground = presentation.appearance.defaultForeground
        explicitThemeFgPalette.foregroundSource = .explicit
        let explicitThemeFgResolver = TerminalColorResolver(
            palette: explicitThemeFgPalette,
            appearance: presentation.appearance,
            accessibility: presentation.accessibility,
            reverseVideo: false
        )
        XCTAssertEqual(
            explicitThemeFgResolver.effectiveDefaultForeground,
            rawLightFg,
            "Explicit OSC 10 equal to theme default RGB must NEVER be rewritten by increasedContrast"
        )

        // Flipping source `.explicit -> .default` with IDENTICAL RGB invalidates row materialization with 0 reshapes!
        let model = TerminalRowModel()
        var frame = TerminalRenderFixtureBuilder.makeFrame(lines: ["Contrast"], cols: 12, rows: 2, palette: explicitPalette)
        let s1 = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let shapesAfter1 = model.underlyingShapeRowCallCount

        var revertedPalette = explicitPalette
        revertedPalette.revision = 3
        revertedPalette.foregroundSource = .default
        revertedPalette.backgroundSource = .default
        frame.palette = revertedPalette
        let s2 = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        XCTAssertNotEqual(s1.clearColor, s2.clearColor, "Flipping backgroundSource to .default must switch to Light theme bg")
        XCTAssertEqual(model.underlyingShapeRowCallCount, shapesAfter1, "Palette source flip must NOT re-shape rows")
    }

    // MARK: - S7: Shaping Cache Decoupling, Hidden Logical Cursor & LRU Zero-Cycle Dealloc

    func testSelectionSearchThemePaletteAccentHoverAndFocusInvokeZeroShapeRowCalls() throws {
        let model = TerminalRowModel()
        var presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 28, rows: 2, scale: 2.0)
        var frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["a => b https://airtty.dev"],
            cols: 28,
            rows: 2,
            cursor: TerminalFrameCursor(col: 0, row: 0)
        )
        frame.lines[0].hyperlinks = Dictionary(uniqueKeysWithValues: (7..<25).map { ($0, "https://airtty.dev") })

        let baseScene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let shapeBaseline = model.underlyingShapeRowCallCount
        let ctBaseline = model.underlyingCoreTextCreateCount
        let metricBaseline = model.metrics.shapedRows
        XCTAssertGreaterThan(shapeBaseline, 0)

        func assertZeroReshaping(_ step: String) {
            XCTAssertEqual(model.underlyingShapeRowCallCount, shapeBaseline, "shapeRow called during \(step)")
            XCTAssertEqual(model.underlyingCoreTextCreateCount, ctBaseline, "CoreText called during \(step)")
            XCTAssertEqual(model.metrics.shapedRows, metricBaseline, "metrics.shapedRows incremented during \(step)")
        }
        // Glyphs carry no column; locate one by its pen X inside the cell's pixel span.
        let cellWidthPx = Float(presentation.layout.layout.cellMetrics.widthPixels)
        func glyph(atColumn col: Int, in scene: TerminalRenderScene) -> TerminalPreparedGlyph? {
            let minX = Float(col) * cellWidthPx
            return scene.rows[0].content.glyphs.first { $0.originX >= minX && $0.originX < minX + cellWidthPx }
        }
        // Col 5 ('b') is selected but outside both search hits, so its ink is never search-adjusted.
        let plainCol = 5
        // Col 0 ('a') lies inside hitA, where the search readability rule may replace the ink.
        let highlightedCol = 0

        // 1. Selection add & drag
        frame.selection = TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 0, endCol: 6)
        let sSel = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        assertZeroReshaping("selection")
        XCTAssertTrue(sSel.rows[0].content.hasSelection)
        XCTAssertGreaterThan(sSel.rows[0].content.backgroundQuads.count, baseScene.rows[0].content.backgroundQuads.count)

        // 2. Search highlights + current hit switch
        let hitA = TerminalHighlightRange(startRow: 0, startCol: 0, endRow: 0, endCol: 4)
        let hitB = TerminalHighlightRange(startRow: 0, startCol: 7, endRow: 0, endCol: 12)
        frame.searchHighlights = [hitA, hitB]
        frame.currentSearchHighlight = hitB
        let sSearch = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 3)
        assertZeroReshaping("search highlights")
        XCTAssertGreaterThan(sSearch.rows[0].content.decorationQuads.count, baseScene.rows[0].content.decorationQuads.count)

        // 3. Dark -> Light theme switch
        presentation.appearance.appearanceRevision = 2
        presentation.appearance.defaultBackground = .white
        presentation.appearance.defaultForeground = .black
        let sLight = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 4)
        assertZeroReshaping("theme switch")
        // Same overlays before and after, so any ink change outside the hits comes from the theme alone.
        XCTAssertNotNil(glyph(atColumn: plainCol, in: sLight))
        XCTAssertNotEqual(glyph(atColumn: plainCol, in: sLight)?.color, glyph(atColumn: plainCol, in: sSearch)?.color)

        // 4. OSC palette change
        frame.palette.revision += 1
        frame.palette.foreground = TerminalFrameColor(red8: 10, green8: 200, blue8: 30)
        frame.palette.foregroundSource = .explicit
        let sPal = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 5)
        assertZeroReshaping("OSC palette change")
        let paletteInk = MetalColorSpace.linearColor(from: frame.palette.foreground, alpha: 1.0)
        let plainGlyph = try XCTUnwrap(glyph(atColumn: plainCol, in: sPal))
        XCTAssertEqual(plainGlyph.color, paletteInk, "OSC palette foreground applies immediately outside search hits")
        // Inside a hit the ink must stay readable on the composited fill (WCAG 4.5:1). The green ink
        // is below that on this fill, so this also proves the readability rule actually engaged.
        let hitGlyph = try XCTUnwrap(glyph(atColumn: highlightedCol, in: sPal))
        // A neutral grey whose relative luminance equals the glyph's composited background luminance.
        func contrast(_ ink: TerminalLinearColor, againstLuminance fill: Float) -> Float {
            MetalColorSpace.contrastRatio(ink, TerminalLinearColor(r: fill, g: fill, b: fill, a: 1))
        }
        XCTAssertLessThan(contrast(paletteInk, againstLuminance: hitGlyph.backgroundLuminance), 4.5)
        XCTAssertGreaterThanOrEqual(contrast(hitGlyph.color, againstLuminance: hitGlyph.backgroundLuminance), 4.5)

        // 5. System accentColor change + hovered link with modifier active
        let neonAccent = TerminalFrameColor(red8: 255, green8: 40, blue8: 180)
        presentation.appearance.appearanceRevision = 3
        presentation.appearance.accentColor = neonAccent
        presentation.interaction.interactionRevision = 2
        presentation.interaction.hoveredLink = TerminalHoveredLink(absoluteRow: 0, columns: 7..<25, url: "https://airtty.dev")
        presentation.interaction.linkModifierActive = true
        let sHover = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 6)
        assertZeroReshaping("accentColor & hovered link")
        let expectedAccent = MetalColorSpace.linearColor(from: neonAccent, alpha: 1.0)
        XCTAssertEqual(sHover.accentColor, expectedAccent)
        XCTAssertTrue(sHover.rows[0].content.decorationQuads.contains { $0.color == expectedAccent })

        // 6. Focus / cursor blink change (clear selection/search)
        frame.selection = nil
        frame.searchHighlights = []
        frame.currentSearchHighlight = nil
        presentation.interaction.interactionRevision = 3
        presentation.interaction.isFocused = false
        _ = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 7)
        assertZeroReshaping("focus / blink change")
    }

    func testHiddenCursorStillBreaksLigaturesUsingIndependentInputAnchor() {
        let model = TerminalRowModel()
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 20, rows: 2, scale: 2.0)

        // Cursor is hidden (`frame.cursor == nil`), while logical `inputAnchor` sits on `=` of `=>` at col 2!
        var frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["a => b"],
            cols: 20,
            rows: 2,
            cursor: nil,
            inputAnchor: TerminalInputAnchor(col: 2, bufferRow: 0, viewportRow: 0, isPendingWrap: false, isCursorVisible: false)
        )
        let sBroken = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        XCTAssertNil(sBroken.cursor)
        XCTAssertEqual(sBroken.rows[0].content.ligatureBreakColumns, 2..<4, "Hidden cursor MUST still break ligatures at logical inputAnchor")

        // Moving logical inputAnchor off the operator restores ligature.
        frame.inputAnchor.col = 0
        let sRestored = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        XCTAssertNil(sRestored.rows[0].content.ligatureBreakColumns)
    }

    func testRowCacheLRUHasZeroRetainCyclesAndDeallocatesCleanly() {
        weak var weakModel: TerminalRowModel?
        weak var weakRow: TerminalPreparedRow?
        do {
            let model = TerminalRowModel(maxCacheEntries: 3)
            weakModel = model
            let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 16, rows: 2, scale: 2.0)
            for batch in 0..<4 {
                let frame = TerminalRenderFixtureBuilder.makeFrame(
                    lines: ["Row \(batch)A", "Row \(batch)B"],
                    cols: 16,
                    rows: 2,
                    identityBase: UInt64(100 + batch * 10)
                )
                let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: UInt64(batch + 1))
                if batch == 3 {
                    weakRow = scene.rows[0].content
                }
            }
            XCTAssertNotNil(weakRow)
            XCTAssertGreaterThan(model.metrics.rowCacheEvictions, 0)
        }
        XCTAssertNil(weakModel, "TerminalRowModel must deallocate without LRU retain cycles")
        XCTAssertNil(weakRow, "Cached TerminalPreparedRow must deallocate cleanly once model is released")
    }

    // MARK: - S9: reduceMotion & accentColor Consumers (Zero Re-Shaping)

    func testReduceMotionSnapsSubrowDisablesBlinkAndAccentColorUpdatesIMEWithoutReshaping() throws {
        let model = TerminalRowModel()
        let ime = TerminalIMEComposition(text: "你好", selectedUTF16Range: 0..<1, insertionUTF16Offset: 1)
        let accent1 = TerminalFrameColor(red8: 10, green8: 130, blue8: 255)
        let accent2 = TerminalFrameColor(red8: 255, green8: 90, blue8: 20)

        var presentation = TerminalRenderFixtureBuilder.makePresentation(
            cols: 20, rows: 4, scale: 2.0, subrowOffset: 6.5, isFocused: true, ime: ime
        )
        presentation.appearance.accentColor = accent1
        presentation.accessibility.reduceMotion = true

        let frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["Motion test", "Line 2"],
            cols: 20,
            rows: 4,
            cursor: TerminalFrameCursor(col: 2, row: 0)
        )
        let s1 = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let shapesAfter1 = model.underlyingShapeRowCallCount
        XCTAssertTrue(s1.prefersReducedMotion)
        XCTAssertEqual(s1.layout.subrowOffset, 0.0, accuracy: 1e-6, "reduceMotion must snap subrowOffset to 0")
        XCTAssertEqual(s1.cursor?.blinks, false, "reduceMotion must disable blinking cursor")

        // updateTransform also honors reduceMotion (subrowOffset stays snapped to 0 & allowSubpixel == false).
        let t2 = TerminalTransformPresentation(
            transformRevision: 2,
            drawableSize: presentation.transform.drawableSize,
            subrowOffset: 7.25
        )
        let sTransformed = model.updateTransform(for: s1, transform: t2, sceneRevision: 2)
        XCTAssertEqual(sTransformed.layout.subrowOffset, 0.0, accuracy: 1e-6)
        XCTAssertEqual(sTransformed.cursor?.blockGlyphs.first?.allowSubpixel, false)

        // Changing accentColor updates IME caret/underline quad color with ZERO row reshaping!
        presentation.appearance.appearanceRevision = 2
        presentation.appearance.accentColor = accent2
        let s2 = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 3)
        XCTAssertEqual(model.underlyingShapeRowCallCount, shapesAfter1)
        let expectedAccent2 = MetalColorSpace.linearColor(from: accent2, alpha: 1.0)
        XCTAssertEqual(s2.accentColor, expectedAccent2)
        let imeQuads = try XCTUnwrap(s2.preeditOverlay?.quads)
        XCTAssertTrue(imeQuads.contains { $0.color == expectedAccent2 }, "IME underline/caret must consume system accentColor")
    }
}
