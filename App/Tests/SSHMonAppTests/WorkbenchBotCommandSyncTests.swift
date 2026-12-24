import AppKit
import XCTest
import SSHMonTestSupport
@testable import SSHMonApp
@testable import SSHMonCore

/// BOT-sync: a tab bound to a bot reports the finished commands of every pane it
/// holds, however the pane joined the tab. The panes are fed through a controlled
/// transport; the subscription under test is always the one the app installs.
extension MacColdRestoreAndLifecycleTests {
    private var botMac: UUID { WorkbenchNodeItem.localMacNodeID }

    func testNewBotTerminalSyncsItsCommands() async throws {
        let model = try botSyncModel()
        let tabID = try XCTUnwrap(model.spawnOwnedBotSession(on: botMac))
        let bot = model.workbenchBotStore.createBot(name: "New", primaryNodeID: botMac, initialSessionID: tabID)
        let transport = try await feed(try XCTUnwrap(model.workbenchApp.localTabs[tabID]).displaySession)

        run("make test", output: "all green", in: transport)

        try await waitSynced(model, "make test", tab: tabID)
        XCTAssertEqual(model.workbenchBotStore.bot(id: bot.id)?.messages.last?.outputExcerpt, "all green")
        await model.shutdown()
    }

    func testColdRestoredBotTerminalSyncsEveryPane() async throws {
        let model = try botSyncModel()
        let tabID = TerminalTabID()
        let first = TerminalPaneID()
        let second = TerminalPaneID()
        var tree = TerminalSplitTree(leaf: first)
        tree.split(first, axis: .horizontal, inserting: second)
        model.restoreLocalTab(.init(tabID: tabID, serverID: botMac, isLocal: true, isForeground: true, splitTree: tree,
            leaves: [first, second].enumerated().map { index, paneID in
                .init(sessionID: paneID, serverID: botMac, isLocal: true, instanceNumber: 1, splitPaneSlot: index,
                      localDirectory: "/tmp", checkpointRead: nil, openIntent: .new,
                      restorationMode: .historyOnly, ptySessionID: nil)
            }))
        _ = model.workbenchBotStore.createBot(name: "Restored", primaryNodeID: botMac, initialSessionID: tabID)
        let tab = try XCTUnwrap(model.workbenchApp.localTabs[tabID])

        run("echo root", in: try await feed(try XCTUnwrap(tab.session(for: first))))
        try await waitSynced(model, "echo root", tab: tabID)
        run("echo companion", in: try await feed(try XCTUnwrap(tab.session(for: second))))
        try await waitSynced(model, "echo companion", tab: tabID)
        await model.shutdown()
    }

    func testPaneSplitFromBotTerminalSyncs() async throws {
        let model = try botSyncModel()
        let tabID = try XCTUnwrap(model.spawnOwnedBotSession(on: botMac))
        _ = model.workbenchBotStore.createBot(name: "Split", primaryNodeID: botMac, initialSessionID: tabID)
        let tab = try XCTUnwrap(model.workbenchApp.localTabs[tabID])
        let root = tab.displaySession
        try await feed(root)

        let companion = try XCTUnwrap(tab.split(axis: .horizontal, from: root.id))
        run("cargo build", in: try await feed(companion))

        try await waitSynced(model, "cargo build", tab: tabID)
        await model.shutdown()
    }

    func testPaneReplacedInPlaceSyncs() async throws {
        let model = try botSyncModel()
        let tabID = try XCTUnwrap(model.spawnOwnedBotSession(on: botMac))
        _ = model.workbenchBotStore.createBot(name: "Replace", primaryNodeID: botMac, initialSessionID: tabID)
        let tab = try XCTUnwrap(model.workbenchApp.localTabs[tabID])
        let old = tab.displaySession
        try await feed(old)

        try await model.startShellReplacing(.init(tabID: tabID, paneID: old.id), on: botMac, in: nil)
        let fresh = try XCTUnwrap(tab.session(for: try XCTUnwrap(tab.leafIDs.first)))
        XCTAssertNotEqual(fresh.id, old.id)
        run("go test ./...", in: try await feed(fresh))

        try await waitSynced(model, "go test ./...", tab: tabID)
        await model.shutdown()
    }

    func testRemoteTabSyncsItsCommands() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "bot-host", host: "10.10.0.5", username: "deploy", usesSSHConfig: false)
        let h = try makeIsolatedTestHarness(servers: [server])
        scheduleDirectoryCleanup(h.stateDir)
        let model = h.model
        let tab = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        tab.shellIntegrationAutoInject = false
        let pty = try await openAirTTYTestTerminal(tab, using: h.service, route: testRoute)
        _ = model.workbenchBotStore.createBot(name: "Remote", primaryNodeID: server.id, initialSessionID: tab.tabID)

        pty.emitOutput("\u{1b}]133;A\u{07}deploy@a:~$ \u{1b}]133;B\u{07}pytest -q\r\n"
            + "\u{1b}]133;C\u{07}42 passed in 0.8s\r\n\u{1b}]133;D;0\u{07}")

        try await waitSynced(model, "pytest -q", tab: tab.tabID)
        let message = try XCTUnwrap(synced(model, "pytest -q", tab: tab.tabID).first)
        XCTAssertEqual(message.exitCode, 0)
        XCTAssertEqual(message.outputExcerpt, "42 passed in 0.8s")
        await model.shutdown()
    }

    func testUnboundTabDoesNotSync() async throws {
        let model = try botSyncModel()
        let unboundID = try XCTUnwrap(model.spawnOwnedBotSession(on: botMac))
        let boundID = try XCTUnwrap(model.spawnOwnedBotSession(on: botMac))
        _ = model.workbenchBotStore.createBot(name: "Other", primaryNodeID: botMac, initialSessionID: boundID)
        let unbound = try XCTUnwrap(model.workbenchApp.localTabs[unboundID]).displaySession
        let unboundTransport = try await feed(unbound)
        let boundTransport = try await feed(try XCTUnwrap(model.workbenchApp.localTabs[boundID]).displaySession)

        run("cat secrets", in: unboundTransport)
        try await XCTUnwrap(unbound.core).waitUntilParserIdle()
        run("ls", in: boundTransport)

        try await waitSynced(model, "ls", tab: boundID)
        XCTAssertTrue(model.workbenchBotStore.bots.flatMap(\.messages).allSatisfy { $0.sessionID != unboundID })
        await model.shutdown()
    }

    func testAlternateScreenCompletionDoesNotSync() async throws {
        let model = try botSyncModel()
        let tabID = try XCTUnwrap(model.spawnOwnedBotSession(on: botMac))
        _ = model.workbenchBotStore.createBot(name: "Alt", primaryNodeID: botMac, initialSessionID: tabID)
        let transport = try await feed(try XCTUnwrap(model.workbenchApp.localTabs[tabID]).displaySession)

        // A full-screen program's own marks are not shell commands; the next shell command is.
        transport.emitOutput("\u{1b}[?1049h")
        run("inside tui", in: transport)
        transport.emitOutput("\u{1b}[?1049l")
        run("after tui", in: transport)

        try await waitSynced(model, "after tui", tab: tabID)
        XCTAssertTrue(synced(model, "inside tui", tab: tabID).isEmpty)
        await model.shutdown()
    }

    func testSameBlockSyncsOnce() async throws {
        let model = try botSyncModel()
        let tabID = try XCTUnwrap(model.spawnOwnedBotSession(on: botMac))
        _ = model.workbenchBotStore.createBot(name: "Once", primaryNodeID: botMac, initialSessionID: tabID)
        let transport = try await feed(try XCTUnwrap(model.workbenchApp.localTabs[tabID]).displaySession)

        run("make", in: transport)
        try await waitSynced(model, "make", tab: tabID)
        // A repeated finish mark (with another exit code) names the same block.
        transport.emitOutput("\u{1b}]133;D;1\u{07}")
        run("make install", in: transport)

        try await waitSynced(model, "make install", tab: tabID)
        XCTAssertEqual(synced(model, "make", tab: tabID).map(\.exitCode), [0])
        await model.shutdown()
    }

    // MARK: - Helpers

    private func botSyncModel() throws -> AppModel {
        _ = NSApplication.shared
        let h = try makeIsolatedTestHarness(servers: [])
        scheduleDirectoryCleanup(h.stateDir)
        return h.model
    }

    @discardableResult
    private func feed(_ pane: LocalPTYSession) async throws -> ControlledTerminalPTYTransport {
        let transport = ControlledTerminalPTYTransport()
        pane.controller.startCustomTransport(transport, hostingResolver: DemoTerminalHostingResolver(),
                                             size: TerminalSize(cols: 80, rows: 24))
        try await waitForAirTTYTerminalState("local pane attached") { pane.isRunning && pane.isConnected }
        return transport
    }

    private func run(_ command: String, output: String = "ok", in transport: ControlledTerminalPTYTransport) {
        transport.emitOutput("\u{1b}]133;A\u{07}$ \u{1b}]133;B\u{07}\(command)\r\n"
            + "\u{1b}]133;C\u{07}\(output)\r\n\u{1b}]133;D;0\u{07}")
    }

    private func synced(_ model: AppModel, _ command: String, tab tabID: TerminalTabID) -> [WorkbenchBotMessage] {
        model.workbenchBotStore.bots.flatMap(\.messages).filter { $0.sessionID == tabID && $0.command == command }
    }

    private func waitSynced(_ model: AppModel, _ command: String, tab tabID: TerminalTabID) async throws {
        try await waitForAirTTYTerminalState("\(command) synced to the tab's bot") {
            !self.synced(model, command, tab: tabID).isEmpty
        }
    }
}
