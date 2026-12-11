import XCTest
@testable import SSHMonCore

@MainActor
final class AirTTYPromptPresenterTests: XCTestCase {
    func testLivePromptsAreReviewedInArrivalOrderWithoutOpeningBackgroundPrompt() async throws {
        let store = ConnectionEventStore()
        var presenter = AirTTYPromptPresenter()
        let first = prompt("z-first", host: "prod-1", session: "terminal")
        let second = prompt("a-second", host: "prod-2", session: "fleet")
        let third = prompt("b-third", host: "prod-3", session: "files")
        let sources: [String: AirTTYPromptPresenter.Source] = ["terminal": .foreground, "files": .foreground]

        try await snapshot(store, epoch: "first", end: 1)
        for (index, prompt) in [first, second, third].enumerated() {
            try await apply(.prompt(prompt), to: store, epoch: "first", sequence: index + 2)
            presenter.update(await store.current, sources: sources)
        }

        XCTAssertEqual(presenter.presentation.current?.prompt, first)
        XCTAssertEqual(presenter.presentation.current?.source, .foreground)
        XCTAssertEqual(presenter.presentation.waiting.map(\.prompt), [second, third])
        XCTAssertEqual(presenter.presentation.queuedCount, 2)
        XCTAssertEqual(presenter.presentation.needsAttentionCount, 3)

        try await apply(.promptClosed(closed(first)), to: store, epoch: "first", sequence: 5)
        presenter.update(await store.current, sources: sources)
        XCTAssertNil(presenter.presentation.current)
        XCTAssertEqual(presenter.presentation.waiting.first?.source, .background)

        presenter.beginReview()
        XCTAssertEqual(presenter.presentation.current?.prompt, second)
        XCTAssertEqual(presenter.presentation.waiting.map(\.prompt), [third])

        try await apply(.promptClosed(closed(second)), to: store, epoch: "first", sequence: 6)
        presenter.update(await store.current, sources: sources)
        XCTAssertEqual(presenter.presentation.current?.prompt, third)
        XCTAssertEqual(presenter.presentation.queuedCount, 0)
    }

    func testCommittedSnapshotDismissesActivePromptAndRemovesMissingWaitingPrompt() async throws {
        let store = ConnectionEventStore()
        var presenter = AirTTYPromptPresenter()
        let active = prompt("a-active", host: "prod-1", session: "terminal")
        let obsolete = prompt("b-obsolete", host: "prod-2", session: "other-fleet")
        let survivor = prompt("c-survivor", host: "prod-3", session: "fleet")
        let sources: [String: AirTTYPromptPresenter.Source] = ["terminal": .foreground]

        try await snapshot(store, epoch: "first", prompts: [survivor, obsolete, active], end: 3)
        presenter.update(await store.current, sources: sources)
        XCTAssertEqual(presenter.presentation.current?.prompt, active)
        XCTAssertEqual(presenter.presentation.waiting.map(\.prompt), [obsolete, survivor])

        let boundary = AirTTYSnapshotBoundary(epoch: "first")
        try await apply(.snapshot(boundary), to: store, epoch: "first", sequence: 0)
        try await apply(.prompt(survivor), to: store, epoch: "first", sequence: 0)
        presenter.update(await store.current, sources: sources)
        XCTAssertEqual(presenter.presentation.current?.prompt, active)

        try await apply(.snapshotEnd(boundary), to: store, epoch: "first", sequence: 4)
        presenter.update(await store.current, sources: sources)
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

    func testSeveralFeaturesShareOneWaitingPositionForTheSameHost() async throws {
        let store = ConnectionEventStore()
        var presenter = AirTTYPromptPresenter()
        let terminal = prompt("terminal", host: "prod-1", session: "terminal", serverID: "node")
        let files = prompt("files", host: "PROD-1", session: "files", serverID: "node")
        let fleet = prompt("fleet", host: "prod-1", session: "fleet", serverID: "node")
        let forwards = prompt("forwards", host: "prod-1", session: "forwards", serverID: "node")
        let otherAccount = prompt("audit", host: "prod-1", session: "audit", serverID: "node", user: "audit")
        let sources: [String: AirTTYPromptPresenter.Source] = ["terminal": .foreground]

        try await snapshot(store, epoch: "first", end: 1)
        for (index, prompt) in [terminal, files, fleet, forwards, otherAccount].enumerated() {
            try await apply(.prompt(prompt), to: store, epoch: "first", sequence: index + 2)
            presenter.update(await store.current, sources: sources)
        }

        XCTAssertEqual(presenter.presentation.current?.prompt, terminal)
        XCTAssertEqual(presenter.presentation.waiting.map(\.prompt), [otherAccount])
        XCTAssertEqual(presenter.presentation.needsAttentionCount, 2)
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
