import Foundation
import SSHMonCore

extension AppModel {
    /// Seeds realistic `--demo` Bots strictly in explicit demo / screenshot flows (NEVER in real mode).
    func seedDemoBotsIfNeeded(now: Date = Date()) {
        guard isDemo, workbenchBotStore.bots.isEmpty else { return }
        let nowMs = WorkbenchBot.nowUnixMs(now)
        let firstRemote = servers.first?.id ?? WorkbenchNodeItem.localMacNodeID
        let secondRemote = servers.dropFirst().first?.id ?? firstRemote
        let thirdRemote = servers.dropFirst(2).first?.id ?? firstRemote

        let multiSessionA = spawnOwnedBotSession(on: firstRemote, directory: "/srv/airtty-api")
        if let sid = multiSessionA, let term = session(byTabID: sid) {
            term.tabState.remoteDirectory = "/srv/airtty-api"
            term.tabState.latencyMilliseconds = 12
            term.tabState.activeCommand = "go test ./..."
            term.tabState.activityState = .runningCommand
        }
        let multiSessionB = (secondRemote != firstRemote)
            ? spawnOwnedBotSession(on: secondRemote, directory: "/srv/airtty-api")
            : nil
        if let sid = multiSessionB, let term = session(byTabID: sid) {
            term.tabState.remoteDirectory = "/srv/airtty-api"
            term.tabState.latencyMilliseconds = 18
            term.tabState.activeCommand = ""
            term.tabState.activityState = .idlePrompt
            term.tabState.hasCompletedUnreadTask = true
        }

        let targetNodes = secondRemote != firstRemote ? [firstRemote, secondRemote] : [firstRemote]
        let workingBot = WorkbenchBot(
            name: "零停机升级 API",
            goal: "滚动升级 API 集群并跑通回归测试",
            currentStep: "正在 prod-api-01 执行回归测试",
            spriteID: .mint,
            status: .working,
            targetNodeIDs: targetNodes,
            sessionIDs: [multiSessionA, multiSessionB].compactMap { $0 },
            activeSessionID: multiSessionA,
            activeEngine: "claude",
            steps: [
                WorkbenchBotStep(title: "拉取 release/v3.2 分支", nodeID: firstRemote, status: .completed, updatedAtUnixMs: nowMs - 180_000),
                WorkbenchBotStep(title: "编译并重载 prod-api-01", nodeID: firstRemote, status: .running, updatedAtUnixMs: nowMs - 15_000),
                WorkbenchBotStep(title: "灰度切换 gpu-build-02", nodeID: secondRemote, status: .pending, updatedAtUnixMs: nowMs),
            ],
            createdAtUnixMs: nowMs - 300_000,
            updatedAtUnixMs: nowMs - 10_000
        )

        let resumeAtMs = nowMs + (2 * 3600 + 14 * 60 + 30) * 1000
        let pausedBotID = UUID()
        let pausedSession = spawnOwnedBotSession(on: thirdRemote, directory: "/var/lib/mysql")
        if let sid = pausedSession, let term = session(byTabID: sid) {
            term.tabState.remoteDirectory = "/var/lib/mysql"
            term.tabState.latencyMilliseconds = 15
            term.tabState.activityState = .idlePrompt
        }
        let pausedBot = WorkbenchBot(
            id: pausedBotID,
            name: "慢查询索引优化",
            goal: "分析 MySQL 慢日志并生成迁移 SQL",
            currentStep: "分析 EXPLAIN 计划",
            spriteID: .amber,
            status: .pausedQuota,
            targetNodeIDs: [thirdRemote],
            sessionIDs: [pausedSession].compactMap { $0 },
            activeSessionID: pausedSession,
            activeEngine: "claude",
            resumeTask: ScheduledResumeTask(
                id: "demo-resume-1",
                sessionId: pausedBotID.uuidString.lowercased(),
                nodeId: thirdRemote.uuidString.lowercased(),
                engine: "claude",
                taskGoal: "分析 MySQL 慢日志并生成迁移 SQL",
                currentStep: "分析 EXPLAIN 计划",
                reason: .fiveHourLimit,
                status: .queued,
                resumeAtUnixMs: resumeAtMs,
                createdAtUnixMs: nowMs - 600_000,
                updatedAtUnixMs: nowMs - 60_000
            ),
            steps: [
                WorkbenchBotStep(title: "采集过去 24h 慢查询日志", nodeID: thirdRemote, status: .completed, updatedAtUnixMs: nowMs - 500_000),
                WorkbenchBotStep(title: "生成联合索引迁移脚本", nodeID: thirdRemote, status: .paused, updatedAtUnixMs: nowMs - 60_000),
            ],
            createdAtUnixMs: nowMs - 900_000,
            updatedAtUnixMs: nowMs - 60_000
        )

        let doneBot = WorkbenchBot(
            name: "修复 SSH 重连竞态",
            goal: "排查休眠唤醒后重连卡死并补齐单测",
            currentStep: "已修复重连锁竞态 · 14/14 通过",
            spriteID: .cobalt,
            status: .completed,
            targetNodeIDs: [WorkbenchNodeItem.localMacNodeID],
            activeEngine: "codex",
            lastCompletion: TaskCompletionSummary(
                changedFiles: [
                    "Packages/SSHMonKit/Sources/SSHMonSSHMac/ReconnectCoordinator.swift",
                    "App/Tests/SSHMonAppTests/SFTPStagingAndAutoReconnectTests.swift",
                ],
                testsPassed: true,
                summary: "已修复重连锁竞态 · 14/14 通过",
                completedAtUnixMs: nowMs - 120_000
            ),
            steps: [
                WorkbenchBotStep(title: "定位唤醒回调竞态条件", nodeID: WorkbenchNodeItem.localMacNodeID, status: .completed),
                WorkbenchBotStep(title: "补齐重连单元测试 (14/14)", nodeID: WorkbenchNodeItem.localMacNodeID, status: .completed),
            ],
            hasUnreadCompletion: true,
            createdAtUnixMs: nowMs - 1_800_000,
            updatedAtUnixMs: nowMs - 120_000
        )

        workbenchBotStore.bots = [workingBot, pausedBot, doneBot]
    }
}
