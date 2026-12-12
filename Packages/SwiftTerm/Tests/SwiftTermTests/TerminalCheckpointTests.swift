import XCTest
@testable import SwiftTerm

final class TerminalCheckpointTests: XCTestCase {
    private let delegate = TerminalEventCollector()

    private func make(_ rows: Int = 24, _ cols: Int = 80, history: Int = 500) -> Terminal {
        Terminal(delegate: delegate, options: .init(cols: cols, rows: rows, scrollback: history))
    }

    func testBenchmark() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["AIRTTY_CHECKPOINT_BENCH"] == "1")
        for count in [10_000, 100_000] {
            let history = TerminalStateGuard(options: .init(cols: 80, rows: 24, scrollback: count))
            var log = ""
            for n in 0..<(count + 23) {
                log += "2026-12-12T10:32:18Z INFO task=\(n) service=ptyhost completed status=0\r\n"
            }
            var input = Array(log.utf8)[...]
            while !input.isEmpty { input = input.dropFirst(history.feed(input)) }
            XCTAssertEqual(history.withLock { $0.normalBuffer.yBase }, count)
            let start = ContinuousClock.now
            let state = try history.serializeState()
            let encode = start.duration(to: .now)
            let restored = TerminalStateGuard()
            let read = ContinuousClock.now
            try restored.restoreState(state)
            let decode = read.duration(to: .now)
            let dropped = try Terminal.truncatedScrollbackLines(in: state)
            print("Checkpoint \(count) scrollback rows, 80x24 numbered log: serialize+LZFSE \(encode), restore \(decode), \(state.count) bytes, dropped \(dropped)")
            XCTAssertEqual(dropped, 0)
            XCTAssertEqual(restored.withLock { $0.normalBuffer.yBase }, count)
        }
    }
    private func compare(_ t: Terminal, _ restored: Terminal) {
        XCTAssertEqual(t.cols, restored.cols)
        XCTAssertEqual(t.rows, restored.rows)
        XCTAssertEqual(t.isCurrentBufferAlternate, restored.isCurrentBufferAlternate)
        XCTAssertEqual(t.userScrolling, restored.userScrolling)
        XCTAssertEqual(t.viewport.unseenLinesBelow, restored.viewport.unseenLinesBelow)
        XCTAssertEqual(t.terminalTitle, restored.terminalTitle)
        XCTAssertEqual(t.terminalTitleStack, restored.terminalTitleStack)
        XCTAssertEqual(t.terminalIconStack, restored.terminalIconStack)
        XCTAssertEqual(t.gCharsets, restored.gCharsets)
        XCTAssertEqual(t.gLevel, restored.gLevel)
        XCTAssertEqual(t.currentAttribute, restored.currentAttribute)
        XCTAssertEqual(t.keyboardEnhancementFlags, restored.keyboardEnhancementFlags)
        XCTAssertEqual(t.mouseMode, restored.mouseMode)
        XCTAssertEqual(t.mouseProtocol, restored.mouseProtocol)
        XCTAssertEqual(t.applicationCursor, restored.applicationCursor)
        XCTAssertEqual(t.applicationKeypad, restored.applicationKeypad)
        XCTAssertEqual(t.isGraphemeClusterModeEnabled, restored.isGraphemeClusterModeEnabled)
        XCTAssertEqual(t.bracketedPasteMode, restored.bracketedPasteMode)
        XCTAssertEqual(t.cursorHidden, restored.cursorHidden)
        XCTAssertEqual(t.cursorBlink, restored.cursorBlink)
        XCTAssertEqual(t.options.cursorStyle, restored.options.cursorStyle)
        XCTAssertEqual(t.sendFocus, restored.sendFocus)
        XCTAssertEqual(t.originMode, restored.originMode)
        XCTAssertEqual(t.wraparound, restored.wraparound)
        XCTAssertEqual(t.insertMode, restored.insertMode)
        XCTAssertEqual(t.marginMode, restored.marginMode)
        XCTAssertEqual(t.isSynchronizedOutputActive, restored.isSynchronizedOutputActive)
        XCTAssertEqual(t.ansiColors, restored.ansiColors)
        XCTAssertEqual(t.parser.currentState, restored.parser.currentState)
        for (a,b) in [(t.normalBuffer, restored.normalBuffer), (t.altBuffer, restored.altBuffer)] {
            XCTAssertEqual(a.x, b.x)
            XCTAssertEqual(a.y, b.y)
            XCTAssertEqual(a.savedX, b.savedX)
            XCTAssertEqual(a.savedY, b.savedY)
            XCTAssertEqual(a.savedAttr, b.savedAttr)
            XCTAssertEqual(a.savedCharset, b.savedCharset)
            XCTAssertEqual(a.scrollTop, b.scrollTop)
            XCTAssertEqual(a.scrollBottom, b.scrollBottom)
            XCTAssertEqual(a.marginLeft, b.marginLeft)
            XCTAssertEqual(a.marginRight, b.marginRight)
            XCTAssertEqual(a.tabStops, b.tabStops)
            XCTAssertEqual(a.yBase, b.yBase)
            XCTAssertEqual(a.yDisp, b.yDisp)
            XCTAssertEqual(a.linesTop, b.linesTop)
            XCTAssertEqual(a.scrollback, b.scrollback)
            XCTAssertEqual(a.hasPendingWrap, b.hasPendingWrap)
            XCTAssertEqual(a.lines.count, b.lines.count)
            for row in 0..<a.lines.count {
                let left = a.lines[row], right = b.lines[row]
                XCTAssertEqual(left.isWrapped, right.isWrapped)
                XCTAssertEqual(left.renderMode, right.renderMode)
                XCTAssertEqual(left.semanticMarkers, right.semanticMarkers)
                XCTAssertEqual(left.count, right.count)
                for i in 0..<left.count {
                    let l = left[i], r = right[i]
                    XCTAssertEqual(t.getCharacter(for: l), restored.getCharacter(for: r))
                    XCTAssertEqual(l.width, r.width)
                    XCTAssertEqual(l.attribute, r.attribute)
                    XCTAssertEqual(l.getPayload() as? String, r.getPayload() as? String)
                }
            }
        }
    }

    func testRoundTripAndResume() throws {
        let esc = "\u{1b}", bel = "\u{7}"
        let c = esc + "[", osc = esc + "]"
        let shell = osc + "133;A" + bel + "host $ " + osc + "133;B" + bel
        let styled = c + "38;2;56;89;144;48;5;13;4m"
        let opened = osc + "8;id=7;https://example.com/目录?q=1" + bel
        let closed = osc + "8;;" + bel
        let vim = c + "?1049h" + c + "?25l" + c + "2;7r" + c + "3;4H" + esc + "7"
        let claude = c + "?2026h" + c + "?2027h" + c + "2J" + c + "H" + "╭─ Claude Code ─╮\r\n👩‍💻 编辑中"
        let cases: [(String, String)] = [
            (shell + "echo 中文", osc + "133;C" + bel + "\r\n中文\r\n" + osc + "133;D;0" + bel + shell),
            (vim + styled + "func main() {", esc + "8" + "insert" + c + "?1049l" + "shell"),
            (claude, c + "?2026l" + "\r\n╰─ Finished ─╯"),
            (opened + "文档", closed + " continued"),
            (esc + "(0" + "lqqq" + esc + "7", "k" + esc + "(B" + esc + "8" + "qq"),
            (c + "?1002h" + c + "?1006h" + c + "?1004h" + c + "?2004h" + c + ">7u" + c + "5 q",
             c + "?u" + c + "<u" + "keyboard")
        ]
        for (prefix, suffix) in cases {
            let terminal = make(8, 32, history: 20)
            let restored = make()
            terminal.feed(text: String(repeating: "history\r\n", count: 40))
            terminal.feed(text: osc + "2;first" + bel + c + "22;0t" + osc + "2;second" + bel)
            terminal.feed(text: styled + opened + "手册📚" + closed + c + "0m\r\n")
            terminal.feed(text: prefix)
            let state = try terminal.serializeState()
            XCTAssertFalse(state.isEmpty)
            try restored.restoreState(state)
            compare(terminal, restored)
            terminal.feed(text: suffix)
            restored.feed(text: suffix)
            compare(terminal, restored)
        }
    }

    func testCheckpointBetweenBytes() throws {
        for (value, cut) in [("👩‍💻", 2), ("\u{1b}[38;2;1;2;3mabc", 6),
                             ("\u{1b}]2;title\u{7}", 6), ("e\u{301}", 1)] {
            let t = make(3, 12)
            let data = Array(value.utf8)
            t.feed(buffer: data.prefix(cut))
            let restored = make()
            try restored.restoreState(t.serializeState())
            t.feed(buffer: data.dropFirst(cut))
            restored.feed(buffer: data.dropFirst(cut))
            compare(t, restored)
        }
    }

    func testResizedAfterLeavingAlternateScreen() throws {
        let t = make(12, 40)
        t.feed(text: "\u{1b}[?1049h\u{1b}[11;39H\u{1b}7\u{1b}[?1049l")
        t.resize(cols: 12, rows: 4)
        let restored = make()
        try restored.restoreState(t.serializeState())
        compare(t, restored)
        let resume = "\u{1b}[?1049h\u{1b}8x\u{1b}[?1049l"
        t.feed(text: resume)
        restored.feed(text: resume)
        compare(t, restored)
    }

    func testDisabledHistoryStaysDisabledAfterRestore() throws {
        let t = make(4, 8)
        t.changeScrollback(nil)
        t.feed(text: String(repeating: "abcd\r\n", count: 12))
        let restored = make()
        try restored.restoreState(t.serializeState())
        restored.feed(text: "more\r\n")
        t.feed(text: "more\r\n")
        compare(t, restored)
    }

    func testMidQueryCheckpointEmitsOneReplyOnContinuation() throws {
        let source = TerminalStateGuard()
        source.withLock { $0.feed(text: "\u{1b}[1m\u{1b}P$qm") }
        let restored = TerminalStateGuard()
        try restored.restoreState(source.serializeState())
        XCTAssertTrue(restored.drainEvents().isEmpty)
        for state in [source, restored] { state.withLock { $0.feed(text: "\u{1b}\\") } }
        let expected = source.drainEvents()
        XCTAssertEqual(expected.count, 1)
        XCTAssertEqual(restored.drainEvents(), expected)
    }

    func testRestoreAlternateScreenReportsOnlyTheNextTransition() throws {
        let source = TerminalStateGuard()
        source.withLock { $0.feed(text: "\u{1b}[?1049h") }
        let restored = TerminalStateGuard()
        try restored.restoreState(source.serializeState())
        XCTAssertTrue(restored.drainEvents().isEmpty)
        restored.withLock { $0.feed(text: "\u{1b}[?1049l\u{1b}[?1049l") }
        XCTAssertEqual(restored.drainEvents(), [.alternateScreen(false)])
    }

    func testEncodingFailsWhenOnlyTheHeaderFits() {
        let source = make()
        XCTAssertThrowsError(try source.serializeState(limit: 10)) {
            XCTAssertEqual($0 as? TerminalCheckpointError, .encodingFailed)
        }
    }

    func testNonFinitePromptTimeReportsMetadataEncodingFailure() {
        let source = make()
        let buffer = source.normalBuffer
        buffer.semanticTracker.recordPromptStart(
            in: buffer, row: 0, col: 0, now: Date(timeIntervalSinceReferenceDate: .infinity))
        XCTAssertThrowsError(try source.serializeState()) {
            XCTAssertEqual($0 as? TerminalCheckpointError, .encodingFailed)
        }
    }

    func testGuardPropagatesInvalidLineWidthAndReleasesReadAccess() throws {
        let state = TerminalStateGuard()
        state.withLock { $0.normalBuffer.lines[0] = BufferLine(cols: $0.cols - 1) }
        XCTAssertThrowsError(try state.serializeState()) {
            XCTAssertEqual($0 as? TerminalCheckpointError, .encodingFailed)
        }
        state.withLock { $0.normalBuffer.lines[0] = BufferLine(cols: $0.cols) }
        XCTAssertFalse(try state.serializeState().isEmpty)
    }

    func testTruncationAndVersion() throws {
        let source = make(4, 40, history: 5000)
        for n in 0..<5004 { source.feed(text: "line \(n) value=\(n * 1234567)\r\n") }
        source.setViewYDisp(4990)
        let full = try source.serializeState()
        let limit = full.count * 2 / 3
        let bytes = try source.serializeState(limit: limit)
        XCTAssertLessThanOrEqual(bytes.count, limit)
        let dropped = try Terminal.truncatedScrollbackLines(in: bytes)
        XCTAssertGreaterThan(dropped, 0)
        let restored = make()
        try restored.restoreState(bytes)
        XCTAssertEqual(restored.buffer.linesTop, source.buffer.linesTop + dropped)
        XCTAssertEqual(restored.buffer.yBase, source.buffer.yBase - dropped)
        XCTAssertEqual(restored.buffer.yDisp, source.buffer.yDisp - dropped)
        for row in 0..<restored.buffer.lines.count {
            XCTAssertEqual(restored.buffer.lines[row].translateToString(),
                           source.buffer.lines[row + dropped].translateToString())
        }
        var bad = bytes
        bad[4] = 2
        XCTAssertThrowsError(try restored.restoreState(bad)) {
            XCTAssertEqual($0 as? TerminalCheckpointError, .unsupportedVersion(2))
        }
        XCTAssertThrowsError(try restored.restoreState(bytes.dropLast()))
        XCTAssertThrowsError(try restored.restoreState(Data()))
        XCTAssertEqual(restored.buffer.linesTop, source.buffer.linesTop + dropped)
    }

    func testImagesExcluded() throws {
        struct Image: TerminalImage {
            let pixelWidth = 8, pixelHeight = 10
            var col = 2
        }
        let source = make(5, 10)
        source.feed(text: "ab\u{10eeee}cd")
        source.buffer.attachImage(Image(), toLineAt: 0)
        let restored = make()
        try restored.restoreState(source.serializeState())
        XCTAssertFalse(restored.buffer.hasAnyImages)
        XCTAssertNil(restored.buffer.lines[0].images)
        XCTAssertEqual(restored.buffer.lines[0][2].code, 0)
        XCTAssertEqual(restored.buffer.lines[0][1].getCharacter(), "b")
    }

    func testInFlightImagesDoNotStorePayloadOrLeakText() throws {
        for (prefix, suffix) in [("\u{1b}_Gf=100;", "\u{1b}\\"), ("\u{1b}]1337;File=inline=1:", "\u{7}"),
                                 ("\u{1b}Pq", "\u{1b}\\")] {
            let source = make(5, 10)
            source.feed(text: "x" + prefix + String(repeating: "A", count: 1024))
            let restored = make()
            try restored.restoreState(source.serializeState())
            XCTAssertTrue(restored.parser._osc.isEmpty)
            XCTAssertLessThanOrEqual(restored.parser._apc.count, 1)
            XCTAssertNil(restored.parser.activeDcsHandler)
            restored.feed(text: "AAA" + suffix + "y")
            XCTAssertEqual(restored.buffer.lines[0].translateToString(trimRight: true), "xy")
            XCTAssertEqual(restored.terminalTitle, "")
        }
    }

    func testInvalidMetadataRejectsNegativeHistoryBase() throws {
        let t = make()
        let meta = CheckpointMetadata(t, viewport: CheckpointViewport(t))
        let data = try JSONEncoder().encode(meta)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var screen = try XCTUnwrap(json["normal"] as? [String: Any])
        screen["base"] = -1
        json["normal"] = screen
        let invalid = try JSONDecoder().decode(CheckpointMetadata.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertThrowsError(try invalid.validatedAttribute(dropped: 0))
    }
}
