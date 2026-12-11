import XCTest
@testable import SSHMonCore

@MainActor
final class AirTTYPromptPresenterTests: XCTestCase {
    func testForegroundPromptsPrecedeEarlierBackgroundPromptsAndKeepArrivalOrder() async throws {
        let store = ConnectionEventStore()
        var presenter = AirTTYPromptPresenter()
        let fleet = prompt("z-fleet", host: "prod-1", session: "fleet")
        let terminal = prompt("b-terminal", host: "prod-2", session: "terminal")
        let files = prompt("a-files", host: "prod-3", session: "files")

        try await snapshot(store, epoch: "first", end: 1)
        await store.registerPromptRequest(fleet.sessionID, target: nil, context: .init(source: .background))
        try await apply(.prompt(fleet), to: store, epoch: "first", sequence: 2)
        presenter.update(await store.current)
        XCTAssertNil(presenter.presentation.current)

        for (index, item) in [terminal, files].enumerated() {
            await store.registerPromptRequest(item.sessionID, target: nil, context: .init(source: .foreground))
            try await apply(.prompt(item), to: store, epoch: "first", sequence: index + 3)
            presenter.update(await store.current)
        }
        XCTAssertEqual(presenter.presentation.current?.prompt, terminal)
        XCTAssertEqual(presenter.presentation.waiting.map(\.prompt), [files, fleet])

        try await apply(.promptClosed(closed(terminal)), to: store, epoch: "first", sequence: 5)
        presenter.update(await store.current)
        XCTAssertEqual(presenter.presentation.current?.prompt, files)
        XCTAssertEqual(presenter.presentation.waiting.map(\.prompt), [fleet])

        try await apply(.promptClosed(closed(files)), to: store, epoch: "first", sequence: 6)
        presenter.update(await store.current)
        XCTAssertNil(presenter.presentation.current)
        presenter.beginReview()
        XCTAssertEqual(presenter.presentation.current?.prompt, fleet)
    }

    func testPassiveDismissalLeavesPromptPendingUntilBrokerClosesCancelledPrompt() async throws {
        let store = ConnectionEventStore()
        var presenter = AirTTYPromptPresenter()
        let owner = UUID()
        let terminal = prompt("terminal", host: "prod-1", session: "terminal")
        try await snapshot(store, epoch: "first", end: 1)
        await store.registerPromptRequest(terminal.sessionID, target: nil, context: .init(source: .foreground, owner: owner))
        try await apply(.prompt(terminal), to: store, epoch: "first", sequence: 2)
        presenter.update(await store.current)
        presenter.deferCurrent()
        presenter.update(await store.current)
        XCTAssertNil(presenter.presentation.current)
        XCTAssertEqual(presenter.presentation.needsAttentionCount, 1)
        XCTAssertEqual(presenter.presentation.waiting.first?.prompt, terminal)

        presenter.beginReview(owner: owner)
        XCTAssertEqual(presenter.presentation.current?.prompt, terminal)
        let cancelled = AirTTYPromptClosedEvent(promptID: terminal.id, sessionID: terminal.sessionID, reason: .cancelled)
        try await apply(.promptClosed(cancelled), to: store, epoch: "first", sequence: 3)
        presenter.update(await store.current)
        XCTAssertNil(presenter.presentation.current)
        XCTAssertEqual(presenter.presentation.needsAttentionCount, 0)
    }

    func testCommittedSnapshotDismissesActivePromptAndRemovesMissingWaitingPrompt() async throws {
        let store = ConnectionEventStore()
        var presenter = AirTTYPromptPresenter()
        let active = prompt("a-active", host: "prod-1", session: "terminal")
        let obsolete = prompt("b-obsolete", host: "prod-2", session: "other-fleet")
        let survivor = prompt("c-survivor", host: "prod-3", session: "fleet")

        await store.registerPromptRequest(active.sessionID, target: nil, context: .init(source: .foreground))
        try await snapshot(store, epoch: "first", prompts: [survivor, obsolete, active], end: 3)
        presenter.update(await store.current)
        XCTAssertEqual(presenter.presentation.current?.prompt, active)
        XCTAssertEqual(presenter.presentation.waiting.map(\.prompt), [obsolete, survivor])

        let boundary = AirTTYSnapshotBoundary(epoch: "first")
        try await apply(.snapshot(boundary), to: store, epoch: "first", sequence: 0)
        try await apply(.prompt(survivor), to: store, epoch: "first", sequence: 0)
        presenter.update(await store.current)
        XCTAssertEqual(presenter.presentation.current?.prompt, active)

        try await apply(.snapshotEnd(boundary), to: store, epoch: "first", sequence: 4)
        presenter.update(await store.current)
        XCTAssertNil(presenter.presentation.current)
        XCTAssertEqual(presenter.presentation.waiting.map(\.prompt), [survivor])
    }

    func testNewEpochClearsOldPromptsAndDoesNotReuseSelectedIdentity() async throws {
        let store = ConnectionEventStore()
        var presenter = AirTTYPromptPresenter()
        let old = prompt("a-reused", host: "prod-1", session: "old-fleet")
        let abandoned = prompt("b-abandoned", host: "prod-2", session: "other-fleet")
        try await snapshot(store, epoch: "old", prompts: [old, abandoned], end: 2)
        presenter.update(await store.current)
        presenter.beginReview()
        let oldIdentity = try XCTUnwrap(presenter.presentation.current?.id)

        await store.disconnected()
        let disconnected = await store.current
        XCTAssertEqual(disconnected.prompts.count, 2)
        presenter.update(disconnected)
        XCTAssertNil(presenter.presentation.current)
        XCTAssertEqual(presenter.presentation.needsAttentionCount, 0)

        let fresh = prompt(old.id, host: "new-host", session: "new-fleet")
        try await snapshot(store, epoch: "new", prompts: [fresh], end: 1)
        presenter.update(await store.current)
        XCTAssertNil(presenter.presentation.current)
        XCTAssertEqual(presenter.presentation.waiting.map(\.prompt), [fresh])
        presenter.beginReview()
        XCTAssertNotEqual(presenter.presentation.current?.id, oldIdentity)
        XCTAssertEqual(presenter.presentation.current?.id.epoch, "new")
    }

    func testEachBrokerPromptRemainsVisibleEvenIfItsHostMatchesAnotherPrompt() async throws {
        let store = ConnectionEventStore()
        var presenter = AirTTYPromptPresenter()
        let first = prompt("terminal", host: "prod-1", session: "terminal", serverID: "node")
        let second = prompt("files", host: "prod-1", session: "files", serverID: "node")

        try await snapshot(store, epoch: "first", end: 1)
        try await apply(.prompt(first), to: store, epoch: "first", sequence: 2)
        presenter.update(await store.current)
        try await apply(.prompt(second), to: store, epoch: "first", sequence: 3)
        presenter.update(await store.current)
        XCTAssertEqual(presenter.presentation.waiting.map(\.prompt), [first, second])
        XCTAssertEqual(presenter.presentation.needsAttentionCount, 2)
    }

    func testPasswordConfirmationRequiresConnectedForThePromptSessionAndEpoch() throws {
        let password = prompt("password", host: "prod-1", session: "terminal")
        var presenter = AirTTYPromptPresenter()
        var state = ConnectionEventState(
            prompts: [password.id: password],
            link: .up(epoch: "first"),
            promptRequests: [password.sessionID: .init(context: .init(source: .foreground), target: nil)]
        )
        presenter.update(state)
        let item = try XCTUnwrap(presenter.presentation.current)

        state.prompts.removeAll()
        state.sessions["other"] = .init(state: .connected)
        XCTAssertEqual(AirTTYPromptPresenter.passwordConfirmation(for: item, in: state), .waiting)

        state.sessions[password.sessionID] = .init(state: .failed(error: AirTTYConnError(code: .authFailed, message: "Fixture password rejected")))
        XCTAssertEqual(AirTTYPromptPresenter.passwordConfirmation(for: item, in: state), .discard)

        state.sessions[password.sessionID] = .init(state: .connected)
        XCTAssertEqual(AirTTYPromptPresenter.passwordConfirmation(for: item, in: state), .confirmed)

        state.link = .up(epoch: "second")
        XCTAssertEqual(AirTTYPromptPresenter.passwordConfirmation(for: item, in: state), .discard)
    }

    private func prompt(
        _ id: String,
        host: String,
        session: String,
        serverID: String? = nil,
        user: String = "deploy"
    ) -> AirTTYPrompt {
        AirTTYPrompt(
            promptID: id,
            sessionID: session,
            kind: .password,
            host: host,
            port: 22,
            username: user,
            title: "Password",
            serverID: serverID
        )
    }

    private func closed(_ prompt: AirTTYPrompt) -> AirTTYPromptClosedEvent {
        AirTTYPromptClosedEvent(promptID: prompt.id, sessionID: prompt.sessionID, reason: .answered)
    }

    private func snapshot(
        _ store: ConnectionEventStore,
        epoch: String,
        prompts: [AirTTYPrompt] = [],
        end: Int
    ) async throws {
        let boundary = AirTTYSnapshotBoundary(epoch: epoch)
        try await apply(.snapshot(boundary), to: store, epoch: epoch, sequence: 0)
        for prompt in prompts {
            try await apply(.prompt(prompt), to: store, epoch: epoch, sequence: 0)
        }
        try await apply(.snapshotEnd(boundary), to: store, epoch: epoch, sequence: end)
    }

    private func apply(
        _ payload: AirTTYSSEEventPayload,
        to store: ConnectionEventStore,
        epoch: String,
        sequence: Int
    ) async throws {
        let cursor = try XCTUnwrap(AirTTYEventCursor("\(epoch):\(sequence)"))
        try await store.apply(AirTTYSSEEventEnvelope(cursor: cursor, payload: payload))
    }
}
