import Foundation

actor AirTTYPTYActivity {
    enum HostCloseAction: Sendable { case send(requestID: String), alreadyPending(requestID: String), stopped }
    private enum InputState { case open, awaitingReplacement, closed }
    private struct StagedChunk { let data: Data; let generation: UInt64; let revocationSeq: UInt64 }

    private struct HandoffState {
        var isUnreleased = true; var chunks: ArraySlice<StagedChunk> = []
        var stagedBytes = 0; var flushedBytes = 0; var directNotices: [AirTTYPTYInputEvent] = []
        mutating func retireFirst(flushed: Bool) {
            let count = chunks.removeFirst().data.count
            stagedBytes -= count; if flushed { flushedBytes += count }
        }
    }

    private struct InputWaiter { let id: UUID; let continuation: CheckedContinuation<Bool, Never> }
    enum SendOutcome: Sendable { case sent, staleGeneration, permissionRevoked, discarded }
    struct ResizeAuth: Sendable { let revocationSeq: UInt64; let token: TerminalWriteToken }
    private enum InputDisposition { case sent(bytes: Int), discarded(bytes: Int), skipped }

    private static let inputLimit = 64 * 1024
    private static let writeChunk = 32 * 1024
    private static let defaultWriteFailureGrace: Duration = .milliseconds(150)

    let sessionID: String
    let deliveryGate: AirTTYPTYDeliveryGate
    private let deliveryMode: AirTTYPTYDeliveryMode
    private let wire: AirTTYHTTPResponse
    private let events: ConnectionEventStore
    private let canResume: Bool
    private let feedback: AirTTYInputFeedbackBuffer
    private let readHooks: AirTTYPTYReadHooks?
    private let writeFailureGrace: Duration
    var splitter: AirTTYPTYFrameSplitter
    var writableShellGeneration: UInt64
    var ackedShellGeneration: UInt64
    var permissionRevocationSeq: UInt64
    private var pendingGeneration: UInt64?
    private var pending = Data()
    private var handoffState = HandoffState()
    private var phase: AirTTYSessionPhase?
    private var stateRevision: UInt64?
    private var failure: AirTTYConnError?
    private var writeFailure: AirTTYConnError?
    private var writeFailureGraceTask: Task<Void, Never>?
    private var closeTracker = AirTTYPTYCloseTracker()
    private var writingInput = false
    private var inputWaiters: [InputWaiter] = []
    private var writeTail: Task<SendOutcome, any Error>?
    private var writeID = 0
    private var inputState = InputState.open
    var stopped: Bool { inputState != .open }
    var offset: UInt64 { splitter.offset }
    var currentShellGeneration: UInt64 { writableShellGeneration }
    var isGenerationAcked: Bool { ackedShellGeneration == writableShellGeneration }
    var controlState: AirTTYPTYControlState { splitter.controlState }
    var canWrite: Bool { splitter.controlState.canWrite }
    private var isQueueing: Bool { phase == .connecting || phase == .reconnecting }

    init(
        wire: AirTTYHTTPResponse, clientInstanceID: String, sessionID: String, events: ConnectionEventStore,
        session: AirTTYPTYSessionControlMessage, deliveryMode: AirTTYPTYDeliveryMode,
        feedback: AirTTYInputFeedbackBuffer, readHooks: AirTTYPTYReadHooks? = nil,
        writeFailureGrace: Duration = AirTTYPTYActivity.defaultWriteFailureGrace
    ) throws {
        self.wire = wire; self.sessionID = sessionID; self.events = events; self.deliveryMode = deliveryMode
        self.deliveryGate = AirTTYPTYDeliveryGate(clientInstanceID: clientInstanceID)
        self.canResume = session.ptySessionId != nil
        self.splitter = try AirTTYPTYFrameSplitter(session: session)
        self.permissionRevocationSeq = session.control.canWrite ? 0 : 1
        self.writableShellGeneration = session.shellGeneration; self.ackedShellGeneration = session.shellGeneration
        self.feedback = feedback; self.readHooks = readHooks; self.writeFailureGrace = writeFailureGrace
    }

    func sessionChanged(_ observation: AirTTYSessionObservation) {
        guard !stopped, let snapshot = observation.snapshot,
              stateRevision.map({ observation.revision > $0 }) ?? true else { return }
        stateRevision = observation.revision
        switch snapshot.state.phase {
        case .connecting: if phase != nil { phase = .connecting }
        case .reconnecting: phase = .reconnecting
        case .connected: phase = .connected; discardPending()
        case .failed, .closed: break
        }
    }

    private func emit(_ event: AirTTYPTYLocalFeedback) { _ = feedback.yield(event) }

    func write(_ data: Data, canQueue: Bool = true, forGeneration: UInt64? = nil) async throws -> Bool {
        guard !data.isEmpty else { return false }
        if inputState == .closed { try ensureWritable() }
        guard forGeneration == nil || forGeneration == writableShellGeneration else {
            emit(.input(.discarded(bytes: data.count)))
            return false
        }
        guard canWrite else {
            let reason = Self.writeDeniedReason(for: controlState)
            if deliveryMode == .directP1 { throw Self.permissionDeniedError(reason) }
            emit(.controlDenied(reason: reason))
            return false
        }
        let generation = forGeneration ?? writableShellGeneration
        guard ackedShellGeneration == writableShellGeneration else {
            if canQueue { emit(.input(.discarded(bytes: data.count))) }
            return false
        }
        let revocationSeq = permissionRevocationSeq

        // Clause 3: Unconditional handoff barrier — stage Q40-eligible normal input non-blockingly;
        // writeImmediately never queues and returns false while unreleased.
        if handoffState.isUnreleased, !deliveryGate.isHandoffDelivered {
            guard canQueue else { return false }
            stageNewInputDuringHandoff(data, generation: generation, revocationSeq: revocationSeq)
            return false
        }

        guard await acquireInputLane(cancellable: true) else { throw CancellationError() }
        defer { endInput() }
        if Task.isCancelled { throw CancellationError() }
        if handoffState.isUnreleased { _ = await flushHandoffLocked() }
        switch try await deliverInput(data, canQueue: canQueue, generation: generation, revocationSeq: revocationSeq) {
        case .sent: return true
        case .discarded(let bytes): emit(.input(.discarded(bytes: bytes))); return false
        case .skipped: return false
        }
    }

    /// Unified input re-validation & delivery across normal writes, immediate writes, and queueing (Clauses 1–4).
    private func deliverInput(
        _ data: Data, canQueue: Bool, generation: UInt64, revocationSeq: UInt64
    ) async throws -> InputDisposition {
        try Task.checkCancellation()
        sessionChanged(await events.observation(sessionID))
        if inputState == .closed { return .discarded(bytes: data.count) }
        guard generation == writableShellGeneration, ackedShellGeneration == writableShellGeneration,
              canWrite, permissionRevocationSeq == revocationSeq else {
            return .discarded(bytes: data.count)
        }
        if handoffState.isUnreleased {
            guard canQueue else { return .skipped }
            stageNewInputDuringHandoff(data, generation: generation, revocationSeq: revocationSeq)
            return .skipped
        }
        if inputState == .awaitingReplacement || (inputState == .open && isQueueing) {
            guard canQueue else { return .skipped }
            enqueuePending(data, generation: generation)
            return .skipped
        }
        try ensureWritable()
        switch try await sendData(data, generation: generation, revocationSeq: revocationSeq) {
        case .sent: return .sent(bytes: data.count)
        case .staleGeneration, .permissionRevoked, .discarded: return .discarded(bytes: data.count)
        }
    }

    private func stageNewInputDuringHandoff(_ data: Data, generation: UInt64, revocationSeq: UInt64) {
        guard handoffState.isUnreleased else { return }
        let existing = handoffState.stagedBytes + pending.count
        let available = max(0, Self.inputLimit - existing)
        if available > 0 {
            handoffState.chunks.append(StagedChunk(data: Data(data.prefix(available)), generation: generation, revocationSeq: revocationSeq))
            handoffState.stagedBytes += min(data.count, available)
            emit(.input(.queued(totalBytes: existing + min(data.count, available))))
        }
        if data.count > available { emit(.input(.queueFull(rejectedBytes: data.count - available))) }
        readHooks?.onHandoffStaged?(handoffState.stagedBytes)
    }

    // Publish acceptance in the same actor turn that takes ownership of the bytes.
    private func enqueuePending(_ data: Data, generation: UInt64) {
        let available = max(0, Self.inputLimit - pending.count - handoffState.stagedBytes)
        if available > 0 {
            if pending.isEmpty { pendingGeneration = generation }
            pending.append(data.prefix(available))
            emit(.input(.queued(totalBytes: pending.count)))
        }
        if data.count > available { emit(.input(.queueFull(rejectedBytes: data.count - available))) }
    }

    private func acquireInputLane(cancellable: Bool) async -> Bool {
        if cancellable && Task.isCancelled { return false }
        if !writingInput { writingInput = true; return true }
        let waiterID = UUID()
        let enqueueWaiter: (CheckedContinuation<Bool, Never>) -> Void = { continuation in
            if cancellable && Task.isCancelled { continuation.resume(returning: false); return }
            if !self.writingInput { self.writingInput = true; continuation.resume(returning: true); return }
            self.inputWaiters.append(InputWaiter(id: waiterID, continuation: continuation))
            self.readHooks?.onInputLaneWaitEnter?()
        }
        if !cancellable { return await withCheckedContinuation(enqueueWaiter) }
        return await withTaskCancellationHandler {
            await withCheckedContinuation(enqueueWaiter)
        } onCancel: { Task { await self.cancelInputWaiter(waiterID) } }
    }

    private func cancelInputWaiter(_ id: UUID) {
        guard let index = inputWaiters.firstIndex(where: { $0.id == id }) else { return }
        inputWaiters.remove(at: index).continuation.resume(returning: false)
    }

    private func endInput() {
        if !inputWaiters.isEmpty { inputWaiters.removeFirst().continuation.resume(returning: true) }
        else { writingInput = false }
    }

    private func pumpInputWaiters() {
        guard !writingInput, !inputWaiters.isEmpty else { return }
        writingInput = true; inputWaiters.removeFirst().continuation.resume(returning: true)
    }

    func canAdoptInitialInput(generation: UInt64) -> Bool {
        !stopped && permissionRevocationSeq == 0 && canWrite && writableShellGeneration == generation && ackedShellGeneration == generation
    }

    func relinquish(resuming generation: UInt64?, finishImmediately: Bool = false) -> Data? {
        deliveryGate.cancel(); inputState = .closed; cancelWriteFailureGrace()
        settleHandoff(releaseHandoff: true)
        pumpInputWaiters()
        guard !pending.isEmpty else { feedback.finish(); return nil }
        guard let generation, canWrite, pendingGeneration == generation else {
            discardPending(); feedback.finish(); return nil
        }
        let bytes = pending; pending = Data(); pendingGeneration = nil
        if finishImmediately { feedback.finish() }
        return bytes
    }

    /// Stages adopted input at the head of the unconditional handoff FIFO barrier.
    func stageAdoptedInput(_ bytes: Data, generation: UInt64) -> Bool {
        guard !bytes.isEmpty else { return true }
        guard canAdoptInitialInput(generation: generation),
              handoffState.isUnreleased else { return false }
        handoffState.chunks.insert(StagedChunk(data: bytes, generation: generation, revocationSeq: 0), at: handoffState.chunks.startIndex)
        handoffState.stagedBytes += bytes.count
        return true
    }

    /// Direct P1 release called unconditionally by `adopt` before `openPTY` returns (Clause 3).
    func releaseHandoffForDirectCaller() async -> (events: [AirTTYPTYInputEvent], error: (any Error)?) {
        deliveryGate.markHandoffDelivered(clientInstanceID: deliveryGate.clientInstanceID)
        _ = await acquireInputLane(cancellable: false)
        defer { endInput() }
        let error = await flushHandoffLocked()
        defer { handoffState.directNotices.removeAll() }
        return (handoffState.directNotices, error)
    }

    /// Attachment handoff release invoked ONLY after L2 consumer dequeues `.attached` & initial `.controlChanged`.
    func releaseHandoffForAttachment() async -> (events: [AirTTYPTYInputEvent], error: (any Error)?) {
        guard deliveryGate.isHandoffDelivered else { return ([], nil) }
        _ = await acquireInputLane(cancellable: false)
        defer { endInput() }
        return ([], await flushHandoffLocked())
    }

    private func flushHandoffLocked() async -> (any Error)? {
        guard deliveryGate.isHandoffDelivered, handoffState.isUnreleased else { return nil }
        handoffState.isUnreleased = false
        guard !handoffState.chunks.isEmpty else { return nil }
        defer { settleHandoff(releaseHandoff: true) }
        sessionChanged(await events.observation(sessionID))
        while let chunk = handoffState.chunks.first {
            guard inputState != .closed, canWrite, chunk.revocationSeq == permissionRevocationSeq,
                  chunk.generation == writableShellGeneration, ackedShellGeneration == writableShellGeneration else { break }
            if inputState == .awaitingReplacement || isQueueing {
                handoffState.retireFirst(flushed: false)
                enqueuePending(chunk.data, generation: chunk.generation)
                continue
            }
            do {
                let outcome = try await sendData(
                    chunk.data, generation: chunk.generation, revocationSeq: chunk.revocationSeq, isHandoff: true
                )
                guard case .sent = outcome else { break }
            } catch { return error }
        }
        return nil
    }

    func cancelAdoptedInput() {
        deliveryGate.cancel()
        settleHandoff(releaseHandoff: true)
        pumpInputWaiters()
    }

    func finishTransfer(_ notices: [AirTTYPTYInputEvent] = []) { for notice in notices { emit(.input(notice)) }; feedback.finish() }

    private func settleHandoff(releaseHandoff: Bool) {
        if releaseHandoff { handoffState.isUnreleased = false }
        let sent = handoffState.flushedBytes, unsent = handoffState.stagedBytes
        handoffState.chunks = []
        handoffState.flushedBytes = 0
        handoffState.stagedBytes = 0
        func deliver(_ event: AirTTYPTYInputEvent) {
            if deliveryMode == .directP1 { handoffState.directNotices.append(event) }
            else { emit(.input(event)) }
        }
        if sent > 0 { deliver(.flushed(bytes: sent)) }
        if unsent > 0 { deliver(.discarded(bytes: unsent)) }
    }

    private func discardAllUnsentInput(releaseHandoff: Bool) {
        settleHandoff(releaseHandoff: releaseHandoff)
        discardPending()
    }

    func beginStop(preservePending: Bool) -> Bool {
        // Once relinquished, finishTransfer owns the final notice, including
        // a failed adoption racing with an explicit detach.
        guard inputState != .closed else { return false }
        let wasOpen = inputState == .open
        deliveryGate.cancel(); cancelWriteFailureGrace()
        if preservePending && canResume {
            settleHandoff(releaseHandoff: true)
            if wasOpen { inputState = .awaitingReplacement }
        } else {
            inputState = .closed; discardAllUnsentInput(releaseHandoff: true); feedback.finish()
        }
        pumpInputWaiters()
        return wasOpen
    }

    func streamEnded(failure: AirTTYConnError? = nil) {
        guard !stopped else { return }
        self.failure = failure
        _ = beginStop(preservePending: failure?.code == .daemonUnavailable)
    }

    func release() { if !stopped { _ = beginStop(preservePending: false) } }
    func hasPendingInput() -> Bool { !pending.isEmpty || handoffState.stagedBytes > 0 }
    func beginHostClose() -> HostCloseAction {
        guard !stopped else { return .stopped }
        switch closeTracker.begin() {
        case .start(let id): return .send(requestID: id)
        case .alreadyPending(let id): return .alreadyPending(requestID: id)
        }
    }
    func clearPendingHostCloseOnSendFailure() { closeTracker.clearOnStop() }
    func acceptHostExit() { closeTracker.markHostExitAccepted(); readHooks?.onCloseVerdictAccepted?(nil); streamEnded() }
    func hasAcceptedHostCloseVerdict(for requestID: String) -> Bool { closeTracker.hasAcceptedVerdict(for: requestID) }
    func noteTransportWriteFailure(_ error: AirTTYConnError) {
        guard !stopped, writeFailure == nil else { return }
        writeFailure = error; let duration = writeFailureGrace; let wire = self.wire
        writeFailureGraceTask = Task { do { try await Task.sleep(for: duration); wire.close() } catch {} }
    }
    func consumeWriteFailure() -> AirTTYConnError? { cancelWriteFailureGrace(); return writeFailure }
    private func cancelWriteFailureGrace() { writeFailureGraceTask?.cancel(); writeFailureGraceTask = nil }
    private func discardPending() {
        guard !pending.isEmpty else { return }
        emit(.input(.discarded(bytes: pending.count))); pending.removeAll(keepingCapacity: true); pendingGeneration = nil
    }
    private func reconcileControlState(wasWritable: Bool) {
        guard !canWrite else { return }
        if wasWritable { permissionRevocationSeq &+= 1 }
        discardAllUnsentInput(releaseHandoff: false)
    }
    private func beginShellGenerationFreeze(_ newGeneration: UInt64) {
        writableShellGeneration = newGeneration; discardAllUnsentInput(releaseHandoff: false)
    }

    /// Sends `ackShellGeneration` after delivery & Q40 disposal, unlocking ONLY up to `generation` (Clause 2).
    func acknowledgeShellGeneration(_ generation: UInt64) async throws {
        guard !stopped, !deliveryGate.isCancelled else { return }
        guard generation <= writableShellGeneration, generation > ackedShellGeneration else { return }
        let ack = AirTTYPTYAckShellGenerationControlMessage(shellGeneration: generation)
        try await sendControl(AirTTYPTYFrame.control, try AirTTYConnectionJSON.makeEncoder().encode(ack))
        if generation > ackedShellGeneration { ackedShellGeneration = generation }
    }

    func handleData(_ payload: Data) throws -> [AirTTYTerminalEvent] {
        guard !stopped else { return [] }
        return try splitter.splitData(payload)
    }

    func handleControl(_ message: AirTTYPTYControlMessage) async throws -> [AirTTYTerminalEvent] {
        guard !stopped else { return [] }
        switch message {
        case .session: throw AirTTYConnectionHTTP.protocolError("Duplicate PTY session metadata")
        case .ackShellGeneration: throw AirTTYConnectionHTTP.protocolError("Unexpected PTY ackShellGeneration frame")
        case .closeDenied(let denied):
            guard closeTracker.resolveDenied(requestID: denied.requestID) == .matched else { return [] }
            readHooks?.onCloseVerdictAccepted?(denied.requestID)
            return [.controlDenied(reason: denied.reason, kind: .close)]
        case .route(let route): return splitter.applyRoute(route.route)
        case .outputGeneration(let generation): try splitter.applyOutputGeneration(generation); return []
        case .outputSize(let size): return try splitter.applyOutputSize(size)
        case .replayBoundary(let boundary):
            guard boundary.shellGeneration >= writableShellGeneration else {
                throw AirTTYConnectionHTTP.protocolError("PTY replay boundary shell generation regressed")
            }
            let wasWritable = canWrite; var events = try splitter.applyReplayBoundary(boundary)
            reconcileControlState(wasWritable: wasWritable)
            if boundary.shellGeneration > writableShellGeneration {
                beginShellGenerationFreeze(boundary.shellGeneration)
                events.append(.shellReplaced(generation: boundary.shellGeneration))
            }
            return events
        case .managed(let payload) where payload.type == .shellReplaced:
            guard let generation = payload.shellGeneration, generation > writableShellGeneration else {
                throw AirTTYConnectionHTTP.protocolError("Missing or invalid replacement PTY shell generation")
            }
            beginShellGenerationFreeze(generation); return [.shellReplaced(generation: generation)]
        case .managed(let payload) where payload.type == .inputDropped:
            guard let bytes = payload.bytes, bytes > 0 else {
                throw AirTTYConnectionHTTP.protocolError("Missing or invalid dropped input byte count")
            }
            if deliveryMode == .directP1 { emit(.input(.discarded(bytes: bytes))) }
            return [.input(.discarded(bytes: bytes))]
        case .managed(let payload) where payload.type == .overflowReset:
            guard let base = payload.baseOffset, let recovery = payload.recoveryBytes, recovery >= 0 else {
                throw AirTTYConnectionHTTP.protocolError("Missing or invalid PTY overflow metadata")
            }
            return try splitter.applyOverflowReset(baseOffset: base, recoveryBytes: recovery)
        case .managed(let payload) where payload.type == .presenceUpdate:
            let wasWritable = canWrite; let events = try splitter.applyPresenceUpdate(payload)
            reconcileControlState(wasWritable: wasWritable); return events
        case .managed(let payload) where payload.type == .controlDenied:
            let wasWritable = canWrite; let events = try splitter.applyControlDenied(payload)
            reconcileControlState(wasWritable: wasWritable); return events
        case .error(let terminal):
            _ = try AirTTYTerminalEvent.ended(exitCode: nil, error: terminal.error).validatedBufferedByteCost()
            throw terminal.error
        case .managed: return []
        }
    }

    func sendControl(_ type: UInt8, _ payload: Data = Data()) async throws {
        try ensureWritable(); _ = try await send(AirTTYStreamFrame.encode(type, payload), frameType: type, payload: payload)
    }

    func claimControl(_ claim: AirTTYControlClaim, size: TerminalSize) async throws -> Bool {
        guard !stopped, !deliveryGate.isCancelled, deliveryGate.isHandoffDelivered,
              claim.matches(sessionID, deliveryGate.clientInstanceID, writableShellGeneration,
                            replayLeg: splitter.replayLeg, arbitrationEpoch: splitter.arbitrationEpoch,
                            hasObservedOtherController: splitter.hasObservedOtherController) else { return false }
        let payload = try claim.payload(size)
        let bytes = AirTTYStreamFrame.encode(AirTTYPTYFrame.control, payload)
        return try await send(bytes, frameType: AirTTYPTYFrame.control, payload: payload, claim: claim) == .sent
    }

    private func sendData(
        _ bytes: Data, generation: UInt64, revocationSeq: UInt64, isHandoff: Bool = false
    ) async throws -> SendOutcome {
        var framed = Data()
        for start in stride(from: bytes.startIndex, to: bytes.endIndex, by: Self.writeChunk) {
            framed.append(AirTTYStreamFrame.encode(AirTTYPTYFrame.data, bytes[start..<min(start + Self.writeChunk, bytes.endIndex)]))
        }
        return try await send(
            framed, frameType: AirTTYPTYFrame.data, payload: bytes,
            generation: generation, revocationSeq: revocationSeq, isHandoff: isHandoff
        )
    }

    @discardableResult
    func send(
        _ bytes: Data, frameType: UInt8, payload: Data, generation: UInt64? = nil, revocationSeq: UInt64? = nil,
        isHandoff: Bool = false, claim: AirTTYControlClaim? = nil, resizeAuth: ResizeAuth? = nil
    ) async throws -> SendOutcome {
        let previous = writeTail; writeID &+= 1; let id = writeID; let onBeforeWrite = readHooks?.onBeforeWireWrite
        let task = Task { [wire] in
            _ = try await previous?.value; try Task.checkCancellation()
            if let onBeforeWrite { await onBeforeWrite(frameType, payload) }
            if let claim {
                guard !stopped, !deliveryGate.isCancelled,
                      claim.matches(sessionID, deliveryGate.clientInstanceID, writableShellGeneration,
                                    replayLeg: splitter.replayLeg, arbitrationEpoch: splitter.arbitrationEpoch,
                                    hasObservedOtherController: splitter.hasObservedOtherController)
                else { return SendOutcome.discarded }
            }
            if let resizeAuth {
                guard canSendResize(resizeAuth) else { return SendOutcome.permissionRevoked }
            }
            if let generation {
                guard !Task.isCancelled, inputState == .open, !handoffState.isUnreleased else { return SendOutcome.discarded }
                guard generation == writableShellGeneration, ackedShellGeneration == writableShellGeneration else { return SendOutcome.staleGeneration }
                guard canWrite, revocationSeq.map({ $0 == permissionRevocationSeq }) ?? true else { return SendOutcome.permissionRevoked }
            }
            try await wire.write(bytes)
            if isHandoff, !handoffState.chunks.isEmpty { handoffState.retireFirst(flushed: true) }
            return SendOutcome.sent
        }
        writeTail = task; defer { if id == writeID { writeTail = nil } }
        do {
            let outcome = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            if isHandoff, case .sent = outcome { await readHooks?.onHandoffWriteResult?(true) }
            return outcome
        } catch {
            if isHandoff { await readHooks?.onHandoffWriteResult?(false) }
            let mapped = AirTTYConnectionHTTP.connectionError(error)
            if let connError = mapped as? AirTTYConnError, connError.code != .invalidRequest { noteTransportWriteFailure(connError) }
            throw mapped
        }
    }

    private func ensureWritable() throws { if let failure { throw failure }; guard !stopped else { throw CancellationError() } }
}
