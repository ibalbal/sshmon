import Foundation
import SSHMonCore

extension AppModel {
    /// Seeds realistic `--demo` Bots strictly in explicit demo / screenshot flows (NEVER in real mode).
    func seedDemoBotsIfNeeded(now: Date = Date()) {
        guard isDemo, workbenchBotStore.bots.isEmpty else { return }
        let nowMs = WorkbenchBot.nowUnixMs(now)
        let localID = WorkbenchNodeItem.localMacNodeID
        let firstRemote = servers.first?.id ?? localID
        let firstRemoteName = servers.first?.name ?? "prod-api-01"
        let thirdRemote = servers.dropFirst(2).first?.id ?? firstRemote
        let thirdRemoteName = servers.dropFirst(2).first?.name ?? firstRemoteName

        workbenchBotStore.discoveryByNode[localID] = WorkbenchBotStore.makeDemoDiscovery(for: localID)
        for server in servers {
            workbenchBotStore.discoveryByNode[server.id] = WorkbenchBotStore.makeDemoDiscovery(for: server.id)
        }

        let localPrimarySID = spawnOwnedBotSession(on: localID, directory: "~/workspace/airtty-api", engine: "claude", command: "claude")
        let remoteSubSID = (firstRemote != localID)
            ? spawnOwnedBotSession(on: firstRemote, directory: "/srv/airtty-api", engine: "codex", command: "codex")
            : nil
        if let sid = remoteSubSID, let term = session(byTabID: sid) {
            term.tabState.remoteDirectory = "/srv/airtty-api"
            term.tabState.latencyMilliseconds = 12
            term.tabState.activeCommand = "go test ./internal/api/..."
            term.tabState.activityState = .runningCommand
        }

        var workingLinks: [WorkbenchBotTerminalLink] = []
        if let lsid = localPrimarySID {
            workingLinks.append(WorkbenchBotTerminalLink(
                sessionID: lsid, nodeID: localID, engine: "claude", label: "主·This Mac",
                isPrimary: true, workingDirectory: "~/workspace/airtty-api",
                cliSessionRef: "demo-claude-8f4a", isInteractiveCLI: true,
                status: .completed, lastSummary: "已核对 release/v3.2 分支改动", updatedAtUnixMs: nowMs - 90_000
            ))
        }
        if let rsid = remoteSubSID {
            workingLinks.append(WorkbenchBotTerminalLink(
                sessionID: rsid, nodeID: firstRemote, engine: "codex", label: firstRemoteName,
                isPrimary: false, workingDirectory: "/srv/airtty-api",
                isInteractiveCLI: true, status: .running,
                lastSummary: "正在执行接口回归测试", updatedAtUnixMs: nowMs - 10_000
            ))
        }

        let workingMessages: [WorkbenchBotMessage] = [
            WorkbenchBotMessage(
                role: .user,
                text: "检查 release/v3.2 分支改动，并在 \(firstRemoteName) 滚动升级 API 后跑通回归测试。",
                nodeID: localID, engine: "claude", status: .completed,
                createdAtUnixMs: nowMs - 290_000
            ),
            WorkbenchBotMessage(
                role: .assistant,
                text: "收到。我先在 This Mac 核对 `release/v3.2` 提交记录，再打开 \(firstRemoteName) 子 CLI 终端完成灰度重载和接口回归测试。",
                nodeID: localID, sessionID: localPrimarySID, engine: "claude", status: .completed,
                createdAtUnixMs: nowMs - 280_000
            ),
            WorkbenchBotMessage(
                role: .subtask,
                title: "核对 release/v3.2 最近提交",
                nodeID: localID, sessionID: localPrimarySID, engine: "claude", status: .completed,
                toolName: "Bash", command: "git log -n 3 --oneline release/v3.2", exitCode: 0,
                outputExcerpt: "a83c10f feat(api): graceful drain on SIGUSR2\n41de902 fix(auth): refresh token clock skew\n9b2011a test(api): add reload smoke suite",
                createdAtUnixMs: nowMs - 220_000
            ),
            WorkbenchBotMessage(
                role: .subtask,
                title: "systemctl reload airtty-api && healthz",
                nodeID: firstRemote, sessionID: remoteSubSID ?? localPrimarySID, engine: "codex", status: .completed,
                toolName: "Codex", command: "systemctl reload airtty-api && curl -sf http://127.0.0.1:8080/healthz",
                exitCode: 0,
                outputExcerpt: "{\"status\":\"ok\",\"version\":\"3.2.0\",\"active_conns\":128}",
                isManualTerminalSync: true,
                createdAtUnixMs: nowMs - 95_000
            ),
            WorkbenchBotMessage(
                role: .subtask,
                title: "执行 API 回归测试套件",
                nodeID: firstRemote, sessionID: remoteSubSID ?? localPrimarySID, engine: "codex", status: .running,
                toolName: "Bash", command: "go test ./internal/api/... -count=1",
                outputExcerpt: "ok  airtty/internal/api/auth  0.42s\nok  airtty/internal/api/rate  0.31s\n=== RUN TestZeroDowntimeReload",
                isStreaming: true,
                createdAtUnixMs: nowMs - 18_000
            ),
            WorkbenchBotMessage(
                role: .assistant,
                text: "\(firstRemoteName) 灰度重载与健康检查已通过，正在等待 `TestZeroDowntimeReload` 完成，随后汇总 Diff 与验收单…",
                nodeID: localID, sessionID: localPrimarySID, engine: "claude", status: .running,
                isStreaming: true, createdAtUnixMs: nowMs - 8_000
            ),
        ]

        let workingBot = WorkbenchBot(
            name: "零停机升级 API",
            goal: "滚动升级 API 集群并跑通回归测试",
            currentStep: "正在 \(firstRemoteName) 执行回归测试",
            spriteID: .mint,
            status: .working,
            primaryNodeID: localID,
            workingDirectory: "~/workspace/airtty-api",
            connectedNodeIDs: firstRemote != localID ? [firstRemote] : [],
            sessionIDs: [localPrimarySID, remoteSubSID].compactMap { $0 },
            activeSessionID: remoteSubSID ?? localPrimarySID,
            activeEngine: "claude",
            primaryCLISessionRef: "demo-claude-8f4a",
            terminalLinks: workingLinks,
            messages: workingMessages,
            steps: [
                WorkbenchBotStep(title: "核对 release/v3.2 分支", nodeID: localID, status: .completed, updatedAtUnixMs: nowMs - 220_000),
                WorkbenchBotStep(title: "重载 \(firstRemoteName) 并验活", nodeID: firstRemote, status: .completed, updatedAtUnixMs: nowMs - 95_000),
                WorkbenchBotStep(title: "执行接口回归测试", nodeID: firstRemote, status: .running, updatedAtUnixMs: nowMs - 15_000),
            ],
            createdAtUnixMs: nowMs - 300_000,
            updatedAtUnixMs: nowMs - 8_000
        )

        let resumeAtMs = nowMs + (2 * 3600 + 14 * 60 + 30) * 1000
        let pausedBotID = UUID()
        let pausedSession = spawnOwnedBotSession(on: thirdRemote, directory: "/var/lib/mysql", engine: "claude", command: "claude")
        if let sid = pausedSession, let term = session(byTabID: sid) {
            term.tabState.remoteDirectory = "/var/lib/mysql"
            term.tabState.latencyMilliseconds = 15
            term.tabState.activityState = .idlePrompt
        }
        let pausedLinks: [WorkbenchBotTerminalLink] = pausedSession.map { sid in
            [WorkbenchBotTerminalLink(
                sessionID: sid, nodeID: thirdRemote, engine: "claude", label: "主·\(thirdRemoteName)",
                isPrimary: true, workingDirectory: "/var/lib/mysql", isInteractiveCLI: true,
                status: .paused, lastSummary: "已采样 24h 慢查询日志", updatedAtUnixMs: nowMs - 60_000
            )]
        } ?? []
        let pausedBot = WorkbenchBot(
            id: pausedBotID,
            name: "慢查询索引优化",
            goal: "分析 MySQL 慢日志并生成迁移 SQL",
            currentStep: "分析 EXPLAIN 计划",
            spriteID: .amber,
            status: .pausedQuota,
            primaryNodeID: thirdRemote,
            workingDirectory: "/var/lib/mysql",
            sessionIDs: [pausedSession].compactMap { $0 },
            activeSessionID: pausedSession,
            activeEngine: "claude",
            terminalLinks: pausedLinks,
            messages: [
                WorkbenchBotMessage(role: .user, text: "分析过去 24 小时 MySQL 慢日志，给出联合索引迁移 SQL。", nodeID: thirdRemote, engine: "claude", createdAtUnixMs: nowMs - 600_000),
                WorkbenchBotMessage(role: .subtask, title: "采集 Top 5 慢查询样本", nodeID: thirdRemote, sessionID: pausedSession, engine: "claude", status: .completed, toolName: "Bash", command: "mysqldumpslow -s t -t 5 /var/log/mysql/slow.log", exitCode: 0, outputExcerpt: "Count: 1842  Time=2.41s (4439s)  SELECT * FROM audit_events WHERE tenant_id = N ORDER BY created_at DESC LIMIT 50", createdAtUnixMs: nowMs - 500_000),
                WorkbenchBotMessage(role: .quota, title: "Claude 5h 额度已耗尽", text: "已排入同引擎自动续跑队列，也可一键切至 Codex 或手动立即重试。", nodeID: thirdRemote, sessionID: pausedSession, engine: "claude", status: .paused, createdAtUnixMs: nowMs - 60_000),
            ],
            resumeTask: ScheduledResumeTask(
                id: "demo-resume-1", sessionId: pausedBotID.uuidString.lowercased(),
                nodeId: thirdRemote.uuidString.lowercased(), engine: "claude",
                taskGoal: "分析 MySQL 慢日志并生成迁移 SQL", currentStep: "分析 EXPLAIN 计划",
                reason: .fiveHourLimit, status: .queued, resumeAtUnixMs: resumeAtMs,
                createdAtUnixMs: nowMs - 600_000, updatedAtUnixMs: nowMs - 60_000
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
            primaryNodeID: localID,
            workingDirectory: "~/workspace/airtty",
            activeEngine: "codex",
            messages: [
                WorkbenchBotMessage(role: .user, text: "排查 macOS 休眠唤醒后 SSH 重连卡死问题，并补齐单元测试。", nodeID: localID, engine: "codex", createdAtUnixMs: nowMs - 1_700_000),
                WorkbenchBotMessage(role: .subtask, title: "运行重连单元测试", nodeID: localID, engine: "codex", status: .completed, toolName: "Bash", command: "swift test --filter ReconnectCoordinator", exitCode: 0, outputExcerpt: "Executed 14 tests, with 0 failures (0 unexpected) in 1.18s", createdAtUnixMs: nowMs - 180_000),
                WorkbenchBotMessage(role: .assistant, text: "根因已修复：唤醒回调在旧 `connectionGeneration` 尚未退出前抢占了重连锁。已改为按 generation 串行交接并补充 14 项单测，全部通过。", nodeID: localID, engine: "codex", status: .completed, createdAtUnixMs: nowMs - 130_000),
                WorkbenchBotMessage(role: .system, title: "任务验收完成", text: "已修改 2 个文件 · 14/14 项测试通过", nodeID: localID, engine: "codex", status: .completed, createdAtUnixMs: nowMs - 120_000),
            ],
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
                WorkbenchBotStep(title: "定位唤醒回调竞态条件", nodeID: localID, status: .completed),
                WorkbenchBotStep(title: "补齐重连单元测试 (14/14)", nodeID: localID, status: .completed),
            ],
            hasUnreadCompletion: true,
            createdAtUnixMs: nowMs - 1_800_000,
            updatedAtUnixMs: nowMs - 120_000
        )

        workbenchBotStore.bots = [workingBot, pausedBot, doneBot]
    }
}
