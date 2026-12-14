import XCTest
@testable import SwiftTerm

final class TerminalPresentedSnapshotTests: XCTestCase {
    // MARK: - IME Preedit (Hidden Cursor, UTF-16 <-> Grapheme <-> Display Column <-> Rect, Wrap, Copy Exclusion)

    func testIMEPreeditWorksWithHiddenCursorMapsCorpusAndExcludesFromCopyText() throws {
        let model = TerminalRowModel()
        let imeText = "你好A👩🏽‍💻🇨🇳"
        // UTF-16 counts: 你(1) 好(1) A(1) 👩🏽‍💻(7: U+1F469=2, U+1F3FD=2, U+200D=1, U+1F4BB=2) 🇨🇳(4: 2+2) -> total 14!
        XCTAssertEqual(imeText.utf16.count, 14)

        let ime = TerminalIMEComposition(
            text: imeText,
            selectedUTF16Range: 0..<2,
            insertionUTF16Offset: 3 // right after "你好A" (display columns: 2 + 2 + 1 = 5)
        )
        let presentation = TerminalRenderFixtureBuilder.makePresentation(
            cols: 20, rows: 4, scale: 2.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0, ime: ime
        )

        // Cursor is HIDDEN (`frame.cursor == nil`), only `inputAnchor` locates IME at (col 4, row 1)!
        let hiddenAnchor = TerminalInputAnchor(
            col: 4, bufferRow: 1, viewportRow: 1, isPendingWrap: false, isCursorVisible: false
        )
        let frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["prompt$ ", "input> "],
            cols: 20,
            rows: 4,
            cursor: nil,
            inputAnchor: hiddenAnchor
        )

        let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 7, bindingGeneration: 2, sceneRevision: 1)
        XCTAssertNil(scene.cursor, "Hidden cursor must emit nil cursor geometry")

        let overlay = try XCTUnwrap(scene.preeditOverlay, "IME overlay must still position from inputAnchor when cursor is hidden")
        let geom = overlay.geometry
        XCTAssertEqual(geom.anchorCol, 4)
        XCTAssertEqual(geom.anchorViewportRow, 1)
        XCTAssertEqual(geom.segments.count, 5)

        // Verify exact display column widths: 你(2), 好(2), A(1), 👩🏽‍💻(2), 🇨🇳(2) -> total 9 columns!
        XCTAssertEqual(geom.segments[0].displayColumns, 0..<2)
        XCTAssertEqual(geom.segments[1].displayColumns, 2..<4)
        XCTAssertEqual(geom.segments[2].displayColumns, 4..<5)
        XCTAssertEqual(geom.segments[3].displayColumns, 5..<7)
        XCTAssertEqual(geom.segments[3].utf16Range, 3..<10)
        XCTAssertEqual(geom.segments[4].displayColumns, 7..<9)
        XCTAssertEqual(geom.segments[4].utf16Range, 10..<14)

        // Insertion caret at UTF-16 offset 3 sits at display column offset 5 -> screen col 4 + 5 = 9 -> x = 72pt.
        XCTAssertEqual(geom.insertionColumnOffset, 5)
        XCTAssertEqual(geom.insertionCaretRect.x, 72.0, accuracy: 0.01)
        XCTAssertEqual(geom.insertionCaretRect.y, 16.0, accuracy: 0.01)
        XCTAssertEqual(scene.presentedSnapshot.insertionPointRect, geom.insertionCaretRect)

        // UTF-16 range query for 👩🏽‍💻 (3..<10) returns exact 2-column rect at col 9 (x=72, w=16).
        let emojiRect = geom.rect(forUTF16Range: 3..<10)
        XCTAssertEqual(emojiRect.x, 72.0, accuracy: 0.01)
        XCTAssertEqual(emojiRect.width, 16.0, accuracy: 0.01)

        // Preedit MUST NEVER enter terminal visibleText or selectedTextInVisibleLines!
        XCTAssertEqual(scene.presentedSnapshot.visibleText(), "prompt$ \ninput> ")
        XCTAssertFalse(scene.presentedSnapshot.visibleText().contains("你好"))
    }

    func testIMEPreeditLineEndWrapAtLastTwoColumnsAndPendingWrap() throws {
        let model = TerminalRowModel()
        let ime = TerminalIMEComposition(text: "中文ABC", insertionUTF16Offset: 5)
        let presentation = TerminalRenderFixtureBuilder.makePresentation(
            cols: 10, rows: 4, scale: 2.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0, ime: ime
        )

        // Start at col 8 (only 2 columns left on row 0): '中' fits at cols 8..9, '文' wraps to row 1 col 0..1!
        let anchor = TerminalInputAnchor(col: 8, bufferRow: 0, viewportRow: 0, isPendingWrap: false, isCursorVisible: true)
        let frame = TerminalRenderFixtureBuilder.makeFrame(lines: ["01234567"], cols: 10, rows: 4, cursor: nil, inputAnchor: anchor)
        let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)

        let geom = try XCTUnwrap(scene.presentedSnapshot.preeditGeometry)
        // '中' on row 0 (y = 0, x = 64, w = 16)
        XCTAssertEqual(geom.segments[0].rect.x, 64.0, accuracy: 0.01)
        XCTAssertEqual(geom.segments[0].rect.y, 0.0, accuracy: 0.01)
        // '文' wrapped to row 1 (y = 16, x = 0, w = 16)
        XCTAssertEqual(geom.segments[1].rect.x, 0.0, accuracy: 0.01)
        XCTAssertEqual(geom.segments[1].rect.y, 16.0, accuracy: 0.01)
        // Caret at end of "中文ABC" sits after 'C' on row 1 at col 5 (x = 40, y = 16)
        XCTAssertEqual(geom.insertionCaretRect.x, 40.0, accuracy: 0.01)
        XCTAssertEqual(geom.insertionCaretRect.y, 16.0, accuracy: 0.01)

        // Pending-wrap anchor starts composition cleanly at col 0 of next row.
        let pendingAnchor = TerminalInputAnchor(col: 9, bufferRow: 0, viewportRow: 0, isPendingWrap: true, isCursorVisible: true)
        let pendingFrame = TerminalRenderFixtureBuilder.makeFrame(lines: ["0123456789"], cols: 10, rows: 4, cursor: nil, inputAnchor: pendingAnchor)
        let pendingScene = model.buildScene(frame: pendingFrame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        let pendingGeom = try XCTUnwrap(pendingScene.presentedSnapshot.preeditGeometry)
        XCTAssertEqual(pendingGeom.anchorCol, 0)
        XCTAssertEqual(pendingGeom.anchorViewportRow, 1)
    }

    // MARK: - Hit-Testing, Soft-Wrap Copy, History-Anchored Selection & Reverse Drag

    func testPresentedSnapshotSoftWrapCopyWideHitTestAndReverseDragAnchoredSelection() throws {
        let model = TerminalRowModel()
        let presentation = TerminalRenderFixtureBuilder.makePresentation(
            cols: 12, rows: 3, scale: 2.0, cellWidthPoints: 8.0, cellHeightPoints: 16.0
        )

        var frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["overscan", "你好AB", "wrapped", "hardline"],
            cols: 12,
            rows: 3,
            firstLineAbsoluteIndex: 4,
            scrollTopLine: 5,
            scrollBottomLine: 5,
            selection: TerminalSelectionRange(startRow: 5, startCol: 0, endRow: 6, endCol: 4),
            updateHint: TerminalFrameUpdateHint(contentRevision: 9, bufferGeneration: 11, historyTrimmedLines: 200)
        )
        frame.lines[2].isWrapped = true
        frame.lines[1].hyperlinks = [4: "https://example.com"]

        let scene = model.buildScene(frame: frame, presentation: presentation, sessionID: 42, bindingGeneration: 3, sceneRevision: 10)
        let snapshot = scene.presentedSnapshot

        XCTAssertEqual(snapshot.sessionID, 42)
        XCTAssertEqual(snapshot.bindingGeneration, 3)
        XCTAssertEqual(snapshot.bufferGeneration, 11)
        XCTAssertEqual(snapshot.historyTrimBaseline, 200)
        XCTAssertEqual(snapshot.viewportStartLine, 5)
        XCTAssertEqual(snapshot.visibleLines.count, 4, "Snapshot includes overscan + visible rows")

        // Soft-wrap joins "你好AB" + "wrapped" without newline, hard-breaks before "hardline", excludes overscan from visibleText().
        XCTAssertEqual(snapshot.visibleText(), "你好ABwrapped\nhardline")
        XCTAssertEqual(snapshot.selectedTextInVisibleLines(), "你好ABwrap")

        // Click trailing column (col 1 -> x=12pt) of '你' on viewportRow 0 (y=8pt) snaps to col 0 with span 2.
        let hitStart = try XCTUnwrap(snapshot.hitTest(point: TerminalPoint(x: 12.0, y: 8.0)))
        XCTAssertEqual(hitStart.column, 0)
        XCTAssertEqual(hitStart.absoluteRow, 5)
        XCTAssertEqual(hitStart.historyRow, 205)
        XCTAssertEqual(hitStart.cellRect.width, 16.0, accuracy: 0.01)

        // Click 'A' at col 4 -> resolves hyperlink.
        let hitLink = try XCTUnwrap(snapshot.hitTest(point: TerminalPoint(x: 34.0, y: 8.0)))
        XCTAssertEqual(hitLink.column, 4)
        XCTAssertEqual(hitLink.hyperlink, "https://example.com")

        // Reverse drag from row 1 col 3 ('p' in "wrapped") back to row 0 col 0 ('你').
        let hitEnd = try XCTUnwrap(snapshot.hitTest(point: TerminalPoint(x: 26.0, y: 24.0)))
        XCTAssertEqual(hitEnd.absoluteRow, 6)
        XCTAssertEqual(hitEnd.column, 3)
        let req = snapshot.makeAnchoredSelectionRequest(from: hitEnd, to: hitStart)
        XCTAssertEqual(req.bufferGeneration, 11)
        XCTAssertEqual(req.historyTrimBaseline, 200)
        XCTAssertEqual(req.startHistoryRow, 205)
        XCTAssertEqual(req.startCol, 0)
        XCTAssertEqual(req.endHistoryRow, 206)
        XCTAssertEqual(req.endCol, 4)
    }

    // MARK: - Text Content Revision Stability (VoiceOver Notification Invariance)

    func testThemeColorAndFocusChangesDoNotAdvanceTextContentRevision() {
        let model = TerminalRowModel()
        var presentation = TerminalRenderFixtureBuilder.makePresentation(cols: 20, rows: 2, scale: 2.0)
        var frame = TerminalRenderFixtureBuilder.makeFrame(lines: ["Stable text"], cols: 20, rows: 2)

        let s1 = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 1)
        let rev1 = s1.presentedSnapshot.textContentRevision

        // Pure theme color change (Dark -> Light) MUST NOT advance textContentRevision.
        presentation.appearance.appearanceRevision = 2
        presentation.appearance.defaultBackground = .white
        presentation.appearance.defaultForeground = .black
        presentation.appearance.accentColor = TerminalFrameColor(red8: 255, green8: 0, blue8: 128)
        let s2 = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 2)
        XCTAssertEqual(s2.presentedSnapshot.textContentRevision, rev1, "Pure theme change must not trigger text-change notifications")

        // Focus change MUST NOT advance textContentRevision.
        presentation.interaction.interactionRevision = 2
        presentation.interaction.isFocused = false
        let s3 = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 3)
        XCTAssertEqual(s3.presentedSnapshot.textContentRevision, rev1, "Focus change must not trigger text-change notifications")

        // Actual text content change MUST advance textContentRevision.
        frame = TerminalRenderFixtureBuilder.makeFrame(
            lines: ["Updated text"], cols: 20, rows: 2,
            updateHint: TerminalFrameUpdateHint(contentRevision: 2, bufferGeneration: 1),
            identityBase: 2000
        )
        let s4 = model.buildScene(frame: frame, presentation: presentation, sessionID: 1, bindingGeneration: 1, sceneRevision: 4)
        XCTAssertGreaterThan(s4.presentedSnapshot.textContentRevision, rev1)
    }
}
