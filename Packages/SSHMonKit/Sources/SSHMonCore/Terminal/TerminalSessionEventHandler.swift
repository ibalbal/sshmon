import Foundation
import SwiftTerm

struct TerminalSessionSnapshot: Sendable {
    let inputStamp: WriteAdmissionStamp
    let state: TerminalSessionState; let metrics: TerminalSessionMetrics
    let hostedPTYSessionID: String?
    let inputNoticeGen: UInt64; let restoreGapGen: UInt64; let shellReplacedNoticeGen: UInt64
    let restoreToken: CheckpointGrant?
    let restoreStartIntent: AirTTYTerminalOpenIntent?
}

enum TerminalSessionNoticeKind: Sendable { case inputNotice, restoreGap, shellReplacedNotice }
enum TerminalSessionSelectionComputeKind: Sendable { case word(row: Int, col: Int), line(row: Int) }
enum ParseEventOrigin: Sendable, Equatable { case remote(AirTTYTerminalOutput.Kind), localResize, restore }

struct TerminalSessionDriverHooks: Sendable {
    let onSnapshot: @Sendable (TerminalSessionSnapshot, TerminalFeedbackBatch, (@MainActor @Sendable (Bool) -> Void)?) -> Void
    var onRevoked: (@MainActor @Sendable () -> Void)? = nil
    let onProtocolError: @Sendable (AirTTYConnError) -> Void
    let onSessionEnded: @MainActor @Sendable (Int32?, AirTTYConnError?) -> Void
}

/// Ordered transport barrier & SwiftTerm parse event handling (exhaustive 14-case `AirTTYTerminalEvent`
/// switch and 12-case `TerminalParseEvent` switch, zero `default`). Strictly executed on `parserQueue`.
extension TerminalSessionParserDriver {
    private enum AttachTransition: Equatable {
        case firstNewAttach
        case firstAttachAfterRestore(baseline: TerminalSessionRestoredBaseline, shellGenerationChanged: Bool)
        case samePTYReattach(shellGenerationAdvanced: Bool)
        case replacedWithNewPTY
    }

    private func canEmitLiveSideEffect(isLive: Bool) -> Bool {
        guard isLive, checkpointController.scope.isLive, !isDetaching, !isEnded else { return false }
        return inputGate.canEmitLiveSideEffect
    }

    private func emitFeedback(_ kind: TerminalSessionFeedbackEvent.Kind) {
        feedback.append(kind)
    }

    func processParseEvents(
        _ parseEvents: [TerminalParseEvent],
        origin: ParseEventOrigin,
        segmentShellGeneration: UInt64?,
        consumedBytes: Int
    ) {
        let isLive: Bool
        switch origin {
        case .remote(let kind):
            isLive = (kind == .live)
        case .localResize, .restore:
            isLive = false
        }

        let sliceSemanticRevision = stateGuard.applySemanticSummary(to: &state)
        var signals: [TerminalSignal] = []
        signals.reserveCapacity(origin == .restore ? 0 : (parseEvents.count + (isLive ? 1 : 0)))

        for event in parseEvents {
            switch event {
            case .title(let text):
                if origin != .restore { signals.append(.title(text)) }
            case .workingDirectory(let url):
                if origin != .restore { signals.append(.workingDirectory(url)) }
            case .semanticMark(let mark):
                if origin != .restore { signals.append(.semanticMark(Self.convertSemanticMark(mark))) }
            case .semanticCommandFinished(let finished):
                if canEmitLiveSideEffect(isLive: isLive) {
                    platformCallbacks.commandFinished?(TerminalCommandCompletion(
                        sessionID: sessionID,
                        blockID: finished.blockID,
                        revision: sliceSemanticRevision,
                        command: finished.command,
                        exitCode: finished.exitCode
                    ))
                }
            case .alternateScreen(let active):
                if origin != .restore { signals.append(.alternateScreen(active)) }
            case .synchronizedOutput(let active):
                if origin != .restore {
                    if active { probes.cancelProbeTimer() }
                    signals.append(.synchronizedOutput(active))
                }
            case .bell:
                if canEmitLiveSideEffect(isLive: isLive) {
                    state.bellCount &+= 1
                    signals.append(.bell)
                }
            case .send(let data):
                if !data.isEmpty,
                   let segmentShellGeneration,
                   canEmitLiveSideEffect(isLive: isLive),
                   let reply = inputGate.captureParsed(.reply(generation: segmentShellGeneration)) {
                    writer.enqueueWriteImmediately(data, admission: reply)
                }
            case .clipboardCopy(let data):
                if canEmitLiveSideEffect(isLive: isLive) {
                    switch currentOSC52Policy {
                    case .allow:
                        platformCallbacks.clipboardCopy?(TerminalClipboardRequest(data: data, requiresConfirmation: false))
                    case .confirmToast:
                        platformCallbacks.clipboardCopy?(TerminalClipboardRequest(data: data, requiresConfirmation: true))
                    case .block:
                        break
                    }
                }
            case .notification(let title, let body):
                if canEmitLiveSideEffect(isLive: isLive) {
                    platformCallbacks.notification?(title, body)
                }
            case .sizeChanged(let cols, let rows):
                let nextSize = TerminalSize(cols: max(2, cols), rows: max(1, rows))
                let sizeChanged = (nextSize != currentParsedSize)
                currentParsedSize = nextSize
                if case .remote(let kind) = origin {
                    if sizeChanged { checkpointController.markDirty(isEnded: isEnded) }
                    if canEmitLiveSideEffect(isLive: kind == .live) {
                        platformCallbacks.sizeChanged?(nextSize)
                        if let admission = inputGate.captureParsed(.resize) {
                            writer.enqueueResize(nextSize, admission: admission)
                        }
                    }
                }
            case .progress(let report):
                if origin != .restore {
                    signals.append(.progress(
                        state: Self.convertProgressState(report.state),
                        percent: report.progress
                    ))
                }
            }
        }

        if isLive && consumedBytes > 0 {
            signals.append(.outputBatch(byteCount: consumedBytes))
        }
        if !signals.isEmpty {
            _ = probes.dispatchSignals(signals, into: &state)
        }
    }

    private static func convertSemanticMark(_ mark: SwiftTerm.TerminalSemanticMark) -> TerminalSemanticMark {
        switch mark {
        case .promptStart: return .promptStart
        case .commandStart: return .commandStart
        case .commandExecuted: return .commandExecuted
        case .commandFinished(let code): return .commandFinished(exitCode: code)
        }
    }

    private static func convertProgressState(_ state: Terminal.ProgressReportState) -> TerminalProgressState {
        switch state {
        case .remove: return .remove
        case .set: return .set
        case .error: return .error
        case .indeterminate: return .indeterminate
        case .pause: return .pause
        }
    }

    func handleBarrierEvent(_ event: AirTTYTerminalEvent) {
        guard !isEnded else { return }
        guard checkpointController.scope.isLive else { handleStreamEOF(); return }
        defer { if !isEnded { syncDurableControlLease() } }
        inputGate.observeParsedEvent(event)

        switch event {
        case .output(let segment):
            handleSegmentBatchAsync([segment], completion: {})

        case .attached(let info):
            handleAttached(info)
            stateGuard.authorizeRenderAccess()

        case .streamGap(let resumeAt):
            if hasParsedOffset && resumeAt < parsedOffset {
                triggerProtocolError(
                    "streamGap resumeAt \(resumeAt) regressed below parsedOffset \(parsedOffset)"
                )
                return
            }
            stateGuard.resetParserState()
            _ = stateGuard.drainEvents()
            _ = stateGuard.applySemanticSummary(to: &state)
            syncDec2026Timer()
            hasUncommittedSyntheticOutput = false
            parsedOffset = resumeAt
            hasParsedOffset = true
            restoreGapGen &+= 1
            state.restoreGap = true
            allowLiveProbes = false
            probes.cancelProbeTimer()
            checkpointController.markDirty(isEnded: isEnded)
            emitFeedback(.restoreGap)
            scheduleCoalescedPublish()

        case .replayEnded:
            // Barrier only: does NOT modify parsedOffset, semantic generation, or live probes.
            break

        case .shellReplaced(let generation):
            writableShellGeneration = generation
            shellReplacedNoticeGen &+= 1
            state.shellReplacedNotice = true
            allowLiveProbes = false
            probes.cancelProbeTimer()
            resetShellMetadata()
            checkpointController.markDirty(isEnded: isEnded)
            emitFeedback(.shellReplaced)
            scheduleCoalescedPublish()

        case .routeChanged(let route):
            guard let info = lastAttachedInfo else { return }
            let updated = AirTTYTerminalAttachedInfo(
                sessionID: info.sessionID, ptySessionID: info.ptySessionID, route: route,
                resumed: info.resumed, replayFrom: info.replayFrom, replayUntil: info.replayUntil,
                shellGeneration: info.shellGeneration, replacedSession: info.replacedSession,
                accessScope: info.accessScope
            )
            lastAttachedInfo = updated
            if case .attached = state.link {
                state.link = .attached(updated)
                scheduleCoalescedPublish()
            }

        case .controlChanged(let control):
            state.controlState = control
            state.controlRole = (control.role == .controller) ? .controller : .observer
            scheduleCoalescedPublish()

        case .controlDenied(let reason, let kind):
            recordInputNotice(.denied(reason: reason))
            if kind == .close, closeRequested.withLock({ pending in
                defer { pending = false }
                return pending
            }) {
                emitFeedback(.closeOutcome(.denied(reason: reason)))
            }
            scheduleCoalescedPublish()

        case .reconnecting(let attempt, let retryInSeconds):
            stateGuard.pauseRenderAccess()
            state.link = .reconnecting(attempt: attempt, retryIn: retryInSeconds)
            probes.cancelProbeTimer()
            _ = probes.dispatchSignals([.link(.reconnecting)], into: &state)
            scheduleCoalescedPublish()

        case .reconnected:
            stateGuard.authorizeRenderAccess()
            if let info = lastAttachedInfo {
                state.link = .attached(info)
            }
            _ = probes.dispatchSignals([.link(.reconnected)], into: &state)
            if allowLiveProbes && !isDetaching && inputGate.canEmitLiveSideEffect && stateGuard.synchronizedOutputDeadline == nil {
                scheduleSettleProbeIfNeeded()
            }
            scheduleCoalescedPublish()

        case .input(let inputEvent):
            switch inputEvent {
            case .queued(let totalBytes):
                state.pendingInputBytes = max(0, totalBytes)
            case .flushed(let bytes):
                state.pendingInputBytes = max(0, state.pendingInputBytes - max(0, bytes))
            case .discarded(let bytes):
                state.pendingInputBytes = max(0, state.pendingInputBytes - max(0, bytes))
                recordInputNotice(.discarded(bytes: bytes))
            case .queueFull(let rejectedBytes):
                recordInputNotice(.queueFull(bytes: rejectedBytes))
            }
            scheduleCoalescedPublish()

        case .daemonRestarting:
            stateGuard.pauseRenderAccess()
            currentSessionID = nil
            state.link = .daemonRestarting
            state.controlState = nil
            state.controlRole = .observer
            probes.cancelProbeTimer()
            _ = probes.dispatchSignals([.link(.daemonRestarting)], into: &state)
            scheduleCoalescedPublish()

        case .reconnectFailed(let error):
            // Preserves state.link, screen, lastAttachedInfo, and pendingInputBytes without ending session.
            platformCallbacks.reconnectFailed?(error)
            emitFeedback(.reconnectFailed(error))
            scheduleCoalescedPublish()

        case .ended(let exitCode, let error):
            if exitCode != nil {
                // A confirmed host exit invalidates the lease. Detach of a living shell leaves it for the final checkpoint.
                state.controlState = nil
                state.controlRole = .observer
            }
            finishSession(exitCode: exitCode, error: error, detachTransport: false)
        }
    }

    private func resetShellMetadata() {
        _ = probes.dispatchSignals([.link(.shellReplaced)], into: &state)
        probes.applyRestoredMetadata(title: "", workingDirectory: nil, into: &state)
    }

    private func classifyAttachTransition(info: AirTTYTerminalAttachedInfo) -> AttachTransition {
        if info.replacedSession {
            return .replacedWithNewPTY
        }
        if !hasEverAttached {
            if let baseline = pendingRestoredBaseline {
                if !info.resumed || (baseline.ptySessionID != nil && info.ptySessionID != baseline.ptySessionID) {
                    return .replacedWithNewPTY
                }
                let shellChanged = baseline.shellGeneration.map { info.shellGeneration != $0 } ?? false
                return .firstAttachAfterRestore(baseline: baseline, shellGenerationChanged: shellChanged)
            }
            return .firstNewAttach
        }
        if currentPTYSessionID != info.ptySessionID || (currentPTYSessionID == nil && !info.resumed) {
            return .replacedWithNewPTY
        }
        let advanced = writableShellGeneration.map { info.shellGeneration > $0 } ?? false
        return .samePTYReattach(shellGenerationAdvanced: advanced)
    }

    private func handleAttached(_ info: AirTTYTerminalAttachedInfo) {
        let transition = classifyAttachTransition(info: info)

        lastAttachedInfo = info
        currentSessionID = info.sessionID
        currentPTYSessionID = info.ptySessionID
        state.link = .attached(info)
        // Fail-closed on every new attachment until `.controlChanged` confirms role (revised Addendum 1).
        state.controlState = nil
        state.controlRole = .observer
        hasEverAttached = true
        pendingRestoredBaseline = nil

        switch transition {
        case .firstNewAttach:
            parsedOffset = info.replayFrom
            hasParsedOffset = true
            writableShellGeneration = info.shellGeneration
            parsedShellGeneration = nil
            _ = probes.dispatchSignals([.link(.attached(resumed: info.resumed))], into: &state)

        case .firstAttachAfterRestore(let baseline, let shellGenerationChanged):
            // Preserves restored offset and parsed generation across cold restore re-attach (Structural #2).
            parsedOffset = baseline.streamOffset
            hasParsedOffset = true
            parsedShellGeneration = baseline.shellGeneration
            writableShellGeneration = info.shellGeneration
            if shellGenerationChanged {
                shellReplacedNoticeGen &+= 1
                state.shellReplacedNotice = true
                allowLiveProbes = false
                probes.cancelProbeTimer()
                emitFeedback(.shellReplaced)
                resetShellMetadata()
            } else {
                _ = probes.dispatchSignals([.link(.attached(resumed: info.resumed))], into: &state)
            }

        case .samePTYReattach(let shellGenerationAdvanced):
            // Same PTY re-attach preserves screen, offset, and parsed shell generation.
            if shellGenerationAdvanced {
                writableShellGeneration = info.shellGeneration
                shellReplacedNoticeGen &+= 1
                state.shellReplacedNotice = true
                allowLiveProbes = false
                probes.cancelProbeTimer()
                emitFeedback(.shellReplaced)
                resetShellMetadata()
            } else {
                if writableShellGeneration == nil {
                    writableShellGeneration = info.shellGeneration
                }
                _ = probes.dispatchSignals([.link(.attached(resumed: info.resumed))], into: &state)
            }

        case .replacedWithNewPTY:
            stateGuard.suspendRenderAccess()
            stateGuard.resetParserState()
            _ = stateGuard.drainEvents()
            _ = stateGuard.applySemanticSummary(to: &state)
            syncDec2026Timer()
            hasUncommittedSyntheticOutput = false
            parsedOffset = info.replayFrom
            hasParsedOffset = true
            writableShellGeneration = info.shellGeneration
            parsedShellGeneration = nil
            shellReplacedNoticeGen &+= 1
            state.shellReplacedNotice = true
            allowLiveProbes = false
            probes.cancelProbeTimer()
            emitFeedback(.shellReplaced)
            resetShellMetadata()
        }

        ptyOutputIdentity.recordAttachment(info, stamp: inputGate.parsedStamp)

        let snapshotChanged: Bool
        switch transition {
        case .firstAttachAfterRestore(_, let changed), .samePTYReattach(let changed): snapshotChanged = changed
        case .firstNewAttach, .replacedWithNewPTY: snapshotChanged = true
        }
        let hosting = checkpointController.handleAttached(
            info,
            isReplaced: transition == .replacedWithNewPTY,
            snapshotChanged: snapshotChanged,
            isEnded: isEnded,
            into: &state
        )
        switch hosting {
        case .localDaemon, .peerDaemon:
            if case .explicit(let hostedID) = CheckpointTarget(info.ptySessionID) {
                hostedPTYSessionID = hostedID
            }
        case .inProcess, .unknown:
            break
        }

        scheduleCoalescedPublish()
    }

    func handleStreamEOF() {
        guard !isEnded else { return }
        finishSession(exitCode: nil, error: nil, detachTransport: false)
    }

    func triggerProtocolError(_ message: String) {
        guard !isEnded else { return }
        let error = AirTTYConnectionHTTP.protocolError(message)
        currentHooks()?.onProtocolError(error)
        checkpointController.cancelTimers(permanently: true)
        finishSession(exitCode: nil, error: error, detachTransport: true)
    }

    func finishSession(
        exitCode: Int32?, error: AirTTYConnError?, detachTransport: Bool,
        onPublished: (@MainActor @Sendable () -> Void)? = nil
    ) {
        isEnded = true; allowLiveProbes = false; currentSessionID = nil
        probes.cancelProbeTimer(); probes.cancelDec2026Timer(); probes.cancelFramePublishTimer()
        checkpointController.cancelTimers(permanently: false)

        // B6: Release any unclosed DEC 2026 gate so the final frame commits with zero side effects.
        if let deadline = stateGuard.synchronizedOutputDeadline,
           stateGuard.expireSynchronizedOutput(at: deadline) {
            let finalEvents = stateGuard.drainEvents()
            if !finalEvents.isEmpty {
                processParseEvents(finalEvents, origin: .remote(.replay), segmentShellGeneration: nil, consumedBytes: 0)
            }
        }
        syncDurableControlLease(pendingLink: .ended(exitCode: exitCode, error: error))

        inputGate.markEnded()
        writer.finish()
        if detachTransport {
            let release = writer.detachOnce()
            Task { [self] in
                await release.value
                parserQueue.async { [self] in publishEnd(exitCode: exitCode, error: error, onPublished: onPublished) }
            }
        } else {
            publishEnd(exitCode: exitCode, error: error, onPublished: onPublished)
        }
    }

    private func publishEnd(
        exitCode: Int32?, error: AirTTYConnError?, onPublished: (@MainActor @Sendable () -> Void)? = nil
    ) {
        let complete: @Sendable () -> Void = { [weak self] in
            guard let self else {
                if let onPublished { DispatchQueue.main.async { MainActor.assumeIsolated { onPublished() } } }
                return
            }
            self.drainInputNotices()
            self.state.link = .ended(exitCode: exitCode, error: error)
            _ = self.probes.dispatchSignals([.link(.ended(exitCode: exitCode))], into: &self.state)
            let hooks = self.currentHooks()
            self.flushImmediately { _ in hooks?.onSessionEnded(exitCode, error); onPublished?() }
        }
        // Single end commit boundary: atomically fence older saves, close this binding to future saves,
        // and settle the final checkpoint before `.ended` becomes visible.
        guard let pending = checkpointController.enqueueFinalSave(driver: self) else { complete(); return }
        let authority = checkpointController.checkpoints.authority
        Task { [weak self] in
            await pending.waiter.waitForSettlement()
            authority.finishFinalSave(pending.permit)
            guard let self else {
                if let onPublished { await MainActor.run { onPublished() } }
                return
            }
            self.parserQueue.async { complete() }
        }
    }
}
