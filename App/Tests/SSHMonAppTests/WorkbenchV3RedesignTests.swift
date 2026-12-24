import SSHMonShared
import AppKit
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

@MainActor
final class WorkbenchV3RedesignTests: XCTestCase {
    func testBotOwnedSessionsAreHiddenFromStandaloneTerminalsAndCanBePromoted() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "prod-api-01", host: "203.0.113.10", username: "ops")
        let model = AppModel(isDemo: true, initialServers: [server])
        defer { Task { await model.shutdown() } }

        let botSession = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        let manualClaudeSession = try XCTUnwrap(model.createAdditionalTerminalSession(for: server.id))
        manualClaudeSession.tabState.activeCommand = "claude"

        let bot = model.workbenchBotStore.createBot(
            name: "升级 API",
            goal: "灰度发布 v3",
            targetNodeIDs: [server.id],
            initialSessionID: botSession.tabID
        )

        // Manual `claude` in pure terminal stays in `终端` without spawning a duplicate Bot!
        XCTAssertEqual(model.workbenchBotStore.activeBots.count, 1)
        let standalone = WorkbenchSidebarOrdering.sortedSessions(
            from: model.workbenchNodes,
            excludingSessionIDs: model.workbenchBotStore.ownedSessionIDs,
            mode: .byStatus
        )
        XCTAssertEqual(standalone.map(\.id), [manualClaudeSession.tabID])
        XCTAssertEqual(model.standaloneSessionCount(for: server.id), 1)

        // Promote/detach Bot-owned session -> now visible in standalone `终端`!
        let detached = model.workbenchBotStore.detachSessionToStandalone(botSession.tabID, from: bot.id)
        XCTAssertTrue(detached)
        let afterPromote = WorkbenchSidebarOrdering.sortedSessions(
            from: model.workbenchNodes,
            excludingSessionIDs: model.workbenchBotStore.ownedSessionIDs,
            mode: .byNode
        )
        XCTAssertEqual(Set(afterPromote.map(\.id)), Set([botSession.tabID, manualClaudeSession.tabID]))
        XCTAssertEqual(model.standaloneSessionCount(for: server.id), 2)
    }

    func testSingleClickNodeDirectConnectsPureTerminalWithoutLandingModal() async throws {
        _ = NSApplication.shared
        let serverA = ServerDefinition(name: "api-1", host: "203.0.113.10", username: "ops")
        let serverB = ServerDefinition(name: "api-2", host: "203.0.113.11", username: "ops")
        let model = AppModel(isDemo: true, initialServers: [serverA, serverB])
        let controller = model.workbenchRouter.ensureWindow(selecting: WorkbenchNodeItem.localMacNodeID, focus: false)
        defer {
            controller.detachAndClose()
            Task { await model.shutdown() }
        }

        // Single-click remote node with 0 standalone sessions -> immediately creates pure terminal (no QuickLauncher!).
        XCTAssertTrue(model.sessions(for: serverA.id).isEmpty)
        model.selectWorkbenchNode(serverA.id, in: controller)
        XCTAssertFalse(controller.state.quickLauncherPresented)
        XCTAssertNil(controller.state.selectedBotID)
        XCTAssertEqual(model.sessions(for: serverA.id).count, 1)
        let createdID = try XCTUnwrap(controller.state.selectedSessionID)

        // Clicking same node again reuses existing standalone terminal instead of spawning duplicates.
        model.selectWorkbenchNode(serverA.id, in: controller)
        XCTAssertEqual(model.sessions(for: serverA.id).count, 1)
        XCTAssertEqual(controller.state.selectedSessionID, createdID)

        // Even when a Bot owns a session on serverB, clicking serverB opens a fresh standalone pure terminal.
        let botOwned = try XCTUnwrap(model.spawnOwnedBotSession(on: serverB.id))
        _ = model.workbenchBotStore.createBot(name: "B Bot", targetNodeIDs: [serverB.id], initialSessionID: botOwned)
        model.selectWorkbenchNode(serverB.id, in: controller)
        XCTAssertNil(controller.state.selectedBotID)
        XCTAssertNotEqual(controller.state.selectedSessionID, botOwned)
        XCTAssertEqual(model.standaloneSessionCount(for: serverB.id), 1)
    }

    func testCommandKTogglesSummonBarInTerminalAndFocusesComposerInBot() async throws {
        _ = NSApplication.shared
        let defaults = AirTTYPreferences()

        let model = AppModel(isDemo: false, autoLaunchMeshDaemon: false, storage: .memory(defaults: defaults), initialServers: [])
        defer { Task { await model.shutdown() } }
        let controller = model.makeWorkbenchWindow()
        let state = controller.state

        // Pure terminal default: AI bar hidden (`pinTerminalAIBar == false`).
        XCTAssertFalse(state.pinTerminalAIBar)
        XCTAssertFalse(state.terminalCmdKBarVisible)

        model.toggleWorkbenchCommandBar(in: controller)
        XCTAssertTrue(state.terminalCmdKBarVisible)
        model.toggleWorkbenchCommandBar(in: controller)
        XCTAssertFalse(state.terminalCmdKBarVisible)

        // Pin preference persists cleanly.
        state.pinTerminalAIBar = true
        state.persistPinTerminalAIBar(to: defaults, isDemo: false)
        let reloadedState = WorkbenchState(app: model.workbenchApp)
        reloadedState.loadPersistedLayoutIfNeeded(from: defaults, isDemo: false)
        XCTAssertTrue(reloadedState.pinTerminalAIBar)

        // CreateBotSheet trigger pre-selects the active node and working directory without spawning bare Bots.
        model.presentCreateBotSheet(for: WorkbenchNodeItem.localMacNodeID, directory: "~/projects", in: controller)
        XCTAssertTrue(state.createBotSheetPresented)
        XCTAssertEqual(state.createBotInitialNodeID, WorkbenchNodeItem.localMacNodeID)
        XCTAssertEqual(state.createBotInitialDirectory, "~/projects")
        state.createBotSheetPresented = false

        // Inside a Bot stage, default view is `.conversation` and ⌘K restores & focuses the composer.
        model.workbenchBotStore.onCustomTurnStream = { _, _, _, _ in
            AsyncStream { $0.finish() }
        }
        let bot = model.createAndSelectWorkbenchBot(workingDirectory: "~/projects", engine: "claude", goal: "检查磁盘空间", in: controller)
        XCTAssertEqual(state.selectedBotID, bot.id)
        XCTAssertEqual(state.botStageMode, .conversation)
        XCTAssertEqual(bot.primaryNodeID, WorkbenchNodeItem.localMacNodeID)
        XCTAssertEqual(bot.workingDirectory, "~/projects")
        state.botComposerVisible = false
        let prevRev = state.botComposerFocusRevision
        model.toggleWorkbenchCommandBar(in: controller)
        XCTAssertTrue(state.botComposerVisible)
        XCTAssertEqual(state.botComposerFocusRevision, prevRev + 1)
    }

    func testBotAutonomousApprovalUpgradesTierBAndNeverWeakensTierC() async throws {
        _ = NSApplication.shared
        let model = AppModel(isDemo: true)
        defer { Task { await model.shutdown() } }

        let sid = TerminalTabID()
        let asking = model.makeLocalPane(.init(nodeID: WorkbenchNodeItem.localMacNodeID, directory: "~",
                                               preset: .loginShell, customCommand: ""))
        model.registerLocalPTYSession(asking, as: sid)
        let bot = model.workbenchBotStore.createBot(
            name: "发布 Bot",
            targetNodeIDs: [WorkbenchNodeItem.localMacNodeID],
            initialSessionID: sid
        )
        XCTAssertNil(bot.policy.approvalMode)

        let now = Date()
        let tierC = WorkbenchPendingApproval(
            id: "c1", requester: .pane(asking.id), nodeID: WorkbenchNodeItem.localMacNodeID,
            nodeTitle: "This Mac", agentKind: .claude, toolName: "Bash",
            commandPreview: "rm -rf /", targetPath: "/", riskTier: .tierC,
            createdAt: now, expiresAt: now.addingTimeInterval(120)
        )
        model.enqueueWorkbenchApproval(tierC)
        model.enableBotAutonomousAndApprove(tierC)
        XCTAssertNil(
            model.workbenchBotStore.bot(id: bot.id)?.policy.approvalMode,
            "Tier C must NEVER flip a Bot into autonomous mode"
        )

        let tierB = WorkbenchPendingApproval(
            id: "b1", requester: .pane(asking.id), nodeID: WorkbenchNodeItem.localMacNodeID,
            nodeTitle: "This Mac", agentKind: .claude, toolName: "Bash",
            commandPreview: "go test ./...", targetPath: "~/repo", riskTier: .tierB,
            createdAt: now, expiresAt: now.addingTimeInterval(120)
        )
        model.enqueueWorkbenchApproval(tierB)
        model.enableBotAutonomousAndApprove(tierB)
        XCTAssertEqual(model.workbenchBotStore.bot(id: bot.id)?.policy.approvalMode, .autonomous)
    }

    func testRemainingPercentQuotaFormattingAndExhaustionRouting() {
        // Real mode starts honestly empty — zero fabricated snapshots.
        let realCoord = WorkbenchQuotaCoordinator(isDemo: false)
        XCTAssertTrue(realCoord.orderedSnapshots.isEmpty)
        XCTAssertNil(realCoord.primarySnapshot())

        // Fast hint pre-filter rejects normal shell traffic.
        XCTAssertFalse(WorkbenchQuotaCoordinator.containsQuotaHint("ls -la /srv/app && echo ok"))
        XCTAssertTrue(WorkbenchQuotaCoordinator.containsQuotaHint("You've hit your limit · resets 4pm"))

        // Color tier thresholds based on REMAINING % (`> 30%`, `1...30%`, `0%`).
        XCTAssertEqual(QuotaRemainingTier.classify(remainingPercent: 62), .healthy)
        XCTAssertEqual(QuotaRemainingTier.classify(remainingPercent: 31), .healthy)
        XCTAssertEqual(QuotaRemainingTier.classify(remainingPercent: 30), .warning)
        XCTAssertEqual(QuotaRemainingTier.classify(remainingPercent: 1), .warning)
        XCTAssertEqual(QuotaRemainingTier.classify(remainingPercent: 0), .exhausted)

        let snap = AgentQuotaSnapshot(
            agentKind: .claude,
            fiveHour: .fromUsedPercent(38, windowMinutes: AgentQuotaWindow.fiveHourMinutes), // 62% remaining
            weekly: .fromUsedPercent(22, windowMinutes: AgentQuotaWindow.weeklyMinutes), // 78% remaining
            source: .cliStatusLine
        )
        XCTAssertEqual(QuotaFooterFormatting.mediumSummary(snap), "C 5h 62% · 周 78%")
        XCTAssertEqual(QuotaFooterFormatting.narrowSummary(snap), "5h 62% · 周 78%")

        // Passive exhaustion routing: default `same_engine_resume` -> `.pausedQuota` w/ ScheduledResumeTask.
        let store = WorkbenchBotStore(persistence: nil, defaults: nil)
        let sidSame = TerminalTabID()
        let botSame = store.createBot(
            name: "SameEngine", goal: "跑迁移",
            targetNodeIDs: [WorkbenchNodeItem.localMacNodeID],
            engine: "claude", initialSessionID: sidSame
        )
        let sidFailover = TerminalTabID()
        let botFailover = store.createBot(
            name: "Failover", goal: "跑测试",
            targetNodeIDs: [WorkbenchNodeItem.localMacNodeID],
            engine: "claude", initialSessionID: sidFailover
        )
        store.updateQuotaStrategy(.failoverChain, for: botFailover.id)

        // The coordinator reports panes; the tab holding each pane decides the Bot.
        let sidManual = TerminalTabID()
        let paneSame = TerminalPaneID(), paneFailover = TerminalPaneID(), paneManual = TerminalPaneID()
        let tabOfPane = [paneSame: sidSame, paneFailover: sidFailover, paneManual: sidManual]
        realCoord.onQuotaExhausted = { pane, parsed, healthy in
            guard let tab = tabOfPane[pane] else { return XCTFail("Unknown pane") }
            _ = store.handleQuotaExhausted(tabID: tab, snapshot: parsed, healthyEngines: healthy)
        }
        let banner = "You've hit your limit · resets in 2h 14m"
        realCoord.ingestTerminalText(banner, agentKind: .claude, paneID: paneSame, immediate: true)
        XCTAssertEqual(store.bot(id: botSame.id)?.status, .pausedQuota)
        XCTAssertEqual(store.bot(id: botSame.id)?.resumeTask?.status, .queued)
        XCTAssertEqual(store.bot(id: botSame.id)?.resumeTask?.engine, "claude")

        // Failover Bot switches automatically to healthy alternate engine (`codex`) and keeps `.working`!
        realCoord.ingestTerminalText(banner, agentKind: .claude, paneID: paneFailover, immediate: true)
        XCTAssertEqual(store.bot(id: botFailover.id)?.status, .working)
        XCTAssertEqual(store.bot(id: botFailover.id)?.activeEngine, "codex")

        // v3 Low fix #1: offline `.manual` strategy placeholder sets `resumeAtUnixMs == 0`.
        let botManual = store.createBot(
            name: "Manual", goal: "手动排查",
            primaryNodeID: WorkbenchNodeItem.localMacNodeID,
            engine: "agy", initialSessionID: sidManual
        )
        store.updateQuotaStrategy(.manual, for: botManual.id)
        realCoord.ingestTerminalText(banner, agentKind: .agy, paneID: paneManual, immediate: true)
        XCTAssertEqual(store.bot(id: botManual.id)?.status, .pausedQuota)
        XCTAssertEqual(store.bot(id: botManual.id)?.resumeTask?.status, .pausedManual)
        XCTAssertEqual(store.bot(id: botManual.id)?.resumeTask?.resumeAtUnixMs, 0)
    }

    func testSidebarMetricsMatchV3CompactDefaultsAnd760ptFloor() {
        XCTAssertEqual(WorkbenchLayoutMetrics.sidebarDefaultWidth, 256)
        XCTAssertEqual(WorkbenchLayoutMetrics.sidebarMinWidth, 210)
        XCTAssertEqual(WorkbenchLayoutMetrics.sidebarMaxWidth, 360)
        XCTAssertEqual(WorkbenchLayoutMetrics.clampSidebarWidth(150), 210)
        XCTAssertEqual(WorkbenchLayoutMetrics.clampSidebarWidth(480), 360)

        let narrow = WorkbenchLayoutMetrics.resolveColumns(
            windowWidth: 760,
            sidebarVisible: true,
            inspectorVisible: true,
            preferredSidebar: 256,
            preferredInspector: 300
        )
        XCTAssertTrue(narrow.showSidebar)
        XCTAssertFalse(narrow.showInspector)
        XCTAssertEqual(narrow.sidebarWidth, 256)
        XCTAssertGreaterThanOrEqual(narrow.terminalWidth, 420)
        XCTAssertEqual(narrow.totalWidth, 760)
    }
}
