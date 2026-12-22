import AppKit
import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

/// P2-05C §4.5 #4 (Plan §3.6): Per-host single authentication & connection reuse across
/// 3 tabs + splits + monitor + SFTP + port forward + close one pane + reattach + concurrent open,
/// verifying BOTH `sshcore` and `openssh` fallback paths keep auth prompts <= 1 and reuse one host service.
@MainActor
final class MacSingleAuthMultiplexingTests: XCTestCase {
    private func runSingleAuthMultiplexingScenario(engine: AirTTYEnginePreference) async throws {
        _ = NSApplication.shared
        let routeEngine: AirTTYEngine = (engine == .openssh) ? .openssh : .sshcore
        let route = AirTTYRoute(kind: .direct, engine: routeEngine, rttMs: 6, observedAt: Date())
        let service = FakeConnectionService(defaultRoute: route)

        let server = ServerDefinition(
            name: "mux-\(engine.rawValue)",
            host: "203.0.113.88",
            port: 22,
            username: "deploy",
            authentication: .password,
            usesSSHConfig: false,
            enginePreference: engine,
            portForwards: [
                SSHPortForwardRule(
                    enabled: true,
                    label: "API",
                    kind: .local,
                    bindHost: "127.0.0.1",
                    bindPort: 18080,
                    targetHost: "127.0.0.1",
                    targetPort: 8080
                )
            ]
        )

        let suiteName = "com.airtty.tests.singleauth.\(engine.rawValue).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let visibleWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 420, height: 280),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        visibleWindow.isReleasedWhenClosed = false
        visibleWindow.orderFront(nil)
        defer { visibleWindow.close() }
        let autoConfirm = MacTerminalCloseConfirmation(
            presentSheet: { _, _, completion in completion(.alertFirstButtonReturn) },
            fallbackWindowProvider: { visibleWindow }
        )

        let model = AppModel(
            isDemo: false,
            autoLaunchMeshDaemon: false,
            customDefaults: defaults,
            initialServers: [server],
            connectionService: service,
            terminalCloseConfirmation: autoConfirm
        )
        defer {
            Task { @MainActor in await model.shutdown() }
        }

        // 1. Open 3 tabs concurrently + split pane + monitor + SFTP + port forward sync on the SAME host.
        let tab1 = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        let tab2 = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        let tab3 = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        for tab in [tab1, tab2, tab3] { tab.shellIntegrationAutoInject = false }

        // Start all 3 tabs concurrently.
        tab1.start()
        tab2.start()
        tab3.start()

        let h1 = try await nextAirTTYTestEvent(service.openedPTYHandles, "tab1 PTY")
        let h2 = try await nextAirTTYTestEvent(service.openedPTYHandles, "tab2 PTY")
        let h3 = try await nextAirTTYTestEvent(service.openedPTYHandles, "tab3 PTY")
        for handle in [h1, h2, h3] {
            await service.emitRouteUpdate(route, forSession: handle.sessionID)
            await service.emitStateUpdate(.connected, forSession: handle.sessionID)
        }
        try await waitForAirTTYTerminalState("3 tabs connected") {
            tab1.status == .connected && tab2.status == .connected && tab3.status == .connected
        }

        // Split tab1 right & down (same host).
        let splitRight = try XCTUnwrap(tab1.splitRight())
        splitRight.shellIntegrationAutoInject = false
        let hSplit1 = try await nextAirTTYTestEvent(service.openedPTYHandles, "split right PTY")
        await service.emitRouteUpdate(route, forSession: hSplit1.sessionID)
        await service.emitStateUpdate(.connected, forSession: hSplit1.sessionID)
        try await waitForAirTTYTerminalState("split right connected") { splitRight.status == .connected }

        let splitDown = try XCTUnwrap(tab1.splitDown())
        splitDown.shellIntegrationAutoInject = false
        let hSplit2 = try await nextAirTTYTestEvent(service.openedPTYHandles, "split down PTY")
        await service.emitRouteUpdate(route, forSession: hSplit2.sessionID)
        await service.emitStateUpdate(.connected, forSession: hSplit2.sessionID)
        try await waitForAirTTYTerminalState("split down connected") { splitDown.status == .connected }

        // Open SFTP & sync port forwards & monitor against the same connectionService / target.
        let target = try server.sshConfiguration(useSavedCredentials: true).connectionTarget { _ in
            AirTTYTargetIdentityMetadata()
        }
        let sftpHandle = try await service.openSFTP(
            target,
            credentialSource: nil,
            requestContext: .init(source: .foreground)
        )
        let monitorHandle = try await service.openMonitor(
            target,
            options: AirTTYMonitorOptions(),
            credentialSource: nil,
            requestContext: .init(source: .foreground)
        )
        let forwardSpecs = server.portForwards
            .filter(\.enabled)
            .map(ForwardSpec.init(rule:))
        _ = try await service.syncForwards(
            serverID: server.id.uuidString,
            target: target,
            rules: forwardSpecs,
            credentialSource: nil,
            requestContext: .init(source: .foreground)
        )

        // Close one split pane via confirmation without breaking sibling panes or triggering re-authentication.
        tab1.requestCloseSplitPane(splitDown.id, in: visibleWindow)
        try await waitForAirTTYTerminalState("splitDown closed after confirmation") {
            !tab1.splitContainer.contains(splitDown.id)
        }
        XCTAssertEqual(tab1.status, .connected)
        XCTAssertEqual(splitRight.status, .connected)

        // Detach tab2 and reattach/reconnect -> zero extra auth prompts!
        #if SSHMON_MAS
        XCTAssertNil(tab2.hostedPTYSessionID, "MAS direct SSH uses .inProcess hosting")
        await tab2.detach()
        tab2.reconnect(focusOnConnect: false)
        #else
        let tab2PTYID = try XCTUnwrap(tab2.hostedPTYSessionID)
        await tab2.detach()
        tab2.startRestored(
            read: nil,
            intent: .restore(AirTTYPTYResume(ptySessionID: tab2PTYID, resumeOffset: 0, attachIntent: .observe, controlLease: nil)),
            restorationMode: .automatic
        )
        #endif
        let hReattach = try await nextAirTTYTestEvent(service.openedPTYHandles, "reattached PTY")
        await service.emitRouteUpdate(route, forSession: hReattach.sessionID)
        await service.emitStateUpdate(.connected, forSession: hReattach.sessionID)
        try await waitForAirTTYTerminalState("reattached tab2 connected") { tab2.status == .connected }

        // Verify all channels targeted the exact same host & requested engine with <= 1 auth prompt & 0 renegotiations!
        XCTAssertEqual(service.openedPTYRequests.count, 6) // 3 tabs + 2 splits + 1 reattach
        for req in service.openedPTYRequests {
            XCTAssertEqual(req.target.host, "203.0.113.88")
            XCTAssertEqual(req.target.username, "deploy")
            XCTAssertEqual(req.target.engine, engine)
        }
        #if !SSHMON_MAS
        XCTAssertEqual(service.openedPTYRequests.last?.resume?.ptySessionID, tab2PTYID)
        #endif
        XCTAssertEqual(service.openedSFTPTargets.count, 1)
        XCTAssertGreaterThanOrEqual(service.openedMonitorTargets.count, 1)
        XCTAssertGreaterThanOrEqual(service.recordedForwardSyncs.count, 1)
        for target in service.openedSFTPTargets + service.openedMonitorTargets {
            XCTAssertEqual(target.host, "203.0.113.88")
            XCTAssertEqual(target.username, "deploy")
            XCTAssertEqual(target.engine, engine)
        }
        for sync in service.recordedForwardSyncs {
            if let syncTarget = sync.target {
                XCTAssertEqual(syncTarget.host, "203.0.113.88")
                XCTAssertEqual(syncTarget.username, "deploy")
                XCTAssertEqual(syncTarget.engine, engine)
            }
        }
        XCTAssertLessThanOrEqual(service.recordedPromptAnswers.count, 1, "Same-host multiplexing must require at most 1 auth prompt")
        XCTAssertEqual(service.recordedRenegotiateCount, 0)
        XCTAssertTrue(service.plannedTargets.isEmpty)

        await sftpHandle.close()
        await monitorHandle.close()
        await model.shutdown()
    }

    func testSingleAuthMultiplexingOverSSHCoreEngine() async throws {
        try await runSingleAuthMultiplexingScenario(engine: .sshcore)
    }

    func testSingleAuthMultiplexingOverOpenSSHFallbackEngine() async throws {
        try await runSingleAuthMultiplexingScenario(engine: .openssh)
    }
}
