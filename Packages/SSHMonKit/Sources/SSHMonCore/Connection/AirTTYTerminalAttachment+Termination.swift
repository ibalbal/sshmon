import Foundation

/// Clause 8 unified termination, L1/in-flight drain completion, explicit shutdown, and consumer abandonment
/// for `AirTTYTerminalAttachment`.
extension AirTTYTerminalAttachment {
    /// The run loop must be able to stop waiting without cancelling feedback.
    /// Only the final drain and the next forwarder join the task unconditionally.
    struct FeedbackForwarder: Sendable {
        let task: Task<Void, Never>
        let completion: AsyncStream<Void>

        init(_ forward: @escaping @Sendable () async -> Void) {
            let (completion, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(0))
            self.completion = completion
            task = Task {
                defer { signal.finish() }
                await forward()
            }
        }
    }

    func waitForFeedback() async {
        guard let inputForwarder else { return }
        var completion = inputForwarder.completion.makeAsyncIterator()
        _ = await completion.next()
        // If detach interrupted the wait, keep the forwarder in the ordered chain.
        if !Task.isCancelled { self.inputForwarder = nil }
    }

    /// Only the stream and its iterators retain this consumer. Producers retain L2
    /// separately, so dropping the last reader can unblock a full queue.
    final class EventConsumer: Sendable {
        let buffer: AirTTYStreamBuffer<AirTTYTerminalEvent>

        init(_ buffer: AirTTYStreamBuffer<AirTTYTerminalEvent>) { self.buffer = buffer }

        func stream() -> AsyncStream<AirTTYTerminalEvent> {
            buffer.stream { [self] event in
                withExtendedLifetime(self) { event }
            }
        }

        deinit {
            // AsyncStream may release its unfolding closure before invoking onCancel.
            if !buffer.isFinished { buffer.abort(notifyConsumerCancel: true) }
        }
    }

    enum Shutdown {
        case close
        case detach

        func end(_ handle: any PTYHandle) async {
            if self == .detach, handle.ptySessionID != nil {
                if let handshake = handle as? any AirTTYPTYHandshake {
                    await handshake.detachForTermination()
                } else {
                    _ = await handle.detach()
                }
            } else {
                await handle.close()
            }
        }
    }

    struct PendingHostClose {
        let handleID: String
        let token: UUID
        var requestID: String?
        var timeoutTask: Task<Void, Never>?
    }

    enum Phase {
        case idle, opening, attached, waiting(AirTTYAttachmentLinkEdges), draining, stopped(Shutdown), finished
    }

    var isTerminalPhase: Bool {
        switch phase { case .stopped, .finished: true; default: false }
    }

    var isDrainingOrTerminal: Bool {
        switch phase { case .draining, .stopped, .finished: true; default: false }
    }

    var shouldContinueForwarding: Bool {
        switch phase { case .attached, .draining: !Task.isCancelled && !buffer.isAborted; default: false }
    }

    func cancelPendingClose() {
        pendingClose?.timeoutTask?.cancel()
        pendingClose = nil
    }

    func hasUnsettledPendingClose(on target: any PTYHandle) async -> Bool {
        guard let pending = pendingClose, pending.handleID == target.clientInstanceID else { return false }
        if let requestID = pending.requestID, let handshake = target as? any AirTTYPTYHandshake {
            return !(await handshake.hasAcceptedHostCloseVerdict(for: requestID))
        }
        return true
    }

    /// Host-arbitrated close request with single-pending-close merge, bounded cancellable wait,
    /// accepted-verdict priority, and unified error termination on send/timeout failure (Clause 6).
    func requestClose() async {
        // The caller may be the only consumer able to free space for the drain.
        if case .draining = phase { return }
        if case .attached = phase, !buffer.isAborted,
           let handshake = handle as? any AirTTYPTYHandshake,
           handshake.ptySessionID != nil {
            let instanceID = handshake.clientInstanceID
            if pendingClose?.handleID == instanceID { return }
            let token = UUID()
            pendingClose = PendingHostClose(handleID: instanceID, token: token, requestID: nil, timeoutTask: nil)
            switch await handshake.requestHostClose() {
            case .sent(let requestID), .alreadyPending(let requestID):
                guard case .attached = phase,
                      handle?.clientInstanceID == instanceID,
                      pendingClose?.handleID == instanceID,
                      pendingClose?.token == token,
                      pendingClose?.requestID == nil || pendingClose?.requestID == requestID else { return }
                let accepted = await handshake.hasAcceptedHostCloseVerdict(for: requestID)
                guard case .attached = phase,
                      handle?.clientInstanceID == instanceID,
                      pendingClose?.handleID == instanceID,
                      pendingClose?.token == token,
                      pendingClose?.requestID == nil || pendingClose?.requestID == requestID else { return }
                if accepted {
                    pendingClose = PendingHostClose(handleID: instanceID, token: token, requestID: requestID, timeoutTask: nil)
                    return
                }
                if pendingClose?.requestID == requestID, pendingClose?.timeoutTask != nil { return }
                let waiter = closeOutcomeWaiter
                let timeoutTask = Task { [weak self] in
                    if let waiter {
                        await waiter()
                    } else {
                        do { try await Task.sleep(for: AirTTYTerminalAttachment.defaultCloseOutcomeTimeout) }
                        catch { return }
                    }
                    guard !Task.isCancelled else { return }
                    await self?.handleCloseOutcomeTimeout(handleID: instanceID, token: token, requestID: requestID)
                }
                pendingClose = PendingHostClose(
                    handleID: instanceID, token: token, requestID: requestID, timeoutTask: timeoutTask
                )
                return
            case .failed(let failure):
                guard case .attached = phase,
                      handle?.clientInstanceID == instanceID,
                      pendingClose?.handleID == instanceID,
                      pendingClose?.token == token else { return }
                cancelPendingClose()
                await beginDrainTermination(exitCode: nil, error: failure)
                return
            case .stopped:
                return
            }
        }
        await stopExplicitly(.close)
    }

    func handleCloseOutcomeTimeout(handleID: String, token: UUID, requestID: String) async {
        guard case .attached = phase,
              let handshake = handle as? any AirTTYPTYHandshake,
              handshake.clientInstanceID == handleID,
              pendingClose?.handleID == handleID,
              pendingClose?.token == token,
              pendingClose?.requestID == requestID else { return }
        if await handshake.hasAcceptedHostCloseVerdict(for: requestID) { return }
        guard case .attached = phase,
              handle?.clientInstanceID == handleID,
              pendingClose?.handleID == handleID,
              pendingClose?.token == token,
              pendingClose?.requestID == requestID else { return }
        cancelPendingClose()
        let failure = AirTTYConnError(
            code: .timedOut,
            message: "Timed out waiting for host PTY close outcome",
            retryable: false,
            stage: .channel
        )
        await beginDrainTermination(exitCode: nil, error: failure)
    }

    func consumerAbandoned() async {
        let hadPendingClose = pendingClose != nil
        cancelPendingClose()
        openingTask?.cancel(); handoffReleaseTask?.cancel()
        task?.cancel(); inputForwarder?.task.cancel(); sseObserver?.cancel(); activeEdges?.cancel()
        let shouldAbort: Bool = if case .draining = phase { true } else { hadPendingClose }
        if shouldAbort, let handshake = handle as? any AirTTYPTYHandshake {
            await handshake.abortTransport()
        }
    }

    /// Unified termination entry for normal exit, upstream error, close failure, and `upgradeRequired` (Clause 8).
    /// Non-blocking with respect to the L2 consumer: stops new reads/inputs/flushing/ACK/recovery immediately,
    /// preserves L1 + cross-layer in-flight + must-deliver feedback, and lets `run()` drain them before `.ended`.
    func beginDrainTermination(exitCode: Int32?, error: AirTTYConnError?) async {
        // A hosted PTY terminated elsewhere has ended normally, with no known exit status.
        let error = error?.code == .sessionTerminated ? nil : error
        switch phase {
        case .stopped, .finished:
            return
        case .draining:
            if pendingTerminal == nil { pendingTerminal = (exitCode, error) }
            return
        case .idle:
            pendingTerminal = (exitCode, error)
            phase = .finished
            buffer.finish(delivering: .ended(exitCode: exitCode, error: error))
            return
        case .opening, .attached, .waiting:
            break
        }
        if pendingTerminal == nil { pendingTerminal = (exitCode, error) }
        phase = .draining
        cancelPendingClose()
        handoffReleaseTask?.cancel()
        activeEdges?.cancel(); activeEdges = nil
        sseObserver?.cancel()
        openingTask?.cancel()
        if let activeHandle = handle { await stopHandleForDrain(activeHandle) }
    }

    func completeDrainTermination() async {
        switch phase { case .finished, .stopped: return; default: break }
        phase = .draining
        let releaseTask = handoffReleaseTask; handoffReleaseTask = nil; releaseTask?.cancel()
        activeEdges?.cancel(); activeEdges = nil
        await stopSessionObserver()
        if let activeHandle = handle { await stopHandleForDrain(activeHandle) }
        await releaseTask?.value
        await waitForFeedback()
        if let clientPTY = handle as? AirTTYClientPTY { await clientPTY.waitDrainCleanup() }
        guard !Task.isCancelled, !buffer.isAborted, !isTerminalPhase else { return }
        if let metrics = (handle as? any AirTTYPTYHandshake)?.l1Metrics { lastL1Metrics = metrics }
        handle = nil; cancelPendingClose()
        let finalOutcome = pendingTerminal ?? (nil, nil)
        phase = .finished
        buffer.finish(delivering: .ended(exitCode: finalOutcome.exitCode, error: finalOutcome.error))
    }

    func stopHandleForDrain(_ targetHandle: any PTYHandle) async {
        if let clientPTY = targetHandle as? AirTTYClientPTY {
            await clientPTY.stopReadingForDrain()
        } else {
            await targetHandle.close()
        }
    }

    func stopExplicitly(_ shutdown: Shutdown) async {
        guard !isTerminalPhase else { return }
        let running = task
        let finalOutcome = pendingTerminal ?? (nil, nil)
        phase = .stopped(shutdown)
        let activeHandle = handle
        if let metrics = (activeHandle as? any AirTTYPTYHandshake)?.l1Metrics { lastL1Metrics = metrics }
        handle = nil; cancelPendingClose()
        openingTask?.cancel()
        let releaseTask = handoffReleaseTask; handoffReleaseTask = nil; releaseTask?.cancel()
        activeEdges?.cancel(); activeEdges = nil
        sseObserver?.cancel()
        if let activeHandle { await shutdown.end(activeHandle) }
        running?.cancel()
        await sseObserver?.value; sseObserver = nil

        // The caller can be the only consumer able to free L2 capacity.
        // Let installation finish registering the last feedback stream, then
        // drain it in order without making detach wait for the next read.
        Task { [buffer, inputForwarder] in
            await releaseTask?.value
            let lastForwarder = await running?.value ?? inputForwarder
            await lastForwarder?.task.value
            buffer.finish(delivering: .ended(exitCode: finalOutcome.exitCode, error: finalOutcome.error))
        }
    }
}
