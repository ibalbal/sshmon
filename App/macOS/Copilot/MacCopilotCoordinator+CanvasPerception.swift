import AppKit
import Foundation
import SSHMonCore
import SSHMonSSHMac

/// Real-time single-mouth canvas perception (`complete` + `risk` + `explain`) with unified
/// `anchor.matchesLiveScreen(_:)` invalidation, MAS deterministic candidate fallback, and transparent block reading.
extension MacCopilotCoordinator {
    func activeCue(for paneID: TerminalPaneID) -> AirTTYCopilotCanvasCue? {
        guard preferences.isEnabled else { return nil }
        return canvasCueByPane[paneID]
    }

    func evictCueImmediately(for paneID: TerminalPaneID) {
        perceptionTasksByPane[paneID]?.cancel()
        perceptionTasksByPane[paneID] = nil
        diagnosisTasksByPane[paneID]?.cancel()
        diagnosisTasksByPane[paneID] = nil
        canvasDeliveryTasksByPane[paneID]?.cancel()
        canvasDeliveryTasksByPane[paneID] = nil
        canvasCueByPane[paneID] = nil
    }

    /// Re-verifies any displayed cue against the atomic `TerminalActiveScreenSnapshot`
    /// (`anchor.matchesLiveScreen(live)` checks session, password/TUI silence, cursor-at-end, and latest `blockID`).
    func reconcileActiveCueWithLiveOutput(for attachment: MacCopilotPaneAttachment) {
        let paneID = attachment.paneID
        guard let active = canvasCueByPane[paneID] else { return }
        guard preferences.isEnabled, let core = attachment.core() else {
            evictCueImmediately(for: paneID)
            return
        }
        if core.state.modes.alternateScreen {
            evictCueImmediately(for: paneID)
            return
        }
        outputReconcileTasksByPane[paneID]?.cancel()
        let expectedAnchor = active.anchor
        outputReconcileTasksByPane[paneID] = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            let live = await core.activeScreenSnapshot()
            guard !Task.isCancelled,
                  let current = self.canvasCueByPane[paneID],
                  current.anchor == expectedAnchor else {
                return
            }
            if !self.preferences.isEnabled || !expectedAnchor.matchesLiveScreen(live) {
                self.canvasCueByPane[paneID] = nil
                if case .failedCommand = current {
                    self.diagnosisTasksByPane[paneID]?.cancel()
                    self.diagnosisTasksByPane[paneID] = nil
                }
            }
        }
    }

    func acceptCanvasCompletion(for attachment: MacCopilotPaneAttachment) {
        guard preferences.isEnabled,
              case .completion(let anchor, let fullCommand, let suffix, _) = canvasCueByPane[attachment.paneID] else {
            return
        }
        canvasCueByPane[attachment.paneID] = nil
        guard let core = attachment.core(), let writeTarget = attachment.writeTarget() else { return }
        guard let singleLineSuffix = AirTTYCopilotGuards.validateSingleLineFragment(suffix) else { return }

        canvasDeliveryTasksByPane[attachment.paneID]?.cancel()
        canvasDeliveryTasksByPane[attachment.paneID] = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.preferences.isEnabled else { return }
            let live = await core.activeScreenSnapshot()
            guard !Task.isCancelled,
                  self.preferences.isEnabled,
                  anchor.matchesLiveScreen(live),
                  attachment.canAcceptInput() else {
                return
            }
            let outcome = await core.deliver(.text(singleLineSuffix), to: writeTarget)
            guard !Task.isCancelled, self.preferences.isEnabled, case .written = outcome else { return }
            attachment.focusTerminalFirstResponder()
            // Suffix-only completion builds on a screen-rendered prefix (`screen.fullPromptCommandInput`), which
            // cannot prove UTF-8 identity with ZLE/Readline's raw edit buffer (e.g. `cat 'a\tb` rendered as spaces).
            // Never promote screen prefixes to lossless replay or pre-record habits before `133;D;0` execution!
            self.memoryStore.clearDismissedPrefix(hostScope: attachment.hostScope, prefix: anchor.promptInput)
        }
    }

    func acceptFailedCommandFix(for attachment: MacCopilotPaneAttachment) {
        guard preferences.isEnabled,
              case .failedCommand(let anchor, _, _, let explanation, let isDiagnosing) = canvasCueByPane[attachment.paneID],
              !isDiagnosing,
              let fix = explanation?.fixCommand else {
            return
        }
        canvasCueByPane[attachment.paneID] = nil
        guard let singleLineFix = AirTTYCopilotGuards.canonicalSingleLineCommand(fix),
              let core = attachment.core(),
              let writeTarget = attachment.writeTarget() else {
            return
        }

        canvasDeliveryTasksByPane[attachment.paneID]?.cancel()
        canvasDeliveryTasksByPane[attachment.paneID] = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.preferences.isEnabled else { return }
            let live = await core.activeScreenSnapshot()
            guard !Task.isCancelled,
                  self.preferences.isEnabled,
                  anchor.matchesLiveScreen(live),
                  attachment.canAcceptInput() else {
                return
            }
            let delivered = await self.deliverVerifiedFullCommand(
                singleLineFix,
                appendCarriageReturn: false,
                hostScope: attachment.hostScope,
                liveScreen: live,
                core: core,
                writeTarget: writeTarget
            )
            guard delivered else { return }
            attachment.focusTerminalFirstResponder()
        }
    }

    func dismissCanvasCue(for attachment: MacCopilotPaneAttachment) {
        if preferences.isEnabled, case .completion(let anchor, _, _, _) = canvasCueByPane[attachment.paneID] {
            memoryStore.recordDismissedPrefix(hostScope: attachment.hostScope, prefix: anchor.promptInput)
        }
        evictCueImmediately(for: attachment.paneID)
    }

    func scheduleInputPerception(for attachment: MacCopilotPaneAttachment) {
        let paneID = attachment.paneID
        perceptionTasksByPane[paneID]?.cancel()

        if let existing = canvasCueByPane[paneID] {
            switch existing {
            case .completion, .riskWarning:
                canvasCueByPane[paneID] = nil
            case .failedCommand:
                reconcileActiveCueWithLiveOutput(for: attachment)
            }
        }
        guard preferences.isEnabled,
              (preferences.inlineCompletionEnabled || preferences.riskPreviewEnabled),
              let core = attachment.core(),
              attachment.canAcceptInput(),
              !core.state.modes.alternateScreen else {
            return
        }

        perceptionTasksByPane[paneID] = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(180))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            let screen = await core.activeScreenSnapshot()
            guard !Task.isCancelled else { return }

            if screen.isAlternateScreen || screen.isPasswordPrompt || !self.preferences.isEnabled {
                self.evictCueImmediately(for: paneID)
                return
            }

            let fullTyped = screen.fullPromptCommandInput
            if fullTyped.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                if let existing = self.canvasCueByPane[paneID],
                   case .failedCommand(let diagAnchor, _, _, _, _) = existing,
                   diagAnchor.matchesLiveScreen(screen) {
                    return
                }
                self.canvasCueByPane[paneID] = nil
                return
            }

            // Any non-empty edit line immediately retires previous failed-command cards.
            self.diagnosisTasksByPane[paneID]?.cancel()
            self.diagnosisTasksByPane[paneID] = nil
            if let existing = self.canvasCueByPane[paneID], !existing.anchor.matchesLiveScreen(screen) {
                self.canvasCueByPane[paneID] = nil
            }

            let history = self.memoryStore.commandHistory(forHostScope: attachment.hostScope)
            let profile = attachment.buildHostProfile(history)
            let anchor = AirTTYCopilotAnchor(
                sessionID: screen.sessionID,
                semanticRevision: screen.semanticRevision,
                promptInput: fullTyped
            )

            // Priority 1: Deterministic <1ms high/critical risk pre-submit warning across the FULL edit line.
            if self.preferences.riskPreviewEnabled,
               let floor = AirTTYCopilotGuards.deterministicRiskFloor(command: fullTyped, host: profile) {
                let risk = AirTTYCopilotRiskAssessment(
                    level: floor.level, reason: floor.reason, scope: profile.cwd, floorRuleTag: floor.tag
                )
                self.canvasCueByPane[paneID] = .riskWarning(anchor: anchor, command: fullTyped, assessment: risk)
                return
            }

            // Priority 2: Suffix completion ONLY when cursor is at the very end of the prompt edit line.
            guard screen.isCursorAtEndOfPromptLine,
                  self.preferences.inlineCompletionEnabled,
                  !self.memoryStore.isPrefixDismissed(hostScope: attachment.hostScope, prefix: fullTyped),
                  !AirTTYCopilotGuards.clientShouldSkipComplete(text: fullTyped, host: profile).skip else {
                return
            }

            let memNotes = self.memoryStore.memoryNotes(forHostScope: attachment.hostScope, cwd: profile.cwd)
            let recent = self.memoryStore.recentBlocks(forHostScope: attachment.hostScope)

            let liveInventory = await self.inferenceService.inventory()
            self.inventory = liveInventory
            let predictedLine: String?
            if liveInventory.availability.isReady {
                let prompt = AirTTYCopilotPacket.render(
                    task: .complete, host: profile, text: fullTyped, memory: memNotes, recent: recent
                )
                do {
                    let res = try await self.inferenceService.complete(.init(task: .complete, prompt: prompt))
                    predictedLine = res.content
                } catch is CancellationError {
                    return
                } catch {
                    self.tierStates = await self.inferenceService.tierStates()
                    predictedLine = AirTTYCopilotPacket.deterministicBestCompletion(
                        host: profile, text: fullTyped, memory: memNotes, recent: recent
                    )
                }
            } else {
                // App Store MAS sandbox & offline Direct mode: <1ms deterministic local candidate completion.
                predictedLine = AirTTYCopilotPacket.deterministicBestCompletion(
                    host: profile, text: fullTyped, memory: memNotes, recent: recent
                )
            }
            guard !Task.isCancelled, let rawPrediction = predictedLine else { return }

            let verifyScreen = await core.activeScreenSnapshot()
            guard !Task.isCancelled,
                  self.preferences.isEnabled,
                  anchor.matchesLiveScreen(verifyScreen),
                  let suffix = AirTTYCopilotGuards.extractCompleteSuffix(prefix: fullTyped, prediction: rawPrediction) else {
                return
            }
            let fullCmd = fullTyped + suffix
            let predictedRisk: AirTTYCopilotRiskAssessment? = AirTTYCopilotGuards.deterministicRiskFloor(command: fullCmd, host: profile).map {
                AirTTYCopilotRiskAssessment(level: $0.level, reason: $0.reason, scope: profile.cwd, floorRuleTag: $0.tag)
            }
            self.canvasCueByPane[paneID] = .completion(
                anchor: anchor, fullCommand: fullCmd, ghostSuffix: suffix, risk: predictedRisk
            )
        }
    }

    @discardableResult
    func handleCommandFinished(
        _ completion: TerminalCommandCompletion,
        for attachment: MacCopilotPaneAttachment
    ) -> Task<Void, Never>? {
        let paneID = attachment.paneID
        guard let core = attachment.core(),
              core.instanceID == completion.coreInstanceID,
              core.isReadableSession else {
            memoryStore.discardPendingLosslessCommands(
                hostScope: attachment.hostScope, sessionID: completion.coreInstanceID
            )
            return nil
        }
        guard preferences.isEnabled,
              completion.emissionSequence > minimumAcceptedCompletionSequence else {
            memoryStore.discardPendingLosslessCommand(
                hostScope: attachment.hostScope, sessionID: completion.coreInstanceID, blockID: completion.blockID
            )
            return nil
        }

        // Diagnostic UI cards belong solely to the latest finished block of the active Core:
        // cancel & retire older `.failedCommand` cues while keeping ordered per-pane FIFO ingestion un-cancelled.
        diagnosisTasksByPane[paneID]?.cancel()
        diagnosisTasksByPane[paneID] = nil
        if case .failedCommand = canvasCueByPane[paneID] {
            canvasCueByPane[paneID] = nil
        }

        let expectedInstanceID = completion.coreInstanceID
        let capturedEpoch = memoryIngestionEpoch
        let previousIngestion = completionIngestionTailByPane[paneID]
        let nextToken = (completionIngestionTokensByPane[paneID] ?? 0) &+ 1
        completionIngestionTokensByPane[paneID] = nextToken

        final class IngestedContextBox: @unchecked Sendable {
            var context: TerminalCompletedBlockContext?
            var trimmedDisplayCommand: String = ""
        }
        let box = IngestedContextBox()

        let ingestionTask = Task { @MainActor [weak self] in
            defer {
                if let self,
                   self.memoryIngestionEpoch == capturedEpoch,
                   self.completionIngestionTokensByPane[paneID] == nextToken {
                    self.completionIngestionTailByPane[paneID] = nil
                }
            }
            await previousIngestion?.value
            guard let self,
                  !Task.isCancelled,
                  self.preferences.isEnabled,
                  self.memoryIngestionEpoch == capturedEpoch,
                  completion.emissionSequence > self.minimumAcceptedCompletionSequence else {
                self?.memoryStore.discardPendingLosslessCommand(
                    hostScope: attachment.hostScope, sessionID: expectedInstanceID, blockID: completion.blockID
                )
                return
            }
            guard attachment.core() === core,
                  core.instanceID == expectedInstanceID,
                  core.isReadableSession else {
                self.memoryStore.discardPendingLosslessCommands(
                    hostScope: attachment.hostScope, sessionID: expectedInstanceID
                )
                return
            }
            let maybeCtx = await core.completedBlockContext(blockID: completion.blockID)
            guard !Task.isCancelled,
                  self.preferences.isEnabled,
                  self.memoryIngestionEpoch == capturedEpoch,
                  completion.emissionSequence > self.minimumAcceptedCompletionSequence else {
                self.memoryStore.discardPendingLosslessCommand(
                    hostScope: attachment.hostScope, sessionID: expectedInstanceID, blockID: completion.blockID
                )
                return
            }
            guard attachment.core() === core,
                  core.instanceID == expectedInstanceID,
                  core.isReadableSession,
                  let ctx = maybeCtx else {
                self.memoryStore.discardPendingLosslessCommands(
                    hostScope: attachment.hostScope, sessionID: expectedInstanceID
                )
                return
            }
            guard !ctx.isPasswordPrompt else {
                self.memoryStore.discardPendingLosslessCommand(
                    hostScope: attachment.hostScope, sessionID: expectedInstanceID, blockID: completion.blockID
                )
                return
            }
            let rawCmdText = ctx.blockCommandText ?? completion.command ?? ""
            let trimmedDisplayCmd = rawCmdText.trimmingCharacters(in: .whitespacesAndNewlines)
            box.context = ctx
            box.trimmedDisplayCommand = trimmedDisplayCmd
            if !trimmedDisplayCmd.isEmpty {
                self.memoryStore.recordCompletedBlock(
                    hostScope: attachment.hostScope,
                    sessionID: expectedInstanceID,
                    cwd: attachment.workingDirectory,
                    block: AirTTYCopilotRecentBlock(
                        blockID: completion.blockID,
                        command: rawCmdText,
                        exitCode: completion.exitCode,
                        output: ctx.output ?? ""
                    ),
                    provenance: .terminalScreenSnapshot,
                    observedEditGeneration: completion.frozenEditGeneration
                )
                self.syncMemoryMetrics()
            }
        }
        completionIngestionTailByPane[paneID] = ingestionTask

        guard preferences.autoErrorDiagnosisEnabled,
              !core.state.modes.alternateScreen,
              let exitCode = completion.exitCode, exitCode != 0, exitCode != 130 else {
            return ingestionTask
        }

        diagnosisTasksByPane[paneID] = Task { @MainActor [weak self] in
            await ingestionTask.value
            guard let self,
                  !Task.isCancelled,
                  self.preferences.isEnabled,
                  self.preferences.autoErrorDiagnosisEnabled,
                  self.memoryIngestionEpoch == capturedEpoch,
                  completion.emissionSequence > self.minimumAcceptedCompletionSequence,
                  attachment.core() === core,
                  core.instanceID == expectedInstanceID,
                  core.isReadableSession,
                  let ctx = box.context,
                  !ctx.isAlternateScreen,
                  !ctx.isPasswordPrompt,
                  let rawOutput = ctx.output else {
                return
            }

            let liveInventory = await self.inferenceService.inventory()
            self.inventory = liveInventory
            guard !Task.isCancelled,
                  self.preferences.isEnabled,
                  self.preferences.autoErrorDiagnosisEnabled,
                  liveInventory.availability.isReady else {
                return
            }

            let postReadScreen = await core.activeScreenSnapshot()
            let anchor = AirTTYCopilotAnchor(
                sessionID: postReadScreen.sessionID,
                semanticRevision: ctx.semanticRevision,
                promptInput: "",
                blockID: completion.blockID
            )
            guard !Task.isCancelled, anchor.matchesLiveScreen(postReadScreen) else { return }

            let displayCmd = box.trimmedDisplayCommand.isEmpty ? "上一条命令" : box.trimmedDisplayCommand
            self.canvasCueByPane[paneID] = .failedCommand(
                anchor: anchor, command: displayCmd, exitCode: Int(exitCode), explanation: nil, isDiagnosing: true
            )

            let history = self.memoryStore.commandHistory(forHostScope: attachment.hostScope)
            let profile = attachment.buildHostProfile(history)
            let memNotes = self.memoryStore.memoryNotes(forHostScope: attachment.hostScope, cwd: profile.cwd)
            let recent = self.memoryStore.recentBlocks(forHostScope: attachment.hostScope)
            let errorExcerpt = AirTTYCopilotSanitizer.sanitizeLines(rawOutput, maxLines: 14, maxChars: 200).joined(separator: "\n")
            let explainInput = errorExcerpt.isEmpty ? "$ \(displayCmd) (exit \(exitCode))" : "$ \(displayCmd) → \(exitCode)\n\(errorExcerpt)"
            let prompt = AirTTYCopilotPacket.render(task: .explain, host: profile, text: explainInput, memory: memNotes, recent: recent)

            let parsed: AirTTYCopilotExplanation?
            do {
                let res = try await self.inferenceService.complete(.init(task: .explain, prompt: prompt))
                parsed = AirTTYCopilotGuards.parseExplainResponse(res.content)
            } catch is CancellationError {
                return
            } catch {
                self.tierStates = await self.inferenceService.tierStates()
                parsed = nil
            }
            guard !Task.isCancelled else { return }

            let verifyScreen = await core.activeScreenSnapshot()
            guard !Task.isCancelled,
                  self.preferences.isEnabled,
                  self.preferences.autoErrorDiagnosisEnabled,
                  anchor.matchesLiveScreen(verifyScreen),
                  case .failedCommand(let currentAnchor, _, _, _, _) = self.canvasCueByPane[paneID],
                  currentAnchor == anchor else {
                if case .failedCommand(let currentAnchor, _, _, _, _) = self.canvasCueByPane[paneID], currentAnchor == anchor {
                    self.canvasCueByPane[paneID] = nil
                }
                return
            }

            if let parsed {
                self.canvasCueByPane[paneID] = .failedCommand(
                    anchor: anchor, command: displayCmd, exitCode: Int(exitCode), explanation: parsed, isDiagnosing: false
                )
            } else {
                self.canvasCueByPane[paneID] = nil
            }
        }
        return ingestionTask
    }
}
