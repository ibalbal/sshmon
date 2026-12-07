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
        XCTAssertEqual(nodes[0].tier, .local)
        XCTAssertTrue(nodes[0].isLocal)
        XCTAssertTrue(nodes[0].isOnline)
        XCTAssertEqual(nodes[0].rttMillis, 0)
        await model.shutdown()
    }

    @MainActor
    func testRemoteNodeTierAnnotationsMapSSHLocalAndMesh() async {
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
        XCTAssertEqual(nodes.map(\.tier), [.local, .tier1SSH, .tier2SMLD, .tier3Mesh])
        await model.shutdown()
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
        model.workbenchState.onResolveApproval = { approval, decision in
            recorded.append((approval.id, decision))
        }
        model.workbenchState.pendingApprovals = [tierC, tierB]

        model.resolveWorkbenchApproval(tierC, decision: .allowWorkspace)
        XCTAssertFalse(model.workbenchState.workspaceAllowedRules.contains(tierC.workspaceRuleKey))
        XCTAssertEqual(model.workbenchState.autoApprovedCount, 0)
        XCTAssertEqual(recorded.first?.0, "appr-c")
        XCTAssertEqual(recorded.first?.1, .allowOnce)

        model.resolveWorkbenchApproval(tierB, decision: .allowWorkspace)
        XCTAssertTrue(model.workbenchState.workspaceAllowedRules.contains(tierB.workspaceRuleKey))
        XCTAssertEqual(model.workbenchState.autoApprovedCount, 1)
        XCTAssertTrue(model.workbenchState.pendingApprovals.isEmpty)
        await model.shutdown()
    }

    @MainActor
    func testQuickLauncherSupportsLocalMacPresetsAndWave2PlugInHook() async {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)

        model.launchWorkbenchSession(WorkbenchLaunchRequest(
            nodeID: WorkbenchNodeItem.localMacNodeID,
            directory: "~/repo",
            preset: .claudeCode,
            customCommand: ""
        ))
        XCTAssertEqual(model.workbenchState.localSessions.count, 1)
        XCTAssertEqual(model.workbenchState.localSessions.first?.agentKind, .claude)
        XCTAssertEqual(model.workbenchState.localSessions.first?.directory, "~/repo")
        XCTAssertEqual(model.workbenchState.localSessions.first?.launchCommand, "claude")

        let hookSessionID = UUID()
        var hookCalled = false
        model.workbenchState.onSpawnLocalPTYSession = { request in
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
        ))
        XCTAssertTrue(hookCalled)
        XCTAssertEqual(model.workbenchState.selectedSessionID, hookSessionID)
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
    func testLocalPTYRoutingHelperRecognizesThisMacAndSelfNode() {
        XCTAssertTrue(TerminalConnectionDriver.shouldRouteToLocalPTY(isLocalMac: true, peerNodeID: nil, selfNodeID: nil))
        XCTAssertTrue(TerminalConnectionDriver.shouldRouteToLocalPTY(isLocalMac: false, peerNodeID: "node-a", selfNodeID: "node-a"))
        XCTAssertFalse(TerminalConnectionDriver.shouldRouteToLocalPTY(isLocalMac: false, peerNodeID: "node-b", selfNodeID: "node-a"))
    }
}
