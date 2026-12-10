import Foundation

actor AirTTYClientSFTP: SFTPHandle {
    nonisolated let sessionID: String
    nonisolated let route: AirTTYRoute
    private let wire: AirTTYHTTPResponse
    private let events: ConnectionEventStore
    private let checkpoint: AirTTYSFTPEventCheckpoint
    private var closed = false
    private var endingReads: [UUID: Task<Void, any Error>] = [:]

    init(
        wire: AirTTYHTTPResponse, sessionID: String, route: AirTTYRoute,
        events: ConnectionEventStore, checkpoint: AirTTYSFTPEventCheckpoint
    ) {
        self.wire = wire
        self.sessionID = sessionID
        self.route = route
        self.events = events
        self.checkpoint = checkpoint
    }

    deinit { wire.close() }

    func read(maxBytes: Int) async throws -> Data {
        guard maxBytes > 0, !closed else { return Data() }
        do {
            let data = try await wire.read(maxBytes: maxBytes)
            if data.isEmpty && !closed { try await waitForEnd() }
            return data
        } catch {
            if closed && !Task.isCancelled { return Data() }
            throw AirTTYConnectionHTTP.connectionError(error)
        }
    }

    private func waitForEnd() async throws {
        let key = UUID()
        let reader = Task { [events, sessionID, checkpoint] in
            try await events.waitForSFTPEnd(sessionID, checkpoint: checkpoint)
        }
        endingReads[key] = reader
        defer { endingReads.removeValue(forKey: key) }
        try await withTaskCancellationHandler {
            try await reader.value
        } onCancel: {
            reader.cancel()
        }
        try Task.checkCancellation()
    }

    func write(_ data: Data) async throws {
        do { try await wire.write(data) }
        catch { throw AirTTYConnectionHTTP.connectionError(error) }
    }

    func close() {
        closed = true
        wire.close()
        endingReads.values.forEach { $0.cancel() }
    }
}
