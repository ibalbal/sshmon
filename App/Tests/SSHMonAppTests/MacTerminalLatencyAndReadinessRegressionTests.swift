import AppKit
import Foundation
import Observation
import os
import SSHMonShared
import SSHMonTestSupport
import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac
@testable import SwiftTerm

@MainActor
final class MacTerminalLatencyAndReadinessRegressionTests: XCTestCase {
    #if !SSHMON_MAS
    private static let controllerState = AirTTYPTYControlState(
        role: .controller,
        writeMode: "exclusive",
        controllerDeviceName: "This Mac"
    )
    private static let observerState = AirTTYPTYControlState(
        role: .observer,
        writeMode: "exclusive",
        controllerDeviceName: "Other Device"
    )
    #endif

    // MARK: - 1. Unified Appearance/Surface Cell Metrics & Zero Layout Ping-Pong

    func testAppearanceProviderMatchesSurfaceMetricsIdenticallyAndShellLayoutHasZeroPingPong() {
        _ = NSApplication.shared
        var families = ["Menlo"]
        if SSHTerminalAppearance.cachedAvailableFontFamilies().contains("MesloLGS NF") {
            families.append("MesloLGS NF")
        }

        let provider = MacTerminalAppearanceProvider()
        let bounds = CGSize(width: 820, height: 460)
        for family in families {
            for size in [12.0, 13.0, 14.0] {
                let font = TerminalFontDescription(familyName: family, pointSize: size, lineHeightMultiplier: 1.12)
                for scale in [1.0, 2.0] {
                    let providerMetrics = provider.cellMetrics(for: font, backingScale: scale)
                    let surfaceMetrics = MacTerminalSurfaceView.computeCellMetrics(for: font, backingScale: scale)
                    XCTAssertEqual(providerMetrics, surfaceMetrics, "\(family) \(size)pt @\(scale)x metrics must be byte-identical")

                    let providerLayout = provider.layoutSnapshot(
                        revision: 4, boundsSize: bounds, backingScale: scale,
                        font: font, contentInsets: .zero, subrowOffset: 0
                    )
                    let surfaceLayout = MacTerminalSurfaceView.computeLayoutSnapshot(
                        revision: 4, boundsSize: bounds, backingScale: scale,
                        font: font, contentInsets: .zero, subrowOffset: 0
                    )
                    XCTAssertEqual(providerLayout, surfaceLayout, "\(family) \(size)pt @\(scale)x layout must be byte-identical")
                }
            }
        }

        // Single layout & accessibility owner when SSHShellView hosts MacTerminalSurfaceView.
        let frame = NSRect(x: 0, y: 0, width: 640, height: 360)
        let shell = SSHShellView(frame: frame)
        let surface = MacTerminalSurfaceView(frame: frame)
        shell.attachSurfaceHost(surface)

        XCTAssertTrue(surface.defersLayoutToHost)
        XCTAssertTrue(shell.isAccessibilityElement())
        XCTAssertFalse(surface.isAccessibilityElement(), "Hosted surface must not duplicate AX textArea element")

        let shellRevAfterAttach = shell.layoutRevision
        let surfaceRevAfterAttach = surface.currentLayoutSnapshot.revision
        for _ in 0..<10 {
            shell.layout()
            surface.layout()
            shell.recomputeLayoutAndCommitIfNeeded(force: false)
        }
        XCTAssertEqual(shell.layoutRevision, shellRevAfterAttach, "Unchanged layout passes must not bump SSHShellView.layoutRevision")
        XCTAssertEqual(surface.currentLayoutSnapshot.revision, surfaceRevAfterAttach, "Unchanged layout passes must not bump surface revision")

        // TerminalContainer.install(terminal:) must not dirty needsLayout when already mounted with same frame.
        let container = TerminalContainer(terminal: shell)
        container.frame = NSRect(x: 0, y: 0, width: 680, height: 400)
        container.install(terminal: shell)
        container.layoutSubtreeIfNeeded()
        container.needsLayout = false
        container.install(terminal: shell)
        XCTAssertFalse(container.needsLayout, "Re-installing same mounted terminal with unchanged frame must be a no-op")
    }

    // MARK: - 2. Zero Main-Thread Idle/Poll Invalidations (Broker Steady & Persistent Audit Failure, Local Tab, Shared Client)

    func testWorkbenchBrokerUnchangedPollAndRefreshLocalTabEmitZeroInvalidations() async {
        _ = NSApplication.shared
        let steady = SteadyBrokerIPCClient(
            status: AgentBrokerStatus(
                enabled: true,
                hookEndpoint: "http://127.0.0.1:41900",
                pendingCount: 0,
                autoApprovedCount: 5,
                approvedCount: 1,
                deniedCount: 0,
                expiredCount: 0
            ),
            events: AgentEventsResponse(events: [], nextSeq: 7),
            auditResult: .success(AgentAuditResponse(entries: [], autoApprovedCount: 5, totalRecorded: 0))
        )
        let model = AppModel(isDemo: false, autoLaunchMeshDaemon: false, initialServers: [])
        defer { Task { @MainActor in await model.shutdown() } }
        let state = model.workbenchApp
        let coordinator = WorkbenchBrokerCoordinator(
            client: steady, state: state, isDemo: false, isAuditPresented: { true }
        )

        // First poll establishes baseline (including initial audit load).
        await coordinator.refreshNow()
        XCTAssertTrue(coordinator.isConnected)
        XCTAssertFalse(coordinator.isLoadingAudit)
        XCTAssertEqual(coordinator.lastEventSeq, 7)

        // Subsequent unchanged polls (even with Audit sheet open!) must trigger ZERO @Observable invalidations.
        let invalidations = OSAllocatedUnfairLock(initialState: 0)
        for _ in 0..<3 {
            withObservationTracking {
                _ = coordinator.brokerStatus; _ = coordinator.isConnected; _ = coordinator.isLoadingAudit
                _ = coordinator.lastError; _ = coordinator.lastEventSeq; _ = coordinator.auditEntries
                _ = state.brokerConnected; _ = state.brokerLastError; _ = state.isBrokerAuthoritative
                _ = state.autoApprovedCount; _ = state.pendingApprovals; _ = state.auditEntries
                _ = state.localPTYRevision
            } onChange: {
                invalidations.withLock { $0 += 1 }
            }
            await coordinator.refreshNow()
        }
        XCTAssertEqual(invalidations.withLock { $0 }, 0, "Unchanged 1.2s broker polls (open Audit sheet) must emit zero invalidations")

        // Persistent audit failure with open Audit sheet must ALSO emit zero @Observable invalidations after first attempt!
        let failingAudit = SteadyBrokerIPCClient(
            status: steady.status,
            events: steady.events,
            auditResult: .failure(MeshIPCError.apiError(statusCode: 500, message: "audit backend unavailable"))
        )
        let failCoordinator = WorkbenchBrokerCoordinator(
            client: failingAudit, state: state, isDemo: false, isAuditPresented: { true }
        )
        await failCoordinator.refreshNow()
        XCTAssertNotNil(failCoordinator.lastError)
        XCTAssertFalse(failCoordinator.isLoadingAudit)

        let failInvalidations = OSAllocatedUnfairLock(initialState: 0)
        for _ in 0..<3 {
            withObservationTracking {
                _ = failCoordinator.brokerStatus; _ = failCoordinator.isConnected; _ = failCoordinator.isLoadingAudit
                _ = failCoordinator.lastError; _ = failCoordinator.lastEventSeq; _ = failCoordinator.auditEntries
                _ = state.brokerConnected; _ = state.brokerLastError
            } onChange: {
                failInvalidations.withLock { $0 += 1 }
            }
            await failCoordinator.refreshNow()
        }
        XCTAssertEqual(failInvalidations.withLock { $0 }, 0, "Persistent audit failure must not flap loading or error on background polls")

        // refreshLocalTab must not bump localPTYRevision when session metadata is unchanged.
        let pane = model.makeLocalPane(
            .init(nodeID: WorkbenchNodeItem.localMacNodeID, directory: "~", preset: .loginShell, customCommand: "")
        )
        let tabID = TerminalTabID()
        model.registerLocalPTYSession(pane, as: tabID)
        let rev0 = state.localPTYRevision
        for _ in 0..<5 { model.refreshLocalTab(tabID) }
        XCTAssertEqual(state.localPTYRevision, rev0, "Unchanged refreshLocalTab must not bump localPTYRevision")

        // resolveLocalPTYLauncher caches and reuses the exact same AirTTYControlNegotiator instance.
        #if !SSHMON_MAS
        let launcher1 = model.resolveLocalPTYLauncher() as? AirTTYLocalPTYClient
        let launcher2 = model.resolveLocalPTYLauncher() as? AirTTYLocalPTYClient
        let cached = model.sharedLocalPTYClient
        XCTAssertNotNil(cached)
        XCTAssertTrue(launcher1?.negotiator === launcher2?.negotiator, "resolveLocalPTYLauncher must reuse the exact same shared negotiator instance")
        XCTAssertTrue(launcher1?.negotiator === cached?.negotiator)
        #endif
    }

    // MARK: - 3. Real Production observeCore Projection Count on Echoed Characters

    func testSSHTerminalSessionObserveCoreDoesNotRunProjectionOnSubsequentEchoedBytes() async throws {
        _ = NSApplication.shared
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 2, observedAt: Date())
        let service = FakeConnectionService(defaultRoute: route)
        let server = ServerDefinition(
            name: "echo-host", host: "127.0.0.1", port: 22, username: "dev",
            authentication: .password, usesSSHConfig: false
        )
        let session = SSHTerminalSession(
            server: server, isDemo: false, connectionService: service, appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        defer { session.stop() }
        session.terminal.frame = NSRect(x: 0, y: 0, width: 640, height: 320)

        let pty = try await openAirTTYTestTerminal(session, using: service, route: route)
        let core = try XCTUnwrap(session.core)

        pty.emitOutput("prompt% ")
        try await waitForAirTTYTerminalState("startup parsedShellGeneration settled") {
            core.parsedShellGeneration != nil
        }
        // Drain any pending MainActor observation Task from the initial startup output.
        let settleExp = expectation(description: "initial observeCore task drained")
        DispatchQueue.main.async { settleExp.fulfill() }
        await fulfillment(of: [settleExp], timeout: 2.0)

        let projectionsBefore = session.stateProjectionCount
        let bytesBefore = core.metrics.totalParsedBytes

        for ch in ["a", "b", "c", "d", "e"] {
            pty.emitOutput(ch)
        }
        try await waitForAirTTYTerminalState("all 5 echoed bytes parsed") {
            core.metrics.totalParsedBytes == bytesBefore + 5
        }
        let drainExp = expectation(description: "post-echo MainActor tasks drained")
        DispatchQueue.main.async { drainExp.fulfill() }
        await fulfillment(of: [drainExp], timeout: 2.0)

        XCTAssertEqual(
            session.stateProjectionCount,
            projectionsBefore,
            "Production SSHTerminalSession.observeCore must execute ZERO state projections on subsequent echoed bytes"
        )
    }

    // MARK: - 4. Real Mounted Pane Height & PTY Row Stability Across Creator Local PTY Lifecycle

    #if !SSHMON_MAS
    func testLocalPTYCreatorClaimKeepsMountedTerminalHeightAndRowsConstantAndRevealsObserverOnDenial() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-app-latency-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: tempDir.path) {
                    try FileManager.default.removeItem(at: tempDir)
                }
            } catch {
                XCTFail("Failed to remove tempDir \(tempDir.path): \(error)")
            }
        }

        let checkpoints = TerminalCheckpointStore(directory: tempDir)
        let appearance = makeTestAppearanceStore()

        // Case A: Mount actual WorkbenchLocalTerminalPane in NSWindow and verify frame height & PTY rows stay constant
        // across ALL FOUR phases: isCreating -> .connecting (post-create, pre-attach) -> observer claim -> controller!
        do {
            let innerService = FakeConnectionService(
                defaultRoute: AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 1, observedAt: Date())
            )
            let paneID = TerminalPaneID()
            innerService.scriptPTYMetadata([
                .init(
                    ptySessionID: paneID.rawValue.uuidString, resumed: true, replayFrom: 0, replayUntil: 0,
                    shellGeneration: 1, control: Self.observerState, accessScope: .owner
                )
            ])
            let releaseCreate = AppLatencyTestGate()
            let releaseConnect = AppLatencyTestGate()
            let service = GatedOpenPTYConnectionService(inner: innerService, openGate: releaseConnect)
            let launcher = AppDelayedLocalPTYLauncher { req in
                await releaseCreate.wait()
                return .success(AirTTYLocalPTYLaunchResult(ptySessionID: req.sessionID.uuidString))
            }
            let session = LocalPTYSession(
                id: paneID,
                request: .init(nodeID: WorkbenchNodeItem.localMacNodeID, directory: "/tmp", preset: .loginShell, customCommand: ""),
                isDemo: false, isDark: true, defaults: AirTTYPreferences(), appearanceStore: appearance,
                connectionService: service, localPTYLauncher: launcher, checkpoints: checkpoints, isDirectDaemon: true
            )
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 720, height: 420),
                styleMask: [.titled], backing: .buffered, defer: false
            )
            let hosting = NSHostingView(rootView: WorkbenchLocalTerminalPane(activeSession: session, onRestartSession: {}))
            hosting.frame = NSRect(x: 0, y: 0, width: 720, height: 420)
            window.contentView = hosting
            hosting.layoutSubtreeIfNeeded()

            // Phase 1: isCreating (POST /v1/agent/local-pty in flight).
            session.start()
            hosting.layoutSubtreeIfNeeded()
            XCTAssertTrue(session.controller.isCreating)
            XCTAssertTrue(session.isConnecting)
            XCTAssertTrue(session.isAwaitingInitialControlClaim)
            XCTAssertNil(WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: session))
            let heightDuringCreate = session.terminal.frame.height
            let rowsDuringCreate = session.terminal.currentLayout.rows
            XCTAssertGreaterThan(heightDuringCreate, 300)

            // Phase 2: .connecting (POST returned 201 Created, core installed, openPTY in flight).
            releaseCreate.signal()
            await session.waitForLaunchSettlement()
            hosting.layoutSubtreeIfNeeded()
            XCTAssertFalse(session.controller.isCreating)
            XCTAssertTrue(session.isConnecting)
            XCTAssertFalse(session.isConnected)
            XCTAssertTrue(session.isAwaitingInitialControlClaim)
            XCTAssertNil(WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: session), "Connecting phase must keep topChrome banner nil")
            XCTAssertEqual(session.terminal.frame.height, heightDuringCreate, accuracy: 0.5, "Terminal height must not shift during .connecting phase")
            XCTAssertEqual(session.terminal.currentLayout.rows, rowsDuringCreate, "PTY rows must not shift during .connecting phase")

            // Phase 3: attached as observer while creator one-shot claim is in flight.
            releaseConnect.signal()
            try await waitForAirTTYTerminalState("session attached as observer awaiting creator claim") {
                session.isConnected && session.isObserverReadOnly && session.isRequestingControl
            }
            hosting.layoutSubtreeIfNeeded()
            XCTAssertTrue(session.isAwaitingInitialControlClaim)
            XCTAssertNil(WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: session))
            XCTAssertEqual(session.terminal.frame.height, heightDuringCreate, accuracy: 0.5, "Terminal height must not shift during creator claim")
            XCTAssertEqual(session.terminal.currentLayout.rows, rowsDuringCreate, "PTY rows must not shift during creator claim")

            // Phase 4: controller write grant settled.
            let handle = try XCTUnwrap(innerService.ptyHandles[innerService.openedPTYRequests[0].sessionID])
            handle.emitEvent(.controlChanged(Self.controllerState))
            try await waitForAirTTYTerminalState("creator becomes controller") {
                session.terminal.acceptsShellInput && !session.isAwaitingInitialControlClaim
            }
            hosting.layoutSubtreeIfNeeded()
            XCTAssertEqual(session.terminal.frame.height, heightDuringCreate, accuracy: 0.5, "Terminal height must stay constant after controller grant")
            XCTAssertEqual(session.terminal.currentLayout.rows, rowsDuringCreate, "PTY rows must stay constant after controller grant")
            await session.detach()
        }

        // Case B: Denied creator claim immediately exposes the .observer banner and blocks writes strictly via canWrite.
        do {
            let service = FakeConnectionService(
                defaultRoute: AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 1, observedAt: Date())
            )
            let paneID = TerminalPaneID()
            service.scriptPTYMetadata([
                .init(
                    ptySessionID: paneID.rawValue.uuidString, resumed: true, replayFrom: 0, replayUntil: 0,
                    shellGeneration: 1, control: Self.observerState, accessScope: .owner
                )
            ])
            let releaseCreate = AppLatencyTestGate()
            let launcher = AppDelayedLocalPTYLauncher { req in
                await releaseCreate.wait()
                return .success(AirTTYLocalPTYLaunchResult(ptySessionID: req.sessionID.uuidString))
            }
            let session = LocalPTYSession(
                id: paneID,
                request: .init(nodeID: WorkbenchNodeItem.localMacNodeID, directory: "/tmp", preset: .loginShell, customCommand: ""),
                isDemo: false, isDark: true, defaults: AirTTYPreferences(), appearanceStore: appearance,
                connectionService: service, localPTYLauncher: launcher, checkpoints: checkpoints, isDirectDaemon: true
            )
            session.start()
            releaseCreate.signal()
            await session.waitForLaunchSettlement()
            try await waitForAirTTYTerminalState("claim submitted for denial case") {
                session.isConnected && session.isRequestingControl
            }
            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            handle.emitEvent(.controlDenied(reason: "denied", kind: .write))
            try await waitForAirTTYTerminalState("denied claim immediately reveals observer banner") {
                !session.isAwaitingInitialControlClaim && !session.isRequestingControl
            }
            guard case .observer = WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: session) else {
                return XCTFail("Expected .observer banner immediately after creator claim denial")
            }
            XCTAssertFalse(session.terminal.acceptsShellInput)
            session.terminal.insertText("blocked", replacementRange: NSRange(location: NSNotFound, length: 0))
            await session.core?.waitUntilParserIdle()
            XCTAssertTrue(handle.writtenData.isEmpty, "Real observer must write zero bytes to PTY")
            await session.detach()
        }

        // Case C: Coalesced reconnect advancing arbitrationEpoch while still .observer (zero .controlDenied emitted)
        // clears isRequestingControl -> MUST immediately clear isAwaitingInitialControlClaim and reveal .observer banner!
        do {
            let service = FakeConnectionService(
                defaultRoute: AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 1, observedAt: Date())
            )
            let paneID = TerminalPaneID()
            service.scriptPTYMetadata([
                .init(
                    ptySessionID: paneID.rawValue.uuidString, resumed: true, replayFrom: 0, replayUntil: 0,
                    shellGeneration: 1, control: Self.observerState, accessScope: .owner
                )
            ])
            let launcher = AppDelayedLocalPTYLauncher { req in
                .success(AirTTYLocalPTYLaunchResult(ptySessionID: req.sessionID.uuidString))
            }
            let session = LocalPTYSession(
                id: paneID,
                request: .init(nodeID: WorkbenchNodeItem.localMacNodeID, directory: "/tmp", preset: .loginShell, customCommand: ""),
                isDemo: false, isDark: true, defaults: AirTTYPreferences(), appearanceStore: appearance,
                connectionService: service, localPTYLauncher: launcher, checkpoints: checkpoints, isDirectDaemon: true
            )
            session.start()
            await session.waitForLaunchSettlement()
            try await waitForAirTTYTerminalState("claim in flight for coalesced reconnect banner test") {
                session.isConnected && session.isRequestingControl && session.isAwaitingInitialControlClaim
            }
            XCTAssertNil(WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: session))

            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            var nextObserver = Self.observerState
            nextObserver.arbitrationEpoch = 42
            handle.emitEvent(.reconnecting(attempt: 1, retryInSeconds: 1.0))
            handle.emitEvent(.reconnected)
            handle.emitEvent(.controlChanged(nextObserver))
            try await waitForAirTTYTerminalState("coalesced reconnect reveals observer banner without controlDenied") {
                session.isConnected && !session.isRequestingControl && !session.isAwaitingInitialControlClaim
            }
            guard case .observer = WorkbenchLocalTerminalPane.resolvePrimaryBanner(for: session) else {
                return XCTFail("Expected .observer banner + claim button immediately after coalesced reconnect cleared isRequestingControl")
            }
            await session.detach()
        }
    }
    #endif

    // MARK: - 5. Font Registry Refresh, FindBar Subrow Preservation, Whole-Row Follow & Full AX Delegation

    func testFontRegistryInvalidationRefreshesSurfaceWithoutPTYResizeAndFindBarPreservesSubrowOffset() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 360),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 640, height: 360))
        let surface = MacTerminalSurfaceView(frame: shell.bounds)
        let driver = RecordingMacTerminalSessionDriver()
        window.contentView = shell
        shell.bind(driver: driver, surfaceHost: surface)
        shell.layoutSubtreeIfNeeded()
        let settleExp = expectation(description: "initial bind configuration settled")
        DispatchQueue.main.async { settleExp.fulfill() }
        wait(for: [settleExp], timeout: 2.0)

        let applyCountBefore = driver.appliedConfigurations.count
        XCTAssertGreaterThan(applyCountBefore, 0)
        let surfaceRevBefore = surface.currentLayoutSnapshot.revision

        MacTerminalLayoutCalculator.invalidateFontMetricsCache()
        let exp = expectation(description: "font registry notification processed")
        DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 2.0)

        XCTAssertGreaterThan(surface.currentLayoutSnapshot.revision, surfaceRevBefore, "Font registry invalidation must refresh surface presentation")
        XCTAssertEqual(driver.appliedConfigurations.count, applyCountBefore, "Same-metric font refresh must not trigger redundant PTY resize")

        shell.subrowOffset = 6.5
        shell.beginGeometryTransition()
        surface.showFindBar(focusField: false)
        surface.layout()
        XCTAssertEqual(shell.currentLayout.contentInsets.top, 0, "Inset update waits while geometrySuspended")
        XCTAssertEqual(shell.subrowOffset, 6.5, accuracy: 0.001)
        shell.endGeometryTransition()
        XCTAssertGreaterThan(shell.currentLayout.contentInsets.top, 0, "Top inset reconciles cleanly after endGeometryTransition")
        XCTAssertEqual(shell.subrowOffset, 6.5, accuracy: 0.001, "FindBar inset update must preserve live subrowOffset")
    }

    func testWholeRowScrollbackFollowEmitsViewportChangedAndAccessibilityDelegatesFullQueries() async throws {
        _ = NSApplication.shared
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-ax-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: tempDir.path) {
                    try FileManager.default.removeItem(at: tempDir)
                }
            } catch {
                XCTFail("Failed to remove tempDir \(tempDir.path): \(error)")
            }
        }
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 2, observedAt: Date())
        let service = FakeConnectionService(defaultRoute: route)
        let shell = SSHShellView(frame: NSRect(x: 0, y: 0, width: 400, height: 120))
        let surface = MacTerminalSurfaceView(frame: shell.bounds)
        var viewportNotifications = 0
        shell.viewportChanged = { viewportNotifications += 1 }

        let target = AirTTYConnectionTarget(serverID: "follow", local: true, host: "", port: 0, username: "")
        let attachment = AirTTYTerminalAttachment(
            service: service, target: target, size: .init(cols: 40, rows: 4),
            term: "xterm-256color", name: "follow", labels: [:],
            credentialSource: nil, requestContext: .init(source: .foreground)
        )
        let core = TerminalSessionCore(
            transport: attachment, appearance: makeTestAppearanceStore(),
            checkpoints: TerminalCheckpointStore(directory: tempDir),
            checkpointing: nil, hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
            opening: .new, initialSize: .init(cols: 40, rows: 4),
            platformCallbacks: TerminalSessionPlatformCallbacks(
                inputFollowRequested: { [weak shell] in shell?.didFollowInput() },
                hasFractionalScrollOffset: { [weak shell] in abs(shell?.subrowOffset ?? 0) > 1e-4 }
            )
        )
        shell.bind(driver: core, surfaceHost: surface)
        core.start()
        let pty = try await nextAirTTYTestEvent(service.openedPTYHandles, "PTY open")
        pty.emitOutput("line1\r\nline2\r\nline3\r\nline4\r\nline5\r\nline6\r\n")
        try await waitForAirTTYTerminalState("scrollback populated") {
            core.state.canWrite && core.state.scroll.bottomLine > 0
        }

        core.scroll(.toLine(0))
        XCTAssertEqual(shell.subrowOffset, 0)
        XCTAssertGreaterThan(shell.scrollbackDistance, 0)
        let before = viewportNotifications
        core.send(.text("x"))
        await core.waitUntilParserIdle()
        let exp = expectation(description: "viewportChanged dispatched")
        DispatchQueue.main.async { exp.fulfill() }
        await fulfillment(of: [exp], timeout: 2.0)
        XCTAssertGreaterThan(viewportNotifications, before, "Whole-row scrollback follow must trigger viewportChanged")

        // Full AX delegation including soft-wrap half-open boundary!
        let stubHost = StubMacTerminalSurfaceHost()
        stubHost.latestPresentedSnapshot = MacTerminalSnapshotFixture.makeSnapshot(
            lines: ["hello", "world", "end"],
            sessionID: 9,
            columns: 40,
            rows: 4,
            wrappedRows: [1],
            selection: TerminalSelectionRange(startRow: 0, startCol: 1, endRow: 0, endCol: 4),
            inputAnchor: TerminalInputAnchor(col: 2, bufferRow: 1, viewportRow: 1, isPendingWrap: false, isCursorVisible: true)
        )
        shell.attachSurfaceHost(stubHost)
        XCTAssertEqual(shell.accessibilityValue() as? String, "helloworld\nend")
        XCTAssertEqual(shell.accessibilitySelectedTextRange(), NSRange(location: 1, length: 3))
        XCTAssertEqual(shell.accessibilityString(for: NSRange(location: 5, length: 5)), "world")
        XCTAssertEqual(shell.accessibilityLine(for: 5), 1, "Soft-wrapped row 1 starts at offset 5")
        XCTAssertEqual(shell.accessibilityRange(forLine: 1), NSRange(location: 5, length: 5))
        let line0Frame = shell.accessibilityFrame(for: NSRange(location: 0, length: 5))
        let singleCharFrame = shell.accessibilityFrame(for: NSRange(location: 0, length: 1))
        XCTAssertGreaterThan(line0Frame.width, singleCharFrame.width * 2, "AX range frame must span full range")
        XCTAssertEqual(line0Frame.height, singleCharFrame.height, accuracy: 0.5, "Soft-wrapped [0, 5) must stay single-row")
        await core.detach()
    }
}

private final class SteadyBrokerIPCClient: AgentBrokerIPCClientProtocol, @unchecked Sendable {
    let status: AgentBrokerStatus
    let events: AgentEventsResponse
    let auditResult: Result<AgentAuditResponse, Error>

    init(status: AgentBrokerStatus, events: AgentEventsResponse, auditResult: Result<AgentAuditResponse, Error>) {
        self.status = status
        self.events = events
        self.auditResult = auditResult
    }

    func agentBrokerStatus(timeout: TimeInterval) async throws -> AgentBrokerStatus { status }
    func agentPendingApprovals(sessionID: String?, workspaceID: String?, timeout: TimeInterval) async throws -> [CanonicalApprovalEnvelope] { [] }
    func resolveAgentApproval(_ decision: AgentApprovalResolveRequest, timeout: TimeInterval) async throws -> CanonicalApprovalEnvelope {
        throw MeshIPCError.daemonUnavailable
    }
    func agentEvents(sinceSeq: Int64, limit: Int, sessionID: String?, timeout: TimeInterval) async throws -> AgentEventsResponse { events }
    func agentAudit(limit: Int, status: CanonicalApprovalStatus?, timeout: TimeInterval) async throws -> AgentAuditResponse {
        try auditResult.get()
    }
    func agentSessionEnv(_ request: AgentSessionEnvRequest, timeout: TimeInterval) async throws -> AgentSessionEnvResponse {
        AgentSessionEnvResponse(enabled: true, env: [:])
    }
}

#if !SSHMON_MAS
private final class AppDelayedLocalPTYLauncher: AirTTYLocalPTYLaunching, Sendable {
    private let handler: @Sendable (AirTTYLocalPTYLaunchRequest) async -> Result<AirTTYLocalPTYLaunchResult, Error>
    init(handler: @escaping @Sendable (AirTTYLocalPTYLaunchRequest) async -> Result<AirTTYLocalPTYLaunchResult, Error>) {
        self.handler = handler
    }
    func createLocalPTY(_ request: AirTTYLocalPTYLaunchRequest) async throws -> AirTTYLocalPTYLaunchResult {
        try await handler(request).get()
    }
}

private final class AppLatencyTestGate: Sendable {
    private struct State: Sendable {
        var opened = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    func signal() {
        let waiters = state.withLock { current -> [CheckedContinuation<Void, Never>] in
            current.opened = true
            let pending = current.waiters
            current.waiters.removeAll()
            return pending
        }
        for waiter in waiters { waiter.resume() }
    }
    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = state.withLock { current -> Bool in
                if current.opened { return true }
                current.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }
}

private final class GatedOpenPTYConnectionService: ConnectionService, @unchecked Sendable {
    private let inner: FakeConnectionService
    private let openGate: AppLatencyTestGate

    init(inner: FakeConnectionService, openGate: AppLatencyTestGate) {
        self.inner = inner
        self.openGate = openGate
    }

    var events: ConnectionEventStore { inner.events }
    var trust: any TrustService { inner.trust }
    var preferences: any ConnectionPreferencesService { inner.preferences }
    var maintenance: any ConnectionMaintenanceService { inner.maintenance }
    var ptySessions: any PTYSessionService { inner.ptySessions }

    func plan(_ target: AirTTYConnectionTarget) async throws -> AirTTYRoutePlan { try await inner.plan(target) }
    func openPTY(
        _ target: AirTTYConnectionTarget, size: TerminalSize, term: String, name: String?, labels: [String: String],
        resume: AirTTYPTYResume?, interactive: Bool, credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any PTYHandle {
        await openGate.wait()
        return try await inner.openPTY(
            target, size: size, term: term, name: name, labels: labels,
            resume: resume, interactive: interactive, credentialSource: credentialSource, requestContext: requestContext
        )
    }
    func openExec(
        _ target: AirTTYConnectionTarget, command: String, timeoutSeconds: Int, interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?, requestContext: AirTTYConnectionRequestContext
    ) async throws -> any ExecHandle {
        try await inner.openExec(
            target, command: command, timeoutSeconds: timeoutSeconds, interactive: interactive,
            credentialSource: credentialSource, requestContext: requestContext
        )
    }
    func openSFTP(
        _ target: AirTTYConnectionTarget, interactive: Bool, credentialSource: (any AirTTYCredentialSource)?,
        requestContext: AirTTYConnectionRequestContext
    ) async throws -> any SFTPHandle {
        try await inner.openSFTP(target, interactive: interactive, credentialSource: credentialSource, requestContext: requestContext)
    }
    func openMonitor(
        _ target: AirTTYConnectionTarget, options: AirTTYMonitorOptions, interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?, requestContext: AirTTYConnectionRequestContext
    ) async throws -> any MonitorHandle {
        try await inner.openMonitor(target, options: options, interactive: interactive, credentialSource: credentialSource, requestContext: requestContext)
    }
    func syncForwards(
        serverID: String, target: AirTTYConnectionTarget?, rules: [ForwardSpec], interactive: Bool,
        credentialSource: (any AirTTYCredentialSource)?, mayAuthenticate: Bool, requestContext: AirTTYConnectionRequestContext
    ) async throws -> [AirTTYForwardStatus] {
        try await inner.syncForwards(
            serverID: serverID, target: target, rules: rules, interactive: interactive,
            credentialSource: credentialSource, mayAuthenticate: mayAuthenticate, requestContext: requestContext
        )
    }
    func forwardStatuses(serverID: String?) async throws -> [AirTTYForwardStatus] { try await inner.forwardStatuses(serverID: serverID) }
    func respond(promptID: String, _ answer: AirTTYPromptAnswer) async throws { try await inner.respond(promptID: promptID, answer) }
    func reconnectNow(sessionID: String) async throws { try await inner.reconnectNow(sessionID: sessionID) }
    @discardableResult
    func evictIdle(serverID: String) async throws -> Int { try await inner.evictIdle(serverID: serverID) }
    func notifyEnvironment(_ event: AirTTYEnvironmentEvent) async { await inner.notifyEnvironment(event) }
}
#endif
