import Foundation

actor AirTTYPTYActivity {
    private enum InputState {
        case open
        case awaitingReplacement
        case closed
    }

    private static let inputLimit = 64 * 1024
    private static let writeChunk = 32 * 1024

    let sessionID: String
    private let wire: AirTTYHTTPResponse
    private let events: ConnectionEventStore
    private let canResume: Bool
    private let notices: AsyncStream<AirTTYPTYInputEvent>.Continuation
    private var shellGeneration: UInt64
    private var pendingGeneration: UInt64?
    private var pending = Data()
    private var recoveryBytes = 0
    private var phase: AirTTYSessionPhase?
    private var stateRevision: UInt64?
    private var failure: AirTTYConnError?
    private var writingInput = false
    private var inputWaiters: [CheckedContinuation<Void, Never>] = []
    private var writeTail: Task<Bool, any Error>?
    private var writeID = 0
    private var inputState = InputState.open
    var stopped: Bool { inputState != .open }
    private(set) var offset: UInt64

    init(
        wire: AirTTYHTTPResponse,
        sessionID: String,
        events: ConnectionEventStore,
        canResume: Bool,
        offset: UInt64,
        shellGeneration: UInt64,
        notices: AsyncStream<AirTTYPTYInputEvent>.Continuation
    ) {
        self.wire = wire
        self.sessionID = sessionID
        self.events = events
        self.canResume = canResume
        self.offset = offset
        self.shellGeneration = shellGeneration
        self.notices = notices
    }

    func sessionChanged(_ observation: AirTTYSessionObservation) {
        guard !stopped, let snapshot = observation.snapshot,
              stateRevision.map({ observation.revision > $0 }) ?? true else { return }
        stateRevision = observation.revision
        let state = snapshot.state
        switch state.phase {
        case .connecting:
            // The initial wire handshake already has a route. SSE can publish
            // that same route while its initial state still says connecting.
            if phase != nil { phase = .connecting }
        case .reconnecting:
            phase = .reconnecting
        case .connected:
            phase = .connected
            discardPending()
        case .failed, .closed:
            // The stream determines when this attachment ends.
            break
        }
    }

    private var isQueueing: Bool { phase == .connecting || phase == .reconnecting }

    func write(_ data: Data, canQueue: Bool = true, forGeneration: UInt64? = nil) async throws -> Bool {
        guard !data.isEmpty else { return false }
        let generation = forGeneration ?? shellGeneration
        await beginInput()
        defer { endInput() }
        try Task.checkCancellation()
        sessionChanged(await events.observation(sessionID))
        // A shellReplaced frame may have arrived while waiting for the input lane or SSE.
        guard generation == shellGeneration else {
            notices.yield(.discarded(bytes: data.count))
            return false
        }
        if inputState == .awaitingReplacement || (inputState == .open && isQueueing) {
            guard canQueue else { return false }
            let available = Self.inputLimit - pending.count
            if available > 0 {
                if pending.isEmpty { pendingGeneration = generation }
                pending.append(data.prefix(available))
                notices.yield(.queued(totalBytes: pending.count))
            }
            if data.count > available {
                notices.yield(.queueFull(rejectedBytes: data.count - available))
            }
            return false
        }
        try ensureWritable()
        let sent = try await sendData(data, generation: generation)
        if !sent { notices.yield(.discarded(bytes: data.count)) }
        return sent
    }

    private func beginInput() async {
        if writingInput {
            await withCheckedContinuation { inputWaiters.append($0) }
        } else {
            writingInput = true
        }
    }

    private func endInput() {
        if inputWaiters.isEmpty {
            writingInput = false
        } else {
            inputWaiters.removeFirst().resume()
        }
    }

    func relinquish(resuming generation: UInt64?) -> Data? {
        inputState = .closed
        guard let generation, pendingGeneration == generation else {
            discardPending()
            notices.finish()
            return nil
        }
        let bytes = pending
        pending = Data()
        pendingGeneration = nil
        return bytes
    }

    func finishTransfer(_ notice: AirTTYPTYInputEvent?) {
        if let notice { notices.yield(notice) }
        notices.finish()
    }

    func beginStop(preservePending: Bool) -> Bool {
        let wasOpen = inputState == .open
        if preservePending && canResume {
            if wasOpen { inputState = .awaitingReplacement }
        } else {
            inputState = .closed
            discardPending()
            notices.finish()
        }
        return wasOpen
    }

    func streamEnded(failure: AirTTYConnError? = nil) {
        guard !stopped else { return }
        self.failure = failure
        _ = beginStop(preservePending: failure?.code == .daemonUnavailable)
    }

    func release() {
        if !stopped { _ = beginStop(preservePending: false) }
    }

    func hasPendingInput() -> Bool { !pending.isEmpty }

    private func discardPending() {
        guard !pending.isEmpty else { return }
        notices.yield(.discarded(bytes: pending.count))
        pending.removeAll(keepingCapacity: true)
        pendingGeneration = nil
    }

    func count(_ bytes: Int) throws -> Bool {
        guard !stopped else { return false }
        let skipped = min(bytes, recoveryBytes)
        recoveryBytes -= skipped
        let (value, overflow) = offset.addingReportingOverflow(UInt64(bytes - skipped))
        guard !overflow else { throw AirTTYConnectionHTTP.protocolError("PTY output offset overflow") }
        offset = value
        return true
    }

    func control(_ message: AirTTYPTYControlMessage) throws {
        switch message {
        case .session:
            throw AirTTYConnectionHTTP.protocolError("Duplicate PTY session metadata")
        case .managed(let message) where message.type == .shellReplaced:
            guard let generation = message.shellGeneration, generation > shellGeneration else {
                throw AirTTYConnectionHTTP.protocolError("Missing or invalid replacement PTY shell generation")
            }
            // The SSE connection may still be catching up with the PTY stream.
            discardPending()
            shellGeneration = generation
        case .managed(let message) where message.type == .inputDropped:
            guard let bytes = message.bytes, bytes > 0 else {
                throw AirTTYConnectionHTTP.protocolError("Missing or invalid dropped input byte count")
            }
            notices.yield(.discarded(bytes: bytes))
        case .managed(let message) where message.type == .overflowReset:
            guard let base = message.baseOffset, let recovery = message.recoveryBytes, recovery >= 0 else {
                throw AirTTYConnectionHTTP.protocolError("Missing or invalid PTY overflow metadata")
            }
            offset = max(offset, base)
            recoveryBytes = recovery
        case .error(let terminal):
            throw terminal.error
        case .route, .managed:
            break
        }
    }

    func sendControl(_ type: UInt8, _ payload: Data = Data()) async throws {
        try ensureWritable()
        try await send(AirTTYStreamFrame.encode(type, payload))
    }

    private func sendData(_ bytes: Data, generation: UInt64) async throws -> Bool {
        var framed = Data()
        for start in stride(from: bytes.startIndex, to: bytes.endIndex, by: Self.writeChunk) {
            let end = min(start + Self.writeChunk, bytes.endIndex)
            framed.append(AirTTYStreamFrame.encode(AirTTYPTYFrame.data, bytes[start..<end]))
        }
        return try await send(framed, generation: generation)
    }

    @discardableResult
    private func send(_ bytes: Data, generation: UInt64? = nil) async throws -> Bool {
        let previous = writeTail
        writeID &+= 1
        let id = writeID
        let task = Task { [wire] in
            _ = try await previous?.value
            try Task.checkCancellation()
            // A control frame may have held the wire across another shell change.
            if let generation, generation != shellGeneration { return false }
            try await wire.write(bytes)
            return true
        }
        writeTail = task
        defer { if id == writeID { writeTail = nil } }
        do {
            return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            throw AirTTYConnectionHTTP.connectionError(error)
        }
    }

    private func ensureWritable() throws {
        if let failure { throw failure }
        guard !stopped else { throw CancellationError() }
    }
}
