import AppKit
import Observation
import SSHMonTestSupport
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class TerminalAICLIProtocolTests: SSHTerminalTestCase {
    @MainActor
    private func makeLiveSession(
        name: String,
        frame: NSRect = NSRect(x: 0, y: 0, width: 760, height: 420)
    ) async throws -> (session: SSHTerminalSession, pty: FakePTYHandle, core: TerminalSessionCore) {
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 6, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        let session = SSHTerminalSession(
            server: ServerDefinition(name: name, host: "127.0.0.1"),
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        session.terminal.frame = frame
        session.refreshDimensions()
        let pty = try await openAirTTYTestTerminal(session, using: service, route: route)
        let core = try XCTUnwrap(session.core)
        return (session, pty, core)
    }

    @MainActor
    func testAICLISynchronizedOutputScrollbackClearAndTitleSpinnerStayStable() async throws {
        _ = NSApplication.shared
        let (session, pty, core) = try await makeLiveSession(name: "ai-cli-host")
        defer { session.stop() }

        // 1. Seed initial multi-line AI CLI screen and split DEC 2026 synchronized rewrite across chunks.
        pty.emitOutput("\u{1b}[2J\u{1b}[HHeader Line\r\nResponse Line 1\r\nResponse Line 2\r\n> ")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "Response Line 2")

        pty.emitOutput("\u{1b}[?2026h\u{1b}[H\u{1b}[2J")
        await core.waitUntilParserIdle()
        pty.emitOutput("Header Line\r\nUpdated Token Stream\r\n> \r\n──────────\r\n? for shortcuts\u{1b}[3;3H\u{1b}[?2026l")
        let screen = try await waitForAirTTYTerminalOutput(session, containing: "Updated Token Stream")
        XCTAssertTrue(screen.contains("Updated Token Stream"))

        // 2. AI CLI Braille / star OSC title spinners must normalize without mutating activeCommand every tick
        pty.emitOutput("\u{1b}]0;⠋ Claude Code\u{07}")
        try await waitForAirTTYTerminalState("Claude Code title") { session.activeCommand == "Claude Code" }
        pty.emitOutput("\u{1b}]0;⠙ Claude Code\u{07}")
        await core.waitUntilParserIdle()
        XCTAssertEqual(session.activeCommand, "Claude Code")
        pty.emitOutput("\u{1b}]0;✳ Working on task\u{07}")
        try await waitForAirTTYTerminalState("Working on task title") { session.activeCommand == "Working on task" }

        // 3. `\e[3J` (Erase Scrollback) after scrolling up resets scrollback offset cleanly
        let lines = (0..<80).map { "scroll-line-\($0)\r\n" }.joined()
        pty.emitOutput(lines)
        _ = try await waitForAirTTYTerminalOutput(session, containing: "scroll-line-79")
        core.scroll(.lines(-5))
        XCTAssertGreaterThan(session.terminal.scrollbackDistance, 0)

        pty.emitOutput("\u{1b}[2J\u{1b}[3J\u{1b}[H")
        try await waitForAirTTYTerminalState("CSI 3J clears scrollback") {
            session.terminal.scrollbackDistance == 0
        }

        let postClear = (0..<60).map { "post-clear-\($0)\r\n" }.joined()
        pty.emitOutput(postClear)
        _ = try await waitForAirTTYTerminalOutput(session, containing: "post-clear-59")
        XCTAssertEqual(
            session.terminal.scrollbackDistance,
            0,
            "After CSI 3J clears scrollback, new AI CLI output must auto-follow latest lines"
        )
    }

    @MainActor
    func testTerminalProtocolCPRClampingXTVersionAndCursorVisibilityStability() async throws {
        _ = NSApplication.shared
        let (session, pty, core) = try await makeLiveSession(
            name: "protocol-invariants",
            frame: NSRect(x: 0, y: 0, width: 720, height: 360)
        )
        defer { session.stop() }
        let window = NSWindow(
            contentRect: NSRect(x: 60, y: 60, width: 720, height: 360),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = session.terminal
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        session.refreshDimensions()

        let cols = session.columns
        XCTAssertGreaterThan(cols, 40)

        let (writes, writeReceipt) = AsyncStream<Data>.makeStream()
        defer { writeReceipt.finish() }
        pty.setWriteAction { writeReceipt.yield($0) }

        // 1. Drawing full-width `cols` characters leaves pending wrap; CSI 6n (CPR) must clamp column to `cols`.
        pty.emitOutput("\u{1b}[2J\u{1b}[H" + String(repeating: "─", count: cols) + "\u{1b}[6n")
        try await nextAirTTYTestEvent(writes, "CPR reply sent", timeout: .seconds(3), matching: { _ -> Void? in
            let joined = pty.writtenData.map { String(decoding: $0, as: UTF8.self) }.joined()
            return joined.contains("\u{1b}[1;\(cols)R") ? () : nil
        })
        let allReplies1 = pty.writtenData.map { String(decoding: $0, as: UTF8.self) }.joined()
        XCTAssertFalse(allReplies1.contains(";\(cols + 1)R"))

        // 2. Remote SSHTerminalSession uses `.remoteSafe`: XTVERSION (`CSI > 0 q`), DA2 (`CSI > c`),
        //    OSC 10/11 color queries, and XTWINOPS (`CSI 16 t`) emit ZERO response bytes, while
        //    essential DSR (`CSI 5 n`) still replies immediately.
        XCTAssertEqual(core.provenance, .remote)
        XCTAssertEqual(core.queryResponsePolicy, .remoteSafe)
        pty.emitOutput("\u{1b}[>0q\u{1b}[>c\u{1b}]10;?\u{07}\u{1b}[16t\u{1b}[5n")
        try await nextAirTTYTestEvent(writes, "DSR fence reply sent", timeout: .seconds(3), matching: { _ -> Void? in
            let joined = pty.writtenData.map { String(decoding: $0, as: UTF8.self) }.joined()
            return joined.contains("\u{1b}[0n") ? () : nil
        })
        let allReplies2 = pty.writtenData.map { String(decoding: $0, as: UTF8.self) }.joined()
        XCTAssertFalse(allReplies2.contains("SwiftTerm"))
        XCTAssertFalse(allReplies2.contains(">65;20;1c"))
        XCTAssertFalse(allReplies2.contains("10;rgb:"))
        XCTAssertFalse(allReplies2.contains("\u{1b}[6;"))

        // 3. `\e[?25l` and `\e[?25h` toggle cursorHidden without mutating SSHShellView subviews.
        let subviewCountBefore = session.terminal.subviews.count
        pty.emitOutput("\u{1b}[?25l")
        try await waitForAirTTYTerminalState("cursor hidden") { session.terminal.isCursorHidden }
        XCTAssertEqual(session.terminal.subviews.count, subviewCountBefore)

        pty.emitOutput("\u{1b}[?25h")
        try await waitForAirTTYTerminalState("cursor shown") { !session.terminal.isCursorHidden }
        XCTAssertEqual(session.terminal.subviews.count, subviewCountBefore)

        for _ in 0..<20 {
            pty.emitOutput("\u{1b}[?2026h\u{1b}[?25l\u{1b}[HFrame\u{1b}[?25h\u{1b}[?2026l")
        }
        await core.waitUntilParserIdle()
        XCTAssertFalse(session.terminal.isCursorHidden)
        XCTAssertEqual(session.terminal.subviews.count, subviewCountBefore)
    }

    @MainActor
    func testSynchronizedOutputScrollbackHistoryIntegrityAndOptionTrackpadScroll() async throws {
        _ = NSApplication.shared
        let (session, pty, core) = try await makeLiveSession(name: "scrollback-integrity")
        defer { session.stop() }
        let window = NSWindow(
            contentRect: NSRect(x: 60, y: 60, width: 760, height: 420),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = session.terminal
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        session.refreshDimensions()

        // 1. Seed 240 numbered lines (`History-Row-0` .. `History-Row-239`) so rows `0..199` reside in normal scrollback.
        var payload = "\u{1b}[3J\u{1b}[2J\u{1b}[H"
        for idx in 0..<240 {
            payload += "History-Row-\(idx)\r\n"
        }
        pty.emitOutput(payload)
        _ = try await waitForAirTTYTerminalOutput(session, containing: "History-Row-239")
        XCTAssertEqual(session.terminal.scrollbackDistance, 0)

        // 2. Enter `?2026h` synchronized output and rewrite the active viewport.
        pty.emitOutput("\u{1b}[?2026h\u{1b}[H\u{1b}[2JRewritten-Viewport-0\r\nRewritten-Viewport-1")
        await core.waitUntilParserIdle()

        // 3. Scroll deep into history (> 120 lines) while `?2026h` is active.
        session.terminal.scrollByPages(-1)
        core.scroll(.lines(-120))
        XCTAssertGreaterThan(session.terminal.scrollbackDistance, 120)
        let yDispDuringSync = core.state.scroll.topLine
        let expectedTopHistoryLine = "History-Row-\(yDispDuringSync)"

        let topLineText = await core.screenText(
            range: TerminalTextRange(startRow: yDispDuringSync, startCol: 0, endRow: yDispDuringSync, endCol: 120)
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(topLineText, expectedTopHistoryLine)

        let fullTextDuringSync = await terminalScreenText(of: core)
        for sampleIdx in [0, 1, 15, 45, 90, yDispDuringSync, 160, 199] {
            XCTAssertTrue(
                fullTextDuringSync.contains("History-Row-\(sampleIdx)"),
                "Scrollback during ?2026h must preserve History-Row-\(sampleIdx)"
            )
        }

        // 4. Close `?2026l` and verify `topLine` and history rows remain intact.
        pty.emitOutput("\r\nRewritten-Viewport-2\u{1b}[?2026l")
        await core.waitUntilParserIdle()
        XCTAssertEqual(core.state.scroll.topLine, yDispDuringSync)

        session.returnToLatest()
        XCTAssertEqual(session.terminal.scrollbackDistance, 0)
        let latestText = await terminalScreenText(of: core)
        XCTAssertTrue(latestText.contains("Rewritten-Viewport-0"))

        // 5. Option+Trackpad scrollWheel scrolls local scrollback even when remote mouseMode is enabled.
        pty.emitOutput("\u{1b}[?1000h\u{1b}[?1006h")
        try await waitForAirTTYTerminalState("mouse mode enabled") {
            core.state.modes.mouseReportingEnabled
        }
        let writesBefore = pty.writtenData.count
        let cgScroll = try XCTUnwrap(CGEvent(
            scrollWheelEvent2Source: nil,
            units: .pixel,
            wheelCount: 1,
            wheel1: 180,
            wheel2: 0,
            wheel3: 0
        ))
        cgScroll.flags = .maskAlternate
        let trackpadWheelEvent = try XCTUnwrap(NSEvent(cgEvent: cgScroll))
        session.terminal.scrollWheel(with: trackpadWheelEvent)

        XCTAssertGreaterThan(session.terminal.scrollbackDistance, 0)
        XCTAssertEqual(pty.writtenData.count, writesBefore, "Option-modified local scroll must not emit remote mouse wheel escapes")
    }

    @MainActor
    func testAICLIOrthogonalActivityStateMachineUnreadCompletionAndSilentBatchCommands() async throws {
        _ = NSApplication.shared
        let (session, pty, core) = try await makeLiveSession(name: "ai-state-machine")
        defer { session.stop() }

        session.isPresented = true
        try await waitForAirTTYTerminalState("connected idle") { session.tabActivityState == .idlePrompt }
        XCTAssertEqual(session.activeCommand, "")
        XCTAssertFalse(session.hasCompletedUnreadTask)

        // 1. Launching `claude` (`✳ Claude Code`) -> `.interactiveIdle`
        pty.emitOutput("\u{1b}[2J\u{1b}[Hdeploy@ai-state-machine:~$ claude")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "claude")
        core.send(.key(TerminalKeyEvent(key: .functional(.enter), text: "\r")))
        try await waitForAirTTYTerminalState("claude idle") { session.tabActivityState == .interactiveIdle }
        pty.emitOutput("\u{1b}[>1u\u{1b}[?25l\u{1b}]0;\u{2733} Claude Code\u{07}")
        try await waitForAirTTYTerminalState("Claude Code title") { session.activeCommand == "Claude Code" }
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
        XCTAssertFalse(session.hasCompletedUnreadTask)

        // 2. Active AI turn (`◐ Refactor terminal` / `◑ Refactor terminal`) -> `.runningCommand`
        pty.emitOutput("\u{1b}]0;◐ Refactor terminal\u{07}")
        try await waitForAirTTYTerminalState("Refactor running") {
            session.tabActivityState == .runningCommand && session.activeCommand == "Refactor terminal"
        }
        pty.emitOutput("\u{1b}]0;◑ Refactor terminal\u{07}")
        await core.waitUntilParserIdle()
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(session.activeCommand, "Refactor terminal")

        // 3. Turn completion (`✳ Refactor terminal`) on background tab -> `.interactiveIdle` + `hasCompletedUnreadTask`
        session.isPresented = false
        pty.emitOutput("\u{1b}]0;✳ Refactor terminal\u{07}")
        try await waitForAirTTYTerminalState("Refactor completed") {
            session.tabActivityState == .interactiveIdle && session.hasCompletedUnreadTask
        }
        session.markRead()
        XCTAssertFalse(session.hasCompletedUnreadTask)

        // 4. Claude Code `/exit` (`\u{1b}[<u\u{1b}[?25h\u{1b}]0;\u{07}`) -> clears `activeCommand` and `.idlePrompt`
        session.isPresented = true
        pty.emitOutput("\u{1b}[<u\u{1b}[?25h\u{1b}]0;\u{07}")
        try await waitForAirTTYTerminalState("exited Claude Code") {
            session.activeCommand.isEmpty && session.tabActivityState == .idlePrompt
        }

        // 5. Gemini CLI (`◇ Ready (sshmon)` vs `✦ Thinking`) -> `.interactiveIdle` vs `.runningCommand`
        pty.emitOutput("\u{1b}]0;◇ Ready (sshmon)\u{07}")
        try await waitForAirTTYTerminalState("Gemini Ready") { session.tabActivityState == .interactiveIdle }
        pty.emitOutput("\u{1b}]0;✦ Thinking\u{07}")
        try await waitForAirTTYTerminalState("Gemini Thinking") { session.tabActivityState == .runningCommand }
        session.isPresented = false
        pty.emitOutput("\u{1b}]0;◇ Ready (sshmon)\u{07}")
        try await waitForAirTTYTerminalState("Gemini completed") {
            session.tabActivityState == .interactiveIdle && session.hasCompletedUnreadTask
        }
        session.markRead()
        session.isPresented = true
        pty.emitOutput("\u{1b}]0;\u{07}")
        try await waitForAirTTYTerminalState("Gemini cleared") {
            session.activeCommand.isEmpty && session.tabActivityState == .idlePrompt
        }

        // 6. Silent shell batch command (`sleep 10`) stays `.runningCommand` until OSC 7 returns
        pty.emitOutput("\u{1b}[2J\u{1b}[Hdeploy@prod:~$ sleep 10")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "sleep 10")
        core.send(.key(TerminalKeyEvent(key: .functional(.enter), text: "\r")))
        try await waitForAirTTYTerminalState("sleep running") {
            session.tabActivityState == .runningCommand && session.activeCommand == "sleep 10"
        }
        try await Task.sleep(for: .milliseconds(600))
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(session.activeCommand, "sleep 10")

        pty.emitOutput("\u{1b}]7;file://prod/home/deploy\u{07}")
        try await waitForAirTTYTerminalState("OSC 7 returns to idle") {
            session.activeCommand.isEmpty && session.tabActivityState == .idlePrompt
        }
    }
}
