import Foundation

/// Owns one terminal attachment for the lifetime of its bounded L2 event stream.
public actor AirTTYTerminalAttachment {
    public nonisolated let events: AsyncStream<AirTTYTerminalEvent>
    let buffer: AirTTYStreamBuffer<AirTTYTerminalEvent>
    private let service: any ConnectionService
    private let target: AirTTYConnectionTarget
    private let credentialSource: (any AirTTYCredentialSource)?
    private let term: String
    private let name: String?
    private let labels: [String: String]
    private let requestContext: AirTTYConnectionRequestContext
    private var size: TerminalSize
    #if DEBUG
    var beforeCommit: (@Sendable () async -> Void)?
    var handleBarrier: (@Sendable () async -> Void)?
    var startBarrier: (@Sendable () async -> Void)?
    #endif
    var lifecycle: AirTTYTerminalStartPermit?
    var phase = Phase.idle
    static let defaultCloseOutcomeTimeout: Duration = .seconds(10)

    private var hasEverAttached = false
    private var deliveredOffset: UInt64 = 0
    private var confirmedControl: AirTTYPTYControlState?
    private var monotonic = AirTTYAttachmentMonotonicTracker()
    var pendingClose: PendingHostClose?
    var closeOutcomeWaiter: (@Sendable () async -> Void)?
    var pendingTerminal: (exitCode: Int32?, error: AirTTYConnError?)?
    var activeEdges: AirTTYAttachmentLinkEdges?
    var handle: (any PTYHandle)?
    private var onInstalled: (@Sendable (String) -> Void)?
    func setInstallationHook(_ hook: @escaping @Sendable (String) -> Void) { onInstalled = hook }
    var lastL1Metrics: AirTTYStreamBufferMetrics?
    var inputForwarder: FeedbackForwarder?
    var sseObserver: Task<Void, Never>?
    var openingTask: Task<(any PTYHandle, TerminalSize, AirTTYPTYResume?), any Error>?
    var task: Task<FeedbackForwarder?, Never>?
    private var handoffHeaderHandleID: String?; private var handoffDeliveredHandleID: String?
    var handoffReleaseTask: Task<Void, Never>?

    public init(
        service: any ConnectionService, target: AirTTYConnectionTarget, size: TerminalSize,
        term: String, name: String? = nil, labels: [String: String] = [:],
        credentialSource: (any AirTTYCredentialSource)? = nil,
        requestContext: AirTTYConnectionRequestContext
    ) {
        self.service = service; self.target = target; self.credentialSource = credentialSource; self.size = size
        self.term = term; self.name = name; self.labels = labels
        self.requestContext = requestContext
        let buffer = AirTTYStreamBuffer<AirTTYTerminalEvent>(
            maxEvents: AirTTYStreamBudget.l2MaxEvents,
            maxBytes: AirTTYStreamBudget.l2MaxBytes,
            maxSingleEventBytes: AirTTYStreamBudget.maxSingleEventBytes,
            byteCost: { try $0.validatedBufferedByteCost() }
        )
        self.buffer = buffer
        self.events = EventConsumer(buffer).stream()
    }

    deinit {
        pendingClose?.timeoutTask?.cancel()
        openingTask?.cancel(); handoffReleaseTask?.cancel()
        task?.cancel(); sseObserver?.cancel(); activeEdges?.cancel()
        // Explicit shutdown transferred the last forwarder and L2 to the drain.
        if case .stopped = phase { return }
        inputForwarder?.task.cancel(); buffer.abort()
    }

    nonisolated func setL2BufferHooks(_ hooks: AirTTYStreamBufferHooks?) { buffer.setHooks(hooks) }
    nonisolated func l2BufferMetrics() -> AirTTYStreamBufferMetrics { buffer.metrics() }
    func setCloseOutcomeWaiter(_ waiter: (@Sendable () async -> Void)?) { closeOutcomeWaiter = waiter }
    func l1BufferMetrics() -> AirTTYStreamBufferMetrics? { (handle as? any AirTTYPTYHandshake)?.l1Metrics ?? lastL1Metrics }

    public func write(_ data: Data) async {
        switch phase { case .idle, .draining, .stopped, .finished: return; case .opening, .attached, .waiting: await write(data, to: handle) }
    }
    /// Writes input derived from one attachment only while its handle is current.
    public func write(_ data: Data, forSessionID sessionID: String) async {
        guard case .attached = phase, let handle, handle.sessionID == sessionID else { return }
        await write(data, to: handle)
    }
    /// Returns whether these bytes were written to the control channel without queueing.
    public func writeImmediately(_ data: Data, forSessionID sessionID: String) async throws -> Bool {
        guard lifecycle?.whileLive() == true, case .attached = phase, let handshake = handle as? any AirTTYPTYHandshake, handshake.sessionID == sessionID else { return false }
        do { return try await handshake.writeImmediately(data) }
        catch { await propagateWriteFailure(error, on: handshake); throw error }
    }
    private func write(_ data: Data, to handle: (any PTYHandle)?) async {
        guard lifecycle?.whileLive() == true, let handle else { return }
        do { try await handle.write(data) } catch { await propagateWriteFailure(error, on: handle) }
    }

    public func resize(_ size: TerminalSize) async {
        self.size = size
        guard lifecycle?.whileLive() == true, !isDrainingOrTerminal, let handle else { return }
        do { try await handle.resize(size) } catch { await propagateWriteFailure(error, on: handle) }
    }

    private func propagateWriteFailure(_ error: any Error, on targetHandle: any PTYHandle) async {
        if error is CancellationError { return }
        let failure = connectionError(error)
        if failure.code == .invalidRequest || failure.code == .policyDenied { return }
        if let handshake = targetHandle as? any AirTTYPTYHandshake {
            await handshake.noteTransportWriteFailure(failure)
        }
    }

    public func reconnectNow() async {
        guard lifecycle?.whileLive() == true else { return }
        if case .waiting(let edges) = phase { edges.requestReconnect(); return }
        guard case .attached = phase, let handle else { return }
        do {
            try await service.reconnectNow(sessionID: handle.sessionID)
        } catch {
            guard !Task.isCancelled else { return }
            let failure = connectionError(error)
            if failure.code == .upgradeRequired {
                await beginDrainTermination(exitCode: nil, error: failure)
                return
            }
            guard case .attached = phase,
                  self.handle?.clientInstanceID == handle.clientInstanceID else { return }
            do { _ = try await buffer.enqueue(.reconnectFailed(failure)) }
            catch { await beginDrainTermination(exitCode: nil, error: connectionError(error)) }
        }
    }

    public func detach() async { await stopExplicitly(.detach) }

    /// Attached hosted sessions with a live consumer are strictly host-arbitrated (Clause 6):
    /// client sends `PTYFrameClose{"requestID"}`, waits with bounded cancellable deadline, and lets host outcome decide.
    public func close() async { await requestClose() }

    func run(initialIntent: AirTTYTerminalOpenIntent) async {
        defer { task = nil; openingTask?.cancel(); openingTask = nil; activeEdges?.cancel(); activeEdges = nil }
        var resume: AirTTYPTYResume? = switch initialIntent {
        case .new: nil
        case .restore(let target): target
        }
        var trigger: AirTTYAttachmentLinkEdges.Trigger?
        let background = AirTTYConnectionRequestContext(source: .background, owner: requestContext.owner)

        while !Task.isCancelled && !buffer.isAborted && !isTerminalPhase {
            if case .draining = phase { await completeDrainTermination(); return }
            // Subscribe before every open so recovery edges & fatal errors latch at the event source (Clause 9).
            let edges = await AirTTYAttachmentLinkEdges(events: service.events) { [weak self] error in
                Task { await self?.beginDrainTermination(exitCode: nil, error: error) }
            }
            guard !isTerminalPhase, !Task.isCancelled else { edges.cancel(); return }
            activeEdges = edges
            defer { edges.cancel(); if activeEdges === edges { activeEdges = nil } }
            if case .draining = phase { await completeDrainTermination(); return }
            if let existingError = edges.latchedProtocolError {
                await beginDrainTermination(exitCode: nil, error: existingError)
                await completeDrainTermination()
                return
            }
            do {
                let attemptedResume = resume
                let context: AirTTYConnectionRequestContext = switch trigger {
                case .reconnect: .init(source: .foreground, owner: requestContext.owner)
                case .linkReady: background
                case nil: requestContext
                }
                let openTask = Task {
                    try await self.open(resume: attemptedResume, allowRecreateOnNotFound: self.hasEverAttached, context: context)
                }
                openingTask = openTask
                let opened: any PTYHandle; let requestedSize: TerminalSize; let updatedResume: AirTTYPTYResume?
                do {
                    (opened, requestedSize, updatedResume) = try await openTask.value
                    openingTask = nil
                } catch {
                    openingTask = nil
                    throw error
                }
                #if DEBUG
                await handleBarrier?()
                #endif
                resume = updatedResume
                guard let handshake = try await attach(opened, attemptedResume: attemptedResume) else {
                    if case .draining = phase { await completeDrainTermination() }
                    return
                }
                if case .attached = phase, size != requestedSize {
                    do { try await opened.resize(size) } catch { await propagateWriteFailure(error, on: opened) }
                }
                let exitCode = try await forwardOutput(from: handshake)
                if case .draining = phase { await completeDrainTermination(); return }
                guard case .attached = phase, !Task.isCancelled, !buffer.isAborted else { return }
                if exitCode == nil, await hasUnsettledPendingClose(on: handshake) {
                    let failure = AirTTYConnError(
                        code: .daemonUnavailable,
                        message: "PTY stream ended before close verdict was received",
                        retryable: false,
                        stage: .channel
                    )
                    await beginDrainTermination(exitCode: nil, error: failure)
                    await completeDrainTermination()
                    return
                }
                await beginDrainTermination(exitCode: exitCode, error: nil)
                await completeDrainTermination()
                return
            } catch {
                guard !Task.isCancelled, !buffer.isAborted, !isTerminalPhase else { return }
                if case .draining = phase { await completeDrainTermination(); return }
                let failure = connectionError(error)
                if case .attached = phase, let active = handle,
                   await hasUnsettledPendingClose(on: active) {
                    await beginDrainTermination(exitCode: nil, error: failure)
                    await completeDrainTermination()
                    return
                }
                guard failure.code == .daemonUnavailable else {
                    await beginDrainTermination(exitCode: nil, error: failure)
                    await completeDrainTermination()
                    return
                }
                let interrupted: (any PTYHandle)? = if case .attached = phase { handle } else { nil }
                cancelPendingClose()
                await stopSessionObserver()
                if case .draining = phase { await completeDrainTermination(); return }
                guard !isTerminalPhase, !Task.isCancelled else { return }
                phase = .waiting(edges)
                do {
                    guard try await buffer.enqueue(.daemonRestarting) else { return }
                    if trigger == .reconnect, interrupted == nil {
                        guard try await buffer.enqueue(.reconnectFailed(failure)) else { return }
                    }
                } catch {
                    await beginDrainTermination(exitCode: nil, error: connectionError(error))
                    await completeDrainTermination()
                    return
                }
                if case .draining = phase { await completeDrainTermination(); return }
                let next = await edges.next()
                if case .draining = phase { await completeDrainTermination(); return }
                guard let next, !Task.isCancelled, !buffer.isAborted, !isTerminalPhase else { return }
                switch next {
                case .failure(let error):
                    await beginDrainTermination(exitCode: nil, error: error)
                    await completeDrainTermination()
                    return
                case .success(let reason):
                    trigger = reason
                }
                guard lifecycle?.whileLive({ phase = .opening }) == true else { return }
                if let interrupted {
                    if let id = interrupted.ptySessionID {
                        let latestControl = await (interrupted as? any AirTTYPTYHandshake)?.latestControlState
                        _ = await interrupted.detach()
                        resume = AirTTYPTYControlState.runningResumeOptions(
                            ptySessionID: id, resumeOffset: deliveredOffset,
                            delivered: confirmedControl, latest: latestControl
                        )
                    } else {
                        resume = nil
                    }
                }
            }
        }
        if case .draining = phase, !Task.isCancelled, !buffer.isAborted { await completeDrainTermination() }
    }

    private func attach(
        _ opened: any PTYHandle,
        attemptedResume: AirTTYPTYResume?
    ) async throws -> (any AirTTYPTYHandshake)? {
        // Adoption may already have moved queued bytes to this handle, even
        // if shutdown interrupts installation or a header blocked on L2.
        defer {
            if let handshake = opened as? any AirTTYPTYHandshake, !buffer.isAborted {
                forwardFeedback(from: handshake)
            }
        }
        await stopSessionObserver()
        if case .stopped(let shutdown) = phase {
            await shutdown.end(opened)
            return nil
        }
        if case .finished = phase {
            await (opened as? any AirTTYPTYHandshake)?.cancelAdoptedInput()
            await (opened as? any AirTTYPTYHandshake)?.abortTransport()
            return nil
        }
        if buffer.isAborted {
            await (opened as? any AirTTYPTYHandshake)?.cancelAdoptedInput()
            await opened.close()
            return nil
        }
        guard let handshake = opened as? any AirTTYPTYHandshake,
              handshake.shellGeneration > 0,
              handshake.replayUntil >= handshake.replayFrom else {
            await opened.close()
            throw AirTTYConnectionHTTP.protocolError("Invalid PTY attachment metadata")
        }

        let resumedSameSession = opened.resumed && opened.ptySessionID == attemptedResume?.ptySessionID
        if resumedSameSession {
            do {
                try monotonic.validateResume(handshake: handshake, attemptedResume: attemptedResume)
            } catch {
                await handshake.cancelAdoptedInput()
                await handshake.abortTransport()
                throw error
            }
        }

        let previous = handle
        guard lifecycle?.whileLive({ handle = opened }) == true else {
            await Shutdown.detach.end(opened)
            return nil
        }
        onInstalled?(opened.sessionID)
        // Opening can return a live reader after upgrade has already stopped
        // the previous handle. Preserve everything this reader admitted.
        if case .draining = phase { await stopHandleForDrain(opened) }
        cancelPendingClose()
        if let previous, previous.ptySessionID == nil { await previous.close() }
        // Deliver any final discard notices from the previous handle before emitting the new attachment.
        await waitForFeedback()
        guard !isTerminalPhase, !Task.isCancelled, !buffer.isAborted else {
            await handshake.cancelAdoptedInput()
            return nil
        }

        if case .opening = phase { phase = .attached }
        hasEverAttached = true; deliveredOffset = handshake.replayFrom
        confirmedControl = handshake.initialControl
        monotonic.recordAttach(handshake: handshake, resumedSameSession: resumedSameSession)
        let instanceID = opened.clientInstanceID; let attachedFlag = AirTTYDeliveryFlag()
        handoffHeaderHandleID = nil; handoffDeliveredHandleID = nil; handoffReleaseTask?.cancel(); handoffReleaseTask = nil
        let info = AirTTYTerminalAttachedInfo(
            sessionID: opened.sessionID, ptySessionID: opened.ptySessionID, route: opened.route,
            resumed: opened.resumed, replayFrom: handshake.replayFrom, replayUntil: handshake.replayUntil,
            shellGeneration: handshake.shellGeneration,
            replacedSession: (previous != nil || attemptedResume != nil) && !resumedSameSession,
            accessScope: handshake.accessScope
        )
        do {
            guard try await buffer.enqueue(.attached(info), onDelivered: { attachedFlag.markDelivered() }),
                  try await buffer.enqueue(.controlChanged(handshake.initialControl), onDelivered: { [weak self, handshake] in
                      guard attachedFlag.isDelivered else { return }
                      handshake.notifyHandoffDelivered(clientInstanceID: instanceID)
                      Task { await self?.onHandoffControlDelivered(instanceID, handshake) }
                  }) else { await handshake.cancelAdoptedInput(); return nil }
            if resumedSameSession, let attemptedResume, handshake.replayFrom > attemptedResume.resumeOffset,
               !(try await buffer.enqueue(.streamGap(resumeAt: handshake.replayFrom))) { await handshake.cancelAdoptedInput(); return nil }
            if handshake.replayFrom == handshake.replayUntil,
               !(try await buffer.enqueue(.replayEnded(at: handshake.replayUntil))) { await handshake.cancelAdoptedInput(); return nil }
        } catch {
            await handshake.cancelAdoptedInput()
            throw error
        }

        if case .attached = phase {
            handoffHeaderHandleID = instanceID
            if handoffDeliveredHandleID == instanceID { onHandoffControlDelivered(instanceID, handshake) }
            let observer = await startSessionObserver(for: opened)
            if case .attached = phase { sseObserver = observer } else { observer.cancel() }
        }
        return handshake
    }

    private func forwardFeedback(from handshake: any AirTTYPTYHandshake) {
        let previous = inputForwarder?.task
        inputForwarder = FeedbackForwarder { [weak self, buffer] in
            await previous?.value
            for await event in handshake.localFeedbackEvents {
                do { guard try await buffer.enqueue(event) else { return } }
                catch { await self?.beginDrainTermination(exitCode: nil, error: self?.connectionError(error)); return }
            }
        }
    }

    private func onHandoffControlDelivered(_ instanceID: String, _ handshake: any AirTTYPTYHandshake) {
        guard case .attached = phase, handle?.clientInstanceID == instanceID else { return }
        handoffDeliveredHandleID = instanceID
        guard handoffHeaderHandleID == instanceID else { return }
        handoffReleaseTask?.cancel()
        handoffReleaseTask = Task { [weak self, buffer] in
            let handoff = await handshake.releaseAdoptedInput()
            guard let self else { return }
            for notice in handoff.events {
                do {
                    guard await self.isCurrentAttachedHandle(clientInstanceID: instanceID, sessionID: handshake.sessionID),
                          try await buffer.enqueue(.input(notice)) else { return }
                } catch {
                    await self.beginDrainTermination(exitCode: nil, error: self.connectionError(error))
                    return
                }
            }
            if let error = handoff.error { await self.propagateWriteFailure(error, on: handshake) }
        }
    }

    private func forwardOutput(from handshake: any AirTTYPTYHandshake) async throws -> Int32? {
        var iterator = handshake.orderedEvents.makeAsyncIterator()
        while true {
            guard shouldContinueForwarding else { return nil }
            guard let reservation = await buffer.reserveCapacity() else { return nil }
            guard shouldContinueForwarding else { reservation.cancel(); return nil }
            guard let event = await iterator.next() else { reservation.cancel(); break }
            guard shouldContinueForwarding else { reservation.cancel(); return nil }
            let onDelivered: (@Sendable () -> Void)? = if case .attached = phase, case .shellReplaced(let gen) = event {
                { [handshake, id = handshake.clientInstanceID] in handshake.notifyShellReplacedDelivered(clientInstanceID: id, generation: gen) }
            } else { nil }
            guard try await buffer.commit(reservation, element: event, onDelivered: onDelivered) else { return nil }
            recordDelivered(event)
        }
        if case .draining = phase { return nil }
        guard case .attached = phase, !Task.isCancelled, !buffer.isAborted else { return nil }
        return try await handshake.waitExit()
    }

    private func recordDelivered(_ event: AirTTYTerminalEvent) {
        monotonic.recordDelivered(event)
        switch event {
        case .output(let output) where output.kind != .synthetic:
            deliveredOffset = output.offsets.upperBound
        case .streamGap(let resumeAt):
            deliveredOffset = resumeAt
        case .controlChanged(let state):
            confirmedControl = state
        case .controlDenied(_, .close):
            cancelPendingClose()
        default:
            break
        }
    }

    private func open(
        resume: AirTTYPTYResume?,
        allowRecreateOnNotFound: Bool,
        context: AirTTYConnectionRequestContext
    ) async throws -> (any PTYHandle, TerminalSize, AirTTYPTYResume?) {
        try Task.checkCancellation()
        let requestedSize = size
        do {
            return (try await openHandle(size: requestedSize, resume: resume, context: context), requestedSize, resume)
        } catch let error as AirTTYConnError
            where error.code == .sessionNotFound && resume != nil && allowRecreateOnNotFound {
            try Task.checkCancellation()
            confirmedControl = nil
            let nextSize = size
            return (try await openHandle(size: nextSize, resume: nil, context: context), nextSize, nil)
        }
    }

    /// A cold resume needs a source for future recovery, without reading it on attach.
    private func openHandle(size: TerminalSize, resume: AirTTYPTYResume?, context: AirTTYConnectionRequestContext) async throws -> any PTYHandle {
        guard lifecycle?.whileLive() == true else { throw CancellationError() }
        if let deferred = service as? any AirTTYDeferredHandoffService {
            return try await deferred.openPTYForAttachment(
                target, size: size, term: term, name: name, labels: labels,
                resume: resume, interactive: true, credentialSource: credentialSource, requestContext: context
            )
        }
        return try await service.openPTY(
            target, size: size, term: term, name: name, labels: labels,
            resume: resume, interactive: true, credentialSource: credentialSource, requestContext: context
        )
    }

    private func startSessionObserver(for opened: any PTYHandle) async -> Task<Void, Never> {
        let clientInstanceID = opened.clientInstanceID
        let sessionID = opened.sessionID
        let stream = await service.events.latestSession(sessionID)
        return Task { [weak self, buffer] in
            var tracker = AirTTYAttachmentSessionStateTracker()
            for await snapshot in stream {
                guard !Task.isCancelled, let self else { return }
                guard await self.isCurrentAttachedHandle(clientInstanceID: clientInstanceID, sessionID: sessionID) else { return }
                guard let derived = tracker.apply(snapshot) else { continue }
                guard await self.isCurrentAttachedHandle(clientInstanceID: clientInstanceID, sessionID: sessionID) else { return }
                do { guard try await buffer.enqueue(derived) else { return } }
                catch { await self.beginDrainTermination(exitCode: nil, error: self.connectionError(error)); return }
            }
        }
    }

    func stopSessionObserver() async { sseObserver?.cancel(); await sseObserver?.value; sseObserver = nil }

    private func isCurrentAttachedHandle(clientInstanceID: String, sessionID: String) -> Bool {
        guard case .attached = phase, let handle else { return false }
        return handle.clientInstanceID == clientInstanceID && handle.sessionID == sessionID
    }

    private func connectionError(_ error: any Error) -> AirTTYConnError {
        (error as? AirTTYConnError) ?? AirTTYConnError(code: .internal, message: error.localizedDescription)
    }
}
