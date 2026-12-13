import Foundation

struct AirTTYConnectionHTTP: Sendable {
    let negotiator = AirTTYControlNegotiator()
    private let client: AirTTYHTTPClient

    init(transport: any ConnectionTransport) {
        client = AirTTYHTTPClient(transport: transport)
    }

    @discardableResult
    func renegotiate() async throws -> AirTTYControlHello {
        do {
            return try await negotiator.renegotiate(client: client)
        } catch {
            throw Self.connectionError(error)
        }
    }

    func json<Value: Decodable>(_ method: String, _ path: String, body: Data? = nil) async throws -> Value {
        let response = try await open(method: method, path: path, body: body)
        defer { response.close() }
        do {
            let data = try await response.readBody(maxBytes: 32 * 1024 * 1024)
            return try AirTTYConnectionJSON.makeDecoder().decode(Value.self, from: data)
        } catch {
            throw Self.connectionError(error)
        }
    }

    func empty(_ method: String, _ path: String, body: Data? = nil) async throws {
        let response = try await open(method: method, path: path, body: body)
        response.close()
    }

    func upgrade(kind: AirTTYStreamKind, ticket: String) async throws -> AirTTYHTTPResponse {
        let response = try await open(
            method: "GET",
            path: Self.path("/stream/\(kind.rawValue)", query: [.init(name: "ticket", value: ticket)]),
            headers: ["Connection": "Upgrade", "Upgrade": "sshmon-bridge"],
            upgrade: true
        )
        return response
    }

    func events(
        lastEventID: String?,
        connected: @Sendable (AirTTYHTTPResponse, String) async -> Void,
        receive: @Sendable (AirTTYSSEEventEnvelope) async throws -> Void
    ) async throws {
        var headers = ["Accept": "text/event-stream"]
        headers["Last-Event-ID"] = lastEventID
        let response = try await open(method: "GET", path: Self.path("/events"), headers: headers)
        defer { response.close() }
        guard response.statusCode == 200 else {
            throw Self.protocolError("Unexpected SSE HTTP status \(response.statusCode)")
        }
        guard response.headers["content-type"]?.lowercased().hasPrefix("text/event-stream") == true else {
            throw Self.protocolError("Invalid SSE content type")
        }
        guard let epoch = response.headers["airtty-event-epoch"], !epoch.isEmpty else {
            throw Self.protocolError("Missing AirTTY-Event-Epoch response header")
        }
        await connected(response, epoch)
        let reader = AirTTYSSEReader(response: response)
        while let event = try await reader.next() {
            guard let cursor = AirTTYEventCursor(event.id),
                  let type = AirTTYSSEEventType(rawValue: event.event) else {
                throw Self.protocolError("Invalid SSE event identifier or type")
            }
            guard cursor.epoch == epoch else {
                throw Self.protocolError("SSE event epoch does not match AirTTY-Event-Epoch")
            }
            let capabilities = try await negotiator.capabilities(for: response)
            if type == .ptySession || type == .ptySessionRemoved {
                guard capabilities.contains("events.ptySession") else {
                    throw Self.protocolError("Unnegotiated PTY session event")
                }
            }
            let payload = try AirTTYSSEEventPayload(type: type, data: event.data)
            try await receive(AirTTYSSEEventEnvelope(cursor: cursor, payload: payload))
        }
    }

    private func open(
        method: String,
        path: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        upgrade: Bool = false
    ) async throws -> AirTTYHTTPResponse {
        do {
            var headers = headers
            if body != nil {
                headers["Content-Type"] = "application/json"
            }
            let response = try await negotiator.open(client: client, method: method, path: path, headers: headers, body: body)
            if upgrade ? response.statusCode == 101 : (200..<300).contains(response.statusCode) {
                return response
            }
            defer { response.close() }
            throw try await AirTTYControlNegotiator.failure(response)
        } catch {
            throw Self.connectionError(error)
        }
    }

    static func path(_ endpoint: String, query: [URLQueryItem] = []) -> String {
        var components = URLComponents()
        components.queryItems = query.isEmpty ? nil : query
        // Go parses URL queries as form data. Encode literal plus signs before sending.
        let encoded = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return "/v1/conn" + endpoint + (encoded.map { "?" + $0 } ?? "")
    }

    static func segment(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }

    static func protocolError(_ message: String) -> AirTTYConnError {
        AirTTYConnError(code: .internal, message: message, retryable: false, stage: .channel)
    }

    static func connectionError(_ error: any Error) -> any Error {
        switch error {
        case is AirTTYConnError, is CancellationError:
            return error
        case AirTTYSocketError.timedOut:
            return AirTTYConnError(code: .timedOut, message: "Connection request timed out", stage: .channel)
        case AirTTYSocketError.permissionDenied:
            return AirTTYConnError(code: .daemonRejected, message: "Connection service socket access was denied", stage: .channel)
        case AirTTYSocketError.peerUIDMismatch:
            return AirTTYConnError(code: .daemonRejected, message: "Connection service socket belongs to a different user", stage: .channel)
        case AirTTYSocketError.invalidSocketPath:
            return AirTTYConnError(code: .daemonRejected, message: "Connection service socket path is invalid", stage: .channel)
        case AirTTYSocketError.unavailable, AirTTYHTTPError.unexpectedEOF:
            return AirTTYConnError(code: .daemonUnavailable, message: "Connection service unavailable", stage: .channel)
        default:
            return protocolError("Invalid response from the connection service")
        }
    }
}
