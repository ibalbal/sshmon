import XCTest
@testable import SwiftTerm

final class TerminalGuardScrollTests: XCTestCase {
    private func feed(_ text: String, into state: TerminalStateGuard) {
        var input = Array(text.utf8)[...]
        while !input.isEmpty {
            let consumed = state.feed(input)
            guard consumed > 0 else { return XCTFail("Slice did not advance") }
            input = input.dropFirst(consumed)
        }
    }

    private func visible(_ frame: TerminalRenderFrame) -> [String] {
        let offset = frame.scroll.topLine - frame.firstLineAbsoluteIndex
        return frame.lines.dropFirst(offset).prefix(frame.rows).map { line in
            String(line.cells.prefix { $0.code != 0 }.map { $0.getCharacter() })
        }
    }

    @MainActor
    func testFullHundredThousandLineHistoryKeepsSurvivingViewportText() async {
        let rows = 6
        let limit = 100_000
        let state = TerminalStateGuard(options: .init(cols: 16, rows: rows, scrollback: limit))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()
        var next = limit + rows - 1
        var text = ""
        for i in 0..<next { text += "row \(i)\r\n" }
        feed(text, into: state)
        XCTAssertEqual(state.scrollState.bottomLine, limit)
        XCTAssertEqual(state.scrollState.scrollbackLimit, limit)
        state.setSearchHighlights((0..<limit).reversed().map {
            .init(startRow: $0, startCol: 0, endRow: $0, endCol: 3)
        })
        #if !DEBUG
        // Include lock acquisition and release. The parser is between slices.
        // Keep preemption outliers visible without imposing a flaky test gate.
        var longestScroll = Duration.zero
        var longestSelection = Duration.zero
        let clock = ContinuousClock()
        for i in 0..<1_000 {
            let row = (i * 997) % limit
            let range = TerminalSelectionRange(startRow: row, startCol: 0, endRow: row, endCol: 3)
            longestScroll = max(longestScroll, clock.measure { state.scroll(.toLine(row)) })
            longestSelection = max(longestSelection, clock.measure { state.setSelection(range) })
        }
        state.setSelection(nil)
        print("P2-03 viewport 1000 operations each, max scroll=\(longestScroll), max select=\(longestSelection)")
        #endif

        for anchor in [0, limit / 2, 3] {
            state.scroll(.toBottom)
            state.scroll(.toLine(anchor))
            XCTAssertTrue(source.copyFrame(into: &frame))
            let oldest = next - (limit + rows - 1)
            let original = visible(frame)
            XCTAssertEqual(original, (0..<rows).map { "row \(oldest + anchor + $0)" })
            for count in 1...128 {
                feed("row \(next)\r\n", into: state)
                next += 1
                XCTAssertTrue(source.copyFrame(into: &frame))
                XCTAssertEqual(frame.scroll.topLine, max(0, anchor - count))
                XCTAssertEqual(frame.scroll.bottomLine, limit)
                XCTAssertTrue(frame.scroll.isUserScrolling)
                XCTAssertEqual(frame.scroll.unseenLinesBelow, count)
                XCTAssertEqual(frame.searchHighlights.map(\.startRow),
                               Array(frame.firstLineAbsoluteIndex..<(frame.firstLineAbsoluteIndex + frame.lines.count)))
                if count <= anchor {
                    XCTAssertEqual(visible(frame), original)
                } else {
                    // At yDisp == 0 the oldest line itself is evicted. Only
                    // this line may disappear, all surviving rows keep order.
                    XCTAssertEqual(visible(frame), (0..<rows).map { "row \(oldest + count + $0)" })
                }
            }
        }
        XCTAssertEqual(state.scroll(.toBottom).unseenLinesBelow, 0)
        XCTAssertFalse(state.scrollState.isUserScrolling)
    }

    @MainActor
    func testViewportOperationsDuringParserContentRead() async {
        let state = TerminalStateGuard(options: .init(cols: 16, rows: 4, scrollback: 32))
        feed(String(repeating: "line\r\n", count: 20), into: state)
        // The synchronous read body models a checkpoint. Operations that try
        // to use the content writer's lock path here would trip its precondition.
        state.readContent { terminal in
            let base = terminal.buffer.yBase
            XCTAssertEqual(state.scroll(.lines(-1)).topLine, base - 1)
            state.setSelection(.init(startRow: 1, startCol: 0, endRow: 3, endCol: 2))
            XCTAssertEqual(state.withViewportLock { $0.viewportSelection?.endRow }, 3)
            XCTAssertEqual(terminal.buffer.yBase, base)
        }
    }

    @MainActor
    func testRelativeScrollingUnseenCountAndAlternateScreenIsolation() async {
        let state = TerminalStateGuard(options: .init(cols: 16, rows: 4, scrollback: 20))
        feed(String(repeating: "test\r\n", count: 15), into: state)
        XCTAssertEqual(state.scroll(.pages(-1)).topLine, 8)
        XCTAssertEqual(state.scroll(.lines(1)).topLine, 9)
        feed("one\r\ntwo\r\n", into: state)
        XCTAssertEqual(state.scrollState.unseenLinesBelow, 2)
        XCTAssertEqual(state.scroll(.lines(-1)).topLine, 8)
        XCTAssertEqual(state.scrollState.unseenLinesBelow, 2)
        let selection = TerminalSelectionRange(startRow: 8, startCol: 0, endRow: 9, endCol: 2)
        state.setSelection(selection)
        state.setSearchHighlights([selection])
        let normal = state.scrollState
        feed("\u{1B}[?1049h" + String(repeating: "vim\r\n", count: 20), into: state)
        let alt = state.scroll(.pages(Int.min))
        XCTAssertEqual(alt.topLine, 0)
        XCTAssertEqual(alt.bottomLine, 0)
        XCTAssertEqual(alt.scrollbackLimit, 0)
        XCTAssertFalse(alt.isUserScrolling)
        XCTAssertEqual(alt.unseenLinesBelow, 0)
        XCTAssertNil(state.withViewportLock { $0.viewportSelection })
        XCTAssertEqual(state.scroll(.toBottom), alt)
        feed("\u{1B}[?1049l", into: state)
        XCTAssertEqual(state.scrollState, normal)
        XCTAssertEqual(state.withViewportLock { $0.viewportSelection }, selection)
        XCTAssertEqual(state.withViewportLock { $0.viewportHighlights(intersecting: 8..<12) }, [selection])
        XCTAssertEqual(state.scroll(.pages(Int.min)).topLine, 0)
        XCTAssertEqual(state.scroll(.pages(Int.max)).topLine, 14)
        XCTAssertEqual(state.scrollState.unseenLinesBelow, 0)
        XCTAssertEqual(state.scroll(.lines(Int.min)).topLine, 0)
        XCTAssertEqual(state.scroll(.lines(Int.max)).topLine, 14)
        XCTAssertEqual(state.scroll(.toLine(-10)).topLine, 0)
        feed("three\r\n", into: state)
        XCTAssertEqual(state.scrollState.unseenLinesBelow, 1)
        feed("\u{1B}[3J", into: state)
        XCTAssertEqual(state.scrollState.unseenLinesBelow, 0)
        XCTAssertFalse(state.scrollState.isUserScrolling)
    }

    @MainActor
    func testResizeOrDisablingHistoryCanReturnToBottom() async {
        let state = TerminalStateGuard(options: .init(cols: 16, rows: 4, scrollback: 20))
        feed(String(repeating: "abc\r\n", count: 7), into: state)
        state.scroll(.toLine(0))
        feed("more\r\n", into: state)
        XCTAssertEqual(state.scrollState.unseenLinesBelow, 1)
        state.withLock { $0.resize(cols: 16, rows: 9) }
        XCTAssertFalse(state.scrollState.isUserScrolling)
        XCTAssertEqual(state.scrollState.unseenLinesBelow, 0)
        feed("next\r\n", into: state)
        state.scroll(.toLine(0))
        XCTAssertTrue(state.scrollState.isUserScrolling)
        state.withLock { $0.changeScrollback(nil) }
        XCTAssertFalse(state.scrollState.isUserScrolling)
        XCTAssertEqual(state.scrollState.scrollbackLimit, 0)
        XCTAssertEqual(state.scrollState.topLine, state.scrollState.bottomLine)
    }

    @MainActor
    func testEvictionRebasesSelectionAndSearchHits() async {
        let state = TerminalStateGuard(options: .init(cols: 16, rows: 4, scrollback: 6))
        feed(String(repeating: "abc\r\n", count: 9), into: state)
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()
        state.scroll(.toLine(1))
        let selection = TerminalSelectionRange(startRow: 1, startCol: 0, endRow: 2, endCol: 2)
        state.setSelection(.init(startRow: 2, startCol: 2, endRow: 1, endCol: 0))
        let offscreen = TerminalHighlightRange(startRow: 7, startCol: 0, endRow: 7, endCol: 1)
        let spanning = TerminalHighlightRange(startRow: 0, startCol: 1, endRow: 5, endCol: 4)
        state.setSearchHighlights([offscreen, selection, spanning])
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.selection, selection)
        XCTAssertEqual(frame.searchHighlights, [spanning, selection])
        feed("new\r\n", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.selection, .init(startRow: 0, startCol: 0, endRow: 1, endCol: 2))
        XCTAssertEqual(frame.searchHighlights.last, frame.selection)
        feed("next\r\nnext\r\n", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertNil(frame.selection)
        state.setSelection(selection)
        state.setSelection(nil)
        state.setSearchHighlights([])
        XCTAssertTrue(source.copyFrame(into: &frame))
        XCTAssertNil(frame.selection)
        XCTAssertTrue(frame.searchHighlights.isEmpty)
    }

    @MainActor
    func testOverlaysNeverFollowEvictedRowsWithoutHistory() async {
        let state = TerminalStateGuard(options: .init(cols: 12, rows: 3, scrollback: 4))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()
        let first = TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 0, endCol: 1)
        feed("a\r\nb\r\nc\r\nd", into: state)
        for step in 0...2 {
            if step == 2 { feed("\u{1b}[?1049h\u{1b}[3;1H", into: state) }
            state.setSelection(first)
            state.setSearchHighlights([first])
            if step == 0 { state.withLock { $0.changeScrollback(nil) } }
            else { feed("\r\ne", into: state) }
            XCTAssertTrue(source.copyFrame(into: &frame))
            XCTAssertNil(frame.selection)
            XCTAssertTrue(frame.searchHighlights.isEmpty)
        }
    }

    @MainActor
    func testConcurrentCheckpointAndViewportUpdates() async throws {
        let state = TerminalStateGuard(options: .init(cols: 20, rows: 5, scrollback: 500))
        feed(String(repeating: "text 中文\r\n", count: 600), into: state)
        let source = TerminalRenderSource(state: state)
        let parser = Task.detached {
            for _ in 0..<10 {
                let data = try state.serializeState()
                try state.restoreState(data)
            }
        }
        var frame = TerminalRenderFrame()
        for i in 0..<500 {
            state.scroll(.toLine(i))
            state.setSelection(.init(startRow: i, startCol: 0, endRow: i, endCol: 3))
            _ = source.copyFrame(into: &frame)
            XCTAssertTrue(frame.lines.allSatisfy { $0.cells.count == 20 })
        }
        try await parser.value
        XCTAssertEqual(state.scrollState.bottomLine, 500)
    }
}
