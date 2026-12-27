import XCTest
@testable import SwiftTerm

final class TerminalSliceTests: XCTestCase {
    private struct Cell: Equatable {
        let char: Character
        let width: Int8
        let attribute: Attribute
        let link: String?
    }

    private struct Screen: Equatable {
        let cells: [[Cell]]
        let wrap: [Bool]
        let x, y, top, base: Int

        init(_ buffer: Buffer, _ terminal: Terminal) {
            let lines = (0..<buffer.lines.count).map { buffer.lines[$0] }
            cells = lines.map { line in
                line.getData().map {
                    Cell(char: terminal.getCharacter(for: $0), width: $0.width,
                         attribute: $0.attribute, link: $0.getPayload() as? String)
                }
            }
            wrap = lines.map(\.isWrapped)
            x = buffer.x
            y = buffer.y
            top = buffer.yDisp
            base = buffer.yBase
        }
    }

    private struct Result: Equatable {
        let normal, alternate: Screen
        let inAlternate, hidden, bracketed, cursorMode, grapheme: Bool
        let events: [TerminalParseEvent]
    }

    private func parse(_ text: String, maxSlice: Int, queryResponsePolicy: TerminalQueryResponsePolicy = .remoteSafe) -> Result {
        let state = TerminalStateGuard(options: .init(cols: 80, rows: 24, scrollback: 50, queryResponsePolicy: queryResponsePolicy))
        let input = Array(text.utf8)
        var events: [TerminalParseEvent] = []
        if maxSlice == 0 {
            state.withLock { $0.feed(byteArray: input) }
            events = state.drainEvents()
        } else {
            var seed: UInt64 = 123
            var bytes = input[...]
            while !bytes.isEmpty {
                seed = seed &* 6364136223846793005 &+ 1
                let size = 1 + Int((seed >> 32) % UInt64(maxSlice))
                let consumed = state.feed(bytes, budget: .init(bytes: size))
                guard consumed > 0 && consumed <= min(size, bytes.count) else {
                    XCTFail("Invalid consumed count \(consumed)")
                    break
                }
                events += state.drainEvents()
                bytes = bytes.dropFirst(consumed)
            }
        }
        XCTAssertTrue(state.drainEvents().isEmpty)
        return state.readContent { terminal in
            // This fixture has no other owners. Copy viewport scalars under lock too.
            state.withViewportLock { _ in
                Result(normal: Screen(terminal.normalBuffer, terminal), alternate: Screen(terminal.altBuffer, terminal),
                       inAlternate: terminal.isCurrentBufferAlternate, hidden: terminal.cursorHidden,
                       bracketed: terminal.bracketedPasteMode, cursorMode: terminal.applicationCursor,
                       grapheme: terminal.isGraphemeClusterModeEnabled, events: events)
            }
        }
    }

    func testWholeBytewiseAndSeededSlicesMatch() {
        // Local xterm-256color vim -Nu NONE PTY recording and GNU ls --color=always.
        let vim = "\u{1b}[?1049h\u{1b}[>4;2m\u{1b}[?1h\u{1b}=\u{1b}[?2004h\u{1b}[?1004h\u{1b}[1;24r"
            + "\u{1b}[?12h\u{1b}[?12l\u{1b}[22;2t\u{1b}[22;1t\u{1b}[27m\u{1b}[23m\u{1b}[29m\u{1b}[m"
            + "\u{1b}[H\u{1b}[2J\u{1b}[27m\u{1b}[23m\u{1b}[29m\u{1b}[m"
            + "\u{1b}[H\u{1b}[2J\u{1b}[?25l\u{1b}[1;1H中文 hello\r\n\u{1b}[94m~"
            + String(repeating: " ", count: 79)
            + (3...23).map { "\u{1b}[\($0);1H~" + String(repeating: " ", count: 79) }.joined()
        let vimExit = "\u{1b}[m\u{1b}[24;1H\u{1b}[?2004l\u{1b}[>4;m\u{1b}[23;2t\u{1b}[23;1t\u{1b}[?1004l"
            + "\u{1b}[?2004l\u{1b}[?1l\u{1b}>\u{1b}[?1049l\u{1b}[?25h\u{1b}[>4;m"
        let ls = "\u{1b}[0m\u{1b}[1;36mSSHMonKit\u{1b}[0m\r\n\u{1b}[1;36mSwiftTerm\u{1b}[0m\r\n"
        // Alacritty tmux_htop PTY recording, bytes 1667..<2796 (see UPSTREAM.md).
        let htop = "\u{1b}[2d  \u{1b}[36m0  \u{1b}[39m\u{1b}[1m[\u{1b}[30m                          nan%\u{1b}[39m]"
            + "\u{1b}(B\u{1b}[m   \u{1b}[36mTasks: \u{1b}[1m363\u{1b}[24;1H\u{1b}(B\u{1b}[m\u{1b}[30m"
            + "\u{1b}[43m1:htop*"
            + "\u{1b}[44m                                                                         \u{1b}(B"
            + "\u{1b}[m\u{1b}[24;1H\u{1b}[1;24r\u{1b}[H\u{1b}[2;51H\u{1b}[1;23r\u{1b}[H\u{1b}[2;51H\u{1b}[36m, "
            + "\u{1b}[32m\u{1b}[1m1608\u{1b}(B\u{1b}[m\u{1b}[32m thr\u{1b}[36m; \u{1b}[32m\u{1b}[1m1\u{1b}(B"
            + "\u{1b}[m\u{1b}[36m running\u{1b}[3;3H1  \u{1b}[39m\u{1b}[1m["
            + "\u{1b}[30m                          nan\u{1b}[1;24r\u{1b}[H\u{1b}[3;36H\u{1b}(B\u{1b}[m"
            + "\u{1b}[1;23r\u{1b}[H\u{1b}[3;36H\u{1b}[30m\u{1b}[1m%\u{1b}[39m]\u{1b}(B\u{1b}[m   "
            + "\u{1b}[36mLoad average: \u{1b}[39m\u{1b}[1m1.71 \u{1b}[36m1.83 \u{1b}(B\u{1b}[m\u{1b}[36m1.80 "
            + "\u{1b}[4;3H2  \u{1b}[39m\u{1b}[1m[\u{1b}[30m                          \u{1b}[1;24r\u{1b}[H"
            + "\u{1b}[4;33H\u{1b}(B\u{1b}[m\u{1b}[1;23r\u{1b}[H\u{1b}[4;33H\u{1b}[30m\u{1b}[1mnan%\u{1b}[39m]"
            + "\u{1b}(B\u{1b}[m   \u{1b}[36mUptime: \u{1b}[1m2 days, 06:35:30\u{1b}[5;3H\u{1b}(B\u{1b}[m"
            + "\u{1b}[36m3  \u{1b}[39m\u{1b}[1m[\u{1b}[30m                          nan%\u{1b}[1;24r\u{1b}[H"
            + "\u{1b}[5;37H\u{1b}(B\u{1b}[m\u{1b}[1;23r\u{1b}[H\u{1b}[5;37H\u{1b}[1m]\u{1b}[6;3H\u{1b}(B\u{1b}[m"
            + "\u{1b}[36mMem\u{1b}[39m\u{1b}[1m[\u{1b}(B\u{1b}[m\u{1b}[32m||||||||||||||||||\u{1b}[34m|9"
            + "\u{1b}[33m.25G/16.0\u{1b}[30m\u{1b}[1mG\u{1b}[39m]\u{1b}[7;3H\u{1b}(B\u{1b}[m\u{1b}[36mSwp"
            + "\u{1b}[1;24r\u{1b}[H\u{1b}[7;6H\u{1b}(B\u{1b}[m\u{1b}[1;23r\u{1b}[H\u{1b}[7;6H\u{1b}[1m[\u{1b}(B"
            + "\u{1b}[m\u{1b}[31m|||||||||||||||\u{1b}[30m\u{1b}[1m    1000M/2.00G\u{1b}[39m]\u{1b}[9;1H\u{1b}(B"
            + "\u{1b}[m\u{1b}[30m\u{1b}[42m  PID USER      PRI  NI  VIRT   RES S \u{1b}[1;24r\u{1b}[H"
            + "\u{1b}[9;39H\u{1b}(B\u{1b}[m\u{1b}[1;23r\u{1b}[H\u{1b}[9;39H\u{1b}[30m\u{1b}[46mCPU% "
            + "\u{1b}[42mMEM%   TIME+  Command                "
        // Local Claude Code help plus a reconstructed synchronized repaint.
        let claude = "Claude Code - starts an interactive session by default, use -p/--print for\r\nnon-interactive output\r\n"
            + "\u{1b}[?2026h\u{1b}[33m⠋\u{1b}[0m Claude Code · 正在分析日志 (/var/log/nginx/access.log)\r\n"
            + "\u{1b}[1A\r\u{1b}[2K✳ Working…\u{1b}[?2026l"
        let unicode = "\u{1b}[?2027h" + String(repeating: "Ａ中👩🏽‍💻e\u{301}🇨🇳1️⃣，👍🏽☕️→宽", count: 30)
        let edits = "\u{1b}[?7l" + String(repeating: "J", count: 110)
            + "\r中\u{1b}[4hinsert\u{1b}[4l\u{1b}[?7h\u{1b}[3P\u{1b}[38;2;21;55;124m✓"
            + "\u{1b}]8;;https://example.org/文\u{7}链接\u{1b}]8;;\u{7}"
        for (name, text) in [("vim", vim), ("vim exit", vim + vimExit), ("htop", htop), ("Claude Code", claude),
                             ("ls", ls), ("unicode", unicode), ("edits", edits),
                             ("DEL", "ab\u{7f}界c")] {
            let full = parse(text, maxSlice: 0)
            for limit in [1, 7, 61, 4096] {
                XCTAssertTrue(parse(text, maxSlice: limit) == full, "\(name) limit \(limit)")
            }
        }
    }

    func testDelegateEventOrderAndReplies() throws {
        let input = "\u{1b}]2;终端\u{7}\u{1b}]7;file:///tmp\u{7}\u{1b}]133;A\u{7}$ "
            + "\u{1b}]133;B\u{7}false\u{1b}]133;C\u{7}\r\n\u{1b}]133;D;1\u{7}"
            + "\u{1b}[?1049h\u{1b}[?2026h\u{7}\u{1b}[?2026l\u{1b}[?1049l"
            + "\u{1b}]52;c;YWJj\u{7}\u{1b}]777;notify;title;body\u{7}\u{1b}]9;hello\u{7}"
            + "\u{1b}[?3h\u{1b}[c\u{1b}[5n\u{1b}[6n\u{1b}[?u\u{1b}P$qm\u{1b}\\"
        let result = parse(input, maxSlice: 0, queryResponsePolicy: .localFull)
        let expected: [TerminalParseEvent] = [
            .title("终端"), .workingDirectory(try XCTUnwrap(URL(string: "file:///tmp"))),
            .semanticMark(.promptStart), .semanticMark(.commandStart),
            .semanticMark(.commandExecuted), .semanticMark(.commandFinished(exitCode: 1)),
            .semanticCommandFinished(.init(blockID: 1, command: "false", exitCode: 1)),
            .alternateScreen(true), .synchronizedOutput(true), .bell, .synchronizedOutput(false),
            .alternateScreen(false), .clipboardCopy(Data("abc".utf8)),
            .notification(title: "title", body: "body"), .notification(title: "", body: "hello"),
            .sizeChanged(cols: 132, rows: 24)
        ]
        XCTAssertEqual(Array(result.events.prefix(expected.count)), expected)
        let replies = result.events.dropFirst(expected.count).compactMap { event -> String? in
            if case .send(let data) = event { return String(decoding: data, as: UTF8.self) }
            return nil
        }
        XCTAssertEqual(replies.count, 5)
        XCTAssertTrue(replies.first?.hasPrefix("\u{1b}[?") == true)
        XCTAssertEqual(Array(replies.dropFirst()), ["\u{1b}[0n", "\u{1b}[1;1R", "\u{1b}[?0u", "\u{1b}P1$r0m\u{1b}\\"])
        for limit in [1, 3, 17] {
            XCTAssertEqual(parse(input, maxSlice: limit, queryResponsePolicy: .localFull).events, result.events)
        }
    }

    func testStringTerminatorsAndCancelledRequestsAtEveryCut() {
        // 东 ends in 0x9C, which is also the standalone C1 string terminator.
        // Cancelling DECRQSS must not leave a handler for the next unknown DCS.
        let start = Array("\u{1b}]2;东🎉".utf8) + [0x9c]
        let bytes = start + Array("\u{1b}P$qm\u{18}\u{1b}P+xfoo\u{1b}\\\u{1b}[5n".utf8)
        for cut in 0...bytes.count {
            let state = TerminalStateGuard()
            XCTAssertEqual(state.feed(bytes.prefix(cut)), cut)
            let before = state.drainEvents()
            XCTAssertEqual(state.feed(bytes.dropFirst(cut)), bytes.count - cut)
            XCTAssertEqual(before + state.drainEvents(),
                           [.title("东🎉"), .send(Data("\u{1b}[0n".utf8))], "cut \(cut)")
        }
    }

    func testResumedOSC133WithoutActiveBlock() {
        let text = "\u{1b}]133;D;7\u{7}\u{1b}]133;A\u{7}\u{1b}]133;D;0\u{7}\u{1b}]133;D;2\u{7}"
        XCTAssertEqual(parse(text, maxSlice: 1).events, [
            .semanticMark(.commandFinished(exitCode: 7)), .semanticMark(.promptStart),
            .semanticMark(.commandFinished(exitCode: 0)),
            .semanticMark(.commandFinished(exitCode: 2))
        ])
    }

    func testBudgetAndMonotonicDeadline() throws {
        let state = TerminalStateGuard()
        XCTAssertEqual(state.feed([]), 0)
        let bytes = Array(repeating: UInt8(ascii: "x"), count: 100_000)
        XCTAssertLessThanOrEqual(state.feed(bytes[...], budget: .init(time: .nanoseconds(1))), 256)
        XCTAssertLessThanOrEqual(state.feed(bytes[...], budget: .init(bytes: 100_000)), 65_536)
        let begin = Array("\u{1b}[?2026h".utf8)
        let before = ContinuousClock.now
        XCTAssertEqual(state.feed(begin[...]), begin.count)
        let deadline = try XCTUnwrap(state.synchronizedOutputDeadline)
        XCTAssertGreaterThanOrEqual(deadline, before + .milliseconds(150))
        XCTAssertLessThanOrEqual(deadline, .now + .milliseconds(150))
        _ = state.feed(begin[...])
        XCTAssertEqual(state.synchronizedOutputDeadline, deadline)
        XCTAssertFalse(state.expireSynchronizedOutput(at: deadline - .nanoseconds(1)))
        XCTAssertTrue(state.expireSynchronizedOutput(at: deadline))
        XCTAssertFalse(state.expireSynchronizedOutput(at: deadline))
        XCTAssertEqual(state.drainEvents(), [.synchronizedOutput(true), .synchronizedOutput(false)])
    }
}
