import XCTest
@testable import SwiftTerm
#if canImport(Metal)
import Metal
#endif

final class TerminalViewportTransformTests: XCTestCase {
    // MARK: - 1. Authoritative Frame Columns (160x48 in 48x24 local view) + Hit-Test / Link / Selection / IME at Col 159

    func testAuthoritativeGrid160ColsIn48ColLocalViewPansToCol159AndPreservesZeroReshape() throws {
        let model = TerminalRowModel()
        var presentation = TerminalRenderFixtureBuilder.makePresentation(
            cols: 48,
            rows: 24,
            scale: 2.0,
            cellWidthPoints: 8.0,
            cellHeightPoints: 16.0
        )
        // Min readable floor 0.5 -> 160 * 8 * 0.5 = 640pt > 384pt usable width (maxPanX = 256pt).
        presentation.transform.minViewportScale = 0.5
        presentation.transform.panOffset = .zero

        let line160 = String(repeating: "A", count: 155) + "LINK!"
        var frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: [line160] + Array(repeating: "row", count: 47),
            cols: 160,
            rows: 48,
            cursor: TerminalFrameCursor(col: 159, row: 0),
            inputAnchor: TerminalInputAnchor(col: 159, bufferRow: 0, viewportRow: 0, isPendingWrap: false, isCursorVisible: true)
        )
        frame.lines[0].hyperlinks = [155: "https://tail.example", 159: "https://tail.example"]
        frame.selection = TerminalSelectionRange(startRow: 0, startCol: 155, endRow: 0, endCol: 160)

        let scene0 = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let shapesAfterBuild = model.underlyingShapeRowCallCount
        XCTAssertEqual(scene0.layout.columns, 160, "Presenting layout must adopt authoritative frame.cols, never local baseLayout.columns")
        XCTAssertEqual(scene0.layout.rows, 48, "Presenting layout must adopt authoritative frame.rows")
        XCTAssertEqual(scene0.layout.viewportTransform.scale, 0.5, accuracy: 1e-6)
        XCTAssertEqual(scene0.layout.viewportTransform.maxPanOffset.x, 640.0 - 384.0, accuracy: 0.5)

        // Pan all the way to the right edge via updateTransform (ZERO shapeRow calls!).
        var tRight = presentation.transform
        tRight.transformRevision = 2
        tRight.panOffset = TerminalPoint(x: scene0.layout.viewportTransform.maxPanOffset.x, y: 0)
        let sceneRight = model.updateTransform(for: scene0, transform: tRight, sceneRevision: 2)
        XCTAssertEqual(model.underlyingShapeRowCallCount, shapesAfterBuild, "Panning must invoke ZERO shapeRow calls")

        let col159Rect = try XCTUnwrap(sceneRight.presentedSnapshot.characterRect(absoluteRow: 0, column: 159))
        XCTAssertGreaterThanOrEqual(col159Rect.minX, sceneRight.presentedSnapshot.clipRect.minX - 0.5)
        XCTAssertLessThanOrEqual(col159Rect.maxX, sceneRight.presentedSnapshot.clipRect.maxX + 0.5)

        // Hit-test, hyperlink, selection rect, and IME insertion/preedit geometry at col 159.
        let hit = try XCTUnwrap(sceneRight.presentedSnapshot.hitTest(
            point: TerminalPoint(x: col159Rect.minX + col159Rect.width * 0.5, y: col159Rect.minY + col159Rect.height * 0.5)
        ))
        XCTAssertEqual(hit.column, 159, "Hit-test at right-panned 160-col edge must resolve column 159")
        XCTAssertEqual(hit.hyperlink, "https://tail.example")

        let link = try XCTUnwrap(sceneRight.presentedSnapshot.hyperlinkRects(atAbsoluteRow: 0, column: 159))
        XCTAssertEqual(link.url, "https://tail.example")

        let row0 = try XCTUnwrap(sceneRight.presentedSnapshot.line(forViewportRow: 0))
        let selRect = row0.rect(forColumnRange: 155..<160, layout: sceneRight.presentedSnapshot.layout)
        XCTAssertEqual(selRect.maxX, col159Rect.maxX, accuracy: 0.5, "Selection rect must reach col 159 right edge")
        XCTAssertEqual(selRect.width, 5.0 * 8.0 * 0.5, accuracy: 0.5, "Selection width must scale by viewport scale 0.5")

        let insertRect = try XCTUnwrap(sceneRight.presentedSnapshot.insertionPointRect)
        XCTAssertEqual(insertRect.minX, col159Rect.minX, accuracy: 0.5, "Insertion point must track col 159")

        var pIME = presentation
        pIME.transform = tRight
        // 1-col IME text at col 159 stays anchored at col 159 inside the panned right edge.
        pIME.interaction.ime = TerminalIMEComposition(text: "x", selectedUTF16Range: 0..<1, insertionUTF16Offset: 1)
        let sceneIME = model.buildScene(frame: frame, presentation: pIME, sessionID: 1, bindingGeneration: 1, sceneRevision: 3)
        let preedit = try XCTUnwrap(sceneIME.presentedSnapshot.preeditGeometry)
        XCTAssertEqual(preedit.pillRect.minX, col159Rect.minX, accuracy: 0.5, "IME pill at col 159 must align to col 159")
        XCTAssertLessThanOrEqual(preedit.pillRect.maxX, sceneIME.presentedSnapshot.clipRect.maxX + 0.5)
        XCTAssertGreaterThanOrEqual(preedit.pillRect.minX, sceneIME.presentedSnapshot.clipRect.minX - 0.5)
    }

    // MARK: - 2. Smaller Grid Aligns Top-Left, Empty Clip Nil HitTest, Scale 0.999 vs 1.0 & SGR-Pixel Padding Subtraction

    func testSmallerGridTopLeftIdentityEmptyClipScaleBoundaryAndSGRPixelOrigin() throws {
        let model = TerminalRowModel()
        var presentation = TerminalRenderFixtureBuilder.makePresentation(
            cols: 80, rows: 24, scale: 2.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0
        )
        presentation.transform.contentInsets = TerminalEdgeInsets(top: 10, leading: 12, bottom: 6, trailing: 8)
        let frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["SMALL", "ROW2", "ROW3", "ROW4", "ROW5", "ROW6"], cols: 20, rows: 6,
            cursor: TerminalFrameCursor(col: 0, row: 0)
        )
        let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        XCTAssertTrue(scene.layout.viewportTransform.isIdentity)
        XCTAssertEqual(scene.layout.viewportTransform.scale, 1.0, accuracy: 1e-6)
        XCTAssertEqual(scene.layout.viewportTransform.panOffset, .zero)
        let cell0 = try XCTUnwrap(scene.presentedSnapshot.characterRect(absoluteRow: 0, column: 0))
        XCTAssertEqual(cell0.minX, 12.0, accuracy: 0.5)
        XCTAssertEqual(cell0.minY, 10.0, accuracy: 0.5)

        // SGR-Pixel (1016): click at first grid pixel (12pt, 10pt) with 2x scale must report (0, 0), NOT (24, 20)!
        let originMouse = try XCTUnwrap(scene.presentedSnapshot.mouseCoordinates(atViewPoint: TerminalPoint(x: 12.0, y: 10.0)))
        XCTAssertEqual(originMouse.col, 0)
        XCTAssertEqual(originMouse.row, 0)
        XCTAssertEqual(originMouse.pixelX, 0)
        XCTAssertEqual(originMouse.pixelY, 0)

        let cell2Row1 = try XCTUnwrap(scene.presentedSnapshot.mouseCoordinates(atViewPoint: TerminalPoint(x: 12.0 + 16.0, y: 10.0 + 16.0)))
        XCTAssertEqual(cell2Row1.col, 2)
        XCTAssertEqual(cell2Row1.row, 1)
        XCTAssertEqual(cell2Row1.pixelX, 32)
        XCTAssertEqual(cell2Row1.pixelY, 32)

        // Exclusive SGR-Pixel upper bound (R2 P2 #1): 20 cols * 8pt * 2x = 320px (max index 319),
        // 6 rows * 16pt * 2x = 192px (max index 191); right/bottom edge and trailing padding clamp strictly to 319/191.
        let edgeMouse = try XCTUnwrap(scene.presentedSnapshot.mouseCoordinates(atViewPoint: TerminalPoint(x: 12.0 + 159.9, y: 10.0 + 95.9)))
        XCTAssertEqual(edgeMouse.col, 19)
        XCTAssertEqual(edgeMouse.row, 5)
        XCTAssertEqual(edgeMouse.pixelX, 319)
        XCTAssertEqual(edgeMouse.pixelY, 191)
        let padMouse = try XCTUnwrap(scene.presentedSnapshot.mouseCoordinates(atViewPoint: TerminalPoint(x: 500.0, y: 500.0)))
        XCTAssertEqual(padMouse.pixelX, 319)
        XCTAssertEqual(padMouse.pixelY, 191)

        // Unified clip boundary parity between scale = 0.999 and scale = 1.0 under non-zero insets.
        var tNear1 = presentation.transform
        tNear1.transformRevision = 2
        tNear1.manualViewportScale = 0.999
        let sceneNear1 = model.updateTransform(for: scene, transform: tNear1, sceneRevision: 2)
        XCTAssertEqual(scene.presentedSnapshot.clipRect, sceneNear1.presentedSnapshot.clipRect,
                       "Clip rect must NOT jump between identity (1.0) and scaled (0.999) under non-zero insets")

        // Empty clip intersection -> hitTest & mouseCoordinates MUST return nil.
        var tEmpty = presentation.transform
        tEmpty.transformRevision = 3
        tEmpty.clipRect = TerminalRect(x: 0, y: 0, width: 4, height: 4)
        let sceneEmpty = model.updateTransform(for: scene, transform: tEmpty, sceneRevision: 3)
        XCTAssertTrue(sceneEmpty.presentedSnapshot.clipRect.isEmpty)
        XCTAssertNil(sceneEmpty.presentedSnapshot.hitTest(point: TerminalPoint(x: 14, y: 14)))
        XCTAssertNil(sceneEmpty.presentedSnapshot.mouseCoordinates(atViewPoint: TerminalPoint(x: 14, y: 14)))
    }

    // MARK: - 3. Find Bar Clip + Zero-Reshape Pan Round-Trip & IME No Double-Transform

    func testFindBarClipPanningZeroReshapeAndIMENoDoubleTransform() throws {
        let model = TerminalRowModel()
        var presentation = TerminalRenderFixtureBuilder.makePresentation(
            cols: 40, rows: 10, scale: 2.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0
        )
        presentation.transform.minViewportScale = 0.5
        presentation.transform.clipRect = TerminalRect(x: 0, y: 40, width: 320, height: 120)

        let frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: (0..<20).map { "Line \($0) " + String(repeating: "X", count: 80) },
            cols: 100, rows: 20,
            cursor: TerminalFrameCursor(col: 5, row: 19),
            inputAnchor: TerminalInputAnchor(col: 5, bufferRow: 19, viewportRow: 19, isPendingWrap: false, isCursorVisible: true)
        )
        let s0 = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let shapes = model.underlyingShapeRowCallCount
        XCTAssertGreaterThan(s0.rows[0].content.glyphs.count, 0, "Row content must NOT be CPU-cropped by Find Bar clip")

        var tPan = presentation.transform
        tPan.transformRevision = 2
        tPan.panOffset = TerminalPoint(x: 40, y: 30)
        let sPan = model.updateTransform(for: s0, transform: tPan, sceneRevision: 2)
        XCTAssertEqual(model.underlyingShapeRowCallCount, shapes)
        XCTAssertEqual(sPan.rows[0].content.glyphs.count, s0.rows[0].content.glyphs.count)

        var pIME = presentation
        pIME.transform = tPan
        pIME.interaction.ime = TerminalIMEComposition(text: "中文IME", selectedUTF16Range: 0..<2, insertionUTF16Offset: 5)
        let sIME = model.buildScene(frame: frame, presentation: pIME, sessionID: 1, bindingGeneration: 1, sceneRevision: 3)
        let preedit = try XCTUnwrap(sIME.presentedSnapshot.preeditGeometry)
        XCTAssertGreaterThanOrEqual(preedit.pillRect.minY, sIME.presentedSnapshot.clipRect.minY - 0.5)
        XCTAssertLessThanOrEqual(preedit.pillRect.maxY, sIME.presentedSnapshot.clipRect.maxY + 0.5)
        let firstCJK = try XCTUnwrap(preedit.segments.first)
        XCTAssertEqual(firstCJK.rect.width, 16.0 * 0.5, accuracy: 0.5, "IME segment width must apply viewportScale exactly once")

        var pIMEPanned = pIME
        pIMEPanned.transform.panOffset = TerminalPoint(x: 80, y: 30)
        pIMEPanned.transform.transformRevision = 3
        let delta = TerminalSurfaceSubmitter.classifyPresentationDelta(previous: pIME, next: pIMEPanned)
        XCTAssertTrue(delta.needsFullBuild, "Active IME + transform change must rebuild IME geometry cleanly")
    }

    // MARK: - 4. DECCOLM Guard on Hosted Sessions

    func testDECCOLMDisabledPreservesAuthoritativeColumnsWhileResettingScreen() {
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 94, rows: 37, allowRemoteDECCOLMResize: false))
        _ = guardState.feed(ArraySlice("hello".utf8), budget: TerminalParseBudget())
        _ = guardState.feed(ArraySlice("\u{1B}[?40h\u{1B}[?3h".utf8), budget: TerminalParseBudget())
        let size132 = guardState.readContent { ($0.cols, $0.rows) }
        XCTAssertEqual(size132.0, 94, "DECCOLM must not unilaterally mutate authoritative cols when disabled")
        XCTAssertEqual(size132.1, 37)

        _ = guardState.feed(ArraySlice("\u{1B}[?3l".utf8), budget: TerminalParseBudget())
        let size80 = guardState.readContent { ($0.cols, $0.rows) }
        XCTAssertEqual(size80.0, 94)
        XCTAssertEqual(size80.1, 37)
    }

    // MARK: - 5. Cross-Scale (1.0x/1.5x/2.0x/3.0x) DECDWL/DECDHL + Image + Real BGRA Pixel Scissor Verification

    func testCrossScaleDECDWLImageAndMetalOffscreenScissorPixels() throws {
        let model = TerminalRowModel()
        for backingScale in [1.0, 1.5, 2.0, 3.0] {
            var presentation = TerminalRenderFixtureBuilder.makePresentation(
                cols: 20, rows: 8, scale: backingScale, cellWidthPoints: 8.0, cellHeightPoints: 16.0
            )
            presentation.transform.minViewportScale = 0.5
            presentation.transform.panOffset = TerminalPoint(x: 24.0, y: 12.0)

            var frame = TerminalRenderFixtureBuilder.makeFrame(
                lines: ["NORMAL_0123456789", "DOUBLE_WIDTH", "TOP_HALF", "BOT_HALF"] + Array(repeating: "fill", count: 16),
                cols: 40, rows: 20,
                cursor: TerminalFrameCursor(col: 4, row: 1)
            )
            frame.lines[1].renderMode = .doubleWidth
            frame.lines[2].renderMode = .doubledTop
            frame.lines[3].renderMode = .doubledDown

            let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: UInt64(backingScale * 10))
            let dwRect = try XCTUnwrap(scene.presentedSnapshot.characterRect(absoluteRow: 1, column: 4))
            let hit = try XCTUnwrap(scene.presentedSnapshot.hitTest(
                point: TerminalPoint(x: dwRect.minX + dwRect.width * 0.5, y: dwRect.minY + dwRect.height * 0.5)
            ))
            XCTAssertEqual(hit.absoluteRow, 1)
            XCTAssertEqual(hit.column, 4, "DECDWL scaled+panned hit-test parity failed at backingScale=\(backingScale)")
            XCTAssertEqual(dwRect.width, 8.0 * 2.0 * scene.layout.viewportTransform.scale, accuracy: 1.0 / backingScale + 0.1)
        }

        #if canImport(Metal)
        if let device = MTLCreateSystemDefaultDevice() {
            let backend = try TerminalMetalRenderer(device: device)
            // Independently computed geometry at ALL 4 backing scales with active scaling AND 2D panning:
            // viewport 20x8 (160x128pt), frame 60x20 (480x320pt) -> minScale = 0.5 (240x160pt, maxPan = 80x32pt),
            // requested panOffset = (8pt, 4pt) (unclamped!), clipX = 0..<80pt.
            for (scaleIdx, backingScale) in [1.0, 1.5, 2.0, 3.0].enumerated() {
                var presentation = TerminalRenderFixtureBuilder.makePresentation(
                    cols: 20, rows: 8, scale: backingScale, cellWidthPoints: 8.0, cellHeightPoints: 16.0
                )
                presentation.transform.minViewportScale = 0.5
                presentation.transform.panOffset = TerminalPoint(x: 8.0, y: 4.0)
                presentation.transform.clipRect = TerminalRect(x: 0, y: 0, width: 80, height: 128)
                let s = backingScale
                let scissorRightPx = Int(ceil(80.0 * s))
                let blank = String(repeating: " ", count: 60)

                // Row 1 (normal): 4 solid blocks at cols 6..<10 -> xPt=[16..32], yPt=[4..12]; scissor probe at cols 20..<35 (xPt=[72..132]).
                // Row 2 & Row 4: blank spacer rows (must have 0 drawn pixels -> proves zero vertical bleed!).
                // Row 3 (DECDWL): 4 solid blocks at cols 6..<10 -> xPt=[40..72] (2x width=32pt!), yPt=[20..28].
                // Row 5 (DECDHL-top) & Row 6 (DECDHL-bottom): 4 solid blocks at cols 4..<8 -> xPt=[24..56], yPt=[36..52] (2x height=16pt!).
                let row1Text = String(repeating: " ", count: 6) + "████" + String(repeating: " ", count: 10) + String(repeating: "█", count: 15) + String(repeating: " ", count: 25)
                let row3Text = String(repeating: " ", count: 6) + "████" + String(repeating: " ", count: 50)
                let row5Text = String(repeating: " ", count: 4) + "████" + String(repeating: " ", count: 52)
                let decLines = [blank, row1Text, blank, row3Text, blank, row5Text, row5Text] + Array(repeating: blank, count: 13)
                var decFrame = TerminalRenderFixtureBuilder.makeFrame(
                    lines: decLines, cols: 60, rows: 20, cursor: TerminalFrameCursor(col: 0, row: 19)
                )
                decFrame.lines[3].renderMode = .doubleWidth
                decFrame.lines[5].renderMode = .doubledTop
                decFrame.lines[6].renderMode = .doubledDown

                // 1. Empty scissor establishes clear pixel & proves zero leaked draws at this scale.
                var pEmpty = presentation
                pEmpty.transform.clipRect = TerminalRect(x: 500, y: 500, width: 10, height: 10)
                let emptyScene = model.buildScene(frame: decFrame, presentation: pEmpty, sessionID: 1, bindingGeneration: 1, sceneRevision: UInt64(100 + scaleIdx * 10))
                let emptyCapture = try backend.captureOffscreen(scene: emptyScene, cursorBlinkOn: false)
                let clearPx = (emptyCapture.bgraPixels[0], emptyCapture.bgraPixels[1], emptyCapture.bgraPixels[2])
                XCTAssertNil(Self.pixelBounds(in: emptyCapture, xRange: 0..<emptyCapture.width, yRange: 0..<emptyCapture.height) {
                    $0 != clearPx.0 || $1 != clearPx.1 || $2 != clearPx.2
                }, "Empty scissor must draw zero pixels at scale=\(s)")

                // 2. Distinguishable DEC fixture: verify EXACT pixel bounding boxes (<= 1px tolerance) AND 0 bleed!
                let decScene = model.buildScene(frame: decFrame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: UInt64(101 + scaleIdx * 10))
                let decCapture = try backend.captureOffscreen(scene: decScene, cursorBlinkOn: false)
                let isInk: (UInt8, UInt8, UInt8) -> Bool = { $0 != clearPx.0 || $1 != clearPx.1 || $2 != clearPx.2 }

                // Blank spacer rows 2 (yPt=[12..20]) and 4 (yPt=[28..36]) must remain 100% clear inside their interior!
                XCTAssertNil(Self.pixelBounds(in: decCapture, xRange: 0..<scissorRightPx, yRange: Int(ceil(13.0 * s))..<Int(floor(19.0 * s)), matching: isInk),
                             "Blank spacer row 2 must have zero leaked pixels at scale=\(s)")
                XCTAssertNil(Self.pixelBounds(in: decCapture, xRange: 0..<scissorRightPx, yRange: Int(ceil(29.0 * s))..<Int(floor(35.0 * s)), matching: isInk),
                             "Blank spacer row 4 must have zero leaked pixels at scale=\(s)")

                // Normal row 1 block (cols 6..<10 -> xPt=[16..32], yPt=[4..12]) inside x < 48pt:
                let normBox = try XCTUnwrap(Self.pixelBounds(in: decCapture, xRange: 0..<Int(48.0 * s), yRange: Int(3.0 * s)..<Int(13.0 * s), matching: isInk))
                Self.assertPixelBox(normBox, expectedMinX: 16.0 * s, expectedMaxX: 32.0 * s - 1, expectedMinY: 4.0 * s, expectedMaxY: 12.0 * s - 1, tolerance: 1, label: "Normal row 1 scale=\(s)")

                // DECDWL row 3 block (cols 6..<10 -> xPt=[40..72], width=32pt = 2x normal!, yPt=[20..28]):
                let dwBox = try XCTUnwrap(Self.pixelBounds(in: decCapture, xRange: 0..<scissorRightPx, yRange: Int(19.0 * s)..<Int(29.0 * s), matching: isInk))
                Self.assertPixelBox(dwBox, expectedMinX: 40.0 * s, expectedMaxX: 72.0 * s - 1, expectedMinY: 20.0 * s, expectedMaxY: 28.0 * s - 1, tolerance: 1, label: "DECDWL row 3 scale=\(s)")
                XCTAssertEqual(Double(dwBox.maxX - dwBox.minX + 1), Double(normBox.maxX - normBox.minX + 1) * 2.0, accuracy: 2.0,
                               "DECDWL rendered width must be 2x normal width at scale=\(s)")

                // DECDHL rows 5+6 block (cols 4..<8 -> xPt=[24..56], yPt=[36..52] = 2x single-row height!):
                let dhTopBox = try XCTUnwrap(Self.pixelBounds(in: decCapture, xRange: 0..<scissorRightPx, yRange: Int(35.0 * s)..<Int(44.0 * s), matching: isInk))
                let dhBotBox = try XCTUnwrap(Self.pixelBounds(in: decCapture, xRange: 0..<scissorRightPx, yRange: Int(44.0 * s)..<Int(53.0 * s), matching: isInk))
                Self.assertPixelBox(dhTopBox, expectedMinX: 24.0 * s, expectedMaxX: 56.0 * s - 1, expectedMinY: 36.0 * s, expectedMaxY: 44.0 * s - 1, tolerance: 1, label: "DECDHL-top row 5 scale=\(s)")
                Self.assertPixelBox(dhBotBox, expectedMinX: 24.0 * s, expectedMaxX: 56.0 * s - 1, expectedMinY: 44.0 * s, expectedMaxY: 52.0 * s - 1, tolerance: 1, label: "DECDHL-bottom row 6 scale=\(s)")
                XCTAssertEqual(Double(dhBotBox.maxY - dhTopBox.minY + 1), Double(normBox.maxY - normBox.minY + 1) * 2.0, accuracy: 2.0,
                               "DECDHL combined height must be 2x normal row height at scale=\(s)")

                // Exact GPU scissor clipping at scissorRightPx (row 1 cols 20..<35 extends beyond 80pt!):
                XCTAssertNil(Self.pixelBounds(in: decCapture, xRange: scissorRightPx..<decCapture.width, yRange: 0..<decCapture.height, matching: isInk),
                             "DEC glyphs must be GPU-scissored at exact clipRect boundary at scale=\(s)")

                // 3. Distinguishable Kitty (red: col 4..14, row 1..3 -> xPt=[8..48], yPt=[4..20]) + Sixel .inline
                //    (green: col 6..31, row 5..7 -> xPt=[16..80 scissored], yPt=[36..52]) with full-frame exact bounds!
                var imgFrame = TerminalRenderFixtureBuilder.makeFrame(
                    lines: Array(repeating: blank, count: 20),
                    cols: 60, rows: 20, cursor: TerminalFrameCursor(col: 0, row: 19)
                )
                let kittyKey = ImageResourceKey(sourceGeneration: 1, resourceID: 7, revision: 1)
                let sixelKey = ImageResourceKey(sourceGeneration: 1, resourceID: 8, revision: 1)
                let kittyRes = TerminalRenderFixtureBuilder.makeRGBAImageResource(
                    sourceGeneration: 1, resourceID: 7, revision: 1, width: 16, height: 16, rgba: (0xFF, 0x10, 0x10, 0xFF)
                )
                let sixelRes = TerminalRenderFixtureBuilder.makeRGBAImageResource(
                    sourceGeneration: 1, resourceID: 8, revision: 1, width: 16, height: 16, rgba: (0x10, 0xFF, 0x10, 0xFF)
                )
                imgFrame.images = TerminalFrameImages(
                    visiblePlacements: [
                        TerminalImagePlacement(id: 7, kind: .kittyDirect, resourceKey: kittyKey, absoluteRow: 1, col: 4, cols: 10, rows: 2, zIndex: 1, preserveAspectRatio: false),
                        TerminalImagePlacement(id: 8, kind: .inline, resourceKey: sixelKey, absoluteRow: 5, col: 6, cols: 25, rows: 2, zIndex: 1, preserveAspectRatio: false)
                    ],
                    resources: [kittyKey: kittyRes, sixelKey: sixelRes]
                )
                let imgScene = model.buildScene(frame: imgFrame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: UInt64(102 + scaleIdx * 10))
                let imgCapture = try backend.captureOffscreen(scene: imgScene, cursorBlinkOn: false)
                let fullX = 0..<imgCapture.width, fullY = 0..<imgCapture.height
                let redBox = try XCTUnwrap(Self.pixelBounds(in: imgCapture, xRange: fullX, yRange: fullY) { b, g, r in r > 200 && g < 80 && b < 80 })
                Self.assertPixelBox(redBox, expectedMinX: 8.0 * s, expectedMaxX: 48.0 * s - 1, expectedMinY: 4.0 * s, expectedMaxY: 20.0 * s - 1, tolerance: 1, label: "Kitty image scale=\(s)")
                let greenBox = try XCTUnwrap(Self.pixelBounds(in: imgCapture, xRange: fullX, yRange: fullY) { b, g, r in g > 200 && r < 80 && b < 80 })
                Self.assertPixelBox(greenBox, expectedMinX: 16.0 * s, expectedMaxX: Double(scissorRightPx - 1), expectedMinY: 36.0 * s, expectedMaxY: 52.0 * s - 1, tolerance: 1, label: "Sixel inline image scale=\(s)")
                XCTAssertNil(Self.pixelBounds(in: imgCapture, xRange: scissorRightPx..<imgCapture.width, yRange: fullY, matching: isInk),
                             "Kitty and Sixel images must be GPU-scissored at exact clipRect boundary at scale=\(s)")
            }
        }
        #endif
    }

    private struct PixelBox { let minX: Int; let maxX: Int; let minY: Int; let maxY: Int }

    private static func pixelBounds(
        in capture: TerminalOffscreenCaptureResult,
        xRange: Range<Int>,
        yRange: Range<Int>,
        matching predicate: (UInt8, UInt8, UInt8) -> Bool
    ) -> PixelBox? {
        let loX = max(0, xRange.lowerBound), hiX = min(capture.width, xRange.upperBound)
        let loY = max(0, yRange.lowerBound), hiY = min(capture.height, yRange.upperBound)
        guard loX < hiX, loY < hiY else { return nil }
        var minX = Int.max, maxX = Int.min, minY = Int.max, maxY = Int.min
        for y in loY..<hiY {
            for x in loX..<hiX {
                let off = (y * capture.width + x) * 4
                if predicate(capture.bgraPixels[off], capture.bgraPixels[off + 1], capture.bgraPixels[off + 2]) {
                    if x < minX { minX = x }; if x > maxX { maxX = x }
                    if y < minY { minY = y }; if y > maxY { maxY = y }
                }
            }
        }
        return minX <= maxX ? PixelBox(minX: minX, maxX: maxX, minY: minY, maxY: maxY) : nil
    }

    private static func assertPixelBox(
        _ box: PixelBox,
        expectedMinX: Double,
        expectedMaxX: Double,
        expectedMinY: Double,
        expectedMaxY: Double,
        tolerance: Double,
        label: String
    ) {
        XCTAssertEqual(Double(box.minX), expectedMinX, accuracy: tolerance, "\(label) minX mismatch")
        XCTAssertEqual(Double(box.maxX), expectedMaxX, accuracy: tolerance, "\(label) maxX mismatch")
        XCTAssertEqual(Double(box.minY), expectedMinY, accuracy: tolerance, "\(label) minY mismatch")
        XCTAssertEqual(Double(box.maxY), expectedMaxY, accuracy: tolerance, "\(label) maxY mismatch")
    }

    // MARK: - 6. clearSessionScopedState Resets Pan & Manual Scale

    func testClearSessionScopedStateResetsPanAndManualScale() {
        var state = TerminalPresentationState.default
        state.transform.panOffset = TerminalPoint(x: 42, y: 18)
        state.transform.manualViewportScale = 0.65
        let changed = state.clearSessionScopedState()
        XCTAssertTrue(changed)
        XCTAssertEqual(state.transform.panOffset, .zero)
        XCTAssertNil(state.transform.manualViewportScale)
    }
}
