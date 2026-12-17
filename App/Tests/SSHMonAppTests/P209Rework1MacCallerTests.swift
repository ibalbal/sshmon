import Foundation
import SSHMonSSHMac
import SSHMonTestSupport
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

@MainActor
final class P209Rework1MacCallerTests: XCTestCase {
    private let server = ServerDefinition(
        name: "rw1", host: "192.0.2.21", port: 22, username: "ops", authentication: .password, usesSSHConfig: false
    )

    private func makeModel(service: FakeConnectionService) throws -> AppModel {
        let restore = SSHIdentityRegistry.shared.makeRestorer()
        addTeardownBlock { restore() }
        let suite = "com.airtty.tests.p209-caller.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let savedJumps = SSHJumpChannelRegistry.shared.allChannels()
        let model = AppModel(
            isDemo: false, autoLaunchMeshDaemon: false, customDefaults: defaults,
            initialServers: [server], connectionService: service
        )
        model.states[server.id]?.useSavedCredentials = false
        addTeardownBlock { @MainActor in
            await model.shutdown()
            defaults.removePersistentDomain(forName: suite)
            SSHJumpChannelRegistry.shared.replaceAll(savedJumps)
        }
        return model
    }

    func testK2AutomaticHostSSHBackgroundOffloadsOrWaitsWithoutReading() async throws {
        let host = ServerDefinition(
            host: ServerDefinition.hostSSHPlaceholderHost, port: 22, username: "ops",
            authentication: .password, usesSSHConfig: false, peerNodeID: "node-auto-01", peerRouteMode: .hostSSH
        )
        for offloaded in [true, false] {
            let service = FakeConnectionService()
            if !offloaded {
                service.enqueueError(AirTTYConnError.authRequired(.credentialsRequired, message: "authentication required"), for: .openMonitor)
            }
            let registry = AirTTYCredentialBindingRegistry()
            registry.syncSnapshot(servers: [host], jumps: [])
            let store = R2CountingMacStore()
            let state = HostState(server: host)
            let controller = ConnectionController(model: state, service: service, credentialBindingRegistry: registry, credentialStore: store)
            controller.connect(automatic: true)
            if offloaded {
                let handle = try await nextAirTTYTestEvent(service.openedMonitorHandles, "offloaded monitor")
                XCTAssertEqual(service.openedMonitorRequests.first?.target.peerService, .hostSSH)
                await handle.close()
            } else {
                await state.connectionTask?.value
                XCTAssertTrue(state.connectionMessage.contains("等待授权"), state.diagnostic)
                XCTAssertEqual(service.openedMonitorRequests.first?.interactive, false)
            }
            XCTAssertEqual(store.readCount, 0)
            await controller.shutdown()
        }
    }

    func testK97SavedTestAndDeployShareBoundRevision() async throws {
        let service = FakeConnectionService()
        let model = try makeModel(service: service)
        let snapshot = model.credentialBindingRegistry.snapshot(for: try model.maintenanceTarget(for: server))
        _ = try await model.testServerConnection(draft: server)
        _ = try await model.deploySSHPublicKey(draft: server, publicKey: "ssh-ed25519 fixture")
        let expected = try XCTUnwrap(snapshot.revisions.target)
        XCTAssertEqual(service.fakeMaintenance.testCalls.first?.target.credentialRevision, expected)
        XCTAssertEqual(service.fakeMaintenance.deployKeyCalls.first?.target.credentialRevision, expected)
    }

    func testK97EveryManualJumpPasswordForcesNewRevision() async throws {
        let service = FakeConnectionService()
        let model = try makeModel(service: service)
        let jump = SSHJumpChannel(host: "192.0.2.22", username: "ops", authentication: .automatic)
        model.jumpChannels = [jump]
        let bound = model.credentialBindingRegistry.snapshot(for: try jump.configuration().connectionTarget())
        _ = try await model.probeJumpChannel(jump, manualPassword: "first")
        _ = try await model.probeJumpChannel(jump, manualPassword: "second")
        let targets = service.fakeMaintenance.testCalls.map(\.target)
        XCTAssertEqual(targets.map(\.authMethod), ["password", "password"])
        let revisions = try targets.map { try XCTUnwrap($0.credentialRevision) }
        XCTAssertEqual(Set(revisions + [try XCTUnwrap(bound.revisions.target)]).count, 3)
    }

    func testK99OldEditorRejectsSameAddressRotationBeforeTestOrDeploy() async throws {
        let service = FakeConnectionService()
        let model = try makeModel(service: service)
        let registry = model.credentialBindingRegistry
        let editor = AirTTYMacEditorBinding(.server(server.id), in: registry)
        registry.performMaterialWrite([.server(server.id)]) {}
        do {
            _ = try await model.testServerConnection(draft: server, editor: editor)
            XCTFail("stale probe")
        } catch let error as AirTTYConnError { XCTAssertEqual(error.authRequiredReason, .configChanged) }
        do {
            _ = try await model.deploySSHPublicKey(draft: server, publicKey: "ssh-ed25519 fixture", editor: editor)
            XCTFail("stale deploy")
        } catch let error as AirTTYConnError { XCTAssertEqual(error.authRequiredReason, .configChanged) }
        XCTAssertTrue(service.fakeMaintenance.testCalls.isEmpty)
        XCTAssertTrue(service.fakeMaintenance.deployKeyCalls.isEmpty)
    }

    func testK99OldSFTPAfterSameAddressRotationCannotAcquireNewRevision() async throws {
        let service = FakeConnectionService()
        let model = try makeModel(service: service)
        let registry = model.credentialBindingRegistry
        observeSharedPresentation(ConnectionClient(transport: LocalScriptedPresentationTransport()),
                                  credentialStore: InMemoryTagCredentialStore(), bindingRegistry: registry)
        let files = SSHSFTPSession(
            server: server, isDemo: false, connectionService: service, useSavedCredentials: { false }
        )
        let terminal = SSHTerminalSession(server: server, isDemo: false, useSavedCredentials: { false }, connectionService: service, appearanceStore: makeTestAppearanceStore())
        defer { files.stop() }
        registry.performMaterialWrite([.server(server.id)]) {}
        XCTAssertThrowsError(try terminal.connectionParameters()) {
            XCTAssertEqual(($0 as? AirTTYConnError)?.authRequiredReason, .configChanged)
        }
        await terminal.shutdown()
        service.enqueueError(AirTTYConnError(code: .authFailed, message: "fixture"), for: .openSFTP)
        files.start()
        await files.connectTask?.value
        XCTAssertNotNil(files.connectionFailure)
        XCTAssertTrue(service.openedSFTPRequests.isEmpty)
    }

    func testK76AcceptedManualPasswordSavesOnlyWhenRequested() async throws {
        for remember in [false, true] {
            let service = P209MonitorService()
            let registry = AirTTYCredentialBindingRegistry()
            registry.syncSnapshot(servers: [server], jumps: [])
            let store = InMemoryTagCredentialStore()
            observeSharedPresentation(ConnectionClient(transport: LocalScriptedPresentationTransport()),
                                      credentialStore: store, bindingRegistry: registry)
            let state = HostState(server: server)
            let controller = ConnectionController(model: state, service: service, credentialBindingRegistry: registry)
            let before = AirTTYConnectionPresentation.shared.resolvedPasswordSaves
            controller.connect(password: .init(host: server.host, username: server.username, password: "tag:manual", remember: remember))
            let monitor = try await nextAirTTYTestEvent(service.base.openedMonitorHandles, "monitor open")
            if remember { try service.acceptPassword() }
            else { XCTAssertNil(service.confirmation.value) }
            await monitor.close()
            await controller.shutdown()
            if remember {
                try await waitForAirTTYTerminalState("accepted password saved") {
                    AirTTYConnectionPresentation.shared.resolvedPasswordSaves == before + 1
                }
            }
            XCTAssertEqual(store.tag(for: .server(server.id)), remember ? "tag:manual" : nil)
        }
    }

    func testK76ConnectedWithoutPasswordAcceptanceNeverSaves() async throws {
        let service = FakeConnectionService()
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [server], jumps: [])
        let store = InMemoryTagCredentialStore()
        observeSharedPresentation(ConnectionClient(transport: LocalScriptedPresentationTransport()),
                                  credentialStore: store, bindingRegistry: registry)
        let state = HostState(server: server)
        let controller = ConnectionController(model: state, service: service, credentialBindingRegistry: registry)
        let before = AirTTYConnectionPresentation.shared.resolvedPasswordSaves
        controller.connect(password: .init(host: server.host, username: server.username, password: "unused", remember: true))
        let monitor = try await nextAirTTYTestEvent(service.openedMonitorHandles, "monitor open")
        await service.emitStateUpdate(.connected, forSession: monitor.sessionID)
        await monitor.close()
        try await waitForAirTTYTerminalState("discard unused password") {
            AirTTYConnectionPresentation.shared.resolvedPasswordSaves == before + 1
        }
        XCTAssertNil(store.tag(for: .server(server.id)))
        await controller.shutdown()
    }
}
