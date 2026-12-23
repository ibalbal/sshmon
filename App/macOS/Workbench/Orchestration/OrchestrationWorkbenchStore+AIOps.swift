import Foundation
import SSHMonCore
import SSHMonSSHMac

/// Hot Handoff preparation and fail-closed read-only AIOps triage operations for `OrchestrationPanelState`.
extension OrchestrationPanelState {
    static let handoffBranchPrefix = "airtty/handoff-"

    /// Validates an optional user-supplied handoff branch name matching Go `mesh/dispatch/handoff.go`:
    /// requires `"airtty/handoff-"` prefix with non-empty suffix and safe git ref syntax.
    static func isValidHandoffBranch(_ raw: String) -> Bool {
        guard raw.hasPrefix(handoffBranchPrefix),
              raw.count > handoffBranchPrefix.count,
              raw.utf8.count <= 128,
              !raw.dropFirst(handoffBranchPrefix.count).hasPrefix("/"),
              !raw.hasSuffix("/"), !raw.contains(".."), !raw.contains("//") else {
            return false
        }
        for scalar in raw.unicodeScalars {
            let v = scalar.value
            let isAlphaNum = (0x30...0x39).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
            let isAllowedPunct = v == 0x2F || v == 0x2E || v == 0x5F || v == 0x2D // / . _ -
            guard isAlphaNum || isAllowedPunct else { return false }
        }
        for seg in raw.split(separator: "/", omittingEmptySubsequences: false) {
            guard !seg.isEmpty, !seg.hasPrefix("."), !seg.hasSuffix("."), !seg.hasSuffix(".lock") else {
                return false
            }
        }
        return true
    }

    /// Scans raw scalars first (fail-closed on bidi/Trojan-Source controls, NUL, DEL, bare C0/C1
    /// incl. U+0085 NEL, and line breaks even inside OSC/DCS), strips full 7/8-bit ANSI CSI/OSC/DCS/
    /// SOS/PM/APC sequences (incl. `ESC[200~`/`ESC[201~`), then re-verifies no forbidden scalars remain.
    static func sanitizeAIOpsFixCommand(_ raw: String) -> String? {
        let scalars = Array(raw.unicodeScalars)
        var inOSC = false
        for i in scalars.indices {
            let v = scalars[i].value
            if isBidiScalar(v) || v == 0x0A || v == 0x0D || v == 0x2028 || v == 0x2029 || v == 0x00 || v == 0x7F {
                return nil
            }
            if v == 0x1B {
                if i + 1 < scalars.count, scalars[i + 1].value == 0x5D { inOSC = true }
                else if i + 1 < scalars.count, scalars[i + 1].value == 0x5C { inOSC = false }
                continue
            }
            if v == 0x9D { inOSC = true; continue }
            if v == 0x9C { inOSC = false; continue }
            if v == 0x07 {
                guard inOSC else { return nil }
                inOSC = false
                continue
            }
            if v < 0x20 { return nil }
            if (0x80...0x9F).contains(v), ![0x90, 0x98, 0x9B, 0x9C, 0x9D, 0x9E, 0x9F].contains(v) {
                return nil
            }
        }
        let stripped = DiffAgentNoteFormatter.sanitizeForTerminal(raw, allowNewlines: true)
        for scalar in stripped.unicodeScalars where isForbiddenControlOrBidiScalar(scalar) {
            return nil
        }
        let trimmed = stripped.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func isValidSigningToken(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw == raw.trimmingCharacters(in: .whitespacesAndNewlines) else { return false }
        return !raw.unicodeScalars.contains(where: isForbiddenControlOrBidiScalar)
    }

    private static func isBidiScalar(_ v: UInt32) -> Bool {
        v == 0x061C || v == 0x200E || v == 0x200F || (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v)
    }

    private static func isForbiddenControlOrBidiScalar(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        if v < 0x20 || v == 0x7F || (0x80...0x9F).contains(v) || v == 0x2028 || v == 0x2029 {
            return true
        }
        return isBidiScalar(v)
    }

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
        if let branch, !branch.isEmpty, !Self.isValidHandoffBranch(branch) {
            lastError = "交接分支名无效：必须以 airtty/handoff- 开头且为安全 Git 引用。"
            return nil
        }
        guard !isPreparingHandoff else { return nil }
        isPreparingHandoff = true
        lastError = nil
        defer { isPreparingHandoff = false }
        let safeKeys = HandoffEnvHintAllowlist.filterSafeKeys(envHintKeys ?? Array(selectedEnvHintKeys))
        let normalizedBranch = (branch?.isEmpty == false) ? branch : nil
        let request = M4HandoffWorktreeRequest(
            repoRoot: repoRoot,
            targetNode: targetNodeId,
            branch: normalizedBranch,
            summary: summary,
            envHintKeys: safeKeys,
            suspendLocal: suspendLocalOnHandoff,
            batteryPercent: batteryPercent,
            onACPower: onACPower,
            activeMinutes: activeRunMinutes
        )
        do {
            let pkg = try await data.backend.prepareHandoff(request)
            lastHandoffPackage = pkg
            statusNotice = "已准备热交接包 \(pkg.id) → \(pkg.targetNode)（分支 \(pkg.tempBranch)，仅含 \(pkg.envHints.count) 个白名单变量名）。"
            return pkg
        } catch {
            lastError = error.localizedDescription
            return nil
        }
    }

    func toggleBotAutoTrigger(botID: String, enabled: Bool) async {
        guard !isMASBuild else {
            lastError = "Mac App Store 沙盒版不支持修改守护进程 AIOps Bot。"
            return
        }
        guard !data.savingBotIDs.contains(botID),
              var updated = bots.first(where: { $0.id == botID }) else { return }
        updated.autoTriggerEnabled = enabled
        data.savingBotIDs.insert(botID)
        defer { data.savingBotIDs.remove(botID) }
        do {
            let saved = try await data.backend.saveAIOpsBot(updated)
            // Re-lookup by ID after await so concurrent refreshAll() mutations never cause OOB or overwrite.
            if let freshIdx = bots.firstIndex(where: { $0.id == botID }) {
                bots[freshIdx] = saved
            }
            statusNotice = saved.autoTriggerEnabled
                ? "已为「\(saved.name)」开启自动触发（仍受 30 分钟冷却与只读白名单约束）。"
                : "已关闭「\(saved.name)」自动触发（仅允许手动排查）。"
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Dual-gate manual read-only AIOps triage: requires `allowReadOnlyTriageAgent == true`,
    /// non-empty `nodeId`, and validates every command through `AIOpsReadOnlyCommandValidator`.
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
        let trimmedNodeID = nodeId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNodeID.isEmpty, Self.isValidSigningToken(trimmedNodeID) else {
            lastError = "请填写有效的目标节点 ID。"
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
                nodeId: trimmedNodeID,
                metricKind: metricKind,
                manual: true,
                commands: targetCommands,
                allowReadOnlyTriageAgent: allowReadOnlyTriageAgent,
                policySigned: policySigned
            )
            let res = try await data.backend.triggerAIOpsTriage(req)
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
        } catch let MeshIPCError.apiError(code, msg) where code == 404 {
            lastError = "404 未找到指定的 AIOps Bot：\(msg)"
            return nil
        } catch let MeshIPCError.apiError(code, msg) where code == 429 {
            lastError = "429 巡检触发频率或每日预算已达上限：\(msg)"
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
        guard Self.isValidSigningToken(card.id), Self.isValidSigningToken(card.nodeId) else {
            lastError = "安全策略拦截：诊断卡 ID 或节点 ID 包含非法控制字符。"
            return
        }
        guard let sanitizedCmd = Self.sanitizeAIOpsFixCommand(suggestion.command) else {
            lastError = "安全策略拦截：修复命令为空或包含换行、控制字符或双向覆盖字符。"
            return
        }
        let now = data.nowMs()
        guard now > 0 else {
            lastError = "签名载荷校验失败：系统时间戳无效。"
            return
        }
        let boundTarget = captureActiveWriteTarget?()
        let payload = "airtty-aiops-fix-v1:\n\(card.id)\n\(card.nodeId)\n\(sanitizedCmd)\n\(now)"
        pendingFixApproval = PendingAIOpsFixApproval(
            id: "\(card.id):\(now)",
            cardId: card.id,
            nodeId: card.nodeId,
            suggestion: suggestion,
            sanitizedCommand: sanitizedCmd,
            canonicalPayload: payload,
            createdAtUnixMs: now,
            boundWriteTarget: boundTarget
        )
    }

    /// Signs the staged fix command with Ed25519 and pastes it safely into the terminal (NO auto-run).
    /// Accepts `explicitDraft` so SwiftUI `.alert(..., presenting:)` synchronous dismissal never drops the action.
    @discardableResult
    func confirmAndPastePendingFix(_ explicitDraft: PendingAIOpsFixApproval? = nil) async -> Bool {
        guard !isConfirmingFixApproval else { return false }
        guard var draft = explicitDraft ?? pendingFixApproval, draft.suggestion.requiresEd25519Approval else { return false }
        guard !isMASBuild else {
            pendingFixApproval = nil
            lastError = "Mac App Store 沙盒版不支持远端签名审批。"
            return false
        }
        guard let safeCommand = Self.sanitizeAIOpsFixCommand(draft.sanitizedCommand) else {
            pendingFixApproval = nil
            lastError = "修复命令包含非法换行、控制字符或双向覆盖字符，已拦截。"
            return false
        }
        isConfirmingFixApproval = true
        pendingFixApproval = nil
        defer { isConfirmingFixApproval = false }
        do {
            let (_, signature) = try await data.backend.signPayload(Data(draft.canonicalPayload.utf8))
            draft.signature = signature
            guard let boundTarget = draft.boundWriteTarget,
                  let pasteToBound = onPasteFixToBoundTarget else {
                statusNotice = "没有可投递的终端。"
                return false
            }
            let result = await pasteToBound(safeCommand, boundTarget)
            switch result {
            case .written:
                pastedFixCommandsCount += 1
                statusNotice = "已通过 Ed25519 审批并安全粘贴至目标终端（请按 Return 手动确认执行）。"
                return true
            case .rejected(.staleGeneration), .rejected(.wrongSession), .rejected(.notAttached), .rejected(.closed):
                statusNotice = "会话已变化，未执行。"
                return false
            case .rejected, .indeterminate:
                statusNotice = "已记录 Ed25519 审批签名，但目标终端当前不可写入，未执行。"
                return false
            }
        } catch {
            lastError = "Ed25519 签名失败：\(error.localizedDescription)"
            return false
        }
    }
}
