import Darwin
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

final class BotDomainAndPersistenceTests: XCTestCase {
    func testAtomicPersistenceRoundTripEnforces0600PermissionsAndRejectsSymlinks() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("at-bot-persist-\(UUID().uuidString.prefix(8))", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("workbench_bots.json")
        let persistence = WorkbenchBotPersistence(fileURL: fileURL)
        XCTAssertEqual(try persistence.load(), [])

        let nodeA = UUID()
        let nodeB = UUID()
        let sessA = UUID()
        let fixedNow = Date(timeIntervalSince1970: 1_765_000_000)
        let nowMs = WorkbenchBot.nowUnixMs(fixedNow)

        let resumeTask = ScheduledResumeTask(
            id: "rt-1",
            sessionId: "bot-1",
            nodeId: nodeA.uuidString.lowercased(),
            engine: "claude",
            taskGoal: "滚动升级 API",
            currentStep: "等待 5h 额度重置",
            reason: .fiveHourLimit,
            status: .queued,
            resumeAtUnixMs: nowMs + 7_200_000,
            createdAtUnixMs: nowMs,
            updatedAtUnixMs: nowMs
        )
        let completion = TaskCompletionSummary(
            changedFiles: ["a.swift", "b.swift"],
            testsPassed: true,
            summary: "全部 12 项测试通过",
            completedAtUnixMs: nowMs
        )
        let bot = WorkbenchBot(
            name: "发布守护",
            goal: "滚动升级 API 并执行回归测试",
            currentStep: "运行集成测试",
            spriteID: .coral,
            status: .pausedQuota,
            targetNodeIDs: [nodeA, nodeB, nodeA], // Deduplicated automatically
            sessionIDs: [sessA, sessA],
            activeSessionID: sessA,
            activeEngine: "claude",
            policy: SessionAutonomyPolicy(
                sessionId: "custom",
                approvalMode: .autonomous,
                quotaStrategy: .failoverChain,
                preferredEngine: "claude"
            ),
            resumeTask: resumeTask,
            lastCompletion: completion,
            steps: [
                WorkbenchBotStep(title: "拉取分支", nodeID: nodeA, status: .completed, updatedAtUnixMs: nowMs),
                WorkbenchBotStep(title: "灰度重启", nodeID: nodeB, status: .paused, updatedAtUnixMs: nowMs),
            ],
            hasUnreadCompletion: false,
            isPinned: true,
            createdAtUnixMs: nowMs - 10_000,
            updatedAtUnixMs: nowMs
        )

        try persistence.save([bot], now: fixedNow)

        // Verify strict 0600 file permissions and 0700 directory permissions.
        var fileStat = stat()
        XCTAssertEqual(lstat(fileURL.path, &fileStat), 0)
        XCTAssertEqual(fileStat.st_mode & 0o777, 0o600)

        var dirStat = stat()
        XCTAssertEqual(lstat(dir.path, &dirStat), 0)
        XCTAssertEqual(dirStat.st_mode & 0o777, 0o700)

        let loaded = try persistence.load()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0], bot)
        XCTAssertEqual(loaded[0].primaryNodeID, nodeA)
        XCTAssertEqual(loaded[0].connectedNodeIDs, [nodeB])
        XCTAssertEqual(loaded[0].workingDirectory, "~")
        XCTAssertEqual(loaded[0].targetNodeIDs, [nodeA, nodeB])
        XCTAssertEqual(loaded[0].sessionIDs, [sessA])
        XCTAssertEqual(WorkbenchBot.supportedEngines, ["auto", "claude", "codex", "gemini", "agy", "opencode"])

        // Symlink target MUST be refused for both read and write.
        let outside = dir.appendingPathComponent("outside.json")
        try Data("[]".utf8).write(to: outside)
        let linkURL = dir.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: outside)
        let linkStore = WorkbenchBotPersistence(fileURL: linkURL)
        XCTAssertThrowsError(try linkStore.save([bot])) { error in
            XCTAssertEqual(error as? WorkbenchBotPersistenceError, .symlinkParentOrTarget(linkURL.path))
        }
        XCTAssertThrowsError(try linkStore.load()) { error in
            XCTAssertEqual(error as? WorkbenchBotPersistenceError, .symlinkParentOrTarget(linkURL.path))
        }
    }

    func testDefaultPolicyInheritsBalancedAndSameEngineResumeAndSupportsPerBotOverrides() {
        var bot = WorkbenchBot(name: "默认 Bot", goal: "巡检日志")
        XCTAssertNil(bot.policy.approvalMode)
        XCTAssertNil(bot.policy.quotaStrategy)

        let inherited = bot.effectivePolicy(defaults: .lockedDefault)
        XCTAssertEqual(inherited.approvalMode, .balanced)
        XCTAssertEqual(inherited.quotaStrategy, .sameEngineResume)
        XCTAssertTrue(inherited.inheritsApproval)
        XCTAssertTrue(inherited.inheritsQuotaStrategy)
        XCTAssertFalse(inherited.hasSessionOverride)

        // Global change propagates to inheriting Bot.
        let customGlobal = GlobalAutonomyDefaults(approvalMode: .strict, quotaStrategy: .manual)
        let updatedInherited = bot.effectivePolicy(defaults: customGlobal)
        XCTAssertEqual(updatedInherited.approvalMode, .strict)
        XCTAssertEqual(updatedInherited.quotaStrategy, .manual)

        // Explicit per-Bot overrides take precedence.
        bot.policy.approvalMode = .autonomous
        bot.policy.quotaStrategy = .failoverChain
        bot.policy.preferredEngine = "codex"
        let overridden = bot.effectivePolicy(defaults: customGlobal)
        XCTAssertEqual(overridden.approvalMode, .autonomous)
        XCTAssertEqual(overridden.quotaStrategy, .failoverChain)
        XCTAssertEqual(overridden.preferredEngine, "codex")
        XCTAssertFalse(overridden.inheritsApproval)
        XCTAssertFalse(overridden.inheritsQuotaStrategy)
        XCTAssertTrue(overridden.hasSessionOverride)
    }

    func testSpritePoseMappingHeadlinesAndMachineSummary() {
        let tz = TimeZone(secondsFromGMT: 8 * 3600)!
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = tz
        let resumeDate = cal.date(from: DateComponents(year: 2026, month: 12, day: 8, hour: 16, minute: 0))!
        let nowDate = resumeDate.addingTimeInterval(-(2 * 3600 + 14 * 60))

        let n1 = UUID()
        let n2 = UUID()
        var bot = WorkbenchBot(name: "索引优化", goal: "优化慢查询", currentStep: "分析 EXPLAIN", status: .working, targetNodeIDs: [n1])
        XCTAssertEqual(bot.spritePose, .working)
        XCTAssertEqual(bot.displayHeadline(), "分析 EXPLAIN")
        XCTAssertEqual(bot.machineSummary { $0 == n1 ? "prod-db" : nil }, "prod-db")

        bot.targetNodeIDs = [n1, n2]
        XCTAssertEqual(bot.machineSummary { _ in "prod" }, "2 台机")

        bot.status = .pausedQuota
        bot.resumeTask = ScheduledResumeTask(
            id: "r1", sessionId: bot.id.uuidString, engine: "claude", taskGoal: bot.goal,
            reason: .fiveHourLimit, status: .queued,
            resumeAtUnixMs: WorkbenchBot.nowUnixMs(resumeDate),
            createdAtUnixMs: WorkbenchBot.nowUnixMs(nowDate),
            updatedAtUnixMs: WorkbenchBot.nowUnixMs(nowDate)
        )
        XCTAssertEqual(bot.spritePose, .pausedQuota)
        XCTAssertEqual(bot.displayHeadline(now: nowDate, timeZone: tz), "16:00 自动续跑")

        bot.status = .waitingApproval
        XCTAssertEqual(bot.spritePose, .waiting)

        bot.status = .completed
        bot.hasUnreadCompletion = true
        bot.lastCompletion = TaskCompletionSummary(testsPassed: true, summary: "已生成迁移 SQL")
        XCTAssertEqual(bot.spritePose, .completed)
        XCTAssertEqual(bot.displayHeadline(), "已生成迁移 SQL")

        bot.hasUnreadCompletion = false
        XCTAssertEqual(bot.spritePose, .idle)

        bot.status = .failed
        XCTAssertEqual(bot.spritePose, .waiting)

        bot.status = .archived
        XCTAssertEqual(bot.spritePose, .offline)

        // Fallback chain: empty currentStep -> activeForegroundCommand -> name.
        bot.status = .idle
        bot.currentStep = ""
        XCTAssertEqual(bot.displayHeadline(activeForegroundCommand: "cargo test"), "cargo test")
        XCTAssertEqual(bot.displayHeadline(activeForegroundCommand: nil), "索引优化")
    }

    @MainActor
    func testDistinctSpriteAssignmentAcrossEightBotsAndPersistentFollowUpReuse() {
        let store = WorkbenchBotStore()
        var assigned: [PixelSpriteID] = []
        for idx in 1...8 {
            let bot = store.createBot(name: "Bot \(idx)", targetNodeIDs: [WorkbenchNodeItem.localMacNodeID])
            assigned.append(bot.spriteID)
        }
        XCTAssertEqual(Set(assigned).count, 8, "8 concurrent Bots should receive all 8 distinct built-in sprites")

        // Reusable persistent Bot flow: complete -> send follow-up sentence -> returns to .working.
        let targetID = store.bots[0].id
        store.completeBot(targetID, summary: TaskCompletionSummary(testsPassed: true, summary: "第一轮完成"))
        XCTAssertEqual(store.bot(id: targetID)?.status, .completed)
        XCTAssertTrue(store.bot(id: targetID)?.hasUnreadCompletion == true)

        var deliveredToShell: [(UUID, String)] = []
        var capturedPrompts: [(String, String)] = []
        store.onDeliverInstruction = { sid, text in deliveredToShell.append((sid, text)); return true }
        store.onCustomTurnStream = { _, engine, prompt, _ in
            capturedPrompts.append((engine, prompt))
            return AsyncStream { continuation in
                continuation.yield(.assistantDelta(text: "已更新 CHANGELOG.md。"))
                continuation.yield(.completed(summary: "已更新 CHANGELOG.md", exitCode: 0, cliSessionRef: "sess-1"))
                continuation.finish()
            }
        }

        _ = store.dispatchInstruction("顺便把 changelog 也更新一下", for: targetID)
        let reused = store.bot(id: targetID)
        XCTAssertEqual(reused?.status, .working)
        XCTAssertEqual(reused?.hasUnreadCompletion, false)
        XCTAssertEqual(reused?.primaryNodeID, WorkbenchNodeItem.localMacNodeID)
        XCTAssertEqual(reused?.messages.first?.role, .user)
        XCTAssertEqual(reused?.messages.first?.text, "顺便把 changelog 也更新一下")
        XCTAssertEqual(reused?.messages.last?.role, .assistant)
        XCTAssertTrue(reused?.messages.last?.isStreaming == true)
        XCTAssertTrue(deliveredToShell.isEmpty, "Bot chat MUST NEVER paste raw Chinese prose into bare zsh")

        // One-shot archive cancels turn and moves Bot out of activeBots.
        store.archiveBot(targetID)
        XCTAssertFalse(store.activeBots.contains(where: { $0.id == targetID }))
        XCTAssertTrue(store.archivedBots.contains(where: { $0.id == targetID }))
        _ = capturedPrompts
    }
}
