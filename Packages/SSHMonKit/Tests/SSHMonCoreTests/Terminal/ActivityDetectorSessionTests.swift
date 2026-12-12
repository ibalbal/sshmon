// Signal-level ports of TerminalAIActivityStateTests+Sessions and
// ObservationAndActivitySnapshotTests. All deadlines use the injected clock.
import XCTest
@testable import SSHMonCore

final class ActivityDetectorSessionTests: XCTestCase {
    private var detector = ActivityDetector()
    private let start = ContinuousClock.now

    @discardableResult
    private func send(
        _ signal: TerminalSignal, _ milliseconds: Int, lines: [String] = [], alt: Bool = false, kitty: Bool = false
    ) -> TerminalActivity? {
        let screen = FakeTerminalScreenReader(
            visibleLines: lines, cursorRow: max(0, lines.count - 1),
            isAlternateScreen: alt, isCursorHidden: kitty, hasKittyKeyboardFlags: kitty
        )
        return detector.handle(signal, screen: screen, now: start + .milliseconds(milliseconds))
    }

    private func open(_ command: String) {
        XCTAssertEqual(send(.link(.attached(resumed: false)), 0), .idlePrompt)
        send(.userInput(.enter), 10, lines: ["deploy@host:~/repo$ \(command)"])
    }

    func testCodexTurnAcrossSplitSynchronizedFrameApprovalAndExit() {
        open("codex")
        XCTAssertEqual(detector.lastObservedActivityState, .interactiveIdle)
        let idle = ["› ", "  ? for shortcuts                     100% context left"]
        let busy = ["• Working (1s • esc to interrupt)"] + idle
        XCTAssertNil(send(.probeTick, 320, lines: idle, kitty: true))
        XCTAssertEqual(send(.userInput(.enter), 400, lines: ["› 排查 SSH 延迟与状态闪烁"]), .runningCommand)
        XCTAssertNil(send(.probeTick, 800, lines: busy, kitty: true))
        XCTAssertNil(send(.probeTick, 1500, lines: busy, kitty: true))
        XCTAssertNil(send(.synchronizedOutput(true), 1600))
        XCTAssertNil(send(.probeTick, 5500))
        XCTAssertNil(send(.synchronizedOutput(false), 5600))
        XCTAssertNil(send(.probeTick, 5800, lines: busy, kitty: true))
        let approval = [
            "Would you like to run the following command?", "$ swift test", "› 1. Yes, proceed (y)",
            "  2. No (esc)", "Press enter to confirm or esc to cancel"
        ]
        XCTAssertEqual(send(.probeTick, 6200, lines: approval, kitty: true), .waitingApproval)
        XCTAssertEqual(detector.lastNotificationTrigger, .enteredWaitingApproval)
        XCTAssertEqual(send(.probeTick, 6550, lines: busy, kitty: true), .runningCommand)
        XCTAssertNil(send(.probeTick, 6900, lines: idle, kitty: true))
        XCTAssertNil(send(.probeTick, 7900, lines: idle, kitty: true))
        XCTAssertEqual(send(.probeTick, 8150, lines: idle, kitty: true), .interactiveIdle)
        XCTAssertEqual(detector.lastNotificationTrigger, .completedBackgroundTurn)
        XCTAssertNil(send(.title("✳ Codex"), 8200))
        XCTAssertEqual(send(.probeTick, 8600, lines: ["deploy@host:~/repo$ "]), .idlePrompt)
    }

    func testClaudeAliasToolPauseFinalPaintAndGeminiApproval() {
        open("cc")
        XCTAssertEqual(detector.foregroundMode, .batchCommand)
        let idle = ["────────────────", "❯ ", "────────────────", "  ? for shortcuts"]
        XCTAssertEqual(send(.probeTick, 300, lines: idle, kitty: true), .interactiveIdle)
        XCTAssertNil(send(.title("✳ Claude Code"), 310))
        XCTAssertEqual(send(.userInput(.enter), 330, lines: ["❯ 重构终端状态机"]), .runningCommand)
        let thinking = ["✻ Tinkering… (esc to interrupt · 3s · ↑ 180 tokens)"] + idle
        XCTAssertNil(send(.probeTick, 980, lines: thinking, kitty: true))
        let tool = ["⏺ Bash(swift test)", "  ⎿  Running…"] + idle
        XCTAssertNil(send(.probeTick, 1630, lines: tool, kitty: true))
        XCTAssertEqual(send(.title("✳ 重构终端状态机"), 1750), .interactiveIdle)
        XCTAssertNil(send(.outputBatch(byteCount: 1536), 1870, kitty: true))
        XCTAssertNil(send(.probeTick, 1900, lines: tool, kitty: true))
        XCTAssertNil(send(.probeTick, 2200, lines: ["✻ Brewed for 24s"] + idle, kitty: true))
        XCTAssertEqual(send(.title("✦ Working... (sshmon)"), 2300), .runningCommand)
        XCTAssertNil(send(.probeTick, 2850, lines: ["⠋ Analyzing codebase... (esc to cancel, 8s)"], kitty: true))
        let approval = ["│ Allow execution of: 'npm test'? │", "│ ● 1. Yes, allow once │", "│ 3. No (esc) │"]
        XCTAssertEqual(send(.probeTick, 3200, lines: approval, kitty: true), .waitingApproval)
    }

    func testPreTypingBeforeCompletionThenExitAndEOF() {
        open("codex")
        send(.userInput(.enter), 100, lines: ["› fix race"])
        send(.probeTick, 400, lines: ["• Working (2s • esc to interrupt)"], kitty: true)
        send(.userInput(.typing), 700)
        send(.outputBatch(byteCount: 100), 760, kitty: true)
        let done = ["All done!", "› next question", "  ? for shortcuts                     95% context left"]
        XCTAssertNil(send(.probeTick, 780, lines: done, kitty: true))
        XCTAssertEqual(send(.probeTick, 2200, lines: done, kitty: true), .interactiveIdle)

        let prompt = ["deploy@echo-edge:~/repo$ "]
        send(.userInput(.typing), 2250)
        send(.userInput(.enter), 2260, lines: ["❯ /exit"])
        send(.outputBatch(byteCount: 43), 2300)
        XCTAssertEqual(send(.probeTick, 2640, lines: prompt), .idlePrompt)
        send(.userInput(.enter), 2800, lines: ["deploy@echo-edge:~/repo$ claude"])
        send(.userInput(.eof), 2900)
        send(.outputBatch(byteCount: 43), 2940)
        XCTAssertEqual(send(.probeTick, 3280, lines: prompt), .idlePrompt)
    }

    func testAlternateScreenInterruptCancelsOpenCodeButKeepsVimInTUI() {
        open("opencode")
        XCTAssertEqual(send(.alternateScreen(true), 30, alt: true), .interactiveTUI)
        XCTAssertEqual(send(.title("⠋ OC | Fix status bar"), 60, alt: true), .runningCommand)
        detector.applyProgressReport(busy: true, isExplicitRemove: false)
        XCTAssertTrue(detector.oscProgressBusy)
        XCTAssertEqual(send(.userInput(.interrupt), 80, alt: true), .interactiveIdle)
        XCTAssertNil(detector.titleLeaseDeadline)
        XCTAssertFalse(detector.oscProgressBusy)
        XCTAssertEqual(send(.alternateScreen(false), 100), .idlePrompt)
        send(.userInput(.enter), 200, lines: ["deploy@host:~/repo$ vim"])
        XCTAssertEqual(send(.alternateScreen(true), 230, alt: true), .interactiveTUI)
        XCTAssertNil(send(.userInput(.interrupt), 250, alt: true))
        XCTAssertNil(send(.probeTick, 500, lines: ["• Working (1s • esc to interrupt)"], alt: true))
        XCTAssertEqual(detector.lastObservedActivityState, .interactiveTUI)
    }

    func testActivityStateMachineSnapshotAcrossShellBatchInteractiveTUIAndCompletion() {
        XCTAssertEqual(detector.lastObservedActivityState, .unstarted)
        XCTAssertEqual(send(.link(.attached(resumed: false)), 0), .idlePrompt)
        XCTAssertEqual(send(.semanticMark(.commandExecuted), 10), .runningCommand)
        detector.applyProgressReport(busy: true, isExplicitRemove: false)
        XCTAssertTrue(detector.oscProgressBusy)
        XCTAssertEqual(send(.semanticMark(.commandFinished(exitCode: 0)), 30), .idlePrompt)
        XCTAssertFalse(detector.oscProgressBusy)
        XCTAssertEqual(send(.userInput(.enter), 40, lines: ["deploy@host:~$ claude"]), .interactiveIdle)
        XCTAssertEqual(send(.title("⠋ 修复连接池"), 50), .runningCommand)
        XCTAssertEqual(send(.title("✳ 修复连接池"), 60), .interactiveIdle)
        XCTAssertEqual(detector.lastNotificationTrigger, .completedBackgroundTurn)
        XCTAssertEqual(send(.title("⠋ 正在生成代码"), 70), .runningCommand)
        XCTAssertEqual(send(.userInput(.interrupt), 80), .interactiveIdle)
        XCTAssertEqual(send(.alternateScreen(true), 90, alt: true), .interactiveTUI)
        XCTAssertEqual(send(.alternateScreen(false), 100), .idlePrompt)
    }

    func testReconnectPreservesRunningCommandOnlyOnResumeAndTitleExpiresOnTick() {
        open("claude")
        XCTAssertEqual(detector.screenProbeInterval, .milliseconds(250))
        XCTAssertEqual(send(.title("⠋ Work"), 50), .runningCommand)
        XCTAssertEqual(send(.link(.daemonRestarting), 80), .connecting)
        XCTAssertNil(send(.link(.reconnecting), 100))
        XCTAssertEqual(send(.link(.attached(resumed: true)), 200), .runningCommand)
        XCTAssertNil(send(.probeTick, 14750))
        XCTAssertEqual(send(.probeTick, 15050), .interactiveIdle)
        XCTAssertEqual(send(.title("⠋ Work"), 15100), .runningCommand)
        XCTAssertEqual(send(.link(.shellReplaced), 15200), .idlePrompt)
        XCTAssertEqual(send(.link(.ended(exitCode: 1)), 15300), .abnormal)
    }

    // TerminalAICLIProtocolTests.testAICLIOrthogonalActivityStateMachineUnreadCompletionAndSilentBatchCommands
    func testSpinnerChangesEmptyTitleAndSilentBatchUntilOSC7() {
        open("claude")
        XCTAssertEqual(send(.title("◐ Fix auth bug"), 20), .runningCommand)
        XCTAssertNil(send(.title("◑ Fix auth bug"), 30))
        XCTAssertEqual(send(.title("✳ Fix auth bug"), 40), .interactiveIdle)
        XCTAssertEqual(detector.lastNotificationTrigger, .completedBackgroundTurn)
        XCTAssertNil(send(.title("user@host:"), 50))
        let hidden = FakeTerminalScreenReader(isCursorHidden: true)
        XCTAssertNil(detector.handle(.title("  "), screen: hidden, now: start + .milliseconds(60)))
        XCTAssertEqual(send(.title(""), 70), .idlePrompt)
        XCTAssertEqual(send(.title("◇ Ready (sshmon)"), 80), .interactiveIdle)
        XCTAssertEqual(send(.title("✦ Thinking"), 90), .runningCommand)
        XCTAssertEqual(send(.title("◇ Ready (sshmon)"), 100), .interactiveIdle)
        XCTAssertEqual(send(.title(""), 110), .idlePrompt)
        XCTAssertEqual(send(.userInput(.enter), 120, lines: ["deploy@prod:~$ sleep 10"]), .runningCommand)
        XCTAssertNil(send(.outputBatch(byteCount: 10), 130))
        XCTAssertNil(send(.probeTick, 1430, lines: ["sleep 10"]))
        XCTAssertEqual(detector.lastObservedActivityState, .runningCommand)
        XCTAssertEqual(send(.workingDirectory(URL(fileURLWithPath: "/home/deploy")), 1450), .idlePrompt)
    }

    func testReplacementCannotReuseTheOldScreenBeforeNewOutput() {
        open("claude")
        let approval = ["Permission required"]
        XCTAssertEqual(send(.probeTick, 300, lines: approval), .waitingApproval)
        XCTAssertEqual(send(.link(.shellReplaced), 400), .idlePrompt)
        XCTAssertNil(send(.probeTick, 650, lines: approval))
        XCTAssertNil(send(.outputBatch(byteCount: 0), 700))
        XCTAssertNil(send(.probeTick, 900, lines: approval))
        XCTAssertNil(send(.outputBatch(byteCount: 40), 950))
        XCTAssertEqual(send(.probeTick, 1150, lines: approval), .waitingApproval)
    }

    func testSnapshotUsesLastTwelveNonEmptyRowsAndOriginalCursorPosition() {
        let screen = FakeTerminalScreenReader(
            visibleLines: (0..<15).map(String.init) + ["", "  "], cursorRow: 12
        )
        let frame = ActivityDetector.snapshot(screen)
        XCTAssertEqual(frame.bottomLines, (3..<15).map(String.init))
        XCTAssertEqual(frame.cursorLineIndex, 9)
        XCTAssertEqual(frame.cursorColumn, 2)
    }
}
