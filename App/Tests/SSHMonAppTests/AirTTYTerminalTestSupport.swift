import Foundation
import Observation
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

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
    timeout: Duration = airTTYTestHangLimit
) async throws -> String {
    try await waitForTerminalText(token, timeout: timeout, core: { session.core }) { core in
        await core.screenText(
            range: TerminalTextRange(startRow: 0, startCol: 0, endRow: Int.max, endCol: Int.max)
        )
    }
}

@MainActor
func waitForTerminalText(
    _ token: String, timeout: Duration,
    core: @escaping @MainActor () -> TerminalSessionCore?,
    read: @escaping @MainActor (TerminalSessionCore) async -> String
) async throws -> String {
    do {
        return try await withAirTTYTestDeadline("terminal output containing \(token)", timeout: timeout) { @MainActor in
            let (changes, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            defer { continuation.finish() }
            continuation.yield(())
            for await _ in changes {
                // Arm observation before the async read. The last output can
                // arrive while screenText is suspended and never change again.
                let current = withObservationTracking {
                    let current = core()
                    _ = current?.metrics.totalParsedBytes
                    return current
                } onChange: { continuation.yield(()) }
                if let current {
                    let text = await read(current)
                    if current === core(), text.contains(token) { return text }
                }
            }
            throw CancellationError()
        }
    } catch AirTTYTestWaitError.timeout(let label, let elapsed) {
        let bytes = core()?.metrics.totalParsedBytes
        throw AirTTYTestWaitError.timeout(label: "\(label), parsed bytes=\(String(describing: bytes))", elapsed: elapsed)
    }
}

extension XCTestCase {
    @MainActor
    func makeTestAppearanceStore() -> TerminalAppearanceStore {
        TerminalAppearanceStore(defaults: .init())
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
