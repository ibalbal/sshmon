import AppKit
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

@MainActor
final class TerminalTrailingProbeTests: XCTestCase {
    func testThrottledInteractiveCLIPromptReturnResolvesWithin150msDuringPhase2DwellAndEchoDoesNotBumpActivity() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "trailing-probe", host: "demo.invalid", username: "deploy")
        let session = SSHTerminalSession(server: server, isDemo: true, appearanceStore: makeTestAppearanceStore())
        defer { session.stop() }
        session.terminal.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        session.refreshDimensions()
        session.showPreview()

        func feedLive(_ text: String) {
            session.terminal.receiveInProcessOutput(Array(text.utf8))
        }

        // Enter interactive CLI, submit a turn, and push `streamQuietTask` into Phase 2 (3,500ms dwell)
        // with neutral streaming output (neither `.aiBusy` nor `.aiIdlePrompt`).
        session.recordSubmittedCommandLine("deploy@trailing-probe:~/repo$ claude")
        XCTAssertEqual(session.foregroundMode, .interactiveCLI)
        session.recordSubmittedCommandLine("❯ run streaming task")
        feedLive("\u{1b}[2J\u{1b}[H\u{1b}[?25h" + String(repeating: "streaming chunk ", count: 35) + "\r\n")
        XCTAssertTrue(session.activityMachine.isStreamingOutput || session.activityMachine.hasPendingInteractiveSubmit)
        XCTAssertNotNil(session.streamQuietTask)
        // Wait past Phase 1 (250ms) so `streamQuietTask` is actively sleeping inside Phase 2 (3,500ms dwell).
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertNotNil(session.streamQuietTask, "streamQuietTask should be sleeping in Phase 2 dwell")

        // Verify a throttled keystroke echo with TUI modes off does NOT bump `lastOutputActivityAt`.
        // Note Phase 1 already probed ~70ms ago, so wait 50ms to ensure the next probe runs unthrottled.
        try await Task.sleep(for: .milliseconds(50))
        feedLive("x") // Runs unthrottled probe (>100ms since Phase 1 probe) and records fresh `lastScreenProbeAt`.
        let recordedActivityBeforeEcho = session.activityMachine.lastOutputActivityAt
        session.terminal.markUserTyping(.now)
        feedLive("y") // Small echo within 100ms probe window -> throttled!
        XCTAssertEqual(
            session.activityMachine.lastOutputActivityAt,
            recordedActivityBeforeEcho,
            "Throttled ignored keystroke echo must not advance lastOutputActivityAt or extend busy dwell"
        )
        XCTAssertNotNil(session.streamQuietTask, "streamQuietTask must still be sleeping inside Phase 2 dwell")

        // Immediately emit a shell prompt return inside the same 100ms throttle window while `streamQuietTask`
        // is still sleeping in Phase 2 (3,500ms). The coalesced trailing probe must detect it within ~100-150ms.
        let exitSentAt = ContinuousClock.now
        feedLive("\u{1b}[2J\u{1b}[Hdeploy@trailing-probe:~/repo$ ")
        try await Task.sleep(for: .milliseconds(150))
        let elapsed = ContinuousClock.now - exitSentAt

        XCTAssertEqual(
            session.foregroundMode,
            .shellPrompt,
            "Throttled prompt return must trigger trailing probe promptly (\(elapsed)) instead of waiting for 3.5s Phase 2 dwell"
        )
        XCTAssertEqual(session.tabActivityState, .idlePrompt)
    }
}
