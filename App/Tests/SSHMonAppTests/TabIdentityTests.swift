import AppKit
import XCTest
import SSHMonTestSupport
@testable import SSHMonApp
@testable import SSHMonCore

/// TAB-identity: every tab, local or remote, has its own UUID. Closing, replacing,
/// detaching or losing its first pane, removing that pane's host and a cold
/// restore all leave the tab's identity, its selection and its bot binding intact.
extension MacColdRestoreAndLifecycleTests {
    private var tabMac: UUID { WorkbenchNodeItem.localMacNodeID }

    private func insertLivePTYs(_ ids: [String], into service: FakeConnectionService) async {
        let opener = AirTTYPTYSessionInfo.Opener(kind: .thisDevice, deviceName: "Mac", shareID: nil,
                                                 shareLabel: nil, shareExpiresAt: nil)
        for id in ids {
            await service.fakePTYSessions.insert(AirTTYPTYSessionInfo(
                ptySessionID: id, shellGeneration: 1, name: "shell", nameIsDefault: true,
                opener: opener, route: testRoute, serverID: "local", labels: nil, attachments: [],
                cols: 80, rows: 24, baseOffset: 0, currentOffset: 0, exited: false, exitCode: nil,
                createdAt: Date(), lastActivityAt: Date(), detachedAt: Date()))
        }
    }

    private func tabRecord(_ tabID: TerminalTabID, server: UUID, isLocal: Bool,
                           leaves: [(TerminalPaneID, String)]) -> MacWorkspaceLayoutManifest.TabRecord {
        var tree = TerminalSplitTree(leaf: leaves[0].0)
        for leaf in leaves.dropFirst() { tree.split(tree.leaves.last!, axis: .horizontal, inserting: leaf.0) }
        return .init(tabID: tabID, serverID: server, isLocal: isLocal, splitTree: tree,
                     leaves: leaves.map { .init(sessionID: $0.0, serverID: server, isLocal: isLocal,
                                                ptySessionID: $0.1, localDirectory: isLocal ? "/tmp" : nil) })
    }

    /// Defects 4 and the cold-restore round trip: the remote tab keeps its UUID after
    /// its first pane closes, so the bot bound to it still receives its commands.
    func testRemoteTabKeepsIdentityAndBotAfterFirstPaneClosesAcrossColdRestore() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "tab-host", host: "10.40.0.5", username: "ops", usesSSHConfig: false)
        let tabID = TerminalTabID(), first = TerminalPaneID(), second = TerminalPaneID()
        let writer = try makeIsolatedTestHarness(servers: [server])
        scheduleDirectoryCleanup(writer.stateDir)
        await writer.model.coldRestoreTask?.value
        let account = try XCTUnwrap(writer.model.trustedIdentityProvider.activeAccountID)
        await writer.model.shutdown()
        try writer.model.workspaceLayoutStore.save(.init(
            workbenchTabs: [tabRecord(tabID, server: server.id, isLocal: false,
                                      leaves: [(first, "pty-first"), (second, "pty-second")])],
            windows: [.workbench(windowID: UUID(), frameString: nil, selectedNodeID: server.id, selectedTabID: tabID)]
        ), forAccountID: account)

        let firstService = FakeConnectionService(defaultRoute: testRoute)
        await insertLivePTYs(["pty-first", "pty-second"], into: firstService)
        let first1 = try makeIsolatedTestHarness(servers: [server], service: firstService, sharedStateDir: writer.stateDir)
        await first1.model.coldRestoreTask?.value
        let tab = try XCTUnwrap(first1.model.session(byTabID: tabID), "Cold restore keeps the tab UUID")
        XCTAssertEqual(tab.tabID, tabID)
        XCTAssertEqual(tab.splitContainer.leafIDs, [first, second])
        XCTAssertEqual(first1.model.workbenchWindows.first?.state.selectedSessionID, tabID)
        tab.splitContainer.removeSettledPane(first)
        XCTAssertEqual(first1.model.session(byTabID: tabID)?.splitContainer.leafIDs, [second])
        try first1.model.saveSessionLayout()
        let saved = try XCTUnwrap(first1.model.workspaceLayoutStore.load(forAccountID: account))
        XCTAssertEqual(saved.workbenchTabs.map(\.tabID), [tabID], "Closing the first pane keeps the tab UUID")
        XCTAssertEqual(saved.workbenchTabs.first?.leaves.map(\.sessionID), [second])
        XCTAssertEqual(saved.windows.first?.selectedTabID, tabID)
        await first1.model.shutdown()

        let secondService = FakeConnectionService(defaultRoute: testRoute)
        await insertLivePTYs(["pty-second"], into: secondService)
        let reader = try makeIsolatedTestHarness(servers: [server], service: secondService, sharedStateDir: writer.stateDir)
        await reader.model.coldRestoreTask?.value
        let model = reader.model
        let restored = try XCTUnwrap(model.session(byTabID: tabID), "A second cold restore keeps the tab UUID")
        XCTAssertEqual(restored.splitContainer.leafIDs, [second])
        let window = try XCTUnwrap(model.workbenchWindows.first)
        XCTAssertEqual(window.state.selectedSessionID, tabID)
        XCTAssertEqual(model.resolveWorkbenchStage(in: window.state), .remoteTerminal(tabID: tabID, paneID: second))

        let bot = model.workbenchBotStore.createBot(name: "Remote", primaryNodeID: server.id, initialSessionID: tabID)
        let pane = restored.splitContainer.displaySession
        pane.shellIntegrationAutoInject = false
        let handle = try await nextAirTTYTestEvent(secondService.openedPTYHandles, "surviving pane attached")
        await secondService.emitRouteUpdate(testRoute, forSession: handle.sessionID)
        await secondService.emitStateUpdate(.connected, forSession: handle.sessionID)
        handle.emitOutput("\u{1b}]133;A\u{07}ops@a:~$ \u{1b}]133;B\u{07}pytest -q\r\n"
            + "\u{1b}]133;C\u{07}42 passed\r\n\u{1b}]133;D;0\u{07}")
        try await waitForAirTTYTerminalState("completion synced to the tab's bot") {
            model.workbenchBotStore.bot(id: bot.id)?.messages.contains { $0.sessionID == tabID && $0.command == "pytest -q" } == true
        }
        await model.shutdown()
    }

    /// Defect 3: with the first leaf gone and no archive, both kinds of tab keep their
    /// UUID and every window keeps its selection instead of showing an empty stage.
    func testFirstLeafLostOnColdRestoreKeepsTabAndSelection() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "lost-host", host: "10.40.0.6", username: "ops", usesSSHConfig: false)
        let remoteTab = TerminalTabID(), localTab = TerminalTabID(), remoteLive = TerminalPaneID(), localLive = TerminalPaneID()
        let writer = try makeIsolatedTestHarness(servers: [server])
        scheduleDirectoryCleanup(writer.stateDir)
        await writer.model.coldRestoreTask?.value
        let account = try XCTUnwrap(writer.model.trustedIdentityProvider.activeAccountID)
        await writer.model.shutdown()
        try writer.model.workspaceLayoutStore.save(.init(
            workbenchTabs: [
                tabRecord(remoteTab, server: server.id, isLocal: false, leaves: [(TerminalPaneID(), "gone-r"), (remoteLive, "live-r")]),
                tabRecord(localTab, server: tabMac, isLocal: true, leaves: [(TerminalPaneID(), "gone-l"), (localLive, "live-l")])
            ],
            windows: [
                .workbench(windowID: UUID(), frameString: nil, selectedNodeID: server.id, selectedTabID: remoteTab),
                .workbench(windowID: UUID(), frameString: nil, selectedNodeID: tabMac, selectedTabID: localTab)
            ]
        ), forAccountID: account)

        let service = FakeConnectionService(defaultRoute: testRoute)
        await insertLivePTYs(["live-r", "live-l"], into: service)
        let reader = try makeIsolatedTestHarness(servers: [server], service: service, sharedStateDir: writer.stateDir)
        await reader.model.coldRestoreTask?.value
        let model = reader.model
        XCTAssertEqual(model.session(byTabID: remoteTab)?.splitContainer.leafIDs, [remoteLive])
        XCTAssertEqual(model.workbenchApp.localTabs[localTab]?.leafIDs, [localLive])
        let windows = model.workbenchWindows
        XCTAssertEqual(windows.map(\.state.selectedSessionID), [remoteTab, localTab])
        XCTAssertEqual(windows.map { model.resolveWorkbenchStage(in: $0.state) }, [
            .remoteTerminal(tabID: remoteTab, paneID: remoteLive),
            .localTerminal(tabID: localTab, paneID: localLive)
        ])
        await model.shutdown()
    }

    /// Defect 2 (remote): focusing a tab's first pane from the session list moves focus
    /// off its sibling, so ⌘W then closes the pane the user picked.
    func testSessionListFocusOnRemoteFirstPaneLeavesSibling() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "Studio", host: "peer.test", username: "ops",
                                      usesSSHConfig: false, peerNodeID: "peer", isPeerSelfHost: true)
        let h = try makeIsolatedTestHarness(servers: [server])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let first = try XCTUnwrap(model.makeTerminalSession(for: server.id))
        first.shellIntegrationAutoInject = false
        let handle = try await openAirTTYTestTerminal(first, using: h.service, route: testRoute)
        let sibling = try XCTUnwrap(first.splitRight())
        _ = try await nextAirTTYTestEvent(h.service.openedPTYHandles, "sibling")
        try await waitForAirTTYTerminalState("sibling live") { sibling.currentAttachmentIdentity != nil }
        let all = try await h.service.fakePTYSessions.list()
        await h.service.fakePTYSessions.insert(try XCTUnwrap(all.first { $0.ptySessionID == handle.ptySessionID }),
                                               peerNodeID: "peer")
        first.splitContainer.focus(sibling.id, makeFirstResponder: false)
        await model.refreshSessions(on: "peer")
        let row = try XCTUnwrap(model.directoryRows.first { $0.openTab?.paneID == first.id })
        XCTAssertEqual(row.openTab?.tabID, first.tabID)
        XCTAssertNotEqual(first.tabID.rawValue, first.id.rawValue, "A tab UUID never names one of its panes")
        try await model.manage(.focus, target: model.managementTarget(row))
        XCTAssertEqual(first.splitContainer.focusedSessionID, first.id)
        await model.shutdown()
    }

    /// Defect 2 (local) and defect 1 (local): focus lands on the first pane, and a
    /// reopened first pane gets a new tab instead of taking over the tab that kept its sibling.
    func testLocalFirstPaneFocusAndReopenKeepTheTab() async throws {
        _ = NSApplication.shared
        let h = try makeIsolatedTestHarness(servers: [])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        func pane() -> LocalPTYSession {
            let pane = LocalPTYSession(request: .init(nodeID: tabMac, directory: "/tmp", preset: .loginShell, customCommand: ""),
                isDemo: false, isDark: true, defaults: model.defaults, appearanceStore: model.terminalAppearanceStore,
                connectionService: nil, localPTYLauncher: nil, checkpoints: model.terminalCheckpointStore,
                checkpointing: nil, isDirectDaemon: true)
            pane.controller.startCustomTransport(ControlledTerminalPTYTransport(), hostingResolver: DemoTerminalHostingResolver(),
                                                 size: TerminalSize(cols: 80, rows: 24))
            return pane
        }
        let first = pane(), sibling = pane()
        let tabID = TerminalTabID()
        model.registerLocalPTYSession(first, as: tabID)
        let tab = try XCTUnwrap(model.workbenchApp.localTabs[tabID])
        var tree = TerminalSplitTree(leaf: first.id)
        tree.split(first.id, axis: .horizontal, inserting: sibling.id)
        tab.restoreSplitLayout(tree: tree, companions: [sibling])
        tab.focus(sibling.id, makeFirstResponder: false)
        await model.refreshSessions(on: "node-mac-01")
        let row = try XCTUnwrap(model.directoryRows.first { $0.openTab?.paneID == first.id })
        XCTAssertEqual(row.openTab?.tabID, tabID)
        try await model.manage(.focus, target: model.managementTarget(row))
        XCTAssertEqual(tab.focusedSessionID, first.id)

        model.settleLocalPTYForgetOutcome(.forgotten, sessionID: first.id)
        XCTAssertEqual(model.workbenchApp.localTabs[tabID]?.leafIDs, [sibling.id])
        let reopened = try XCTUnwrap(model.restoreLocalLeaf(.init(sessionID: first.id, serverID: tabMac, isLocal: true,
            instanceNumber: 1, splitPaneSlot: 0, localDirectory: "/tmp", checkpointRead: nil, openIntent: .new,
            restorationMode: .historyOnly, ptySessionID: nil), trigger: .request))
        XCTAssertNotEqual(reopened, tabID)
        XCTAssertEqual(model.workbenchApp.localTabs[tabID]?.leafIDs, [sibling.id], "The sibling's tab is untouched")
        XCTAssertEqual(model.workbenchApp.localTabs[reopened]?.leafIDs, [first.id])
        await model.shutdown()
    }

    /// Removing the host of a tab's first pane keeps the tab: its UUID, its selection
    /// and its bot binding stay, and the surviving pane hosts it.
    func testRemovingFirstPanesHostKeepsTabIdentityAndBot() async throws {
        _ = NSApplication.shared
        let retiring = ServerDefinition(name: "Retire", host: "retire.test", username: "alice", usesSSHConfig: false)
        let kept = ServerDefinition(name: "Keep", host: "keep.test", username: "alice", usesSSHConfig: false)
        let h = try makeIsolatedTestHarness(servers: [retiring, kept])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let root = try XCTUnwrap(model.makeTerminalSession(for: retiring.id))
        root.shellIntegrationAutoInject = false
        _ = try await openAirTTYTestTerminal(root, using: h.service, route: testRoute)
        let survivor = try XCTUnwrap(root.splitRight(server: kept))
        _ = try await nextAirTTYTestEvent(h.service.openedPTYHandles, "split")
        try await waitForAirTTYTerminalState("split live") { survivor.currentAttachmentIdentity != nil }
        let tabID = root.tabID
        let bot = model.workbenchBotStore.createBot(name: "Mixed", primaryNodeID: kept.id, initialSessionID: tabID)
        try await model.removeTerminalHost(retiring.id).value
        let tab = try XCTUnwrap(model.session(byTabID: tabID), "The tab keeps its UUID")
        XCTAssertTrue(tab === survivor)
        XCTAssertEqual(tab.splitContainer.leafIDs, [survivor.id])
        XCTAssertEqual(model.workbenchBotStore.bot(owningSession: tabID)?.id, bot.id, "The bot stays bound")
        let account = try XCTUnwrap(model.trustedIdentityProvider.activeAccountID)
        XCTAssertEqual(model.workspaceLayoutStore.load(forAccountID: account)?.workbenchTabs.map(\.tabID), [tabID])
        await model.shutdown()
    }
}
