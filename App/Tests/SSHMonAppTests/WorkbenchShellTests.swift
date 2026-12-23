import AppKit
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

final class WorkbenchShellTests: XCTestCase {
    @MainActor
    func testThisMacIsAlwaysPinnedFirstEvenWithoutRemoteServers() async {
        _ = NSApplication.shared
        let suiteName = "com.airtty.tests.workbench.nodes.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(
            isDemo: false,
            autoLaunchMeshDaemon: false,
            customDefaults: defaults,
            initialServers: []
        )
        let nodes = model.workbenchNodes
        XCTAssertEqual(nodes.count, 1)
        XCTAssertEqual(nodes[0].id, WorkbenchNodeItem.localMacNodeID)
        XCTAssertEqual(nodes[0].name, "This Mac")
        XCTAssertTrue(nodes[0].isLocal)
        XCTAssertTrue(nodes[0].isOnline)
        XCTAssertEqual(nodes[0].routeSource.state, .hidden)
        await model.shutdown()
    }

    @MainActor
    func testNodeBadgesUseObservedRoutesAndIgnoreHostSuffixes() async throws {
        _ = NSApplication.shared
        let sshHost = ServerDefinition(name: "prod-jp", host: "203.0.113.10", username: "ops")
        let lanHost = ServerDefinition(name: "studio-lan", host: "mac-studio.local", username: "ops")
        let meshHost = ServerDefinition(
            name: "gpu-01",
            host: "peer.local",
            username: "",
            peerNodeID: "node-gpu-01",
            isPeerSelfHost: true
        )
        let model = AppModel(
            isDemo: false,
            autoLaunchMeshDaemon: false,
            initialServers: [sshHost, lanHost, meshHost]
        )
        let nodes = model.workbenchNodes
        XCTAssertEqual(nodes.map(\.name), ["This Mac", "prod-jp", "studio-lan", "gpu-01"])
        XCTAssertEqual(nodes.map(\.routeSource.state), [.hidden, .hidden, .hidden, .disconnected])
        let peerRoute = AirTTYRoute(kind: .meshDirect, engine: .netd, rttMs: 7, peerService: .peer, observedAt: .now)
        let peer = MeshPeerRuntimeStatus(node: .init(id: "node-gpu-01", name: "GPU", online: true), route: peerRoute)
        model.meshController.status.peers = [peer]
        XCTAssertEqual(model.workbenchNodes.last?.routeSource.route, peerRoute)
        let hostSSH = ServerDefinition(
            name: "GPU SSH", host: "127.0.0.1", username: "gpu", peerNodeID: peer.node.id, peerRouteMode: .hostSSH
        )
        let subnet = ServerDefinition(
            name: "Behind GPU", host: "10.0.0.4", username: "db", peerNodeID: peer.node.id, peerRouteMode: .subnet
        )
        XCTAssertEqual(model.routeSource(for: hostSSH).route, peerRoute)
        XCTAssertEqual(model.routeSource(for: subnet).state, .hidden)
        let session = try XCTUnwrap(model.createAdditionalTerminalSession(for: meshHost.id))
        session.status = .connecting
        XCTAssertEqual(model.workbenchNodes.last?.routeSource.summary(languageCode: "zh"), "等待路由")
        let relay = AirTTYRoute(kind: .meshRelay, engine: .netd, rttMs: -1, peerService: .peer, observedAt: .now)
        session.sessionSnapshot = .init(route: relay, state: .connected)
        XCTAssertEqual(model.workbenchNodes.last?.routeSource.route, relay)
        XCTAssertEqual(model.routeSource(for: peer).route, relay)
        XCTAssertEqual(model.routeSource(for: hostSSH).route, relay)
        XCTAssertEqual(model.routeSource(for: subnet).state, .hidden)
        session.stop()
        XCTAssertEqual(model.routeSource(for: peer).route, peerRoute)
        await model.shutdown()
    }

    @MainActor
    func testHostRowUsesLatestRouteAcrossTerminalAndMonitorUntilEachCloses() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "build", host: "build.local", username: "ops")
        let model = AppModel(isDemo: false, autoLaunchMeshDaemon: false, initialServers: [server])
        addTeardownBlock { @MainActor in await model.shutdown() }
        let host = try XCTUnwrap(model.states[server.id])
        let terminal = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        let service = FakeConnectionService()
        let direct = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 7, observedAt: .now)
        let updated = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 0, observedAt: .distantPast)
        host.beginMonitoring()
        XCTAssertEqual(model.routeSource(for: server).summary(languageCode: "zh"), "等待路由")
        await service.emitRouteUpdate(direct, forSession: "monitor")
        host.monitorSession = await service.events.current.sessions["monitor"]
        terminal.status = .connecting
        XCTAssertEqual(model.routeSource(for: server).route, direct)
        await service.emitRouteUpdate(updated, forSession: "terminal")
        await service.emitStateUpdate(.connected, forSession: "terminal")
        let current = await service.events.current.sessions["terminal"]
        terminal.sessionSnapshot = try XCTUnwrap(current)
        XCTAssertEqual(model.workbenchNodes.last?.routeSource.route, updated)
        await service.emitStateUpdate(.connected, forSession: "monitor")
        host.monitorSession = await service.events.current.sessions["monitor"]
        XCTAssertEqual(model.routeSource(for: server).route, updated)
        await service.emitRouteUpdate(direct, forSession: "monitor")
        host.monitorSession = await service.events.current.sessions["monitor"]
        XCTAssertEqual(model.routeSource(for: server).route, direct)
        XCTAssertEqual(terminal.routeSource.route, updated)
        host.finishConnection()
        XCTAssertEqual(model.routeSource(for: server).route, updated)
        terminal.stop()
        XCTAssertEqual(model.routeSource(for: server).state, .hidden)
    }

    @MainActor
    func testTierCApprovalDisallowsWorkspaceGrantAndDowngradesSafely() async {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let now = Date()
        let tierC = WorkbenchPendingApproval(
            id: "appr-c",
            sessionID: UUID(),
            nodeID: WorkbenchNodeItem.localMacNodeID,
            nodeTitle: "This Mac",
            agentKind: .claude,
            toolName: "Bash",
            commandPreview: "git push origin main",
            targetPath: nil,
            riskTier: .tierC,
            createdAt: now,
            expiresAt: now.addingTimeInterval(300)
        )
        let tierB = WorkbenchPendingApproval(
            id: "appr-b",
            sessionID: UUID(),
            nodeID: WorkbenchNodeItem.localMacNodeID,
            nodeTitle: "This Mac",
            agentKind: .codex,
            toolName: "Edit",
            commandPreview: "edit README.md",
            targetPath: "README.md",
            riskTier: .tierB,
            createdAt: now,
            expiresAt: now.addingTimeInterval(300)
        )
        XCTAssertFalse(tierC.allowsWorkspaceGrant)
        XCTAssertTrue(tierB.allowsWorkspaceGrant)

        var recorded: [(String, WorkbenchApprovalDecision)] = []
        model.workbenchApp.onResolveApproval = { approval, decision in
            recorded.append((approval.id, decision))
        }
        model.workbenchApp.pendingApprovals = [tierC, tierB]

        model.resolveWorkbenchApproval(tierC, decision: .allowWorkspace)
        XCTAssertFalse(model.workbenchApp.workspaceAllowedRules.contains(tierC.workspaceRuleKey))
        XCTAssertEqual(model.workbenchApp.autoApprovedCount, 0)
        XCTAssertEqual(recorded.first?.0, "appr-c")
        XCTAssertEqual(recorded.first?.1, .allowOnce)

        model.resolveWorkbenchApproval(tierB, decision: .allowWorkspace)
        XCTAssertTrue(model.workbenchApp.workspaceAllowedRules.contains(tierB.workspaceRuleKey))
        // Manual approval adds the workspace rule without counting as a silent auto-approval.
        XCTAssertEqual(model.workbenchApp.autoApprovedCount, 0)
        XCTAssertTrue(model.workbenchApp.pendingApprovals.isEmpty)

        // Subsequent matching Tier B request IS silently auto-approved and increments `autoApprovedCount`.
        let tierBFollowup = WorkbenchPendingApproval(
            id: "appr-b-2",
            sessionID: tierB.sessionID,
            nodeID: tierB.nodeID,
            nodeTitle: "This Mac",
            agentKind: .codex,
            toolName: "Edit",
            commandPreview: "edit CHANGELOG.md",
            targetPath: "CHANGELOG.md",
            riskTier: .tierB,
            createdAt: now,
            expiresAt: now.addingTimeInterval(300)
        )
        XCTAssertFalse(model.enqueueWorkbenchApproval(tierBFollowup))
        XCTAssertEqual(model.workbenchApp.autoApprovedCount, 1)
        XCTAssertTrue(model.workbenchApp.pendingApprovals.isEmpty)

        // Matching Tier C request is NEVER silently auto-approved even if a rule key matches.
        model.workbenchApp.workspaceAllowedRules.insert(tierC.workspaceRuleKey)
        XCTAssertTrue(model.enqueueWorkbenchApproval(tierC))
        XCTAssertEqual(model.workbenchApp.autoApprovedCount, 1)
        XCTAssertEqual(model.workbenchApp.pendingApprovals.count, 1)
        await model.shutdown()
    }

    @MainActor
    func testQuickLauncherSupportsLocalMacPresetsAndWave2PlugInHook() async {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)

        let launcher = model.makeWorkbenchWindow()
        model.launchWorkbenchSession(WorkbenchLaunchRequest(
            nodeID: WorkbenchNodeItem.localMacNodeID,
            directory: "~/repo",
            preset: .claudeCode,
            customCommand: ""
        ), in: launcher)
        XCTAssertEqual(model.workbenchApp.localSessions.count, 1)
        XCTAssertEqual(model.workbenchApp.localSessions.first?.agentKind, .claude)
        XCTAssertEqual(model.workbenchApp.localSessions.first?.directory, "~/repo")
        XCTAssertEqual(model.workbenchApp.localSessions.first?.launchCommand, "claude")

        let hookSessionID = UUID()
        var hookCalled = false
        model.workbenchApp.onSpawnLocalPTYSession = { request in
            hookCalled = true
            XCTAssertEqual(request.preset, .antigravity)
            XCTAssertEqual(request.resolvedCommand, "agy")
            return hookSessionID
        }
        model.launchWorkbenchSession(WorkbenchLaunchRequest(
            nodeID: WorkbenchNodeItem.localMacNodeID,
            directory: "~",
            preset: .antigravity,
            customCommand: ""
        ), in: launcher)
        XCTAssertTrue(hookCalled)
        XCTAssertEqual(launcher.state.selectedSessionID, hookSessionID)
        await model.shutdown()
    }

    @MainActor
    func testDetachedSessionAppearsInWorkbenchNodesAfterWindowClose() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let hostID = try XCTUnwrap(model.servers.first?.id)
        let workspace = try XCTUnwrap(model.openWorkspaceTerminal(for: hostID))
        let session = try XCTUnwrap(workspace.terminalSession)
        session.tabState.status = .connected

        workspace.detachAndCloseWindow()

        let node = try XCTUnwrap(model.workbenchNodes.first { $0.id == hostID })
        let mapped = try XCTUnwrap(node.sessions.first { $0.id == session.id })
        XCTAssertTrue(mapped.isConnected)
        XCTAssertTrue(mapped.isDetached)
        await model.shutdown()
    }

    @MainActor
    func testWorkbenchDetachBreaksHostingCycleAndTracksSessionPresentation() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let hostA = model.servers[0].id
        let hostB = model.servers[1].id
        let sessionA1 = try XCTUnwrap(model.createAdditionalTerminalSession(for: hostA))
        let sessionA2 = try XCTUnwrap(model.createAdditionalTerminalSession(for: hostA))
        let sessionB = try XCTUnwrap(model.createAdditionalTerminalSession(for: hostB))
        sessionA1.tabState.status = .connected
        sessionA2.tabState.status = .connected
        sessionB.tabState.status = .connected

        let controller = model.workbenchRouter.ensureWindow(selecting: hostA, focus: false)
        model.selectWorkbenchSession(nodeID: hostA, sessionID: sessionA1.id, in: controller)
        XCTAssertTrue(sessionA1.isPresented)
        XCTAssertFalse(sessionA2.isPresented)

        // Switching sessions clears previous session's `isPresented` atomically.
        model.selectWorkbenchSession(nodeID: hostA, sessionID: sessionA2.id, in: controller)
        XCTAssertFalse(sessionA1.isPresented)
        XCTAssertTrue(sessionA2.isPresented)

        // Switching node to hostB clears sessionA2 unless hosted elsewhere.
        let externalWorkspace = try XCTUnwrap(model.openWorkspaceTerminal(for: hostA, inNewWindow: true))
        externalWorkspace.openTerminal(for: hostA, session: sessionA2, focus: false)
        model.selectWorkbenchSession(nodeID: hostB, sessionID: sessionB.id, in: controller)
        XCTAssertTrue(sessionA2.isPresented, "Session simultaneously hosted in WorkspaceWindow must stay presented")
        XCTAssertTrue(sessionB.isPresented)

        // Closing WorkbenchWindow detaches presented sessions and tears down hosting controller / strong ref.
        controller.detachAndClose()
        XCTAssertNil(controller.window.contentViewController)
        XCTAssertTrue(model.workbenchWindows.isEmpty)
        XCTAssertFalse(sessionB.isPresented)
        XCTAssertEqual(sessionB.status, .connected)

        // Reopening restores `isPresented` on the active remote session.
        let reopened = model.workbenchRouter.ensureWindow(selecting: hostB, focus: false)
        XCTAssertTrue(sessionB.isPresented)
        reopened.detachAndClose()
        externalWorkspace.forceCloseAndDisconnect()
        await model.shutdown()
    }

    @MainActor
    func testInlineApprovalDoesNotLeakAcrossSiblingSessionsOnSameNode() {
        let sessionA = WorkbenchSessionItem(
            id: UUID(), nodeID: WorkbenchNodeItem.localMacNodeID, title: "claude",
            directory: "~", statusText: "ok", isConnected: true, isDetached: false,
            hasUnreadOutput: false, launchCommand: "claude",
            agentKind: .claude, turnState: .waitingApproval, pendingApproval: nil, isDemoPreview: true
        )
        let sessionB = WorkbenchSessionItem(
            id: UUID(), nodeID: WorkbenchNodeItem.localMacNodeID, title: "zsh",
            directory: "~", statusText: "ok", isConnected: true, isDetached: false,
            hasUnreadOutput: false, launchCommand: nil,
            agentKind: nil, turnState: .idle, pendingApproval: nil, isDemoPreview: true
        )
        let now = Date()
        let approvalForA = WorkbenchPendingApproval(
            id: "appr-a", sessionID: sessionA.id, nodeID: WorkbenchNodeItem.localMacNodeID,
            nodeTitle: "This Mac", agentKind: .claude, toolName: "Bash",
            commandPreview: "git push", targetPath: nil, riskTier: .tierC,
            createdAt: now, expiresAt: now.addingTimeInterval(300)
        )
        XCTAssertEqual(
            WorkbenchRootView.matchingApproval(in: [approvalForA], remoteTerminal: nil, localSession: sessionA)?.id,
            "appr-a"
        )
        XCTAssertNil(
            WorkbenchRootView.matchingApproval(in: [approvalForA], remoteTerminal: nil, localSession: sessionB)
        )
    }

    @MainActor
    func testResolveApprovalClearsLocalSessionAndProbeRegistryAndLazySFTPStaysPure() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let hostID = try XCTUnwrap(model.servers.first?.id)
        XCTAssertNil(model.existingSFTPSession(for: hostID))
        XCTAssertTrue(model.sftpSessions.isEmpty)
        let state = WorkbenchState(app: model.workbenchApp)
        model.ensureWorkbenchSFTPSessionPresented(for: hostID, in: state)
        XCTAssertTrue(model.existingSFTPSession(for: hostID)?.isPresented == true)
        model.syncWorkbenchPresentedSFTP(for: nil, in: state)
        XCTAssertFalse(model.existingSFTPSession(for: hostID)?.isPresented == true)

        let now = Date()
        let localID = UUID()
        let localApproval = WorkbenchPendingApproval(
            id: "local-1", sessionID: localID, nodeID: WorkbenchNodeItem.localMacNodeID,
            nodeTitle: "This Mac", agentKind: .claude, toolName: "Edit",
            commandPreview: "edit a.swift", targetPath: nil, riskTier: .tierB,
            createdAt: now, expiresAt: now.addingTimeInterval(300)
        )
        model.workbenchApp.localSessions = [
            WorkbenchSessionItem(
                id: localID, nodeID: WorkbenchNodeItem.localMacNodeID, title: "claude",
                directory: "~", statusText: "ok", isConnected: true, isDetached: false,
                hasUnreadOutput: false, launchCommand: "claude",
                agentKind: .claude, turnState: .waitingApproval, pendingApproval: localApproval, isDemoPreview: true
            )
        ]
        model.resolveWorkbenchApproval(localApproval, decision: .deny)
        XCTAssertNil(model.workbenchApp.localSessions.first?.pendingApproval)
        XCTAssertEqual(model.workbenchApp.localSessions.first?.turnState, .idle)

        let probePane = try XCTUnwrap(model.createAdditionalTerminalSession(for: hostID))
        probePane.tabState.activityState = .waitingApproval
        TerminalApprovalRegistry.shared.sync(session: probePane)
        let synthesized = try XCTUnwrap(model.allWorkbenchPendingApprovals.first { $0.id == "probe-\(probePane.id.uuidString)" })
        model.resolveWorkbenchApproval(synthesized, decision: .allowOnce)
        XCTAssertNil(TerminalApprovalRegistry.shared.firstEntry(for: hostID))

        // Close remote tab helper updates revision & removes from terminalSessions.
        let beforeRev = model.workspaceRevision
        model.requestCloseRemoteTab(probePane.id, in: nil)
        XCTAssertGreaterThan(model.workspaceRevision, beforeRev)
        XCTAssertNil(model.session(byTabID: probePane.id))
        await model.shutdown()
    }

    @MainActor
    func testWorkbenchAndWorkspaceSharingSessionStayStableAcrossLayoutPasses() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let hostID = try XCTUnwrap(model.servers.first?.id)
        let workspace = try XCTUnwrap(model.openWorkspaceTerminal(for: hostID))
        let session = try XCTUnwrap(workspace.terminalSession)

        let workbench = model.workbenchRouter.ensureWindow(selecting: hostID, focus: false)
        let expectedMinWidth = min(760, (NSScreen.main?.visibleFrame.width ?? 1440) - 48)
        XCTAssertGreaterThanOrEqual(workbench.window.frame.width, expectedMinWidth)

        workspace.window.layoutIfNeeded()
        workbench.window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(60))

        XCTAssertTrue(session.isPresented)
        XCTAssertNotNil(session.terminal.superview)
        workbench.detachAndClose()
        workspace.window.layoutIfNeeded()
        XCTAssertTrue(session.terminal.window === workspace.window)
        workspace.forceCloseAndDisconnect()
        await model.shutdown()
    }
}
