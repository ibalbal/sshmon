#if os(macOS)
import AppKit
import XCTest
@testable import SwiftTerm

final class TerminalSyncAndViewportTests: XCTestCase {
    private func feedAll(_ text: String, into state: TerminalStateGuard) {
        var input = Array(text.utf8)[...]
        while !input.isEmpty {
            let n = state.feed(input)
            XCTAssertGreaterThan(n, 0)
            input = input.dropFirst(n)
        }
    }

    func testOSC9PlainMessageNotifiesOnceAndProgressDoesNotNotify() {
        let terminal = TerminalStateGuard(options: TerminalOptions())
        terminal.feed(text: "\u{1b}]9;ready\u{07}\u{1b}]9;4;1;42\u{07}")
        let notifications = terminal.drainEvents().filter {
            if case .notification = $0 { return true }
            return false
        }
        XCTAssertEqual(notifications, [.notification(title: "", body: "ready")])
    }

    func testRepeatedSyncBeginDoesNotExtendMonotonicTimeoutIndefinitely() throws {
        let state = TerminalStateGuard()
        feedAll("\u{1b}[?25l\u{1b}[?2026hframe-1", into: state)
        let deadline = try XCTUnwrap(state.synchronizedOutputDeadline)
        feedAll("\u{1b}[?2026h\u{1b}[?25hprompt> ", into: state)
        XCTAssertEqual(state.synchronizedOutputDeadline, deadline)
        XCTAssertFalse(state.expireSynchronizedOutput(at: deadline - .nanoseconds(1)))
        XCTAssertTrue(state.readContent { $0.isCursorHidden })
        XCTAssertTrue(state.expireSynchronizedOutput(at: deadline))
        XCTAssertNil(state.synchronizedOutputDeadline)
        XCTAssertFalse(state.readContent { $0.isCursorHidden })
    }

    func testSyncOutputHandlesCompoundParamsAndUnclosedTrailingBeginSafely() {
        let state = TerminalStateGuard(options: .init(cols: 40, rows: 10, scrollback: 50))
        let source = TerminalRenderSource(state: state)
        var frame = TerminalRenderFrame()
        feedAll("INITIAL PROMPT\r\n", into: state)
        feedAll("\u{1b}[?25l\u{1b}[?2026;1004hUPDATED\u{1b}[?1004;2026l\u{1b}[?25h", into: state)
        XCTAssertNil(state.synchronizedOutputDeadline)
        XCTAssertFalse(state.readContent { $0.isCursorHidden })
        XCTAssertFalse(state.readContent { $0.sendFocus })

        feedAll("\u{1b}[?25;2026hMID\u{1b}[?2026;25l", into: state)
        XCTAssertNil(state.synchronizedOutputDeadline)
        XCTAssertTrue(state.readContent { $0.isCursorHidden })
        feedAll("\u{1b}[?25h", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
        let displayed = frame.lines.map(\.identity)

        // An unclosed second frame must not publish the erase.
        feedAll("\u{1b}[?2026hBEFORE_ERASE\u{1b}[?2026l\u{1b}[?25;2026h\u{1b}[2J", into: state)
        XCTAssertNotNil(state.synchronizedOutputDeadline)
        XCTAssertFalse(source.copyFrame(into: &frame))
        XCTAssertEqual(frame.lines.map(\.identity), displayed)
        feedAll("\u{1b}[?2026l", into: state)
        XCTAssertTrue(source.copyFrame(into: &frame))
    }

    @MainActor
    func testScrollToBottomDuringSyncOutputDoesNotTrapUserScrolling() {
        let state = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 20, scrollback: 200))
        for i in 0..<80 {
            feedAll("line \(i)\r\n", into: state)
        }
        XCTAssertFalse(state.scrollState.isUserScrolling)
        XCTAssertGreaterThan(state.scrollState.topLine, 0)

        // Begin DEC 2026 and stream lines inside the sync frame.
        feedAll("\u{1b}[?2026h", into: state)
        for i in 80..<110 {
            feedAll("streaming \(i)\r\n", into: state)
        }

        // Scrolling to bottom during DEC 2026 must NOT trap userScrolling=true.
        _ = state.scroll(.toBottom)
        XCTAssertFalse(state.scrollState.isUserScrolling, "Scrolling to bottom during DEC 2026 must not trap userScrolling=true")

        // Close DEC 2026 and stream past scrollback overflow.
        feedAll("❯ user prompt\u{1b}[?2026l", into: state)
        for i in 0..<260 {
            feedAll("overflow \(i)\r\n", into: state)
        }
        feedAll("FINAL_INPUT_BOX", into: state)

        XCTAssertFalse(state.scrollState.isUserScrolling)
        XCTAssertEqual(state.scrollState.topLine, state.scrollState.bottomLine)
        let lastRowText = state.readContent { terminal in
            terminal.getActiveLine(row: terminal.buffer.y)?.translateToString(trimRight: true) ?? ""
        }
        XCTAssertTrue(lastRowText.contains("FINAL_INPUT_BOX"))
    }

    @MainActor
    func testScrollToBottomReleasesSubRowOffsetAndScrollLock() {
        let state = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 20, scrollback: 200))
        for i in 0..<100 {
            feedAll("row \(i)\r\n", into: state)
        }
        let view = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        view.updateSubrowOffset(4.0)
        XCTAssertEqual(view.presentationState.transform.subrowOffset, 4.0)

        _ = state.scroll(.lines(-2))
        XCTAssertTrue(state.scrollState.isUserScrolling)

        view.updateSubrowOffset(0.0)
        _ = state.scroll(.toBottom)
        XCTAssertFalse(state.scrollState.isUserScrolling)
        XCTAssertEqual(state.scrollState.topLine, state.scrollState.bottomLine)
        XCTAssertEqual(view.presentationState.transform.subrowOffset, 0.0)
    }

    func testResetModesPreservingHistoryClearsAllStuckAIModesWithoutWipingScrollback() {
        let state = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 20, scrollback: 200))
        for i in 0..<60 {
            feedAll("history-\(i)\r\n", into: state)
        }
        let historyBaseBefore = state.readContent { $0.buffer.yBase }
        XCTAssertGreaterThan(historyBaseBefore, 0)

        // Put terminal into every stuck mode an AI CLI / crash could leave behind.
        feedAll("\u{1b}[?1049h\u{1b}[?25l\u{1b}[3;10r\u{1b}[?6h\u{1b}[?1000h\u{1b}[?1004h\u{1b}[?2004h\u{1b}[>5u\u{1b}[?2026h\u{1b}[99", into: state)
        state.readContent { terminal in
            XCTAssertTrue(terminal.isSynchronizedOutputActive)
            XCTAssertTrue(terminal.isCurrentBufferAlternate)
            XCTAssertTrue(terminal.cursorHidden)
            XCTAssertNotEqual(terminal.mouseMode, .off)
            XCTAssertTrue(terminal.bracketedPasteMode)
            XCTAssertFalse(terminal.keyboardEnhancementFlags.isEmpty)
        }

        state.resetModesPreservingHistory()

        state.withLock { terminal in
            XCTAssertFalse(terminal.isSynchronizedOutputActive)
            XCTAssertFalse(terminal.isCurrentBufferAlternate)
            XCTAssertFalse(terminal.isCursorHidden)
            XCTAssertEqual(terminal.mouseMode, .off)
            XCTAssertFalse(terminal.bracketedPasteMode)
            XCTAssertTrue(terminal.keyboardEnhancementFlags.isEmpty)
            XCTAssertEqual(terminal.buffer.scrollTop, 0)
            XCTAssertEqual(terminal.buffer.scrollBottom, terminal.rows - 1)
            XCTAssertFalse(terminal.isUserScrolling)
            XCTAssertEqual(terminal.buffer.yBase, historyBaseBefore, "Scrollback history must be preserved")
            XCTAssertEqual(terminal.buffer.yDisp, terminal.buffer.yBase)
        }

        feedAll("RECOVERED", into: state)
        let line = state.readContent { $0.getActiveLine(row: $0.buffer.y)?.translateToString(trimRight: true) ?? "" }
        XCTAssertTrue(line.contains("RECOVERED"))
    }

    func testResetAndSoftResetAndCursorStyle() {
        let terminal = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24, scrollback: 100))

        terminal.withLock { $0.setCursorStyle(.steadyBar) }
        XCTAssertEqual(terminal.withViewportLock { $0.options.cursorStyle }, .steadyBar)

        // Soft reset must end active DEC 2026 and restore cursor visibility.
        terminal.feed(text: "\u{1b}[?25l\u{1b}[?2026hpartial")
        XCTAssertTrue(terminal.withViewportLock { $0.isSynchronizedOutputActive })
        terminal.withLock { $0.softReset() }
        XCTAssertFalse(terminal.withViewportLock { $0.isSynchronizedOutputActive })
        XCTAssertFalse(terminal.withViewportLock { $0.isCursorHidden })

        // Full reset (RIS ESC c) must restore cursor visibility (not preserve hidden cursor).
        terminal.feed(text: "\u{1b}[?25l")
        XCTAssertTrue(terminal.withViewportLock { $0.isCursorHidden })
        terminal.feed(text: "\u{1b}c")
        XCTAssertFalse(terminal.withViewportLock { $0.isCursorHidden })
    }

    func testCombiningVS16DirtyRangeRemainsViewportRelativeAfterLongScrollback() {
        let terminal = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 10, scrollback: 200))
        for i in 0..<80 {
            terminal.feed(text: "scroll \(i)\r\n")
        }
        terminal.withLock { $0.clearUpdateRange() }

        // Print emoji with VS16 variation selector (e.g. ⚠️ = U+26A0 + U+FE0F) when yBase >> rows.
        XCTAssertGreaterThan(terminal.withViewportLock { $0.buffer.yBase }, terminal.withViewportLock { $0.rows } * 5)
        let range = terminal.withLock {
            $0.feed(text: "\u{26A0}\u{FE0F}")
            return $0.getUpdateRange()
        }
        XCTAssertNotNil(range)
        if let range {
            XCTAssertGreaterThanOrEqual(range.startY, 0)
            XCTAssertLessThan(range.endY, terminal.withViewportLock { $0.rows }, "Update range must be viewport-relative, not absolute yBase+y")
        }
    }

    @MainActor
    func testZeroLayoutFrameGuardAndBufferHistoryAccounting() {
        let view = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 640, height: 320))
        let originalCols = view.currentLayoutSnapshot.columns
        let originalRows = view.currentLayoutSnapshot.rows
        XCTAssertGreaterThan(originalCols, 10)
        XCTAssertGreaterThan(originalRows, 5)

        // Transient zero layout frame must return nil and never collapse layout to 2x1.
        XCTAssertNil(view.computeLayoutSnapshot(boundsSize: .zero, backingScale: 2.0))
        view.setFrameSize(.zero)
        XCTAssertEqual(view.currentLayoutSnapshot.columns, originalCols)
        XCTAssertEqual(view.currentLayoutSnapshot.rows, originalRows)

        // Buffer.isCursorInViewPort accuracy & changeHistorySize linesTop accounting.
        let terminal = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 20, scrollback: 200))
        XCTAssertTrue(terminal.withViewportLock { $0.buffer.isCursorInViewPort })
        for i in 0..<120 {
            terminal.feed(text: "hist \(i)\r\n")
        }
        let linesTopBefore = terminal.withViewportLock { $0.buffer.linesTop }
        terminal.withLock { $0.changeScrollback(20) }
        XCTAssertGreaterThan(terminal.withViewportLock { $0.buffer.linesTop }, linesTopBefore)
        XCTAssertTrue(terminal.withViewportLock { $0.buffer.isCursorInViewPort })
    }

    func testSavedCursorYAndMarginModeInsertDeleteRemainBounded() {
        let terminal = TerminalStateGuard(options: TerminalOptions(cols: 40, rows: 10, scrollback: 30))

        // Save cursor near bottom, overflow scrollback, shrink history, and resize wider & narrower.
        terminal.feed(text: "\u{1b}[8;5H\u{1b}7")
        XCTAssertEqual(terminal.withViewportLock { $0.buffer.savedY }, 7)
        for i in 0..<80 {
            terminal.feed(text: "long wrapped content row \(i) abcdefghijklmnopqrstuvwxyz\r\n")
        }
        terminal.withLock { $0.changeScrollback(15) }
        terminal.withLock { $0.resize(cols: 24, rows: 10) }
        terminal.withLock { $0.resize(cols: 60, rows: 10) }
        XCTAssertGreaterThanOrEqual(terminal.withViewportLock { $0.buffer.savedY }, 0)
        XCTAssertLessThan(terminal.withViewportLock { $0.buffer.savedY }, terminal.withViewportLock { $0.rows })
        // Restore cursor (DECRC) must land within the viewport, never drifting out of bounds.
        terminal.feed(text: "\u{1b}8")
        XCTAssertGreaterThanOrEqual(terminal.withViewportLock { $0.buffer.y }, 0)
        XCTAssertLessThan(terminal.withViewportLock { $0.buffer.y }, terminal.withViewportLock { $0.rows })

        // Enable DECLRMM marginMode + scroll region and invoke IL / DL when y > scrollTop.
        terminal.feed(text: "\u{1b}[?69h\u{1b}[2;8r\u{1b}[2;20s\u{1b}[6;5H\u{1b}[3L\u{1b}[3M")
        XCTAssertGreaterThanOrEqual(terminal.withViewportLock { $0.buffer.y }, 0)
        XCTAssertLessThan(terminal.withViewportLock { $0.buffer.y }, terminal.withViewportLock { $0.rows })
    }
}
#endif
