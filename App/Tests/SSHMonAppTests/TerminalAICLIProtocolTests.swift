import AppKit
import Observation
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class TerminalAICLIProtocolTests: SSHTerminalTestCase {
    @MainActor
    func testAICLISynchronizedOutputScrollbackClearAndTitleSpinnerStayStable() async throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "ai-cli-host", host: "demo.invalid"),
            isDemo: true,
            appearanceStore: makeTestAppearanceStore()
        )
        session.terminal.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        session.refreshDimensions()

        // 1. Seed initial multi-line AI CLI screen
        session.terminal.feed(text: "\u{1b}[2J\u{1b}[HHeader Line\r\nResponse Line 1\r\nResponse Line 2\r\n> ")
        let term = session.terminal.getTerminal()

        // Split DEC 2026 synchronized rewrite across two chunks:
        // Chunk 1 begins sync (`?2026h`) and erases the entire screen — must NOT leak blank display state!
        session.terminal.feed(text: "\u{1b}[?2026h\u{1b}[H\u{1b}[2J")
        XCTAssertTrue(term.isSynchronizedOutputActive, "DEC 2026 synchronized mode must stay active across split chunks")

        // Chunk 2 writes the new frame and closes `?2026l`
        session.terminal.feed(text: "Header Line\r\nUpdated Token Stream\r\n> \r\n──────────\r\n? for shortcuts\u{1b}[3;3H\u{1b}[?2026l")
        XCTAssertFalse(term.isSynchronizedOutputActive)
        let row1 = term.getLine(row: 1)?.translateToString(trimRight: true) ?? ""
        XCTAssertEqual(row1, "Updated Token Stream")

        // 2. AI CLI `> ` prompt with footer rows below must NOT be mistaken for an idle shell prompt
        XCTAssertFalse(session.looksLikeIdlePromptBeforeCursor(),
                       "AI CLI input box `> ` with footer/status lines below cursor must not trigger idle-prompt reset")

        // 3. AI CLI Braille / star OSC title spinners must normalize without mutating activeCommand every tick
        session.setTerminalTitle(source: session.terminal, title: "⠋ Claude Code")
        XCTAssertEqual(session.activeCommand, "Claude Code")
        session.setTerminalTitle(source: session.terminal, title: "⠙ Claude Code")
        XCTAssertEqual(session.activeCommand, "Claude Code")
        session.setTerminalTitle(source: session.terminal, title: "✳ Working on task")
        XCTAssertEqual(session.activeCommand, "Working on task")

        // 4. `\e[3J` (Erase Scrollback, sent frequently by Claude Code / Gemini CLI) after scrolling up
        // must reset `userScrolling` so subsequent streaming lines follow the bottom instead of sticking at row 0.
        for idx in 0..<80 {
            session.terminal.feed(text: "scroll-line-\(idx)\r\n")
        }
        session.terminal.scrollUp(lines: 5)
        XCTAssertGreaterThan(session.terminal.scrollbackDistance, 0)

        session.terminal.feed(text: "\u{1b}[2J\u{1b}[3J\u{1b}[H")
        XCTAssertEqual(session.terminal.scrollbackDistance, 0, "CSI 3J must clear scrollback offset cleanly")

        for idx in 0..<60 {
            session.terminal.feed(text: "post-clear-\(idx)\r\n")
        }
        XCTAssertEqual(session.terminal.scrollbackDistance, 0,
                       "After CSI 3J clears scrollback, new AI CLI output must auto-follow latest lines instead of freezing viewport at top")
    }

    @MainActor
    func testTerminalProtocolCPRClampingXTVersionAndCaretSubviewStability() async throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "protocol-invariants", host: "demo.invalid"),
            isDemo: true,
            appearanceStore: makeTestAppearanceStore()
        )
        let window = NSWindow(
            contentRect: NSRect(x: 60, y: 60, width: 720, height: 360),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = session.terminal
        defer { window.close() }

        session.terminal.frame = NSRect(x: 0, y: 0, width: 720, height: 360)
        session.refreshDimensions()
        let cols = session.columns
        XCTAssertGreaterThan(cols, 40)
        XCTAssertFalse(session.terminal.clearsDefaultBackground)
        XCTAssertTrue(session.terminal.disableFullRedrawOnAnyChanges)

        let spy = TerminalOutputSpy(forwardTo: session.terminal.terminalDelegate)
        session.terminal.terminalDelegate = spy
        defer { session.terminal.terminalDelegate = spy.forwardTo }

        let term = session.terminal.getTerminal()

        // 1. Drawing full-width `cols` characters leaves buffer.x == cols (pending wrap);
        // CSI 6 n (CPR) must clamp reported column to `cols` and NEVER report `cols + 1`.
        spy.sentPayloads.removeAll()
        session.terminal.feed(text: "\u{1b}[2J\u{1b}[H" + String(repeating: "─", count: cols) + "\u{1b}[6n")
        XCTAssertEqual(term.buffer.x, cols, "Full-width row must place internal cursor in pending-wrap state (buffer.x == cols)")
        let row1CPR = spy.sentPayloads.joined()
        XCTAssertEqual(row1CPR, "\u{1b}[1;\(cols)R",
                       "CSI 6n after full-width line must clamp column to \(cols), never \(cols + 1)")
        XCTAssertFalse(row1CPR.contains(";\(cols + 1)R"))

        spy.sentPayloads.removeAll()
        session.terminal.feed(text: "\u{1b}[4;1H" + String(repeating: "─", count: cols) + "\u{1b}[6n")
        XCTAssertEqual(spy.sentPayloads.joined(), "\u{1b}[4;\(cols)R")

        // 2. XTVERSION (`CSI > 0 q`) must respond with `DCS > | SwiftTerm(1.0) ST`.
        spy.sentPayloads.removeAll()
        session.terminal.feed(text: "\u{1b}[>0q")
        let xtVersionReply = spy.sentPayloads.joined()
        XCTAssertTrue(xtVersionReply.hasPrefix("\u{1b}P>|SwiftTerm"),
                      "XTVERSION query must return DCS > | SwiftTerm response, got: \(xtVersionReply.debugDescription)")
        XCTAssertEqual(xtVersionReply, "\u{1b}P>|SwiftTerm(1.0)\u{1b}\\")

        // 3. `\e[?25l` and `\e[?25h` must toggle cursor visibility without detaching caretView from subviews.
        session.terminal.feed(text: "\u{1b}[?25h")
        try await Task.sleep(for: .milliseconds(25))
        window.displayIfNeeded()
        let caretView = try XCTUnwrap(
            session.terminal.subviews.first { String(describing: type(of: $0)).contains("Caret") },
            "CaretView must remain mounted inside session.terminal.subviews"
        )
        let subviewCountBefore = session.terminal.subviews.count
        XCTAssertFalse(term.displayCursorHidden)
        XCTAssertFalse(caretView.isHidden)
        XCTAssertTrue(caretView.superview === session.terminal)

        session.terminal.feed(text: "\u{1b}[?25l")
        try await Task.sleep(for: .milliseconds(25))
        window.displayIfNeeded()
        XCTAssertTrue(term.displayCursorHidden)
        XCTAssertTrue(caretView.isHidden)
        XCTAssertTrue(caretView.superview === session.terminal,
                      "CSI ?25l must never detach caretView via removeFromSuperview()")
        XCTAssertTrue(session.terminal.subviews.contains { $0 === caretView })
        XCTAssertEqual(session.terminal.subviews.count, subviewCountBefore)

        session.terminal.feed(text: "\u{1b}[?25h")
        try await Task.sleep(for: .milliseconds(25))
        window.displayIfNeeded()
        XCTAssertFalse(term.displayCursorHidden)
        XCTAssertFalse(caretView.isHidden)
        XCTAssertTrue(caretView.superview === session.terminal,
                      "CSI ?25h must keep existing caretView mounted without subview churn")
        XCTAssertTrue(session.terminal.subviews.contains { $0 === caretView })
        XCTAssertEqual(session.terminal.subviews.count, subviewCountBefore)

        // Mid-frame `?25l` inside `?2026h` must keep `displayCursorHidden == false` until `?2026l` commits.
        session.terminal.feed(text: "\u{1b}[?2026h\u{1b}[?25l\u{1b}[HFrame")
        XCTAssertTrue(term.isSynchronizedOutputActive)
        XCTAssertFalse(term.displayCursorHidden, "Synchronized output must freeze displayCursorHidden until ?2026l")
        session.terminal.feed(text: "\u{1b}[?25h\u{1b}[?2026l")
        XCTAssertFalse(term.isSynchronizedOutputActive)
        XCTAssertFalse(term.displayCursorHidden)

        for _ in 0..<20 {
            session.terminal.feed(text: "\u{1b}[?2026h\u{1b}[?25l\u{1b}[HFrame\u{1b}[?25h\u{1b}[?2026l")
        }
        try await Task.sleep(for: .milliseconds(25))
        window.displayIfNeeded()
        XCTAssertFalse(term.displayCursorHidden)
        XCTAssertFalse(caretView.isHidden)
        XCTAssertTrue(caretView.superview === session.terminal)
        XCTAssertEqual(session.terminal.subviews.count, subviewCountBefore)
    }

    @MainActor
    func testSynchronizedOutputScrollbackHistoryIntegrityAndNormalScreenMouseModeTrackpadScroll() throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "scrollback-integrity", host: "demo.invalid"),
            isDemo: true,
            appearanceStore: makeTestAppearanceStore()
        )
        let window = NSWindow(
            contentRect: NSRect(x: 60, y: 60, width: 760, height: 420),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = session.terminal
        defer { window.close() }

        session.terminal.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        session.refreshDimensions()

        let spy = TerminalOutputSpy(forwardTo: session.terminal.terminalDelegate)
        session.terminal.terminalDelegate = spy
        defer { session.terminal.terminalDelegate = spy.forwardTo }

        // 1. Seed 200 numbered lines (`History-Row-0` .. `History-Row-199`) into normal scrollback.
        session.terminal.feed(text: "\u{1b}[3J\u{1b}[2J\u{1b}[H")
        for idx in 0..<200 {
            session.terminal.feed(text: "History-Row-\(idx)\r\n")
        }
        XCTAssertEqual(session.terminal.scrollbackDistance, 0)

        // 2. Enter `?2026h` synchronized output and erase/rewrite the active viewport.
        let term = session.terminal.getTerminal()
        session.terminal.feed(text: "\u{1b}[?2026h\u{1b}[H\u{1b}[2JRewritten-Viewport-0\r\nRewritten-Viewport-1")
        XCTAssertTrue(term.isSynchronizedOutputActive)

        // 3. Scroll deep into history (`pageUp()` + `scrollUp(lines: 120)`, > 50 lines) WHILE `?2026h` is active.
        session.terminal.pageUp()
        session.terminal.scrollUp(lines: 120)
        XCTAssertGreaterThan(session.terminal.scrollbackDistance, 120)
        let yDispDuringSync = term.getTopVisibleRow()
        let expectedTopHistoryLine = "History-Row-\(yDispDuringSync)"

        // Verify `displayBuffer` at `yDisp` contains the exact intact `"History-Row-..."` text (never blank `makeEmpty` rows).
        XCTAssertEqual(
            try topVisibleDisplayBufferLine(session.terminal, in: window),
            expectedTopHistoryLine,
            "Scrolling > 120 lines during ?2026h must expose intact History-Row at yDisp in displayBuffer"
        )

        // Verify full `displayBuffer` scrollback (`0..<lines.count`) has zero blank holes during `?2026h`.
        session.terminal.selectAll()
        let fullDisplayTextDuringSync = session.terminal.getSelection() ?? ""
        session.terminal.selectNone()
        for sampleIdx in [0, 1, 15, 45, 90, yDispDuringSync, 160, 199] {
            XCTAssertTrue(
                fullDisplayTextDuringSync.contains("History-Row-\(sampleIdx)"),
                "displayBuffer snapshot during ?2026h must preserve History-Row-\(sampleIdx) without nil/blank holes"
            )
        }

        // Verify scrolling all the way to row 0 while `?2026h` is active also reads `"History-Row-0"`, then restore `yDispDuringSync`.
        session.terminal.scrollTo(row: 0)
        XCTAssertEqual(try topVisibleDisplayBufferLine(session.terminal, in: window), "History-Row-0")
        session.terminal.scrollTo(row: yDispDuringSync)

        // Verify actual CoreGraphics drawing of row 0 during `?2026h` produces visible glyph pixels (no blank/garbled frame).
        session.terminal.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(session.terminal.bitmapImageRepForCachingDisplay(in: session.terminal.bounds))
        session.terminal.cacheDisplay(in: session.terminal.bounds, to: rep)
        var renderedInkOnTopHistoryRow = false
        let scanMaxX = min(160, Int(session.terminal.bounds.width))
        let scanMaxY = max(3, Int(session.terminal.rowHeight))
        for x in 2..<scanMaxX {
            for y in 1..<scanMaxY {
                if let pixel = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   pixel.alphaComponent > 0.25 {
                    renderedInkOnTopHistoryRow = true
                    break
                }
            }
            if renderedInkOnTopHistoryRow { break }
        }
        XCTAssertTrue(renderedInkOnTopHistoryRow, "Top scrolled history row must render visible glyph ink during ?2026h")

        // 4. Close `?2026l` and verify `yDisp` and `displayBuffer` history rows remain intact.
        session.terminal.feed(text: "\r\nRewritten-Viewport-2\u{1b}[?2026l")
        XCTAssertFalse(term.isSynchronizedOutputActive)
        XCTAssertEqual(term.getTopVisibleRow(), yDispDuringSync)
        XCTAssertEqual(
            try topVisibleDisplayBufferLine(session.terminal, in: window),
            expectedTopHistoryLine,
            "History row at yDisp must remain intact after ?2026l finishes"
        )
        let postSyncTopLine = term.getLine(row: 0)?.translateToString(trimRight: true) ?? ""
        XCTAssertEqual(postSyncTopLine, expectedTopHistoryLine)

        session.terminal.scrollTo(row: 0)
        XCTAssertEqual(try topVisibleDisplayBufferLine(session.terminal, in: window), "History-Row-0")

        // Return to latest and verify rewritten active screen is intact.
        session.returnToLatest()
        XCTAssertEqual(session.terminal.scrollbackDistance, 0)
        let latestRow0 = term.getLine(row: 0)?.translateToString(trimRight: true) ?? ""
        XCTAssertEqual(latestRow0, "Rewritten-Viewport-0")

        // 5. Verify normal-screen trackpad scrollback works even when `mouseMode` was left enabled!
        session.terminal.feed(text: "\u{1b}[?1000h\u{1b}[?1006h")
        XCTAssertFalse(session.terminal.isAlternateScreen)
        XCTAssertNotEqual(term.mouseMode, .off)
        spy.sentPayloads.removeAll()

        let cgScroll = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: 180,
            wheel2: 0,
            wheel3: 0
        ))
        let trackpadWheelEvent = try XCTUnwrap(NSEvent(cgEvent: cgScroll))
        session.terminal.scrollWheel(with: trackpadWheelEvent)

        XCTAssertGreaterThan(
            session.terminal.scrollbackDistance,
            0,
            "Normal-screen trackpad scrollWheel must scroll local scrollback history even when mouseMode was left enabled"
        )
        XCTAssertTrue(
            spy.sentPayloads.isEmpty,
            "Normal-screen trackpad scrollback must not emit mouse-wheel escape sequences when !isAlternateScreen"
        )
    }

    @MainActor
    func testAICLIOrthogonalActivityStateMachineUnreadCompletionAndSilentBatchCommands() async throws {
        _ = NSApplication.shared
        let session = SSHTerminalSession(
            server: ServerDefinition(name: "ai-state-machine", host: "demo.invalid"),
            isDemo: true,
            appearanceStore: makeTestAppearanceStore()
        )
        XCTAssertEqual(session.tabActivityState, .unstarted)
        XCTAssertFalse(session.hasCompletedUnreadTask)

        session.isPresented = true
        session.showPreview()
        XCTAssertEqual(session.tabActivityState, .idlePrompt)
        XCTAssertEqual(session.activeCommand, "")
        XCTAssertFalse(session.hasCompletedUnreadTask)

        // 1. Launching `claude` (`✳ Claude Code` / `\u{2733}`) -> `.interactiveIdle` (NOT `.runningCommand`!)
        session.recordSubmittedCommandLine("deploy@ai-state-machine:~$ claude")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle,
                       "Submitting interactive `claude` REPL must enter .interactiveIdle rather than batch .runningCommand")
        session.terminal.feed(text: "\u{1b}[>1u\u{1b}[?25l\u{1b}]0;\u{2733} Claude Code\u{07}")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle,
                       "Idle Claude Code waiting for user prompt must be .interactiveIdle, never .runningCommand")
        XCTAssertEqual(session.activeCommand, "Claude Code")
        XCTAssertFalse(session.hasCompletedUnreadTask)

        // 2. Active AI turn (`◐ Refactor terminal` / `◑ Refactor terminal`) -> `.runningCommand`
        session.terminal.feed(text: "\u{1b}]0;◐ Refactor terminal\u{07}")
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(session.activeCommand, "Refactor terminal")

        session.terminal.feed(text: "\u{1b}]0;◑ Refactor terminal\u{07}")
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(session.activeCommand, "Refactor terminal")

        // 3. Turn completion (`✳ Refactor terminal`) on background tab (`isPresented = false`)
        // -> `.interactiveIdle` + `hasCompletedUnreadTask == true` -> `markRead()` clears `hasCompletedUnreadTask == false`.
        session.isPresented = false
        session.terminal.feed(text: "\u{1b}]0;✳ Refactor terminal\u{07}")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
        XCTAssertEqual(session.activeCommand, "Refactor terminal")
        XCTAssertTrue(session.hasCompletedUnreadTask,
                      "Completing an active AI turn on an unpresented background tab must set hasCompletedUnreadTask")

        session.markRead()
        XCTAssertFalse(session.hasCompletedUnreadTask, "markRead() must clear hasCompletedUnreadTask")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)

        // Verify direct `setTerminalTitle` transition `"◐ Fix auth bug"` -> `"✳ Fix auth bug"` on background tab as well.
        session.setTerminalTitle(source: session.terminal, title: "◐ Fix auth bug")
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(session.activeCommand, "Fix auth bug")
        session.setTerminalTitle(source: session.terminal, title: "◑ Fix auth bug")
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(session.activeCommand, "Fix auth bug")
        session.setTerminalTitle(source: session.terminal, title: "✳ Fix auth bug")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
        XCTAssertEqual(session.activeCommand, "Fix auth bug")
        XCTAssertTrue(session.hasCompletedUnreadTask)
        session.markRead()
        XCTAssertFalse(session.hasCompletedUnreadTask)

        // 4. Claude Code `/exit` (`\u{1b}[<u\u{1b}[?25h\u{1b}]0;\u{07}`) -> resets `activeCommand == ""` and `.idlePrompt`.
        session.isPresented = true
        session.terminal.feed(text: "\u{1b}[<u\u{1b}[?25h\u{1b}]0;\u{07}")
        XCTAssertEqual(session.activeCommand, "", "Exiting Claude Code with empty OSC 0 title when TUI modes are off must clear activeCommand")
        XCTAssertEqual(session.tabActivityState, .idlePrompt)

        // 5. Gemini CLI (`◇ Ready (sshmon)` vs `✦ Thinking`) -> `.interactiveIdle` vs `.runningCommand`.
        session.setTerminalTitle(source: session.terminal, title: "◇ Ready (sshmon)")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)

        session.setTerminalTitle(source: session.terminal, title: "✦ Thinking")
        XCTAssertEqual(session.tabActivityState, .runningCommand)

        session.isPresented = false
        session.setTerminalTitle(source: session.terminal, title: "◇ Ready (sshmon)")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
        XCTAssertTrue(session.hasCompletedUnreadTask)
        session.markRead()
        XCTAssertFalse(session.hasCompletedUnreadTask)

        session.isPresented = true
        session.terminal.feed(text: "\u{1b}]0;\u{07}")
        XCTAssertEqual(session.activeCommand, "")
        XCTAssertEqual(session.tabActivityState, .idlePrompt)

        // 6. Silent shell batch command (`sleep 10`) -> stays `.runningCommand` until shell prompt / OSC 7 returns.
        session.recordSubmittedCommandLine("deploy@prod:~$ sleep 10")
        session.terminal.dataReceived(slice: Array("sleep 10\r\n".utf8)[...])
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(session.activeCommand, "sleep 10")

        try await Task.sleep(for: .milliseconds(1_300))
        XCTAssertEqual(
            session.tabActivityState,
            .runningCommand,
            "Silent shell batch command (sleep 10) must stay .runningCommand even after output quiet window elapses"
        )
        XCTAssertEqual(session.activeCommand, "sleep 10")

        session.hostCurrentDirectoryUpdate(source: session.terminal, directory: "file://prod/home/deploy")
        XCTAssertEqual(session.activeCommand, "")
        XCTAssertEqual(session.tabActivityState, .idlePrompt)
    }
}
