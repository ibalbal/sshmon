import AppKit
import Observation
import XCTest
@testable import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class ObservationAndActivitySnapshotTests: XCTestCase {

    private final class FlagBox: @unchecked Sendable {
        var count = 0
    }

    @MainActor
    func testHostConnectionStateIsIsolatedFromSteady1HzTelemetryUpdates() {
        let server = ServerDefinition(name: "obs-host", host: "10.0.0.12", username: "root")
        let state = HostState(server: server, isDemo: false)
        let baseDate = Date()

        func makeSnapshot(seq: Int64, cpu: Double) -> LinuxMetricsSnapshot {
            let status = LinuxModuleStatus(.available, sampledAt: baseDate.addingTimeInterval(Double(seq)))
            return LinuxMetricsSnapshot(
                receivedAt: baseDate.addingTimeInterval(Double(seq)),
                serverUptime: 100 + Double(seq),
                sequence: seq,
                host: nil,
                cpu: LinuxCPUUsage(overallPercent: cpu, perCore: [:], loadAverages: [0.3, 0.2, 0.1]),
                memory: LinuxMemoryUsage(
                    totalBytes: 8_589_934_592,
                    availableBytes: 4_294_967_296,
                    usedBytes: 4_294_967_296,
                    swapTotalBytes: 0,
                    swapUsedBytes: 0,
                    cachedBytes: 0
                ),
                networks: [],
                disks: [],
                volumes: [],
                temperatures: [],
                processes: [],
                containers: [],
                modules: ["cpu": status, "memory": status]
            )
        }

        // First frame transitions connection state into steady monitoring.
        state.apply(makeSnapshot(seq: 1, cpu: 12.5))

        let connectionInvalidations = FlagBox()
        withObservationTracking {
            _ = state.connecting
            _ = state.isMonitoring
            _ = state.connectionMessage
            _ = state.alertMessage
            _ = state.preferences.width
        } onChange: {
            connectionInvalidations.count += 1
        }

        let telemetryInvalidations = FlagBox()
        withObservationTracking {
            _ = state.snapshot?.cpu?.overallPercent
            _ = state.cpuHistory.count
        } onChange: {
            telemetryInvalidations.count += 1
        }

        for tick in 2...12 {
            state.apply(makeSnapshot(seq: Int64(tick), cpu: Double(tick)))
        }

        XCTAssertEqual(
            connectionInvalidations.count,
            0,
            "Steady 1 Hz HostTelemetry updates must not invalidate HostConnectionState observers"
        )
        XCTAssertEqual(
            telemetryInvalidations.count,
            1,
            "HostTelemetry observers must be notified when snapshot/sparkline data updates"
        )

        // Conversely, mutating low-frequency alert state must notify HostConnectionState without firing HostTelemetry.
        let telemetryAfterAlert = FlagBox()
        withObservationTracking {
            _ = state.snapshot?.cpu?.overallPercent
        } onChange: {
            telemetryAfterAlert.count += 1
        }
        state.alertMessage = "CPU 超过阈值"
        XCTAssertEqual(connectionInvalidations.count, 1)
        XCTAssertEqual(telemetryAfterAlert.count, 0)
    }

    @MainActor
    func testTerminalTabStateIsIsolatedFromViewportScrollAndLatencyUpdates() {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "tab-obs", host: "demo.invalid", username: "deploy")
        let session = SSHTerminalSession(server: server, isDemo: true, presenter: AuthenticationPresenter())
        session.showPreview()

        let tabChipInvalidations = FlagBox()
        withObservationTracking {
            _ = session.tabActivityState
            _ = session.tabDisplayLabel()
            _ = session.hasUnreadOutput
            _ = session.hasCompletedUnreadTask
            _ = session.bellActive
        } onChange: {
            tabChipInvalidations.count += 1
        }

        // Viewport scrollback, text selection, and RTT updates must NOT invalidate TerminalTabChip observers.
        session.terminal.viewportChanged?(24, true)
        session.terminal.selectionDidChange?(true)
        session.setSimulatedLatencyForTesting(37)
        XCTAssertEqual(session.historyOffset, 24)
        XCTAssertTrue(session.hasNewOutput)
        XCTAssertTrue(session.canCopy)
        XCTAssertEqual(session.latencyMilliseconds, 37)
        XCTAssertEqual(
            tabChipInvalidations.count,
            0,
            "Viewport scroll, selection, and RTT probe updates must not invalidate TerminalTabChip observers"
        )

        // Updating active command / foreground mode MUST notify TerminalTabChip observers.
        session.recordSubmittedCommandLine("deploy@tab-obs:~$ htop")
        XCTAssertEqual(tabChipInvalidations.count, 1)
    }

    @MainActor
    func testActivityStateMachineSnapshotAcrossShellBatchInteractiveTUIAndCompletion() {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "activity-snap", host: "demo.invalid", username: "deploy")
        let session = SSHTerminalSession(server: server, isDemo: true, presenter: AuthenticationPresenter())

        // 1. Unstarted idle state
        XCTAssertEqual(session.tabActivityState, .unstarted)
        XCTAssertEqual(session.tabActivitySubtitle, "尚未连接")

        // 2. Demo preview -> idlePrompt
        session.showPreview()
        session.isPresented = false
        XCTAssertEqual(session.tabActivityState, .idlePrompt)
        XCTAssertEqual(session.foregroundMode, .shellPrompt)

        // 3. Batch command via OSC 133;C and progress report -> runningCommand -> OSC 9;4 remove -> unread completion
        session.terminal.feed(text: "\u{1b}]133;C\u{07}")
        XCTAssertEqual(session.foregroundMode, .batchCommand)
        XCTAssertEqual(session.tabActivityState, .runningCommand)

        session.terminal.progressReportReceived?(Terminal.ProgressReport(state: .indeterminate, progress: nil))
        XCTAssertTrue(session.oscProgressBusy)
        XCTAssertEqual(session.tabActivityState, .runningCommand)

        session.terminal.feed(text: "\u{1b}]133;D;0\u{07}")
        XCTAssertEqual(session.foregroundMode, .shellPrompt)
        XCTAssertEqual(session.tabActivityState, .idlePrompt)

        // Background explicit busy -> idle completion marks hasCompletedUnreadTask when not presented
        session.recordSubmittedCommandLine("deploy@activity-snap:~$ claude")
        XCTAssertEqual(session.foregroundMode, .interactiveCLI)
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)

        session.setTerminalTitle(source: session.terminal, title: "⠋ 修复连接池")
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        XCTAssertEqual(session.activeCommand, "修复连接池")
        XCTAssertFalse(session.hasCompletedUnreadTask)

        session.setTerminalTitle(source: session.terminal, title: "✳ 修复连接池")
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)
        XCTAssertTrue(session.hasCompletedUnreadTask)

        session.markRead()
        XCTAssertFalse(session.hasCompletedUnreadTask)

        // 4. Ctrl-C in interactiveCLI stops busy hint without dropping back to shellPrompt
        session.setTerminalTitle(source: session.terminal, title: "⠋ 正在生成代码")
        XCTAssertEqual(session.tabActivityState, .runningCommand)
        session.terminal.interruptSent?()
        XCTAssertEqual(session.foregroundMode, .interactiveCLI)
        XCTAssertEqual(session.tabActivityState, .interactiveIdle)

        // 5. Alternate screen TUI transitions cleanly in and out
        session.terminal.alternateScreenChanged?(true)
        XCTAssertEqual(session.tabActivityState, .interactiveTUI)
        XCTAssertEqual(session.foregroundMode, .alternateScreen)

        session.terminal.alternateScreenChanged?(false)
        XCTAssertEqual(session.tabActivityState, .idlePrompt)
        XCTAssertEqual(session.foregroundMode, .shellPrompt)
    }

    func testPureTerminalActivityStateMachineValueTransitionsAndEchoFiltering() {
        var machine = TerminalActivityStateMachine()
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
                isPresented: false,
                now: t0 + .seconds(1)
            )
        )

        // Completing after >= 800ms while not presented signals unread task completion
        machine.isStreamingOutput = false
        let markCompleted = machine.reconcileTransition(
            status: .connected,
            hasStarted: true,
            isPresented: false,
            now: t0 + .seconds(2)
        )
        XCTAssertTrue(markCompleted)
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .interactiveIdle)
    }

    @MainActor
    func testMultiHostStripControllerHasZeroIdleTimerAndActivatesOnlyForTransitionsOrCarousel() throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let firstID = try XCTUnwrap(model.servers.first?.id)
        let strip = MultiHostStripController(model: model)
        defer { strip.shutdown() }

        // Place dock far off any typical cursor location so initial presence is deterministically outside.
        strip.panel.setFrameOrigin(CGPoint(x: -9_000, y: -9_000))
        strip.show()
        strip.session.dismiss()
        strip.session.pointer(dock: false, preview: false)
        strip.reconcileTimerSchedule()

        XCTAssertTrue(strip.session.preferences.expanded)
        XCTAssertFalse(
            strip.hasActiveTimerForTesting,
            "Expanded idle monitor dock must have zero active polling timers"
        )

        // Hovering a row schedules a pending 0.25s transition -> short transition timer activates.
        strip.session.hover(firstID, entered: true)
        XCTAssertTrue(strip.session.interaction.hasPendingTransition)
        XCTAssertTrue(strip.hasActiveTimerForTesting)
        XCTAssertEqual(strip.activeTimerIntervalForTesting ?? 0, 0.05, accuracy: 0.01)

        // Leaving before hover delay cancels pending transition -> timer immediately stops.
        strip.session.hover(firstID, entered: false)
        XCTAssertFalse(strip.session.interaction.hasPendingTransition)
        XCTAssertFalse(strip.hasActiveTimerForTesting)

        // Collapsed dock with carousel enabled and >= 2 servers schedules a carousel timer (~5s, NOT 0.45s polling).
        var collapsedPrefs = model.dockPreferences
        collapsedPrefs.expanded = false
        collapsedPrefs.carouselEnabled = true
        collapsedPrefs.carouselInterval = 5.0
        strip.session.configure(ids: model.servers.map(\.id), preferences: collapsedPrefs)
        strip.session.pointer(dock: false, preview: false)
        strip.reconcileTimerSchedule()
        XCTAssertTrue(strip.hasActiveTimerForTesting)
        XCTAssertGreaterThan(
            strip.activeTimerIntervalForTesting ?? 0,
            1.0,
            "Carousel timer must wake at carouselInterval (~5s), not 0.45s polling"
        )

        // Disabling carousel stops the timer completely.
        collapsedPrefs.carouselEnabled = false
        strip.session.configure(ids: model.servers.map(\.id), preferences: collapsedPrefs)
        strip.reconcileTimerSchedule()
        XCTAssertFalse(strip.hasActiveTimerForTesting)
    }
}
