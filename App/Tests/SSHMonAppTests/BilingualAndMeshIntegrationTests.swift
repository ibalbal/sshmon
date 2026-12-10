import AppKit
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonShared
@testable import SSHMonSSHMac

final class BilingualAndMeshIntegrationTests: XCTestCase {

    @MainActor
    func testLiveBilingualSwitchingUpdatesMainMenuStatusBarCatalogAndSummaryPillsWithoutRestart() async throws {
        _ = NSApplication.shared
        let savedMainMenu = NSApp.mainMenu
        defer {
            AppLanguageStore.shared.set(.zhHans)
            NSApp.mainMenu = savedMainMenu
        }

        let model = AppModel(isDemo: true)
        let delegate = ApplicationDelegate()
        delegate.configureForTesting(model: model)

        // Default under XCTest is zh-Hans
        XCTAssertEqual(AppLanguageStore.shared.resolvedLanguageCode, "zh-Hans")
        XCTAssertEqual(AuthenticationMethod.agent.title, "SSH 代理")
        XCTAssertEqual(NSApp.mainMenu?.item(withTitle: "终端")?.submenu?.item(withTitle: "新建标签页")?.keyEquivalent, "t")

        let statusMenu = NSMenu()
        delegate.rebuildMenu(statusMenu)
        XCTAssertNotNil(statusMenu.item(withTitle: "打开管理控制台…"))
        XCTAssertNotNil(statusMenu.item(withTitle: "添加服务器…"))

        // Switch live to English without restarting
        AppLanguageStore.shared.set(.en)
        XCTAssertEqual(AppLanguageStore.shared.resolvedLanguageCode, "en")
        XCTAssertEqual(L10n.resolvedLanguageCode, "en")
        XCTAssertEqual(AppLanguageStore.shared.tr("升级直连"), "Upgrade to Direct")
        XCTAssertEqual(AppLanguageStore.shared.tr("当前网络暂不支持直连，已保持稳定中继"), "Direct path unavailable on current network · Staying on stable relay")
        XCTAssertEqual(AuthenticationMethod.agent.title, "SSH Agent")

        // Main menu rebuilt live via NotificationCenter observer
        let enShellMenu = try XCTUnwrap(NSApp.mainMenu?.item(withTitle: "Terminal")?.submenu)
        XCTAssertNotNil(enShellMenu.item(withTitle: "New Tab"))
        XCTAssertNotNil(enShellMenu.item(withTitle: "Split Right"))
        XCTAssertNotNil(NSApp.mainMenu?.item(withTitle: "View"))
        XCTAssertNotNil(NSApp.mainMenu?.item(withTitle: "Window"))

        // Status bar menu rebuilds in English
        delegate.rebuildMenu(statusMenu)
        XCTAssertNotNil(statusMenu.item(withTitle: "Open Management Console…"))
        XCTAssertNotNil(statusMenu.item(withTitle: "Add Server…"))
        XCTAssertNotNil(statusMenu.item(withTitle: "Quit"))

        // Smart Summary Pills localize in English
        let draft = ServerDefinition(
            name: "en-pill-check",
            host: "10.0.1.88",
            username: "ubuntu",
            authentication: .privateKey,
            usesSSHConfig: false,
            connectionTimeoutSeconds: 45,
            tunBypassPolicy: .bypass,
            portForwards: [
                SSHPortForwardRule(enabled: true, label: "Redis", kind: .local, bindHost: "127.0.0.1", bindPort: 16379, targetHost: "127.0.0.1", targetPort: 6379)
            ]
        )
        let enPills = ServerInspectorAdvancedSection.summaryPills(
            for: draft,
            restoreAtLaunch: true,
            supportsSystemOpenSSH: false
        )
        XCTAssertTrue(enPills.contains { $0.text == "⇄ 1 Forwards" })
        XCTAssertTrue(enPills.contains { $0.text == "Auto-Restore" })
        XCTAssertTrue(enPills.contains { $0.text == "Bypass TUN" })
        XCTAssertTrue(enPills.contains { $0.text == "Timeout 45s" })

        // Switch back to Simplified Chinese live
        AppLanguageStore.shared.set(.zhHans)
        XCTAssertEqual(AppLanguageStore.shared.resolvedLanguageCode, "zh-Hans")
        XCTAssertEqual(AuthenticationMethod.agent.title, "SSH 代理")
        XCTAssertNotNil(NSApp.mainMenu?.item(withTitle: "终端")?.submenu?.item(withTitle: "新建标签页"))

        let zhPills = ServerInspectorAdvancedSection.summaryPills(
            for: draft,
            restoreAtLaunch: true,
            supportsSystemOpenSSH: false
        )
        XCTAssertTrue(zhPills.contains { $0.text == "⇄ 1 条转发" })
        XCTAssertTrue(zhPills.contains { $0.text == "自启恢复" })

        await model.shutdown()
    }

    @MainActor
    func testSelfNodeFilteringCleanBrandDirsAndSilentMeshServerSyncWithoutAutoMonitoring() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("sm-mesh-sync-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let inprocDir = tempRoot.appendingPathComponent("mesh-inproc", isDirectory: true)
        try FileManager.default.createDirectory(at: inprocDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // 1. Default state directories flow from centralized BrandConstants.appSupportDirName (D4 Clean Reboot)
        XCTAssertTrue(
            MacInProcessCoreBridge.defaultStateDirectory().path
                .hasSuffix("/\(BrandConstants.appSupportDirName)/mesh-inproc")
        )
        XCTAssertTrue(
            MacInProcessCoreBridge.defaultDirectClientSSHStateDirectory().path
                .hasSuffix("/\(BrandConstants.appSupportDirName)/ssh-inproc")
        )

        // 2. Self-node exclusion + silent remote peer sync without starting monitoring
        let suiteName = "com.sshmon.tests.silentsync.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { testDefaults.removePersistentDomain(forName: suiteName) }

        let controller = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            customSocketPath: tempRoot.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: inprocDir,
            defaults: testDefaults
        )

        let ghostSelfServer = ServerDefinition(
            id: MeshPeerServerUUID.uuid(forNodeID: "node-this-mac"),
            name: "Ghost Self Mac",
            host: "peer.local",
            authentication: .agent,
            usesSSHConfig: false,
            peerNodeID: "node-this-mac",
            isPeerSelfHost: true
        )
        let model = AppModel(
            isDemo: false,
            sharedDirectory: tempRoot.appendingPathComponent("shared", isDirectory: true),
            autoLaunchMeshDaemon: false,
            customDefaults: testDefaults,
            customMeshController: controller,
            initialServers: [ghostSelfServer]
        )

        let localName = MeshDaemonController.defaultDeviceName()
        let nextStatus = MeshDaemonStatus(
            running: true,
            loggedIn: true,
            serverUrl: "https://api.sshmon.com",
            signalConnected: true,
            selfNodeId: "node-this-mac",
            selfPublicKey: "ed25519-self-pub",
            peers: [
                MeshPeerRuntimeStatus(
                    node: MeshNodeInfo(id: "node-this-mac", name: localName, osType: "darwin", publicKey: "ed25519-self-pub", online: true, allowHostMetrics: true, allowHostPTY: true),
                    linkType: .direct,
                    rttMillis: 1
                ),
                MeshPeerRuntimeStatus(
                    node: MeshNodeInfo(id: "node-old-local-ghost", name: localName, osType: "darwin", publicKey: "ed25519-old-pub", online: false, allowHostMetrics: true),
                    linkType: .disconnected,
                    rttMillis: 0
                ),
                MeshPeerRuntimeStatus(
                    node: MeshNodeInfo(id: "node-tokyo-linux", name: "Tokyo Prod", osType: "linux", publicKey: "ed25519-tokyo-pub", online: true, allowHostMetrics: true, allowHostPTY: true),
                    linkType: .relay,
                    rttMillis: 38
                )
            ]
        )

        controller.applyStatus(nextStatus)
        XCTAssertFalse(controller.status.peers.contains { $0.node.id == "node-this-mac" })
        XCTAssertEqual(controller.remotePeers.map(\.node.id), ["node-tokyo-linux"])
        XCTAssertEqual(controller.staleLocalPeers.map(\.node.id), ["node-old-local-ghost"])

        // Self ghost purged, remote peer silently added with deterministic UUIDv5 and monitoring OFF
        XCTAssertFalse(model.servers.contains { $0.peerNodeID == "node-this-mac" })
        let syncedRemote = try XCTUnwrap(model.servers.first { $0.peerNodeID == "node-tokyo-linux" })
        XCTAssertEqual(syncedRemote.id, MeshPeerServerUUID.uuid(forNodeID: "node-tokyo-linux"))
        XCTAssertFalse(model.states[syncedRemote.id]?.isMonitoring ?? true, "Silent sync must NEVER auto-start monitoring")
        XCTAssertFalse(model.states[syncedRemote.id]?.connecting ?? true)

        // Deleting synced server records dismissal so subsequent sync does not re-add it
        model.delete(server: syncedRemote)
        for _ in 0..<40 where model.isUpdatingServers {
            try await Task.sleep(for: .milliseconds(10))
        }
        model.reconcileMeshPeerServers()
        XCTAssertFalse(model.servers.contains { $0.peerNodeID == "node-tokyo-linux" })

        await model.shutdown()
    }

    @MainActor
    func testSplitTerminalRoutesFollowTheirOwnServiceEventsAfterMeshUpgrade() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let relayPeer = try XCTUnwrap(model.meshController.status.peers.first { $0.linkType == .relay })
        model.addOrSelectPeerSelfServer(relayPeer.node)
        try await waitForAirTTYTerminalState("demo peer server added") {
            model.servers.contains { $0.peerNodeID == relayPeer.node.id }
        }
        let peerServer = try XCTUnwrap(model.servers.first { $0.peerNodeID == relayPeer.node.id })

        let relay = AirTTYRoute(
            kind: .meshRelay, engine: .netd, rttMs: 31, peerService: .peer, observedAt: Date()
        )
        let direct = AirTTYRoute(
            kind: .meshDirect, engine: .netd, rttMs: 6, peerService: .peer, observedAt: Date()
        )
        let service = FakeConnectionService(defaultRoute: relay)
        let session = SSHTerminalSession(
            server: peerServer, isDemo: false, presenter: AuthenticationPresenter(),
            connectionService: service
        )
        model.terminalSessions.append(session)
        defer { session.stop() }
        let companion = try XCTUnwrap(session.splitRight())
        let first = try await openAirTTYTestTerminal(session, using: service, route: relay)
        let second = try await openAirTTYTestTerminal(companion, using: service, route: relay)

        XCTAssertTrue(session.isRelayFallback)
        let outcome = await model.performPeerDirectUpgrade(nodeID: relayPeer.node.id)
        XCTAssertTrue(outcome.isDirect)
        XCTAssertEqual(outcome.rttMillis, 6)
        XCTAssertNil(outcome.fallbackReason)
        XCTAssertEqual(session.meshLinkType, .relay)
        XCTAssertEqual(companion.meshLinkType, .relay)

        await service.emitRouteUpdate(direct, forSession: first.sessionID)
        try await waitForAirTTYTerminalState("first PTY switched to direct") {
            session.meshLinkType == .direct
        }
        XCTAssertEqual(session.latencyMilliseconds, 6)
        XCTAssertEqual(companion.meshLinkType, .relay)
        XCTAssertEqual(companion.latencyMilliseconds, 31)

        await service.emitRouteUpdate(direct, forSession: second.sessionID)
        try await waitForAirTTYTerminalState("second PTY switched to direct") {
            companion.meshLinkType == .direct
        }
        XCTAssertEqual(companion.latencyMilliseconds, 6)

        await model.shutdown()
    }
}
