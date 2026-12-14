import AppKit
import Observation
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
    func testEndToEndCodexAndClaudeSessionsStayOscillationFreeAcrossStatusBarAndTabChip() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "ai-e2e", host: "demo.invalid", username: "deploy")
        let session = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        session.terminal.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        session.refreshDimensions()
        session.isPresented = false
        session.showPreview()

        func feedLive(_ text: String) {
            session.terminal.receiveInProcessOutput(Array(text.utf8))
        }

        // Launch Codex CLI (which emits NO Braille OSC titles)
        session.recordSubmittedCommandLine("deploy@ai-e2e:~/repo$ codex")
        XCTAssertEqual(session.foregroundMode, .interactiveCLI)
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)

        // Render idle Codex composer
        feedLive("\u{1b}[2J\u{1b}[H\u{1b}[?25l\u{1b}[>1u› \r\n  ? for shortcuts                     100% context left")
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)

        // Submit prompt -> immediately .runningCommand
        session.recordSubmittedCommandLine("› 排查 SSH 延迟与状态闪烁")
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(session.activeCommand, "排查 SSH 延迟与状态闪烁")

        // Render Codex active turn frame (`• Working (1s • esc to interrupt)`)
        feedLive("\u{1b}[?2026h\u{1b}[2J\u{1b}[H• Working (1s • esc to interrupt)\r\n\r\n› \r\n  ? for shortcuts                     99% context left\u{1b}[?2026l")
        XCTAssertEqual(session.tabActivityState, .runningCommand)

        // Track observation invalidations on `tabActivityState` (the single source of truth shared by
        // `TerminalTabChip` and `TerminalBottomStatusBar`) across a 700ms pause + split DEC 2026 spinner ticks!
        let stateInvalidations = CountBox()
        withObservationTracking {
            _ = session.tabActivityState
        } onChange: {
            stateInvalidations.count += 1
        }

        // Wait 700ms (strictly longer than the legacy 450ms quiet timer!) — must stay rock-solid .runningCommand!
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(
            stateInvalidations.count,
            0,
            "AI thinking pause with live `esc to interrupt` must produce zero state flapping or invalidations"
        )

        // Split DEC 2026 frame: chunk 1 erases screen (`?2026h\e[2J`) — must NOT drop `.runningCommand`!
        feedLive("\u{1b}[?2026h\u{1b}[2J\u{1b}[H")
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        feedLive("• Working (2s • esc to interrupt)\r\n\r\n› \r\n  ? for shortcuts                     99% context left\u{1b}[?2026l")
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(stateInvalidations.count, 0)

        // Codex pauses for tool approval -> transitions promptly to .waitingApproval and marks unread completion!
        feedLive(
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[HWould you like to run the following command?\r\n"
            + "$ swift test\r\n"
            + "› 1. Yes, proceed (y)\r\n"
            + "  2. No (esc)\r\n"
            + "Press enter to confirm or esc to cancel\u{1b}[?2026l"
        )
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(session.tabActivityState, .waitingApproval)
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

        // Resume, then complete turn back to idle composer -> settles cleanly to .interactiveIdle after 1.2s dwell
        session.markRead()
        feedLive("\u{1b}[?2026h\u{1b}[2J\u{1b}[H• Working (4s • esc to interrupt)\r\n\r\n› \r\n  ? for shortcuts\u{1b}[?2026l")
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertEqual(session.tabActivityState, .runningCommand)

        feedLive("\u{1b}[?2026h\u{1b}[2J\u{1b}[HDone! All issues fixed.\r\n\r\n› \r\n  ? for shortcuts                     95% context left\u{1b}[?2026l")
        try await Task.sleep(for: .milliseconds(1_450))
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
        XCTAssertTrue(session.hasCompletedUnreadTask)

        // Exit AI CLI back to bash prompt even when stale `✳` idle title was never cleared by the CLI
        session.setTerminalTitle(source: session.terminal, title: "✳ Codex")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
        feedLive("\u{1b}[<u\u{1b}[?25h\u{1b}[2J\u{1b}[Hdeploy@ai-e2e:~/repo$ ")
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(session.terminal.getTerminal().keyboardEnhancementFlags.isEmpty, "Kitty flags should be empty after CSI < u")
        XCTAssertFalse(session.terminal.isCursorHidden, "Cursor should be visible after CSI ?25h")
        XCTAssertTrue(session.looksLikeIdlePromptBeforeCursor(), "Cursor should be on idle shell prompt")
        XCTAssertEqual(session.foregroundMode, .shellPrompt)
        XCTAssertEqual(session.tabActivityState, .idlePrompt)
        XCTAssertEqual(session.activeCommand, "")
    }

    @MainActor
    func testEndToEndClaudeCodeAndGeminiCLILiveTurnsToolPausesAndAliasedLaunch() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "claude-gemini-e2e", host: "demo.invalid", username: "deploy")
        let session = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        session.terminal.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        session.refreshDimensions()
        session.isPresented = false
        session.showPreview()

        func feedLive(_ text: String) {
            session.terminal.receiveInProcessOutput(Array(text.utf8))
        }

        // 1. Shell alias (`cc` -> Claude Code): initially batchCommand, promoted automatically by live composer probe!
        session.recordSubmittedCommandLine("deploy@claude-gemini-e2e:~/repo$ cc")
        XCTAssertEqual(session.foregroundMode, .batchCommand)
        try await Task.sleep(for: .milliseconds(280))
        feedLive(
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[H\u{1b}[?25l\u{1b}[>1u"
            + "──────────────────────────────────────────────────────────\r\n"
            + "❯ \r\n"
            + "──────────────────────────────────────────────────────────\r\n"
            + "  ⏵⏵ bypass permissions on (shift+tab to cycle)   ? for shortcuts\u{1b}[?2026l"
        )
        session.setTerminalTitle(source: session.terminal, title: "✳ Claude Code")
        XCTAssertEqual(session.foregroundMode, .interactiveCLI)
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)

        // 2. Claude Code turn WITHOUT Braille OSC title updates (stale `✳ Claude Code` title still set!):
        //    live viewport `✻ Tinkering… (esc to interrupt)` + `⎿ Running…` keeps `.runningCommand` steady across pauses.
        session.recordSubmittedCommandLine("❯ 重构终端状态机")
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        feedLive(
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
        feedLive(
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[H"
            + "⏺ Bash(swift test)\r\n"
            + "  ⎿  Running…\r\n"
            + "──────────────────────────────────────────────────────────\r\n"
            + "❯ \r\n"
            + "──────────────────────────────────────────────────────────\r\n"
            + "  ? for shortcuts\u{1b}[?2026l"
        )
        try await Task.sleep(for: .milliseconds(650))
        XCTAssertEqual(session.tabActivityState, .runningCommand)

        // Turn finishes with explicit `✳` OSC title followed 120ms later by a large 1.5KB final summary paint:
        // must immediately enter `.interactiveIdle` + unread completion AND NEVER flash back to `.runningCommand`!
        session.setTerminalTitle(source: session.terminal, title: "✳ 重构终端状态机")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
        XCTAssertTrue(session.hasCompletedUnreadTask)

        try await Task.sleep(for: .milliseconds(120))
        let summaryPadding = String(repeating: "All unit tests verified cleanly. ", count: 45)
        feedLive(
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[H"
            + summaryPadding + "\r\n"
            + "✻ Brewed for 24s\r\n"
            + "──────────────────────────────────────────────────────────\r\n"
            + "❯ \r\n"
            + "──────────────────────────────────────────────────────────\r\n"
            + "  ? for shortcuts\u{1b}[?2026l"
        )
        XCTAssertEqual(
            session.tabActivityState,
            .interactiveIdle,
            "Final summary redraw arriving shortly after explicit `✳` idle title must never flash back to .runningCommand"
        )

        // 3. Gemini CLI turn (`✦ Working...` + `(esc to cancel, 8s)` -> tool approval prompt)
        session.markRead()
        session.setTerminalTitle(source: session.terminal, title: "✦ Working... (sshmon)")
        feedLive(
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[H"
            + "⠋ Analyzing codebase... (esc to cancel, 8s)\r\n"
            + "╭────────────────────────────────────────────────────────╮\r\n"
            + "│ >   Type your message or @path/to/file                 │\r\n"
            + "╰────────────────────────────────────────────────────────╯\r\n"
            + "~/sshmon (main*)          gemini-2.5-pro (92% context left)\u{1b}[?2026l"
        )
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertEqual(session.tabActivityState, .runningCommand)

        // Gemini prompts for tool execution approval -> overrides active `✦ Working...` title immediately!
        feedLive(
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[H"
            + "╭────────────────────────────────────────────────────────╮\r\n"
            + "│ ? ShellCommand: npm test                               │\r\n"
            + "│ Allow execution of: 'npm test'?                        │\r\n"
            + "│ ● 1. Yes, allow once                                   │\r\n"
            + "│   2. Yes, allow always                                 │\r\n"
            + "│   3. No (esc)                                          │\r\n"
            + "╰────────────────────────────────────────────────────────╯\r\n"
            + "~/sshmon (main*)          gemini-2.5-pro (92% context left)\u{1b}[?2026l"
        )
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(session.tabActivityState, .waitingApproval)
        XCTAssertTrue(session.hasCompletedUnreadTask)
    }

    @MainActor
    func testPreTypingWhileAIFinishesAndExitOrCtrlDWithRecentTypingNeverStickState() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "echo-edge", host: "demo.invalid", username: "deploy")
        let session = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        session.terminal.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        session.refreshDimensions()
        session.showPreview()

        func feedLive(_ text: String) {
            session.terminal.receiveInProcessOutput(Array(text.utf8))
        }

        // Scenario A: User pre-types a follow-up character right before AI finishes its turn.
        session.recordSubmittedCommandLine("deploy@echo-edge:~/repo$ codex")
        feedLive("\u{1b}[2J\u{1b}[H\u{1b}[?25l\u{1b}[>1u› \r\n  ? for shortcuts                     100% context left")
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)

        session.recordSubmittedCommandLine("› fix race")
        feedLive(
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[H"
            + String(repeating: "analyzing diff... ", count: 35) + "\r\n"
            + "• Working (2s • esc to interrupt)\r\n\r\n"
            + "› \r\n  ? for shortcuts\u{1b}[?2026l"
        )
        // Wait past Phase 1 (250ms) so `streamQuietTask` exits cleanly while `.aiBusy` holds `.runningCommand`.
        try await Task.sleep(for: .milliseconds(340))
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertNil(session.streamQuietTask)

        // User pre-types while AI is finishing (`lastUserTypingAt` within 1.2s echo window).
        session.terminal.markUserTyping(.now)
        try await Task.sleep(for: .milliseconds(60))
        feedLive(
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[HAll done!\r\n\r\n"
            + "› next question\r\n  ? for shortcuts                     95% context left\u{1b}[?2026l"
        )
        // Must arm quiet monitor and settle cleanly to `.interactiveIdle` (never stuck in `.runningCommand`).
        try await Task.sleep(for: .milliseconds(1_450))
        XCTAssertEqual(
            session.tabActivityState,
            .interactiveIdle,
            "Pre-typing right before AI turn finishes must not leave session stuck in .runningCommand"
        )

        // Scenario B1: `/exit` while `lastUserTypingAt` is still fresh (< 420ms) and no OSC 7/133 is emitted.
        session.terminal.markUserTyping(.now)
        session.recordSubmittedCommandLine("❯ /exit")
        try await Task.sleep(for: .milliseconds(40))
        feedLive("\u{1b}[<u\u{1b}[?25h\u{1b}[2J\u{1b}[Hdeploy@echo-edge:~/repo$ ")
        try await Task.sleep(for: .milliseconds(380))
        XCTAssertEqual(session.foregroundMode, .shellPrompt)
        XCTAssertEqual(session.tabActivityState, .idlePrompt)
        XCTAssertEqual(session.activeCommand, "")

        // Scenario B2: `Ctrl-D` EOF exit from interactive CLI with `lastUserTypingAt` fresh AND within 150ms probe throttle.
        session.recordSubmittedCommandLine("deploy@echo-edge:~/repo$ claude")
        feedLive(
            "\u{1b}[2J\u{1b}[H\u{1b}[?25l\u{1b}[>1u"
            + "────────────────────────────────────────────\r\n"
            + "❯ \r\n"
            + "────────────────────────────────────────────\r\n"
            + "  ? for shortcuts"
        )
        session.terminal.markUserTyping(.now)
        feedLive("\u{1b}[<u\u{1b}[?25h\u{1b}[2J\u{1b}[Hdeploy@echo-edge:~/repo$ ")
        try await Task.sleep(for: .milliseconds(380))
        XCTAssertEqual(session.foregroundMode, .shellPrompt)
        XCTAssertEqual(session.tabActivityState, .idlePrompt)
    }

    @MainActor
    func testAltScreenAICLIInterruptClearsBusyWhilePlainVimStaysInteractiveTUI() {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "alt-ctrl-c", host: "demo.invalid", username: "deploy")

        // 1. Alt-screen AI CLI (`opencode`): Ctrl+C must cancel busy/progress leases and drop to `.interactiveIdle`.
        let aiAlt = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        aiAlt.terminal.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        aiAlt.refreshDimensions()
        aiAlt.showPreview()

        aiAlt.recordSubmittedCommandLine("deploy@alt-ctrl-c:~/repo$ opencode")
        aiAlt.terminal.receiveInProcessOutput(Array("\u{1b}[?1049h\u{1b}[2J\u{1b}[H⠋ Generating response…   esc interrupt".utf8))
        aiAlt.setTerminalTitle(source: aiAlt.terminal, title: "⠋ OC | Fix status bar")
        aiAlt.handleProgressReport(Terminal.ProgressReport(state: .indeterminate, progress: nil))
        XCTAssertTrue(aiAlt.inAlternateScreen)
        XCTAssertEqual(aiAlt.tabActivityState, .runningCommand)
        XCTAssertTrue(aiAlt.hasActiveBusyTitleLeaseForTesting)
        XCTAssertTrue(aiAlt.oscProgressBusy)

        aiAlt.handleInterruptSent()
        XCTAssertTrue(aiAlt.inAlternateScreen)
        XCTAssertFalse(aiAlt.hasActiveBusyTitleLeaseForTesting)
        XCTAssertFalse(aiAlt.oscProgressBusy)
        XCTAssertEqual(aiAlt.tabActivityState, .interactiveIdle)

        // 2. Plain alt-screen TUI (`vim`): Ctrl+C must leave `.interactiveTUI` untouched.
        let vimAlt = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        vimAlt.showPreview()
        vimAlt.recordSubmittedCommandLine("deploy@alt-ctrl-c:~/repo$ vim main.swift")
        vimAlt.terminal.receiveInProcessOutput(Array("\u{1b}[?1049h\u{1b}[2J\u{1b}[H~".utf8))
        XCTAssertEqual(vimAlt.tabActivityState, .interactiveTUI)
        vimAlt.handleInterruptSent()
        XCTAssertEqual(vimAlt.tabActivityState, .interactiveTUI)
    }
}
