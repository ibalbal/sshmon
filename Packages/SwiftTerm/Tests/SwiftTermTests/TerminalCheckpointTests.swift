import XCTest
@testable import SwiftTerm

final class TerminalCheckpointTests: XCTestCase {
    private func make(_ rows: Int = 24, _ cols: Int = 80, history: Int = 500) -> TerminalStateGuard {
        TerminalStateGuard(options: .init(cols: cols, rows: rows, scrollback: history))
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

    private struct Cell: Equatable {
        let character: Character
        let width: Int8
        let attribute: Attribute
        let link: String?
    }

    private struct Row: Equatable {
        let wrapped: Bool
        let mode: BufferLine.RenderLineMode
        let markers: [BufferLineSemanticMarker]?
        let cells: [Cell]
    }

    private func rows(_ state: TerminalStateGuard, screen: KeyPath<Terminal, Buffer>) -> [Row] {
        state.readContent { terminal in
            let buffer = terminal[keyPath: screen]
            return (0..<buffer.lines.count).map { index in
                let line = buffer.lines[index]
                let cells = (0..<line.count).map { column in
                    let cell = line[column]
                    return Cell(character: terminal.getCharacter(for: cell), width: cell.width,
                                attribute: cell.attribute, link: cell.getPayload() as? String)
                }
                return Row(wrapped: line.isWrapped, mode: line.renderMode, markers: line.semanticMarkers, cells: cells)
            }
        }
    }

    private func compare(_ source: TerminalStateGuard, _ restored: TerminalStateGuard) {
        func check<Value: Equatable>(_ path: KeyPath<Terminal, Value>, line: UInt = #line) {
            let before = source.withViewportLock { $0[keyPath: path] }
            let after = restored.withViewportLock { $0[keyPath: path] }
            XCTAssertEqual(before, after, line: line)
        }
        check(\.cols)
        check(\.rows)
        check(\.isCurrentBufferAlternate)
        check(\.userScrolling)
        check(\.viewport.unseenLinesBelow)
        check(\.terminalTitle)
        check(\.terminalTitleStack)
        check(\.terminalIconStack)
        check(\.gCharsets)
        check(\.gLevel)
        check(\.currentAttribute)
        check(\.keyboardEnhancementFlags)
        check(\.mouseMode)
        check(\.mouseProtocol)
        check(\.applicationCursor)
        check(\.applicationKeypad)
        check(\.isGraphemeClusterModeEnabled)
        check(\.bracketedPasteMode)
        check(\.cursorHidden)
        check(\.cursorBlink)
        check(\.options.cursorStyle)
        check(\.sendFocus)
        check(\.originMode)
        check(\.wraparound)
        check(\.insertMode)
        check(\.marginMode)
        check(\.isSynchronizedOutputActive)
        check(\.ansiColors)
        check(\.parser.currentState)
        for screen in [\Terminal.normalBuffer, \Terminal.altBuffer] {
            func checkBuffer<Value: Equatable>(_ path: KeyPath<Buffer, Value>, line: UInt = #line) {
                check(screen.appending(path: path), line: line)
            }
            checkBuffer(\.x)
            checkBuffer(\.y)
            checkBuffer(\.savedX)
            checkBuffer(\.savedY)
            checkBuffer(\.savedAttr)
            checkBuffer(\.savedCharset)
            checkBuffer(\.scrollTop)
            checkBuffer(\.scrollBottom)
            checkBuffer(\.marginLeft)
            checkBuffer(\.marginRight)
            checkBuffer(\.tabStops)
            checkBuffer(\.yBase)
            checkBuffer(\.yDisp)
            checkBuffer(\.linesTop)
            checkBuffer(\.scrollback)
            checkBuffer(\.hasPendingWrap)
            checkBuffer(\.lines.count)
            XCTAssertEqual(rows(source, screen: screen), rows(restored, screen: screen))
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
            // Cold restore starts a new output generation. Compare the same boundary on
            // the live engine so a later OSC 133 C cannot resume the old command.
            terminal.advanceSemanticOutputGeneration()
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
        t.withLock { $0.resize(cols: 12, rows: 4) }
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
        t.withLock { $0.changeScrollback(nil) }
        t.feed(text: String(repeating: "abcd\r\n", count: 12))
        let restored = make()
        try restored.restoreState(t.serializeState())
        restored.feed(text: "more\r\n")
        t.feed(text: "more\r\n")
        compare(t, restored)
    }

    func testMidQueryCheckpointEmitsOneReplyOnContinuation() throws {
        let source = TerminalStateGuard(options: .init(queryResponsePolicy: .localFull))
        source.withLock { $0.feed(text: "\u{1b}[1m\u{1b}P$qm") }
        let restored = TerminalStateGuard(options: .init(queryResponsePolicy: .localFull))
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
        source.withLock {
            let buffer = $0.normalBuffer
            buffer.semanticTracker.recordPromptStart(
                in: buffer, row: 0, col: 0, now: Date(timeIntervalSinceReferenceDate: .infinity))
        }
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
        source.withLock { $0.setViewYDisp(4990) }
        let full = try source.serializeState()
        let limit = full.count * 2 / 3
        let bytes = try source.serializeState(limit: limit)
        XCTAssertLessThanOrEqual(bytes.count, limit)
        let dropped = try Terminal.truncatedScrollbackLines(in: bytes)
        XCTAssertGreaterThan(dropped, 0)
        let restored = make()
        try restored.restoreState(bytes)
        XCTAssertEqual(restored.withViewportLock { $0.buffer.linesTop }, source.withViewportLock { $0.buffer.linesTop } + dropped)
        XCTAssertEqual(restored.withViewportLock { $0.buffer.yBase }, source.withViewportLock { $0.buffer.yBase } - dropped)
        XCTAssertEqual(restored.withViewportLock { $0.buffer.yDisp }, source.withViewportLock { $0.buffer.yDisp } - dropped)
        let count = restored.withViewportLock { $0.buffer.lines.count }
        for row in 0..<count {
            XCTAssertEqual(restored.withViewportLock { $0.buffer.lines[row].translateToString() },
                           source.withViewportLock { $0.buffer.lines[row + dropped].translateToString() })
        }
        var bad = bytes
        bad[4] = 2
        XCTAssertThrowsError(try restored.restoreState(bad)) {
            XCTAssertEqual($0 as? TerminalCheckpointError, .unsupportedVersion(2))
        }
        XCTAssertThrowsError(try restored.restoreState(bytes.dropLast()))
        XCTAssertThrowsError(try restored.restoreState(Data()))
        XCTAssertEqual(restored.withViewportLock { $0.buffer.linesTop }, source.withViewportLock { $0.buffer.linesTop } + dropped)
    }

    func testImagesExcluded() throws {
        struct Image: TerminalImage {
            let pixelWidth = 8, pixelHeight = 10
            var col = 2
        }
        let source = make(5, 10)
        source.feed(text: "ab\u{10eeee}cd")
        source.withLock { $0.buffer.attachImage(Image(), toLineAt: 0) }
        let restored = make()
        try restored.restoreState(source.serializeState())
        XCTAssertFalse(restored.withViewportLock { $0.buffer.hasAnyImages })
        XCTAssertTrue(restored.withViewportLock { $0.buffer.lines[0].images == nil })
        XCTAssertEqual(restored.withViewportLock { $0.buffer.lines[0][2].code }, 0)
        XCTAssertEqual(restored.withViewportLock { $0.buffer.lines[0][1].getCharacter() }, "b")
    }

    func testInFlightImagesDoNotStorePayloadOrLeakText() throws {
        for (prefix, suffix) in [("\u{1b}_Gf=100;", "\u{1b}\\"), ("\u{1b}]1337;File=inline=1:", "\u{7}"),
                                 ("\u{1b}Pq", "\u{1b}\\")] {
            let source = make(5, 10)
            source.feed(text: "x" + prefix + String(repeating: "A", count: 1024))
            let restored = make()
            try restored.restoreState(source.serializeState())
            XCTAssertTrue(restored.withViewportLock { $0.parser._osc.isEmpty })
            XCTAssertLessThanOrEqual(restored.withViewportLock { $0.parser._apc.count }, 1)
            XCTAssertTrue(restored.withViewportLock { $0.parser.activeDcsHandler == nil })
            restored.feed(text: "AAA" + suffix + "y")
            XCTAssertEqual(restored.withViewportLock { $0.buffer.lines[0].translateToString(trimRight: true) }, "xy")
            XCTAssertEqual(restored.withViewportLock { $0.terminalTitle }, "")
        }
    }

    func testInvalidMetadataRejectsNegativeHistoryBase() throws {
        let t = make()
        let meta = t.withViewportLock { CheckpointMetadata($0, viewport: CheckpointViewport($0)) }
        let data = try JSONEncoder().encode(meta)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var screen = try XCTUnwrap(json["normal"] as? [String: Any])
        screen["base"] = -1
        json["normal"] = screen
        let invalid = try JSONDecoder().decode(CheckpointMetadata.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertThrowsError(try invalid.validatedAttribute(dropped: 0))
    }
}
