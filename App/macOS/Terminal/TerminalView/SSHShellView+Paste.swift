import Foundation
import SSHMonCore
import SwiftTerm

extension SSHShellView {
    // MARK: - Unified Paste Entry Points, Atomic Broadcast Capture & OSC 52 Clipboard Policy

    static let maxOSC52ClipboardBytes = 1_048_576

    nonisolated static func sanitizePastedText(_ raw: String, bracketedMode: Bool = true) -> String {
        _ = bracketedMode
        return MacTerminalPastePipeline.sanitize(raw)
    }

    func handlePasteText(_ rawText: String) {
        enqueuePaste(rawText, mode: .interactive)
    }

    func enqueuePaste(_ rawText: String, mode: MacTerminalPasteMode) {
        guard let prepared = preparePaste(rawText, mode: mode) else { return }
        guard case .ready(let sanitized, let target, let requireBracketed) = prepared.resolution else { return }
        _ = dispatchPreparedPaste(
            sanitized: sanitized,
            primaryTarget: target,
            primaryDriver: prepared.driver,
            siblingTargets: prepared.siblingTargets,
            skippedSiblings: prepared.skippedSiblings,
            requireBracketedForMultiline: requireBracketed
        )
    }

    @discardableResult
    func submitPaste(_ rawText: String, mode: MacTerminalPasteMode) async -> MacTerminalPasteOutcome {
        guard let prepared = preparePaste(rawText, mode: mode) else {
            return .delivered(.rejected(.closed))
        }
        switch prepared.resolution {
        case .rejected(let reason):
            return .delivered(.rejected(reason))
        case .confirmationRequired(let pending):
            return .confirmationRequired(pending)
        case .ready(let sanitized, let target, let requireBracketed):
            let dispatched = dispatchPreparedPaste(
                sanitized: sanitized,
                primaryTarget: target,
                primaryDriver: prepared.driver,
                siblingTargets: prepared.siblingTargets,
                skippedSiblings: prepared.skippedSiblings,
                requireBracketedForMultiline: requireBracketed
            )
            let result = await dispatched.primary.value
            for siblingTask in dispatched.siblings {
                _ = await siblingTask.value
            }
            return .delivered(result)
        }
    }

    @discardableResult
    func confirmPendingMultilinePaste(_ pending: PendingTerminalPaste) async -> TerminalDeliveryResult {
        let outcome = await submitPaste(pending.text, mode: .confirmPending(pending))
        switch outcome {
        case .delivered(let result):
            return result
        case .confirmationRequired:
            return .rejected(.notSent)
        }
    }

    func captureBroadcastSiblingShells() -> [SSHShellView] {
        guard let candidates = broadcastTargetsProvider?(), !candidates.isEmpty else {
            return []
        }
        var seen: Set<ObjectIdentifier> = [ObjectIdentifier(self)]
        var siblings: [SSHShellView] = []
        siblings.reserveCapacity(candidates.count)
        for shell in candidates {
            let id = ObjectIdentifier(shell)
            guard seen.insert(id).inserted else { continue }
            siblings.append(shell)
        }
        return siblings
    }

    private func captureBroadcastPasteParticipants() -> (
        deliverable: [CapturedBroadcastPasteTarget],
        skipped: [SSHShellView]
    ) {
        var deliverable: [CapturedBroadcastPasteTarget] = []
        var skipped: [SSHShellView] = []
        for sibling in captureBroadcastSiblingShells() {
            if sibling.acceptsShellInput,
               let siblingDriver = sibling.driver,
               let siblingTarget = siblingDriver.writeTarget {
                deliverable.append(CapturedBroadcastPasteTarget(
                    shell: sibling,
                    driver: siblingDriver,
                    target: siblingTarget
                ))
            } else {
                skipped.append(sibling)
            }
        }
        return (deliverable, skipped)
    }

    private func resolveConfirmedBroadcastPasteParticipants(
        _ boundTargets: [TerminalWriteTarget]
    ) -> (
        deliverable: [CapturedBroadcastPasteTarget],
        skipped: [SSHShellView]
    ) {
        let activeSiblings = captureBroadcastSiblingShells()
        guard !activeSiblings.isEmpty else { return ([], []) }
        var bySessionID: [UUID: (shell: SSHShellView, driver: any MacTerminalSessionDriver)] = [:]
        for sibling in activeSiblings {
            guard let siblingDriver = sibling.driver else { continue }
            bySessionID[siblingDriver.id] = (sibling, siblingDriver)
        }
        var deliverable: [CapturedBroadcastPasteTarget] = []
        var matchedShellIDs: Set<ObjectIdentifier> = []
        for boundTarget in boundTargets {
            guard let match = bySessionID[boundTarget.sessionID] else { continue }
            matchedShellIDs.insert(ObjectIdentifier(match.shell))
            deliverable.append(CapturedBroadcastPasteTarget(
                shell: match.shell,
                driver: match.driver,
                target: boundTarget
            ))
        }
        let skipped = activeSiblings.filter { !matchedShellIDs.contains(ObjectIdentifier($0)) }
        return (deliverable, skipped)
    }

    private func preparePaste(
        _ rawText: String,
        mode: MacTerminalPasteMode
    ) -> (
        resolution: MacTerminalPasteResolution,
        driver: any MacTerminalSessionDriver,
        siblingTargets: [CapturedBroadcastPasteTarget],
        skippedSiblings: [SSHShellView]
    )? {
        guard let driver else {
            reportPasteFailure(.rejected(.closed))
            return nil
        }

        let explicitTarget: TerminalWriteTarget?
        let confirmation: MacTerminalPasteConfirmation
        let siblingTargets: [CapturedBroadcastPasteTarget]
        let skippedSiblings: [SSHShellView]
        switch mode {
        case .interactive:
            guard acceptsShellInput else {
                reportPasteFailure(.rejected(.notWritable))
                return (.rejected(.notWritable), driver, [], [])
            }
            explicitTarget = nil
            let participants = captureBroadcastPasteParticipants()
            siblingTargets = participants.deliverable
            skippedSiblings = participants.skipped
            confirmation = .interactive(
                confirmMultiline: confirmMultilinePasteEnabled,
                stage: multilinePasteRequested
            )
        case .directBypass:
            guard acceptsShellInput else {
                reportPasteFailure(.rejected(.notWritable))
                return (.rejected(.notWritable), driver, [], [])
            }
            explicitTarget = nil
            let participants = captureBroadcastPasteParticipants()
            siblingTargets = participants.deliverable
            skippedSiblings = participants.skipped
            confirmation = .confirmed(requireBracketedForMultiline: false)
        case .confirmPending(let pending):
            explicitTarget = pending.target
            let participants = resolveConfirmedBroadcastPasteParticipants(pending.broadcastTargets)
            siblingTargets = participants.deliverable
            skippedSiblings = participants.skipped
            confirmation = .confirmed(requireBracketedForMultiline: false)
        }

        let resolution = MacTerminalPastePipeline.prepare(
            rawText,
            driver: driver,
            target: explicitTarget,
            broadcastTargets: siblingTargets.map(\.target),
            confirmation: confirmation
        )
        switch resolution {
        case .confirmationRequired:
            if multilinePasteRequested == nil {
                reportPasteFailure(
                    .rejected(.notSent),
                    customMessage: AppLanguageStore.shared.tr("多行粘贴已阻止：当前窗口未提供确认界面")
                )
            }
        case .rejected(let reason) where reason != .empty:
            reportPasteFailure(.rejected(reason))
        case .rejected, .ready:
            break
        }
        return (resolution, driver, siblingTargets, skippedSiblings)
    }

    private func dispatchPreparedPaste(
        sanitized: String,
        primaryTarget: TerminalWriteTarget,
        primaryDriver: any MacTerminalSessionDriver,
        siblingTargets: [CapturedBroadcastPasteTarget],
        skippedSiblings: [SSHShellView],
        requireBracketedForMultiline: Bool
    ) -> (primary: Task<TerminalDeliveryResult, Never>, siblings: [Task<TerminalDeliveryResult, Never>]) {
        broadcastBarrierOwner?.broadcastPasteBarrier = nil
        let primaryTask = enqueueOrderedPaste(
            sanitized: sanitized,
            target: primaryTarget,
            requireBracketedForMultiline: requireBracketedForMultiline,
            on: primaryDriver,
            focusOnSuccess: true,
            isBroadcastSibling: false
        )
        var siblingTasks: [Task<TerminalDeliveryResult, Never>] = []
        // If primary's bound target is already stale before dispatch (e.g. shell replaced while
        // confirmation modal was open), let primary reject honestly without broadcasting to siblings.
        if primaryDriver.writeTarget == primaryTarget {
            for skipped in skippedSiblings {
                let reason: TerminalDeliveryRejection = skipped.driver == nil
                    ? .closed
                    : (skipped.acceptsShellInput ? .notAttached : .notWritable)
                skipped.recordUndeliveredBroadcastPaste(result: .rejected(reason))
            }
            siblingTasks.reserveCapacity(siblingTargets.count)
            for sibling in siblingTargets {
                let task = sibling.shell.enqueueOrderedPaste(
                    sanitized: sanitized,
                    target: sibling.target,
                    requireBracketedForMultiline: requireBracketedForMultiline,
                    on: sibling.driver,
                    focusOnSuccess: false,
                    isBroadcastSibling: true
                )
                siblingTasks.append(task)
            }
        }
        return (primaryTask, siblingTasks)
    }

    func recordUndeliveredBroadcastPaste(result: TerminalDeliveryResult) {
        broadcastBarrierOwner?.broadcastPasteBarrier = .awaitingCommandEnd
        reportPasteFailure(result, customMessage: AppLanguageStore.shared.tr("广播未送达"))
    }

    func consumeBroadcastPasteBarrierIfActive(for input: TerminalInput) -> Bool {
        guard let owner = broadcastBarrierOwner else { return false }
        let outcome = TerminalBroadcastPasteBarrier.consume(owner.broadcastPasteBarrier, for: input)
        owner.broadcastPasteBarrier = outcome.next
        return outcome.blocked
    }

    @discardableResult
    func enqueueOrderedPaste(
        sanitized: String,
        target: TerminalWriteTarget,
        requireBracketedForMultiline: Bool,
        on targetDriver: any MacTerminalSessionDriver,
        focusOnSuccess: Bool,
        isBroadcastSibling: Bool = false
    ) -> Task<TerminalDeliveryResult, Never> {
        let previous = pendingOrderedInputTail
        orderedInputTailToken &+= 1
        let token = orderedInputTailToken
        let deliveryTask = Task<TerminalDeliveryResult, Never> { @MainActor [weak self, weak targetDriver] in
            await previous?.value
            defer { self?.finishOrderedInputIfTail(token) }
            guard let self else { return .rejected(.closed) }
            guard let targetDriver, self.driver === targetDriver else {
                let reason: TerminalDeliveryRejection = self.driver == nil ? .closed : .wrongSession
                if isBroadcastSibling {
                    self.recordUndeliveredBroadcastPaste(result: .rejected(reason))
                } else {
                    self.reportPasteFailure(.rejected(reason))
                }
                return .rejected(reason)
            }
            let result = await MacTerminalPastePipeline.execute(
                sanitized: sanitized,
                target: target,
                requireBracketedForMultiline: requireBracketedForMultiline,
                on: targetDriver
            )
            self.completeInteractivePasteDelivery(
                result,
                focusOnSuccess: focusOnSuccess,
                isBroadcastSibling: isBroadcastSibling
            )
            return result
        }
        pendingOrderedInputTail = Task { @MainActor in
            _ = await deliveryTask.value
        }
        return deliveryTask
    }

    func finishOrderedInputIfTail(_ token: UInt64) {
        if orderedInputTailToken == token {
            pendingOrderedInputTail = nil
        }
    }

    private func completeInteractivePasteDelivery(
        _ result: TerminalDeliveryResult,
        focusOnSuccess: Bool,
        isBroadcastSibling: Bool
    ) {
        switch result {
        case .written:
            broadcastBarrierOwner?.broadcastPasteBarrier = nil
            recordInputActivity()
            if focusOnSuccess {
                requestFocusWhenAttached()
            }
        case .rejected, .indeterminate:
            if isBroadcastSibling {
                recordUndeliveredBroadcastPaste(result: result)
            } else {
                reportPasteFailure(result)
            }
        }
    }

    func reportPasteFailure(_ result: TerminalDeliveryResult, customMessage: String? = nil) {
        let message = customMessage ?? MacTerminalPastePipeline.failureMessage(for: result)
        guard !message.isEmpty else { return }
        pasteDeliveryFeedback?(result, message)
    }

    func handleOSC52ClipboardCopy(_ request: TerminalClipboardRequest) {
        handleOSC52ClipboardCopy(content: request.data, forceConfirmation: request.requiresConfirmation)
    }

    func handleOSC52ClipboardCopy(content: Data, forceConfirmation: Bool = false) {
        guard osc52Policy != .block,
              !content.isEmpty,
              content.count <= Self.maxOSC52ClipboardBytes,
              let text = String(data: content, encoding: .utf8),
              !text.isEmpty else {
            return
        }
        switch osc52Policy {
        case .block:
            return
        case .confirmToast:
            osc52ConfirmRequested?(text, content.count)
        case .allow:
            if forceConfirmation {
                osc52ConfirmRequested?(text, content.count)
            } else {
                clipboard.clearContents()
                clipboard.setString(text, forType: .string)
                clipboardCopiedFeedback?()
            }
        }
    }

    nonisolated static func shellEscapePath(_ raw: String) -> String {
        let safe = String(raw.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
        return "'" + safe.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
