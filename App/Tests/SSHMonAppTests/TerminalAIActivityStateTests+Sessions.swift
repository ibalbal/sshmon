import AppKit
import Observation
import SSHMonTestSupport
import SwiftUI
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

extension TerminalAIActivityStateTests {
    private final class CountBox: @unchecked Sendable {
        var count = 0
    }

    @MainActor
    private func makeLiveSession(
        name: String
    ) async throws -> (session: SSHTerminalSession, pty: FakePTYHandle, core: TerminalSessionCore) {
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 6, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        let server = ServerDefinition(name: name, host: "127.0.0.1", username: "deploy")
        let session = SSHTerminalSession(
            server: server,
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        session.terminal.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        session.refreshDimensions()
        session.isPresented = false
        let pty = try await openAirTTYTestTerminal(session, using: service, route: route)
        let core = try XCTUnwrap(session.core)
        return (session, pty, core)
    }

    @MainActor
    private func submitLine(
        _ text: String,
        pty: FakePTYHandle,
        session: SSHTerminalSession,
        core: TerminalSessionCore
    ) async throws {
        pty.emitOutput("\u{1b}[2J\u{1b}[H" + text)
        let token = String(text.trimmingCharacters(in: .whitespacesAndNewlines).suffix(10))
        if !token.isEmpty {
            _ = try await waitForAirTTYTerminalOutput(session, containing: token)
        } else {
            await core.waitUntilParserIdle()
        }
        core.send(.key(TerminalKeyEvent(key: .functional(.enter), text: "\r")))
        await core.waitUntilParserIdle()
    }

    @MainActor
    func testEndToEndCodexAndClaudeSessionsStayOscillationFreeAcrossStatusBarAndTabChip() async throws {
        _ = NSApplication.shared
        let (session, pty, core) = try await makeLiveSession(name: "ai-e2e")
        defer { session.stop() }
        let server = session.server

        // Launch Codex CLI (which emits NO Braille OSC titles)
        try await submitLine("deploy@ai-e2e:~/repo$ codex", pty: pty, session: session, core: core)
        try await waitForAirTTYTerminalState("codex interactive idle") {
            session.tabActivityState == .interactiveIdle
        }

        // Render idle Codex composer
        pty.emitOutput("\u{1b}[2J\u{1b}[H\u{1b}[?25l\u{1b}[>1u› \r\n  ? for shortcuts                     100% context left")
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)

        // Submit prompt -> immediately .runningCommand
        try await submitLine("› 排查 SSH 延迟与状态闪烁", pty: pty, session: session, core: core)
        try await waitForAirTTYTerminalState("codex prompt running") {
            session.tabActivityState == .runningCommand && session.activeCommand == "排查 SSH 延迟与状态闪烁"
        }

        // Render Codex active turn frame (`• Working (1s • esc to interrupt)`)
        pty.emitOutput("\u{1b}[?2026h\u{1b}[2J\u{1b}[H• Working (1s • esc to interrupt)\r\n\r\n› \r\n  ? for shortcuts                     99% context left\u{1b}[?2026l")
        await core.waitUntilParserIdle()
        XCTAssertEqual(session.tabActivityState, .runningCommand)

        // Track observation invalidations on `tabActivityState` across a 700ms pause + split DEC 2026 spinner ticks
        let stateInvalidations = CountBox()
        withObservationTracking {
            _ = session.tabActivityState
        } onChange: {
            stateInvalidations.count += 1
        }

        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(
            stateInvalidations.count,
            0,
            "AI thinking pause with live `esc to interrupt` must produce zero state flapping or invalidations"
        )

        // Split DEC 2026 frame: chunk 1 erases screen (`?2026h\e[2J`) — must NOT drop `.runningCommand`!
        pty.emitOutput("\u{1b}[?2026h\u{1b}[2J\u{1b}[H")
        await core.waitUntilParserIdle()
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        pty.emitOutput("• Working (2s • esc to interrupt)\r\n\r\n› \r\n  ? for shortcuts                     99% context left\u{1b}[?2026l")
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(stateInvalidations.count, 0)

        // Codex pauses for tool approval -> transitions promptly to .waitingApproval and marks unread completion!
        pty.emitOutput(
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[HWould you like to run the following command?\r\n"
            + "$ swift test\r\n"
            + "› 1. Yes, proceed (y)\r\n"
            + "  2. No (esc)\r\n"
            + "Press enter to confirm or esc to cancel\u{1b}[?2026l"
        )
        try await waitForAirTTYTerminalState("waiting approval", timeout: .seconds(2)) {
            session.tabActivityState == .waitingApproval
        }
        XCTAssertTrue(session.hasCompletedUnreadTask)
        XCTAssertEqual(stateInvalidations.count, 1)

        // Mount both TerminalTabChip and TerminalBottomStatusBar against the same session to verify unified rendering
        let hostState = HostState(server: server, isDemo: true)
        let combined = VStack(spacing: 0) {
            TerminalTabChip(
                tab: session,
                chipWidth: 168,
                totalTabCount: 1,
                sameServerTabCount: 1,
                sameServerOrdinal: 1,
                isWorkspaceServer: true,
                hasMultipleServersInBar: false,
                shortcutLabel: nil,
                isSelected: true,
                isDark: true,
                mint: MonitorColor.mint,
                primaryText: .white,
                secondary: .gray,
                reduceMotion: true,
                select: {},
                openTabInCurrentDirectory: {},
                addSameServerTab: {},
                reconnectTab: {},
                closeOtherTabs: {},
                close: {}
            )
            TerminalBottomStatusBar(
                session: session,
                hostState: hostState,
                monitorCollapsed: false,
                isDark: true,
                primaryText: .white,
                secondary: .gray,
                mint: MonitorColor.mint,
                lineSeparator: .gray,
                reduceMotion: true
            )
        }
        let hosting = NSHostingView(rootView: combined)
        hosting.frame = NSRect(x: 0, y: 0, width: 640, height: 80)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(hosting.bounds.width, 640)

        // Resume, then complete turn back to idle composer -> settles cleanly to .interactiveIdle
        session.markRead()
        pty.emitOutput("\u{1b}[?2026h\u{1b}[2J\u{1b}[H• Working (4s • esc to interrupt)\r\n\r\n› \r\n  ? for shortcuts\u{1b}[?2026l")
        try await waitForAirTTYTerminalState("resumed working", timeout: .seconds(2)) {
            session.tabActivityState == .runningCommand
        }

        pty.emitOutput("\u{1b}[?2026h\u{1b}[2J\u{1b}[HDone! All issues fixed.\r\n\r\n› \r\n  ? for shortcuts                     95% context left\u{1b}[?2026l")
        try await waitForAirTTYTerminalState("settled to interactiveIdle", timeout: .seconds(4)) {
            session.tabActivityState == .interactiveIdle
        }
        XCTAssertTrue(session.hasCompletedUnreadTask)

        // Exit AI CLI back to bash prompt even when stale `✳` idle title was never cleared by the CLI
        pty.emitOutput("\u{1b}]0;✳ Codex\u{07}")
        await core.waitUntilParserIdle()
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
        pty.emitOutput("\u{1b}[<u\u{1b}[?25h\u{1b}[2J\u{1b}[Hdeploy@ai-e2e:~/repo$ ")
        try await waitForAirTTYTerminalState("returned to shell prompt", timeout: .seconds(2)) {
            session.tabActivityState == .idlePrompt && session.activeCommand.isEmpty
        }
        XCTAssertFalse(session.terminal.isCursorHidden, "Cursor should be visible after CSI ?25h")
    }

    @MainActor
    func testEndToEndClaudeCodeAndGeminiCLILiveTurnsToolPausesAndAliasedLaunch() async throws {
        _ = NSApplication.shared
        let (session, pty, core) = try await makeLiveSession(name: "claude-gemini-e2e")
        defer { session.stop() }

        // 1. Shell alias (`cc` -> Claude Code): initially batchCommand, promoted automatically by live composer probe + OSC title
        try await submitLine("deploy@claude-gemini-e2e:~/repo$ cc", pty: pty, session: session, core: core)
        try await waitForAirTTYTerminalState("alias running") { session.tabActivityState == .runningCommand }
        pty.emitOutput(
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[H\u{1b}[?25l\u{1b}[>1u"
            + "──────────────────────────────────────────────────────────\r\n"
            + "❯ \r\n"
            + "──────────────────────────────────────────────────────────\r\n"
            + "  ⏵⏵ bypass permissions on (shift+tab to cycle)   ? for shortcuts\u{1b}[?2026l"
            + "\u{1b}]0;✳ Claude Code\u{07}"
        )
        try await waitForAirTTYTerminalState("promoted to interactiveIdle") {
            session.tabActivityState == .interactiveIdle
        }

        // 2. Claude Code turn WITHOUT Braille OSC title updates (stale `✳ Claude Code` title still set!)
        try await submitLine("❯ 重构终端状态机", pty: pty, session: session, core: core)
        try await waitForAirTTYTerminalState("claude turn running") {
            session.tabActivityState == .runningCommand
        }
        pty.emitOutput(
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[H"
            + "✻ Tinkering… (esc to interrupt · 3s · ↑ 180 tokens)\r\n"
            + "──────────────────────────────────────────────────────────\r\n"
            + "❯ \r\n"
            + "──────────────────────────────────────────────────────────\r\n"
            + "  ? for shortcuts\u{1b}[?2026l"
        )
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(session.tabActivityState, .runningCommand)

        // Tool invocation pause (`⏺ Bash(...)` + `⎿ Running…`) stays `.runningCommand`
        let claudeToolPauseFrame = [
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[H",
            "⏺ Bash(swift test)\r\n",
            "  ⎿  Running…\r\n",
            "──────────────────────────────────────────────────────────\r\n",
            "❯ \r\n",
            "──────────────────────────────────────────────────────────\r\n",
            "  ? for shortcuts\u{1b}[?2026l",
        ].joined()
        pty.emitOutput(claudeToolPauseFrame)
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(session.tabActivityState, .runningCommand)

        // Turn finishes with explicit `✳` OSC title followed shortly by a large final summary paint
        pty.emitOutput("\u{1b}]0;✳ 重构终端状态机\u{07}")
        try await waitForAirTTYTerminalState("explicit idle title") {
            session.tabActivityState == .interactiveIdle && session.hasCompletedUnreadTask
        }

        try await Task.sleep(for: .milliseconds(120))
        let summaryPadding = String(repeating: "All unit tests verified cleanly. ", count: 45)
        let claudeSummaryFrame = [
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[H",
            summaryPadding, "\r\n",
            "✻ Brewed for 24s\r\n",
            "──────────────────────────────────────────────────────────\r\n",
            "❯ \r\n",
            "──────────────────────────────────────────────────────────\r\n",
            "  ? for shortcuts\u{1b}[?2026l",
        ].joined()
        pty.emitOutput(claudeSummaryFrame)
        await core.waitUntilParserIdle()
        XCTAssertEqual(
            session.tabActivityState,
            .interactiveIdle,
            "Final summary redraw arriving shortly after explicit `✳` idle title must never flash back to .runningCommand"
        )

        // 3. Gemini CLI turn (`✦ Working...` + `(esc to cancel, 8s)` -> tool approval prompt)
        session.markRead()
        let geminiWorkingFrame = [
            "\u{1b}]0;✦ Working... (sshmon)\u{07}",
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[H",
            "⠋ Analyzing codebase... (esc to cancel, 8s)\r\n",
            "╭────────────────────────────────────────────────────────╮\r\n",
            "│ >   Type your message or @path/to/file                 │\r\n",
            "╰────────────────────────────────────────────────────────╯\r\n",
            "~/sshmon (main*)          gemini-2.5-pro (92% context left)\u{1b}[?2026l",
        ].joined()
        pty.emitOutput(geminiWorkingFrame)
        try await waitForAirTTYTerminalState("gemini working") { session.tabActivityState == .runningCommand }

        // Gemini prompts for tool execution approval -> overrides active `✦ Working...` title immediately!
        let geminiApprovalFrame = [
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[H",
            "╭────────────────────────────────────────────────────────╮\r\n",
            "│ ? ShellCommand: npm test                               │\r\n",
            "│ Allow execution of: 'npm test'?                        │\r\n",
            "│ ● 1. Yes, allow once                                   │\r\n",
            "│   2. Yes, allow always                                 │\r\n",
            "│   3. No (esc)                                          │\r\n",
            "╰────────────────────────────────────────────────────────╯\r\n",
            "~/sshmon (main*)          gemini-2.5-pro (92% context left)\u{1b}[?2026l",
        ].joined()
        pty.emitOutput(geminiApprovalFrame)
        try await waitForAirTTYTerminalState("gemini approval", timeout: .seconds(2)) {
            session.tabActivityState == .waitingApproval
        }
        XCTAssertTrue(session.hasCompletedUnreadTask)
    }

    @MainActor
    func testPreTypingWhileAIFinishesAndExitOrCtrlDWithRecentTypingNeverStickState() async throws {
        _ = NSApplication.shared
        let (session, pty, core) = try await makeLiveSession(name: "echo-edge")
        defer { session.stop() }

        // Scenario A: User pre-types a follow-up character right before AI finishes its turn.
        try await submitLine("deploy@echo-edge:~/repo$ codex", pty: pty, session: session, core: core)
        pty.emitOutput("\u{1b}[2J\u{1b}[H\u{1b}[?25l\u{1b}[>1u› \r\n  ? for shortcuts                     100% context left")
        try await waitForAirTTYTerminalState("codex idle") { session.tabActivityState == .interactiveIdle }

        try await submitLine("› fix race", pty: pty, session: session, core: core)
        pty.emitOutput(
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[H"
            + String(repeating: "analyzing diff... ", count: 35) + "\r\n"
            + "• Working (2s • esc to interrupt)\r\n\r\n"
            + "› \r\n  ? for shortcuts\u{1b}[?2026l"
        )
        try await waitForAirTTYTerminalState("working busy") { session.tabActivityState == .runningCommand }

        // User pre-types while AI is finishing.
        core.send(.text("n"))
        pty.emitOutput(
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[HAll done!\r\n\r\n"
            + "› next question\r\n  ? for shortcuts                     95% context left\u{1b}[?2026l"
        )
        try await waitForAirTTYTerminalState("settled after pre-typing", timeout: .seconds(4)) {
            session.tabActivityState == .interactiveIdle
        }

        // Scenario B1: `/exit` while typing is fresh and no OSC 7/133 is emitted.
        core.send(.text("/"))
        try await submitLine("❯ /exit", pty: pty, session: session, core: core)
        pty.emitOutput("\u{1b}[<u\u{1b}[?25h\u{1b}[2J\u{1b}[Hdeploy@echo-edge:~/repo$ ")
        try await waitForAirTTYTerminalState("exit back to shell", timeout: .seconds(2)) {
            session.tabActivityState == .idlePrompt && session.activeCommand.isEmpty
        }

        // Scenario B2: `Ctrl-D` EOF exit from interactive CLI with fresh typing.
        try await submitLine("deploy@echo-edge:~/repo$ claude", pty: pty, session: session, core: core)
        pty.emitOutput(
            "\u{1b}[2J\u{1b}[H\u{1b}[?25l\u{1b}[>1u"
            + "────────────────────────────────────────────\r\n"
            + "❯ \r\n"
            + "────────────────────────────────────────────\r\n"
            + "  ? for shortcuts"
        )
        core.send(.key(TerminalKeyEvent(key: .unicode(UInt32(UnicodeScalar("d").value)), modifiers: [.ctrl])))
        pty.emitOutput("\u{1b}[<u\u{1b}[?25h\u{1b}[2J\u{1b}[Hdeploy@echo-edge:~/repo$ ")
        try await waitForAirTTYTerminalState("ctrl-d exit back to shell", timeout: .seconds(2)) {
            session.tabActivityState == .idlePrompt
        }
    }

    @MainActor
    func testAltScreenAICLIInterruptClearsBusyWhilePlainVimStaysInteractiveTUI() async throws {
        _ = NSApplication.shared

        // 1. Alt-screen AI CLI (`opencode`): Ctrl+C must cancel busy/progress leases and drop to `.interactiveIdle`.
        let (aiAlt, aiPTY, aiCore) = try await makeLiveSession(name: "alt-ctrl-c")
        defer { aiAlt.stop() }

        try await submitLine("deploy@alt-ctrl-c:~/repo$ opencode", pty: aiPTY, session: aiAlt, core: aiCore)
        aiPTY.emitOutput(
            "\u{1b}[?1049h\u{1b}[2J\u{1b}[H⠋ Generating response…   esc interrupt"
            + "\u{1b}]0;⠋ OC | Fix status bar\u{07}"
            + "\u{1b}]9;4;3;0\u{07}"
        )
        try await waitForAirTTYTerminalState("alt-screen AI running") {
            aiAlt.inAlternateScreen && aiAlt.tabActivityState == .runningCommand
        }

        aiCore.send(.key(TerminalKeyEvent(key: .unicode(UInt32(UnicodeScalar("c").value)), modifiers: [.ctrl])))
        try await waitForAirTTYTerminalState("alt-screen AI interrupted to idle") {
            aiAlt.inAlternateScreen && aiAlt.tabActivityState == .interactiveIdle
        }

        // 2. Plain alt-screen TUI (`vim`): Ctrl+C must leave `.interactiveTUI` untouched.
        let (vimAlt, vimPTY, vimCore) = try await makeLiveSession(name: "alt-vim")
        defer { vimAlt.stop() }

        try await submitLine("deploy@alt-vim:~/repo$ vim main.swift", pty: vimPTY, session: vimAlt, core: vimCore)
        vimPTY.emitOutput("\u{1b}[?1049h\u{1b}[2J\u{1b}[H~")
        try await waitForAirTTYTerminalState("vim alt-screen") {
            vimAlt.tabActivityState == .interactiveTUI
        }
        vimCore.send(.key(TerminalKeyEvent(key: .unicode(UInt32(UnicodeScalar("c").value)), modifiers: [.ctrl])))
        await vimCore.waitUntilParserIdle()
        XCTAssertEqual(vimAlt.tabActivityState, .interactiveTUI)
    }
}
