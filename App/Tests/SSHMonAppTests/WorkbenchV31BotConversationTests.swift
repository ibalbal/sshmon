import AppKit
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

@MainActor
final class WorkbenchV31BotConversationTests: XCTestCase {
    func testConversationTurnStreamsAssistantAndSubtaskCardsWithoutPastingIntoShell() async throws {
        let store = WorkbenchBotStore()
        var pastedToShell = false
        store.onDeliverInstruction = { _, _ in pastedToShell = true; return true }
        store.onIsViewingConversation = { _ in true }

        let bot = store.createBot(
            name: "发布助手",
            primaryNodeID: WorkbenchNodeItem.localMacNodeID,
            workingDirectory: "~/workspace/app",
            engine: "claude"
        )

        store.onCustomTurnStream = { _, engine, _, _ in
            XCTAssertEqual(engine, "claude")
            return AsyncStream { continuation in
                continuation.yield(.sessionStarted(ref: "claude-ref-991"))
                continuation.yield(.progressStep(title: "检查 Git 状态"))
                continuation.yield(.assistantDelta(text: "正在检查 "))
                continuation.yield(.toolStarted(name: "Bash", summary: "运行 git status", command: "git status -sb"))
                continuation.yield(.toolFinished(name: "Bash", exitCode: 0, excerpt: "## main\n M App.swift", isError: false))
                continuation.yield(.assistantDelta(text: "仓库状态正常。"))
                continuation.yield(.completed(summary: "检查完成", exitCode: 0, cliSessionRef: "claude-ref-991"))
                continuation.finish()
            }
        }

        _ = store.sendConversationMessage("帮我检查当前仓库改动", for: bot.id)
        try await waitUntil { store.bot(id: bot.id)?.status == .completed }

        let updated = try XCTUnwrap(store.bot(id: bot.id))
        XCTAssertFalse(pastedToShell, "Conversation messages MUST NEVER be pasted into bare zsh")
        XCTAssertEqual(updated.primaryCLISessionRef, "claude-ref-991")
        XCTAssertFalse(updated.hasUnreadCompletion, "Viewing conversation marks turn as read")
        XCTAssertEqual(updated.messages.count, 3) // .user, .assistant, .subtask
        XCTAssertEqual(updated.messages[0].role, .user)
        XCTAssertEqual(updated.messages[1].role, .assistant)
        XCTAssertEqual(updated.messages[1].text, "正在检查 仓库状态正常。")
        XCTAssertFalse(updated.messages[1].isStreaming)
        XCTAssertEqual(updated.messages[2].role, .subtask)
        XCTAssertEqual(updated.messages[2].toolName, "Bash")
        XCTAssertEqual(updated.messages[2].command, "git status -sb")
        XCTAssertEqual(updated.messages[2].exitCode, 0)
        XCTAssertEqual(updated.messages[2].status, .completed)
        XCTAssertEqual(updated.messages[2].outputExcerpt, "## main\n M App.swift")
    }

    func testManualAndAutoChildTerminalSyncRedactsSecretsAndDeduplicates() async throws {
        let store = WorkbenchBotStore()
        var viewingChat = false
        store.onIsViewingConversation = { _ in viewingChat }

        var spawnedCommand: String?
        let childSID = UUID()
        store.onSpawnChildTerminal = { _, _, _, cmd in
            spawnedCommand = cmd
            return childSID
        }

        var bot = store.createBot(
            name: "排障 Bot",
            primaryNodeID: WorkbenchNodeItem.localMacNodeID,
            workingDirectory: "~/srv",
            engine: "codex"
        )
        store.bots[0].primaryCLISessionRef = "thread-abc-42"
        bot = store.bots[0]

        let createdSID = store.openChildCLITerminal(
            for: bot.id,
            nodeID: WorkbenchNodeItem.localMacNodeID,
            engine: "codex",
            workingDirectory: "~/srv",
            initialPrompt: "check logs",
            resumePrimaryRef: true,
            nodeName: "This Mac"
        )
        XCTAssertEqual(createdSID, childSID)
        XCTAssertTrue(spawnedCommand?.contains("resume") == true)
        XCTAssertTrue(spawnedCommand?.contains("thread-abc-42") == true)
        XCTAssertEqual(store.bot(id: bot.id)?.terminalLinks.count, 1)
        XCTAssertEqual(store.bot(id: bot.id)?.messages.last?.role, .subtask)

        // Manual sync with secret tokens MUST redact before persisting in `messages`.
        let rawSecret = "Authorization: Bearer super_secret_token_999\nOPENAI_API_KEY=sk-proj1234567890abcdef\nstatus=ok"
        let syncedResult = await store.syncManualTerminalOutput(
            botID: bot.id,
            sessionID: childSID,
            command: "curl -H 'Authorization: Bearer topsecret12345' https://api.example.com",
            exitCode: 0,
            excerpt: rawSecret
        )
        let synced = try XCTUnwrap(syncedResult)
        XCTAssertTrue(synced.isManualTerminalSync)
        XCTAssertEqual(synced.role, .subtask)
        XCTAssertEqual(synced.sessionID, childSID)
        XCTAssertFalse(synced.outputExcerpt?.contains("super_secret_token_999") == true)
        XCTAssertFalse(synced.outputExcerpt?.contains("sk-proj1234567890abcdef") == true)
        XCTAssertFalse(synced.command?.contains("topsecret12345") == true)
        XCTAssertTrue(synced.outputExcerpt?.contains(BotSecretRedactor.redactedPlaceholder) == true)
        XCTAssertEqual(store.unreadConversationCount(for: bot.id), 1)

        // Auto-sync deduplicates identical command+exit+excerpt bursts.
        let beforeCount = store.bot(id: bot.id)?.messages.count ?? 0
        store.syncTerminalCommandCompletion(sessionID: childSID, command: "ls -la", exitCode: 0, excerpt: "total 8")
        store.syncTerminalCommandCompletion(sessionID: childSID, command: "ls -la", exitCode: 0, excerpt: "total 8")
        XCTAssertEqual(store.bot(id: bot.id)?.messages.count, beforeCount + 1)

        // Daemon broker event bridges `.turnDone` into a redacted `.subtask(isManualTerminalSync: true)` card.
        let brokerEvent = CanonicalAgentEvent(
            eventId: "evt-1",
            sessionId: childSID.uuidString,
            seq: 1,
            kind: .turnCompleted,
            agentKind: .codex,
            source: .adapterL1,
            turnState: .turnDone,
            summaryRedacted: "Patched handler.go and passed 4 tests",
            occurredAtUnixMs: WorkbenchBot.nowUnixMs()
        )
        store.syncBrokerEvent(brokerEvent, sessionID: childSID)
        XCTAssertEqual(store.bot(id: bot.id)?.messages.last?.outputExcerpt, "Patched handler.go and passed 4 tests")
        XCTAssertEqual(store.bot(id: bot.id)?.terminalLinks.first?.status, .completed)

        viewingChat = true
        store.clearUnreadConversation(for: bot.id)
        XCTAssertEqual(store.unreadConversationCount(for: bot.id), 0)
    }

    func testSwitchingConversationChildCLITabsAndSplitToggle() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "prod-api-01", host: "203.0.113.20", username: "ops")
        let model = AppModel(isDemo: true, initialServers: [server])
        let controller = model.openPrimaryWorkbenchWindow(selecting: WorkbenchNodeItem.localMacNodeID, focus: false)
        defer {
            controller.detachAndClose()
            Task { await model.shutdown() }
        }

        let bot = model.createAndSelectWorkbenchBot(
            name: "多机助手",
            targetNodeID: WorkbenchNodeItem.localMacNodeID,
            workingDirectory: "~/repo",
            engine: "gemini",
            in: controller
        )
        XCTAssertEqual(controller.state.selectedBotID, bot.id)
        XCTAssertEqual(controller.state.botStageMode, .conversation)
        XCTAssertFalse(controller.state.botSplitTerminalVisible)

        let remoteSID = try XCTUnwrap(model.workbenchBotStore.openChildCLITerminal(
            for: bot.id,
            nodeID: server.id,
            engine: "opencode",
            workingDirectory: "/srv/app",
            nodeName: server.name
        ))
        model.switchBotActiveSession(botID: bot.id, sessionID: remoteSID, in: controller)
        XCTAssertEqual(controller.state.botStageMode, .terminal(remoteSID))
        XCTAssertEqual(model.workbenchBotStore.bot(id: bot.id)?.connectedNodeIDs, [server.id])

        // Return to conversation and toggle split terminal view.
        model.switchBotToConversation(botID: bot.id, in: controller)
        XCTAssertEqual(controller.state.botStageMode, .conversation)

        model.toggleBotSplitTerminal(for: bot.id, in: controller)
        XCTAssertTrue(controller.state.botSplitTerminalVisible)
        XCTAssertEqual(controller.state.botStageMode, .conversation)

        model.toggleBotSplitTerminal(for: bot.id, in: controller)
        XCTAssertFalse(controller.state.botSplitTerminalVisible)
    }

    func testLegacyTargetNodeIDsDecodePreservesPrimaryNodeAndClearsTransientStreaming() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("at-v31-legacy-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let primary = UUID()
        let secondary = UUID()
        let botID = UUID()
        let fileURL = dir.appendingPathComponent("workbench_bots.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let legacyJSON = """
        {
          "schemaVersion": 1,
          "savedAtUnixMs": 1765000000000,
          "bots": [
            {
              "id": "\(botID.uuidString)",
              "name": "旧版多机 Bot",
              "goal": "巡检服务",
              "targetNodeIDs": ["\(primary.uuidString)", "\(secondary.uuidString)", "\(primary.uuidString)"],
              "activeEngine": "agy",
              "messages": [
                { "role": "assistant", "text": "中断的流", "isStreaming": true, "status": "running" }
              ]
            }
          ]
        }
        """
        try Data(legacyJSON.utf8).write(to: fileURL)

        let persistence = WorkbenchBotPersistence(fileURL: fileURL)
        let store = WorkbenchBotStore(persistence: persistence)
        let loaded = try XCTUnwrap(store.bot(id: botID))
        XCTAssertEqual(loaded.primaryNodeID, primary)
        XCTAssertEqual(loaded.connectedNodeIDs, [secondary])
        XCTAssertEqual(loaded.workingDirectory, "~")
        XCTAssertEqual(loaded.activeEngine, "agy")
        XCTAssertFalse(loaded.messages[0].isStreaming, "Reload must clear stale in-flight streaming spinners")
    }

    func testQuotaLimitStreamEventAndManualCancel() async throws {
        let store = WorkbenchBotStore()
        let bot = store.createBot(
            name: "额度测试",
            primaryNodeID: WorkbenchNodeItem.localMacNodeID,
            engine: "claude",
            quotaStrategy: .manual
        )
        store.onCustomTurnStream = { _, _, _, _ in
            AsyncStream { continuation in
                continuation.yield(.quotaLimitHit(engine: "claude", resetAtUnixMs: 1_900_000_000_000, message: "5h limit reached"))
                continuation.finish()
            }
        }
        _ = store.sendConversationMessage("跑全量构建", for: bot.id)
        try await waitUntil { store.bot(id: bot.id)?.status == .pausedQuota }
        let paused = try XCTUnwrap(store.bot(id: bot.id))
        XCTAssertEqual(paused.resumeTask?.status, .pausedManual)
        XCTAssertEqual(paused.resumeTask?.resumeAtUnixMs, 0)
        XCTAssertTrue(paused.messages.contains(where: { $0.role == .quota }))

        // Cancel a long-running turn cleanly returns Bot to `.idle`.
        let cancelBot = store.createBot(name: "可取消", primaryNodeID: WorkbenchNodeItem.localMacNodeID, engine: "codex")
        store.onCustomTurnStream = { _, _, _, _ in
            AsyncStream { _ in }
        }
        _ = store.sendConversationMessage("长时间任务", for: cancelBot.id)
        XCTAssertTrue(store.isRunningTurn(cancelBot.id))
        store.cancelActiveTurn(for: cancelBot.id)
        XCTAssertFalse(store.isRunningTurn(cancelBot.id))
        XCTAssertEqual(store.bot(id: cancelBot.id)?.status, .idle)
    }

    func testDemoFixturesSeedRichMultiTurnMessagesAndSimulateStreaming() async throws {
        _ = NSApplication.shared
        let server = ServerDefinition(name: "prod-api-01", host: "203.0.113.30", username: "ops")
        let model = AppModel(isDemo: true, initialServers: [server])
        defer { Task { await model.shutdown() } }

        model.seedDemoBotsIfNeeded()
        XCTAssertEqual(model.workbenchBotStore.bots.count, 3)
        let first = try XCTUnwrap(model.workbenchBotStore.bots.first)
        XCTAssertTrue(first.messages.contains(where: { $0.role == .subtask && $0.isManualTerminalSync }))
        XCTAssertFalse(first.terminalLinks.isEmpty)
        XCTAssertTrue(model.workbenchBotStore.bots[1].messages.contains(where: { $0.role == .quota }))

        let initialCount = first.messages.count
        _ = model.workbenchBotStore.sendConversationMessage("总结一下刚才的健康检查", for: first.id)
        try await waitUntil(timeoutSeconds: 3.0) {
            model.workbenchBotStore.bot(id: first.id)?.status == .completed
        }
        let after = try XCTUnwrap(model.workbenchBotStore.bot(id: first.id))
        XCTAssertGreaterThan(after.messages.count, initialCount + 1)
    }

    private func waitUntil(timeoutSeconds: TimeInterval = 2.0, condition: @MainActor () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() >= deadline {
                XCTFail("Timed out waiting for asynchronous Bot turn condition")
                return
            }
            try await Task.sleep(for: .milliseconds(25))
        }
    }
}
