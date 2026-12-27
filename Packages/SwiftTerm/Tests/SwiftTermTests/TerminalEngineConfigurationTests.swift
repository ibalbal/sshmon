import Foundation
import XCTest
@testable import SwiftTerm

final class TerminalEngineConfigurationTests: XCTestCase {
    private func feed(_ text: String, into guardState: TerminalStateGuard) {
        var slice = Array(text.utf8)[...]
        while !slice.isEmpty {
            let consumed = guardState.feed(slice)
            XCTAssertGreaterThan(consumed, 0)
            slice = slice.dropFirst(consumed)
        }
    }

    private func makeAnsi16(seed: UInt8) -> [TerminalFrameColor] {
        (0..<16).map { idx in TerminalFrameColor(red8: UInt8((Int(seed) + idx * 11) % 256), green8: UInt8((Int(seed) * 2 + idx * 7) % 256), blue8: UInt8((Int(seed) * 3 + idx * 5) % 256)) }
    }
    private func makePalette(seed: UInt8, fg: TerminalFrameColor, bg: TerminalFrameColor, cursor: TerminalFrameColor?) -> TerminalGuardThemePalette {
        TerminalGuardThemePalette(ansi16: makeAnsi16(seed: seed), foreground: fg, background: bg, cursor: cursor)
    }

    private func queryResponses(from guardState: TerminalStateGuard, sequence: String) -> [String] {
        _ = guardState.drainEvents()
        feed(sequence, into: guardState)
        return guardState.drainEvents().compactMap { event -> String? in
            if case .send(let data) = event { return String(decoding: data, as: UTF8.self) }
            return nil
        }
    }

    private func xcolor(_ c: TerminalFrameColor) -> String {
        String(format: "rgb:%04x/%04x/%04x", c.red, c.green, c.blue)
    }

    private func frameText(_ frame: TerminalRenderFrame) -> [String] {
        frame.lines.map { line in
            var s = ""
            for (col, cell) in line.cells.enumerated() {
                if let g = line.graphemes[col] { s.append(g) }
                else {
                    let ch = cell.getCharacter()
                    s.append(ch == "\u{0}" ? (cell.width == 0 ? "" : " ") : String(ch))
                }
            }
            while s.last == " " { s.removeLast() }
            return s
        }
    }

    // MARK: - Theme Palette, OSC 4/10/11/12 Preservation, OSC 104/110/111/112 Reset & Query Parity

    func testThemePalettePreservesOSCOverridesResetsToLatestThemeAndMatchesQueries() throws {
        let state = TerminalStateGuard(options: .init(cols: 24, rows: 6, scrollback: 1_000, queryResponsePolicy: .localFull))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))

        let themeA = makePalette(
            seed: 10,
            fg: TerminalFrameColor(red8: 0xe0, green8: 0xe1, blue8: 0xe2),
            bg: TerminalFrameColor(red8: 0x10, green8: 0x11, blue8: 0x12),
            cursor: TerminalFrameColor(red8: 0x00, green8: 0xcc, blue8: 0x66)
        )
        let themeB = makePalette(
            seed: 90,
            fg: TerminalFrameColor(red8: 0x20, green8: 0x22, blue8: 0x24),
            bg: TerminalFrameColor(red8: 0xf8, green8: 0xf9, blue8: 0xfa),
            cursor: TerminalFrameColor(red8: 0x00, green8: 0x77, blue8: 0xff)
        )

        let resA = state.applyConfiguration(TerminalGuardConfigurationUpdate(
            cols: 24, rows: 6, cellMetrics: nil, palette: themeA, cursorStyle: .steadyBar, scrollbackLines: 1_000
        ))
        XCTAssertFalse(resA.gridChanged)
        XCTAssertTrue(resA.anythingChanged)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.palette.foreground, themeA.foreground)
        XCTAssertEqual(frame.palette.background, themeA.background)
        XCTAssertEqual(frame.palette.cursor, themeA.cursor)
        XCTAssertEqual(frame.palette.ansiColor(at: 1), themeA.ansi16[1])
        XCTAssertEqual(frame.palette.foregroundSource, .default)
        XCTAssertEqual(frame.palette.backgroundSource, .default)
        XCTAssertEqual(frame.palette.cursorSource, .default)
        XCTAssertTrue(frame.palette.explicitAnsiMask.isEmpty)
        XCTAssertEqual(frame.modes.cursorStyle, .steadyBar)

        // OSC 4/10/11/12 queries match rendered frame palette verbatim.
        let qA = queryResponses(from: state, sequence: "\u{1b}]4;1;?\u{7}\u{1b}]10;?\u{7}\u{1b}]11;?\u{7}\u{1b}]12;?\u{7}")
        XCTAssertTrue(qA.contains { $0.contains("4;1;\(xcolor(themeA.ansi16[1]))") }, "qA=\(qA)")
        XCTAssertTrue(qA.contains { $0.contains("10;\(xcolor(themeA.foreground))") }, "qA=\(qA)")
        XCTAssertTrue(qA.contains { $0.contains("11;\(xcolor(themeA.background))") }, "qA=\(qA)")
        XCTAssertTrue(qA.contains { $0.contains("12;\(xcolor(themeA.cursor!))") }, "qA=\(qA)")

        // Apply OSC 4 BEFORE OSC 10/11/12 (verifies base16Lab rebuild does NOT wipe OSC 4 overrides).
        let osc4Color = TerminalFrameColor(red8: 0x11, green8: 0x22, blue8: 0x33)
        let osc10Color = TerminalFrameColor(red8: 0x44, green8: 0x55, blue8: 0x66)
        let osc11Color = TerminalFrameColor(red8: 0x05, green8: 0x06, blue8: 0x07)
        let osc12Color = TerminalFrameColor(red8: 0xaa, green8: 0xbb, blue8: 0xcc)
        feed("\u{1b}]4;1;#112233\u{7}\u{1b}]10;#445566\u{7}\u{1b}]11;#050607\u{7}\u{1b}]12;#aabbcc\u{7}", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.palette.ansiColor(at: 1), osc4Color)
        XCTAssertEqual(frame.palette.foreground, osc10Color)
        XCTAssertEqual(frame.palette.background, osc11Color)
        XCTAssertEqual(frame.palette.cursor, osc12Color)
        XCTAssertTrue(frame.palette.isAnsiColorExplicit(at: 1))
        XCTAssertEqual(frame.palette.foregroundSource, .explicit)
        XCTAssertEqual(frame.palette.backgroundSource, .explicit)
        XCTAssertEqual(frame.palette.cursorSource, .explicit)

        // Switching to Theme B replaces non-overridden defaults ONLY and preserves OSC 4/10/11/12 overrides.
        let resB = state.applyConfiguration(TerminalGuardConfigurationUpdate(
            cols: 24, rows: 6, cellMetrics: nil, palette: themeB, cursorStyle: .steadyBar, scrollbackLines: 1_000
        ))
        XCTAssertTrue(resB.anythingChanged)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.palette.ansiColor(at: 2), themeB.ansi16[2])
        XCTAssertEqual(frame.palette.ansiColor(at: 1), osc4Color)
        XCTAssertEqual(frame.palette.foreground, osc10Color)
        XCTAssertEqual(frame.palette.background, osc11Color)
        XCTAssertEqual(frame.palette.cursor, osc12Color)

        let qB = queryResponses(from: state, sequence: "\u{1b}]4;1;?\u{7}\u{1b}]4;2;?\u{7}\u{1b}]10;?\u{7}\u{1b}]11;?\u{7}\u{1b}]12;?\u{7}")
        XCTAssertTrue(qB.contains { $0.contains("4;1;\(xcolor(osc4Color))") }, "qB=\(qB)")
        XCTAssertTrue(qB.contains { $0.contains("4;2;\(xcolor(themeB.ansi16[2]))") }, "qB=\(qB)")
        XCTAssertTrue(qB.contains { $0.contains("10;\(xcolor(osc10Color))") }, "qB=\(qB)")
        XCTAssertTrue(qB.contains { $0.contains("11;\(xcolor(osc11Color))") }, "qB=\(qB)")
        XCTAssertTrue(qB.contains { $0.contains("12;\(xcolor(osc12Color))") }, "qB=\(qB)")

        // OSC 104;1 / 110 / 111 / 112 reset each slot to Theme B (the LATEST theme default).
        feed("\u{1b}]104;1\u{7}\u{1b}]110\u{7}\u{1b}]111\u{7}\u{1b}]112\u{7}", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.palette.ansiColor(at: 1), themeB.ansi16[1])
        XCTAssertEqual(frame.palette.foreground, themeB.foreground)
        XCTAssertEqual(frame.palette.background, themeB.background)
        XCTAssertEqual(frame.palette.cursor, themeB.cursor)
        XCTAssertEqual(frame.palette.foregroundSource, .default)
        XCTAssertEqual(frame.palette.backgroundSource, .default)
        XCTAssertEqual(frame.palette.cursorSource, .default)
        XCTAssertTrue(frame.palette.explicitAnsiMask.isEmpty)

        let qReset = queryResponses(from: state, sequence: "\u{1b}]4;1;?\u{7}\u{1b}]10;?\u{7}\u{1b}]11;?\u{7}\u{1b}]12;?\u{7}")
        XCTAssertTrue(qReset.contains { $0.contains("4;1;\(xcolor(themeB.ansi16[1]))") }, "qReset=\(qReset)")
        XCTAssertTrue(qReset.contains { $0.contains("10;\(xcolor(themeB.foreground))") }, "qReset=\(qReset)")
        XCTAssertTrue(qReset.contains { $0.contains("11;\(xcolor(themeB.background))") }, "qReset=\(qReset)")
        XCTAssertTrue(qReset.contains { $0.contains("12;\(xcolor(themeB.cursor!))") }, "qReset=\(qReset)")

        // Theme C with nil cursor: OSC 12 explicit -> OSC 112 resets cursor to nil and OSC 12;? reports fg.
        let themeC = makePalette(
            seed: 140,
            fg: TerminalFrameColor(red8: 0xd0, green8: 0xd1, blue8: 0xd2),
            bg: TerminalFrameColor(red8: 0x08, green8: 0x09, blue8: 0x0a),
            cursor: nil
        )
        _ = state.applyConfiguration(TerminalGuardConfigurationUpdate(
            cols: 24, rows: 6, cellMetrics: nil, palette: themeC, cursorStyle: nil, scrollbackLines: nil
        ))
        feed("\u{1b}]12;#ff00aa\u{7}\u{1b}]112\u{7}", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertNil(frame.palette.cursor)
        XCTAssertEqual(frame.palette.cursorSource, .default)
        let qNilCursor = queryResponses(from: state, sequence: "\u{1b}]12;?\u{7}")
        XCTAssertTrue(qNilCursor.contains { $0.contains("12;\(xcolor(themeC.foreground))") }, "qNilCursor=\(qNilCursor)")

        // Full reset (RIS) restores latest theme defaults (Theme C), not system defaults.
        feed("\u{1b}]4;3;#abcdef\u{7}\u{1b}]10;#123456\u{7}\u{1b}c", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.palette.ansiColor(at: 3), themeC.ansi16[3])
        XCTAssertEqual(frame.palette.foreground, themeC.foreground)
        XCTAssertEqual(frame.palette.background, themeC.background)
        XCTAssertNil(frame.palette.cursor)
        XCTAssertEqual(frame.palette.foregroundSource, .default)
        XCTAssertTrue(frame.palette.explicitAnsiMask.isEmpty)
    }

    func testColdRestoreTreatsAllColorsAsThemeDefaultSoSubsequentThemeAppliesCleanly() throws {
        let state = TerminalStateGuard(options: .init(cols: 20, rows: 4, scrollback: 1_000))
        feed("\u{1b}]10;#112233\u{7}\u{1b}]11;#223344\u{7}\u{1b}]12;#334455\u{7}\u{1b}]4;5;#556677\u{7}", into: state)
        let archive = try state.serializeState()

        let restored = TerminalStateGuard(options: .init(cols: 20, rows: 4, scrollback: 1_000))
        try restored.restoreState(archive)
        let source = TerminalRenderSource(state: restored)
        var frame = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &frame))
        // After cold restore, ALL colors are treated as theme defaults (no RGB-equality inference).
        XCTAssertEqual(frame.palette.foregroundSource, .default)
        XCTAssertEqual(frame.palette.backgroundSource, .default)
        XCTAssertEqual(frame.palette.cursorSource, .default)
        XCTAssertTrue(frame.palette.explicitAnsiMask.isEmpty)

        // Applying latest theme replaces all restored default colors cleanly.
        let theme = makePalette(
            seed: 42,
            fg: TerminalFrameColor(red8: 0xfa, green8: 0xfb, blue8: 0xfc),
            bg: TerminalFrameColor(red8: 0x01, green8: 0x02, blue8: 0x03),
            cursor: TerminalFrameColor(red8: 0x10, green8: 0x80, blue8: 0xf0)
        )
        _ = restored.applyConfiguration(TerminalGuardConfigurationUpdate(
            cols: 20, rows: 4, cellMetrics: nil, palette: theme, cursorStyle: nil, scrollbackLines: nil
        ))
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.palette.foreground, theme.foreground)
        XCTAssertEqual(frame.palette.background, theme.background)
        XCTAssertEqual(frame.palette.cursor, theme.cursor)
        XCTAssertEqual(frame.palette.ansiColor(at: 5), theme.ansi16[5])
    }

    // MARK: - Cell Metrics Only Updates Image Layout Without Reflow or Size Change

    func testMetricsOnlyConfigurationUpdatesImagesWithoutReflowOrGridChange() throws {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 10, scrollback: 1_000, queryResponsePolicy: .localFull))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()

        let m1 = TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 2, baselinePoints: 4)
        let m2 = TerminalCellMetrics(widthPoints: 16, heightPoints: 32, scale: 2, baselinePoints: 8)
        _ = state.applyConfiguration(TerminalGuardConfigurationUpdate(
            cols: 40, rows: 10, cellMetrics: m1, palette: nil, cursorStyle: nil, scrollbackLines: nil
        ))
        // Kitty direct RGBA 64x64 image (at 16x32px cells -> 4x2 cells; at 32x64px cells -> 2x1 cells).
        let rgba = Data(repeating: 0xFF, count: 64 * 64 * 4)
        let b64 = rgba.base64EncodedString()
        feed("\u{1b}_Ga=T,f=32,s=64,v=64,i=7,p=1;\(b64)\u{1b}\\", into: state)
        _ = state.drainEvents()

        XCTAssertTrue(source.copyFrame(into: &frame))
        let initialReflow = frame.updateHint.reflowGeneration
        let initialPlacementRev = frame.images.placementRevision
        let initialPlacement = try XCTUnwrap(frame.images.visiblePlacements.first)
        XCTAssertEqual(initialPlacement.cols, 4)
        XCTAssertEqual(initialPlacement.rows, 2)

        // Change ONLY cellMetrics (same cols=40, rows=10).
        let res = state.applyConfiguration(TerminalGuardConfigurationUpdate(
            cols: 40, rows: 10, cellMetrics: m2, palette: nil, cursorStyle: nil, scrollbackLines: nil
        ))
        XCTAssertFalse(res.gridChanged)
        XCTAssertTrue(res.anythingChanged)
        XCTAssertTrue(state.drainEvents().allSatisfy {
            if case .sizeChanged = $0 { return false }
            return true
        })

        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.updateHint.reflowGeneration, initialReflow)
        XCTAssertEqual(frame.cellMetrics, m2)
        XCTAssertGreaterThan(frame.images.placementRevision, initialPlacementRev)
        let updatedPlacement = try XCTUnwrap(frame.images.visiblePlacements.first)
        XCTAssertEqual(updatedPlacement.cols, 2)
        XCTAssertEqual(updatedPlacement.rows, 1)
    }

    // MARK: - Dynamic Scrollback, Reading Anchor, Selection & Managed Search Invalidation

    @MainActor
    func testDynamicScrollbackPreservesAnchorInvalidatesTrimmedOverlaysWithoutIndexRebuild() throws {
        let state = TerminalStateGuard(options: .init(cols: 20, rows: 5, scrollback: 200))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()

        var payload = ""
        for i in 0..<120 {
            payload += String(format: "row-%03d\r\n", i)
        }
        feed(payload, into: state)

        // Scroll to row-080 (survives shrinking to 60 lines since 120 rows + 5 screen -> oldest surviving ~60).
        _ = state.scroll(.toLine(80))
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frameText(frame)[frame.scroll.topLine - frame.firstLineAbsoluteIndex], "row-080")
        XCTAssertTrue(frame.scroll.isUserScrolling)

        // Install a surviving selection on row 85..86 and a managed search hit on row 82.
        state.setSelection(TerminalSelectionRange(startRow: 85, startCol: 0, endRow: 86, endCol: 7))
        let gen1 = state.allocateSearchGeneration()
        let anchor82 = try XCTUnwrap(state.readContent { $0.searchRowAnchor(at: 82) })
        let header = try XCTUnwrap(state.readContent { $0.sessionRow(at: 0) })
        let commit1 = state.commitSearch(
            .matches(
                ranges: [TerminalHighlightRange(startRow: 82, startCol: 0, endRow: 82, endCol: 7)],
                truncated: false,
                identity: TerminalSearchSnapshotIdentity(
                    bufferGeneration: header.bufferGeneration,
                    reflowGeneration: header.reflowGeneration,
                    historyTrimBaseline: header.historyTrimBaseline,
                    rowAnchors: [anchor82]
                )
            ),
            generation: gen1
        )
        XCTAssertEqual(commit1.status, .ready)
        let buildsBeforeTrim = state.highlightIndexBuildCount

        let shrink1 = state.applyConfiguration(.init(cols: 20, rows: 5, scrollbackLines: 60))
        XCTAssertFalse(shrink1.gridChanged); XCTAssertTrue(shrink1.anythingChanged)
        XCTAssertEqual(state.scrollState.scrollbackLimit, 60); XCTAssertTrue(state.scrollState.isUserScrolling)
        XCTAssertEqual(state.highlightIndexBuildCount, buildsBeforeTrim, "trimming must NOT rebuild highlight index")

        XCTAssertTrue(source.copyFrame(into: &frame))
        let topIdxInFrame = frame.scroll.topLine - frame.firstLineAbsoluteIndex
        XCTAssertEqual(frameText(frame)[topIdxInFrame], "row-080"); XCTAssertNotNil(frame.selection)
        let navSurviving = state.navigateSearch(.next, generation: gen1)
        XCTAssertEqual(navSurviving.status, .ready); XCTAssertEqual(state.highlightIndexBuildCount, buildsBeforeTrim)

        _ = state.scroll(.toLine(1))
        state.setSelection(TerminalSelectionRange(startRow: 1, startCol: 0, endRow: 20, endCol: 5))
        let gen2 = state.allocateSearchGeneration()
        let anchor2 = try XCTUnwrap(state.readContent { $0.searchRowAnchor(at: 2) })
        let header2 = try XCTUnwrap(state.readContent { $0.sessionRow(at: 0) })
        let commit2 = state.commitSearch(.matches(ranges: [.init(startRow: 2, startCol: 0, endRow: 2, endCol: 7)], truncated: false, identity: .init(bufferGeneration: header2.bufferGeneration, reflowGeneration: header2.reflowGeneration, historyTrimBaseline: header2.historyTrimBaseline, rowAnchors: [anchor2])), generation: gen2)
        XCTAssertEqual(commit2.status, .ready)
        let buildsBeforeTrim2 = state.highlightIndexBuildCount

        _ = state.applyConfiguration(.init(cols: 20, rows: 5, scrollbackLines: 30))
        XCTAssertEqual(state.scrollState.scrollbackLimit, 30)
        XCTAssertEqual(state.scrollState.topLine, 0, "trimmed anchor must land on nearest surviving oldest history")
        XCTAssertTrue(state.scrollState.isUserScrolling, "trimmed anchor must not jump to bottom")
        XCTAssertEqual(state.highlightIndexBuildCount, buildsBeforeTrim2)

        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertNil(frame.selection, "partially trimmed selection must be invalidated, never clamped to row 0")
        XCTAssertTrue(frame.searchHighlights.isEmpty); XCTAssertNil(frame.currentSearchHighlight)
        XCTAssertEqual(state.navigateSearch(.next, generation: gen2).status, .stale)
        XCTAssertEqual(state.highlightIndexBuildCount, buildsBeforeTrim2)

        _ = state.applyConfiguration(.init(cols: 20, rows: 5, scrollbackLines: 120))
        XCTAssertEqual(state.scrollState.scrollbackLimit, 120)
    }

    func testAlternateScreenNeverGetsIndependentScrollback() {
        let state = TerminalStateGuard(options: .init(cols: 20, rows: 5, scrollback: 1_000))
        feed(String(repeating: "normal\r\n", count: 40), into: state)
        feed("\u{1b}[?1049h" + String(repeating: "alt\r\n", count: 30), into: state)
        _ = state.applyConfiguration(.init(cols: 20, rows: 5, scrollbackLines: 2_500))
        XCTAssertEqual(state.scrollState.scrollbackLimit, 0); XCTAssertEqual(state.scrollState.bottomLine, 0)
        XCTAssertFalse(state.readContent { $0.altBuffer.hasScrollback || $0.altBuffer.scrollback != nil })
        feed("\u{1b}[?1049l", into: state); XCTAssertEqual(state.scrollState.scrollbackLimit, 2_500)
    }

    @MainActor
    func testConcurrentParseConfigurationAndCopyFrameIsRaceFree() async {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 10, scrollback: 2_000))
        let source = TerminalRenderSource(state: state)
        let pA = makePalette(seed: 12, fg: .white, bg: .black, cursor: .init(red8: 0, green8: 255, blue8: 0))
        let pB = makePalette(seed: 77, fg: .black, bg: .white, cursor: nil)
        let parserTask = Task.detached {
            for round in 0..<24 {
                var slice = Array("round-\(round) \u{1b}]4;1;#\(String(format: "%02x", round * 7))2233\u{7}data\r\n".utf8)[...]
                while !slice.isEmpty { slice = slice.dropFirst(state.feed(slice)) }
                _ = state.drainEvents()
                let metrics = TerminalCellMetrics(widthPoints: Double(8 + (round % 2) * 2), heightPoints: Double(16 + (round % 2) * 4), scale: 2.0, baselinePoints: 4.0)
                _ = state.applyConfiguration(.init(cols: 30 + (round % 4) * 8, rows: 8 + (round % 3) * 2, cellMetrics: metrics, palette: round.isMultiple(of: 2) ? pA : pB, cursorStyle: round.isMultiple(of: 2) ? .blinkBar : .steadyBlock, scrollbackLines: 1_000 + (round % 3) * 500))
            }
        }
        let rendererTask = Task.detached {
            var frame = TerminalRenderFrame()
            for _ in 0..<200 {
                _ = source.copyFrame(into: &frame)
                if frame.cols > 0 { XCTAssertEqual(frame.palette.ansi.count, 256); XCTAssertTrue(frame.lines.allSatisfy { $0.cells.count == frame.cols }) }
            }
        }
        for i in 0..<100 { _ = state.scroll(.toLine(i % 20)) }
        await parserTask.value; await rendererTask.value
    }

    // MARK: - Multi-Image Multi-Slice Frame Consistency (Zero Torn Frames)

    func testMultiImageMultiSliceConfigurationExposesSingleConsistentFrame() throws {
        let m1 = TerminalCellMetrics(widthPoints: 8, heightPoints: 16, scale: 2, baselinePoints: 4)
        let m2 = TerminalCellMetrics(widthPoints: 16, heightPoints: 32, scale: 2, baselinePoints: 8)
        let themeA = makePalette(seed: 10, fg: .init(red8: 0xe0, green8: 0xe1, blue8: 0xe2), bg: .init(red8: 0x10, green8: 0x11, blue8: 0x12), cursor: .init(red8: 0x00, green8: 0xcc, blue8: 0x66))
        let themeB = makePalette(seed: 90, fg: .init(red8: 0x20, green8: 0x22, blue8: 0x24), bg: .init(red8: 0xf8, green8: 0xf9, blue8: 0xfa), cursor: .init(red8: 0x00, green8: 0x77, blue8: 0xff))

        let state = TerminalStateGuard(options: .init(cols: 40, rows: 40, scrollback: 2_000, queryResponsePolicy: .localFull))
        let source = TerminalRenderSource(state: state)
        _ = state.applyConfiguration(.init(cols: 40, rows: 40, cellMetrics: m1, palette: themeA, cursorStyle: .blinkBlock, scrollbackLines: 2_000))

        // Insert 12 distinct 64x64 Kitty images (under m1: 4x2 cells each; under m2: 2x1 cells each).
        let b64 = Data(repeating: 0xFF, count: 64 * 64 * 4).base64EncodedString()
        for i in 1...12 {
            let row = ((i - 1) / 3) * 3 + 1; let col = ((i - 1) % 3) * 8 + 1
            feed("\u{1b}[\(row);\(col)H\u{1b}_Ga=T,f=32,s=64,v=64,i=\(i),p=1,q=2;\(b64)\u{1b}\\", into: state)
        }
        _ = state.drainEvents()

        var baseline = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &baseline))
        XCTAssertEqual(baseline.images.visiblePlacements.count, 12)
        XCTAssertTrue(baseline.images.visiblePlacements.allSatisfy { $0.cols == 4 && $0.rows == 2 })

        let readerQueue = DispatchQueue(label: "test.multi-slice.reader")
        let parserQueue = DispatchQueue(label: "test.multi-slice.parser")
        let done = DispatchSemaphore(value: 0)
        var slicesObserved = 0

        // 1. Metrics + Grid + Palette + Cursor + Scrollback combined across 3 deterministic slices (sliceLimit = 4).
        parserQueue.async {
            _ = state.applyConfiguration(
                .init(cols: 56, rows: 44, cellMetrics: m2, palette: themeB, cursorStyle: .steadyBar, scrollbackLines: 1_500),
                relayoutSliceLimit: 4,
                onStageSlice: {
                    let readDone = DispatchSemaphore(value: 0)
                    readerQueue.async {
                        var mid = TerminalRenderFrame()
                        _ = source.copyFrame(into: &mid)
                        XCTAssertEqual(mid.cellMetrics, m1)
                        XCTAssertEqual(mid.cols, 40); XCTAssertEqual(mid.rows, 40)
                        XCTAssertEqual(mid.palette.foreground, themeA.foreground)
                        XCTAssertEqual(mid.modes.cursorStyle, .blinkBlock)
                        XCTAssertEqual(mid.scroll.scrollbackLimit, 2_000)
                        XCTAssertEqual(mid.images.visiblePlacements.count, 12)
                        XCTAssertTrue(mid.images.visiblePlacements.allSatisfy { $0.cols == 4 && $0.rows == 2 })
                        readDone.signal()
                    }
                    readDone.wait()
                    slicesObserved += 1
                }
            )
            done.signal()
        }
        done.wait()
        XCTAssertGreaterThanOrEqual(slicesObserved, 3)

        var after = TerminalRenderFrame()
        XCTAssertTrue(source.copyFrame(into: &after))
        XCTAssertEqual(after.cellMetrics, m2); XCTAssertEqual(after.cols, 56); XCTAssertEqual(after.rows, 44)
        XCTAssertEqual(after.palette.foreground, themeB.foreground); XCTAssertEqual(after.modes.cursorStyle, .steadyBar)
        XCTAssertEqual(after.scroll.scrollbackLimit, 1_500)
        XCTAssertEqual(after.images.visiblePlacements.count, 12)
        XCTAssertTrue(after.images.visiblePlacements.allSatisfy { $0.cols == 2 && $0.rows == 1 })

        // 2. Metrics-only (same grid) multi-slice back to m1 + themeA: concurrent copyFrame sees consistent m2+themeB during all slices.
        slicesObserved = 0
        parserQueue.async {
            _ = state.applyConfiguration(
                .init(cols: 56, rows: 44, cellMetrics: m1, palette: themeA, cursorStyle: .blinkBlock, scrollbackLines: 1_500),
                relayoutSliceLimit: 4,
                onStageSlice: {
                    let readDone = DispatchSemaphore(value: 0)
                    readerQueue.async {
                        var mid = TerminalRenderFrame()
                        _ = source.copyFrame(into: &mid)
                        XCTAssertEqual(mid.cellMetrics, m2)
                        XCTAssertEqual(mid.palette.foreground, themeB.foreground)
                        XCTAssertEqual(mid.images.visiblePlacements.count, 12)
                        XCTAssertTrue(mid.images.visiblePlacements.allSatisfy { $0.cols == 2 && $0.rows == 1 })
                        readDone.signal()
                    }
                    readDone.wait()
                    slicesObserved += 1
                }
            )
            done.signal()
        }
        done.wait()
        XCTAssertGreaterThanOrEqual(slicesObserved, 3)

        XCTAssertTrue(source.copyFrame(into: &after))
        XCTAssertEqual(after.cellMetrics, m1); XCTAssertEqual(after.palette.foreground, themeA.foreground)
        XCTAssertEqual(after.images.visiblePlacements.count, 12)
        XCTAssertTrue(after.images.visiblePlacements.allSatisfy { $0.cols == 4 && $0.rows == 2 })

        // 3. Continuous concurrent copyFrame stress during repeated multi-image config flips: zero torn frames.
        _ = state.applyConfiguration(.init(cols: 40, rows: 40, cellMetrics: m1, palette: themeA, cursorStyle: .blinkBlock, scrollbackLines: 2_000))
        let group = DispatchGroup()
        group.enter()
        parserQueue.async {
            for i in 0..<24 {
                let toB = i.isMultiple(of: 2)
                _ = state.applyConfiguration(
                    .init(cols: toB ? 56 : 40, rows: toB ? 44 : 40, cellMetrics: toB ? m2 : m1, palette: toB ? themeB : themeA, cursorStyle: toB ? .steadyBar : .blinkBlock, scrollbackLines: toB ? 1_500 : 2_000),
                    relayoutSliceLimit: 3, onStageSlice: {}
                )
            }
            group.leave()
        }
        group.enter()
        readerQueue.async {
            var live = TerminalRenderFrame()
            for _ in 0..<200 {
                _ = source.copyFrame(into: &live)
                let isA = (live.cellMetrics == m1)
                XCTAssertEqual(live.cols, isA ? 40 : 56); XCTAssertEqual(live.rows, isA ? 40 : 44)
                XCTAssertEqual(live.palette.foreground, isA ? themeA.foreground : themeB.foreground)
                XCTAssertEqual(live.modes.cursorStyle, isA ? .blinkBlock : .steadyBar)
                XCTAssertEqual(live.scroll.scrollbackLimit, isA ? 2_000 : 1_500)
                XCTAssertEqual(live.images.visiblePlacements.count, 12)
                XCTAssertTrue(live.images.visiblePlacements.allSatisfy { $0.cols == (isA ? 4 : 2) && $0.rows == (isA ? 2 : 1) })
            }
            group.leave()
        }
        group.wait()
    }
}
