import Foundation
import Observation
import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore

private enum AirTTYTerminalTestError: Error {
    case timedOut(String)
    case streamFinished(String)
}

func nextAirTTYTestEvent<Value: Sendable>(
    _ stream: AsyncStream<Value>,
    _ description: String
) async throws -> Value {
    try await withThrowingTaskGroup(of: Value.self) { group in
        group.addTask {
            var iterator = stream.makeAsyncIterator()
            guard let item = await iterator.next() else {
                throw AirTTYTerminalTestError.streamFinished(description)
            }
            return item
        }
        group.addTask {
            try await Task.sleep(for: .seconds(3))
            throw AirTTYTerminalTestError.timedOut(description)
        }
        defer { group.cancelAll() }
        guard let item = try await group.next() else {
            throw AirTTYTerminalTestError.streamFinished(description)
        }
        return item
    }
}

@MainActor
func waitForAirTTYTerminalState(
    _ description: String,
    until condition: @escaping @MainActor () -> Bool
) async throws {
    let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    defer { continuation.finish() }
    while !withObservationTracking(condition, onChange: { continuation.yield(()) }) {
        try await nextAirTTYTestEvent(changes, description)
    }
}

@MainActor
func openAirTTYTestTerminal(
    _ session: SSHTerminalSession,
    using service: FakeConnectionService,
    route: AirTTYRoute
) async throws -> FakePTYHandle {
    session.start()
    let handle = try await nextAirTTYTestEvent(service.openedPTYHandles, "PTY open")
    await service.emitRouteUpdate(route, forSession: handle.sessionID)
    await service.emitStateUpdate(.connected, forSession: handle.sessionID)
    try await waitForAirTTYTerminalState("PTY connected with the reported route") {
        session.status == .connected && session.connectionRoute == route
    }
    return handle
}

@MainActor
func observeAirTTYTerminalOutput(_ terminal: SSHShellView, containing token: String) -> AsyncStream<Void> {
    let (output, continuation) = AsyncStream<Void>.makeStream()
    let previous = terminal.outputActivityReceived
    terminal.outputActivityReceived = { [weak terminal] bytes, isAlternateScreen in
        previous?(bytes, isAlternateScreen)
        guard let terminal,
              String(decoding: terminal.getTerminal().getBufferAsData(), as: UTF8.self).contains(token)
        else { return }
        continuation.yield(())
        continuation.finish()
    }
    return output
}
