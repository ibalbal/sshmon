import CryptoKit
import Foundation
import SSHMonCore
import SSHMonShared

/// Notification route helpers, Autopilot goal dispatch, session badges, and demo fixtures for `CockpitInboxStore`.
@MainActor
public extension CockpitInboxStore {
    /// Handles a lock-screen actionable notification reply/approve/deny even before inbox hydration.
    /// Fail-closed: looks up cached approval FIRST and refuses non-foreground `allow: true` whenever
    /// high-risk, missing `nonce`, or uncached without explicit `riskLevel`/`policyTier`.
    @discardableResult
    func handleQuickNotificationDecision(
        route: CockpitNotificationRoute,
        allow: Bool,
        reason: String? = nil,
        authBundle: MobileAuthBundle?,
        deviceNodeID: String,
        apiClient: MobileServerAPIClient,
        privateKey: Curve25519.Signing.PrivateKey? = nil
    ) async -> Bool {
        guard let rawID = route.approvalID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawID.isEmpty else {
            return false
        }
        let cachedItem = pendingApprovals.first(where: { $0.id == rawID })
        let item = cachedItem ?? makeApprovalItem(from: route, approvalID: rawID)
        if allow {
            let missingUncachedTier = cachedItem == nil && route.riskLevel == nil && route.policyTier == nil
            let missingNonce = item.nonce.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if route.isHighRisk || item.isHighRisk || missingNonce || missingUncachedTier {
                presentApprovalFromRoute(route)
                return false
            }
        }
        return await submitDecision(
            for: item,
            allow: allow,
            requestedScope: .once,
            reason: reason,
            authBundle: authBundle,
            deviceNodeID: deviceNodeID,
            apiClient: apiClient,
            privateKey: privateKey
        )
    }

    func presentApprovalFromRoute(_ route: CockpitNotificationRoute) {
        guard let approvalID = route.approvalID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !approvalID.isEmpty else { return }
        if let existing = pendingApprovals.first(where: { $0.id == approvalID }) {
            selectedApprovalForDetail = existing
            return
        }
        let placeholder = makeApprovalItem(from: route, approvalID: approvalID)
        pendingApprovals.insert(placeholder, at: 0)
        selectedApprovalForDetail = placeholder
    }

    func evictDismissedApproval(id: String) {
        let trimmed = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if pendingApprovals.contains(where: { $0.id == trimmed }) || selectedApprovalForDetail?.id == trimmed {
            removeApproval(id: trimmed)
            showTransientFeedback("该审批已在其他设备处理，已自动清除。")
        }
    }

    /// Fail-closed default: unknown unhydrated placeholders default to `.high` / `.tierCEscalate`
    /// until the server returns authoritative risk metadata and nonce.
    func makeApprovalItem(from route: CockpitNotificationRoute, approvalID: String) -> CockpitApprovalItem {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        return CockpitApprovalItem(
            id: approvalID,
            sessionID: route.sessionID ?? "",
            nodeID: route.nodeID ?? "",
            nodeName: (route.nodeID?.isEmpty == false) ? (route.nodeID ?? "This Mac") : "This Mac",
            toolName: route.toolName ?? "shell",
            commandPreviewRedacted: route.commandPreviewRedacted ?? "正在同步脱敏命令全文，请下拉刷新或核对终端会话。",
            riskLevel: route.riskLevel ?? .high,
            policyTier: route.policyTier ?? .tierCEscalate,
            nonce: route.nonce ?? "",
            status: .pending,
            createdAtUnixMs: nowMs,
            expiresAtUnixMs: route.expiresAtUnixMs ?? (nowMs + 300_000)
        )
    }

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
        autopilotSummary(for: session)?.diffStatText
    }

    /// Autopilot run bound to `session` (by controller UUID or persistent PTY session id).
    func autopilotSummary(for session: MobileTerminalSessionController) -> CockpitAutopilotSummary? {
        let ptyID = session.ptySessionID
        return autopilotSummaries.first(where: { item in
            item.sessionID == session.id.uuidString
                || (ptyID.map { !$0.isEmpty && item.sessionID == $0 } ?? false)
        })
    }

    /// Official CLI / hook quota snapshot for `session`; `nil` hides the quota pill.
    func quotaSnapshot(for session: MobileTerminalSessionController) -> AgentQuotaSnapshot? {
        autopilotSummary(for: session)?.quota
    }

    func hasPendingApproval(for session: MobileTerminalSessionController) -> Bool {
        if session.state.activity == .waitingApproval || session.state.approvalHint != nil { return true }
        let ptyID = session.ptySessionID
        return pendingApprovals.contains { item in
            item.sessionID == session.id.uuidString
                || (ptyID.map { !$0.isEmpty && item.sessionID == $0 } ?? false)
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
                updatedAt: now.addingTimeInterval(-180),
                diffPatch: MobileDiffSampleData.sftpResumePatch,
                quota: AgentQuotaSnapshot(
                    agentKind: .claude,
                    modelName: "claude-sonnet",
                    contextUsedTokens: 118_000,
                    contextLimitTokens: 200_000,
                    rateLimitResetAtUnixMs: nowMs + 2 * 3_600_000 + 15 * 60_000,
                    sourceLabel: "statusline",
                    updatedAtUnixMs: nowMs
                )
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
