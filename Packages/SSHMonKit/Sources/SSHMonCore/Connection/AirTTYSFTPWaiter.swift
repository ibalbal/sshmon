import Foundation

struct AirTTYSFTPEventCheckpoint: Sendable {
    let epoch: String
    let subscription: UInt64
    let snapshot: UInt64
}

/// A lossless, single-use subscription installed before consuming a ticket (or when observing EOF).
/// It only sees committed event-store views. Partial SSE snapshots cannot deliver a stream.
struct AirTTYSFTPWaiter: Sendable {
    enum Boundary: Sendable {
        case ready
        case end
    }

    private typealias Completion = Result<Void, AirTTYConnError>
    let key = UUID()
    let sessionID: String
    let checkpoint: AirTTYSFTPEventCheckpoint
    private let boundary: Boundary
    private let stream: AsyncStream<Completion>
    private let completion: AsyncStream<Completion>.Continuation

    init(sessionID: String, checkpoint: AirTTYSFTPEventCheckpoint, boundary: Boundary) {
        self.sessionID = sessionID
        self.checkpoint = checkpoint
        self.boundary = boundary
        (stream, completion) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1))
    }

    func wait(timeout: Duration? = nil) async throws {
        let timer = timeout.map { duration in
            Task {
                try await Task.sleep(for: duration)
                fail(AirTTYConnError(code: .timedOut, message: "SFTP startup timed out", stage: .channel))
            }
        }
        defer { timer?.cancel() }
        for await result in stream {
            try Task.checkCancellation()
            return try result.get()
        }
        throw CancellationError()
    }

    func fail(_ error: AirTTYConnError) {
        completion.yield(.failure(error))
        completion.finish()
    }

    func finish() { completion.finish() }

    static var disconnected: AirTTYConnError {
        AirTTYConnError(code: .daemonUnavailable, message: "SFTP connection ended", stage: .channel)
    }

    /// Preserve a terminal error even if it arrived before HTTP 101. A clean close
    /// is only a success for an already open stream.
    func observe(_ state: ConnectionEventState, missing: Bool) -> Bool {
        if let error = state.protocolError { fail(error); return true }
        if case .up(let epoch) = state.link, epoch != checkpoint.epoch { fail(Self.disconnected); return true }
        guard !missing else { fail(Self.disconnected); return true }
        guard let session = state.sessions[sessionID] else { return false }
        let phase = session.state.phase
        if phase == .closed || phase == .failed {
            if let error = session.state.error { fail(error) }
            else if case .end = boundary, phase == .closed { succeed() }
            else { fail(Self.disconnected) }
            return true
        }
        guard case .ready = boundary, phase == .connected,
              state.link == .up(epoch: checkpoint.epoch) else { return false }
        if let error = session.state.error { fail(error) }
        else { succeed() }
        return true
    }

    private func succeed() {
        completion.yield(.success(()))
        completion.finish()
    }
}
