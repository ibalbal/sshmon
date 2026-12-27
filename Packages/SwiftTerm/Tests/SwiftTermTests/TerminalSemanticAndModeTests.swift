#if os(macOS)
import XCTest
@testable import SwiftTerm

final class TerminalSemanticAndModeTests: XCTestCase {
    func testOSC133DispatchesOneMarkForOrphanCompletion() {
        let state = TerminalStateGuard()
        state.feed(text: "\u{1b}]133;D;7\u{07}")
        XCTAssertEqual(state.drainEvents(), [.semanticMark(.commandFinished(exitCode: 7))])
    }

    func testOSC133SemanticBlocksLifecycleOutputExtractionAndNavigation() {
        let terminal = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 12, scrollback: 200))

        // Command 1: multi-line output, exit code 0
        terminal.feed(text: "\u{1b}]133;A\u{07}user@host:~$ \u{1b}]133;B\u{07}ls -1\r\n\u{1b}]133;C\u{07}alpha.txt\r\nbeta.go\r\n\u{1b}]133;D;0\u{07}")
        // Command 2: zero output (`true`), exit code 0
        terminal.feed(text: "\u{1b}]133;A\u{07}user@host:~$ \u{1b}]133;B\u{07}true\r\n\u{1b}]133;C\u{07}\u{1b}]133;D;0\u{07}")
        // Command 3: failing command, exit code 127
        terminal.feed(text: "\u{1b}]133;A\u{07}user@host:~$ \u{1b}]133;B\u{07}badcmd --flag\r\n\u{1b}]133;C\u{07}command not found: badcmd\r\n\u{1b}]133;D;127\u{07}")
        // Pad output in command 4 (currently running) so earlier prompts scroll into history
        terminal.feed(text: "\u{1b}]133;A\u{07}user@host:~$ \u{1b}]133;B\u{07}seq 1 30\r\n\u{1b}]133;C\u{07}")
        for i in 1...30 {
            terminal.feed(text: "row-\(i)\r\n")
        }

        let marks = terminal.drainEvents().filter {
            if case .semanticMark = $0 { return true }
            return false
        }
        XCTAssertEqual(marks.count, 15)
        let blocks = terminal.withViewportLock { $0.semanticCommandBlocks }
        XCTAssertEqual(blocks.count, 4)

        XCTAssertEqual(blocks[0].phase, .finished)
        XCTAssertEqual(blocks[0].commandText, "ls -1")
        XCTAssertEqual(blocks[0].exitCode, 0)
        XCTAssertEqual(blocks[0].isSuccess, true)
        XCTAssertNotNil(blocks[0].duration)
        XCTAssertEqual(terminal.withViewportLock { $0.extractCommandOutput(for: blocks[0]) }, "alpha.txt\nbeta.go")
        XCTAssertEqual(terminal.withViewportLock { $0.extractCommandOutput(for: blocks[0], includeCommand: true) }, "$ ls -1\nalpha.txt\nbeta.go")

        XCTAssertEqual(blocks[1].commandText, "true")
        XCTAssertNil(blocks[1].outputRowRange)
        XCTAssertEqual(terminal.withViewportLock { $0.extractCommandOutput(for: blocks[1]) }, "")

        XCTAssertEqual(blocks[2].commandText, "badcmd --flag")
        XCTAssertEqual(blocks[2].exitCode, 127)
        XCTAssertEqual(blocks[2].isSuccess, false)
        XCTAssertEqual(terminal.withViewportLock { $0.lastCompletedCommandBlock }?.id, blocks[2].id)
        XCTAssertEqual(terminal.withViewportLock { $0.extractCommandOutput(for: blocks[2]) }, "command not found: badcmd")

        XCTAssertEqual(blocks[3].phase, .running)
        XCTAssertEqual(terminal.withViewportLock { $0.activeRunningCommandBlock }?.id, blocks[3].id)
        XCTAssertNotNil(blocks[3].liveDuration())

        // Verify prompt start rows increase strictly across history so prompt-jump scrolling works cleanly.
        XCTAssertLessThan(blocks[0].promptStartRow, blocks[1].promptStartRow)
        XCTAssertLessThan(blocks[1].promptStartRow, blocks[2].promptStartRow)
        XCTAssertLessThan(blocks[2].promptStartRow, blocks[3].promptStartRow)
    }

    func testOSC133SemanticBlocksSurviveScrollbackRotationHistoryShrinkAndWidthReflow() {
        let terminal = TerminalStateGuard(options: TerminalOptions(cols: 50, rows: 8, scrollback: 25))

        for idx in 0..<12 {
            let longCmd = "echo block_\(idx)_payload_abcdefghijklmnopqrstuvwxyz_0123456789"
            terminal.feed(text: "\u{1b}]133;A\u{07}[p\(idx)]$ \u{1b}]133;B\u{07}\(longCmd)\r\n\u{1b}]133;C\u{07}out_\(idx)_line1_wrapping_across_columns_cleanly_xyz\r\nout_\(idx)_line2\r\n\u{1b}]133;D;\(idx % 2)\u{07}")
        }

        XCTAssertGreaterThan(terminal.withViewportLock { $0.buffer.linesTop }, 0, "Scrollback circular buffer must have rotated")
        let beforeReflow = terminal.withViewportLock { $0.semanticCommandBlocks }
        XCTAssertFalse(beforeReflow.isEmpty)
        let lastBefore = beforeReflow.last!
        XCTAssertEqual(lastBefore.commandText, "echo block_11_payload_abcdefghijklmnopqrstuvwxyz_0123456789")
        XCTAssertEqual(lastBefore.exitCode, 1)
        XCTAssertEqual(terminal.withViewportLock { $0.extractCommandOutput(for: lastBefore) }, "out_11_line1_wrapping_across_columns_cleanly_xyz\nout_11_line2")

        // Narrow reflow (50 -> 22 cols) expands wrapped command & output ranges without losing markers
        terminal.withLock { $0.resize(cols: 22, rows: 8) }
        let narrowed = terminal.withViewportLock { $0.semanticCommandBlocks }.last!
        XCTAssertEqual(narrowed.commandText, lastBefore.commandText)
        XCTAssertEqual(narrowed.exitCode, 1)
        XCTAssertEqual(terminal.withViewportLock { $0.extractCommandOutput(for: narrowed) }, "out_11_line1_wrapping_across_columns_cleanly_xyz\nout_11_line2")

        // Wide reflow (22 -> 90 cols) merges wrapped rows back into compact single rows
        terminal.withLock { $0.resize(cols: 90, rows: 8) }
        let widened = terminal.withViewportLock { $0.semanticCommandBlocks }.last!
        XCTAssertEqual(widened.commandText, lastBefore.commandText)
        XCTAssertEqual(widened.exitCode, 1)
        XCTAssertEqual(terminal.withViewportLock { $0.extractCommandOutput(for: widened) }, "out_11_line1_wrapping_across_columns_cleanly_xyz\nout_11_line2")

        // Shrinking scrollback trims oldest lines while keeping surviving block coordinates valid
        terminal.withLock { $0.changeScrollback(10) }
        let afterShrink = terminal.withViewportLock { $0.semanticCommandBlocks }
        XCTAssertFalse(afterShrink.isEmpty)
        XCTAssertEqual(afterShrink.last?.commandText, lastBefore.commandText)
        for block in afterShrink {
            XCTAssertGreaterThanOrEqual(block.promptStartRow, 0)
            XCTAssertLessThan(block.fullRowRange.upperBound, terminal.withViewportLock { $0.displayBuffer.lines.count })
        }
    }

    func testOSC777NotificationDelegateHandlesBELAndSTTerminators() {
        let terminal = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24))

        terminal.feed(text: "\u{1b}]777;notify;Claude 待审批;请确认执行 rm -rf build; step=2\u{07}")
        terminal.feed(text: "\u{1b}]777;notify;编译完成;耗时 1.8s\u{1b}\\")

        XCTAssertEqual(terminal.drainEvents(), [
            .notification(title: "Claude 待审批", body: "请确认执行 rm -rf build; step=2"),
            .notification(title: "编译完成", body: "耗时 1.8s")
        ])
    }

    func testOSC8UTF8HyperlinksAndSemanticLinkHitClassification() {
        let terminal = TerminalStateGuard(options: TerminalOptions(cols: 100, rows: 12, scrollback: 50))

        // Set live CWD via OSC 7
        terminal.feed(text: "\u{1b}]7;file://prod-node/srv/app/backend\u{07}")

        // Row 0: Explicit UTF-8 OSC 8 link with matrix/query semicolons
        let utf8URL = "https://example.com/文档/架构设计.md?lang=zh;v=2"
        terminal.feed(text: "\u{1b}]8;id=doc1;\(utf8URL)\u{1b}\\查看架构文档\u{1b}]8;;\u{1b}\\ plain\r\n")
        // Row 1: Bare localhost & 127.0.0.1 listeners
        terminal.feed(text: "Dev server ready at localhost:5173/dashboard and http://127.0.0.1:8080/health\r\n")
        // Row 2: Absolute & relative file paths with line/column
        terminal.feed(text: "Error in ./cmd/server/main.go:142:9 and /var/log/nginx/error.log:88\r\n")

        // Verify UTF-8 OSC 8 link hit & non-bleeding span
        let osc8Hit = terminal.withViewportLock { $0.semanticLinkHit(at: .screen(Position(col: 2, row: 0))) }
        if case .web(let url) = osc8Hit {
            XCTAssertTrue(url.absoluteString.contains("example.com"))
        } else {
            XCTFail("Expected .web hit for UTF-8 OSC 8 link, got \(String(describing: osc8Hit))")
        }
        XCTAssertNil(terminal.withViewportLock { $0.link(at: .screen(Position(col: 14, row: 0)), mode: .explicitOnly) }, "OSC 8 payload must not bleed past closing ST")

        // Verify bare localhost:5173 & http://127.0.0.1:8080
        let localHit1 = terminal.withViewportLock { $0.semanticLinkHit(at: .screen(Position(col: 22, row: 1))) }
        XCTAssertEqual(localHit1, .localhost(URL(string: "http://localhost:5173/dashboard")!, port: 5173))

        let localHit2 = terminal.withViewportLock { $0.semanticLinkHit(at: .screen(Position(col: 55, row: 1))) }
        XCTAssertEqual(localHit2, .localhost(URL(string: "http://127.0.0.1:8080/health")!, port: 8080))

        // Verify relative file resolved lexically against OSC 7 CWD without touching local macOS /var -> /private/var
        let relFileHit = terminal.withViewportLock { $0.semanticLinkHit(at: .screen(Position(col: 14, row: 2))) }
        XCTAssertEqual(relFileHit, .file(path: "/srv/app/backend/cmd/server/main.go", line: 142, column: 9))

        let absFileHit = terminal.withViewportLock { $0.semanticLinkHit(at: .screen(Position(col: 46, row: 2))) }
        XCTAssertEqual(absFileHit, .file(path: "/var/log/nginx/error.log", line: 88, column: nil))

        // Also verify parent-traversal normalization & file://#L fragment parsing
        XCTAssertEqual(
            SemanticLinkHit.classify("../pkg/util.rs:19", currentDirectory: "/srv/app/backend"),
            .file(path: "/srv/app/pkg/util.rs", line: 19, column: nil)
        )
        XCTAssertEqual(
            SemanticLinkHit.classify("file://host/Users/dev/%E6%B5%8B%E8%AF%95.swift#L33C4"),
            .file(path: "/Users/dev/测试.swift", line: 33, column: 4)
        )
    }

    func testDECSET2027GraphemeClusterModeAndDECRQM() {
        let terminal = TerminalStateGuard(options: TerminalOptions(cols: 20, rows: 6, scrollback: 10, queryResponsePolicy: .localFull))

        // Default is reset (2)
        XCTAssertFalse(terminal.withViewportLock { $0.isGraphemeClusterModeEnabled })
        terminal.feed(text: "\u{1b}[?2027$p")
        XCTAssertEqual(String(bytes: terminal.drainReplies().last ?? [], encoding: .utf8), "\u{1b}[?2027;2$y")

        // Enable Mode 2027 (CSI ? 2027 h) -> DECRQM reports set (1)
        terminal.feed(text: "\u{1b}[?2027h\u{1b}[?2027$p")
        XCTAssertTrue(terminal.withViewportLock { $0.isGraphemeClusterModeEnabled })
        XCTAssertEqual(String(bytes: terminal.drainReplies().last ?? [], encoding: .utf8), "\u{1b}[?2027;1$y")

        // Feed ZWJ emoji (👩‍💻 = 2 cols), Flag (🇺🇸 = 2 cols), Skin-tone on width-1 base (☝🏽 = 2 cols), VS16 heart (❤️ = 2 cols), VS15 text watch (⌚︎ = 1 col)
        terminal.feed(text: "👩‍💻🇺🇸☝🏽❤️\u{231A}\u{FE0E}X")
        // Expected cursor X: 2 + 2 + 2 + 2 + 1 + 1 = 10
        XCTAssertEqual(terminal.withViewportLock { $0.buffer.x }, 10)
        XCTAssertEqual(terminal.withViewportLock { $0.getCharacter(col: 0, row: 0) }, "👩‍💻")
        XCTAssertEqual(terminal.withViewportLock { $0.getCharacter(col: 2, row: 0) }, "🇺🇸")
        XCTAssertEqual(terminal.withViewportLock { $0.getCharacter(col: 4, row: 0) }, "☝🏽")
        XCTAssertEqual(terminal.withViewportLock { $0.getCharacter(col: 6, row: 0) }, "❤️")
        XCTAssertEqual(terminal.withViewportLock { $0.getCharacter(col: 8, row: 0) }, "\u{231A}\u{FE0E}")
        XCTAssertEqual(terminal.withViewportLock { $0.getCharacter(col: 9, row: 0) }, "X")

        // Width 1 -> 2 promotion at rightmost column (col 19) wraps cleanly to col 0 of next row
        terminal.feed(text: "\r\n" + String(repeating: "a", count: 19) + "\u{2764}\u{FE0F}")
        XCTAssertEqual(terminal.withViewportLock { $0.buffer.y }, 2)
        XCTAssertEqual(terminal.withViewportLock { $0.buffer.x }, 2)
        XCTAssertEqual(terminal.withViewportLock { $0.getCharacter(col: 0, row: 2) }, "❤️")

        // Disable Mode 2027 (CSI ? 2027 l) -> ZWJ pair no longer collapses into 2 cells
        terminal.feed(text: "\u{1b}[?2027l\r\n👩‍💻")
        XCTAssertFalse(terminal.withViewportLock { $0.isGraphemeClusterModeEnabled })
        XCTAssertEqual(terminal.withViewportLock { $0.buffer.x }, 4, "With DECSET 2027 disabled, 👩 + ZWJ + 💻 occupies legacy wcwidth 2 + 2 = 4 cells")
    }

    func testExtractFirstOutputLineRespectsMidRowOSC133ColumnAnchors() throws {
        let terminal = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 12))
        // Mid-row OSC 133;C and 133;D on a single row (without 133;B command marker).
        terminal.feed(text: "\u{1b}]133;A\u{07}prefix> \u{1b}]133;C\u{07}inline-only\u{1b}]133;D;0\u{07} trailing-after-d\r\n")
        // Mid-row OSC 133;C spanning multiple rows.
        terminal.feed(text: "\u{1b}]133;A\u{07}hdr: \u{1b}]133;C\u{07}first-row-slice\r\nsecond-row-ignored\r\nthird-row-ignored\u{1b}]133;D;0\u{07}\r\n")

        let blocks = terminal.withViewportLock { $0.semanticCommandBlocks }
        XCTAssertGreaterThanOrEqual(blocks.count, 2)
        XCTAssertEqual(terminal.withViewportLock { $0.extractCommandOutput(for: blocks[0]) }, "inline-only")
        XCTAssertEqual(
            terminal.withViewportLock { $0.extractCommandOutput(for: blocks[1]) }.split(separator: "\n").first.map(String.init),
            "first-row-slice"
        )
    }
}
#endif
