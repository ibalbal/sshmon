import AppKit
import Observation
import SwiftUI
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class TerminalAIActivityStateTests: SSHTerminalTestCase {
    private final class CountBox: @unchecked Sendable {
        var count = 0
    }

    private func makeSnapshot(
        lines: [String],
        cursorLineIndex: Int? = nil,
        cursorColumn: Int = 0,
        isCursorHidden: Bool = true,
        isAlternateScreen: Bool = false,
        hasKittyKeyboardFlags: Bool = true,
        isMouseModeActive: Bool = false,
        looksLikeIdleShellPromptAtCursor: Bool = false,
        looksLikeShellPromptReturnAtCursor: Bool = false
    ) -> TerminalScreenSnapshot {
        TerminalScreenSnapshot(
            bottomLines: lines,
            cursorLineIndex: cursorLineIndex ?? (lines.isEmpty ? nil : lines.count - 1),
            cursorColumn: cursorColumn,
            isCursorHidden: isCursorHidden,
            isAlternateScreen: isAlternateScreen,
            hasKittyKeyboardFlags: hasKittyKeyboardFlags,
            isMouseModeActive: isMouseModeActive,
            looksLikeIdleShellPromptAtCursor: looksLikeIdleShellPromptAtCursor,
            looksLikeShellPromptReturnAtCursor: looksLikeShellPromptReturnAtCursor
        )
    }

    func testScreenActivityProbeClassifiesClaudeCodexGeminiOpenCodeAiderAndIgnoresProse() {
        // 1. Claude Code active spinner + `esc to interrupt` above visible composer box -> .aiBusy
        let claudeBusy = makeSnapshot(lines: [
            "⏺ Read(App/macOS/Terminal/Session/TerminalActivityStateMachine.swift)",
            "✻ Tinkering… (esc to interrupt · 12s · ↑ 420 tokens)",
            "──────────────────────────────────────────────────────────",
            "❯ ",
            "──────────────────────────────────────────────────────────",
            "  ⏵⏵ bypass permissions on (shift+tab to cycle)   ? for shortcuts"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.classify(claudeBusy), .aiBusy)

        // Claude Code live tool execution row (`⎿ Running…`) and all spinner frame glyphs (`·`, `∗`, `✳`)
        for statusLine in [
            "  ⎿  Running…",
            "· Thinking…",
            "∗ Pondering… (4s)",
            "✳ Brewing… (8s)"
        ] {
            let snap = makeSnapshot(lines: [
                statusLine,
                "────────────────────────────────────────────",
                "❯ ",
                "────────────────────────────────────────────",
                "  ? for shortcuts"
            ])
            XCTAssertEqual(
                TerminalScreenActivityProbe.classify(snap),
                .aiBusy,
                "Expected .aiBusy for active Claude status row: \(statusLine)"
            )
        }

        // 2. Claude Code past-tense completion summary (`✻ Brewed for 1m 23s`) + prose mentioning
        //    "esc to interrupt" above an idle composer -> .aiIdlePrompt (NEVER false .aiBusy!)
        let claudeCompleted = makeSnapshot(lines: [
            "Tip: You can press esc to interrupt if a command hangs.",
            "✻ Brewed for 1m 23s",
            "──────────────────────────────────────────────────────────",
            "❯ ",
            "──────────────────────────────────────────────────────────",
            "  ⏵⏵ bypass permissions on (shift+tab to cycle)   ? for shortcuts"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.classify(claudeCompleted), .aiIdlePrompt)

        // Old transcript line far above composer containing `(esc to interrupt)` must NOT trigger .aiBusy
        let claudeOldTranscript = makeSnapshot(lines: [
            "Previous turn: (esc to interrupt · 3s)",
            "Line 2 of final markdown summary",
            "Line 3 of final markdown summary",
            "Line 4 of final markdown summary",
            "All checks passed cleanly.",
            "──────────────────────────────────────────────────────────",
            "❯ ",
            "──────────────────────────────────────────────────────────",
            "  ? for shortcuts"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.classify(claudeOldTranscript), .aiIdlePrompt)

        // 3. Claude Code permission prompt -> .aiWaitingApproval
        let claudeApproval = makeSnapshot(lines: [
            "┌─ Bash command ──────────────────────────────────────────",
            "│ git push origin main",
            "└─────────────────────────────────────────────────────────",
            "Do you want to proceed?",
            "❯ 1. Yes",
            "  2. Yes, and don't ask again for git push commands",
            "  3. No (esc)"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.classify(claudeApproval), .aiWaitingApproval)

        // 4. Codex CLI active working status vs completed bullet vs approval prompt
        let codexBusy = makeSnapshot(lines: [
            "• Working (12s • esc to interrupt)",
            "› ",
            "  ? for shortcuts                     92% context left"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.classify(codexBusy), .aiBusy)

        let codexIdleAfterBullet = makeSnapshot(lines: [
            "• Fixed 3 tests (2s)",
            "› ",
            "  ? for shortcuts                     91% context left"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.classify(codexIdleAfterBullet), .aiIdlePrompt)

        let codexApproval = makeSnapshot(lines: [
            "Would you like to run the following command?",
            "$ rm -rf build/",
            "› 1. Yes, proceed (y)",
            "  2. No, and tell Codex what to do differently (esc)",
            "Press enter to confirm or esc to cancel"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.classify(codexApproval), .aiWaitingApproval)

        // 5. Gemini CLI active `(esc to cancel, 8s)` vs approval vs idle
        let geminiBusy = makeSnapshot(lines: [
            "⠋ Analyzing codebase... (esc to cancel, 8s)",
            "╭────────────────────────────────────────────────────────╮",
            "│ >   Type your message or @path/to/file                 │",
            "╰────────────────────────────────────────────────────────╯",
            "~/project (main*)         gemini-2.5-pro (92% context left)"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.classify(geminiBusy), .aiBusy)

        let geminiApproval = makeSnapshot(lines: [
            "╭────────────────────────────────────────────────────────╮",
            "│ ? ShellCommand: npm test                               │",
            "│ Allow execution of: 'npm test'?                        │",
            "│ ● 1. Yes, allow once                                   │",
            "│   2. Yes, allow always                                 │",
            "│   3. No (esc)                                          │",
            "╰────────────────────────────────────────────────────────╯",
            "~/project (main*)         gemini-2.5-pro (92% context left)"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.classify(geminiApproval), .aiWaitingApproval)

        let geminiIdle = makeSnapshot(lines: [
            "Here is the summary you asked for.",
            "╭────────────────────────────────────────────────────────╮",
            "│ >   Type your message or @path/to/file                 │",
            "╰────────────────────────────────────────────────────────╯",
            "~/project (main*)         gemini-2.5-pro (92% context left)"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.classify(geminiIdle), .aiIdlePrompt)

        // 6. OpenCode in alternate screen vs vim in alternate screen
        let openCodeBusy = makeSnapshot(
            lines: [
                "⠋ Generating response…                           esc interrupt"
            ],
            isAlternateScreen: true
        )
        XCTAssertEqual(TerminalScreenActivityProbe.classify(openCodeBusy), .aiBusy)

        let openCodeIdle = makeSnapshot(
            lines: [
                "──────────────────────────────────────────",
                "> Ask anything...",
                "──────────────────────────────────────────",
                "  ctrl+p commands   tab to switch"
            ],
            isAlternateScreen: true
        )
        XCTAssertEqual(TerminalScreenActivityProbe.classify(openCodeIdle), .aiIdlePrompt)

        let vimAltScreen = makeSnapshot(
            lines: [
                "~",
                "~",
                "\"nginx.conf\" 42L, 1280B                           1,1 All"
            ],
            isCursorHidden: false,
            isAlternateScreen: true,
            hasKittyKeyboardFlags: false
        )
        XCTAssertEqual(TerminalScreenActivityProbe.classify(vimAltScreen), .none)

        // 7. Aider busy, approval, and idle prompts
        let aiderBusy = makeSnapshot(
            lines: ["Waiting for claude-sonnet-4..."],
            isCursorHidden: false,
            hasKittyKeyboardFlags: false
        )
        XCTAssertEqual(TerminalScreenActivityProbe.classify(aiderBusy), .aiBusy)

        let aiderApproval = makeSnapshot(
            lines: ["Add App/macOS/Session.swift to the chat? (Y)es/(N)o [Yes]:"],
            isCursorHidden: false,
            hasKittyKeyboardFlags: false
        )
        XCTAssertEqual(TerminalScreenActivityProbe.classify(aiderApproval), .aiWaitingApproval)

        let aiderIdle = makeSnapshot(
            lines: ["Applied edit to Session.swift", "code> "],
            isCursorHidden: false,
            hasKittyKeyboardFlags: false
        )
        XCTAssertEqual(TerminalScreenActivityProbe.classify(aiderIdle), .aiIdlePrompt)

        // 8. Shell prompt return when TUI modes are off
        let shellReturn = makeSnapshot(
            lines: ["deploy@prod:~/repo$ "],
            cursorColumn: 20,
            isCursorHidden: false,
            isAlternateScreen: false,
            hasKittyKeyboardFlags: false,
            looksLikeIdleShellPromptAtCursor: true,
            looksLikeShellPromptReturnAtCursor: true
        )
        XCTAssertEqual(TerminalScreenActivityProbe.classify(shellReturn), .shellPromptReturn)
    }

    func testStateMachineZeroOscillationAcrossThinkingPausesApprovalsAndHighRTTEchoes() {
        var machine = TerminalActivityStateMachine()
        let t0 = ContinuousClock.now

        // Enter interactive CLI (e.g. Claude / Codex)
        machine.foregroundMode = .interactiveCLI
        machine.enteredInteractiveCLISession = true
        _ = machine.applyScreenSignal(.aiIdlePrompt, now: t0)
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .interactiveIdle)

        // 1. High-RTT (550ms) typing echo + Ink composer redraw (8 KB) in idle prompt must NEVER flap to running
        let echo = machine.evaluateOutputBurst(
            byteCount: 8_192,
            alternateScreen: false,
            hasKittyFlags: true,
            lastUserTypingAt: t0 + .seconds(1),
            now: t0 + .milliseconds(1_550)
        )
        XCTAssertTrue(echo.ignoredKeystrokeEcho)
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .interactiveIdle)

        // 2. Submitting a real prompt enters .runningCommand immediately
        let submitAt = t0 + .seconds(3)
        machine.recordInteractivePromptSubmitted(startsTurn: true, now: submitAt)
        _ = machine.reconcileTransition(status: .connected, hasStarted: true, isPresented: false, now: submitAt)
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .runningCommand)

        // 3. Even before screen busy cue arrives, a 2.8s silent API thinking pause must NOT drop to .interactiveIdle
        XCTAssertFalse(machine.settleAfterQuietWindow(now: submitAt + .milliseconds(2_800)))
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .runningCommand)

        // 4. Screen renders live `.aiBusy` (`• Working (3s • esc to interrupt)`):
        //    holds `.runningCommand` indefinitely across 8s and 25s tool pauses AND keeps busy lease alive!
        _ = machine.applyScreenSignal(.aiBusy, now: submitAt + .seconds(3))
        XCTAssertFalse(machine.settleAfterQuietWindow(now: submitAt + .seconds(11)))
        XCTAssertFalse(machine.settleAfterQuietWindow(now: submitAt + .seconds(28)))
        XCTAssertTrue(machine.shouldKeepBusyLeaseAlive(now: submitAt + .seconds(28), leaseDuration: .seconds(15)))
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .runningCommand)

        // 5. Mid-turn permission prompt (`.aiWaitingApproval`) transitions IMMEDIATELY to `.interactiveIdle`
        //    and triggers unread completion for background tabs, even if an OSC busy hint was active!
        machine.applyOSCTitleHint(.busy, inAlternateScreen: false, now: submitAt + .seconds(29))
        let approvalUpdate = machine.applyScreenSignal(.aiWaitingApproval, now: submitAt + .seconds(30))
        XCTAssertTrue(approvalUpdate.changed)
        XCTAssertTrue(approvalUpdate.explicitIdleAfterBusy)
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .interactiveIdle)
        let unreadOnApproval = machine.reconcileTransition(
            status: .connected,
            hasStarted: true,
            isPresented: false,
            now: submitAt + .seconds(30),
            explicitIdleAfterBusy: approvalUpdate.explicitIdleAfterBusy
        )
        XCTAssertTrue(unreadOnApproval, "Approval prompt mid-turn on background tab must mark unread completion")
        XCTAssertFalse(machine.shouldKeepBusyLeaseAlive(now: submitAt + .seconds(30), leaseDuration: .seconds(15)))

        // 6. Approving resumes `.runningCommand`, then busy disappears -> `.aiIdlePrompt` settles calmly after 1.2s
        let resumeAt = submitAt + .seconds(35)
        machine.recordInteractivePromptSubmitted(startsTurn: true, now: resumeAt)
        _ = machine.applyScreenSignal(.aiBusy, now: resumeAt + .milliseconds(100))
        _ = machine.reconcileTransition(status: .connected, hasStarted: true, isPresented: false, now: resumeAt + .milliseconds(100))
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .runningCommand)

        let finishPaintAt = resumeAt + .seconds(4)
        _ = machine.evaluateOutputBurst(
            byteCount: 1_200,
            alternateScreen: false,
            hasKittyFlags: true,
            lastUserTypingAt: nil,
            now: finishPaintAt
        )
        _ = machine.applyScreenSignal(.aiIdlePrompt, now: finishPaintAt)
        // Within 1.2s idle confirmation dwell -> stays .runningCommand (hysteresis prevents mid-frame flapping)
        XCTAssertFalse(machine.settleAfterQuietWindow(now: finishPaintAt + .milliseconds(800)))
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .runningCommand)

        // At +1.2s quiet -> settles cleanly ONCE to .interactiveIdle and marks background unread completion
        XCTAssertTrue(machine.settleAfterQuietWindow(now: finishPaintAt + .milliseconds(1_250)))
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .interactiveIdle)
        XCTAssertTrue(
            machine.reconcileTransition(
                status: .connected,
                hasStarted: true,
                isPresented: false,
                now: finishPaintAt + .milliseconds(1_250)
            )
        )

        // 7. Post-explicit-idle trailing paint (e.g. final Ink frame arriving 180ms after `✳ Title`) must NOT flash `.runningCommand`
        let idleTitleAt = finishPaintAt + .seconds(5)
        machine.applyOSCTitleHint(.busy, inAlternateScreen: false, now: idleTitleAt - .seconds(2))
        machine.applyOSCTitleHint(.idle, inAlternateScreen: false, now: idleTitleAt)
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .interactiveIdle)
        let trailingPaint = machine.evaluateOutputBurst(
            byteCount: 2_048,
            alternateScreen: false,
            hasKittyFlags: true,
            lastUserTypingAt: nil,
            now: idleTitleAt + .milliseconds(180)
        )
        XCTAssertFalse(trailingPaint.streamingActivated, "Trailing frame within 650ms of explicit idle OSC title must not flash running")
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .interactiveIdle)

        // 8. Later turn with stale startup `✳` title: live screen `.aiBusy` overrides stale `.idle` title cleanly!
        let nextTurnAt = idleTitleAt + .seconds(5)
        let busyOverride = machine.applyScreenSignal(.aiBusy, now: nextTurnAt)
        XCTAssertTrue(busyOverride.changed)
        XCTAssertEqual(machine.oscTitleHint, .none)
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .runningCommand)
    }

    func testAlternateScreenDistinguishesVimFromAltScreenAICLIAndTmux() {
        let t0 = ContinuousClock.now

        // 1. Plain `vim` entering alt-screen must NEVER leave `.interactiveTUI`, even if buffer text mentions busy strings
        var vimMachine = TerminalActivityStateMachine()
        vimMachine.foregroundMode = .batchCommand
        _ = vimMachine.handleAlternateScreenChanged(true, hasKittyFlags: false, isMultiplexerCommand: false, now: t0)
        XCTAssertEqual(vimMachine.resolveActivityState(status: .connected, hasStarted: true), .interactiveTUI)
        _ = vimMachine.applyScreenSignal(.aiBusy, now: t0 + .seconds(1))
        XCTAssertEqual(
            vimMachine.resolveActivityState(status: .connected, hasStarted: true),
            .interactiveTUI,
            "Plain alt-screen TUI like vim must stay .interactiveTUI"
        )

        // 2. `opencode` / `tmux` entering alt-screen starts `.interactiveTUI`, then tracks true AI running vs waiting
        var tmuxMachine = TerminalActivityStateMachine()
        tmuxMachine.foregroundMode = .batchCommand
        _ = tmuxMachine.handleAlternateScreenChanged(true, hasKittyFlags: false, isMultiplexerCommand: true, now: t0)
        XCTAssertEqual(tmuxMachine.resolveActivityState(status: .connected, hasStarted: true), .interactiveTUI)

        _ = tmuxMachine.applyScreenSignal(.aiBusy, now: t0 + .seconds(1))
        XCTAssertEqual(tmuxMachine.resolveActivityState(status: .connected, hasStarted: true), .runningCommand)

        _ = tmuxMachine.applyScreenSignal(.aiWaitingApproval, now: t0 + .seconds(4))
        XCTAssertEqual(tmuxMachine.resolveActivityState(status: .connected, hasStarted: true), .interactiveIdle)

        _ = tmuxMachine.handleAlternateScreenChanged(false, hasKittyFlags: false, now: t0 + .seconds(6))
        XCTAssertEqual(tmuxMachine.resolveActivityState(status: .connected, hasStarted: true), .idlePrompt)
    }

    @MainActor
    func testEndToEndCodexAndClaudeSessionsStayOscillationFreeAcrossStatusBarAndTabChip() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "ai-e2e", host: "demo.invalid", username: "deploy")
        let session = SSHTerminalSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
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

        // Codex pauses for tool approval -> transitions promptly to .interactiveIdle and marks unread completion!
        feedLive(
            "\u{1b}[?2026h\u{1b}[2J\u{1b}[HWould you like to run the following command?\r\n"
            + "$ swift test\r\n"
            + "› 1. Yes, proceed (y)\r\n"
            + "  2. No (esc)\r\n"
            + "Press enter to confirm or esc to cancel\u{1b}[?2026l"
        )
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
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
        let session = SSHTerminalSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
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
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
        XCTAssertTrue(session.hasCompletedUnreadTask)
    }

    @MainActor
    func testPreTypingWhileAIFinishesAndExitOrCtrlDWithRecentTypingNeverStickState() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "echo-edge", host: "demo.invalid", username: "deploy")
        let session = SSHTerminalSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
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
        let aiAlt = SSHTerminalSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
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
        let vimAlt = SSHTerminalSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
        vimAlt.showPreview()
        vimAlt.recordSubmittedCommandLine("deploy@alt-ctrl-c:~/repo$ vim main.swift")
        vimAlt.terminal.receiveInProcessOutput(Array("\u{1b}[?1049h\u{1b}[2J\u{1b}[H~".utf8))
        XCTAssertEqual(vimAlt.tabActivityState, .interactiveTUI)
        vimAlt.handleInterruptSent()
        XCTAssertEqual(vimAlt.tabActivityState, .interactiveTUI)
    }
}
