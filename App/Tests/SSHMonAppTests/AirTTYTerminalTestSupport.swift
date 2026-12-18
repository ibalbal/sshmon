import Foundation
import Observation
import SSHMonTestSupport
import SwiftTerm
import XCTest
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

extension XCTestCase {
    @MainActor
    func makeTestAppearanceStore() -> TerminalAppearanceStore {
        let ephemeral = SSHTerminalAppearance.makeEphemeralDemoStore(tag: "test.\(UUID().uuidString)")
        addTeardownBlock {
            SSHTerminalAppearance.discardEphemeralDemoStore(suiteName: ephemeral.suiteName)
        }
        return ephemeral.store
    }

    /// Points the process-wide prompt presentation at a test client and hands it back unobserved at teardown.
    /// `SSHTerminalSession` resolves its binding registry through this singleton, so a fixture registry left behind
    /// would make every later test's saved server look retired.
    @MainActor
    func observeSharedPresentation(
        _ client: ConnectionClient,
        credentialStore: (any AirTTYCredentialStore)?,
        bindingRegistry: AirTTYCredentialBindingRegistry
    ) {
        AirTTYConnectionPresentation.shared.observe(
            client, bindingRegistry: bindingRegistry,
            passwordCommitter: credentialStore.map { TestPasswordCommitter(store: $0, registry: bindingRegistry) }
        )
        addTeardownBlock { @MainActor in AirTTYConnectionPresentation.shared.stopObserving(client) }
    }
}
