import Foundation
import SSHMonCore
import SSHMonShared

/// Autopilot goal dispatch, session lookup badges, and demo fixtures for `CockpitInboxStore`.
@MainActor
public extension CockpitInboxStore {
    func dispatchAutopilotGoal(
        targetNodeID: String? = nil,
        targetNodeName: String = "This Mac",
        authBundle: MobileAuthBundle?,
        apiClient: MobileServerAPIClient
    ) async {
        let goal = autopilotPromptDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty, !isDispatchingAutopilot else { return }
        isDispatchingAutopilot = true
        defer { isDispatchingAutopilot = false }

        if let bundle = authBundle {
            do {
                let created = try await apiClient.dispatchAutopilotRun(
                    serverURL: bundle.serverUrl,
                    accessToken: bundle.accessToken,
                    goal: goal,
                    targetNodeID: targetNodeID,
                    preset: autoApprovalPreset
                )
                autopilotSummaries.insert(
                    created ?? makeLocalQueuedRun(goal: goal, nodeID: targetNodeID ?? "", nodeName: targetNodeName),
                    at: 0
                )
                autopilotPromptDraft = ""
                lastError = ""
                showTransientFeedback("Autopilot 目标已派发至 \(targetNodeName)。")
                return
            } catch MobileAPIError.endpointMissing {
                autopilotSummaries.insert(
                    makeLocalQueuedRun(goal: goal, nodeID: targetNodeID ?? "", nodeName: targetNodeName),
                    at: 0
                )
                autopilotPromptDraft = ""
                showTransientFeedback("已记录目标（服务端升级至 M2 后自动远端调度）。")
                return
            } catch {
                lastError = MobileAPIError.friendlyMessage(for: error, fallback: error.localizedDescription)
                return
            }
        }

        autopilotSummaries.insert(
            makeLocalQueuedRun(goal: goal, nodeID: targetNodeID ?? "", nodeName: targetNodeName),
            at: 0
        )
        autopilotPromptDraft = ""
        showTransientFeedback("已在演示模式排队 Autopilot 目标。")
    }

    func confirmAutopilotDelivery(runID: String) {
        guard let idx = autopilotSummaries.firstIndex(where: { $0.id == runID }) else { return }
        autopilotSummaries[idx].status = .delivered
        if selectedAutopilotForDiff?.id == runID {
            selectedAutopilotForDiff = nil
        }
        showTransientFeedback("已确认交付 \(autopilotSummaries[idx].branch)。")
    }

    func diffStatBadge(for session: MobileTerminalSessionController) -> String? {
        autopilotSummaries.first(where: {
            $0.sessionID == session.id.uuidString
                || (!session.ptySessionID.isEmpty && $0.sessionID == session.ptySessionID)
        })?.diffStatText
    }

    func hasPendingApproval(for session: MobileTerminalSessionController) -> Bool {
        if session.aiActivityState.isWaitingApproval { return true }
        return pendingApprovals.contains {
            $0.sessionID == session.id.uuidString
                || (!session.ptySessionID.isEmpty && $0.sessionID == session.ptySessionID)
        }
    }

    func loadDemoData(now: Date = Date()) {
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        autoApprovedAuditCount = 14
        pendingApprovals = [
            CockpitApprovalItem(
                id: "apr-demo-high-risk",
                sessionID: "sess-demo-auth",
                workspaceID: "ws-feat-auth",
                nodeID: "this-mac",
                nodeName: "This Mac",
                branch: "feat/auth",
                agentKind: .claude,
                toolName: "shell",
                commandPreviewRedacted: "git push origin feat/auth --force-with-lease",
                targetPath: "~/wt/feat-auth",
                riskLevel: .high,
                policyTier: .tierCEscalate,
                nonce: "demo-nonce-tier-c-01",
                status: .pending,
                createdAtUnixMs: nowMs - 48_000,
                expiresAtUnixMs: nowMs + 252_000
            ),
            CockpitApprovalItem(
                id: "apr-demo-tier-b",
                sessionID: "sess-demo-deps",
                workspaceID: "ws-fix-sftp",
                nodeID: "node-prod-01",
                nodeName: "prod-01",
                branch: "fix/sftp-resume",
                agentKind: .opencode,
                toolName: "shell",
                commandPreviewRedacted: "pnpm add zod@3.24.2 --save-exact",
                targetPath: "/srv/airtty",
                riskLevel: .medium,
                policyTier: .tierBAsk,
                nonce: "demo-nonce-tier-b-02",
                status: .pending,
                createdAtUnixMs: nowMs - 20_000,
                expiresAtUnixMs: nowMs + 280_000
            ),
        ]
        autopilotSummaries = [
            CockpitAutopilotSummary(
                id: "run-demo-sftp",
                goal: "补齐 SFTP 上传断点续传并验证 40% 断网恢复",
                status: .readyForAcceptance,
                nodeID: "this-mac",
                nodeName: "This Mac",
                sessionID: nil,
                branch: "fix/sftp-resume",
                subtasksPassed: 3,
                subtasksTotal: 3,
                selfHealCount: 1,
                autoApprovedCount: 14,
                testsPassed: 42,
                testsTotal: 42,
                additions: 138,
                deletions: 8,
                filesChanged: [
                    "SFTPStreamClient+Upload.swift (+96/-4)",
                    "SFTPResumeTests.swift (+42/-4)",
                ],
                diffSummaryRedacted: "已改用 .airtty-up-<sha6> 暂存文件名，断网重连校验尾部 4 KiB 后从偏移续写，并以 posix-rename 原子替换。",
                keyDecisions: [
                    "第 2 轮单测发现 mtime 变更未失效暂存文件，已自愈修复哈希输入。",
                    "所有只读/单测命令由 balanced 策略自动放行（14 项）。",
                ],
                updatedAt: now.addingTimeInterval(-180)
            ),
        ]
    }

    private func makeLocalQueuedRun(goal: String, nodeID: String, nodeName: String) -> CockpitAutopilotSummary {
        CockpitAutopilotSummary(
            id: "run-\(UUID().uuidString.prefix(8).lowercased())",
            goal: goal,
            status: .running,
            nodeID: nodeID,
            nodeName: nodeName,
            branch: "autopilot/\(UUID().uuidString.prefix(6).lowercased())",
            subtasksPassed: 0,
            subtasksTotal: 1
        )
    }
}
