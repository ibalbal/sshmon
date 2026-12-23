import Foundation

public enum AirTTYControlProtocolState: Sendable, Equatable {
    case unnegotiated
    case negotiating
    case compatible(AirTTYControlHello)
    case degraded(AirTTYControlHello)
    case upgradeRequired(AirTTYConnError)
    case unreachable

    var hello: AirTTYControlHello? {
        switch self {
        case .compatible(let value), .degraded(let value): value
        default: nil
        }
    }
}

/// One instance per control client. The hello task, rather than any individual
/// waiter, commits the result so cancellation cannot race a later negotiation.
package actor AirTTYControlNegotiator {
    private static let local = AirTTYProtocolHandshake.local
    private var flight: Task<AirTTYControlHello, Error>?
    private var flightJoined: (@Sendable () -> Void)?
    private var offeredCapabilities = Set<String>()
    private weak var events: AirTTYHTTPResponse?
    private var observers: [UUID: AsyncStream<AirTTYControlProtocolState>.Continuation] = [:]
    private(set) var state: AirTTYControlProtocolState = .unnegotiated {
        didSet {
            offeredCapabilities = Set(state.hello?.protocol.capabilities ?? [])
            for observer in observers.values { observer.yield(state) }
        }
    }

    private let mapHelloFailure: @Sendable (Int, AirTTYConnError) -> any Error

    package init(mapHelloFailure: @escaping @Sendable (Int, AirTTYConnError) -> any Error = { _, error in error }) {
        self.mapHelloFailure = mapHelloFailure
    }

    deinit {
        for observer in observers.values { observer.finish() }
    }

    func updates() -> AsyncStream<AirTTYControlProtocolState> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<AirTTYControlProtocolState>.makeStream()
        observers[id] = continuation
        continuation.yield(state)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeObserver(id) }
        }
        return stream
    }

    private func removeObserver(_ id: UUID) {
        observers.removeValue(forKey: id)
    }

    func observeFlightJoin(_ observer: (@Sendable () -> Void)?) {
        flightJoined = observer
    }

    // The request identity belongs to this client. The response header names the netd epoch.
    private let providerID = UUID().uuidString.lowercased()

    private func headers(_ headers: [String: String] = [:]) -> [String: String] {
        var result = headers
        result["AirTTY-Protocol"] = Self.local.protocolVersion
        result["AirTTY-Instance"] = providerID
        return result
    }

    private static func upgrade(missing: [String]?) -> AirTTYConnError {
        AirTTYConnError(
            code: .upgradeRequired, message: "connection.upgrade.localNetd", stage: .channel,
            upgrade: AirTTYUpgrade(target: .localNetd, requiredVersion: local.minProtocolVersion,
                                   missingCapabilities: missing)
        )
    }

    private func negotiate(client: AirTTYHTTPClient, timeout: TimeInterval?) async throws -> AirTTYControlHello {
        defer { flight = nil }
        do {
            let response = try await client.open(
                method: "GET", path: AirTTYConnectionHTTP.path("/hello"), headers: headers(["AirTTY-Client": "app"]),
                timeout: timeout ?? 5, maximumWireBytes: 1024 * 1024
            )
            defer { response.close() }
            if response.statusCode == 404 { throw Self.upgrade(missing: nil) }
            if response.statusCode != 200 {
                let failure = try await Self.failure(response)
                if failure.code == .upgradeRequired { throw failure }
                throw mapHelloFailure(response.statusCode, failure)
            }
            let data = try await response.readBody(maxBytes: 1024 * 1024)
            let hello = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYControlHello.self, from: data)
            guard !hello.instanceId.isEmpty, hello.instanceId == response.headers["airtty-instance"] else {
                throw AirTTYConnectionHTTP.protocolError("Invalid control hello instance")
            }
            let result = Self.local.evaluate(hello.protocol)
            guard result != .upgradeRequired else { throw Self.upgrade(missing: nil) }
            let offered = Set(hello.protocol.capabilities ?? [])
            let missing = AirTTYProtocolHandshake.baseline.filter { !offered.contains($0) }
            guard missing.isEmpty else { throw Self.upgrade(missing: missing) }
            state = result == .compatible ? .compatible(hello) : .degraded(hello)
            return hello
        } catch {
            switch AirTTYConnectionHTTP.connectionError(error) {
            case let failure as AirTTYConnError where failure.code == .upgradeRequired:
                state = .upgradeRequired(failure)
            case let failure as AirTTYConnError where failure.code == .daemonUnavailable || failure.code == .timedOut:
                state = .unreachable
            default:
                state = .unnegotiated
            }
            throw error
        }
    }

    private func ensure(client: AirTTYHTTPClient, timeout: TimeInterval?) async throws -> AirTTYControlHello {
        if case .upgradeRequired(let error) = state { throw error }
        if let hello = state.hello { return hello }
        if let flight {
            flightJoined?()
            return try await flight.value
        }
        state = .negotiating
        let task = Task { try await negotiate(client: client, timeout: timeout) }
        flight = task
        return try await task.value
    }

    @discardableResult
    package func renegotiate(client: AirTTYHTTPClient, timeout: TimeInterval? = nil) async throws -> AirTTYControlHello {
        if case .upgradeRequired(let error) = state {
            guard error.upgrade?.target == .localNetd else { throw error }
            try Task.checkCancellation()
            events?.close()
            events = nil
            state = .unnegotiated
        }
        return try await ensure(client: client, timeout: timeout)
    }

    private func invalidate() {
        events?.close()
        events = nil
        state = .unnegotiated
    }

    func capabilities(for response: AirTTYHTTPResponse) throws -> Set<String> {
        if case .upgradeRequired(let error) = state { throw error }
        guard let hello = state.hello, hello.instanceId == response.headers["airtty-instance"] else {
            throw AirTTYConnectionHTTP.protocolError("Stale control response")
        }
        return offeredCapabilities
    }

    func requireCapability(
        _ capability: String,
        client: AirTTYHTTPClient,
        timeout: TimeInterval? = nil
    ) async throws {
        let hello = try await ensure(client: client, timeout: timeout)
        try Task.checkCancellation()
        guard state.hello == hello else { throw AirTTYConnectionHTTP.protocolError("Control instance changed") }
        guard offeredCapabilities.contains(capability) else {
            throw Self.upgrade(missing: [capability])
        }
    }

    func prepareRequest(
        client: AirTTYHTTPClient,
        timeout: TimeInterval? = nil,
        requiredCapabilities: Set<String> = []
    ) async throws {
        let hello = try await ensure(client: client, timeout: timeout)
        try Task.checkCancellation()
        guard state.hello == hello else { throw AirTTYConnectionHTTP.protocolError("Control instance changed") }
        if !requiredCapabilities.isEmpty {
            let missing = requiredCapabilities.filter { !offeredCapabilities.contains($0) }.sorted()
            guard missing.isEmpty else { throw Self.upgrade(missing: missing) }
        }
    }

    package func open(
        client: AirTTYHTTPClient, method: String, path: String, headers: [String: String] = [:],
        body: Data? = nil, timeout: TimeInterval? = nil, maximumWireBytes: Int? = nil,
        requiredCapabilities: Set<String> = [],
        cancelDrain: AirTTYCancelDrainController? = nil,
        beforeWrite: AirTTYWriteGate? = nil
    ) async throws -> AirTTYHTTPResponse {
        let send = {
            try await self.openOnce(
                client: client, method: method, path: path, headers: headers, body: body, timeout: timeout,
                maximumWireBytes: maximumWireBytes, requiredCapabilities: requiredCapabilities,
                cancelDrain: cancelDrain, beforeWrite: beforeWrite
            )
        }
        do {
            return try await send()
        } catch let failure as AirTTYConnError where failure.code == .helloRequired {
            // The netd rejected the request before running it (P2-11 patch D), and
            // openOnce dropped the hello. Hello again and replay once; a second
            // helloRequired is thrown.
            return try await send()
        }
    }

    private func openOnce(
        client: AirTTYHTTPClient, method: String, path: String, headers: [String: String],
        body: Data?, timeout: TimeInterval?, maximumWireBytes: Int?,
        requiredCapabilities: Set<String>,
        cancelDrain: AirTTYCancelDrainController?,
        beforeWrite: AirTTYWriteGate?
    ) async throws -> AirTTYHTTPResponse {
        let hello = try await ensure(client: client, timeout: timeout)
        if cancelDrain == nil { try Task.checkCancellation() }
        guard state.hello == hello else { throw AirTTYConnectionHTTP.protocolError("Control instance changed") }
        if !requiredCapabilities.isEmpty {
            let missing = requiredCapabilities.filter { !offeredCapabilities.contains($0) }.sorted()
            guard missing.isEmpty else { throw Self.upgrade(missing: missing) }
        }
        let response = try await client.open(
            method: method, path: path, headers: self.headers(headers), body: body,
            timeout: timeout, maximumWireBytes: maximumWireBytes, cancelDrain: cancelDrain, beforeWrite: beforeWrite
        )
        do {
            if case .upgradeRequired(let error) = state { throw error }
            let instance = response.headers["airtty-instance"]
            // A delayed response from the previous process must not evict a newer hello.
            if instance != hello.instanceId, state.hello == hello { invalidate() }
            if response.statusCode == 412 {
                let failure = try await Self.failure(response)
                if failure.code == .upgradeRequired, failure.stage == .channel,
                   state.hello?.instanceId == instance || state == .unnegotiated {
                    events?.close()
                    state = .upgradeRequired(failure)
                }
                throw failure
            }
            if response.statusCode == 428 {
                let failure = try await Self.failure(response)
                if failure.code == .helloRequired, state.hello == hello { invalidate() }
                throw failure
            }
            guard let instance, !instance.isEmpty else {
                throw AirTTYConnectionHTTP.protocolError("Missing AirTTY-Instance")
            }
            // Verify the new process before consuming its response. Never replay
            // a request that could already have had side effects.
            if instance != hello.instanceId {
                let current = try await ensure(client: client, timeout: timeout)
                guard current.instanceId == instance else {
                    throw AirTTYConnectionHTTP.protocolError("Control instance changed during hello")
                }
            }
            guard state.hello?.instanceId == instance else {
                throw AirTTYConnectionHTTP.protocolError("Stale control response")
            }
            if path == AirTTYConnectionHTTP.providerEventsPath, response.statusCode == 200 {
                guard response.headers["airtty-event-epoch"] == instance else {
                    invalidate()
                    throw AirTTYConnectionHTTP.protocolError("SSE epoch does not match control instance")
                }
                events = response
            }
            return response
        } catch {
            response.close()
            throw error
        }
    }

    static func failure(_ response: AirTTYHTTPResponse) async throws -> AirTTYConnError {
        let body = try await response.readBody(maxBytes: 1024 * 1024)
        do {
            let error = try AirTTYConnectionJSON.makeDecoder().decode(AirTTYConnError.self, from: body)
            guard (response.statusCode == 412) == (error.code == .upgradeRequired) else {
                throw AirTTYHTTPError.malformedResponse
            }
            return error
        } catch {
            throw AirTTYConnectionHTTP.protocolError("Unexpected HTTP status \(response.statusCode)")
        }
    }
}
