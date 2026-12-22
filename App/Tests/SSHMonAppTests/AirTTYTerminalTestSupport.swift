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
    if handle.route != route {
        handle.emitEvent(.routeChanged(route))
    }
    await service.emitRouteUpdate(route, forSession: handle.sessionID)
    await service.emitStateUpdate(.connected, forSession: handle.sessionID)
    try await waitForAirTTYTerminalState("PTY connected with the reported route") {
        session.status == .connected && session.connectionRoute == route
    }
    return handle
}

@MainActor
func terminalScreenText(of core: TerminalSessionCore) async -> String {
    await core.waitUntilParserIdle()
    return await core.screenText(
        range: TerminalTextRange(startRow: 0, startCol: 0, endRow: Int.max, endCol: Int.max)
    )
}

@MainActor
func terminalScreenText(of session: SSHTerminalSession) async -> String {
    guard let core = session.core else { return "" }
    return await terminalScreenText(of: core)
}

func feedIntoStateGuard(_ stateGuard: TerminalStateGuard, text: String) {
    let bytes = Array(text.utf8)
    var offset = 0
    while offset < bytes.count {
        let consumed = stateGuard.feed(bytes[offset...], budget: TerminalParseBudget())
        precondition(consumed > 0, "TerminalStateGuard.feed made no progress")
        offset += consumed
    }
}

@MainActor
func waitForAirTTYTerminalOutput(
    _ session: SSHTerminalSession,
    containing token: String,
    timeout: Duration = .seconds(3)
) async throws -> String {
    try await withAirTTYTestDeadline("terminal output containing \(token)", timeout: timeout) { @MainActor in
        while true {
            try Task.checkCancellation()
            if let core = session.core {
                let text = await core.screenText(
                    range: TerminalTextRange(startRow: 0, startCol: 0, endRow: Int.max, endCol: Int.max)
                )
                if text.contains(token) { return text }
            }
            let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            defer { continuation.finish() }
            let initialBytes = session.core?.metrics.totalParsedBytes
            let initialCoreID = session.core.map(ObjectIdentifier.init)
            let alreadyChanged: Bool = withObservationTracking {
                session.core?.metrics.totalParsedBytes != initialBytes
                    || session.core.map(ObjectIdentifier.init) != initialCoreID
            } onChange: {
                continuation.yield(())
            }
            if !alreadyChanged {
                await withTaskCancellationHandler {
                    var iterator = changes.makeAsyncIterator()
                    _ = await iterator.next()
                } onCancel: {
                    continuation.finish()
                }
            }
        }
    }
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
