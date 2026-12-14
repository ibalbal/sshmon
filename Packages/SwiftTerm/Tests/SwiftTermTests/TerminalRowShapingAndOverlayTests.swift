import XCTest
import CoreGraphics
import CoreText
@testable import SwiftTerm

final class TerminalRowShapingAndOverlayTests: XCTestCase {
    // MARK: - Ligatures (Ghostty Semantics, Selection & Grid Invariance)

    func testLigatureBreakAtCursorFixedGridAndSelectionDoesNotReshapeLigatures() {
        let model = TerminalRowModel()
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 30, rows: 2, scale: 2.0)
        let text = "=>  !=  ===  ->  >= X"

        // 1. Cursor off the operators (col 20 on 'X'): all ligatures intact.
        var frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: [text],
            cols: 30,
            rows: 2,
            cursor: TerminalFrameCursor(col: 20, row: 0)
        )
        let sUnbroken = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let unbrokenRow = sUnbroken.rows[0].content
        XCTAssertNil(unbrokenRow.ligatureBreakColumns)

        // Locate 'X' (col 20 -> 20 * 16px = 320px).
        let xGlyphUnbroken = unbrokenRow.glyphs.last
        XCTAssertNotNil(xGlyphUnbroken)
        XCTAssertEqual(xGlyphUnbroken?.originX ?? -1, 320.0, accuracy: 0.01)

        // 2. Partial selection splitting `=>` (col 0..<1) MUST NOT re-shape ligatures or move any glyph!
        frame.selection = TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 0, endCol: 1)
        let sSelected = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        let selectedRow = sSelected.rows[0].content
        XCTAssertTrue(selectedRow.hasSelection)
        XCTAssertNil(selectedRow.ligatureBreakColumns)
        XCTAssertEqual(selectedRow.glyphs.map(\.key), unbrokenRow.glyphs.map(\.key), "Partial selection must NOT re-shape ligatures")
        XCTAssertEqual(selectedRow.glyphs.map(\.originX), unbrokenRow.glyphs.map(\.originX), "Selection must NOT shift glyph positions")

        // 3. Move logical cursor onto `=` of `===` (col 8): breaks ONLY `===` (cols 8..<11), NEVER shifts `X`!
        frame.selection = nil
        frame.cursor = TerminalFrameCursor(col: 8, row: 0)
        frame.inputAnchor.col = 8
        let sBroken = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 3)
        let brokenRow = sBroken.rows[0].content
        XCTAssertEqual(brokenRow.ligatureBreakColumns, 8..<11)
        let xGlyphBroken = brokenRow.glyphs.last
        XCTAssertEqual(xGlyphBroken?.originX ?? -1, 320.0, accuracy: 0.01, "Breaking a ligature must NEVER shift neighboring cells")

        // Verify the 3 broken `=` cells sit at exact fixed grid columns 8, 9, 10 (128, 144, 160 px).
        let brokenOps = brokenRow.glyphs.filter { $0.originX >= 127.5 && $0.originX <= 160.5 }
        XCTAssertEqual(brokenOps.count, 3)
        XCTAssertEqual(brokenOps.map(\.originX), [128.0, 144.0, 160.0])
    }

    // MARK: - Full CJK / Emoji / ZWJ / Combining / Procedural Corpus & Wrap Boundaries

    func testFixedCorpusCJKZWJCombiningAndProceduralSeamlessBoundaries() {
        let model = TerminalRowModel()
        let cols = 16
        let corpus: [String] = [
            "你好，AirTTY",
            "中文ABC中文",
            "e\u{0301} ok",
            "👩🏽‍💻A",
            "👨‍👩‍👧‍👦B",
            "🇨🇳C",
            "✈️D",
            "─│┌┐└┘█▀▄\u{E0B0}\u{28FF}\u{1FB3B}"
        ]

        // Verify across 1x, 2x, 3x scales and odd cell widths that procedural cells tile seamlessly.
        for scale in [1.0, 2.0, 3.0] {
            let presentation = TerminalRenderFixtureBuilder.makePresentation(
                cols: cols, rows: corpus.count, scale: scale,
                cellWidthPoints: 8.3, cellHeightPoints: 16.7,
                layoutRevision: UInt64(scale * 10)
            )
            var frame = TerminalRenderFixtureBuilder.makeFrame(lines: corpus, cols: cols, rows: corpus.count)
            // Build exact wide/combining cells matching engine widths for emoji & combining marks.
            frame.lines[2] = makeExactLine(identity: 5002, cols: cols, entries: [("e\u{0301}", 1), (" ", 1), ("o", 1), ("k", 1)])
            frame.lines[3] = makeExactLine(identity: 5003, cols: cols, entries: [("👩🏽‍💻", 2), ("A", 1)])
            frame.lines[4] = makeExactLine(identity: 5004, cols: cols, entries: [("👨‍👩‍👧‍👦", 2), ("B", 1)])
            frame.lines[5] = makeExactLine(identity: 5005, cols: cols, entries: [("🇨🇳", 2), ("C", 1)])
            frame.lines[6] = makeExactLine(identity: 5006, cols: cols, entries: [("✈️", 2), ("D", 1)])

            let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: UInt64(scale))
            let cellWPx = Float(8.3 * scale)

            // Verify trailing ASCII letters sit strictly at col 2 after each 2-column emoji cluster (never shifted by UTF-16/scalar count).
            for rowIdx in 3...6 {
                let glyphs = scene.rows[rowIdx].content.glyphs
                XCTAssertGreaterThanOrEqual(glyphs.count, 2, "Expected emoji + trailing ASCII glyph on row \(rowIdx)")
                let trailingGlyph = glyphs[glyphs.count - 1]
                XCTAssertEqual(trailingGlyph.originX, 2.0 * cellWPx, accuracy: 0.05, "Emoji width must advance exactly 2 grid columns")
                XCTAssertNotNil(glyphs[0].fitBox, "Isolated emoji glyph must carry fitBox")
            }

            // Combining mark `é`: 'o' sits strictly at col 2 (`2 * cellWPx`).
            let combiningGlyphs = scene.rows[2].content.glyphs
            XCTAssertTrue(combiningGlyphs.contains { abs($0.originX - 2.0 * cellWPx) < 0.05 })

            // Procedural row (index 7): adjacent procedural glyphs must touch with ZERO gap and ZERO overlap!
            let procGlyphs = scene.rows[7].content.glyphs
            XCTAssertEqual(procGlyphs.count, 12)
            for i in 0..<(procGlyphs.count - 1) {
                let curRight = procGlyphs[i].originX + procGlyphs[i].explicitWidth
                let nextLeft = procGlyphs[i + 1].originX
                XCTAssertEqual(curRight, nextLeft, accuracy: 0.001, "Adjacent procedural cells must have seamless pixel edges at scale \(scale)")
                XCTAssertTrue(procGlyphs[i].bypassStemWeight)
            }
        }
    }

    func testDECDoubleHeightAndDoubleWidthLineModes() {
        let model = TerminalRowModel()
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 20, rows: 3, scale: 2.0)
        var frame = TerminalRenderFixtureBuilder.makeFrame(lines: ["Top", "Bot", "Wide"], cols: 20, rows: 3)
        let coloredAttr = Attribute(fg: .defaultColor, bg: .ansi256(code: 4), style: .none)
        frame.lines[0] = TerminalRenderFixtureBuilder.makeLine(identity: 10, text: "Top", cols: 20, renderMode: .doubledTop, attribute: coloredAttr)
        frame.lines[1] = TerminalRenderFixtureBuilder.makeLine(identity: 11, text: "Bot", cols: 20, renderMode: .doubledDown, attribute: coloredAttr)
        frame.lines[2] = TerminalRenderFixtureBuilder.makeLine(identity: 12, text: "Wide", cols: 20, renderMode: .doubleWidth, attribute: coloredAttr)

        let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        XCTAssertEqual(scene.rows[0].content.renderMode, .doubledTop)
        XCTAssertEqual(scene.rows[0].content.glyphs[0].renderMode, .doubledTop)
        XCTAssertNotNil(scene.rows[0].content.glyphs[0].clip)
        XCTAssertEqual(scene.rows[1].content.glyphs[0].renderMode, .doubledDown)
        XCTAssertNotNil(scene.rows[1].content.glyphs[0].clip)
        XCTAssertEqual(scene.rows[2].content.glyphs[0].renderMode, .doubleWidth)
        XCTAssertNil(scene.rows[2].content.glyphs[0].clip)
        // Double-width background quad spans 2x column width.
        XCTAssertEqual(scene.rows[2].content.backgroundQuads[0].x1, Float(20 * 16 * 2), accuracy: 0.1)
    }

    func testLastTwoColumnsAndSoftWrapBoundaryForWideCharsAndProceduralGlyphs() {
        let model = TerminalRowModel()
        let cols = 10
        let presentation = TerminalRenderFixtureBuilder.makePresentation(cols: cols, rows: 3, scale: 2.0)

        // Row 0 ends with wide CJK '你' at exact last 2 columns (8..9); Row 1 soft-wraps with emoji + Box/Block/Powerline at last 2 cols (8..9).
        var frame = TerminalRenderFixtureBuilder.makeFrame(lines: ["", ""], cols: cols, rows: 3)
        frame.lines[0] = makeExactLine(identity: 7001, cols: cols, entries: [
            ("0", 1), ("1", 1), ("2", 1), ("3", 1), ("4", 1), ("5", 1), ("6", 1), ("7", 1), ("你", 2)
        ])
        var wrappedRow = makeExactLine(identity: 7002, cols: cols, entries: [
            ("好", 2), ("👩🏽‍💻", 2), ("A", 1), ("B", 1), ("C", 1), ("D", 1), ("─", 1), ("\u{E0B0}", 1)
        ])
        wrappedRow.isWrapped = true
        frame.lines[1] = wrappedRow

        let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let cellWPx: Float = 16.0

        // Row 0: '你' starts at col 8 (x = 128px).
        let row0Last = scene.rows[0].content.glyphs.last
        XCTAssertEqual(row0Last?.originX ?? -1, 8.0 * cellWPx, accuracy: 0.01)

        // Row 1: last 2 cols are procedural '─' (col 8, x=128) and Powerline '\u{E0B0}' (col 9, x=144) seamlessly touching at 144 -> 160!
        let row1Glyphs = scene.rows[1].content.glyphs
        let lastTwo = Array(row1Glyphs.suffix(2))
        XCTAssertEqual(lastTwo.count, 2)
        XCTAssertEqual(lastTwo[0].originX, 8.0 * cellWPx, accuracy: 0.01)
        XCTAssertEqual(lastTwo[0].originX + lastTwo[0].explicitWidth, 9.0 * cellWPx, accuracy: 0.01)
        XCTAssertEqual(lastTwo[1].originX, 9.0 * cellWPx, accuracy: 0.01)
        XCTAssertEqual(lastTwo[1].originX + lastTwo[1].explicitWidth, 10.0 * cellWPx, accuracy: 0.01)

        // Soft-wrap snapshot concatenates row 0 and row 1 without inserting a hard newline.
        XCTAssertEqual(scene.presentedSnapshot.visibleText(), "01234567你好👩🏽‍💻ABCD─\u{E0B0}")
    }

    // MARK: - Search Highlights (Normal + Current + Overscan + DifferentiateWithoutColor)

    func testSearchHighlightsNormalCurrentOverscanAndDifferentiateWithoutColor() {
        let model = TerminalRowModel()
        var presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 20, rows: 2, scale: 2.0)
        presentation.accessibility.differentiateWithoutColor = true

        // Visible rows are absolute rows 10..11; overscan top = 9, overscan bottom = 12.
        let frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["overscan-top", "visible-0", "visible-1", "overscan-bot"],
            cols: 20,
            rows: 2,
            firstLineAbsoluteIndex: 9,
            scrollTopLine: 10,
            scrollBottomLine: 10,
            searchHighlights: [
                TerminalHighlightRange(startRow: 9, startCol: 0, endRow: 9, endCol: 4),
                TerminalHighlightRange(startRow: 10, startCol: 2, endRow: 10, endCol: 6),
                TerminalHighlightRange(startRow: 12, startCol: 0, endRow: 12, endCol: 5)
            ],
            currentSearchHighlight: TerminalHighlightRange(startRow: 12, startCol: 0, endRow: 12, endCol: 5)
        )
        let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)

        XCTAssertEqual(scene.rows.count, 4)
        XCTAssertEqual(scene.rows[0].viewportRow, -1)
        XCTAssertEqual(scene.rows[3].viewportRow, 2)

        // Top overscan row (normal hit): has fill quad + non-color bar in decorationQuads.
        XCTAssertTrue(scene.rows[0].content.hasSearchHighlight)
        XCTAssertFalse(scene.rows[0].content.backgroundQuads.isEmpty)
        XCTAssertEqual(scene.rows[0].content.decorationQuads.count, 1)

        // Bottom overscan row (CURRENT hit): has fill quad + 4-edge border outline in decorationQuads!
        XCTAssertTrue(scene.rows[3].content.hasSearchHighlight)
        XCTAssertEqual(scene.rows[3].content.backgroundQuads.count, 1, "Current hit overlapping highlights list must not double-paint fill")
        XCTAssertEqual(scene.rows[3].content.decorationQuads.count, 4, "Current search hit must emit 4-edge outline border")
    }

    // MARK: - Accessibility: increasedContrast, reduceTransparency, prefersNonBlinkingCursor

    func testIncreasedContrastNeverRewritesANSIOrOSCAndReduceTransparencyForcesOpaque() throws {
        let model = TerminalRowModel()
        let customAnsiRed = TerminalFrameColor(red8: 180, green8: 40, blue8: 50)
        var ansi = TerminalFramePalette.default.ansi
        ansi[1] = customAnsiRed
        let oscCursor = TerminalFrameColor(red8: 10, green8: 200, blue8: 90)
        let palette = TerminalFramePalette(
            revision: 1,
            ansi: ansi,
            foreground: TerminalFrameColor(red8: 110, green8: 110, blue8: 110),
            background: TerminalFrameColor(red8: 20, green8: 20, blue8: 20),
            cursor: oscCursor
        )

        let ansiAttr = Attribute(fg: .ansi256(code: 1), bg: .trueColor(red: 30, green: 60, blue: 90), style: .none)
        let defaultAttr = Attribute(fg: .defaultColor, bg: .defaultColor, style: .none)

        var frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["A", "D"],
            cols: 10,
            rows: 2,
            cursor: TerminalFrameCursor(col: 0, row: 0),
            palette: palette
        )
        frame.lines[0] = TerminalRenderFixtureBuilder.makeLine(identity: 1, text: "A", cols: 10, attribute: ansiAttr)
        frame.lines[1] = TerminalRenderFixtureBuilder.makeLine(identity: 2, text: "D", cols: 10, attribute: defaultAttr)

        var presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 10, rows: 2, scale: 2.0)
        presentation.appearance.defaultForeground = TerminalFrameColor(red8: 110, green8: 110, blue8: 110)
        presentation.appearance.defaultBackground = TerminalFrameColor(red8: 20, green8: 20, blue8: 20)
        presentation.appearance.clearsDefaultBackground = true
        presentation.appearance.backgroundOpacity = 0.5
        presentation.accessibility = TerminalAccessibilityPreferences(
            increasedContrast: true,
            reduceMotion: false,
            reduceTransparency: true,
            prefersNonBlinkingCursor: true,
            differentiateWithoutColor: true
        )

        let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)

        // 1. ANSI 0..255 and trueColor are NEVER rewritten under increasedContrast.
        let expectedAnsiLinear = MetalColorSpace.linearColor(from: customAnsiRed)
        let expectedTrueBgLinear = MetalColorSpace.linearColor(from: TerminalFrameColor(red8: 30, green8: 60, blue8: 90))
        XCTAssertEqual(scene.rows[0].content.glyphs[0].color, expectedAnsiLinear)
        XCTAssertEqual(scene.rows[0].content.backgroundQuads[0].color, expectedTrueBgLinear)

        // 2. Explicit OSC 12 cursor color is NEVER rewritten under increasedContrast.
        let cursor = try XCTUnwrap(scene.cursor)
        XCTAssertEqual(cursor.quads[0].color, MetalColorSpace.linearColor(from: oscCursor))
        XCTAssertFalse(cursor.blinks, "prefersNonBlinkingCursor must disable cursor blinking")

        // 3. AirTTY-owned default fg/bg receives contrast boost >= 7.0:1.
        let boostedFg = scene.rows[1].content.glyphs[0].color
        XCTAssertGreaterThanOrEqual(MetalColorSpace.contrastRatio(boostedFg, scene.clearColor), 7.0)

        // 4. reduceTransparency enforces opaque background alpha 1.0 and disables clearsDefaultBackground.
        XCTAssertFalse(scene.clearsDefaultBackground)
        XCTAssertEqual(scene.clearColor.a, 1.0, accuracy: 1e-6)
    }

    // MARK: - Cursor Focus States, Hyperlinks & Cross-Platform Primitives

    func testCursorStylesFocusStatesAndHyperlinkPolicies() throws {
        let model = TerminalRowModel()
        var frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["https://airtty.dev"],
            cols: 20,
            rows: 2,
            cursor: TerminalFrameCursor(col: 0, row: 0)
        )
        frame.lines[0].hyperlinks = [0: "https://airtty.dev", 1: "https://airtty.dev"]

        // Unfocused -> static hollow 4-edge outline, blinks == false.
        var unfocusedPres = TerminalRenderFixtureBuilder.makePresentation(cols: 20, rows: 2, scale: 2.0, isFocused: false)
        unfocusedPres.appearance.linkPolicy = .hoverWithModifier
        unfocusedPres.interaction.hoveredLink = TerminalHoveredLink(absoluteRow: 0, columns: 0..<5, url: "https://airtty.dev")
        unfocusedPres.interaction.linkModifierActive = true
        let sUnfocused = model.buildScene(frame: frame, presentation: unfocusedPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let cUnfocused = try XCTUnwrap(sUnfocused.cursor)
        XCTAssertFalse(cUnfocused.isFocused)
        XCTAssertFalse(cUnfocused.blinks)
        XCTAssertEqual(cUnfocused.quads.count, 4)
        XCTAssertTrue(cUnfocused.blockGlyphs.isEmpty)
        XCTAssertFalse(sUnfocused.rows[0].content.decorationQuads.isEmpty, "Hovered link with modifier must emit underline")

        // Focused underline cursor.
        frame.modes.cursorStyle = .steadyUnderline
        var focusedPres = unfocusedPres
        focusedPres.interaction.isFocused = true
        focusedPres.interaction.linkModifierActive = false
        let sFocused = model.buildScene(frame: frame, presentation: focusedPres, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        let cFocused = try XCTUnwrap(sFocused.cursor)
        XCTAssertTrue(cFocused.isFocused)
        XCTAssertFalse(cFocused.blinks)
        XCTAssertEqual(cFocused.quads.count, 1)
        XCTAssertTrue(sFocused.rows[0].content.decorationQuads.isEmpty, "Releasing modifier clears hoverWithModifier underline")
    }

    func testCrossPlatformCGColorProceduralRasterizerAndColorSpace() throws {
        let pixels = try XCTUnwrap(
            ProceduralGlyphRenderer.rasterizeProceduralMask(
                codePoint: 0x250C, cellWidthPx: 16, cellHeightPx: 32, scale: 2.0, baseThicknessPx: 2, antiAlias: false
            )
        )
        XCTAssertEqual(pixels.count, 16 * 32 * 4)
        XCTAssertTrue(stride(from: 3, to: pixels.count, by: 4).contains { pixels[$0] > 0 })

        let blockPixels = try XCTUnwrap(
            ProceduralGlyphRenderer.rasterizeProceduralMask(
                codePoint: 0x2588, cellWidthPx: 16, cellHeightPx: 32, scale: 2.0, baseThicknessPx: 0, antiAlias: false
            )
        )
        XCTAssertTrue(stride(from: 3, to: blockPixels.count, by: 4).allSatisfy { blockPixels[$0] == 255 })

        let lin = MetalColorSpace.linearColor(from: TerminalFrameColor(red8: 128, green8: 0, blue8: 255))
        XCTAssertEqual(lin.r, MetalColorSpace.srgbToLinear(128.0 / 255.0), accuracy: 1e-4)
        XCTAssertEqual(lin.g, 0.0, accuracy: 1e-6)
        XCTAssertEqual(lin.b, 1.0, accuracy: 1e-6)
    }

    // MARK: - Verifier B1 & B4 Integration Regressions

    func testDECDoubleHeightAndDoubleWidthBlockCursorGlyphPlacementAtNonZeroOrigin() throws {
        let model = TerminalRowModel()
        var presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 20, rows: 4, scale: 2.0)
        presentation.transform.contentInsets = TerminalEdgeInsets(top: 10.0, leading: 12.0, bottom: 0, trailing: 0)

        for mode in [BufferLine.RenderLineMode.doubledTop, BufferLine.RenderLineMode.doubleWidth] {
            var frame = TerminalRenderFixtureBuilder.makeFrame(
                lines: ["ABCD", "EFGH", "IJKL", "MNOP"],
                cols: 20, rows: 4,
                cursor: TerminalFrameCursor(col: 2, row: 1)
            )
            frame.lines[1] = TerminalRenderFixtureBuilder.makeLine(identity: 901, text: "EF─H", cols: 20, renderMode: mode)
            let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
            let cursor = try XCTUnwrap(scene.cursor)
            let cursorQuad = try XCTUnwrap(cursor.quads.first)
            let blockGlyph = try XCTUnwrap(cursor.blockGlyphs.first)

            // Drawable-space block cursor glyphs must emit renderMode == .single so Metal never double-transforms origin!
            XCTAssertEqual(blockGlyph.renderMode, .single)
            XCTAssertGreaterThan(cursorQuad.x0, 24.0)
            XCTAssertGreaterThan(cursorQuad.y0, 0.0)

            let resolved = TerminalResolvedGlyph(
                pageIndex: 0, isColor: false, isProcedural: true,
                region: AtlasRegion(x: 0, y: 0, width: Int(blockGlyph.explicitWidth), height: Int(blockGlyph.explicitHeight)),
                atlasSize: 1024, atlasGeneration: 1,
                width: Int(blockGlyph.explicitWidth), height: Int(blockGlyph.explicitHeight),
                bearingX: 0, bearingY: 0
            )
            let placed = try XCTUnwrap(
                TerminalGlyphAtlasManager.placementGeometry(
                    for: blockGlyph, resolved: resolved, cellHeightPx: Float(presentation.layout.layout.cellMetrics.heightPixels)
                ),
                "DEC \(mode) procedural block cursor glyph must not clip to nil at non-zero drawable origin"
            )
            XCTAssertGreaterThanOrEqual(placed.x0, cursorQuad.x0 - 0.01)
            XCTAssertLessThanOrEqual(placed.x1, cursorQuad.x1 + 0.01)
            XCTAssertGreaterThanOrEqual(placed.y0, cursorQuad.y0 - 0.01)
            XCTAssertLessThanOrEqual(placed.y1, cursorQuad.y1 + 0.01)

            // Also verify normal CoreText `.fontGlyph` block cursor glyph on DEC line mode!
            frame.lines[1] = TerminalRenderFixtureBuilder.makeLine(identity: 902, text: "EFMH", cols: 20, renderMode: mode)
            let fontScene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
            let fontCursor = try XCTUnwrap(fontScene.cursor)
            let fontCursorQuad = try XCTUnwrap(fontCursor.quads.first)
            let fontBlockGlyph = try XCTUnwrap(fontCursor.blockGlyphs.first)
            XCTAssertEqual(fontBlockGlyph.renderMode, .single)
            let resolvedFont = TerminalResolvedGlyph(
                pageIndex: 0, isColor: false, isProcedural: false,
                region: AtlasRegion(x: 0, y: 0, width: 14, height: 20),
                atlasSize: 1024, atlasGeneration: 1,
                width: 14, height: 20,
                bearingX: 1, bearingY: -2
            )
            let placedFont = try XCTUnwrap(
                TerminalGlyphAtlasManager.placementGeometry(
                    for: fontBlockGlyph, resolved: resolvedFont, cellHeightPx: Float(presentation.layout.layout.cellMetrics.heightPixels)
                ),
                "DEC \(mode) font block cursor glyph must not clip to nil at non-zero drawable origin"
            )
            XCTAssertGreaterThanOrEqual(placedFont.x0, fontCursorQuad.x0 - 0.01)
            XCTAssertLessThanOrEqual(placedFont.x1, fontCursorQuad.x1 + 0.01)
            XCTAssertGreaterThanOrEqual(placedFont.y0, fontCursorQuad.y0 - 0.01)
            XCTAssertLessThanOrEqual(placedFont.y1, fontCursorQuad.y1 + 0.01)
        }
    }

    func testRealStateGuardPaletteLightThemeIncreasedContrastAndOSC4_10_11_110_111() {
        let guardState = TerminalStateGuard()
        let source = TerminalRenderSource(state: guardState)
        var frame = TerminalRenderFrame()
        let model = TerminalRowModel()

        // 1. Real TerminalStateGuard starts at palette.revision == 1 with untouched default sentinels.
        guardState.withLock { $0.feed(text: "Light") }
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertGreaterThanOrEqual(frame.palette.revision, 1)

        var presentation = TerminalRenderFixtureBuilder.makePresentation(cols: frame.cols, rows: frame.rows, scale: 2.0)
        let lightBg = TerminalFrameColor(red8: 250, green8: 248, blue8: 245)
        let lightFg = TerminalFrameColor(red8: 90, green8: 90, blue8: 90)
        presentation.appearance.defaultBackground = lightBg
        presentation.appearance.defaultForeground = lightFg
        presentation.appearance.isDarkAppearance = false

        let sLight = model.buildScene(frame: frame, presentation: presentation, sessionID: source.sourceID, bindingGeneration: 1, sceneRevision: 1)
        XCTAssertEqual(sLight.clearColor, MetalColorSpace.linearColor(from: lightBg), "Real guard default palette must honor AirTTY Light theme bg")
        XCTAssertEqual(sLight.rows[0].content.glyphs[0].color, MetalColorSpace.linearColor(from: lightFg), "Real guard default palette must honor AirTTY Light theme fg")

        // 2. Enable increasedContrast -> boosts AirTTY Light default fg/bg contrast to >= 7.0:1.
        presentation.accessibility.increasedContrast = true
        let sBoosted = model.buildScene(frame: frame, presentation: presentation, sessionID: source.sourceID, bindingGeneration: 1, sceneRevision: 2)
        XCTAssertGreaterThanOrEqual(MetalColorSpace.contrastRatio(sBoosted.rows[0].content.glyphs[0].color, sBoosted.clearColor), 7.0)

        // 3. OSC 4 changes ANSI 1 while default fg/bg remain AirTTY Light theme; ANSI 1 is NEVER rewritten!
        guardState.withLock { $0.feed(text: "\u{1b}]4;1;rgb:aa/33/44\u{07}\r\n\u{1b}[31mR\u{1b}[0m") }
        XCTAssertTrue(source.copyFrame(into: &frame))
        let sOSC4 = model.buildScene(frame: frame, presentation: presentation, sessionID: source.sourceID, bindingGeneration: 1, sceneRevision: 3)
        XCTAssertEqual(sOSC4.clearColor, MetalColorSpace.linearColor(from: lightBg))
        let expectedAnsi1 = MetalColorSpace.linearColor(from: TerminalFrameColor(red8: 0xAA, green8: 0x33, blue8: 0x44))
        XCTAssertEqual(sOSC4.rows[1].content.glyphs[0].color.r, expectedAnsi1.r, accuracy: 1e-4)
        XCTAssertEqual(sOSC4.rows[1].content.glyphs[0].color.g, expectedAnsi1.g, accuracy: 1e-4)
        XCTAssertEqual(sOSC4.rows[1].content.glyphs[0].color.b, expectedAnsi1.b, accuracy: 1e-4)

        // 4. OSC 10/11 override fg/bg explicitly -> applied verbatim and NEVER rewritten by increasedContrast!
        guardState.withLock { $0.feed(text: "\u{1b}]10;rgb:11/aa/22\u{07}\u{1b}]11;rgb:22/33/66\u{07}") }
        XCTAssertTrue(source.copyFrame(into: &frame))
        let sOSC1011 = model.buildScene(frame: frame, presentation: presentation, sessionID: source.sourceID, bindingGeneration: 1, sceneRevision: 4)
        let expectedOSCFg = MetalColorSpace.linearColor(from: TerminalFrameColor(red8: 0x11, green8: 0xAA, blue8: 0x22))
        let expectedOSCBg = MetalColorSpace.linearColor(from: TerminalFrameColor(red8: 0x22, green8: 0x33, blue8: 0x66))
        XCTAssertEqual(sOSC1011.clearColor.r, expectedOSCBg.r, accuracy: 1e-4)
        XCTAssertEqual(sOSC1011.clearColor.g, expectedOSCBg.g, accuracy: 1e-4)
        XCTAssertEqual(sOSC1011.clearColor.b, expectedOSCBg.b, accuracy: 1e-4)
        XCTAssertEqual(sOSC1011.rows[0].content.glyphs[0].color.r, expectedOSCFg.r, accuracy: 1e-4)
        XCTAssertEqual(sOSC1011.rows[0].content.glyphs[0].color.g, expectedOSCFg.g, accuracy: 1e-4)
        XCTAssertEqual(sOSC1011.rows[0].content.glyphs[0].color.b, expectedOSCFg.b, accuracy: 1e-4)

        // 5. OSC 110/111 reset fg/bg -> returns immediately to AirTTY Light theme + increasedContrast boost!
        guardState.withLock { $0.feed(text: "\u{1b}]110\u{07}\u{1b}]111\u{07}") }
        XCTAssertTrue(source.copyFrame(into: &frame))
        let sReset = model.buildScene(frame: frame, presentation: presentation, sessionID: source.sourceID, bindingGeneration: 1, sceneRevision: 5)
        XCTAssertEqual(sReset.clearColor, MetalColorSpace.linearColor(from: lightBg))
        XCTAssertGreaterThanOrEqual(MetalColorSpace.contrastRatio(sReset.rows[0].content.glyphs[0].color, sReset.clearColor), 7.0)
    }

    // MARK: - Helpers

    private func makeExactLine(identity: UInt64, cols: Int, entries: [(String, Int)]) -> TerminalFrameLine {
        let attr = Attribute(fg: .defaultColor, bg: .defaultColor, style: .none)
        var cells = Array(repeating: CharData(attribute: attr), count: cols)
        var graphemes: [Int: String] = [:]
        var col = 0
        for (cluster, width) in entries where col + width <= cols {
            var c = CharData(attribute: attr)
            if cluster.unicodeScalars.count == 1, let s = cluster.unicodeScalars.first, s.value < UInt32(1 << 22) {
                c.setValue(code: Int32(s.value), size: Int32(width))
            } else {
                c.setValue(code: Int32(1 << 22) + Int32(col), size: Int32(width))
                graphemes[col] = cluster
            }
            cells[col] = c
            if width == 2 {
                var trail = CharData(attribute: attr)
                trail.setValue(code: 0, size: 0)
                cells[col + 1] = trail
            }
            col += width
        }
        return TerminalFrameLine(identity: identity, cells: cells, graphemes: graphemes)
    }
}
