import Foundation
import os

package final class AirTTYCancelDrainController: Sendable {
    private struct State: Sendable {
        var socket: FileDescriptorStream?
        var requestSending = false
        var callerCancelled = false
        var completed = false
        var abortTask: Task<Void, Never>?
    }

    private let drainTimeout: TimeInterval
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(drainTimeout: TimeInterval) {
        self.drainTimeout = drainTimeout
    }

    func attachBeforeSend(_ socket: FileDescriptorStream) throws {
        let shouldAbort = state.withLock { s -> Bool in
            if s.callerCancelled { return true }
            s.socket = socket
            return false
        }
        if shouldAbort {
            socket.close()
            throw CancellationError()
        }
    }

    func markRequestSending() throws {
        let socketToClose = state.withLock { s -> FileDescriptorStream? in
            if s.callerCancelled { return s.socket }
            s.requestSending = true
            return nil
        }
        if let socketToClose {
            socketToClose.close()
            throw CancellationError()
        }
    }

    func onCallerCancelled() {
        let action = state.withLock { s -> (closeNow: FileDescriptorStream?, scheduleOn: FileDescriptorStream?) in
            guard !s.completed, !s.callerCancelled else { return (nil, nil) }
            s.callerCancelled = true
            if !s.requestSending { return (s.socket, nil) }
            let timeout = drainTimeout
            s.abortTask = Task.detached(priority: .userInitiated) { [weak self] in
                try? await Task.sleep(for: .seconds(timeout))
                guard !Task.isCancelled else { return }
                self?.abortDrain()
            }
            return (nil, s.socket)
        }
        action.closeNow?.close()
        if let socket = action.scheduleOn {
            try? socket.setTimeout(drainTimeout)
        }
    }

    func markCompleted() {
        let task = state.withLock { s -> Task<Void, Never>? in
            s.completed = true
            let pending = s.abortTask
            s.abortTask = nil
            s.socket = nil
            return pending
        }
        task?.cancel()
    }

    private func abortDrain() {
        let sock = state.withLock { s -> FileDescriptorStream? in
            guard !s.completed else { return nil }
            s.abortTask = nil
            return s.socket
        }
        sock?.close()
    }
}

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

    func requireCapability(_ capability: String) async throws {
        do {
            try await negotiator.requireCapability(capability, client: client)
        } catch {
            throw Self.connectionError(error)
        }
    }

    func json<Value: Decodable>(
        _ method: String,
        _ path: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        requiredCapabilities: Set<String> = [],
        beforeWrite: AirTTYWriteGate? = nil
    ) async throws -> Value {
        let response = try await open(
            method: method, path: path, headers: headers, body: body, requiredCapabilities: requiredCapabilities,
            beforeWrite: beforeWrite
        )
        defer { response.close() }
        do {
            let data = try await response.readBody(maxBytes: 32 * 1024 * 1024)
            return try AirTTYConnectionJSON.makeDecoder().decode(Value.self, from: data)
        } catch {
            throw Self.connectionError(error)
        }
    }

    /// Executes a JSON request that must drain a `200 OK` response body even when the caller task
    /// cancels after headers arrive (or mid-body), so server-side one-time state can be actively revoked (R5).
    func jsonWithCancelDrain<Value: Decodable & Sendable>(
        _ method: String,
        _ path: String,
        headers extraHeaders: [String: String] = [:],
        body: Data? = nil,
        requiredCapabilities: Set<String> = [],
        cancelDrainTimeout: TimeInterval = 2,
        beforeWrite: AirTTYWriteGate? = nil,
        onCancelled200Body: @escaping @Sendable (Data) async -> Void
    ) async throws -> Value {
        try Task.checkCancellation()
        do {
            try await negotiator.prepareRequest(client: client, requiredCapabilities: requiredCapabilities)
        } catch {
            throw Self.connectionError(error)
        }
        try Task.checkCancellation()
        let controller = AirTTYCancelDrainController(drainTimeout: cancelDrainTimeout)
        let exchange = Task<Result<(statusCode: Int, data: Data), any Error>, Never> { [negotiator, client] in
            defer { controller.markCompleted() }
            do {
                var headers = extraHeaders
                if body != nil { headers["Content-Type"] = "application/json" }
                let response = try await negotiator.open(
                    client: client, method: method, path: path, headers: headers, body: body,
                    timeout: nil, requiredCapabilities: requiredCapabilities, cancelDrain: controller, beforeWrite: beforeWrite
                )
                defer { response.close() }
                if (200..<300).contains(response.statusCode) {
                    let data = try await response.readBody(maxBytes: 32 * 1024 * 1024)
                    return .success((response.statusCode, data))
                }
                throw try await AirTTYControlNegotiator.failure(response)
            } catch {
                return .failure(error)
            }
        }
        let outcome = await withTaskCancellationHandler {
            await exchange.value
        } onCancel: {
            controller.onCallerCancelled()
        }
        if Task.isCancelled {
            if case .success(let payload) = outcome, payload.statusCode == 200 {
                await onCancelled200Body(payload.data)
            }
            throw CancellationError()
        }
        do {
            let payload = try outcome.get()
            return try AirTTYConnectionJSON.makeDecoder().decode(Value.self, from: payload.data)
        } catch {
            throw Self.connectionError(error)
        }
    }

    func empty(
        _ method: String,
        _ path: String,
        headers: [String: String] = [:],
        body: Data? = nil,
        timeout: TimeInterval? = nil,
        requiredCapabilities: Set<String> = [],
        beforeWrite: AirTTYWriteGate? = nil
    ) async throws {
        let response = try await open(
            method: method, path: path, headers: headers, body: body, timeout: timeout,
            requiredCapabilities: requiredCapabilities, beforeWrite: beforeWrite
        )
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

    static let providerEventsPath = path("/events", query: [.init(name: "provider", value: "1")])

    func events(
        lastEventID: String?,
        connected: @Sendable (AirTTYHTTPResponse, String) async -> Void,
        receive: @Sendable (AirTTYSSEEventEnvelope) async throws -> Void,
        directed: @Sendable (AirTTYProviderEvent, String) async throws -> Void = { _, _ in
            throw AirTTYConnectionHTTP.protocolError("Missing provider event handler")
        }
    ) async throws {
        var headers = ["Accept": "text/event-stream"]
        headers["Last-Event-ID"] = lastEventID
        let response = try await open(method: "GET", path: Self.providerEventsPath, headers: headers)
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
            let capabilities = try await negotiator.capabilities(for: response)
            guard let id = event.id else {
                let message = try AirTTYProviderEvent(event: event.event, data: event.data)
                try await directed(message, epoch)
                continue
            }
            guard let cursor = AirTTYEventCursor(id),
                  let type = AirTTYSSEEventType(rawValue: event.event) else {
                throw Self.protocolError("Invalid SSE event identifier or type")
            }
            guard cursor.epoch == epoch else {
                throw Self.protocolError("SSE event epoch does not match AirTTY-Event-Epoch")
            }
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
        timeout: TimeInterval? = nil,
        upgrade: Bool = false,
        requiredCapabilities: Set<String> = [],
        beforeWrite: AirTTYWriteGate? = nil
    ) async throws -> AirTTYHTTPResponse {
        do {
            var headers = headers
            if body != nil {
                headers["Content-Type"] = "application/json"
            }
            let response = try await negotiator.open(
                client: client, method: method, path: path, headers: headers, body: body,
                timeout: timeout, requiredCapabilities: requiredCapabilities, beforeWrite: beforeWrite
            )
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
        if let posix = error as? AirTTYPOSIXSocketError {
            return connectionError(posix.socketError)
        }
        if error is AirTTYHTTPPreHeaderFailure {
            return AirTTYConnError(code: .daemonUnavailable, message: "Connection service unavailable", stage: .channel)
        }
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
