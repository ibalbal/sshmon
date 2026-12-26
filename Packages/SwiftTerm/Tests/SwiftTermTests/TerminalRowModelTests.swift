import XCTest
#if canImport(CoreText)
import CoreText
#endif
@testable import SwiftTerm

final class TerminalRowModelTests: XCTestCase {
    // MARK: - Bounded LRU Cache Order & Eviction

    func testRowCacheBoundedLRUHitMissReaccessAndEviction() {
        let model = TerminalRowModel(maxCacheEntries: 3)
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 20, rows: 2, scale: 2.0)

        // Build frame with rows A (id 100) and B (id 101) -> 2 misses, cache = [B, A].
        let frameAB = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["Row A", "Row B"], cols: 20, rows: 2, identityBase: 100
        )
        let scene1 = model.buildScene(frame: frameAB, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        XCTAssertEqual(model.metrics.rowCacheMisses, 2)
        XCTAssertEqual(model.metrics.rowCacheHits, 0)
        XCTAssertEqual(model.metrics.cachedRowCount, 2)
        XCTAssertEqual(model.metrics.shapedRows, 2)

        // Re-build with A only -> promotes A to MRU: cache = [A, B].
        let frameA = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["Row A"], cols: 20, rows: 2, identityBase: 100
        )
        let scene2 = model.buildScene(frame: frameA, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        XCTAssertEqual(model.metrics.rowCacheHits, 1)
        XCTAssertTrue(scene2.rows[0].content === scene1.rows[0].content, "Cache hit must reuse exact TerminalPreparedRow instance")

        // Insert C (id 200) and D (id 201) -> capacity 3 evicts LRU B (id 101), keeping [D, C, A].
        let frameCD = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["Row C", "Row D"], cols: 20, rows: 2, identityBase: 200
        )
        _ = model.buildScene(frame: frameCD, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 3)
        XCTAssertEqual(model.metrics.cachedRowCount, 3)
        XCTAssertEqual(model.metrics.rowCacheEvictions, 1)

        // A (id 100) was promoted so it MUST still hit!
        _ = model.buildScene(frame: frameA, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 4)
        XCTAssertEqual(model.metrics.rowCacheHits, 2)

        // Counterexample (2): Evicted B (id 101) rebuilds cleanly even when dirtyLines is EMPTY!
        var frameBNotDirty = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["Row B"], cols: 20, rows: 2, identityBase: 101, dirtyAll: false
        )
        frameBNotDirty.dirtyLines = IndexSet()
        let shapedBeforeB = model.metrics.shapedRows
        let sceneB = model.buildScene(frame: frameBNotDirty, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 5)
        XCTAssertEqual(model.metrics.shapedRows, shapedBeforeB + 1, "Evicted row must rebuild even with empty dirtyLines")
        XCTAssertFalse(sceneB.rows[0].content.glyphs.isEmpty)
        XCTAssertEqual(model.metrics.cachedRowCount, 3, "LRU cache must remain strictly bounded")

        // invalidateAll clears cache and forces fresh rebuild.
        model.invalidateAll()
        XCTAssertEqual(model.metrics.cachedRowCount, 0)
        _ = model.buildScene(frame: frameA, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 6)
        XCTAssertEqual(model.metrics.cachedRowCount, 1)
    }

    // MARK: - Counterexamples (1), (3), (4)

    func testCounterexample1CursorLeavesLigatureWithEmptyDirtyLinesRestoresLigature() {
        let model = TerminalRowModel(maxCacheEntries: 64)
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 20, rows: 3, scale: 2.0)

        // Cursor sits on `=` of `=>` on row 0 (col 2).
        var frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["a => b", "plain"],
            cols: 20,
            rows: 3,
            cursor: TerminalFrameCursor(col: 2, row: 0),
            dirtyAll: true
        )
        let sceneBroken = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        XCTAssertEqual(sceneBroken.rows[0].content.ligatureBreakColumns, 2..<4)

        // Now move cursor away to row 1 (col 0) with `dirtyLines` EMPTY and identical line identities!
        frame.cursor = TerminalFrameCursor(col: 0, row: 1)
        frame.inputAnchor = TerminalInputAnchor(col: 0, bufferRow: 1, viewportRow: 1, isPendingWrap: false, isCursorVisible: true)
        frame.dirtyLines = IndexSet()

        let shapedBefore = model.metrics.shapedRows
        let sceneRestored = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        XCTAssertNil(sceneRestored.rows[0].content.ligatureBreakColumns, "Row 0 must restore ligature when cursor leaves even with empty dirtyLines")
        XCTAssertEqual(model.metrics.shapedRows, shapedBefore + 1, "Only row 0 invalidated; row 1 plain text hit cache")
        XCTAssertTrue(sceneRestored.rows[1].content === sceneBroken.rows[1].content)
    }

    func testCounterexample3PreparedRowsContainOnlyLogicalKeysNoAtlasUV() {
        let model = TerminalRowModel()
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 20, rows: 2, scale: 2.0)
        let frame = TerminalRenderFixtureBuilder.makeFrame(lines: ["ABC ─█"], cols: 20, rows: 2)
        let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)

        var sawFontGlyph = false
        var sawProcedural = false
        for glyph in scene.rows[0].content.glyphs {
            switch glyph.key {
            #if canImport(CoreText)
            case .fontGlyph(let glyphFont, let scaleMilli, _):
                XCTAssertFalse((CTFontCopyPostScriptName(glyphFont.ctFont) as String).isEmpty)
                XCTAssertEqual(scaleMilli, 2000)
                sawFontGlyph = true
            #endif
            case .procedural(let cp, let w, let h, _, let scaleMilli, _):
                XCTAssertTrue(cp == 0x2500 || cp == 0x2588)
                XCTAssertGreaterThan(w, 0)
                XCTAssertGreaterThan(h, 0)
                XCTAssertEqual(scaleMilli, 2000)
                sawProcedural = true
            }
        }
        XCTAssertTrue(sawFontGlyph)
        XCTAssertTrue(sawProcedural)
    }

    func testCounterexample4TransformOnlyFastPathZeroReshapesAndSynchronizesAllCoordinates() throws {
        let model = TerminalRowModel()
        let ime = TerminalIMEComposition(text: "你好", selectedUTF16Range: 0..<2, insertionUTF16Offset: 2)
        var presentation = TerminalRenderFixtureBuilder.makePresentation(
            cols: 20, rows: 4, scale: 2.0, subrowOffset: 0.0, isFocused: true, ime: ime
        )
        // Reserve room for the `(top: 4, leading: 5)` inset shift so the 20x4 grid stays 1:1 unscaled.
        let paddedDrawable = TerminalPixelSize(
            width: presentation.transform.drawableSize.width + 10,
            height: presentation.transform.drawableSize.height + 8
        )
        presentation.layout.layout.drawableSize = paddedDrawable
        presentation.transform.drawableSize = paddedDrawable
        let frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["Hello", "World", "Line2", "Line3"],
            cols: 20,
            rows: 4,
            cursor: TerminalFrameCursor(col: 1, row: 0)
        )

        let scene1 = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let shapedBefore = model.metrics.shapedRows
        let missesBefore = model.metrics.rowCacheMisses

        let nextTransform = TerminalTransformPresentation(
            transformRevision: 2,
            drawableSize: presentation.transform.drawableSize,
            subrowOffset: 6.0,
            contentInsets: TerminalEdgeInsets(top: 4.0, leading: 5.0, bottom: 0, trailing: 0)
        )
        let scene2 = model.updateTransform(for: scene1, transform: nextTransform, sceneRevision: 2)

        // ZERO reshaping & ZERO cache lookups!
        XCTAssertEqual(model.metrics.shapedRows, shapedBefore)
        XCTAssertEqual(model.metrics.rowCacheMisses, missesBefore)
        for i in scene1.rows.indices {
            XCTAssertTrue(scene2.rows[i].content === scene1.rows[i].content)
        }

        // deltaPtY = (4 - 6) - (0 - 0) = -2 pt; deltaPxY = +4 px; deltaPtX = +5 pt; deltaPxX = +10 px.
        XCTAssertEqual(scene2.rows[0].rowOriginYPixels - scene1.rows[0].rowOriginYPixels, 4.0, accuracy: 0.01)

        let c1 = try XCTUnwrap(scene1.cursor)
        let c2 = try XCTUnwrap(scene2.cursor)
        XCTAssertEqual(c2.cursorRectPoints.x - c1.cursorRectPoints.x, 5.0, accuracy: 0.01)
        XCTAssertEqual(c2.cursorRectPoints.y - c1.cursorRectPoints.y, -2.0, accuracy: 0.01)
        XCTAssertEqual(c2.quads[0].x0 - c1.quads[0].x0, 10.0, accuracy: 0.01)
        XCTAssertEqual(c2.quads[0].y0 - c1.quads[0].y0, 4.0, accuracy: 0.01)
        XCTAssertFalse(c2.blockGlyphs.isEmpty)
        XCTAssertEqual(c2.blockGlyphs[0].originX - c1.blockGlyphs[0].originX, 10.0, accuracy: 0.01)
        XCTAssertEqual(c2.blockGlyphs[0].originY - c1.blockGlyphs[0].originY, 4.0, accuracy: 0.01)
        XCTAssertTrue(c2.blockGlyphs[0].allowSubpixel)

        let p1 = try XCTUnwrap(scene1.preeditOverlay)
        let p2 = try XCTUnwrap(scene2.preeditOverlay)
        XCTAssertEqual(p2.geometry.pillRect.x - p1.geometry.pillRect.x, 5.0, accuracy: 0.01)
        XCTAssertEqual(p2.geometry.pillRect.y - p1.geometry.pillRect.y, -2.0, accuracy: 0.01)
        XCTAssertEqual(p2.geometry.insertionCaretRect.x - p1.geometry.insertionCaretRect.x, 5.0, accuracy: 0.01)
        XCTAssertEqual(p2.geometry.insertionCaretRect.y - p1.geometry.insertionCaretRect.y, -2.0, accuracy: 0.01)
        XCTAssertEqual(p2.quads[0].x0 - p1.quads[0].x0, 10.0, accuracy: 0.01)
        XCTAssertEqual(p2.quads[0].y0 - p1.quads[0].y0, 4.0, accuracy: 0.01)
        XCTAssertEqual(p2.glyphs[0].originX - p1.glyphs[0].originX, 10.0, accuracy: 0.01)
        XCTAssertEqual(p2.glyphs[0].originY - p1.glyphs[0].originY, 4.0, accuracy: 0.01)

        // Presented snapshot stays atomically synchronized.
        XCTAssertEqual(scene2.presentedSnapshot.visibleLines[0].lineRect.x, 5.0, accuracy: 0.01)
        XCTAssertEqual(scene2.presentedSnapshot.visibleLines[0].lineRect.y, -2.0, accuracy: 0.01)
        XCTAssertEqual(scene2.presentedSnapshot.preeditGeometry, p2.geometry)
        XCTAssertEqual(scene2.presentedSnapshot.insertionPointRect, p2.geometry.insertionCaretRect)
    }

    // MARK: - Font / Scale Rebuild From Existing Frame

    func testFontAndScaleChangeRebuildsLogicalKeysFromExistingFrame() {
        let model = TerminalRowModel()
        let frame = TerminalRenderFixtureBuilder.makeFrame(lines: ["Scale ─"], cols: 20, rows: 2)

        let p1 = TerminalRenderFixtureBuilder.makePresentation(cols: 20, rows: 2, scale: 1.0, layoutRevision: 1)
        let s1 = model.buildScene(frame: frame, presentation: p1, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)

        var p2 = TerminalRenderFixtureBuilder.makePresentation(cols: 20, rows: 2, scale: 3.0, layoutRevision: 2)
        p2.layout.font.pointSize = 16.0
        let s2 = model.buildScene(frame: frame, presentation: p2, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)

        XCTAssertFalse(s1.rows[0].content === s2.rows[0].content)
        #if canImport(CoreText)
        let fontKey1 = s1.rows[0].content.glyphs.compactMap { g -> (Double, Int)? in
            if case .fontGlyph(let font, let scaleMilli, _) = g.key {
                return (Double(CTFontGetSize(font.ctFont)), scaleMilli)
            }
            return nil
        }.first
        let fontKey2 = s2.rows[0].content.glyphs.compactMap { g -> (Double, Int)? in
            if case .fontGlyph(let font, let scaleMilli, _) = g.key {
                return (Double(CTFontGetSize(font.ctFont)), scaleMilli)
            }
            return nil
        }.first
        XCTAssertEqual(fontKey1?.0 ?? 0, 13.0, accuracy: 0.01)
        XCTAssertEqual(fontKey1?.1, 1000)
        XCTAssertEqual(fontKey2?.0 ?? 0, 16.0, accuracy: 0.01)
        XCTAssertEqual(fontKey2?.1, 3000)
        #endif

        let procScale2 = s2.rows[0].content.glyphs.compactMap { g -> Int? in
            if case .procedural(_, _, _, _, let sm, _) = g.key { return sm } else { return nil }
        }.first
        XCTAssertEqual(procScale2, 3000)
    }

    // MARK: - M2 Image Placements (Direct, Z-Order, UV Slice, Virtual Placeholders, Invalidation)

    func testM2DirectAndVirtualImagePlacementsZOrderUVAndInvalidation() {
        let model = TerminalRowModel()
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 10, rows: 4, scale: 2.0)

        let resUnder = TerminalRenderFixtureBuilder.makeRGBAImageResource(sourceGeneration: 1, resourceID: 10, revision: 1, width: 32, height: 64)
        let resOver = TerminalRenderFixtureBuilder.makeRGBAImageResource(sourceGeneration: 1, resourceID: 20, revision: 1, width: 32, height: 32)
        let resVirtual = TerminalRenderFixtureBuilder.makeRGBAImageResource(sourceGeneration: 1, resourceID: 30, revision: 1, width: 32, height: 32)

        let underPlacement = TerminalImagePlacement(
            id: 1, kind: .kittyDirect, resourceKey: resUnder.key,
            absoluteRow: 0, col: 1, cols: 2, rows: 2, zIndex: -5, preserveAspectRatio: false
        )
        let overPlacement = TerminalImagePlacement(
            id: 2, kind: .inline, resourceKey: resOver.key,
            absoluteRow: 0, col: 4, cols: 2, rows: 1, zIndex: 3, preserveAspectRatio: false
        )
        let virtualPlacement = TerminalImagePlacement(
            id: 3, kind: .kittyVirtual, resourceKey: resVirtual.key,
            kittyImageID: 7, kittyPlacementID: 1,
            absoluteRow: 0, col: 0, cols: 2, rows: 2, zIndex: 0, preserveAspectRatio: true
        )

        var frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["Row0", "Row1", "Row2"],
            cols: 10,
            rows: 4,
            images: TerminalFrameImages(
                sourceGeneration: 1,
                imageRevision: 1,
                placementRevision: 1,
                visiblePlacements: [overPlacement, underPlacement, virtualPlacement],
                resources: [
                    resUnder.key: resUnder,
                    resOver.key: resOver,
                    resVirtual.key: resVirtual
                ]
            )
        )

        // Put a Kitty Unicode placeholder cell (U+10EEEE) on row 2 col 0 with fg ansi256(7) -> imageId = 7!
        let phAttr = Attribute(fg: .ansi256(code: 7), bg: .defaultColor, style: .none, underlineStyle: .none, underlineColor: .ansi256(code: 1))
        var phCell = CharData(attribute: phAttr)
        phCell.setValue(code: Int32(KittyPlaceholder.baseScalar), size: 1)
        frame.lines[2].cells[0] = phCell

        let scene1 = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)

        // Row 0: top half of `underPlacement` (v = 0.5...1.0) and full `overPlacement` (v = 0.0...1.0).
        XCTAssertEqual(scene1.rows[0].content.underImages.count, 1)
        XCTAssertEqual(scene1.rows[0].content.underImages[0].resourceKey, resUnder.key)
        XCTAssertEqual(scene1.rows[0].content.underImages[0].uvY0, 0.5, accuracy: 1e-4)
        XCTAssertEqual(scene1.rows[0].content.underImages[0].uvY1, 1.0, accuracy: 1e-4)
        XCTAssertEqual(scene1.rows[0].content.overImages.count, 1)
        XCTAssertEqual(scene1.rows[0].content.overImages[0].resourceKey, resOver.key)

        // Row 1: bottom half of `underPlacement` (v = 0.0...0.5), no `overPlacement`.
        XCTAssertEqual(scene1.rows[1].content.underImages.count, 1)
        XCTAssertEqual(scene1.rows[1].content.underImages[0].uvY0, 0.0, accuracy: 1e-4)
        XCTAssertEqual(scene1.rows[1].content.underImages[0].uvY1, 0.5, accuracy: 1e-4)
        XCTAssertTrue(scene1.rows[1].content.overImages.isEmpty)

        // Row 2: Kitty virtual placeholder emitted into `placeholderImages`, NOT drawn as tofu glyph, NOT copied!
        XCTAssertEqual(scene1.rows[2].content.placeholderImages.count, 1)
        XCTAssertEqual(scene1.rows[2].content.placeholderImages[0].resourceKey, resVirtual.key)
        XCTAssertTrue(scene1.rows[2].content.placeholderImages[0].isPlaceholder)
        XCTAssertFalse(scene1.presentedSnapshot.visibleLines[2].text.unicodeScalars.contains { $0.value == KittyPlaceholder.baseScalar })

        // Same-ID image revision bump invalidates ONLY affected rows even with empty dirtyLines & same line identity!
        let resOverV2 = TerminalRenderFixtureBuilder.makeRGBAImageResource(sourceGeneration: 1, resourceID: 20, revision: 2, width: 32, height: 32)
        let overPlacementV2 = TerminalImagePlacement(
            id: 2, kind: .inline, resourceKey: resOverV2.key,
            absoluteRow: 0, col: 4, cols: 2, rows: 1, zIndex: 3, preserveAspectRatio: false
        )
        frame.dirtyLines = IndexSet()
        frame.images = TerminalFrameImages(
            sourceGeneration: 1,
            imageRevision: 2,
            placementRevision: 1,
            visiblePlacements: [overPlacementV2, underPlacement, virtualPlacement],
            resources: [
                resUnder.key: resUnder,
                resOverV2.key: resOverV2,
                resVirtual.key: resVirtual
            ]
        )
        let scene2 = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        XCTAssertEqual(scene2.rows[0].content.overImages[0].resourceKey, resOverV2.key)
        XCTAssertFalse(scene2.rows[0].content === scene1.rows[0].content, "Row 0 must invalidate on image revision bump")
        XCTAssertTrue(scene2.rows[1].content === scene1.rows[1].content, "Unaffected row 1 must stay cached")
        XCTAssertTrue(scene2.rows[2].content === scene1.rows[2].content, "Unaffected row 2 must stay cached")
    }

    func testVirtualPlaceholderPixelOffsetYShiftsDownwardMatchingDirectSlice() throws {
        let model = TerminalRowModel()
        let presentation = TerminalRenderFixtureBuilder.makePresentation(
            cols: 10, rows: 2, scale: 2.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0
        )
        let res = TerminalRenderFixtureBuilder.makeRGBAImageResource(
            sourceGeneration: 1, resourceID: 99, revision: 1, width: 16, height: 32
        )
        let direct = TerminalImagePlacement(
            id: 1, kind: .kittyDirect, resourceKey: res.key,
            absoluteRow: 0, col: 0, cols: 1, rows: 1,
            pixelOffsetX: 0, pixelOffsetY: 8, zIndex: 1, preserveAspectRatio: false
        )
        let virtual = TerminalImagePlacement(
            id: 2, kind: .kittyVirtual, resourceKey: res.key,
            kittyImageID: 7, kittyPlacementID: 1,
            absoluteRow: 1, col: 0, cols: 1, rows: 1,
            pixelOffsetX: 0, pixelOffsetY: 8, zIndex: 0, preserveAspectRatio: false
        )
        var frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["A", "B"], cols: 10, rows: 2,
            images: TerminalFrameImages(
                sourceGeneration: 1, imageRevision: 1, placementRevision: 1,
                visiblePlacements: [direct, virtual], resources: [res.key: res]
            )
        )
        let phAttr = Attribute(fg: .ansi256(code: 7), bg: .defaultColor, style: .none, underlineStyle: .none, underlineColor: .ansi256(code: 1))
        var phCell = CharData(attribute: phAttr)
        phCell.setValue(code: Int32(KittyPlaceholder.baseScalar), size: 1)
        frame.lines[1].cells[0] = phCell

        let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let directDraw = try XCTUnwrap(scene.rows[0].content.overImages.first)
        let virtualDraw = try XCTUnwrap(scene.rows[1].content.placeholderImages.first)

        // Both direct and virtual placements shift 8 px downward in a 32 px row: visible y = [0, 24], uvY = [0.25, 1.0].
        XCTAssertEqual(directDraw.rectY0, 0.0, accuracy: 0.01)
        XCTAssertEqual(directDraw.rectY1, 24.0, accuracy: 0.01)
        XCTAssertEqual(directDraw.uvY0, 0.25, accuracy: 1e-4)
        XCTAssertEqual(directDraw.uvY1, 1.0, accuracy: 1e-4)

        XCTAssertEqual(virtualDraw.rectY0, directDraw.rectY0, accuracy: 0.01)
        XCTAssertEqual(virtualDraw.rectY1, directDraw.rectY1, accuracy: 0.01)
        XCTAssertEqual(virtualDraw.uvY0, directDraw.uvY0, accuracy: 1e-4)
        XCTAssertEqual(virtualDraw.uvY1, directDraw.uvY1, accuracy: 1e-4)
    }

    func testDirectPlacementPreserveAspectRatioFlagOnlyDeferredWhenUnresolved() throws {
        let model = TerminalRowModel()
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 10, rows: 3, scale: 2.0)

        let knownRes = TerminalRenderFixtureBuilder.makeRGBAImageResource(
            sourceGeneration: 1, resourceID: 1, revision: 1, width: 64, height: 32
        )
        let unknownPNGKey = ImageResourceKey(sourceGeneration: 1, resourceID: 2, revision: 1)
        let unknownPNGRes = TerminalImageResource(
            key: unknownPNGKey, payload: .png(Data([0x89, 0x50, 0x4E, 0x47])), pixelWidth: 0, pixelHeight: 0
        )

        // 1. Explicit pixel box -> already resolved -> preserveAspectRatio must be false.
        let explicitBox = TerminalImagePlacement(
            id: 1, kind: .kittyDirect, resourceKey: knownRes.key,
            absoluteRow: 0, col: 0, cols: 2, rows: 1, pixelWidth: 28, pixelHeight: 20, preserveAspectRatio: true
        )
        // 2. Zero pixel box + known resource dims -> RowModel aspect-fits -> preserveAspectRatio must be false.
        let preFitted = TerminalImagePlacement(
            id: 2, kind: .inline, resourceKey: knownRes.key,
            absoluteRow: 1, col: 0, cols: 4, rows: 1, pixelWidth: 0, pixelHeight: 0, preserveAspectRatio: true
        )
        // 3. Zero pixel box + unknown PNG dims -> defer aspect-fit to Metal encoder -> preserveAspectRatio stays true.
        let deferredPNG = TerminalImagePlacement(
            id: 3, kind: .inline, resourceKey: unknownPNGKey,
            absoluteRow: 2, col: 0, cols: 4, rows: 1, pixelWidth: 0, pixelHeight: 0, preserveAspectRatio: true
        )

        let frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["R0", "R1", "R2"], cols: 10, rows: 3,
            images: TerminalFrameImages(
                sourceGeneration: 1, imageRevision: 1, placementRevision: 1,
                visiblePlacements: [explicitBox, preFitted, deferredPNG],
                resources: [knownRes.key: knownRes, unknownPNGKey: unknownPNGRes]
            )
        )
        let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)

        let draw0 = try XCTUnwrap(scene.rows[0].content.overImages.first)
        XCTAssertFalse(draw0.preserveAspectRatio, "Explicit pixel box must not be re-aspect-fitted by Metal encoder")
        XCTAssertEqual(draw0.rectX1 - draw0.rectX0, 28.0, accuracy: 0.01)
        XCTAssertEqual(draw0.rectY1 - draw0.rectY0, 20.0, accuracy: 0.01)

        let draw1 = try XCTUnwrap(scene.rows[1].content.overImages.first)
        XCTAssertFalse(draw1.preserveAspectRatio, "Already aspect-fitted direct draw must not be double-fitted by Metal encoder")

        let draw2 = try XCTUnwrap(scene.rows[2].content.overImages.first)
        XCTAssertTrue(draw2.preserveAspectRatio, "Unresolved PNG dimensions should defer aspect-fit to Metal encoder")
    }
}
