import Darwin
import Foundation
import XCTest
@testable import SSHMonCore

final class WorkbenchBotModelsAndPersistenceTests: XCTestCase {
    func testSupportedEnginesAndCanonicalMapping() {
        XCTAssertEqual(
            WorkbenchBot.supportedEngines,
            ["auto", "claude", "codex", "gemini", "agy", "opencode"]
        )
        XCTAssertEqual(WorkbenchBot.engineDisplayName("claude"), "Claude")
        XCTAssertEqual(WorkbenchBot.engineDisplayName("codex"), "Codex")
        XCTAssertEqual(WorkbenchBot.engineDisplayName("gemini"), "Gemini")
        XCTAssertEqual(WorkbenchBot.engineDisplayName("agy"), "agy")
        XCTAssertEqual(WorkbenchBot.engineDisplayName("opencode"), "OpenCode")
        XCTAssertEqual(WorkbenchBot.engineDisplayName("unknown"), "自动")

        XCTAssertEqual(WorkbenchBot(name: "A", activeEngine: "AGY").canonicalAgentKind, .agy)
        XCTAssertEqual(WorkbenchBot(name: "O", activeEngine: "OpenCode").canonicalAgentKind, .opencode)
        XCTAssertNil(WorkbenchBot(name: "X", activeEngine: "auto").canonicalAgentKind)
        XCTAssertEqual(WorkbenchBot(name: "Bad", activeEngine: "foobar").activeEngine, "auto")
    }

    func testLegacyV3JSONMigrationDecoding() throws {
        let botID = UUID()
        let nodeA = UUID()
        let nodeB = UUID()
        let nodeC = UUID()
        let sessionA = UUID()
        let legacyJSON = """
        {
          "schemaVersion": 1,
          "savedAtUnixMs": 1765000000000,
          "bots": [
            {
              "id": "\(botID.uuidString)",
              "name": "旧版升级 Bot",
              "goal": "检查集群健康",
              "currentStep": "待命",
              "spriteID": "mint",
              "status": "idle",
              "targetNodeIDs": [
                "\(nodeA.uuidString)",
                "\(nodeB.uuidString)",
                "\(nodeA.uuidString)",
                "\(nodeC.uuidString)",
                "\(nodeB.uuidString)"
              ],
              "sessionIDs": ["\(sessionA.uuidString)"],
              "activeSessionID": "\(sessionA.uuidString)",
              "activeEngine": "claude",
              "policy": {
                "sessionId": "\(botID.uuidString.lowercased())",
                "updatedAtUnixMs": 1765000000000
              },
              "steps": [],
              "hasUnreadCompletion": false,
              "isPinned": true,
              "createdAtUnixMs": 1765000000000,
              "updatedAtUnixMs": 1765000005000
            }
          ]
        }
        """

        let envelope = try JSONDecoder().decode(
            WorkbenchBotSnapshotEnvelope.self,
            from: Data(legacyJSON.utf8)
        )
        XCTAssertEqual(envelope.bots.count, 1)
        let migrated = try XCTUnwrap(envelope.bots.first)
        XCTAssertEqual(migrated.primaryNodeID, nodeA)
        XCTAssertEqual(migrated.connectedNodeIDs, [nodeB, nodeC])
        XCTAssertEqual(migrated.targetNodeIDs, [nodeA, nodeB, nodeC])
        XCTAssertEqual(migrated.workingDirectory, "~")
        XCTAssertNil(migrated.primaryCLISessionRef)
        XCTAssertTrue(migrated.terminalLinks.isEmpty)
        XCTAssertTrue(migrated.messages.isEmpty)
        XCTAssertTrue(migrated.isPinned)

        // Legacy Bot with empty targetNodeIDs falls back cleanly to defaultLocalNodeID.
        let emptyTargetJSON = """
        {
          "id": "\(UUID().uuidString)",
          "name": "空节点 Bot",
          "targetNodeIDs": []
        }
        """
        let fallbackBot = try JSONDecoder().decode(WorkbenchBot.self, from: Data(emptyTargetJSON.utf8))
        XCTAssertEqual(fallbackBot.primaryNodeID, WorkbenchBot.defaultLocalNodeID)
        XCTAssertTrue(fallbackBot.connectedNodeIDs.isEmpty)
        XCTAssertEqual(fallbackBot.workingDirectory, "~")
    }

    func testPrimaryAndConnectedNodeDeduplicationAndMachineSummary() {
        let n1 = UUID()
        let n2 = UUID()
        let n3 = UUID()
        var bot = WorkbenchBot(
            name: "多机部署",
            primaryNodeID: n1,
            workingDirectory: "  /srv/api  ",
            connectedNodeIDs: [n1, n2, n2, n3, n1]
        )
        XCTAssertEqual(bot.primaryNodeID, n1)
        XCTAssertEqual(bot.connectedNodeIDs, [n2, n3])
        XCTAssertEqual(bot.allNodeIDs, [n1, n2, n3])
        XCTAssertEqual(bot.workingDirectory, "/srv/api")
        XCTAssertEqual(bot.machineSummary { _ in "prod-01" }, "3 台机")

        // Mutating primaryNodeID automatically strips it from connectedNodeIDs.
        bot.primaryNodeID = n2
        XCTAssertEqual(bot.connectedNodeIDs, [n3])

        // Appending primaryNodeID into connectedNodeIDs is ignored by invariant.
        bot.connectedNodeIDs.append(n2)
        bot.connectedNodeIDs.append(n3)
        XCTAssertEqual(bot.connectedNodeIDs, [n3])

        // Computed targetNodeIDs setter stays backwards-compatible.
        bot.targetNodeIDs = [n1]
        XCTAssertEqual(bot.primaryNodeID, n1)
        XCTAssertTrue(bot.connectedNodeIDs.isEmpty)
        XCTAssertEqual(bot.machineSummary { $0 == n1 ? "prod-api-01" : nil }, "prod-api-01")
        XCTAssertEqual(bot.machineSummary { _ in nil }, "This Mac")
    }

    func testMessageCapExcerptCapAndSecretRedaction() {
        var bot = WorkbenchBot(name: "对话上限测试")
        for i in 0..<235 {
            bot.appendMessage(WorkbenchBotMessage(
                role: i % 2 == 0 ? .user : .assistant,
                text: "msg-\(i)",
                createdAtUnixMs: Int64(1_000 + i)
            ))
        }
        XCTAssertEqual(bot.messages.count, WorkbenchBot.maxPersistedMessages)
        XCTAssertEqual(bot.messages.first?.text, "msg-35")
        XCTAssertEqual(bot.messages.last?.text, "msg-234")

        let secretText = """
        export OPENAI_API_KEY=sk-proj-AbCdEf1234567890XyZ
        gh=ghp_1234567890abcdef1234567890
        Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.signature_value
        password=superSecretPass!123
        密码：myCnSecret99
        url=https://admin:topsecret@example.com/repo.git
        """
        let longCJK = String(repeating: "测", count: 4_500)
        let msgID = UUID()
        bot.appendMessage(WorkbenchBotMessage(
            id: msgID,
            role: .subtask,
            title: "执行诊断 sk-ant-api03-secretvalue123456",
            text: secretText,
            command: "curl -H 'Authorization: Bearer tok_live_secret999' https://api.example.com",
            outputExcerpt: longCJK,
            isStreaming: true
        ))

        let saved = bot.messages.last!
        XCTAssertEqual(saved.id, msgID)
        XCTAssertFalse(saved.text.contains("sk-proj-AbCdEf1234567890XyZ"))
        XCTAssertFalse(saved.text.contains("ghp_1234567890abcdef1234567890"))
        XCTAssertFalse(saved.text.contains("signature_value"))
        XCTAssertFalse(saved.text.contains("superSecretPass!123"))
        XCTAssertFalse(saved.text.contains("myCnSecret99"))
        XCTAssertFalse(saved.text.contains("topsecret"))
        XCTAssertFalse(saved.title?.contains("secretvalue123456") ?? false)
        XCTAssertFalse(saved.command?.contains("tok_live_secret999") ?? false)
        XCTAssertEqual(saved.outputExcerpt?.count, WorkbenchBot.maxExcerptCharacters)
        XCTAssertTrue(saved.outputExcerpt?.hasSuffix("…") == true)

        // updateMessage re-redacts newly appended text and preserves leading space on deltas.
        XCTAssertEqual(BotSecretRedactor.redact("  hello world  "), "  hello world  ")
        let updated = bot.updateMessage(id: msgID) { msg in
            msg.text += "\nnew token=ghp_999888777666555444"
            msg.isStreaming = false
            msg.status = .completed
        }
        XCTAssertTrue(updated)
        XCTAssertFalse(bot.messages.last!.text.contains("ghp_999888777666555444"))
        XCTAssertFalse(bot.messages.last!.isStreaming)
    }

    func testTerminalLinksUpsertPrimaryUniquenessAndRemove() {
        let primary = UUID()
        let worker = UUID()
        let s1 = TerminalTabID()
        let s2 = TerminalTabID()
        var bot = WorkbenchBot(name: "终端联动", primaryNodeID: primary)

        bot.upsertTerminalLink(WorkbenchBotTerminalLink(
            sessionID: s1,
            nodeID: primary,
            engine: "claude",
            label: "主 CLI",
            isPrimary: true,
            workingDirectory: "/repo",
            cliSessionRef: "sess-1",
            status: .running,
            lastSummary: "running tests"
        ))
        bot.upsertTerminalLink(WorkbenchBotTerminalLink(
            sessionID: s2,
            nodeID: worker,
            engine: "codex",
            label: "子终端",
            isPrimary: true,
            workingDirectory: "",
            cliSessionRef: "thread-2",
            status: .completed,
            lastSummary: "token=sk-1234567890abcdef"
        ))

        XCTAssertEqual(bot.terminalLinks.count, 2)
        XCTAssertFalse(bot.terminalLinks[0].isPrimary)
        XCTAssertTrue(bot.terminalLinks[1].isPrimary)
        XCTAssertEqual(bot.terminalLinks[1].workingDirectory, "~")
        XCTAssertFalse(bot.terminalLinks[1].lastSummary?.contains("sk-1234567890abcdef") ?? false)
        XCTAssertEqual(bot.sessionIDs, [s1, s2])
        XCTAssertEqual(bot.connectedNodeIDs, [worker])

        bot.removeTerminalLink(sessionID: s1)
        XCTAssertEqual(bot.terminalLinks.map(\.sessionID), [s2])
    }

    func testPersistenceAtomic0600RoundTripAndClearsStreamingFlagsOnReload() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-bot-persist-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("workbench_bots.json")
        let store = WorkbenchBotPersistence(fileURL: fileURL)

        let primary = UUID()
        let worker = UUID()
        let sid = TerminalTabID()
        var bot = WorkbenchBot(
            name: "持久化 Bot",
            goal: "验证 v3.1 round-trip",
            primaryNodeID: primary,
            workingDirectory: "/srv/app",
            connectedNodeIDs: [worker],
            activeEngine: "opencode",
            primaryCLISessionRef: "ses_abc123"
        )
        bot.appendMessage(WorkbenchBotMessage(
            role: .assistant,
            text: "正在流式输出…",
            nodeID: primary,
            engine: "opencode",
            status: .running,
            isStreaming: true
        ))
        bot.upsertTerminalLink(WorkbenchBotTerminalLink(
            sessionID: sid,
            nodeID: worker,
            engine: "codex",
            label: "worker-1",
            workingDirectory: "/srv/worker",
            isInteractiveCLI: true,
            status: .running
        ))

        try store.save([bot])

        var st = stat()
        XCTAssertEqual(lstat(fileURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        let loaded = try store.load()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].primaryNodeID, primary)
        XCTAssertEqual(loaded[0].connectedNodeIDs, [worker])
        XCTAssertEqual(loaded[0].workingDirectory, "/srv/app")
        XCTAssertEqual(loaded[0].primaryCLISessionRef, "ses_abc123")
        XCTAssertEqual(loaded[0].terminalLinks.count, 1)
        XCTAssertEqual(loaded[0].messages.count, 1)
        XCTAssertFalse(loaded[0].messages[0].isStreaming)

        // Even if a pre-existing file on disk literally has `"isStreaming": true`, load() resets it to false.
        let rawOnDisk = try String(contentsOf: fileURL, encoding: .utf8)
        let injectedStreaming = rawOnDisk.replacingOccurrences(
            of: "\"isStreaming\" : false",
            with: "\"isStreaming\" : true"
        )
        XCTAssertTrue(injectedStreaming.contains("\"isStreaming\" : true"))
        try injectedStreaming.write(to: fileURL, atomically: true, encoding: .utf8)

        let reloaded = try store.load()
        XCTAssertFalse(reloaded[0].messages[0].isStreaming)
    }
}
