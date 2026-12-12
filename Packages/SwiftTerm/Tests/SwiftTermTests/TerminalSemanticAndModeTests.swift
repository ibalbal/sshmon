#if os(macOS)
import XCTest
import AppKit
@testable import SwiftTerm

final class TerminalSemanticAndModeTests: XCTestCase {
    private final class SpyTerminalDelegate: TerminalDelegate {
        var sentBytes: [[UInt8]] = []
        var notifications: [(title: String, body: String)] = []
        var semanticEvents = 0

        func send(source: Terminal, data: ArraySlice<UInt8>) {
            sentBytes.append(Array(data))
        }
        func notify(source: Terminal, title: String, body: String) {
            notifications.append((title, body))
        }
        func semanticCommandStateChanged(source: Terminal) {
            semanticEvents += 1
        }
    }

    private final class SpyViewDelegate: TerminalViewDelegate {
        var notifications: [(title: String, body: String)] = []
        var semanticEvents = 0
        var semanticLinks: [(hit: SemanticLinkHit, raw: String, params: [String: String])] = []
        var legacyLinks: [(link: String, params: [String: String])] = []

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func send(source: TerminalView, data: ArraySlice<UInt8>) {}
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
        func clipboardCopy(source: TerminalView, content: Data) {}

        func terminalNotification(source: TerminalView, title: String, body: String) {
            notifications.append((title, body))
        }
        func semanticCommandStateChanged(source: TerminalView) {
            semanticEvents += 1
        }
        func requestOpenSemanticLink(source: TerminalView, hit: SemanticLinkHit, rawLink: String, params: [String: String]) {
            semanticLinks.append((hit, rawLink, params))
        }
        func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
            legacyLinks.append((link, params))
        }
    }

    private final class SubclassedLocalProcessView: LocalProcessTerminalView {
        var receivedNotifications: [(title: String, body: String)] = []
        var receivedSemanticHits: [SemanticLinkHit] = []
        var semanticStateCount = 0

        override func terminalNotification(source: TerminalView, title: String, body: String) {
            receivedNotifications.append((title, body))
        }
        override func requestOpenSemanticLink(source: TerminalView, hit: SemanticLinkHit, rawLink: String, params: [String: String]) {
            receivedSemanticHits.append(hit)
        }
        override func semanticCommandStateChanged(source: TerminalView) {
            semanticStateCount += 1
        }
    }

    func testOSC133DispatchesToCustomDelegateOrLegacyFallbackOnce() {
        final class MarkDelegate: TerminalDelegate {
            var marks: [TerminalSemanticMark] = []
            func send(source: Terminal, data: ArraySlice<UInt8>) {}
            func semanticMark(source: Terminal, _ mark: TerminalSemanticMark) {
                marks.append(mark)
            }
            func semanticCommandStateChanged(source: Terminal) {
                XCTFail("The legacy callback is only a fallback")
            }
        }

        let completion = "\u{1b}]133;D;7\u{07}"
        let custom = MarkDelegate()
        Terminal(delegate: custom).feed(text: completion)
        XCTAssertEqual(custom.marks, [.commandFinished(exitCode: 7)])
        let legacy = SpyTerminalDelegate()
        Terminal(delegate: legacy).feed(text: completion)
        XCTAssertEqual(legacy.semanticEvents, 1)
    }

    func testOSC133SemanticBlocksLifecycleOutputExtractionAndNavigation() {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 200))
        let spy = SpyViewDelegate()
        view.terminalDelegate = spy

        // Command 1: multi-line output, exit code 0
        view.feed(text: "\u{1b}]133;A\u{07}user@host:~$ \u{1b}]133;B\u{07}ls -1\r\n\u{1b}]133;C\u{07}alpha.txt\r\nbeta.go\r\n\u{1b}]133;D;0\u{07}")
        // Command 2: zero output (`true`), exit code 0
        view.feed(text: "\u{1b}]133;A\u{07}user@host:~$ \u{1b}]133;B\u{07}true\r\n\u{1b}]133;C\u{07}\u{1b}]133;D;0\u{07}")
        // Command 3: failing command, exit code 127
        view.feed(text: "\u{1b}]133;A\u{07}user@host:~$ \u{1b}]133;B\u{07}badcmd --flag\r\n\u{1b}]133;C\u{07}command not found: badcmd\r\n\u{1b}]133;D;127\u{07}")
        // Pad output in command 4 (currently running!) so earlier prompts scroll into history
        view.feed(text: "\u{1b}]133;A\u{07}user@host:~$ \u{1b}]133;B\u{07}seq 1 30\r\n\u{1b}]133;C\u{07}")
        for i in 1...30 {
            view.feed(text: "row-\(i)\r\n")
        }

        XCTAssertGreaterThanOrEqual(spy.semanticEvents, 14)
        let blocks = view.semanticCommandBlocks
        XCTAssertEqual(blocks.count, 4)

        XCTAssertEqual(blocks[0].phase, .finished)
        XCTAssertEqual(blocks[0].commandText, "ls -1")
        XCTAssertEqual(blocks[0].exitCode, 0)
        XCTAssertEqual(blocks[0].isSuccess, true)
        XCTAssertNotNil(blocks[0].duration)
        XCTAssertEqual(view.extractCommandOutput(for: blocks[0]), "alpha.txt\nbeta.go")
        XCTAssertEqual(view.extractCommandOutput(for: blocks[0], includeCommand: true), "$ ls -1\nalpha.txt\nbeta.go")

        XCTAssertEqual(blocks[1].commandText, "true")
        XCTAssertNil(blocks[1].outputRowRange)
        XCTAssertEqual(view.extractCommandOutput(for: blocks[1]), "")

        XCTAssertEqual(blocks[2].commandText, "badcmd --flag")
        XCTAssertEqual(blocks[2].exitCode, 127)
        XCTAssertEqual(blocks[2].isSuccess, false)
        XCTAssertEqual(view.getTerminal().lastCompletedCommandBlock?.id, blocks[2].id)
        XCTAssertEqual(view.extractCommandOutput(for: blocks[2]), "command not found: badcmd")

        XCTAssertEqual(blocks[3].phase, .running)
        XCTAssertEqual(view.getTerminal().activeRunningCommandBlock?.id, blocks[3].id)
        XCTAssertNotNil(blocks[3].liveDuration())

        // Prompt jump navigation (`⇧⌘↑` / `⇧⌘↓`)
        let bottomYDisp = view.getTerminal().displayBuffer.yDisp
        XCTAssertGreaterThan(bottomYDisp, 0)
        XCTAssertTrue(view.scrollToPreviousCommandPrompt())
        let firstJump = view.getTerminal().displayBuffer.yDisp
        XCTAssertLessThan(firstJump, bottomYDisp)

        XCTAssertTrue(view.scrollToPreviousCommandPrompt())
        let secondJump = view.getTerminal().displayBuffer.yDisp
        XCTAssertLessThanOrEqual(secondJump, firstJump)

        XCTAssertTrue(view.scrollToNextCommandPrompt())
        XCTAssertGreaterThanOrEqual(view.getTerminal().displayBuffer.yDisp, secondJump)
    }

    func testOSC133SemanticBlocksSurviveScrollbackRotationHistoryShrinkAndWidthReflow() {
        let spy = SpyTerminalDelegate()
        let terminal = Terminal(delegate: spy, options: TerminalOptions(cols: 50, rows: 8, scrollback: 25))

        for idx in 0..<12 {
            let longCmd = "echo block_\(idx)_payload_abcdefghijklmnopqrstuvwxyz_0123456789"
            terminal.feed(text: "\u{1b}]133;A\u{07}[p\(idx)]$ \u{1b}]133;B\u{07}\(longCmd)\r\n\u{1b}]133;C\u{07}out_\(idx)_line1_wrapping_across_columns_cleanly_xyz\r\nout_\(idx)_line2\r\n\u{1b}]133;D;\(idx % 2)\u{07}")
        }

        XCTAssertGreaterThan(terminal.buffer.linesTop, 0, "Scrollback circular buffer must have rotated")
        let beforeReflow = terminal.semanticCommandBlocks
        XCTAssertFalse(beforeReflow.isEmpty)
        let lastBefore = beforeReflow.last!
        XCTAssertEqual(lastBefore.commandText, "echo block_11_payload_abcdefghijklmnopqrstuvwxyz_0123456789")
        XCTAssertEqual(lastBefore.exitCode, 1)
        XCTAssertEqual(terminal.extractCommandOutput(for: lastBefore), "out_11_line1_wrapping_across_columns_cleanly_xyz\nout_11_line2")

        // Narrow reflow (50 -> 22 cols) expands wrapped command & output ranges without losing markers
        terminal.resize(cols: 22, rows: 8)
        let narrowed = terminal.semanticCommandBlocks.last!
        XCTAssertEqual(narrowed.commandText, lastBefore.commandText)
        XCTAssertEqual(narrowed.exitCode, 1)
        XCTAssertEqual(terminal.extractCommandOutput(for: narrowed), "out_11_line1_wrapping_across_columns_cleanly_xyz\nout_11_line2")

        // Wide reflow (22 -> 90 cols) merges wrapped rows back into compact single rows
        terminal.resize(cols: 90, rows: 8)
        let widened = terminal.semanticCommandBlocks.last!
        XCTAssertEqual(widened.commandText, lastBefore.commandText)
        XCTAssertEqual(terminal.extractCommandOutput(for: widened), "out_11_line1_wrapping_across_columns_cleanly_xyz\nout_11_line2")

        // Shrinking scrollback trims oldest lines while keeping surviving block coordinates valid
        terminal.changeScrollback(10)
        let afterShrink = terminal.semanticCommandBlocks
        XCTAssertFalse(afterShrink.isEmpty)
        XCTAssertEqual(afterShrink.last?.commandText, lastBefore.commandText)
        for block in afterShrink {
            XCTAssertGreaterThanOrEqual(block.promptStartRow, 0)
            XCTAssertLessThan(block.fullRowRange.upperBound, terminal.displayBuffer.lines.count)
        }
    }

    func testOSC777NotificationDelegateAndLocalProcessForwarding() {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 480, height: 240))
        let spy = SpyViewDelegate()
        view.terminalDelegate = spy

        view.feed(text: "\u{1b}]777;notify;Claude 待审批;请确认执行 rm -rf build; step=2\u{07}")
        XCTAssertEqual(spy.notifications.count, 1)
        XCTAssertEqual(spy.notifications.first?.title, "Claude 待审批")
        XCTAssertEqual(spy.notifications.first?.body, "请确认执行 rm -rf build; step=2")

        let subclassView = SubclassedLocalProcessView(frame: CGRect(x: 0, y: 0, width: 480, height: 240))
        subclassView.feed(text: "\u{1b}]777;notify;编译完成;耗时 1.8s\u{1b}\\")
        XCTAssertEqual(subclassView.receivedNotifications.count, 1)
        XCTAssertEqual(subclassView.receivedNotifications.first?.title, "编译完成")
        XCTAssertEqual(subclassView.receivedNotifications.first?.body, "耗时 1.8s")
    }

    func testOSC8UTF8HyperlinksAndSemanticLinkHitClassification() {
        let spy = SpyTerminalDelegate()
        let terminal = Terminal(delegate: spy, options: TerminalOptions(cols: 100, rows: 12, scrollback: 50))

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
        let osc8Hit = terminal.semanticLinkHit(at: .screen(Position(col: 2, row: 0)))
        if case .web(let url) = osc8Hit {
            XCTAssertTrue(url.absoluteString.contains("example.com"))
        } else {
            XCTFail("Expected .web hit for UTF-8 OSC 8 link, got \(String(describing: osc8Hit))")
        }
        XCTAssertNil(terminal.link(at: .screen(Position(col: 14, row: 0)), mode: .explicitOnly), "OSC 8 payload must not bleed past closing ST")

        // Verify bare localhost:5173 & http://127.0.0.1:8080
        let localHit1 = terminal.semanticLinkHit(at: .screen(Position(col: 22, row: 1)))
        XCTAssertEqual(localHit1, .localhost(URL(string: "http://localhost:5173/dashboard")!, port: 5173))

        let localHit2 = terminal.semanticLinkHit(at: .screen(Position(col: 55, row: 1)))
        XCTAssertEqual(localHit2, .localhost(URL(string: "http://127.0.0.1:8080/health")!, port: 8080))

        // Verify relative file resolved lexically against OSC 7 CWD without touching local macOS /var -> /private/var
        let relFileHit = terminal.semanticLinkHit(at: .screen(Position(col: 14, row: 2)))
        XCTAssertEqual(relFileHit, .file(path: "/srv/app/backend/cmd/server/main.go", line: 142, column: 9))

        let absFileHit = terminal.semanticLinkHit(at: .screen(Position(col: 46, row: 2)))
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
        let spy = SpyTerminalDelegate()
        let terminal = Terminal(delegate: spy, options: TerminalOptions(cols: 20, rows: 6, scrollback: 10))

        // Default is reset (2)
        XCTAssertFalse(terminal.isGraphemeClusterModeEnabled)
        terminal.feed(text: "\u{1b}[?2027$p")
        XCTAssertEqual(String(bytes: spy.sentBytes.last ?? [], encoding: .utf8), "\u{1b}[?2027;2$y")

        // Enable Mode 2027 (CSI ? 2027 h) -> DECRQM reports set (1)
        terminal.feed(text: "\u{1b}[?2027h\u{1b}[?2027$p")
        XCTAssertTrue(terminal.isGraphemeClusterModeEnabled)
        XCTAssertEqual(String(bytes: spy.sentBytes.last ?? [], encoding: .utf8), "\u{1b}[?2027;1$y")

        // Feed ZWJ emoji (👩‍💻 = 2 cols), Flag (🇺🇸 = 2 cols), Skin-tone on width-1 base (☝🏽 = 2 cols), VS16 heart (❤️ = 2 cols), VS15 text watch (⌚︎ = 1 col)
        terminal.feed(text: "👩‍💻🇺🇸☝🏽❤️\u{231A}\u{FE0E}X")
        // Expected cursor X: 2 + 2 + 2 + 2 + 1 + 1 = 10!
        XCTAssertEqual(terminal.buffer.x, 10)
        XCTAssertEqual(terminal.getCharacter(col: 0, row: 0), "👩‍💻")
        XCTAssertEqual(terminal.getCharacter(col: 2, row: 0), "🇺🇸")
        XCTAssertEqual(terminal.getCharacter(col: 4, row: 0), "☝🏽")
        XCTAssertEqual(terminal.getCharacter(col: 6, row: 0), "❤️")
        XCTAssertEqual(terminal.getCharacter(col: 8, row: 0), "\u{231A}\u{FE0E}")
        XCTAssertEqual(terminal.getCharacter(col: 9, row: 0), "X")

        // Width 1 -> 2 promotion at rightmost column (col 19) wraps cleanly to col 0 of next row
        terminal.feed(text: "\r\n" + String(repeating: "a", count: 19) + "\u{2764}\u{FE0F}")
        XCTAssertEqual(terminal.buffer.y, 2)
        XCTAssertEqual(terminal.buffer.x, 2)
        XCTAssertEqual(terminal.getCharacter(col: 0, row: 2), "❤️")

        // Disable Mode 2027 (CSI ? 2027 l) -> ZWJ pair no longer collapses into 2 cells
        terminal.feed(text: "\u{1b}[?2027l\r\n👩‍💻")
        XCTAssertFalse(terminal.isGraphemeClusterModeEnabled)
        XCTAssertEqual(terminal.buffer.x, 4, "With DECSET 2027 disabled, 👩 + ZWJ + 💻 occupies legacy wcwidth 2 + 2 = 4 cells")
    }

    func testExtractFirstOutputLineRespectsMidRowOSC133ColumnAnchors() throws {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 640, height: 240))
        // Mid-row OSC 133;C and 133;D on a single row (without 133;B command marker).
        view.feed(text: "\u{1b}]133;A\u{07}prefix> \u{1b}]133;C\u{07}inline-only\u{1b}]133;D;0\u{07} trailing-after-d\r\n")
        // Mid-row OSC 133;C spanning multiple rows.
        view.feed(text: "\u{1b}]133;A\u{07}hdr: \u{1b}]133;C\u{07}first-row-slice\r\nsecond-row-ignored\r\nthird-row-ignored\u{1b}]133;D;0\u{07}\r\n")

        let blocks = view.semanticCommandBlocks
        XCTAssertGreaterThanOrEqual(blocks.count, 2)
        XCTAssertEqual(view.extractFirstOutputLine(for: blocks[0]), "inline-only")
        XCTAssertEqual(view.extractFirstOutputLine(for: blocks[1]), "first-row-slice")
    }
}
#endif
