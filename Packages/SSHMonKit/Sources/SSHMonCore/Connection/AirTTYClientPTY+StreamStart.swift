import Foundation

extension AirTTYClientPTY {
    static func start(
        on wire: AirTTYHTTPResponse, negotiator: AirTTYControlNegotiator
    ) async throws -> (AirTTYPTYSessionControlMessage, AirTTYRoute) {
        let first = try await readControl(on: wire, negotiator: negotiator)
        guard case .session(let session) = first else {
            throw AirTTYConnectionHTTP.protocolError("PTY stream did not start with session metadata")
        }
        let second = try await readControl(on: wire, negotiator: negotiator)
        guard case .route(let route) = second else {
            throw AirTTYConnectionHTTP.protocolError("PTY session metadata was not followed by a route")
        }
        return (session, route.route)
    }

    private static func readControl(
        on wire: AirTTYHTTPResponse, negotiator: AirTTYControlNegotiator
    ) async throws -> AirTTYPTYControlMessage {
        let frame = try await AirTTYStreamFrame.read(on: wire)
        guard frame.type == AirTTYPTYFrame.control else {
            throw AirTTYConnectionHTTP.protocolError("Expected PTY control frame")
        }
        try frame.validateControlPayloadBudget()
        let control = try frame.decode(AirTTYPTYControlMessage.self)
        if case .error(let terminal) = control { throw terminal.error }
        // A different request might have observed a daemon restart during the read.
        try await control.validate(capabilities: negotiator.capabilities(for: wire))
        return control
    }
}
