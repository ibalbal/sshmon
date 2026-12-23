import AppKit
import XCTest
@testable import SSHMonApp
@testable import SwiftTerm

@MainActor
final class TerminalSubagentAndReflowTests: XCTestCase {

    // MARK: - 1. tmux DECLRMM Bottom-Left Subagent Pane Scrolling

    func testTmuxDECLRMMBottomLeftSubagentPaneScrollsFullWidthLinesWithoutDisappearing() {
        let options = TerminalOptions(cols: 80, rows: 30, scrollback: 1000)
        let term = TerminalStateGuard(options: options)

        // Enable DECLRMM (?69h), set bottom split rows 16..30, draw vertical pane divider at col 41 (0-based col 40)
        feedIntoStateGuard(term, text: "\u{1b}[?69h")
        for row in 16...30 {
            feedIntoStateGuard(term, text: "\u{1b}[\(row);41H│")
        }

        // Feed 100 full-width 40-char lines into bottom-left subagent pane (cols 1..40, rows 16..30)
        // using BOTH `\n\r` (LF while in right-margin pending-wrap `x == marginRight + 1`) and `\r\n`,
        // interleaved with updates in the bottom-right subagent pane (cols 42..80, rows 16..30).
        for i in 1...100 {
            let leftPrefix = String(format: "L-AGENT-%03d:", i)
            let leftLine = leftPrefix + String(repeating: "x", count: 40 - leftPrefix.count)
            XCTAssertEqual(leftLine.count, 40)

            feedIntoStateGuard(term, text: "\u{1b}[16;30r\u{1b}[1;40s\u{1b}[30;1H")
            if i.isMultiple(of: 2) {
                // LF arrives BEFORE CR while cursor is at x == 40 (marginRight + 1 pending-wrap)!
                feedIntoStateGuard(term, text: leftLine)
                XCTAssertEqual(term.withViewportLock { $0.buffer.x }, 40)
                XCTAssertTrue(term.withViewportLock { $0.buffer.hasPendingWrap })
                if i < 100 {
                    feedIntoStateGuard(term, text: "\n\r")
                }
            } else {
                feedIntoStateGuard(term, text: leftLine)
                if i < 100 {
                    // Also exercise ESC D (IND) while in pending-wrap at marginRight + 1
                    feedIntoStateGuard(term, text: "\u{1b}D\r")
                }
            }

            // Interleave right-pane subagent output (cols 42..80)
            let rightPrefix = String(format: "R-AGENT-%03d:", i)
            let rightLine = rightPrefix + String(repeating: "y", count: 39 - rightPrefix.count)
            feedIntoStateGuard(term, text: "\u{1b}[16;30r\u{1b}[42;80s\u{1b}[30;42H")
            feedIntoStateGuard(term, text: rightLine)
            if i < 100 {
                feedIntoStateGuard(term, text: "\n\r")
            }
        }

        // Verify the last 15 lines (86...100) are all intact in BOTH bottom-left and bottom-right panes,
        // and the vertical border `│` at 0-based col 40 was never corrupted.
        for offset in 0..<15 {
            let row = 15 + offset // 0-based rows 15..29 == 1-based rows 16..30
            let expectedIdx = 86 + offset
            let fullRow = term.withViewportLock { $0.getLine(row: row)?.translateToString(trimRight: false) } ?? ""
            let leftSlice = String(fullRow.prefix(40))
            let divider = String(fullRow.dropFirst(40).prefix(1))
            let rightSlice = String(fullRow.dropFirst(41).prefix(39))

            XCTAssertTrue(
                leftSlice.hasPrefix(String(format: "L-AGENT-%03d:", expectedIdx)),
                "Bottom-left subagent row \(row) expected L-AGENT-\(expectedIdx), got: \(leftSlice)"
            )
            XCTAssertEqual(divider, "│", "Pane border at col 40 must stay intact on row \(row)")
            XCTAssertTrue(
                rightSlice.hasPrefix(String(format: "R-AGENT-%03d:", expectedIdx)),
                "Bottom-right subagent row \(row) expected R-AGENT-\(expectedIdx), got: \(rightSlice)"
            )
        }
    }

    // MARK: - 2. Startup 80 -> 120 Cols Resize Expands marginRight & Scrolls Long Lines

    func testResizeWiderFromDefault80To120ExpandsMarginRightAndScrollsLongLines() {
        let term = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 25, scrollback: 1000))
        XCTAssertEqual(term.withViewportLock { $0.buffer.marginRight }, 79)

        term.withLock { $0.resize(cols: 120, rows: 30) }
        XCTAssertEqual(term.withViewportLock { $0.buffer.marginRight }, 119, "Resizing wider with DECLRMM off must expand marginRight to newCols - 1")

        // Print 40 lines of 100 columns (> old 80-col marginRight!) using `\n\r` so LF fires at col 100.
        for i in 1...40 {
            let prefix = String(format: "WIDE-%02d-", i)
            let payload = prefix + String(repeating: "A", count: 100 - prefix.count)
            feedIntoStateGuard(term, text: payload)
            if i < 40 {
                feedIntoStateGuard(term, text: "\n\r")
            }
        }

        // Last 30 lines (11...40) must appear cleanly on viewport rows 0..<30 without overwriting the bottom line.
        for row in 0..<30 {
            let expected = String(format: "WIDE-%02d-", 11 + row)
            let text = term.withViewportLock { $0.getLine(row: row)?.translateToString(trimRight: true) } ?? ""
            XCTAssertTrue(text.hasPrefix(expected), "Row \(row) expected \(expected), got \(text)")
            XCTAssertEqual(text.count, 100)
        }
    }

    // MARK: - 3. Ring-Buffer Wrap (`linesTop` > 0) Invalidates Committed Snapshot & Renders Bottom Subagent Lines

    func testCircularBufferWrapUpdatesLinesTopAndNeverDisplaysStaleBottomSubagentRows() throws {
        _ = NSApplication.shared
        let options = TerminalOptions(cols: 80, rows: 24, scrollback: 60)
        let stateGuard = TerminalStateGuard(options: options)
        let surfaceView = MacTerminalSurfaceView(frame: NSRect(x: 0, y: 0, width: 720, height: 360))
        surfaceView.bind(to: TerminalRenderSource(state: stateGuard), clearColor: TerminalLinearColor(r: 0, g: 0, b: 0, a: 1))

        var seed = ""
        for i in 1...220 {
            seed += "wrap-line-\(i)\r\n"
        }
        feedIntoStateGuard(stateGuard, text: seed)
        let scrollBefore = stateGuard.scrollState
        let preWrapTrim = stateGuard.readContent { $0.buffer.linesTop }
        XCTAssertGreaterThan(preWrapTrim, 100, "Circular buffer must have wrapped past maxLength")
        let frozenYDisp = scrollBefore.topLine

        // Simulate Claude Code / Ink scrolling 1 line at wrap ceiling (yDisp stays frozen, linesTop + 1!)
        // followed by a destructive inline erase (`CSI 2K`) on the bottom subagent status line while cursor is hidden.
        let bottomRow1Based = 24
        feedIntoStateGuard(stateGuard, text: "\u{1b}[?25l\u{1b}[\(bottomRow1Based);1H\r\n\u{1b}[2K⏵⏵ bottom-left-agent-alive")
        XCTAssertEqual(stateGuard.scrollState.topLine, frozenYDisp, "topLine freezes once circular scrollback is full")
        let postWrapTrim = stateGuard.readContent { $0.buffer.linesTop }
        XCTAssertGreaterThan(postWrapTrim, preWrapTrim, "linesTop must advance on ring-buffer wrap")

        let bottomText = stateGuard.readContent { term in
            term.getActiveLine(row: term.rows - 1)?.translateToString(trimRight: true, skipNullCellsFollowingWide: true) ?? ""
        }
        XCTAssertEqual(bottomText, "⏵⏵ bottom-left-agent-alive")
    }

    // MARK: - 4. Claude Code Footer Below Cursor Survives Height Shrink & Enlarge

    func testSubagentStatusFooterBelowCursorSurvivesHeightShrinkAndEnlarge() {
        let term = TerminalStateGuard(options: TerminalOptions(cols: 90, rows: 25, scrollback: 2000))

        // Populate history + Claude Code prompt on 0-based row 20 (1-based row 21) and subagent status on 0-based row 23 (1-based row 24)
        for i in 1...18 {
            feedIntoStateGuard(term, text: "\u{1b}[\(i);1Houtput-line-\(i)")
        }
        feedIntoStateGuard(term, text: "\u{1b}[21;1H❯ fix ssh resize")
        feedIntoStateGuard(term, text: "\u{1b}[22;1H────────────────────────────────────────")
        feedIntoStateGuard(term, text: "\u{1b}[24;1H⏵⏵ 2 background agents running · bottom-left active")
        // Park cursor back on prompt row 21 (0-based y = 20), ABOVE the subagent footer at y = 23!
        feedIntoStateGuard(term, text: "\u{1b}[21;19H")
        XCTAssertEqual(term.withViewportLock { $0.buffer.y }, 20)

        // Shrink height 25 -> 18, then enlarge back to 25
        term.withLock { $0.resize(cols: 90, rows: 18) }
        let allWhileShrunk = term.readContent { terminal in
            let lines = terminal.buffer.lines
            return (0..<lines.count).map { lines[$0].translateToString(trimRight: true) }
        }
        XCTAssertTrue(
            allWhileShrunk.contains("⏵⏵ 2 background agents running · bottom-left active"),
            "Shrinking terminal height must NEVER pop non-blank subagent status lines below the cursor"
        )

        term.withLock { $0.resize(cols: 90, rows: 25) }
        let visibleAfterRestore = term.withViewportLock { terminal in
            (0..<25).compactMap { terminal.getLine(row: $0)?.translateToString(trimRight: true) }
        }
        XCTAssertTrue(
            visibleAfterRestore.contains("❯ fix ssh resize"),
            "Prompt line must pull smoothly back into viewport when height enlarges"
        )
        XCTAssertTrue(
            visibleAfterRestore.contains("⏵⏵ 2 background agents running · bottom-left active"),
            "Bottom subagent status line must be 100% preserved after height shrink -> enlarge round-trip"
        )
    }

    // MARK: - 5. Fluid Width Shrink & Enlarge Reflow Preserves Long Lines Including Cursor Line

    func testFluidWidthShrinkAndEnlargeReflowPreservesHistoryAndActiveCursorLine() {
        let term = TerminalStateGuard(options: TerminalOptions(cols: 120, rows: 25, scrollback: 2000))

        let historyLine = (0..<110).map { String($0 % 10) }.joined()
        let cursorLine = "PROMPT_ACTIVE_" + (0..<81).map { Character(UnicodeScalar(65 + ($0 % 26))!) }.map(String.init).joined()
        XCTAssertEqual(historyLine.count, 110)
        XCTAssertEqual(cursorLine.count, 95)

        feedIntoStateGuard(term, text: historyLine + "\r\n" + cursorLine)
        XCTAssertEqual(term.withViewportLock { $0.buffer.y }, 1)
        XCTAssertEqual(term.withViewportLock { $0.buffer.x }, 95)

        // Shrink width 120 -> 50: historyLine wraps into 3 rows (50+50+10), cursorLine wraps into 2 rows (50+45)
        term.withLock { $0.resize(cols: 50, rows: 25) }

        let row0 = term.withViewportLock { $0.getLine(row: 0)?.translateToString(trimRight: true) } ?? ""
        let row1 = term.withViewportLock { $0.getLine(row: 1)?.translateToString(trimRight: true) } ?? ""
        let row2 = term.withViewportLock { $0.getLine(row: 2)?.translateToString(trimRight: true) } ?? ""
        let row3 = term.withViewportLock { $0.getLine(row: 3)?.translateToString(trimRight: true) } ?? ""
        let row4 = term.withViewportLock { $0.getLine(row: 4)?.translateToString(trimRight: true) } ?? ""

        XCTAssertEqual(row0 + row1 + row2, historyLine, "110-char history line must soft-wrap across 3 rows without truncation")
        XCTAssertEqual(row3 + row4, cursorLine, "95-char active cursor line must soft-wrap across 2 rows instead of being truncated at col 50")
        XCTAssertEqual(term.withViewportLock { $0.buffer.y }, 4, "Cursor must track onto wrapped continuation row")
        XCTAssertEqual(term.withViewportLock { $0.buffer.x }, 45, "Cursor column must track to wrapped offset 95 - 50 = 45")

        // Enlarge back 50 -> 120: both lines must unwrap cleanly back to single lines!
        term.withLock { $0.resize(cols: 120, rows: 25) }
        XCTAssertEqual(term.withViewportLock { $0.getLine(row: 0)?.translateToString(trimRight: true) }, historyLine)
        XCTAssertEqual(term.withViewportLock { $0.getLine(row: 1)?.translateToString(trimRight: true) }, cursorLine)
        XCTAssertEqual(term.withViewportLock { $0.buffer.y }, 1)
        XCTAssertEqual(term.withViewportLock { $0.buffer.x }, 95)
    }

    // MARK: - 6. Wide CJK Character Boundary Sanitization in Split Panes

    func testWideCJKBoundaryOverwriteCleansOrphanHalfCellsInSplitPane() {
        let term = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 25, scrollback: 500))

        // Write 6 wide CJK characters ("你好世界测试") starting at 1-based col 37 -> 0-based cols 36..47
        feedIntoStateGuard(term, text: "\u{1b}[1;37H你好世界测试")
        let line = term.withViewportLock { BufferLine(from: $0.buffer.lines[$0.buffer.yBase]) }
        XCTAssertEqual(line[36].width, 2) // 你
        XCTAssertEqual(line[37].width, 0)
        XCTAssertEqual(line[38].width, 2) // 好
        XCTAssertEqual(line[39].width, 0)

        // Overwrite starting at 0-based col 39 (second half of '好') through col 44 (first half of '测')
        let space = CharData(attribute: CharData.defaultAttr, scalar: UnicodeScalar(32), size: 1)
        line.fill(with: space, atCol: 39, len: 6)

        assertWideCellInvariants(in: line)
        XCTAssertEqual(line.translateToString(trimRight: true, skipNullCellsFollowingWide: true).dropFirst(36).prefix(1), "你")
        XCTAssertEqual(line[38].width, 1, "Cleaved left half of '好' at col 38 must be sanitized to width 1")
        XCTAssertEqual(line[45].width, 1, "Orphaned right half of '测' at col 45 must be sanitized to width 1")
        XCTAssertEqual(line[46].width, 2, "Untouched '试' at cols 46..47 must remain intact")

        // Also test copyFrom across a wide-char split boundary
        feedIntoStateGuard(term, text: "\u{1b}[2;37H你好世界测试")
        let src = term.withViewportLock { BufferLine(from: $0.buffer.lines[$0.buffer.yBase + 1]) }
        line.copyFrom(src, srcCol: 39, dstCol: 39, len: 6)
        assertWideCellInvariants(in: line)
    }

    private func assertWideCellInvariants(in line: BufferLine, file: StaticString = #filePath, line fileLine: UInt = #line) {
        for c in 0..<line.count {
            let w = line[c].width
            if w == 2 {
                XCTAssertLessThan(c + 1, line.count, "Width-2 cell cannot sit at final column \(c)", file: file, line: fileLine)
                XCTAssertEqual(line[c + 1].width, 0, "Width-2 cell at \(c) must be followed by width-0 continuation cell", file: file, line: fileLine)
            } else if w == 0 {
                XCTAssertGreaterThan(c, 0, "Width-0 continuation cell cannot sit at column 0", file: file, line: fileLine)
                XCTAssertEqual(line[c - 1].width, 2, "Width-0 cell at \(c) must be preceded by width-2 lead cell", file: file, line: fileLine)
            }
        }
    }
}
