import SSHMonShared
import AppKit
import Foundation
import SSHMonTestSupport
import SwiftTerm
import SwiftUI
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

/// Table-driven consistency tests proving that for every `WorkbenchStageContent` case,
/// the rendered `WorkbenchRootView` stage terminal identity matches `resolve(...).terminalSessionID`,
/// and pure `WorkbenchStageResolution.resolve(...)` enforces width==0, Bot-owned filtering, and zero fallbacks.
extension MacP205CDFix3RegressionTests {

    func test6_TableDrivenStageResolutionMatchesRenderedTerminalIdentity() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "fix3-matrix", host: "10.31.0.20", username: "dev", usesSSHConfig: false)
        let harness = try makeHarness(servers: [server])
        defer { cleanupHarness(harness) }
        let model = harness.model
        let service = harness.service

        // Standalone local & remote (with split) terminals.
        let (standaloneLocal, localTransport, standaloneLocalTab) = try await makeConnectedLocalPTY(in: model, title: "standalone-local")
        let standaloneRemotePane1 = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        standaloneRemotePane1.shellIntegrationAutoInject = false
        _ = try await openAirTTYTestTerminal(standaloneRemotePane1, using: service, route: testRoute)
        let standaloneRemotePane2 = try XCTUnwrap(standaloneRemotePane1.splitRight())
        standaloneRemotePane2.shellIntegrationAutoInject = false
        let ptySplit2 = try await nextAirTTYTestEvent(service.openedPTYHandles, "matrix split pane 2")
        await service.emitRouteUpdate(testRoute, forSession: ptySplit2.sessionID)
        await service.emitStateUpdate(.connected, forSession: ptySplit2.sessionID)
        try await waitForAirTTYTerminalState("matrix split pane 2 connected") {
            standaloneRemotePane2.status == .connected && standaloneRemotePane2.currentAttachmentIdentity != nil
        }

        // Bot-owned local & remote (with split) terminals.
        let (botLocal, _, botLocalTab) = try await makeConnectedLocalPTY(in: model, title: "bot-local")
        let botRemotePane1 = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        botRemotePane1.shellIntegrationAutoInject = false
        _ = try await openAirTTYTestTerminal(botRemotePane1, using: service, route: testRoute)
        let botRemotePane2 = try XCTUnwrap(botRemotePane1.splitRight())
        botRemotePane2.shellIntegrationAutoInject = false
        let botPtySplit2 = try await nextAirTTYTestEvent(service.openedPTYHandles, "matrix bot split pane 2")
        await service.emitRouteUpdate(testRoute, forSession: botPtySplit2.sessionID)
        await service.emitStateUpdate(.connected, forSession: botPtySplit2.sessionID)
        try await waitForAirTTYTerminalState("matrix bot split pane 2 connected") {
            botRemotePane2.status == .connected && botRemotePane2.currentAttachmentIdentity != nil
        }

        let localBot = model.workbenchBotStore.createBot(
            name: "LocalBot",
            goal: "",
            primaryNodeID: WorkbenchNodeItem.localMacNodeID,
            workingDirectory: "~",
            engine: "claude",
            initialSessionID: botLocalTab
        )
        let remoteBot = model.workbenchBotStore.createBot(
            name: "RemoteBot",
            goal: "",
            primaryNodeID: server.id,
            workingDirectory: "~",
            engine: "claude",
            initialSessionID: botRemotePane1.tabID
        )
        let archivedBot = model.workbenchBotStore.createBot(
            name: "ArchivedBot",
            goal: "",
            primaryNodeID: server.id,
            workingDirectory: "~",
            engine: "claude"
        )
        model.workbenchBotStore.archiveBot(archivedBot.id)

        // Pure width==0 & threshold unit checks (before mounting any window).
        let unlaidState = WorkbenchState(app: model.workbenchApp)
        unlaidState.selectedBotID = localBot.id
        unlaidState.botStageMode = .conversation
        unlaidState.botSplitTerminalVisible = true
        XCTAssertEqual(unlaidState.stageWidth, 0)
        XCTAssertEqual(
            model.resolveWorkbenchStage(in: unlaidState),
            .botConversation(botID: localBot.id),
            "stageWidth == 0 (unlaid out) MUST refuse to emit .botSplit"
        )

        unlaidState.updateStageWidth(WorkbenchStageResolution.minimumBotSplitStageWidth - 1)
        XCTAssertEqual(model.resolveWorkbenchStage(in: unlaidState), .botConversation(botID: localBot.id))
        unlaidState.updateStageWidth(WorkbenchStageResolution.minimumBotSplitStageWidth)
        XCTAssertEqual(
            model.resolveWorkbenchStage(in: unlaidState),
            .botSplit(botID: localBot.id, terminal: .local(tabID: botLocalTab, paneID: botLocal.id))
        )

        // Mount a real WorkbenchWindowController and drive every `WorkbenchStageContent` case in a table.
        let controller = model.workbenchRouter.ensureWindow(selecting: WorkbenchNodeItem.localMacNodeID, focus: false)
        defer { controller.detachAndClose() }
        controller.state.sidebarVisible = false
        controller.state.companionVisible = false

        struct MatrixCase {
            let label: String
            let windowWidth: CGFloat
            let setup: @MainActor () -> Void
            let expected: WorkbenchStageContent
        }

        let missingSessionID = TerminalTabID()
        let cases: [MatrixCase] = [
            MatrixCase(
                label: "empty-nil-selection",
                windowWidth: 1080,
                setup: {
                    controller.state.selectedBotID = nil
                    controller.state.selectedNodeID = WorkbenchNodeItem.localMacNodeID
                    controller.state.selectedSessionID = nil
                },
                expected: .empty
            ),
            MatrixCase(
                label: "empty-missing-selection-no-fallback",
                windowWidth: 1080,
                setup: {
                    controller.state.selectedBotID = nil
                    controller.state.selectedNodeID = server.id
                    controller.state.selectedSessionID = missingSessionID
                },
                expected: .empty
            ),
            MatrixCase(
                label: "empty-bot-owned-local-filtered",
                windowWidth: 1080,
                setup: {
                    controller.state.selectedBotID = nil
                    controller.state.selectedNodeID = WorkbenchNodeItem.localMacNodeID
                    controller.state.selectedSessionID = botLocalTab
                },
                expected: .empty
            ),
            MatrixCase(
                label: "empty-archived-bot",
                windowWidth: 1080,
                setup: {
                    controller.state.selectedBotID = archivedBot.id
                    controller.state.botStageMode = .conversation
                    controller.state.botSplitTerminalVisible = false
                },
                expected: .empty
            ),
            MatrixCase(
                label: "botConversation-no-split",
                windowWidth: 1080,
                setup: {
                    controller.state.selectedBotID = localBot.id
                    controller.state.botStageMode = .conversation
                    controller.state.botSplitTerminalVisible = false
                },
                expected: .botConversation(botID: localBot.id)
            ),
            MatrixCase(
                label: "botConversation-narrow-hides-split",
                windowWidth: 780,
                setup: {
                    controller.state.selectedBotID = localBot.id
                    controller.state.botStageMode = .conversation
                    controller.state.botSplitTerminalVisible = true
                },
                expected: .botConversation(botID: localBot.id)
            ),
            MatrixCase(
                label: "botConversation-missing-terminal-mode",
                windowWidth: 1080,
                setup: {
                    controller.state.selectedBotID = localBot.id
                    controller.state.botStageMode = .terminal(missingSessionID)
                    controller.state.botSplitTerminalVisible = false
                },
                expected: .botConversation(botID: localBot.id)
            ),
            MatrixCase(
                label: "botSplit-local",
                windowWidth: 1080,
                setup: {
                    controller.state.selectedBotID = localBot.id
                    controller.state.botStageMode = .conversation
                    controller.state.botSplitTerminalVisible = true
                },
                expected: .botSplit(botID: localBot.id, terminal: .local(tabID: botLocalTab, paneID: botLocal.id))
            ),
            MatrixCase(
                label: "botSplit-remote-split-pane2",
                windowWidth: 1080,
                setup: {
                    botRemotePane1.splitContainer.focus(botRemotePane2.id, makeFirstResponder: false)
                    controller.state.selectedBotID = remoteBot.id
                    controller.state.botStageMode = .conversation
                    controller.state.botSplitTerminalVisible = true
                },
                expected: .botSplit(
                    botID: remoteBot.id,
                    terminal: .remote(tabID: botRemotePane1.tabID, paneID: botRemotePane2.id)
                )
            ),
            MatrixCase(
                label: "botTerminal-local-narrow-allowed",
                windowWidth: 780,
                setup: {
                    controller.state.selectedBotID = localBot.id
                    controller.state.botStageMode = .terminal(botLocalTab)
                    controller.state.botSplitTerminalVisible = false
                },
                expected: .botTerminal(botID: localBot.id, terminal: .local(tabID: botLocalTab, paneID: botLocal.id))
            ),
            MatrixCase(
                label: "botTerminal-remote-split-pane2",
                windowWidth: 1080,
                setup: {
                    botRemotePane1.splitContainer.focus(botRemotePane2.id, makeFirstResponder: false)
                    controller.state.selectedBotID = remoteBot.id
                    controller.state.botStageMode = .terminal(botRemotePane1.tabID)
                    controller.state.botSplitTerminalVisible = false
                },
                expected: .botTerminal(
                    botID: remoteBot.id,
                    terminal: .remote(tabID: botRemotePane1.tabID, paneID: botRemotePane2.id)
                )
            ),
            MatrixCase(
                label: "localTerminal-standalone",
                windowWidth: 1080,
                setup: {
                    controller.state.selectedBotID = nil
                    controller.state.selectedNodeID = WorkbenchNodeItem.localMacNodeID
                    controller.state.selectedSessionID = standaloneLocalTab
                },
                expected: .localTerminal(tabID: standaloneLocalTab, paneID: standaloneLocal.id)
            ),
            MatrixCase(
                label: "remoteTerminal-standalone-pane1",
                windowWidth: 1080,
                setup: {
                    standaloneRemotePane1.splitContainer.focus(standaloneRemotePane1.id, makeFirstResponder: false)
                    controller.state.selectedBotID = nil
                    controller.state.selectedNodeID = server.id
                    controller.state.selectedSessionID = standaloneRemotePane1.tabID
                },
                expected: .remoteTerminal(tabID: standaloneRemotePane1.tabID, paneID: standaloneRemotePane1.id)
            ),
            MatrixCase(
                label: "remoteTerminal-standalone-pane2",
                windowWidth: 1080,
                setup: {
                    standaloneRemotePane1.splitContainer.focus(standaloneRemotePane2.id, makeFirstResponder: false)
                    controller.state.selectedBotID = nil
                    controller.state.selectedNodeID = server.id
                    controller.state.selectedSessionID = standaloneRemotePane1.tabID
                },
                expected: .remoteTerminal(tabID: standaloneRemotePane1.tabID, paneID: standaloneRemotePane2.id)
            ),
        ]

        for testCase in cases {
            controller.window.setFrame(
                NSRect(x: 80, y: 80, width: testCase.windowWidth, height: 700),
                display: true
            )
            testCase.setup()
            controller.window.contentView?.layoutSubtreeIfNeeded()
            try await waitForAirTTYTerminalState("stage rendered for \(testCase.label)") {
                let resolved = model.resolveWorkbenchStage(in: controller.state)
                guard resolved == testCase.expected else { return false }
                let mountedShells = Self.collectMountedShellViews(in: controller.window.contentView)
                if let expectedID = testCase.expected.terminalSessionID {
                    return mountedShells.contains(where: { $0.driver?.id == expectedID.rawValue })
                }
                return mountedShells.isEmpty
            }

            let resolved = model.resolveWorkbenchStage(in: controller.state)
            XCTAssertEqual(resolved, testCase.expected, "Case \(testCase.label): resolved stage mismatch")

            let renderedTerminalID = Self.renderedStageTerminalID(
                in: controller.window.contentView,
                model: model
            )
            XCTAssertEqual(
                renderedTerminalID,
                resolved.terminalSessionID,
                "Case \(testCase.label): rendered stage terminal ID must equal resolve(...).terminalSessionID"
            )
            XCTAssertEqual(
                model.captureActiveWorkbenchWriteTarget(in: controller.state, window: controller.window)?.sessionID,
                resolved.terminalSessionID?.rawValue,
                "Case \(testCase.label): captured writeTarget must equal resolve(...).terminalSessionID"
            )
        }

        let peer = model.createAdditionalWorkbenchWindow(selecting: WorkbenchNodeItem.localMacNodeID, focus: false)
        model.selectWorkbenchSession(nodeID: WorkbenchNodeItem.localMacNodeID, sessionID: standaloneLocalTab, in: peer)
        try await waitForAirTTYTerminalState("local palette target") {
            model.captureActiveWorkbenchWriteTarget(in: peer.state, window: peer.window)?.sessionID == standaloneLocal.id.rawValue
        }
        let palette = TerminalCommandPaletteController(snippetStore: TerminalSnippetStore(defaults: .init()))
        // Palette delivery uses immediate writes. PTY write histories don't publish Observation changes.
        palette.present(model: model, in: peer, showPanel: false)
        palette.dispatchCommandToTerminal("echo local", execute: true)
        let localCommand = try await localTransport.nextImmediateWrite("local command")
        XCTAssertEqual(localCommand, Data("echo local\r".utf8))
        XCTAssertTrue(ptySplit2.writtenData.isEmpty)

        let (remoteWrites, remoteReceipt) = AsyncStream<Data>.makeStream()
        defer { remoteReceipt.finish() }
        ptySplit2.setWriteAction { remoteReceipt.yield($0) }
        palette.present(model: model, in: controller, showPanel: false)
        palette.dispatchCommandToTerminal("echo remote", execute: true)
        let remoteCommand = try await nextAirTTYTestEvent(remoteWrites, "remote split command")
        XCTAssertEqual(remoteCommand, Data("echo remote\r".utf8))

        await model.shutdown()
    }

    private static func collectMountedShellViews(in root: NSView?) -> [SSHShellView] {
        guard let root else { return [] }
        var result: [SSHShellView] = []
        if let shell = root as? SSHShellView, !shell.isHiddenOrHasHiddenAncestor {
            result.append(shell)
        }
        for subview in root.subviews {
            result.append(contentsOf: collectMountedShellViews(in: subview))
        }
        return result
    }

    private static func collectAccessibilityIdentifiers(in root: NSView?) -> [String] {
        guard let root else { return [] }
        var ids: [String] = []
        let id = root.accessibilityIdentifier()
        if !id.isEmpty { ids.append(id) }
        for subview in root.subviews {
            ids.append(contentsOf: collectAccessibilityIdentifiers(in: subview))
        }
        return ids
    }

    private static func renderedStageTerminalID(
        in root: NSView?,
        model: AppModel
    ) -> TerminalPaneID? {
        let mounted = collectMountedShellViews(in: root)
        guard !mounted.isEmpty else { return nil }
        // First check SwiftUI-exposed stage accessibility identifier if present on hosting tree.
        for identifier in collectAccessibilityIdentifiers(in: root) {
            if let exposedID = WorkbenchStageAccessibility.terminalSessionID(fromIdentifier: identifier),
               mounted.contains(where: { $0.driver?.id == exposedID.rawValue }) {
                return exposedID
            }
        }
        // Derive directly from the mounted live `SSHShellView`s in the stage hierarchy.
        if mounted.count == 1 {
            return mounted[0].driver.map { TerminalPaneID($0.id) }
        }
        // Multiple mounted panes belong to a remote split tree; identify the focused displayed pane.
        let mountedIDs = Set(mounted.compactMap { $0.driver?.id })
        for tab in model.terminalSessions {
            let displayed = tab.splitContainer.displaySession.id
            if mountedIDs.contains(displayed.rawValue) {
                return displayed
            }
        }
        return nil
    }

    // MARK: - Shared Test Harness Helpers

    struct Harness {
        let model: AppModel
        let service: FakeConnectionService
        let stateDir: URL
        let defaults: AirTTYPreferences
    }

    func makeHarness(servers: [ServerDefinition]) throws -> Harness {
        let defaults = AirTTYPreferences()
        let stateDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-fix3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        let service = FakeConnectionService(defaultRoute: testRoute)
        let meshCtrl = MeshDaemonController(
            isDemo: false,
            autoLaunchDaemon: false,
            dataRoot: AirTTYDataRoot.process.paths,
            customSocketPath: stateDir.appendingPathComponent("ctrl.sock").path,
            customStateDirectory: stateDir,
            defaults: defaults
        )
        meshCtrl.applyStatus(MeshDaemonStatus(
            running: true,
            activePTYCount: 0,
            loggedIn: true,
            serverUrl: "https://mesh.airtty.test",
            signalConnected: true,
            selfNodeId: "node-mac-01",
            selfPublicKey: "ed25519-pub-node-mac-01",
            user: MeshUserInfo(id: "fix3-user", username: "alice"),
            peers: []
        ))
        let model = AppModel(
            isDemo: false,
            autoLaunchMeshDaemon: false,
            storage: .memory(defaults: defaults),
            customMeshController: meshCtrl,
            initialServers: servers,
            connectionService: service
        )
        return Harness(model: model, service: service, stateDir: stateDir, defaults: defaults)
    }

    func cleanupHarness(_ harness: Harness) {
        if FileManager.default.fileExists(atPath: harness.stateDir.path) {
            do { try FileManager.default.removeItem(at: harness.stateDir) } catch {
                XCTFail("Failed to remove temp state dir: \(error)")
            }
        }
    }

    func makeConnectedLocalPTY(
        in model: AppModel,
        title: String
    ) async throws -> (LocalPTYSession, ControlledTerminalPTYTransport, tab: TerminalTabID) {
        let request = WorkbenchLaunchRequest(
            nodeID: WorkbenchNodeItem.localMacNodeID,
            directory: "~",
            preset: .custom,
            customCommand: title
        )
        let session = LocalPTYSession(
            request: request,
            isDemo: false,
            isDark: true,
            defaults: model.defaults,
            appearanceStore: model.terminalAppearanceStore,
            connectionService: nil,
            localPTYLauncher: nil,
            checkpoints: model.terminalCheckpointStore,
            checkpointing: nil,
            isDirectDaemon: true
        )
        let transport = ControlledTerminalPTYTransport()
        session.controller.startCustomTransport(
            transport,
            hostingResolver: DemoTerminalHostingResolver(),
            size: TerminalSize(cols: 80, rows: 24)
        )
        let tab = TerminalTabID()
        model.registerLocalPTYSession(session, as: tab)
        try await waitForAirTTYTerminalState("local PTY \(title) attached") {
            session.isRunning && session.isConnected && session.core?.writeTarget != nil
        }
        transport.emitOutput("\u{1b}[?2004h")
        try await waitForAirTTYTerminalState("local PTY \(title) bracketed paste ready") {
            session.core?.state.modes.bracketedPasteMode == true
        }
        return (session, transport, tab)
    }
}
