import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac
import SwiftTerm

/// Summonable Bar query orchestration (`nl2cmd` + `risk`, `action`, `explain`, `translate`, `summarize`)
/// and unified target-bound single-pane delivery gate.
extension MacCopilotCoordinator {
    func submitBarQuery(
        attachment: MacCopilotPaneAttachment?,
        model: AppModel,
        ownerWindow: WorkbenchWindowController?,
        inputSource: BarInputSource = .barDraft
    ) {
        barTask?.cancel()
        barErrorMessage = nil
        barResult = nil

        guard preferences.isEnabled else {
            barErrorMessage = "灵魂副驾当前已关闭，请先在设置中开启。"
            return
        }

        let trimmedDraft = (inputSource == .liveTerminalOnly)
            ? ""
            : barDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let mode = barMode
        if mode == .commandAndAction && trimmedDraft.isEmpty {
            barErrorMessage = "请输入想要生成的命令描述或软件动作。"
            return
        }

        isBarBusy = true
        barTask = Task { @MainActor [weak self] in
            guard let self, self.preferences.isEnabled else { return }
            defer {
                if !Task.isCancelled { self.isBarBusy = false }
            }

            let boundTarget = await self.captureBoundTarget(from: attachment)
            let hostScope = boundTarget?.hostScope ?? attachment?.hostScope ?? "local"
            let history = self.memoryStore.commandHistory(forHostScope: hostScope)
            let profile = attachment?.buildHostProfile(history)
                ?? AirTTYCopilotHostContextProbe.buildLocalMacProfile(workingDirectory: "~", history: history)
            let memNotes = self.memoryStore.memoryNotes(forHostScope: hostScope, cwd: profile.cwd)
            let recent = self.memoryStore.recentBlocks(forHostScope: hostScope)

            do {
                switch mode {
                case .commandAndAction:
                    try await self.runCommandOrActionQuery(
                        query: trimmedDraft, profile: profile, memNotes: memNotes, recent: recent,
                        boundTarget: boundTarget, model: model, ownerWindow: ownerWindow
                    )
                case .explain:
                    let targetText = try await self.resolveTerminalTargetText(
                        explicitDraft: trimmedDraft, attachment: attachment, preferFailedBlock: true
                    )
                    let prompt = AirTTYCopilotPacket.render(
                        task: .explain, host: profile, text: targetText, memory: memNotes, recent: recent
                    )
                    let res = try await self.inferenceService.complete(.init(task: .explain, prompt: prompt))
                    try Task.checkCancellation()
                    guard self.preferences.isEnabled else { return }
                    guard let parsed = AirTTYCopilotGuards.parseExplainResponse(res.content) else {
                        self.barErrorMessage = "未能从该输出中识别出明确报错原因。"
                        return
                    }
                    var totalMs = res.latencyMilliseconds
                    var fixRisk: AirTTYCopilotRiskAssessment?
                    if let fix = parsed.fixCommand {
                        let assessed = try await self.evaluateCommandRisk(
                            command: fix, profile: profile, memNotes: memNotes, recent: recent
                        )
                        fixRisk = assessed.assessment
                        totalMs += assessed.latencyMs
                    }
                    try Task.checkCancellation()
                    guard self.preferences.isEnabled else { return }
                    self.barResult = .explanation(
                        explanation: parsed, risk: fixRisk, target: boundTarget, latencyMs: totalMs
                    )

                case .translate:
                    let targetText = try await self.resolveTerminalTargetText(
                        explicitDraft: trimmedDraft, attachment: attachment, preferFailedBlock: false
                    )
                    let dir = self.translateDirection
                    if AirTTYCopilotGuards.shouldSkipTranslate(text: targetText, direction: dir).skip {
                        self.barErrorMessage = dir == "en2zh"
                            ? "当前文本已是中文或纯代码/路径，无需英译中（可切换为中译英）。"
                            : "当前文本已是英文或纯代码/路径，无需中译英。"
                        return
                    }
                    let prompt = AirTTYCopilotPacket.render(
                        task: .translate, host: profile, text: targetText, memory: memNotes, recent: recent, meta: ["dir": dir]
                    )
                    let res = try await self.inferenceService.complete(.init(task: .translate, prompt: prompt))
                    try Task.checkCancellation()
                    guard self.preferences.isEnabled else { return }
                    let body = res.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if body.isEmpty || body == AirTTYCopilotPacket.noneToken {
                        self.barErrorMessage = "该段输出无需翻译。"
                        return
                    }
                    self.barResult = .textOutput(
                        title: dir == "en2zh" ? "英译中（代码块与路径原样保留）" : "中译英（代码块与路径原样保留）",
                        body: body,
                        latencyMs: res.latencyMilliseconds
                    )

                case .summarize:
                    let targetText = try await self.resolveTerminalTargetText(
                        explicitDraft: trimmedDraft, attachment: attachment, preferFailedBlock: false
                    )
                    let prompt = AirTTYCopilotPacket.render(
                        task: .summarize, host: profile, text: targetText, memory: memNotes, recent: recent
                    )
                    let res = try await self.inferenceService.complete(.init(task: .summarize, prompt: prompt))
                    try Task.checkCancellation()
                    guard self.preferences.isEnabled else { return }
                    let body = res.content.trimmingCharacters(in: .whitespacesAndNewlines)
                    if body.isEmpty || body == AirTTYCopilotPacket.noneToken {
                        self.barErrorMessage = "当前输出过短，无需摘要。"
                        return
                    }
                    self.barResult = .textOutput(
                        title: "关键输出摘要", body: body, latencyMs: res.latencyMilliseconds
                    )
                }
                await self.refreshRuntimeStatus()
            } catch is CancellationError {
                return
            } catch {
                self.barErrorMessage = error.localizedDescription
            }
        }
    }

    // MARK: - Unified Target-Bound Single-Pane Delivery Gate

    func deliverBarCommand(
        _ command: String,
        risk: AirTTYCopilotRiskAssessment,
        execute: Bool,
        boundTarget: MacCopilotBoundTarget?,
        activeAttachment: MacCopilotPaneAttachment?,
        model: AppModel
    ) {
        barErrorMessage = nil
        guard preferences.isEnabled else {
            barErrorMessage = "灵魂副驾当前已关闭，已取消命令发送。"
            return
        }
        if execute && !risk.allowsAutoExecution {
            barErrorMessage = risk.isConfirmed
                ? "高风险命令已强制禁用自动回车执行，请点按「填入终端」核对参数后在终端手动按回车。"
                : "当前命令的风险等级未能完全确认，已禁用自动回车执行，请使用「填入终端」核对后手动执行。"
            return
        }
        guard let target = boundTarget, let writeTarget = target.writeTarget else {
            barErrorMessage = "生成时目标终端不可写入（处于密码输入、全屏程序或未连接状态），请复制命令手动粘贴。"
            return
        }
        if let activeAttachment, activeAttachment.paneID != target.paneID {
            barErrorMessage = "当前终端已从「\(target.hostDisplayName)」切换到其他窗格，已阻止跨会话执行。"
            return
        }
        guard let resolved = model.copilotAttachment(forPaneID: target.paneID),
              resolved.canAcceptInput(),
              let core = resolved.core(),
              core.instanceID == target.sessionID,
              writeTarget.sessionID == core.id else {
            barErrorMessage = "目标终端会话已断开或发生重连变更，请重新生成命令。"
            return
        }
        // Verify exact canonical command representation (never strip/mutate internal scalars after risk analysis!).
        guard let singleLine = AirTTYCopilotGuards.canonicalSingleLineCommand(command) else {
            barErrorMessage = "命令包含非法控制字符或为空，已拒绝写入终端。"
            return
        }

        deliveryTask?.cancel()
        deliveryTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.preferences.isEnabled else { return }
            let liveScreen = await core.activeScreenSnapshot()
            guard !Task.isCancelled, self.preferences.isEnabled else { return }
            guard !liveScreen.isAlternateScreen, !liveScreen.isPasswordPrompt else {
                self.barErrorMessage = "目标终端当前处于密码输入或全屏交互程序状态，已拒绝写入。"
                return
            }
            if execute {
                // Require complete OSC 133 `133;B` semantic boundary proof that the full multi-row edit buffer is empty.
                guard liveScreen.isProvenEmptyShellPrompt else {
                    let detail = liveScreen.fullPromptCommandInput
                    if !detail.isEmpty || !liveScreen.rawCursorSuffix.isEmpty {
                        self.barErrorMessage = "当前终端编辑行已有未提交内容（\(detail.isEmpty ? liveScreen.rawCursorSuffix : detail)），为防止拼接执行非预期命令，请先清空输入行或使用「填入终端」。"
                    } else {
                        self.barErrorMessage = "未能确认目标终端处于空闲空提示符状态，请使用「填入终端」核对后手动按回车。"
                    }
                    return
                }
            } else {
                guard liveScreen.rawCursorSuffix.isEmpty,
                      !liveScreen.hasNonEmptyLinesBelowCursor,
                      (liveScreen.fullPromptCommandInput.isEmpty || liveScreen.fullPromptCommandInput == target.capturedFullPromptInput) else {
                    self.barErrorMessage = "终端编辑行已有未提交内容或光标不在行尾，请先清空输入行或复制粘贴。"
                    return
                }
            }
            let delivered = await self.deliverVerifiedFullCommand(
                singleLine,
                appendCarriageReturn: execute,
                hostScope: target.hostScope,
                liveScreen: liveScreen,
                core: core,
                writeTarget: writeTarget
            )
            guard delivered else {
                if !Task.isCancelled, self.preferences.isEnabled {
                    self.barErrorMessage = "终端会话代数已更新，命令未写入，请重新生成。"
                }
                return
            }
            resolved.focusTerminalFirstResponder()
            self.clearBarOutput()
            self.barDraft = ""
        }
    }

    private func captureBoundTarget(from attachment: MacCopilotPaneAttachment?) async -> MacCopilotBoundTarget? {
        guard let attachment, let core = attachment.core() else { return nil }
        let screen = await core.activeScreenSnapshot()
        let safeWriteTarget: TerminalWriteTarget? = (screen.isAlternateScreen || screen.isPasswordPrompt)
            ? nil
            : attachment.writeTarget()
        return MacCopilotBoundTarget(
            tabID: attachment.tabID,
            paneID: attachment.paneID,
            sessionID: core.instanceID,
            remoteServerID: attachment.remoteServerID,
            writeTarget: safeWriteTarget,
            hostScope: attachment.hostScope,
            hostDisplayName: attachment.hostDisplayName,
            workingDirectory: attachment.workingDirectory,
            capturedFullPromptInput: screen.fullPromptCommandInput,
            capturedPromptProvenEmpty: screen.isProvenEmptyShellPrompt
        )
    }

    private func runCommandOrActionQuery(
        query: String,
        profile: AirTTYCopilotHostProfile,
        memNotes: [String],
        recent: [AirTTYCopilotRecentBlock],
        boundTarget: MacCopilotBoundTarget?,
        model: AppModel,
        ownerWindow: WorkbenchWindowController?
    ) async throws {
        let schemas = availableActionSchemas(boundTarget: boundTarget, model: model)
        if Self.looksLikeSoftwareActionIntent(query), !schemas.isEmpty {
            let actionPrompt = AirTTYCopilotPacket.render(
                task: .action, host: profile, text: query, memory: memNotes, recent: recent, actions: schemas
            )
            let actionRes = try await inferenceService.complete(.init(task: .action, prompt: actionPrompt))
            try Task.checkCancellation()
            guard preferences.isEnabled else { return }
            if let call = AirTTYCopilotGuards.parseActionResponse(actionRes.content, allowedSchemas: schemas) {
                let desc = describeActionCall(call, schemas: schemas, boundTarget: boundTarget)
                barResult = .appAction(call: call, summary: desc, target: boundTarget, latencyMs: actionRes.latencyMilliseconds)
                return
            }
        }
        _ = ownerWindow

        let nlPrompt = AirTTYCopilotPacket.render(
            task: .nl2cmd, host: profile, text: query, memory: memNotes, recent: recent
        )
        let nlRes = try await inferenceService.complete(.init(task: .nl2cmd, prompt: nlPrompt))
        try Task.checkCancellation()
        guard preferences.isEnabled else { return }
        guard let cmd = AirTTYCopilotGuards.parseNL2CmdResponse(nlRes.content) else {
            barErrorMessage = "当前主机环境缺少对应工具或该请求超出终端命令范围（模型已安全拒答）。"
            return
        }

        let assessed = try await evaluateCommandRisk(command: cmd, profile: profile, memNotes: memNotes, recent: recent)
        try Task.checkCancellation()
        guard preferences.isEnabled else { return }
        barResult = .shellCommand(
            command: cmd, risk: assessed.assessment, target: boundTarget,
            latencyMs: nlRes.latencyMilliseconds + assessed.latencyMs
        )
    }

    func evaluateCommandRisk(
        command: String,
        profile: AirTTYCopilotHostProfile,
        memNotes: [String],
        recent: [AirTTYCopilotRecentBlock]
    ) async throws -> (assessment: AirTTYCopilotRiskAssessment, latencyMs: Double) {
        let floor = AirTTYCopilotGuards.deterministicRiskFloor(command: command, host: profile)
        if AirTTYCopilotGuards.isStrictlyReadonlyCommand(command) && floor == nil {
            return (AirTTYCopilotGuards.parseRiskResponse(nil, command: command, host: profile), 0)
        }
        let riskPrompt = AirTTYCopilotPacket.render(
            task: .risk, host: profile, text: command, memory: memNotes, recent: recent
        )
        do {
            let riskRes = try await inferenceService.complete(.init(task: .risk, prompt: riskPrompt))
            return (
                AirTTYCopilotGuards.parseRiskResponse(riskRes.content, command: command, host: profile),
                riskRes.latencyMilliseconds
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let conservativeLevel = max(floor?.level ?? .high, .high)
            let reason = floor?.reason ?? "风险评估服务不可用（\(error.localizedDescription)），已按保守高风险禁用自动执行"
            return (
                AirTTYCopilotRiskAssessment(
                    level: conservativeLevel,
                    reason: reason,
                    scope: profile.cwd,
                    floorRuleTag: floor?.tag,
                    isConfirmed: floor != nil
                ),
                0
            )
        }
    }

    private func resolveTerminalTargetText(
        explicitDraft: String,
        attachment: MacCopilotPaneAttachment?,
        preferFailedBlock: Bool
    ) async throws -> String {
        if !explicitDraft.isEmpty { return explicitDraft }
        guard let core = attachment?.core() else {
            throw AirTTYCopilotInferenceError.requestFailed("当前没有活动的终端画面可供读取，请直接输入文本。")
        }
        let screen = await core.activeScreenSnapshot()
        if screen.isPasswordPrompt {
            throw AirTTYCopilotInferenceError.requestFailed("当前终端正在等待密码或验证码输入，灵魂副驾已自动静默以保护凭据安全。")
        }
        if screen.isAlternateScreen {
            throw AirTTYCopilotInferenceError.requestFailed("当前处于全屏交互程序（TUI），灵魂副驾已自动静默；请退出全屏程序或直接在输入框粘贴文本。")
        }
        if let selected = await core.currentSelectedText()?.trimmingCharacters(in: .whitespacesAndNewlines), !selected.isEmpty {
            return String(AirTTYCopilotSanitizer.sanitizeText(selected).suffix(2_400))
        }
        let snapshot = await core.semanticSnapshot()
        let targetBlock: SemanticCommandBlock? = if preferFailedBlock {
            snapshot.blocks.last(where: { $0.phase == .finished && ($0.exitCode ?? 0) != 0 })
                ?? snapshot.blocks.last(where: { $0.phase == .finished })
        } else {
            snapshot.blocks.last(where: { $0.phase == .finished })
                ?? snapshot.blocks.last(where: { $0.phase == .running })
        }
        if let block = targetBlock {
            let output: String
            do {
                output = try await core.commandOutput(blockID: block.id, revision: snapshot.revision, includeCommand: true)
            } catch {
                // Never silently substitute unrelated `visibleLines` when the targeted semantic block failed to read.
                throw AirTTYCopilotInferenceError.requestFailed("最近命令块输出已滚出缓冲区或终端状态已刷新（\(error.localizedDescription)），请框选终端文字或直接粘贴到输入框。")
            }
            let cleaned = AirTTYCopilotSanitizer.sanitizeText(output).trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty {
                return String(cleaned.suffix(2_400))
            }
            throw AirTTYCopilotInferenceError.requestFailed("最近一条命令没有产生可读取的输出文本，请框选目标内容或直接在输入框填写。")
        }

        // Only shells without any OSC 133 semantic blocks (`snapshot.blocks.isEmpty`) read visible viewport lines.
        let fallback = screen.visibleLines.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.suffix(24).joined(separator: "\n")
        if !fallback.isEmpty { return AirTTYCopilotSanitizer.sanitizeText(fallback) }
        throw AirTTYCopilotInferenceError.requestFailed("当前终端暂无可读取的输出内容，请在输入框中填写文本。")
    }
}
