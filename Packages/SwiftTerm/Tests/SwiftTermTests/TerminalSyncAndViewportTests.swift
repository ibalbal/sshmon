#if os(macOS)
import XCTest
import AppKit
@testable import SwiftTerm

final class TerminalSyncAndViewportTests: XCTestCase {
    private final class SpyTerminalDelegate: TerminalDelegate {
        var sentData: [[UInt8]] = []
        var showCursorCount = 0
        var hideCursorCount = 0
        var syncChanges: [Bool] = []
        var cursorStyleObservedInCallback: CursorStyle?
        var scrolledYDisps: [Int] = []
        var bufferActivatedCount = 0

        func send(source: Terminal, data: ArraySlice<UInt8>) {
            sentData.append(Array(data))
        }
        func showCursor(source: Terminal) { showCursorCount += 1 }
        func hideCursor(source: Terminal) { hideCursorCount += 1 }
        func synchronizedOutputChanged(source: Terminal, active: Bool) { syncChanges.append(active) }
        func cursorStyleChanged(source: Terminal, newStyle: CursorStyle) {
            cursorStyleObservedInCallback = source.options.cursorStyle
        }
        func scrolled(source: Terminal, yDisp: Int) { scrolledYDisps.append(yDisp) }
        func bufferActivated(source: Terminal) { bufferActivatedCount += 1 }
    }

    private final class SpyViewDelegate: TerminalViewDelegate {
        var sizeChanges: [(cols: Int, rows: Int)] = []
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            sizeChanges.append((newCols, newRows))
        }
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func send(source: TerminalView, data: ArraySlice<UInt8>) {}
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
        func clipboardCopy(source: TerminalView, content: Data) {}
    }

    func testRepeatedSyncBeginDoesNotExtendMonotonicTimeoutIndefinitely() {
        let delegate = SpyTerminalDelegate()
        let terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: 80, rows: 24, scrollback: 200))

        // Enter DEC 2026 with cursor hidden before entry and never send closing ?2026l.
        terminal.feed(text: "\u{1b}[?25l\u{1b}[?2026hframe-1")
        XCTAssertTrue(terminal.isSynchronizedOutputActive)

        // Repeatedly re-send ?2026h every 250ms (simulating spinner frames after dropped ?2026l).
        // Because timeout is strictly monotonic from initial entry (~1.0s), sync output MUST unlock.
        let unlocked = expectation(description: "DEC 2026 monotonic timeout unlocks")
        var tick = 0
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { timer in
            tick += 1
            if !terminal.isSynchronizedOutputActive {
                timer.invalidate()
                unlocked.fulfill()
                return
            }
            if tick <= 5 {
                terminal.feed(text: "\u{1b}[?2026h\u{1b}[?25hprompt> ")
            }
        }
        defer { timer.invalidate() }

        wait(for: [unlocked], timeout: 2.2)
        XCTAssertFalse(terminal.isSynchronizedOutputActive)
        XCTAssertFalse(terminal.isCursorHidden)
    }

    func testSyncOutputHandlesCompoundParamsAndUnclosedTrailingBeginSafely() {
        let delegate = SpyTerminalDelegate()
        let terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: 40, rows: 10, scrollback: 50))
        terminal.feed(text: "INITIAL PROMPT\r\n")

        // Compound `?2026;1004h ... ?1004;2026l` completes synchronously in one chunk.
        terminal.feed(text: "\u{1b}[?25l\u{1b}[?2026;1004hUPDATED\u{1b}[?1004;2026l\u{1b}[?25h")
        XCTAssertFalse(terminal.isSynchronizedOutputActive)
        XCTAssertFalse(terminal.isCursorHidden)
        XCTAssertFalse(terminal.sendFocus)

        // Compound `?2026;25l` ends sync AND hides cursor atomically.
        terminal.feed(text: "\u{1b}[?25;2026hMID\u{1b}[?2026;25l")
        XCTAssertFalse(terminal.isSynchronizedOutputActive)
        XCTAssertTrue(terminal.isCursorHidden)
        terminal.feed(text: "\u{1b}[?25h")

        // Chunk with a closed frame followed by an UNCLOSED frame that erases the screen
        // must snapshot BEFORE the erase (never freezing a blank post-erase display buffer).
        terminal.feed(text: "\u{1b}[?2026hBEFORE_ERASE\u{1b}[?2026l\u{1b}[?25;2026h\u{1b}[2J")
        XCTAssertTrue(terminal.isSynchronizedOutputActive)
        let frozenText = (0..<terminal.rows)
            .map { terminal.displayBuffer.lines[terminal.displayBuffer.yDisp + $0].translateToString(trimRight: true) }
            .joined(separator: "\n")
        XCTAssertTrue(frozenText.contains("BEFORE_ERASE"), "Frozen sync snapshot must preserve pre-erase content, got: \(frozenText)")
    }

    func testScrollToBottomDuringSyncOutputDoesNotTrapUserScrolling() {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 320))
        let terminal = view.getTerminal()
        terminal.changeScrollback(200)

        for i in 0..<80 {
            view.feed(text: "line \(i)\r\n")
        }
        XCTAssertFalse(terminal.isUserScrolling)
        let initialYBase = terminal.buffer.yBase
        XCTAssertGreaterThan(initialYBase, 0)

        // Begin DEC 2026 and advance live yBase inside the sync frame.
        view.feed(text: "\u{1b}[?2026h")
        for i in 80..<110 {
            view.feed(text: "streaming \(i)\r\n")
        }
        XCTAssertTrue(terminal.isSynchronizedOutputActive)
        XCTAssertGreaterThan(terminal.buffer.yBase, terminal.displayBuffer.yBase)

        // Scrolling to bottom (or typing -> ensureCaretIsVisible) during DEC 2026 must NOT trap userScrolling.
        view.scroll(toPosition: 1.0)
        XCTAssertFalse(terminal.isUserScrolling, "Scrolling to bottom during DEC 2026 must not trap userScrolling=true")

        // Close DEC 2026 and stream past scrollback overflow.
        view.feed(text: "❯ user prompt\u{1b}[?2026l")
        for i in 0..<260 {
            view.feed(text: "overflow \(i)\r\n")
        }
        view.feed(text: "FINAL_INPUT_BOX")

        XCTAssertFalse(terminal.isUserScrolling)
        XCTAssertEqual(terminal.displayBuffer.yDisp, terminal.displayBuffer.yBase)
        let lastRowText = terminal.getActiveLine(row: terminal.buffer.y)?.translateToString(trimRight: true) ?? ""
        XCTAssertTrue(lastRowText.contains("FINAL_INPUT_BOX"))
    }

    func testScrollToBottomReleasesSubRowOffsetAndScrollLock() {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 320))
        let terminal = view.getTerminal()
        terminal.changeScrollback(200)
        for i in 0..<100 {
            view.feed(text: "row \(i)\r\n")
        }

        // Sub-row scroll up near bottom traps userScrolling if scroll(toPosition: 1) skips scrollTo.
        view.smoothScroll(pixelDeltaY: 4.0, began: true, ended: true)
        XCTAssertTrue(terminal.isUserScrolling)

        view.scrollToBottom()
        XCTAssertFalse(terminal.isUserScrolling)
        XCTAssertEqual(view.subRowPixelOffset, 0)
        XCTAssertEqual(terminal.displayBuffer.yDisp, terminal.displayBuffer.yBase)

        // Verify ensureCaretIsVisible also snaps back to bottom when scrolled up by just 1 row
        // even though the cursor row is still inside the viewport.
        view.scrollUp(lines: 2)
        XCTAssertTrue(terminal.isUserScrolling)
        view.ensureCaretIsVisible()
        XCTAssertFalse(terminal.isUserScrolling)
        XCTAssertEqual(terminal.displayBuffer.yDisp, terminal.displayBuffer.yBase)
    }

    func testResetModesPreservingHistoryClearsAllStuckAIModesWithoutWipingScrollback() {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 320))
        let terminal = view.getTerminal()
        terminal.changeScrollback(200)
        for i in 0..<60 {
            view.feed(text: "history-\(i)\r\n")
        }
        let historyBaseBefore = terminal.buffer.yBase
        XCTAssertGreaterThan(historyBaseBefore, 0)

        // Put terminal into every stuck mode an AI CLI / crash could leave behind.
        view.feed(text: "\u{1b}[?1049h\u{1b}[?25l\u{1b}[3;10r\u{1b}[?6h\u{1b}[?1000h\u{1b}[?1004h\u{1b}[?2004h\u{1b}[>5u\u{1b}[?2026h\u{1b}[99")
        XCTAssertTrue(terminal.isSynchronizedOutputActive)
        XCTAssertTrue(terminal.isCurrentBufferAlternate)
        XCTAssertTrue(terminal.cursorHidden)
        XCTAssertNotEqual(terminal.mouseMode, .off)
        XCTAssertTrue(terminal.bracketedPasteMode)
        XCTAssertFalse(terminal.keyboardEnhancementFlags.isEmpty)

        view.resetModesPreservingHistory()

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
        // Parser must be back in ground state so ordinary text prints immediately.
        view.feed(text: "RECOVERED")
        let line = terminal.getActiveLine(row: terminal.buffer.y)?.translateToString(trimRight: true) ?? ""
        XCTAssertTrue(line.contains("RECOVERED"))
    }

    func testResetAndSoftResetAndCursorStyleOrdering() {
        let delegate = SpyTerminalDelegate()
        let terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: 80, rows: 24, scrollback: 100))

        // setCursorStyle must update options.cursorStyle BEFORE invoking delegate.
        terminal.setCursorStyle(.steadyBar)
        XCTAssertEqual(delegate.cursorStyleObservedInCallback, .steadyBar)

        // Soft reset must end active DEC 2026 and restore cursor visibility.
        terminal.feed(text: "\u{1b}[?25l\u{1b}[?2026hpartial")
        XCTAssertTrue(terminal.isSynchronizedOutputActive)
        terminal.softReset()
        XCTAssertFalse(terminal.isSynchronizedOutputActive)
        XCTAssertFalse(terminal.isCursorHidden)

        // Full reset (RIS ESC c) must restore cursor visibility (not preserve hidden cursor).
        terminal.feed(text: "\u{1b}[?25l")
        XCTAssertTrue(terminal.isCursorHidden)
        terminal.feed(text: "\u{1b}c")
        XCTAssertFalse(terminal.isCursorHidden)
    }

    func testCombiningVS16DirtyRangeRemainsViewportRelativeAfterLongScrollback() {
        let delegate = SpyTerminalDelegate()
        let terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: 80, rows: 10, scrollback: 200))
        for i in 0..<80 {
            terminal.feed(text: "scroll \(i)\r\n")
        }
        terminal.clearUpdateRange()

        // Print emoji with VS16 variation selector (e.g. ⚠️ = U+26A0 + U+FE0F) when yBase >> rows.
        XCTAssertGreaterThan(terminal.buffer.yBase, terminal.rows * 5)
        terminal.feed(text: "\u{26A0}\u{FE0F}")
        let range = terminal.getUpdateRange()
        XCTAssertNotNil(range)
        if let range {
            XCTAssertGreaterThanOrEqual(range.startY, 0)
            XCTAssertLessThan(range.endY, terminal.rows, "Update range must be viewport-relative, not absolute yBase+y")
        }
    }

    func testProcessSizeChangeGuardsZeroFrameAndBufferInvariants() {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 320))
        let spy = SpyViewDelegate()
        view.terminalDelegate = spy
        let originalCols = view.getTerminal().cols
        let originalRows = view.getTerminal().rows
        XCTAssertGreaterThan(originalCols, 10)
        XCTAssertGreaterThan(originalRows, 5)

        // Transient zero/tiny layout frame must not collapse terminal to 2x1 or emit 0x0 sizeChanged.
        let changed = view.processSizeChange(newSize: .zero)
        XCTAssertFalse(changed)
        XCTAssertEqual(view.getTerminal().cols, originalCols)
        XCTAssertEqual(view.getTerminal().rows, originalRows)
        XCTAssertTrue(spy.sizeChanges.isEmpty)

        // Buffer.isCursorInViewPort accuracy & changeHistorySize linesTop accounting.
        let buf = view.getTerminal().buffer
        XCTAssertTrue(buf.isCursorInViewPort)
        for i in 0..<120 {
            view.feed(text: "hist \(i)\r\n")
        }
        let linesTopBefore = buf.linesTop
        buf.changeHistorySize(20)
        XCTAssertGreaterThan(buf.linesTop, linesTopBefore)
        XCTAssertTrue(buf.isCursorInViewPort)
    }

    func testSavedCursorYAndMarginModeInsertDeleteRemainBounded() {
        let delegate = SpyTerminalDelegate()
        let terminal = Terminal(delegate: delegate, options: TerminalOptions(cols: 40, rows: 10, scrollback: 30))

        // Save cursor near bottom, overflow scrollback, shrink history, and resize wider & narrower.
        terminal.feed(text: "\u{1b}[8;5H\u{1b}7")
        XCTAssertEqual(terminal.buffer.savedY, 7)
        for i in 0..<80 {
            terminal.feed(text: "long wrapped content row \(i) abcdefghijklmnopqrstuvwxyz\r\n")
        }
        terminal.changeScrollback(15)
        terminal.resize(cols: 24, rows: 10)
        terminal.resize(cols: 60, rows: 10)
        XCTAssertGreaterThanOrEqual(terminal.buffer.savedY, 0)
        XCTAssertLessThan(terminal.buffer.savedY, terminal.rows)
        // Restore cursor (DECRC) must land within the viewport, never drifting out of bounds.
        terminal.feed(text: "\u{1b}8")
        XCTAssertGreaterThanOrEqual(terminal.buffer.y, 0)
        XCTAssertLessThan(terminal.buffer.y, terminal.rows)

        // Enable DECLRMM marginMode + scroll region and invoke IL / DL when y > scrollTop.
        terminal.feed(text: "\u{1b}[?69h\u{1b}[2;8r\u{1b}[2;20s\u{1b}[6;5H\u{1b}[3L\u{1b}[3M")
        XCTAssertGreaterThanOrEqual(terminal.buffer.y, 0)
        XCTAssertLessThan(terminal.buffer.y, terminal.rows)
    }

    func testLocalProcessFlushesTrailingOutputBeforeProcessTerminated() {
        final class ProcessSpy: LocalProcessDelegate {
            var chunks: [String] = []
            var terminatedWithText: String?
            let exp: XCTestExpectation
            init(exp: XCTestExpectation) { self.exp = exp }
            func dataReceived(slice: ArraySlice<UInt8>) {
                chunks.append(String(decoding: slice, as: UTF8.self))
            }
            func processTerminated(_ source: LocalProcess, exitCode: Int32?) {
                terminatedWithText = chunks.joined()
                exp.fulfill()
            }
            func getWindowSize() -> winsize {
                winsize(ws_row: 24, ws_col: 80, ws_xpixel: 640, ws_ypixel: 320)
            }
        }

        let exp = expectation(description: "LocalProcess terminates after flushing output")
        let spy = ProcessSpy(exp: exp)
        let proc = LocalProcess(delegate: spy, dispatchQueue: .main)
        proc.startProcess(executable: "/bin/sh", args: ["-c", "printf 'SWIFTTERM_FLUSH_MARKER_42\\n'"])
        wait(for: [exp], timeout: 5.0)
        XCTAssertTrue(
            spy.terminatedWithText?.contains("SWIFTTERM_FLUSH_MARKER_42") == true,
            "All buffered PTY output must flush before processTerminated fires"
        )
    }
}
#endif
