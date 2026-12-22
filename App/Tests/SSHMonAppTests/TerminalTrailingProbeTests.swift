import AppKit
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

@MainActor
final class TerminalTrailingProbeTests: XCTestCase {
    func testThrottledInteractiveCLIPromptReturnResolvesPromptlyAndEchoDoesNotBumpActivity() async throws {
        _ = NSApplication.shared
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 5, observedAt: Date())
        let service = FakeConnectionService(defaultRoute: route)
        let server = ServerDefinition(name: "trailing-probe", host: "127.0.0.1", username: "deploy")
        let session = SSHTerminalSession(
            server: server,
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        defer { session.stop() }
        session.terminal.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
        session.refreshDimensions()

        let pty = try await openAirTTYTestTerminal(session, using: service, route: route)
        let core = try XCTUnwrap(session.core)

        // Enter interactive CLI and submit a turn via real core parser + input path.
        pty.emitOutput("\u{1b}[2J\u{1b}[Hdeploy@trailing-probe:~/repo$ claude")
        try await waitForAirTTYTerminalOutput(session, containing: "claude")
        core.send(.key(TerminalKeyEvent(key: .functional(.enter), text: "\r")))
        try await waitForAirTTYTerminalState("interactive CLI entered") {
            session.tabActivityState == .interactiveIdle
        }

        pty.emitOutput("\u{1b}[2J\u{1b}[H\u{1b}[?25l\u{1b}[>1u❯ run streaming task")
        try await waitForAirTTYTerminalOutput(session, containing: "run streaming task")
        core.send(.key(TerminalKeyEvent(key: .functional(.enter), text: "\r")))
        pty.emitOutput("\u{1b}[2J\u{1b}[H\u{1b}[?25h" + String(repeating: "streaming chunk ", count: 35) + "\r\n")
        try await waitForAirTTYTerminalState("streaming turn running") {
            session.tabActivityState == .runningCommand
        }

        // Verify ignored keystroke echo does NOT advance lastOutputActivityAt on ActivityDetector.
        var detector = ActivityDetector()
        let t0 = ContinuousClock.now
        detector.foregroundMode = .interactiveCLI
        detector.enteredInteractiveCLISession = true
        detector.lastOutputActivityAt = t0
        let echo = detector.evaluateOutputBurst(
            byteCount: 1,
            alternateScreen: false,
            hasKittyFlags: false,
            lastUserTypingAt: t0 + .milliseconds(40),
            now: t0 + .milliseconds(80)
        )
        XCTAssertTrue(echo.ignoredKeystrokeEcho)
        XCTAssertEqual(
            detector.lastOutputActivityAt,
            t0,
            "Ignored keystroke echo must not advance lastOutputActivityAt or extend busy dwell"
        )

        // Emit shell prompt return with TUI modes off: core's trailing probe resolves to .idlePrompt
        // well before the 3.5s quiet dwell.
        let exitSentAt = ContinuousClock.now
        pty.emitOutput("\u{1b}[<u\u{1b}[?25h\u{1b}[2J\u{1b}[Hdeploy@trailing-probe:~/repo$ ")
        try await waitForAirTTYTerminalState("shell prompt return resolved promptly", timeout: .seconds(2)) {
            session.tabActivityState == .idlePrompt
        }
        let elapsed = ContinuousClock.now - exitSentAt
        XCTAssertLessThan(
            elapsed,
            .milliseconds(2_000),
            "Prompt return must resolve promptly (\(elapsed)) instead of waiting for 3.5s quiet dwell"
        )
    }
}
