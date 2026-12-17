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

extension ConnectionClient {
    /// HTTP 101 only upgrades the socket. Register first so a fast SSH handshake
    /// or failure cannot race the upgrade.
    func startSFTP(
        _ request: AirTTYTicketRequest, ticket: AirTTYTicketResponse, route: AirTTYRoute
    ) async throws -> any SFTPHandle {
        let id = ticket.sessionID
        guard let epoch = await protocolState.hello?.instanceId else {
            await revokeUnconsumedTicket(sessionID: id)
            throw AirTTYSFTPWaiter.disconnected
        }
        let waiter = await events.registerSFTP(id, epoch: epoch)
        let wire: AirTTYHTTPResponse
        do {
            wire = try await upgrade(request, ticket: ticket)
        } catch {
            await events.unregisterSFTP(waiter.key)
            throw error
        }
        do {
            guard wire.headers["airtty-instance"] == epoch else { throw AirTTYSFTPWaiter.disconnected }
            // Include the broker's prompt budget in the dial deadline. EOF after readiness has no timeout.
            let timeout = Duration.seconds(max(request.target.timeoutSeconds, 15)) + (request.interactive == true ? .seconds(120) : .zero)
            try await waiter.wait(timeout: timeout)
            guard await protocolState.hello?.instanceId == epoch else { throw AirTTYSFTPWaiter.disconnected }
            try Task.checkCancellation()
            return AirTTYClientSFTP(wire: wire, sessionID: id, route: route, events: events, checkpoint: waiter.checkpoint)
        } catch {
            wire.close()
            await events.unregisterSFTP(waiter.key)
            await revokeUnconsumedTicket(sessionID: id)
            throw AirTTYConnectionHTTP.connectionError(error)
        }
    }
}
