import Foundation

extension ConnectionClient {
    private struct CancelledTicketSessionID: Decodable {
        let sessionID: String
        private enum CodingKeys: String, CodingKey { case sessionID = "sessionId" }
    }

    func streamTicket(
        _ request: AirTTYTicketRequest, operation: AirTTYProviderOperation
    ) async throws -> AirTTYTicketResponse {
        let body = try AirTTYConnectionJSON.makeEncoder().encode(request)
        return try await http.jsonWithCancelDrain(
            "POST",
            AirTTYConnectionHTTP.path("/ticket"),
            body: body,
            beforeWrite: operation.writeGate
        ) { [self] data in
            let decoder = AirTTYConnectionJSON.makeDecoder()
            let sessionID = (try? decoder.decode(AirTTYTicketResponse.self, from: data))?.sessionID
                ?? (try? decoder.decode(CancelledTicketSessionID.self, from: data))?.sessionID
            if let sessionID, !sessionID.isEmpty {
                await self.revokeUnconsumedTicket(sessionID: sessionID)
            }
        }
    }

    func upgrade(
        _ request: AirTTYTicketRequest, ticket: AirTTYTicketResponse
    ) async throws -> AirTTYHTTPResponse {
        if Task.isCancelled {
            await revokeUnconsumedTicket(sessionID: ticket.sessionID)
            throw CancellationError()
        }
        do {
            return try await http.upgrade(kind: request.kind, ticket: ticket.ticket)
        } catch {
            await revokeUnconsumedTicket(sessionID: ticket.sessionID)
            throw error
        }
    }

    func revokeUnconsumedTicket(sessionID: String) async {
        // Run inside an uncancelled Task with bounded timeout so cancellation still revokes netd's oneTimeCredentials.
        await Task { [http] in
            _ = try? await http.empty(
                "POST",
                AirTTYConnectionHTTP.path("/sessions/\(AirTTYConnectionHTTP.segment(sessionID))/close"),
                timeout: 2
            )
        }.value
    }
}

extension AirTTYConnError {
    var endsPTYResume: Bool {
        code == .sessionNotFound || code == .sessionTerminated || code == .upgradeRequired ||
            (code == .internal && stage == .channel && !retryable)
    }
}
