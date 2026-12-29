import AppKit
import XCTest
import SSHMonTestSupport
@testable import SSHMonApp
@testable import SSHMonCore

extension MacColdRestoreAndLifecycleTests {
    func testDirectoryAttachRenameAndTerminateOnlyOnPeer() async throws {
        _ = NSApplication.shared
        let peer = ServerDefinition(name: "Studio", host: "peer.test", username: "ops",
                                    usesSSHConfig: false, peerNodeID: "peer", isPeerSelfHost: true)
        let h = try makeIsolatedTestHarness(servers: [peer])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let service = h.service.fakePTYSessions
        let info = directoryFixture()
        await service.insert(info)
        await service.insert(info, peerNodeID: "peer")
        await model.refreshSessions(on: "peer")
        await model.refreshSessions(on: "node-mac-01")
        let key = TerminalSessionKey.hosted(accountID: try XCTUnwrap(model.trustedIdentityProvider.activeAccountID),
                                             hostNodeID: "peer", ptySessionID: "pty")
        let row = try XCTUnwrap(model.directoryRows.first { $0.id == key })
        XCTAssertTrue(row.actions.contains(.attach))
        try await model.manage(.rename, target: model.managementTarget(row), name: "Build")
        let renamed = try XCTUnwrap(model.directoryRows.first { $0.id == key })
        XCTAssertEqual(renamed.hostInfo?.name, "Build")
        try await model.manage(.terminate, target: model.managementTarget(renamed))
        let remote = try await service.list(peerNodeID: "peer")
        let local = try await service.list()
        XCTAssertTrue(remote.isEmpty)
        XCTAssertEqual(local.first?.name, info.name)
        XCTAssertTrue(h.service.openedPTYRequests.isEmpty)
        await model.shutdown()
    }

    func directoryFixture(visitor: Bool = false) -> AirTTYPTYSessionInfo {
        let date = Date().addingTimeInterval(-4_320)
        return .init(ptySessionID: visitor ? "shared" : "pty", shellGeneration: 1,
                     name: visitor ? "协作调试" : "Release Build", nameIsDefault: false,
                     opener: .init(kind: visitor ? .share : .ownDevice, deviceName: "Studio",
                                   shareID: visitor ? "share" : nil, shareLabel: nil, shareExpiresAt: nil),
                     route: testRoute, serverID: nil, labels: nil, attachments: [],
                     cols: 80, rows: 24, baseOffset: 0, currentOffset: 5, exited: false, exitCode: nil,
                     createdAt: date, lastActivityAt: date, detachedAt: nil)
    }
}

extension MacColdRestoreAndLifecycleTests {
    func testOfflineHistoryReusesCoreAndForgetsWithoutClosingHost() async throws {
        _ = NSApplication.shared
        let peer = ServerDefinition(name: "Studio", host: "peer.test", username: "ops",
                                    usesSSHConfig: false, peerNodeID: "peer", isPeerSelfHost: true)
        let h = try makeIsolatedTestHarness(servers: [peer])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let session = try XCTUnwrap(model.makeTerminalSession(for: peer.id))
        session.shellIntegrationAutoInject = false
        let handle = try await openAirTTYTestTerminal(session, using: h.service, route: testRoute)
        let pty = try XCTUnwrap(handle.ptySessionID)
        handle.emitOutput("saved screen\r\n")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "saved screen")
        await session.detach()
        model.removeSettledRemoteTab(session.tabID)
        let peers = model.meshController.status.peers
        model.meshController.status.peers = [
            .init(node: .init(id: "peer", name: "Studio", online: false, allowHostMetrics: true, allowHostPTY: true))
        ]
        await model.readSessionArchives()
        let key = TerminalSessionKey.hosted(accountID: try XCTUnwrap(model.trustedIdentityProvider.activeAccountID),
                                             hostNodeID: "peer", ptySessionID: pty)
        let saved = try XCTUnwrap(model.directoryRows.first { $0.id == key })
        XCTAssertEqual(saved.checkpoint?.serverID, peer.id.uuidString)
        XCTAssertEqual(saved.liveness, .unknownOffline)
        XCTAssertFalse(saved.actions.contains(.reconnectNew))
        try await model.manage(.viewHistory, target: model.managementTarget(saved))
        let restoredRef = try XCTUnwrap(model.directoryRows.first { $0.id == key }?.openTab)
        XCTAssertEqual(restoredRef.paneID, session.id)
        let restored = try XCTUnwrap(model.directoryPane(restoredRef))
        let core = try XCTUnwrap(restored.core)
        _ = try await waitForAirTTYTerminalOutput(restored, containing: "saved screen")
        XCTAssertTrue(restored.isHistoryOnly)
        XCTAssertFalse(restored.terminal.acceptsShellInput)
        XCTAssertEqual(h.service.openedPTYRequests.count, 1)
        let info = try await h.service.fakePTYSessions.list()
        let original = try XCTUnwrap(info.first { $0.ptySessionID == pty })
        await h.service.fakePTYSessions.insert(original, peerNodeID: "peer")
        model.meshController.status.peers = peers
        try await waitForAirTTYTerminalState("peer automatically refreshed on return") {
            model.directoryRows.contains { $0.id == key && $0.liveness == .live }
        }
        let live = try XCTUnwrap(model.directoryRows.first { $0.id == key })
        XCTAssertTrue(live.actions.contains(.attach))
        try await model.manage(.attach, target: model.managementTarget(live))
        let resumed = try await nextAirTTYTestEvent(h.service.openedPTYHandles, "observe original PTY")
        XCTAssertTrue(core === restored.core)
        XCTAssertEqual(model.terminalSessions.count, 1)
        XCTAssertEqual(h.service.openedPTYRequests.last?.resume?.ptySessionID, pty)
        XCTAssertEqual(h.service.openedPTYRequests.last?.resume?.attachIntent, .observe)
        try await waitForAirTTYTerminalState("resumed") { restored.currentAttachmentIdentity != nil }
        let active = try XCTUnwrap(model.directoryRows.first { $0.id == key })
        try await model.manage(.forgetHistory, target: model.managementTarget(active))
        XCTAssertEqual(resumed.closeRequestCount, 0)
        XCTAssertTrue(model.terminalSessions.isEmpty)
        XCTAssertFalse(model.sessionCatalog.checkpoints.contains { $0.key == key })
        await model.shutdown()
    }

    func testHostRemovalDetachesSplitLeafAndRevokesSavedHistory() async throws {
        _ = NSApplication.shared
        let a = ServerDefinition(name: "Keep", host: "keep.test", username: "alice", usesSSHConfig: false)
        let b = ServerDefinition(name: "Remove", host: "remove.test", username: "alice", usesSSHConfig: false)
        let h = try makeIsolatedTestHarness(servers: [a, b])
        scheduleDirectoryCleanup(h.stateDir)
        let root = try XCTUnwrap(h.model.makeTerminalSession(for: a.id))
        root.shellIntegrationAutoInject = false
        let keep = try await openAirTTYTestTerminal(root, using: h.service, route: testRoute)
        let pane = try XCTUnwrap(root.splitRight(server: b))
        let retiring = try await nextAirTTYTestEvent(h.service.openedPTYHandles, "split")
        try await waitForAirTTYTerminalState("active split") { pane.currentAttachmentIdentity != nil }
        for (handle, session) in [(keep, root), (retiring, pane)] {
            handle.emitOutput("host screen\r\n")
            _ = try await waitForAirTTYTerminalOutput(session, containing: "host screen")
            await session.core?.saveCheckpoint()
        }
        let account = try XCTUnwrap(h.model.trustedIdentityProvider.activeAccountID)
        await h.model.readSessionArchives()
        XCTAssertEqual(Set(h.model.sessionCatalog.checkpoints.compactMap(\.serverID)), [a.id.uuidString, b.id.uuidString])
        try await h.model.removeTerminalHost(b.id).value
        await pane.core?.saveCheckpoint()
        await h.model.readSessionArchives()
        XCTAssertEqual(h.model.sessionCatalog.checkpoints.map(\.sessionID), [root.id.rawValue])
        XCTAssertEqual(retiring.detachCount, 1)
        XCTAssertEqual(retiring.closeRequestCount, 0)
        XCTAssertEqual(keep.detachCount, 0)
        XCTAssertEqual(root.splitContainer.leafIDs, [root.id])
        let layout = try XCTUnwrap(h.model.workspaceLayoutStore.load(forAccountID: account))
        XCTAssertEqual(layout.workbenchTabs.flatMap(\.leaves).map(\.sessionID), [root.id])
        await h.model.shutdown()
    }

    func testNoKeyWindowNewTabAlwaysLocal() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        let delegate = ApplicationDelegate(keyWindowProvider: { nil })
        delegate.configureForTesting(model: model)
        model.selectedID = try XCTUnwrap(model.servers.first?.id)
        let count = model.workbenchApp.localSessions.count
        delegate.newTerminalTab(nil)
        XCTAssertEqual(model.workbenchApp.localSessions.count, count + 1)
        XCTAssertEqual(model.workbenchNodes.first?.routeSource.state, .hidden)
        await model.shutdown()
    }
}

extension MacColdRestoreAndLifecycleTests {
    func testCancelForgetAndRejectReplacedHostTarget() async throws {
        _ = NSApplication.shared
        var respond: (@MainActor (NSApplication.ModalResponse) -> Void)?
        let sheets = MacTerminalCloseConfirmation(presentSheet: { _, _, complete in respond = complete })
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        var deleted = false
        sheets.presentManagement(MacTerminalCloseConfirmation.makeForgetAlert(title: "A", hasLiveSessions: true),
                                 in: window) { deleted = true }
        try XCTUnwrap(respond)(.alertSecondButtonReturn)
        XCTAssertFalse(deleted)
        respond = nil

        let peer = ServerDefinition(name: "Studio", host: "peer.test", username: "ops",
                                    usesSSHConfig: false, peerNodeID: "peer", isPeerSelfHost: true)
        let h = try makeIsolatedTestHarness(servers: [peer], closeConfirmation: sheets)
        scheduleDirectoryCleanup(h.stateDir)
        let service = h.service.fakePTYSessions
        var original = directoryFixture()
        await service.insert(original, peerNodeID: "peer")
        await h.model.refreshSessions(on: "peer")
        let row = try XCTUnwrap(h.model.directoryRows.first)
        h.model.requestManagement(.terminate, row: row, in: window)
        original.shellGeneration += 1
        await service.insert(original, peerNodeID: "peer")
        try XCTUnwrap(respond)(.alertFirstButtonReturn)
        try await waitForAirTTYTerminalState("remote termination resolved") {
            h.model.sessionCatalog.notice != nil || h.model.directoryRows.isEmpty
        }
        let remaining = try await service.list(peerNodeID: "peer")
        XCTAssertEqual(remaining.first?.shellGeneration, original.shellGeneration)
        XCTAssertEqual(h.model.sessionCatalog.notice, "会话已变化，未执行。")
        await h.model.shutdown()
    }

    func testUnconfirmedSplitAndExitedSiblingBothKeepHistory() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "Keep", host: "keep.test", username: "alice", usesSSHConfig: false)
        let h = try makeIsolatedTestHarness(servers: [server])
        scheduleDirectoryCleanup(h.stateDir)
        let root = try XCTUnwrap(h.model.makeTerminalSession(for: server.id))
        root.shellIntegrationAutoInject = false
        let first = try await openAirTTYTestTerminal(root, using: h.service, route: testRoute)
        let other = try XCTUnwrap(root.splitRight(server: server))
        let second = try await nextAirTTYTestEvent(h.service.openedPTYHandles, "split")
        try await waitForAirTTYTerminalState("live sibling") { other.currentAttachmentIdentity != nil }
        for (handle, session) in [(first, root), (second, other)] {
            handle.emitOutput("preserve me\r\n")
            _ = try await waitForAirTTYTerminalOutput(session, containing: "preserve me")
            await session.core?.saveCheckpoint()
        }
        second.scriptExitCode(0)
        second.finishOutput()
        try await waitForAirTTYTerminalState("sibling exited") { other.status == .ended }
        let outcome = await h.model.closeUnattachedRemoteTab(root.tabID)
        XCTAssertEqual(outcome, .targetChanged)
        XCTAssertEqual(first.closeRequestCount, 0)
        XCTAssertEqual(root.splitContainer.leafIDs, [root.id])
        await h.model.readSessionArchives()
        XCTAssertEqual(Set(h.model.sessionCatalog.checkpoints.map(\.sessionID)), [root.id.rawValue, other.id.rawValue])
        await h.model.shutdown()
    }
}

extension MacColdRestoreAndLifecycleTests {
    func testPaneFocusAndCloseDisplayStayOnRequestedLeaf() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "Local", host: "studio.test", username: "alice", usesSSHConfig: false)
        let h = try makeIsolatedTestHarness(servers: [server])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let root = try XCTUnwrap(model.makeTerminalSession(for: server.id))
        root.shellIntegrationAutoInject = false
        let keep = try await openAirTTYTestTerminal(root, using: h.service, route: testRoute)
        let pane = try XCTUnwrap(root.splitRight(server: server))
        let other = try await nextAirTTYTestEvent(h.service.openedPTYHandles, "split")
        try await waitForAirTTYTerminalState("split ready") { pane.currentAttachmentIdentity != nil }
        root.splitContainer.focus(root.id)
        await model.refreshSessions(on: "node-mac-01")
        let row = try XCTUnwrap(model.directoryRows.first { $0.openTab?.paneID == pane.id })
        XCTAssertEqual(row.openTab?.tabID, root.tabID)
        XCTAssertEqual(model.serverID(for: row), server.id)
        if case .hosted = row.id {
            XCTAssertEqual(model.sessionLocation(for: row), WorkbenchNodeItem.localMacNodeID)
        } else {
            XCTAssertEqual(model.sessionLocation(for: row), server.id)
        }
        try await model.manage(.focus, target: model.managementTarget(row))
        XCTAssertEqual(root.splitContainer.focusedSessionID, pane.id)
        XCTAssertEqual(Set(model.commandsForTab(root.tabID).map(\.action)), row.actions)
        let active = try XCTUnwrap(model.directoryRows.first { $0.openTab?.paneID == pane.id })
        let action: TerminalSessionAction = active.actions.contains(.detach) ? .detach : .closeDisplay
        try await model.manage(action, target: model.managementTarget(active))
        XCTAssertEqual(root.splitContainer.leafIDs, [root.id])
        XCTAssertEqual(keep.detachCount, 0)
        XCTAssertEqual(other.detachCount, 1)
        XCTAssertEqual(other.closeRequestCount, 0)
        XCTAssertEqual(h.service.openedPTYRequests.count, 2)
        await model.shutdown()
    }

    func testOwnerVisitorCommandsAndLocalUpdates() async throws {
        _ = NSApplication.shared
        let peer = ServerDefinition(name: "Studio", host: "peer.test", username: "ops",
                                    usesSSHConfig: false, peerNodeID: "peer", isPeerSelfHost: true)
        let h = try makeIsolatedTestHarness(servers: [peer])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let visitor = directoryFixture(visitor: true)
        await h.service.fakePTYSessions.insert(visitor)
        await h.service.fakePTYSessions.insert(visitor, peerNodeID: "peer")
        await model.refreshSessions(on: "peer")
        try await waitForAirTTYTerminalState("SSE adds local visitor") { model.directoryRows.count == 2 }
        for row in model.directoryRows {
            guard case .hosted(_, let host, _) = row.id else { return XCTFail("Expected hosted") }
            let expected: Set<TerminalSessionAction> = host == "peer"
                ? [.attach, .terminate]
                : [.attach, .terminate, .revokeShare]
            XCTAssertEqual(Set(model.commands(for: row, in: nil).map(\.action)), expected)
        }
        let menu = MacSessionMenuBar(model: model)
        menu.menuNeedsUpdate(menu)
        XCTAssertEqual(menu.items.map { $0.submenu?.items.count ?? 0 }.sorted(), [2, 3])
        XCTAssertTrue(h.service.openedPTYRequests.isEmpty)
        await model.shutdown()
    }
}

extension MacColdRestoreAndLifecycleTests {
    func testUnopenedArchiveForgetNeverStartsOrTerminatesShell() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "Keep", host: "keep.test", username: "alice", usesSSHConfig: false)
        let h = try makeIsolatedTestHarness(servers: [server])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let session = try XCTUnwrap(model.makeTerminalSession(for: server.id))
        session.shellIntegrationAutoInject = false
        let handle = try await openAirTTYTestTerminal(session, using: h.service, route: testRoute)
        handle.emitOutput("unopened archive\r\n")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "unopened archive")
        await session.detach()
        model.removeSettledRemoteTab(session.tabID)
        await model.readSessionArchives()
        let row = try XCTUnwrap(model.directoryRows.first { $0.checkpoint?.sessionID == session.id.rawValue })
        XCTAssertNil(row.openTab)
        try await model.manage(.forgetHistory, target: model.managementTarget(row))
        XCTAssertTrue(model.sessionCatalog.checkpoints.isEmpty)
        XCTAssertTrue(model.sessionCatalog.pending.isEmpty)
        XCTAssertEqual(h.service.openedPTYRequests.count, 1)
        XCTAssertEqual(handle.closeRequestCount, 0)
        await model.shutdown()
    }

    func testRemovingRootHostPromotesOtherServerWithoutClosingIt() async throws {
        _ = NSApplication.shared
        let a = ServerDefinition(name: "Retire", host: "retire.test", username: "alice", usesSSHConfig: false)
        let b = ServerDefinition(name: "Keep", host: "keep.test", username: "alice", usesSSHConfig: false)
        let h = try makeIsolatedTestHarness(servers: [a, b])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let root = try XCTUnwrap(model.makeTerminalSession(for: a.id))
        root.shellIntegrationAutoInject = false
        let retired = try await openAirTTYTestTerminal(root, using: h.service, route: testRoute)
        let other = try XCTUnwrap(root.splitRight(server: b))
        let kept = try await nextAirTTYTestEvent(h.service.openedPTYHandles, "split")
        try await waitForAirTTYTerminalState("split live") { other.currentAttachmentIdentity != nil }
        let core = try XCTUnwrap(other.core)
        try await model.removeTerminalHost(a.id).value
        XCTAssertEqual(model.terminalSessions.map(\.tabID), [other.tabID])
        XCTAssertTrue(model.session(byTabID: other.tabID)?.splitContainer.displaySession.core === core)
        XCTAssertEqual(retired.closeRequestCount, 0)
        XCTAssertEqual(retired.detachCount, 1)
        XCTAssertEqual(kept.detachCount, 0)
        XCTAssertEqual(kept.closeRequestCount, 0)
        let account = try XCTUnwrap(model.trustedIdentityProvider.activeAccountID)
        let layout = try XCTUnwrap(model.workspaceLayoutStore.load(forAccountID: account))
        XCTAssertEqual(layout.workbenchTabs.flatMap(\.leaves).map(\.sessionID), [other.id])
        await model.shutdown()
    }

    func testDirectoryAttachUsesArchivedControlLease() async throws {
        _ = NSApplication.shared
        let peer = ServerDefinition(name: "Studio", host: "peer.test", username: "ops",
                                    usesSSHConfig: false, peerNodeID: "peer", isPeerSelfHost: true)
        let h = try makeIsolatedTestHarness(servers: [peer])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let session = try XCTUnwrap(model.makeTerminalSession(for: peer.id))
        session.shellIntegrationAutoInject = false
        let handle = try await openAirTTYTestTerminal(session, using: h.service, route: testRoute)
        let pty = try XCTUnwrap(handle.ptySessionID)
        handle.emitOutput("saved screen\r\n")
        _ = try await waitForAirTTYTerminalOutput(session, containing: "saved screen")
        let lease = "lease-dir"
        handle.emitEvent(.controlChanged(AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: lease
        )))
        try await waitForAirTTYTerminalState("controller lease") {
            session.core?.state.controlRole == .controller && session.core?.state.controlState?.controlLease == lease
        }
        await session.detach()
        model.removeSettledRemoteTab(session.tabID)
        let account = try XCTUnwrap(model.trustedIdentityProvider.activeLogin)
        let archives = try await model.terminalCheckpointStore.all(for: account)
        let saved = try XCTUnwrap(archives.compactMap(\.checkpoint).first { $0.ptySessionID == pty })
        XCTAssertEqual(saved.controlLease, lease)
        let listed = try await h.service.fakePTYSessions.list()
        await h.service.fakePTYSessions.insert(try XCTUnwrap(listed.first { $0.ptySessionID == pty }), peerNodeID: "peer")
        await model.readSessionArchives()
        await model.refreshSessions(on: "peer")
        let key = TerminalSessionKey.hosted(accountID: try XCTUnwrap(model.trustedIdentityProvider.activeAccountID),
                                             hostNodeID: "peer", ptySessionID: pty)
        try await waitForAirTTYTerminalState("unopened live row") {
            guard let row = model.directoryRows.first(where: { $0.id == key }) else { return false }
            return row.openTab == nil && row.actions.contains(.attach) && row.checkpoint != nil
        }
        let row = try XCTUnwrap(model.directoryRows.first { $0.id == key })
        let fresh = try await model.terminalCheckpointStore.all(for: account)
        let latest = try XCTUnwrap(fresh.compactMap(\.checkpoint).first { $0.ptySessionID == pty })
        let expected = AirTTYPTYControlState.resume(
            ptySessionID: pty, resumeOffset: 0, archive: latest, confirmed: nil
        ).resume
        XCTAssertEqual(expected.attachIntent, .auto)
        XCTAssertEqual(expected.controlLease, lease)
        async let opened: FakePTYHandle = nextAirTTYTestEvent(h.service.openedPTYHandles, "leased attach")
        try await model.manage(.attach, target: model.managementTarget(row))
        _ = try await opened
        XCTAssertEqual(h.service.openedPTYRequests.last?.resume, expected)
        await model.shutdown()
    }
}
