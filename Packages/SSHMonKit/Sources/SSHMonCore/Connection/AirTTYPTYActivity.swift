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
    private var pending = Data()
    private var recoveryBytes = 0
    private var phase: AirTTYSessionPhase?
    private var stateRevision: UInt64?
    private var failure: AirTTYConnError?
    private var writingInput = false
    private var inputWaiters: [CheckedContinuation<Void, Never>] = []
    private var writeTail: Task<Void, any Error>?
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
        notices: AsyncStream<AirTTYPTYInputEvent>.Continuation
    ) {
        self.wire = wire
        self.sessionID = sessionID
        self.events = events
        self.canResume = canResume
        self.offset = offset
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

    func write(_ data: Data, canQueue: Bool = true) async throws -> Bool {
        guard !data.isEmpty else { return false }
        await beginInput()
        defer { endInput() }
        try Task.checkCancellation()
        sessionChanged(await events.observation(sessionID))
        if inputState == .awaitingReplacement || (inputState == .open && isQueueing) {
            guard canQueue else { return false }
            let available = Self.inputLimit - pending.count
            if available > 0 {
                pending.append(data.prefix(available))
                notices.yield(.queued(totalBytes: pending.count))
            }
            if data.count > available {
                notices.yield(.queueFull(rejectedBytes: data.count - available))
            }
            return false
        }
        try ensureWritable()
        try await sendData(data)
        return true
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

    func replay(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        try ensureWritable()
        try await sendData(data)
    }

    func relinquish(toSameSession: Bool) -> Data {
        inputState = .closed
        guard toSameSession else {
            discardPending()
            notices.finish()
            return Data()
        }
        let bytes = pending
        pending = Data()
        return bytes
    }

    func finishTransfer(bytes: Int, sent: Bool) {
        if bytes > 0 {
            notices.yield(sent ? .flushed(bytes: bytes) : .discarded(bytes: bytes))
        }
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
        case .managed(let message) where message.type == .overflowReset:
            offset = max(offset, message.baseOffset ?? 0)
            recoveryBytes = max(0, message.recoveryBytes ?? 0)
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

    private func sendData(_ bytes: Data) async throws {
        var framed = Data()
        for start in stride(from: bytes.startIndex, to: bytes.endIndex, by: Self.writeChunk) {
            let end = min(start + Self.writeChunk, bytes.endIndex)
            framed.append(AirTTYStreamFrame.encode(AirTTYPTYFrame.data, bytes[start..<end]))
        }
        try await send(framed)
    }

    private func send(_ bytes: Data) async throws {
        let previous = writeTail
        writeID &+= 1
        let id = writeID
        let task = Task { [wire] in
            try await previous?.value
            try Task.checkCancellation()
            try await wire.write(bytes)
        }
        writeTail = task
        defer { if id == writeID { writeTail = nil } }
        do {
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
        } catch {
            throw AirTTYConnectionHTTP.connectionError(error)
        }
    }

    private func ensureWritable() throws {
        if let failure { throw failure }
        guard !stopped else { throw CancellationError() }
    }
}
