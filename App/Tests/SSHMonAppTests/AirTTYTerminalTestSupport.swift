import Foundation
import Observation
import SSHMonTestSupport
import SwiftTerm
@testable import SSHMonApp
@testable import SSHMonCore

@MainActor
func waitForAirTTYTerminalState(
    _ label: String,
    timeout: Duration = .seconds(3),
    until condition: @escaping @MainActor () -> Bool
) async throws {
    let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    defer { continuation.finish() }
    let observe: @MainActor () -> Bool = {
        withObservationTracking(condition, onChange: { continuation.yield(()) })
    }
    try Task.checkCancellation()
    if observe() { return }

    try await nextAirTTYTestEvent(changes, label, timeout: timeout, matching: { @MainActor _ in
        observe() ? () : nil
    })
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

@MainActor
func observeAirTTYStatusToast(in session: SSHTerminalSession) -> AsyncStream<String> {
    let (messages, continuation) = AsyncStream<String>.makeStream()
    let overlay = session.overlayState
    let snapshot: @MainActor @Sendable () -> Void = { [weak overlay] in
        if let message = overlay?.statusToastMessage {
            continuation.yield(message)
            continuation.finish()
        }
    }
    withObservationTracking {
        _ = overlay.statusToastMessage
    } onChange: { [weak overlay] in
        MainActor.assumeIsolated {
            guard let overlay else { return }
            // Observation fires before the mutation. Sample after display, and
            // also before removal in case the main queue has yet to sample it.
            withObservationTracking {
                _ = overlay.statusToastMessage
            } onChange: {
                MainActor.assumeIsolated { snapshot() }
            }
            DispatchQueue.main.async { snapshot() }
        }
    }
    return messages
}
