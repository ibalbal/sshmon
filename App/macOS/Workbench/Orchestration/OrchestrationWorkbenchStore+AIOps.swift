import Foundation
import SSHMonCore
import SSHMonSSHMac

/// Hot Handoff preparation and fail-closed read-only AIOps triage operations for `OrchestrationWorkbenchStore`.
extension OrchestrationWorkbenchStore {
    @discardableResult
    func prepareHandoff(
        repoRoot: String,
        targetNodeId: String,
        branch: String? = nil,
        summary: String? = nil,
        envHintKeys: [String]? = nil
    ) async -> HandoffPackage? {
        guard !isMASBuild else {
            lastError = "Mac App Store 沙盒版不支持本地守护进程热交接打包。"
            return nil
        }
        guard !isPreparingHandoff else { return nil }
        isPreparingHandoff = true
        lastError = nil
        defer { isPreparingHandoff = false }
        let safeKeys = HandoffEnvHintAllowlist.filterSafeKeys(envHintKeys ?? Array(selectedEnvHintKeys))
        let request = M4HandoffWorktreeRequest(
            repoRoot: repoRoot,
            targetNode: targetNodeId,
            branch: branch,
            summary: summary,
            envHintKeys: safeKeys,
            suspendLocal: suspendLocalOnHandoff,
            batteryPercent: batteryPercent,
            onACPower: onACPower,
            activeMinutes: activeRunMinutes
        )
        do {
            let pkg = try await backend.prepareHandoff(request)
            lastHandoffPackage = pkg
            statusNotice = "已准备热交接包 \(pkg.id) → \(pkg.targetNode)（分支 \(pkg.tempBranch)，仅含 \(pkg.envHints.count) 个白名单变量名）。"
            return pkg
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func toggleBotAutoTrigger(botID: String, enabled: Bool) async {
        guard let idx = bots.firstIndex(where: { $0.id == botID }) else { return }
        guard !isMASBuild else {
            lastError = "Mac App Store 沙盒版不支持修改守护进程 AIOps Bot。"
            return
        }
        var updated = bots[idx]
        updated.autoTriggerEnabled = enabled
        do {
            let saved = try await backend.saveAIOpsBot(updated)
            bots[idx] = saved
            statusNotice = saved.autoTriggerEnabled
                ? "已为「\(saved.name)」开启自动触发（仍受 30 分钟冷却与只读白名单约束）。"
                : "已关闭「\(saved.name)」自动触发（仅允许手动排查）。"
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Dual-gate manual read-only AIOps triage: requires `allowReadOnlyTriageAgent == true`
    /// AND validates every single command through `AIOpsReadOnlyCommandValidator`.
    @discardableResult
    func triggerManualTriage(
        bot: AIOpsBotConfig?,
        nodeId: String,
        metricKind: String = "manual_triage",
        commands: [String]? = nil
    ) async -> AIOpsDiagnosticCard? {
        guard !isMASBuild else {
            lastError = "Mac App Store 沙盒版不支持触发只读 AIOps 巡检。"
            return nil
        }
        guard allowReadOnlyTriageAgent else {
            lastError = "403 已拒绝：目标节点未开启签名自策略 NodeSelfPolicy.AllowReadOnlyTriageAgent。"
            return nil
        }
        let targetCommands = commands ?? [manualCommandDraft]
        guard !targetCommands.isEmpty else {
            lastError = "请至少提供一条只读诊断命令。"
            return nil
        }
        for cmd in targetCommands {
            if case let .failure(err) = AIOpsReadOnlyCommandValidator.validate(cmd) {
                lastError = "只读白名单拦截：\(WorkbenchDAGStatusPalette.describeValidationError(err))"
                return nil
            }
        }
        guard !isRunningTriage else { return nil }
        isRunningTriage = true
        lastError = nil
        defer { isRunningTriage = false }

        do {
            let req = M4TriggerAIOpsTriageRequest(
                botId: bot?.id,
                nodeId: nodeId,
                metricKind: metricKind,
                manual: true,
                commands: targetCommands,
                allowReadOnlyTriageAgent: allowReadOnlyTriageAgent,
                policySigned: policySigned
            )
            let res = try await backend.triggerAIOpsTriage(req)
            if res.deduplicated {
                statusNotice = "处于 30 分钟冷却去重窗口内，已复用最近一次巡检结果。"
            } else if let incident = res.incident {
                incidents.insert(incident, at: 0)
                statusNotice = "只读巡检完成（\(res.card?.toolRoundsUsed ?? 0) 轮 · 严禁自动执行修复）。"
            }
            return res.card
        } catch let MeshIPCError.apiError(code, msg) where code == 403 {
            lastError = "403 权限锁拦截：\(msg)"
            return nil
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    /// Stages a suggested remediation command for mandatory Ed25519 confirmation. NEVER auto-executes!
    func requestFixCommandApproval(card: AIOpsDiagnosticCard, suggestion: AIOpsFixSuggestion) {
        guard suggestion.requiresEd25519Approval else {
            lastError = "安全策略拦截：修复命令必须启用 Ed25519 审批。"
            return
        }
        let now = nowMs()
        let sanitizedCmd = DiffAgentNoteFormatter.sanitizeForTerminal(suggestion.command, allowNewlines: false)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitizedCmd.isEmpty else {
            lastError = "修复命令为空或包含非法控制字符。"
            return
        }
        let payload = "airtty-aiops-fix-v1:\n\(card.id)\n\(card.nodeId)\n\(sanitizedCmd)\n\(now)"
        pendingFixApproval = PendingAIOpsFixApproval(
            id: "\(card.id):\(now)",
            cardId: card.id,
            nodeId: card.nodeId,
            suggestion: suggestion,
            canonicalPayload: payload,
            createdAtUnixMs: now
        )
    }

    /// Signs the staged fix command with Ed25519 and pastes it safely into the terminal (NO auto-run).
    @discardableResult
    func confirmAndPastePendingFix() async -> Bool {
        guard var draft = pendingFixApproval, draft.suggestion.requiresEd25519Approval else { return false }
        guard !isMASBuild else {
            lastError = "Mac App Store 沙盒版不支持远端签名审批。"
            return false
        }
        let safeCommand = DiffAgentNoteFormatter.sanitizeForTerminal(draft.suggestion.command, allowNewlines: false)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !safeCommand.isEmpty else {
            pendingFixApproval = nil
            lastError = "修复命令包含非法控制字符，已拦截。"
            return false
        }
        do {
            let (_, signature) = try await backend.signPayload(Data(draft.canonicalPayload.utf8))
            draft.signature = signature
            pendingFixApproval = nil
            let delivered = onPasteFixToTerminal?(safeCommand) ?? false
            if delivered {
                pastedFixCommandsCount += 1
                statusNotice = "已通过 Ed25519 审批并安全粘贴至当前终端（请按 Return 手动确认执行）。"
            } else {
                statusNotice = "已记录 Ed25519 审批签名，但当前无就绪终端接收粘贴；请先聚焦目标终端。"
            }
            return delivered
        } catch {
            lastError = "Ed25519 签名失败：\(error.localizedDescription)"
            return false
        }
    }
}
