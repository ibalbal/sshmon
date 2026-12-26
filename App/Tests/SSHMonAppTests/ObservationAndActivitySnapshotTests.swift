import SSHMonShared
import AppKit
import Observation
import SSHMonTestSupport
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
        let state = HostState(server: server, isDemo: false, defaults: .init())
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
    func testTerminalTabStateIsIsolatedFromViewportScrollAndLatencyUpdates() async throws {
        _ = NSApplication.shared
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 12, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        let server = ServerDefinition(name: "tab-obs", host: "127.0.0.1", username: "deploy")
        let session = SSHTerminalSession(
            server: server,
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        defer { session.stop() }
        let pty = try await openAirTTYTestTerminal(session, using: service, route: route)

        let core = try XCTUnwrap(session.core)
        pty.emitOutput((1...100).map { "row-\($0)\r\n" }.joined())
        _ = try await waitForAirTTYTerminalOutput(session, containing: "row-100")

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
        // New output is intentionally absent: a line of output changes tab activity, which the chip shows.
        core.scroll(.lines(-24))
        session.terminal.selectionDidChange?(true)
        await service.emitRouteUpdate(.init(kind: .direct, engine: .sshcore, rttMs: 37, observedAt: .now), forSession: pty.sessionID)
        session.sessionSnapshot = .init(route: .init(kind: .direct, rttMs: 37, observedAt: .now), state: .connected)
        XCTAssertEqual(session.terminal.scrollbackDistance, 24)
        XCTAssertEqual(core.historyOutputCount, 0)
        XCTAssertTrue(session.host.overlay.canCopy)
        XCTAssertEqual(session.latencyMilliseconds, 37)
        XCTAssertEqual(
            tabChipInvalidations.count,
            0,
            "Viewport scroll, selection, and RTT probe updates must not invalidate TerminalTabChip observers"
        )

        // Updating active command / activity via core MUST notify TerminalTabChip observers.
        let activityInvalidations = FlagBox()
        withObservationTracking {
            _ = session.tabActivityState
            _ = session.tabDisplayLabel()
            _ = session.hasUnreadOutput
            _ = session.hasCompletedUnreadTask
            _ = session.bellActive
        } onChange: {
            activityInvalidations.count += 1
        }
        pty.emitOutput("\u{1b}]133;C\u{07}\u{1b}]0;htop\u{07}")
        try await waitForAirTTYTerminalState("tab activity updated") {
            session.tabActivityState == .runningCommand && session.activeCommand == "htop"
        }
        XCTAssertGreaterThanOrEqual(activityInvalidations.count, 1)
    }

    @MainActor
    func testActivityStateMachineSnapshotAcrossShellBatchInteractiveTUIAndCompletion() async throws {
        _ = NSApplication.shared
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 6, observedAt: .now)
        let service = FakeConnectionService(defaultRoute: route)
        let server = ServerDefinition(name: "activity-snap", host: "127.0.0.1", username: "deploy")
        let session = SSHTerminalSession(
            server: server,
            isDemo: false,
            connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        defer { session.stop() }

        // 1. Unstarted idle state
        XCTAssertEqual(session.tabActivityState, .unstarted)
        XCTAssertEqual(session.tabActivitySubtitle, "尚未连接")

        // 2. Live connected -> idlePrompt
        let pty = try await openAirTTYTestTerminal(session, using: service, route: route)
        let core = try XCTUnwrap(session.core)
        session.isPresented = false
        try await waitForAirTTYTerminalState("idle prompt") { session.tabActivityState == .idlePrompt }

        // 3. Batch command via OSC 133;C and OSC 9;4 progress report -> runningCommand -> OSC 133;D;0 -> idlePrompt
        pty.emitOutput("\u{1b}]133;C\u{07}\u{1b}]9;4;3;0\u{07}")
        try await waitForAirTTYTerminalState("batch command running") { session.tabActivityState == .runningCommand }

        pty.emitOutput("\u{1b}]9;4;0;0\u{07}\u{1b}]133;D;0\u{07}")
        try await waitForAirTTYTerminalState("batch command finished") { session.tabActivityState == .idlePrompt }

        // Background explicit busy -> idle completion marks hasCompletedUnreadTask when not presented
        session.markRead()
        pty.emitOutput("\u{1b}[2J\u{1b}[Hdeploy@activity-snap:~$ claude")
        try await waitForAirTTYTerminalOutput(session, containing: "claude")
        core.send(.key(TerminalKeyEvent(key: .functional(.enter), text: "\r")))
        try await waitForAirTTYTerminalState("interactive CLI entered") { session.tabActivityState == .interactiveIdle }

        pty.emitOutput("\u{1b}]0;⠋ 修复连接池\u{07}")
        try await waitForAirTTYTerminalState("AI busy title") {
            session.tabActivityState == .runningCommand && session.activeCommand == "修复连接池"
        }
        XCTAssertFalse(session.hasCompletedUnreadTask)

        pty.emitOutput("\u{1b}]0;✳ 修复连接池\u{07}")
        try await waitForAirTTYTerminalState("AI completed title") {
            session.tabActivityState == .interactiveIdle && session.hasCompletedUnreadTask
        }

        session.markRead()
        XCTAssertFalse(session.hasCompletedUnreadTask)

        // 4. Ctrl-C in interactiveCLI stops busy hint without dropping back to shellPrompt
        pty.emitOutput("\u{1b}]0;⠋ 正在生成代码\u{07}")
        try await waitForAirTTYTerminalState("AI generating") { session.tabActivityState == .runningCommand }
        core.send(.key(TerminalKeyEvent(key: .unicode(UInt32(UnicodeScalar("c").value)), modifiers: [.ctrl])))
        try await waitForAirTTYTerminalState("AI interrupted") { session.tabActivityState == .interactiveIdle }

        // 5. Alternate screen TUI transitions cleanly in and out
        pty.emitOutput("\u{1b}[?1049h\u{1b}[2J\u{1b}[H")
        try await waitForAirTTYTerminalState("alt screen TUI") {
            session.tabActivityState == .interactiveTUI && session.inAlternateScreen
        }

        pty.emitOutput("\u{1b}[?1049l")
        try await waitForAirTTYTerminalState("exit alt screen") {
            session.tabActivityState == .idlePrompt && !session.inAlternateScreen
        }
    }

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

        // Completing after >= 800ms signals unread task completion
        machine.isStreamingOutput = false
        let markCompleted = machine.reconcileTransition(
            status: .connected,
            hasStarted: true,
            now: t0 + .seconds(2)
        )
        XCTAssertTrue(markCompleted)
        XCTAssertEqual(machine.resolveActivityState(status: .connected, hasStarted: true), .interactiveIdle)
    }

    @MainActor
    func testServerSidebarUsesOneWindowAndStartsCollapsedWithoutPolling() {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let environment = ControlledMonitorDockEnvironment(pointer: CGPoint(x: -9_000, y: -9_000))
        let strip = MultiHostStripController(model: model, environment: environment)
        defer { strip.shutdown() }

        strip.show()
        let originalWindow = strip.panel.windowNumber
        XCTAssertTrue(strip.panel.isVisible)
        XCTAssertFalse(strip.edge.drawerOpen)
        XCTAssertFalse(strip.edge.presentation.mountsDrawer)
        XCTAssertEqual(strip.panel.frame.width, strip.edge.handleFrame.width, accuracy: 0.5)
        XCTAssertFalse(strip.hasActiveTimerForTesting)

        strip.revealDrawer(focus: false, animated: false)
        XCTAssertTrue(strip.edge.drawerOpen)
        XCTAssertEqual(strip.panel.windowNumber, originalWindow)
        XCTAssertEqual(strip.panel.frame.width, strip.edge.drawerFrame.width + strip.edge.handleFrame.width, accuracy: 0.5)
        XCTAssertFalse(strip.preview.isVisible)
        XCTAssertFalse(strip.hasActiveTimerForTesting)
    }

    @MainActor
    func testSidebarShortcutKeepsTheHandleVisibleAndDoesNotRestoreDetachedWindows() throws {
        _ = NSApplication.shared
        let testDefaults = AirTTYPreferences()

        let model = AppModel(isDemo: true, storage: .memory(defaults: testDefaults))
        let id = try XCTUnwrap(model.servers.first?.id)
        model.detachedHostIDs.insert(id)
        model.showInitialPanels()
        defer {
            model.strip?.shutdown()
            model.workbenchWindows.forEach { $0.detachAndClose() }
        }

        // Fresh install defaults stripVisible = false, clears retired detachedHostIDs, and opens WorkbenchWindow.
        XCTAssertFalse(model.stripVisible)
        XCTAssertTrue(model.detachedHostIDs.isEmpty)
        XCTAssertFalse(model.workbenchWindows.isEmpty)

        model.toggleServerSidebar()
        let strip = try XCTUnwrap(model.strip)
        XCTAssertTrue(strip.edge.drawerOpen)
        model.toggleServerSidebar()
        XCTAssertFalse(strip.edge.drawerOpen)
        XCTAssertTrue(model.stripVisible)
        XCTAssertTrue(strip.panel.isVisible)
    }

    @MainActor
    func testEdgeDockHoverRevealsAndRetractsWithoutClosingPinnedDetail() throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let outside = CGPoint(x: -9_000, y: -9_000)
        let environment = ControlledMonitorDockEnvironment(pointer: outside, reduceMotion: false)
        let strip = MultiHostStripController(model: model, environment: environment)
        defer { strip.shutdown() }
        strip.show()
        let originalWindow = strip.panel.windowNumber

        environment.pointer = CGPoint(x: strip.edge.handleFrame.midX, y: strip.edge.handleFrame.midY)
        strip.edge.pointerChanged()
        XCTAssertFalse(strip.edge.drawerOpen, "A pointer passing the edge must not reveal immediately.")
        environment.advance(by: 0.064)
        XCTAssertFalse(strip.edge.drawerOpen, "Drawer must remain collapsed before the 65ms reveal dwell elapses.")
        environment.advance(by: 0.001)
        XCTAssertTrue(strip.edge.drawerOpen)
        XCTAssertTrue(strip.edge.isAnimating)
        environment.advance(by: 0.17)
        XCTAssertFalse(strip.edge.isAnimating)
        XCTAssertTrue(strip.panel.isVisible)
        XCTAssertEqual(strip.panel.frame.width, strip.edge.geometry.expandedFrame.width, accuracy: 0.5)

        environment.pointer = CGPoint(x: strip.panel.frame.midX, y: strip.panel.frame.midY)
        strip.edge.pointerChanged()
        environment.advance(by: 0.44)
        XCTAssertTrue(strip.edge.drawerOpen)

        let id = try XCTUnwrap(model.servers.first?.id)
        strip.session.open(id)
        environment.pointer = outside
        strip.syncPointerFromCurrentMouseLocation()
        environment.advance(by: 0.37)
        XCTAssertTrue(strip.edge.drawerOpen, "Drawer must stay open before the 380ms retract delay elapses.")
        environment.advance(by: 0.20)
        XCTAssertFalse(strip.edge.drawerOpen)
        XCTAssertFalse(strip.edge.isAnimating)
        XCTAssertTrue(strip.panel.isVisible)
        XCTAssertFalse(strip.edge.presentation.mountsDrawer)
        XCTAssertEqual(strip.panel.windowNumber, originalWindow)
        XCTAssertEqual(strip.panel.frame.width, strip.edge.handleFrame.width, accuracy: 0.5)
        XCTAssertEqual(strip.session.previewID, id)
    }

    @MainActor
    func testSidebarRowHoverPreviewsAndAllowsMovingIntoMonitoring() throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let outside = CGPoint(x: -9_000, y: -9_000)
        let environment = ControlledMonitorDockEnvironment(pointer: outside, reduceMotion: false)
        let strip = MultiHostStripController(model: model, environment: environment)
        defer { strip.shutdown() }

        strip.show()
        environment.pointer = CGPoint(x: strip.edge.handleFrame.midX, y: strip.edge.handleFrame.midY)
        strip.edge.pointerChanged()
        environment.advance(by: 0.065)
        XCTAssertTrue(strip.edge.drawerOpen)
        environment.advance(by: 0.17)
        XCTAssertFalse(strip.edge.isAnimating)
        XCTAssertEqual(strip.panel.frame.width, strip.edge.geometry.expandedFrame.width, accuracy: 0.5)

        let host = try XCTUnwrap(model.servers.first?.id)
        environment.pointer = CGPoint(x: strip.edge.drawerFrame.midX, y: strip.edge.drawerFrame.midY)
        strip.syncPointerFromCurrentMouseLocation()
        strip.session.hoverServer(host, entered: true)
        environment.advance(by: 0.119)
        XCTAssertNil(strip.session.previewID, "Hover preview must wait for the 120ms dwell before presenting.")
        environment.advance(by: 0.002)
        XCTAssertEqual(strip.session.previewID, host)
        XCTAssertTrue(strip.preview.isVisible)
        XCTAssertFalse(strip.session.held)
        XCTAssertFalse(strip.session.workspaceExpanded)

        let bridge = try XCTUnwrap(MultiHostStripController.bridgeCorridor(between: strip.edge.drawerFrame, and: strip.preview.frame))
        let sharedY = strip.edge.drawerFrame.intersection(
            CGRect(x: strip.edge.drawerFrame.minX, y: strip.preview.frame.minY,
                   width: strip.edge.drawerFrame.width, height: strip.preview.frame.height)
        ).midY
        strip.session.hoverServer(host, entered: false)
        environment.pointer = CGPoint(x: bridge.midX, y: sharedY)
        strip.syncPointerFromCurrentMouseLocation()
        XCTAssertTrue(strip.isTrackingBridgeCorridor)
        XCTAssertTrue(strip.hasActiveTimerForTesting)

        environment.pointer = CGPoint(x: strip.preview.frame.midX, y: strip.preview.frame.midY)
        strip.syncPointerFromCurrentMouseLocation()
        XCTAssertTrue(strip.session.interaction.overPreview)
        XCTAssertFalse(strip.isTrackingBridgeCorridor)
        XCTAssertFalse(strip.hasActiveTimerForTesting)
        environment.advance(by: 0.42)
        XCTAssertTrue(strip.preview.isVisible)
        XCTAssertTrue(strip.edge.drawerOpen)

        environment.pointer = outside
        strip.syncPointerFromCurrentMouseLocation()
        environment.advance(by: 0.34)
        XCTAssertEqual(strip.session.previewID, host)
        XCTAssertTrue(strip.preview.isVisible)
        XCTAssertTrue(strip.edge.drawerOpen)
        environment.advance(by: 0.02)
        XCTAssertNil(strip.session.previewID)
        XCTAssertFalse(strip.preview.isVisible)
        XCTAssertTrue(strip.edge.drawerOpen, "Preview must dismiss at 350ms independently before the 380ms drawer retract.")
        environment.advance(by: 0.20)
        XCTAssertFalse(strip.edge.drawerOpen)
        XCTAssertFalse(strip.edge.isAnimating)
        XCTAssertFalse(strip.edge.presentation.mountsDrawer)
        XCTAssertTrue(strip.panel.isVisible)
        XCTAssertFalse(strip.preview.isVisible)
    }
}
