// Pure macOS TerminalAIActivityStateTests, using the shared activity model.
import XCTest
@testable import SSHMonCore

final class ActivityDetectorTests: XCTestCase {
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
        var machine = ActivityDetector()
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
        _ = machine.reconcileTransition(status: .connected, hasStarted: true, now: submitAt)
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

        // 5. Mid-turn permission prompt (`.aiWaitingApproval`) transitions IMMEDIATELY to `.waitingApproval`
        //    and triggers unread completion for background tabs, even if an OSC busy hint was active!
        machine.applyOSCTitleHint(.busy, inAlternateScreen: false, now: submitAt + .seconds(29))
        let approvalUpdate = machine.applyScreenSignal(.aiWaitingApproval, now: submitAt + .seconds(30))
        XCTAssertTrue(approvalUpdate.changed)
        XCTAssertTrue(approvalUpdate.explicitIdleAfterBusy)
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .waitingApproval)
        let unreadOnApproval = machine.reconcileTransition(
            status: .connected,
            hasStarted: true,
            now: submitAt + .seconds(30),
            explicitIdleAfterBusy: approvalUpdate.explicitIdleAfterBusy
        )
        XCTAssertTrue(unreadOnApproval, "Approval prompt mid-turn on background tab must mark unread completion")
        XCTAssertFalse(machine.shouldKeepBusyLeaseAlive(now: submitAt + .seconds(30), leaseDuration: .seconds(15)))

        // 6. Approving resumes `.runningCommand`, then busy disappears -> `.aiIdlePrompt` settles calmly after 1.2s
        let resumeAt = submitAt + .seconds(35)
        machine.recordInteractivePromptSubmitted(startsTurn: true, now: resumeAt)
        _ = machine.applyScreenSignal(.aiBusy, now: resumeAt + .milliseconds(100))
        _ = machine.reconcileTransition(status: .connected, hasStarted: true, now: resumeAt + .milliseconds(100))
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
        var vimMachine = ActivityDetector()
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
        var tmuxMachine = ActivityDetector()
        tmuxMachine.foregroundMode = .batchCommand
        _ = tmuxMachine.handleAlternateScreenChanged(true, hasKittyFlags: false, isMultiplexerCommand: true, now: t0)
        XCTAssertEqual(tmuxMachine.resolveActivityState(status: .connected, hasStarted: true), .interactiveTUI)

        _ = tmuxMachine.applyScreenSignal(.aiBusy, now: t0 + .seconds(1))
        XCTAssertEqual(tmuxMachine.resolveActivityState(status: .connected, hasStarted: true), .runningCommand)

        _ = tmuxMachine.applyScreenSignal(.aiWaitingApproval, now: t0 + .seconds(4))
        XCTAssertEqual(tmuxMachine.resolveActivityState(status: .connected, hasStarted: true), .waitingApproval)

        _ = tmuxMachine.handleAlternateScreenChanged(false, hasKittyFlags: false, now: t0 + .seconds(6))
        XCTAssertEqual(tmuxMachine.resolveActivityState(status: .connected, hasStarted: true), .idlePrompt)
    }

    // ObservationAndActivitySnapshotTests
    func testPureTerminalActivityStateMachineValueTransitionsAndEchoFiltering() {
        var machine = ActivityDetector()
        let t0 = ContinuousClock.now
        XCTAssertEqual(machine.resolveActivityState(status: .idle, hasStarted: false), .unstarted)
        XCTAssertEqual(machine.resolveActivityState(status: .connecting, hasStarted: true), .connecting)

        // Small keystroke echo within 180ms of user typing must be ignored and never spin up streaming
        let echoResult = machine.evaluateOutputBurst(
            byteCount: 128,
            alternateScreen: false,
            hasKittyFlags: true,
            lastUserTypingAt: t0,
            now: t0 + .milliseconds(40)
        )
        XCTAssertTrue(echoResult.ignoredKeystrokeEcho)
        XCTAssertEqual(machine.foregroundMode, .interactiveCLI)
        XCTAssertFalse(machine.isStreamingOutput)

        // Real burst output (> 512 bytes) activates streaming -> runningCommand
        let burstResult = machine.evaluateOutputBurst(
            byteCount: 1_024,
            alternateScreen: false,
            hasKittyFlags: true,
            lastUserTypingAt: t0,
            now: t0 + .seconds(1)
        )
        XCTAssertFalse(burstResult.ignoredKeystrokeEcho)
        XCTAssertTrue(burstResult.streamingActivated)
        XCTAssertTrue(burstResult.shouldMonitorQuiet)
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .runningCommand)
        XCTAssertFalse(
            machine.reconcileTransition(
                status: .connected,
                hasStarted: true,
                now: t0 + .seconds(1)
            )
        )

        // Completing after >= 800ms while not presented signals unread task completion
        machine.isStreamingOutput = false
        let markCompleted = machine.reconcileTransition(
            status: .connected,
            hasStarted: true,
            now: t0 + .seconds(2)
        )
        XCTAssertTrue(markCompleted)
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .interactiveIdle)
    }
}
