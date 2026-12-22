import Foundation
import XCTest
@testable import SSHMonCore

final class TerminalScreenActivityProbeTests: XCTestCase {
    private func makeSnapshot(
        lines: [String],
        isCursorHidden: Bool = true,
        isAlternateScreen: Bool = false,
        hasKittyKeyboardFlags: Bool = true,
        isMouseModeActive: Bool = false,
        looksLikeIdleShellPromptAtCursor: Bool = false,
        looksLikeShellPromptReturnAtCursor: Bool = false,
        isSynchronizedOutputActive: Bool = false
    ) -> TerminalScreenSnapshot {
        TerminalScreenSnapshot(
            bottomLines: lines,
            cursorLineIndex: lines.isEmpty ? nil : lines.count - 1,
            cursorColumn: 0,
            isCursorHidden: isCursorHidden,
            isAlternateScreen: isAlternateScreen,
            hasKittyKeyboardFlags: hasKittyKeyboardFlags,
            isMouseModeActive: isMouseModeActive,
            looksLikeIdleShellPromptAtCursor: looksLikeIdleShellPromptAtCursor,
            looksLikeShellPromptReturnAtCursor: looksLikeShellPromptReturnAtCursor,
            isSynchronizedOutputActive: isSynchronizedOutputActive
        )
    }

    func testClassifiesAllFiveLockedAgentCLIsAndAider() {
        // 1. Claude Code: busy, tool running, approval, completed prose (idle), old transcript (idle)
        let claudeBusy = makeSnapshot(lines: [
            "⏺ Read(TerminalScreenActivityProbe.swift)",
            "✻ Tinkering… (esc to interrupt · 12s · ↑ 420 tokens)",
            "──────────────────────────────────────────────────────────",
            "❯ ",
            "──────────────────────────────────────────────────────────",
            "  ⏵⏵ bypass permissions on (shift+tab to cycle)   ? for shortcuts"
        ])
        let claudeBusyAnalysis = TerminalScreenActivityProbe.analyze(claudeBusy)
        XCTAssertEqual(claudeBusyAnalysis?.signal, .aiBusy)
        XCTAssertEqual(claudeBusyAnalysis?.detectedAgent, .claude)
        XCTAssertTrue(claudeBusyAnalysis?.activity.isAIActive == true)

        let claudeTool = makeSnapshot(lines: [
            "  ⎿  Running…",
            "────────────────────────────────────────────",
            "❯ ",
            "────────────────────────────────────────────",
            "  ? for shortcuts"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.analyze(claudeTool)?.activity, .aiWorking(summary: "AI 运行工具"))

        let claudeIdle = makeSnapshot(lines: [
            "Tip: You can press esc to interrupt if a command hangs.",
            "✻ Brewed for 1m 23s",
            "──────────────────────────────────────────────────────────",
            "❯ ",
            "──────────────────────────────────────────────────────────",
            "  claude opus 4   ? for shortcuts"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.classify(claudeIdle), .aiIdlePrompt)
        XCTAssertEqual(TerminalScreenActivityProbe.analyze(claudeIdle)?.detectedAgent, .claude)

        let claudeApproval = makeSnapshot(lines: [
            "┌─ Bash command ──────────────────────────────────────────",
            "│ git push origin main",
            "└─────────────────────────────────────────────────────────",
            "Do you want to proceed?",
            "❯ 1. Yes",
            "  2. No (esc)"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.classify(claudeApproval), .aiWaitingApproval)

        // 2. Codex CLI
        let codexBusy = makeSnapshot(lines: [
            "• Working (12s • esc to interrupt)",
            "› ",
            "  gpt-5-codex · ? for shortcuts       92% context left"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.analyze(codexBusy)?.signal, .aiBusy)
        XCTAssertEqual(TerminalScreenActivityProbe.analyze(codexBusy)?.detectedAgent, .codex)

        let codexIdle = makeSnapshot(lines: [
            "• Fixed 3 tests (2s)",
            "› ",
            "  ? for shortcuts                     91% context left"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.classify(codexIdle), .aiIdlePrompt)

        let codexApproval = makeSnapshot(lines: [
            "Would you like to run the following command?",
            "$ rm -rf build/",
            "› 1. Yes, proceed (y)",
            "  2. No, and tell Codex what to do differently (esc)",
            "Press enter to confirm or esc to cancel"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.analyze(codexApproval)?.signal, .aiWaitingApproval)
        XCTAssertEqual(TerminalScreenActivityProbe.analyze(codexApproval)?.detectedAgent, .codex)

        // 3. Gemini CLI
        let geminiBusy = makeSnapshot(lines: [
            "⠋ Analyzing codebase... (esc to cancel, 8s)",
            "╭────────────────────────────────────────────────────────╮",
            "│ >   Type your message or @path/to/file                 │",
            "╰────────────────────────────────────────────────────────╯",
            "~/project (main*)         gemini-2.5-pro (92% context left)"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.analyze(geminiBusy)?.signal, .aiBusy)
        XCTAssertEqual(TerminalScreenActivityProbe.analyze(geminiBusy)?.detectedAgent, .gemini)

        let geminiApproval = makeSnapshot(lines: [
            "╭────────────────────────────────────────────────────────╮",
            "│ Allow execution of: 'npm test'?                        │",
            "│ ● 1. Yes, allow once                                   │",
            "│   2. No (esc)                                          │",
            "╰────────────────────────────────────────────────────────╯",
            "~/project (main*)         gemini-2.5-pro (92% context left)"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.classify(geminiApproval), .aiWaitingApproval)

        // 4. Antigravity CLI (`agy`) — prioritized above Gemini even when footer shows gemini model
        let agyBusy = makeSnapshot(lines: [
            "✦ Planning workspace refactor… (esc to cancel, 5s)",
            "╭────────────────────────────────────────────────────────╮",
            "│ ❯ Ask Antigravity...                                   │",
            "╰────────────────────────────────────────────────────────╯",
            "~/repo (main)     antigravity · gemini-2.5-pro (90% context left)"
        ])
        let agyBusyAnalysis = TerminalScreenActivityProbe.analyze(agyBusy)
        XCTAssertEqual(agyBusyAnalysis?.signal, .aiBusy)
        XCTAssertEqual(agyBusyAnalysis?.detectedAgent, .agy)

        let agyApproval = makeSnapshot(lines: [
            "╭────────────────────────────────────────────────────────╮",
            "│ Permission required · run_command                      │",
            "│ $ git push origin main                                 │",
            "│ ❯ Allow once                                           │",
            "│   Allow for session                                    │",
            "│   Deny (esc)                                           │",
            "╰────────────────────────────────────────────────────────╯",
            "~/repo (main)     agy · shift+tab to cycle"
        ])
        let agyApprovalAnalysis = TerminalScreenActivityProbe.analyze(agyApproval)
        XCTAssertEqual(agyApprovalAnalysis?.signal, .aiWaitingApproval)
        XCTAssertEqual(agyApprovalAnalysis?.detectedAgent, .agy)

        let agyIdle = makeSnapshot(lines: [
            "Refactored 2 modules cleanly.",
            "╭────────────────────────────────────────────────────────╮",
            "│ ❯ Ask Antigravity...                                   │",
            "╰────────────────────────────────────────────────────────╯",
            "~/repo (main)     antigravity · shift+tab"
        ])
        XCTAssertEqual(TerminalScreenActivityProbe.classify(agyIdle), .aiIdlePrompt)
        XCTAssertEqual(TerminalScreenActivityProbe.analyze(agyIdle)?.detectedAgent, .agy)

        // 5. OpenCode (including alternate-screen gating vs plain vim)
        let openCodeBusy = makeSnapshot(
            lines: ["⠋ Generating response…   esc interrupt"],
            isAlternateScreen: true
        )
        XCTAssertEqual(TerminalScreenActivityProbe.classify(openCodeBusy), .aiBusy)

        let openCodeApproval = makeSnapshot(
            lines: [
                "┌─ Permission Required ──────────────────────────────────┐",
                "│ bash: rm -rf dist/                                     │",
                "│ ❯ Allow once   Allow always   Reject                   │",
                "└────────────────────────────────────────────────────────┘",
                "  opencode · ctrl+p commands   tab to switch"
            ],
            isAlternateScreen: true
        )
        let openCodeApprovalAnalysis = TerminalScreenActivityProbe.analyze(openCodeApproval)
        XCTAssertEqual(openCodeApprovalAnalysis?.signal, .aiWaitingApproval)
        XCTAssertEqual(openCodeApprovalAnalysis?.detectedAgent, .opencode)

        let openCodeIdle = makeSnapshot(
            lines: [
                "──────────────────────────────────────────",
                "> Ask anything...",
                "──────────────────────────────────────────",
                "  ctrl+p commands   tab to switch"
            ],
            isAlternateScreen: true
        )
        XCTAssertEqual(TerminalScreenActivityProbe.analyze(openCodeIdle)?.signal, .aiIdlePrompt)
        XCTAssertEqual(TerminalScreenActivityProbe.analyze(openCodeIdle)?.detectedAgent, .opencode)

        let vimAlt = makeSnapshot(
            lines: ["~", "~", "\"nginx.conf\" 42L, 1280B   1,1 All"],
            isCursorHidden: false,
            isAlternateScreen: true,
            hasKittyKeyboardFlags: false
        )
        XCTAssertEqual(TerminalScreenActivityProbe.classify(vimAlt), .none)

        // 6. Aider + shell prompt return
        let aiderIdle = makeSnapshot(
            lines: ["Applied edit to Session.swift", "code> "],
            isCursorHidden: false,
            hasKittyKeyboardFlags: false
        )
        XCTAssertEqual(TerminalScreenActivityProbe.analyze(aiderIdle)?.signal, .aiIdlePrompt)
        XCTAssertEqual(TerminalScreenActivityProbe.analyze(aiderIdle)?.detectedAgent, .other)

        let shellReturn = TerminalScreenActivityProbe.analyzeViewport(
            text: "Goodbye!\ndeploy@prod:~/repo$ "
        )
        XCTAssertEqual(shellReturn?.signal, .shellPromptReturn)
        XCTAssertEqual(shellReturn?.activity, .idle)
    }

    func testDEC2026SynchronizedOutputGatingAndBoxDrawingTrimming() {
        let partialSyncText = "\u{001B}[?2026h\u{001B}[2J\u{001B}[H"
        XCTAssertTrue(TerminalScreenActivityProbe.containsUnclosedSynchronizedOutput(partialSyncText))
        XCTAssertNil(TerminalScreenActivityProbe.analyzeViewport(text: partialSyncText))

        let completedSyncText = "\u{001B}[?2026h║ Do you want to proceed? ║\n║ ❯ 1. Yes ║\n║   2. No ║\u{001B}[?2026l"
        XCTAssertFalse(TerminalScreenActivityProbe.containsUnclosedSynchronizedOutput(completedSyncText))
        let parsed = TerminalScreenActivityProbe.analyzeViewport(text: completedSyncText)
        XCTAssertEqual(parsed?.signal, .aiWaitingApproval)
        XCTAssertTrue(parsed?.activity.isWaitingApproval == true)

        let flaggedSnapshot = makeSnapshot(
            lines: ["• Working (2s • esc to interrupt)"],
            isSynchronizedOutputActive: true
        )
        XCTAssertNil(TerminalScreenActivityProbe.classifyIfStable(flaggedSnapshot))
        XCTAssertNil(TerminalScreenActivityProbe.analyze(flaggedSnapshot))
        XCTAssertEqual(TerminalScreenActivityProbe.classify(flaggedSnapshot), .none)
    }

    func testLocalhostPortDetectionSupportsFullValidRangeIPv4IPv6AndRejectsInvalidPorts() {
        let lines = [
            "ssh listening on 127.0.0.1:22 and http://localhost:80",
            "API at http://0.0.0.0:8080/health",
            "Vite ready at http://[::1]:5173/ (and localhost:99999 invalid)"
        ]
        XCTAssertEqual(TerminalScreenActivityProbe.detectRecentLocalhostPort(in: lines), 5173)

        // Most recent valid port across lines wins, including 1...1023 privileged ports.
        let recentPrivileged = [
            "Listening on http://127.0.0.1:3000",
            "Healthcheck at https://localhost:443/ready"
        ]
        XCTAssertEqual(TerminalScreenActivityProbe.detectRecentLocalhostPort(in: recentPrivileged), 443)

        // Boundary and privileged ports in 1...65535.
        XCTAssertEqual(TerminalScreenActivityProbe.detectRecentLocalhostPort(in: ["http://localhost:1"]), 1)
        XCTAssertEqual(TerminalScreenActivityProbe.detectRecentLocalhostPort(in: ["localhost:22"]), 22)
        XCTAssertEqual(TerminalScreenActivityProbe.detectRecentLocalhostPort(in: ["127.0.0.1:80"]), 80)
        XCTAssertEqual(TerminalScreenActivityProbe.detectRecentLocalhostPort(in: ["https://[::1]:443"]), 443)
        XCTAssertEqual(TerminalScreenActivityProbe.detectRecentLocalhostPort(in: ["0.0.0.0:1023"]), 1023)
        XCTAssertEqual(TerminalScreenActivityProbe.detectRecentLocalhostPort(in: ["0.0.0.0:1024"]), 1024)
        XCTAssertEqual(TerminalScreenActivityProbe.detectRecentLocalhostPort(in: ["http://[::1]:65535/"]), 65535)

        // Trailing invalid port falls back to earlier valid port on the same or previous line.
        XCTAssertEqual(
            TerminalScreenActivityProbe.detectRecentLocalhostPort(in: [
                "ready at http://127.0.0.1:1 and localhost:0 and localhost:65536"
            ]),
            1
        )

        // Invalid / out-of-range / malformed ports must return nil.
        XCTAssertNil(TerminalScreenActivityProbe.detectRecentLocalhostPort(in: [
            "localhost:0",
            "127.0.0.1:00",
            "localhost:080",
            "0.0.0.0:65536",
            "[::1]:99999",
            "localhost:100000",
            "localhost:-1",
            "localhost:80abc",
            "notlocalhost:5173",
            "my-localhost:5173",
            "10.127.0.0.1:5173"
        ]))
    }

    func testAsymmetricHysteresisHoldsAcrossBriefPausesAndSettlesAfterDwell() {
        var hysteresis = TerminalActivityHysteresis(
            idleConfirmDwell: .milliseconds(1_200),
            quietSettleDwell: .milliseconds(3_500)
        )
        let t0 = ContinuousClock.now

        let busy = TerminalViewportAnalysis(
            signal: .aiBusy,
            activity: .aiWorking(summary: "AI 执行中"),
            detectedAgent: .claude
        )
        let idleComposer = TerminalViewportAnalysis(
            signal: .aiIdlePrompt,
            activity: .idle,
            detectedAgent: .claude
        )
        let blank = TerminalViewportAnalysis(signal: .none, activity: .idle)
        let approval = TerminalViewportAnalysis(
            signal: .aiWaitingApproval,
            activity: .aiWaitingApproval(summary: "Do you want to proceed?")
        )
        let shellExit = TerminalViewportAnalysis(signal: .shellPromptReturn, activity: .idle)

        // Immediate promotion to busy
        let u1 = hysteresis.ingest(busy, now: t0)
        XCTAssertTrue(u1.changed)
        XCTAssertEqual(u1.state, .aiWorking(summary: "AI 执行中"))
        XCTAssertNil(u1.nextSettleDeadline)

        // DEC 2026 nil frame holds busy state without starting idle dwell
        let uSync = hysteresis.ingest(nil, now: t0 + .milliseconds(200))
        XCTAssertFalse(uSync.changed)
        XCTAssertEqual(uSync.state, .aiWorking(summary: "AI 执行中"))
        XCTAssertNil(uSync.nextSettleDeadline)

        // Brief `.none` thinking pause (< 3.5s) stays busy
        let uPause = hysteresis.ingest(blank, now: t0 + .seconds(1))
        XCTAssertFalse(uPause.changed)
        XCTAssertEqual(uPause.state, .aiWorking(summary: "AI 执行中"))
        XCTAssertNotNil(uPause.nextSettleDeadline)

        let uStillBusy = hysteresis.settleIfDue(now: t0 + .seconds(3))
        XCTAssertFalse(uStillBusy.changed)
        XCTAssertEqual(uStillBusy.state, .aiWorking(summary: "AI 执行中"))

        // Busy resumes -> clears pending dwell
        _ = hysteresis.ingest(busy, now: t0 + .milliseconds(3_200))
        XCTAssertNil(hysteresis.pendingSettleDeadline)

        // Explicit idle composer requires 1.2s dwell before emitting completedTurnAfterBusy
        let uIdle0 = hysteresis.ingest(idleComposer, now: t0 + .seconds(5))
        XCTAssertFalse(uIdle0.changed)
        XCTAssertFalse(hysteresis.settleIfDue(now: t0 + .milliseconds(5_900)).changed)

        let uIdleSettled = hysteresis.settleIfDue(now: t0 + .milliseconds(6_250))
        XCTAssertTrue(uIdleSettled.changed)
        XCTAssertTrue(uIdleSettled.completedTurnAfterBusy)
        XCTAssertEqual(uIdleSettled.state, .idle)
        XCTAssertEqual(hysteresis.detectedAgent, .claude)

        // Approval promotes immediately even mid-turn; shell return clears agent immediately
        _ = hysteresis.ingest(busy, now: t0 + .seconds(8))
        let uApproval = hysteresis.ingest(approval, now: t0 + .seconds(9))
        XCTAssertTrue(uApproval.changed)
        XCTAssertTrue(uApproval.enteredWaitingApproval)
        XCTAssertFalse(uApproval.completedTurnAfterBusy)
        XCTAssertTrue(uApproval.state.isWaitingApproval)

        // Exiting to shell clears busy & detected agent immediately
        _ = hysteresis.ingest(busy, now: t0 + .seconds(10))
        let uShell = hysteresis.ingest(shellExit, now: t0 + .seconds(11))
        XCTAssertTrue(uShell.changed)
        XCTAssertTrue(uShell.completedTurnAfterBusy)
        XCTAssertEqual(uShell.state, .idle)
        XCTAssertNil(hysteresis.detectedAgent)
    }

    func testPlainProseDoesNotFalsePositiveAsApproval() {
        let prose = TerminalScreenActivityProbe.analyzeViewport(
            text: "You can approve or deny requests in policy settings."
        )
        XCTAssertEqual(prose?.signal, TerminalScreenActivitySignal.none)
        XCTAssertEqual(prose?.activity, .idle)
    }
}
