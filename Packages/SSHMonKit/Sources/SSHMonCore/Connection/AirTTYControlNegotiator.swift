import Foundation
import os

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

private final class FlightWaiter: Sendable {
    private struct State: Sendable {
        var continuation: CheckedContinuation<AirTTYControlHello, any Error>?
        var resolution: Result<AirTTYControlHello, any Error>?
    }

    let id = UUID()
    private let state = OSAllocatedUnfairLock(initialState: State())

    func install(_ continuation: CheckedContinuation<AirTTYControlHello, any Error>) {
        let immediate = state.withLock { s -> Result<AirTTYControlHello, any Error>? in
            if let resolution = s.resolution { return resolution }
            s.continuation = continuation
            return nil
        }
        if let immediate { continuation.resume(with: immediate) }
    }

    func resolve(_ result: Result<AirTTYControlHello, any Error>) {
        let continuation = state.withLock { s -> CheckedContinuation<AirTTYControlHello, any Error>? in
            guard s.resolution == nil else { return nil }
            s.resolution = result
            let cont = s.continuation
            s.continuation = nil
            return cont
        }
        continuation?.resume(with: result)
    }
}

private final class HelloFlight: Sendable {
    private struct State: Sendable {
        var task: Task<Void, Never>?
        var waiters: [UUID: FlightWaiter] = [:]
        var finished = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init(initialWaiter: FlightWaiter) {
        state.withLock { $0.waiters[initialWaiter.id] = initialWaiter }
    }

    func setTask(_ task: Task<Void, Never>) {
        let cancelNow = state.withLock { s -> Bool in
            if s.finished { return true }
            s.task = task
            return false
        }
        if cancelNow { task.cancel() }
    }

    func tryAddWaiter(_ waiter: FlightWaiter) -> Bool {
        state.withLock { s in
            guard !s.finished else { return false }
            s.waiters[waiter.id] = waiter
            return true
        }
    }

    func removeWaiter(_ id: UUID, error: any Error) {
        let (waiter, taskToCancel) = state.withLock { s -> (FlightWaiter?, Task<Void, Never>?) in
            guard let removed = s.waiters.removeValue(forKey: id) else { return (nil, nil) }
            if s.waiters.isEmpty && !s.finished {
                s.finished = true
                let task = s.task
                s.task = nil
                return (removed, task)
            }
            return (removed, nil)
        }
        taskToCancel?.cancel()
        waiter?.resolve(.failure(error))
    }

    func finish(_ result: Result<AirTTYControlHello, any Error>) {
        let waiters = state.withLock { s -> [FlightWaiter] in
            s.finished = true
            s.task = nil
            let all = Array(s.waiters.values)
            s.waiters.removeAll()
            return all
        }
        for waiter in waiters {
            waiter.resolve(result)
        }
    }
}

/// One instance per control client. The hello flight commits the result so
/// cancellation of an individual waiter cannot block that waiter, cannot abort
/// other waiters sharing the flight, and cannot race a later negotiation.
package actor AirTTYControlNegotiator {
    private static let local = AirTTYProtocolHandshake.local
    private var flight: HelloFlight?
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

    private nonisolated func headers(_ headers: [String: String] = [:]) -> [String: String] {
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

    private nonisolated func performHello(client: AirTTYHTTPClient, timeout: TimeInterval) async throws -> AirTTYControlHello {
        let response = try await client.open(
            method: "GET", path: AirTTYConnectionHTTP.path("/hello"), headers: headers(["AirTTY-Client": "app"]),
            timeout: timeout, maximumWireBytes: 1024 * 1024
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
        return hello
    }

    private func runNegotiate(flight: HelloFlight, client: AirTTYHTTPClient, timeout: TimeInterval) async {
        let result: Result<AirTTYControlHello, any Error>
        do {
            let hello = try await performHello(client: client, timeout: timeout)
            result = .success(hello)
        } catch {
            result = .failure(error)
        }
        commitNegotiation(result, for: flight)
        flight.finish(result)
    }

    private func commitNegotiation(_ result: Result<AirTTYControlHello, any Error>, for current: HelloFlight) {
        guard self.flight === current else { return }
        self.flight = nil
        switch result {
        case .success(let hello):
            if Task.isCancelled {
                if state == .negotiating { state = .unnegotiated }
                return
            }
            let compat = Self.local.evaluate(hello.protocol)
            state = compat == .compatible ? .compatible(hello) : .degraded(hello)
        case .failure(let error):
            if Task.isCancelled || error is CancellationError {
                if state == .negotiating { state = .unnegotiated }
                return
            }
            switch AirTTYConnectionHTTP.connectionError(error) {
            case let failure as AirTTYConnError where failure.code == .upgradeRequired:
                state = .upgradeRequired(failure)
            case let failure as AirTTYConnError where failure.code == .daemonUnavailable || failure.code == .timedOut:
                state = .unreachable
            default:
                state = .unnegotiated
            }
        }
    }

    private nonisolated func awaitWaiter(
        _ waiter: FlightWaiter,
        on flight: HelloFlight,
        requestController: AirTTYRequestController?
    ) async throws -> AirTTYControlHello {
        let hookID = requestController.map { controller in
            controller.addAbortHook {
                flight.removeWaiter(waiter.id, error: controller.abortError ?? CancellationError())
            }
        }
        defer {
            if let hookID { requestController?.removeAbortHook(hookID) }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiter.install(continuation)
            }
        } onCancel: {
            flight.removeWaiter(waiter.id, error: CancellationError())
        }
    }

    private func ensure(
        client: AirTTYHTTPClient,
        timeout: TimeInterval?,
        requestController: AirTTYRequestController? = nil
    ) async throws -> AirTTYControlHello {
        try Task.checkCancellation()
        try requestController?.checkState()
        if case .upgradeRequired(let error) = state { throw error }
        if let hello = state.hello { return hello }
        let waiter = FlightWaiter()
        let activeFlight: HelloFlight
        if let existing = flight, existing.tryAddWaiter(waiter) {
            flightJoined?()
            activeFlight = existing
        } else {
            let newFlight = HelloFlight(initialWaiter: waiter)
            flight = newFlight
            if state != .negotiating { state = .negotiating }
            let helloTimeout = max(timeout ?? 5, 5)
            let task = Task {
                await self.runNegotiate(flight: newFlight, client: client, timeout: helloTimeout)
            }
            newFlight.setTask(task)
            activeFlight = newFlight
        }
        do {
            let hello = try await awaitWaiter(waiter, on: activeFlight, requestController: requestController)
            try Task.checkCancellation()
            try requestController?.checkState()
            return hello
        } catch {
            throw requestController?.mapError(error) ?? error
        }
    }

    @discardableResult
    package func renegotiate(
        client: AirTTYHTTPClient,
        timeout: TimeInterval? = nil,
        requestController: AirTTYRequestController? = nil
    ) async throws -> AirTTYControlHello {
        if case .upgradeRequired(let error) = state {
            guard error.upgrade?.target == .localNetd else { throw error }
            try Task.checkCancellation()
            try requestController?.checkState()
            events?.close()
            events = nil
            state = .unnegotiated
        }
        return try await ensure(client: client, timeout: timeout, requestController: requestController)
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

    private enum OpenAttempt: Sendable {
        case response(AirTTYHTTPResponse)
        case replayHelloRequired(AirTTYConnError)
    }

    package func open(
        client: AirTTYHTTPClient, method: String, path: String, headers: [String: String] = [:],
        body: Data? = nil, timeout: TimeInterval? = nil, maximumWireBytes: Int? = nil,
        requiredCapabilities: Set<String> = [],
        cancelDrain: AirTTYCancelDrainController? = nil,
        beforeWrite: AirTTYWriteGate? = nil,
        requestController: AirTTYRequestController? = nil,
        beforeSocketWrite: AirTTYSocketWriteGate? = nil
    ) async throws -> AirTTYHTTPResponse {
        let send = {
            try await self.openOnce(
                client: client, method: method, path: path, headers: headers, body: body, timeout: timeout,
                maximumWireBytes: maximumWireBytes, requiredCapabilities: requiredCapabilities,
                cancelDrain: cancelDrain, beforeWrite: beforeWrite,
                requestController: requestController, beforeSocketWrite: beforeSocketWrite
            )
        }
        switch try await send() {
        case .response(let response):
            return response
        case .replayHelloRequired:
            try Task.checkCancellation()
            try requestController?.checkState()
            // The netd rejected the request before running it (P2-11 patch D), and
            // openOnce dropped the hello. Hello again and replay once; a second
            // helloRequired is thrown.
            switch try await send() {
            case .response(let response):
                return response
            case .replayHelloRequired(let failure):
                throw failure
            }
        }
    }

    private func openOnce(
        client: AirTTYHTTPClient, method: String, path: String, headers: [String: String],
        body: Data?, timeout: TimeInterval?, maximumWireBytes: Int?,
        requiredCapabilities: Set<String>,
        cancelDrain: AirTTYCancelDrainController?,
        beforeWrite: AirTTYWriteGate?,
        requestController: AirTTYRequestController?,
        beforeSocketWrite: AirTTYSocketWriteGate?
    ) async throws -> OpenAttempt {
        let hello = try await ensure(client: client, timeout: timeout, requestController: requestController)
        if cancelDrain == nil { try Task.checkCancellation() }
        try requestController?.checkState()
        guard state.hello == hello else { throw AirTTYConnectionHTTP.protocolError("Control instance changed") }
        if !requiredCapabilities.isEmpty {
            let missing = requiredCapabilities.filter { !offeredCapabilities.contains($0) }.sorted()
            guard missing.isEmpty else { throw Self.upgrade(missing: missing) }
        }
        let response = try await client.open(
            method: method, path: path, headers: self.headers(headers), body: body,
            timeout: timeout, maximumWireBytes: maximumWireBytes, cancelDrain: cancelDrain,
            beforeWrite: beforeWrite, requestController: requestController, beforeSocketWrite: beforeSocketWrite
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
                if failure.code == .helloRequired {
                    if state.hello == hello { invalidate() }
                    response.close()
                    try Task.checkCancellation()
                    try requestController?.checkState()
                    return .replayHelloRequired(failure)
                }
                throw failure
            }
            guard let instance, !instance.isEmpty else {
                throw AirTTYConnectionHTTP.protocolError("Missing AirTTY-Instance")
            }
            // Verify the new process before consuming its response. Never replay
            // a request that could already have had side effects.
            if instance != hello.instanceId {
                let current = try await ensure(client: client, timeout: timeout, requestController: requestController)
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
            return .response(response)
        } catch {
            response.close()
            throw requestController?.mapError(error) ?? error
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
