import Observation

// Watchdogs only. Successful waits return on the first matching event.
public let airTTYTestHangLimit: Duration = .seconds(30)
public let airTTYRealProcessTestHangLimit: Duration = .seconds(90)

public enum AirTTYTestWaitError: Error, Equatable, CustomStringConvertible {
    case timeout(label: String, elapsed: Duration)
    case streamFinished(label: String)

    public var description: String {
        switch self {
        case let .timeout(label, elapsed):
            "Timed out waiting for \(label) after \(elapsed)"
        case let .streamFinished(label):
            "Event stream finished while waiting for \(label)"
        }
    }
}

private enum AirTTYTestOutcome<Value: Sendable>: Sendable {
    case operation(Result<Value, any Error>)
    case deadline(elapsed: Duration)
    case cancelled
}

public func withAirTTYTestDeadline<Value: Sendable>(
    _ label: String,
    timeout: Duration = airTTYTestHangLimit,
    unblock: @escaping @Sendable () -> Void = {},
    _ operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    let clock = ContinuousClock()
    let start = clock.now
    let outcome = await withTaskGroup(of: AirTTYTestOutcome<Value>.self) { group in
        group.addTask {
            do { return .operation(.success(try await operation())) }
            catch { return .operation(.failure(error)) }
        }
        group.addTask {
            do { try await clock.sleep(until: start + timeout) }
            catch { return .operation(.failure(error)) }
            return .deadline(elapsed: start.duration(to: clock.now))
        }

        guard let first = await group.next() else {
            preconditionFailure("Both test wait tasks were added to the group")
        }
        // Cleanup can wake a blocked operation and make it throw a different error.
        let selected = Task.isCancelled ? .cancelled : first
        switch selected {
        case .deadline, .cancelled:
            unblock()
        case .operation:
            break
        }
        group.cancelAll()
        return selected
    }
    switch outcome {
    case .deadline(let elapsed):
        throw AirTTYTestWaitError.timeout(label: label, elapsed: elapsed)
    case .cancelled:
        throw CancellationError()
    case .operation(let result):
        return try result.get()
    }
}

@discardableResult
public func nextAirTTYTestEvent<Element: Sendable>(
    _ events: AsyncStream<Element>,
    _ label: String,
    timeout: Duration = airTTYTestHangLimit
) async throws -> Element {
    try await nextAirTTYTestEvent(events, label, timeout: timeout, matching: { .some($0) })
}

@discardableResult
public func nextAirTTYTestEvent<Element: Sendable>(
    _ events: AsyncStream<Element>,
    _ label: String,
    timeout: Duration = airTTYTestHangLimit,
    where predicate: @escaping @Sendable (Element) -> Bool
) async throws -> Element {
    try await nextAirTTYTestEvent(events, label, timeout: timeout, matching: { predicate($0) ? .some($0) : nil })
}

@discardableResult
public func nextAirTTYTestEvent<Element: Sendable, Value: Sendable>(
    _ events: AsyncStream<Element>,
    _ label: String,
    timeout: Duration,
    matching transform: @escaping @Sendable (Element) async -> Value?
) async throws -> Value {
    try await withAirTTYTestDeadline(label, timeout: timeout) {
        for await event in events {
            try Task.checkCancellation()
            if let value = await transform(event) { return value }
        }
        try Task.checkCancellation()
        throw AirTTYTestWaitError.streamFinished(label: label)
    }
}

@MainActor
public func waitForAirTTYTerminalState(
    _ label: String,
    timeout: Duration = airTTYTestHangLimit,
    diagnostics: @escaping @MainActor () -> String = { "" },
    until condition: @escaping @MainActor () -> Bool
) async throws {
    let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    defer { continuation.finish() }
    let observe: @MainActor () -> Bool = {
        withObservationTracking(condition, onChange: { continuation.yield(()) })
    }
    try Task.checkCancellation()
    if observe() { return }

    do {
        try await nextAirTTYTestEvent(changes, label, timeout: timeout, matching: { @MainActor _ in
            observe() ? () : nil
        })
    } catch AirTTYTestWaitError.timeout(_, let elapsed) {
        let state = diagnostics()
        throw AirTTYTestWaitError.timeout(label: state.isEmpty ? label : "\(label) (\(state))", elapsed: elapsed)
    }
}
