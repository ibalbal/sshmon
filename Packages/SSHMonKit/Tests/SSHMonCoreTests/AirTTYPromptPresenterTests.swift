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
        XCTAssertTrue(disconnected.prompts.isEmpty)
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

    func testPasswordConfirmationSeparatesTargetAndHop() throws {
        let jump = SSHJumpChannel(name: "jump", host: "jump", username: "ops")
        var server = ServerDefinition(host: "target", username: "ops", usesSSHConfig: false)
        server.jumpChannelID = jump.id
        let registry = AirTTYCredentialBindingRegistry()
        registry.syncSnapshot(servers: [server], jumps: [jump])
        let target = try server.sshConfiguration(jumpChain: [jump]).connectionTarget { _ in .init() }
        let request = AirTTYPromptRequest(context: .init(source: .foreground), target: target,
                                          snapshot: registry.snapshot(for: target))
        for index in [nil, 0, 1] as [Int?] {
            var challenge = prompt("password", host: "target", session: "terminal")
            challenge.jumpHop = index
            let state = ConnectionEventState(prompts: [challenge.id: challenge], link: .up(epoch: "one"),
                                             promptRequests: [challenge.sessionID: request])
            var presenter = AirTTYPromptPresenter()
            presenter.update(state)
            let item = try XCTUnwrap(presenter.presentation.current)
            XCTAssertEqual(AirTTYPromptPresenter.passwordConfirmation(for: item, in: state,
                outcome: .init(index: 1, promptID: challenge.id, passwordAccepted: true)), index == nil ? .confirmed : .discard)
            XCTAssertEqual(AirTTYPromptPresenter.passwordConfirmation(for: item, in: state,
                outcome: .init(index: 0, promptID: challenge.id, passwordAccepted: true)),
                index == 0 ? .confirmed : .discard)
        }
    }

    func testConnectedAloneNeverConfirmsPasswordAndEpochChangeDiscards() throws {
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
        XCTAssertEqual(AirTTYPromptPresenter.passwordConfirmation(for: item, in: state), .waiting)

        state.link = .up(epoch: "second")
        XCTAssertEqual(AirTTYPromptPresenter.passwordConfirmation(for: item, in: state), .discard)
    }

    func testSameEpochDisconnectAndReconnectDoesNotReAutoPresentButAllowsExplicitReview() async throws {
        let store = ConnectionEventStore()
        var presenter = AirTTYPromptPresenter()
        let owner = UUID()
        let p1 = prompt("p-1", host: "prod-1", session: "terminal")
        var autoAppearances: [AirTTYPromptPresenter.Item.ID] = []

        func applyUpdate(_ state: ConnectionEventState) {
            let previous = presenter.presentation.current?.id
            presenter.update(state)
            let next = presenter.presentation.current?.id
            if previous == nil, let next { autoAppearances.append(next) }
        }

        try await snapshot(store, epoch: "e1", end: 1)
        await store.registerPromptRequest(p1.sessionID, target: nil, context: .init(source: .foreground, owner: owner))
        try await apply(.prompt(p1), to: store, epoch: "e1", sequence: 2)
        applyUpdate(await store.current)
        XCTAssertEqual(presenter.presentation.current?.id, .init(epoch: "e1", promptID: "p-1"))
        XCTAssertEqual(autoAppearances, [.init(epoch: "e1", promptID: "p-1")])

        // SSE disconnect hides current prompt while retaining auto-presented record.
        await store.disconnected()
        applyUpdate(await store.current)
        XCTAssertNil(presenter.presentation.current)
        XCTAssertEqual(presenter.presentation.needsAttentionCount, 0)

        // Reconnect alone does not restore prompts. Only a directed redelivery can do that.
        await store.updateLink(.up(epoch: "e1"))
        applyUpdate(await store.current)
        XCTAssertTrue(presenter.presentation.waiting.isEmpty)
        await store.apply(.prompt(p1))
        applyUpdate(await store.current)
        XCTAssertNil(presenter.presentation.current)
        XCTAssertEqual(presenter.presentation.waiting.map(\.prompt), [p1])
        XCTAssertEqual(presenter.presentation.needsAttentionCount, 1)

        // Same-epoch snapshot replay containing the same prompt must NOT re-auto-present.
        try await snapshot(store, epoch: "e1", prompts: [p1], end: 3)
        applyUpdate(await store.current)
        XCTAssertNil(presenter.presentation.current)
        XCTAssertEqual(presenter.presentation.waiting.map(\.prompt), [p1])
        XCTAssertEqual(autoAppearances, [.init(epoch: "e1", promptID: "p-1")])

        // Explicit user review re-opens the waiting prompt, and subsequent updates keep it open.
        presenter.beginReview(owner: owner)
        XCTAssertEqual(presenter.presentation.current?.id, .init(epoch: "e1", promptID: "p-1"))
        applyUpdate(await store.current)
        XCTAssertEqual(presenter.presentation.current?.id, .init(epoch: "e1", promptID: "p-1"))
        XCTAssertEqual(autoAppearances, [.init(epoch: "e1", promptID: "p-1")])

        // Passive dismiss returns it to waiting without re-auto-presenting.
        presenter.deferCurrent()
        applyUpdate(await store.current)
        XCTAssertNil(presenter.presentation.current)
        XCTAssertEqual(presenter.presentation.waiting.map(\.prompt), [p1])
        presenter.beginReview(owner: owner)
        XCTAssertEqual(presenter.presentation.current?.id, .init(epoch: "e1", promptID: "p-1"))
    }

    func testLegitimateNewChallengeAutoPresentsOnceAndReplayedClosedPromptDoesNot() async throws {
        let store = ConnectionEventStore()
        var presenter = AirTTYPromptPresenter()
        let p1 = prompt("p-1", host: "prod-1", session: "terminal")
        let p2 = prompt("p-2", host: "prod-1", session: "terminal")
        var autoAppearances: [AirTTYPromptPresenter.Item.ID] = []

        func applyUpdate(_ state: ConnectionEventState) {
            let previous = presenter.presentation.current?.id
            presenter.update(state)
            let next = presenter.presentation.current?.id
            if previous == nil, let next { autoAppearances.append(next) }
        }

        try await snapshot(store, epoch: "e1", end: 1)
        await store.registerPromptRequest(p1.sessionID, target: nil, context: .init(source: .foreground))
        try await apply(.prompt(p1), to: store, epoch: "e1", sequence: 2)
        applyUpdate(await store.current)
        XCTAssertEqual(presenter.presentation.current?.prompt, p1)

        // Closing p-1 and replaying the exact same (e1, p-1) must not re-auto-present.
        try await apply(.promptClosed(closed(p1)), to: store, epoch: "e1", sequence: 3)
        applyUpdate(await store.current)
        XCTAssertNil(presenter.presentation.current)
        try await apply(.prompt(p1), to: store, epoch: "e1", sequence: 4)
        applyUpdate(await store.current)
        XCTAssertNil(presenter.presentation.current)
        XCTAssertEqual(presenter.presentation.waiting.map(\.prompt), [p1])
        try await apply(.promptClosed(closed(p1)), to: store, epoch: "e1", sequence: 5)
        applyUpdate(await store.current)

        // A legitimate new challenge (p-2) on the same epoch auto-presents once.
        try await apply(.prompt(p2), to: store, epoch: "e1", sequence: 6)
        applyUpdate(await store.current)
        XCTAssertEqual(presenter.presentation.current?.prompt, p2)

        // Disconnect + same-epoch reconnect does not re-auto-present p-2 either.
        await store.disconnected()
        applyUpdate(await store.current)
        try await snapshot(store, epoch: "e1", prompts: [p2], end: 7)
        applyUpdate(await store.current)
        XCTAssertNil(presenter.presentation.current)
        XCTAssertEqual(presenter.presentation.waiting.map(\.prompt), [p2])
        XCTAssertEqual(autoAppearances, [
            .init(epoch: "e1", promptID: "p-1"),
            .init(epoch: "e1", promptID: "p-2")
        ])
    }

    func testEpochAdvanceClearsAutoPresentedHistoryAndKeepsStateBounded() async throws {
        let store = ConnectionEventStore()
        var presenter = AirTTYPromptPresenter()
        var autoAppearances: [AirTTYPromptPresenter.Item.ID] = []

        func applyUpdate(_ state: ConnectionEventState) {
            let previous = presenter.presentation.current?.id
            presenter.update(state)
            let next = presenter.presentation.current?.id
            if previous == nil, let next { autoAppearances.append(next) }
        }

        try await snapshot(store, epoch: "e1", end: 1)
        await store.registerPromptRequest("terminal", target: nil, context: .init(source: .foreground))
        let total = AirTTYPromptPresenter.maxRetiredAutoPresented + 40
        var seq = 2
        for index in 0..<total {
            let item = prompt("p-\(index)", host: "prod-1", session: "terminal")
            try await apply(.prompt(item), to: store, epoch: "e1", sequence: seq)
            seq += 1
            applyUpdate(await store.current)
            XCTAssertEqual(presenter.presentation.current?.id, .init(epoch: "e1", promptID: "p-\(index)"))
            try await apply(.promptClosed(closed(item)), to: store, epoch: "e1", sequence: seq)
            seq += 1
            applyUpdate(await store.current)
            XCTAssertNil(presenter.presentation.current)
        }
        XCTAssertEqual(autoAppearances.count, total)
        XCTAssertEqual(presenter.autoPresentedRecordCount, AirTTYPromptPresenter.maxRetiredAutoPresented)

        // Advancing to a new epoch clears prior auto-presented records and allows fresh auto-presentation.
        await store.disconnected()
        applyUpdate(await store.current)
        try await snapshot(store, epoch: "e2", end: 1)
        applyUpdate(await store.current)
        XCTAssertEqual(presenter.autoPresentedRecordCount, 0)

        let reusedInNewEpoch = prompt("p-0", host: "prod-1", session: "terminal")
        try await apply(.prompt(reusedInNewEpoch), to: store, epoch: "e2", sequence: 2)
        applyUpdate(await store.current)
        XCTAssertEqual(presenter.presentation.current?.id, .init(epoch: "e2", promptID: "p-0"))
        XCTAssertEqual(presenter.autoPresentedRecordCount, 1)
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

/// Records real `AirTTYPromptPresenter` transitions (nil->prompt, promptA->promptB, prompt->nil) with zero Set dedup.
actor PromptPresentationRecorder {
    struct Switch: Equatable, Sendable { let from, to: AirTTYPromptPresenter.Item.ID }
    struct Snapshot: Equatable, Sendable {
        let link: AirTTYDaemonLink
        let daemonStatusRevision: UInt64?
        let current: AirTTYPromptPresenter.Item.ID?
        let waiting, autoAppearances, manualReviewAppearances, hides: [AirTTYPromptPresenter.Item.ID]
        let switches: [Switch]
    }

    private var presenter = AirTTYPromptPresenter(), link: AirTTYDaemonLink = .down, daemonStatusRevision: UInt64?
    private var autoAppearances: [AirTTYPromptPresenter.Item.ID] = [], manualReviewAppearances: [AirTTYPromptPresenter.Item.ID] = []
    private var switches: [Switch] = [], hides: [AirTTYPromptPresenter.Item.ID] = []
    private var waiters: [UUID: (predicate: @Sendable (Snapshot) -> Bool, gate: ConnectionScriptGate)] = [:]
    private var task: Task<Void, Never>?

    func start(observing client: ConnectionClient) async {
        let updates = await client.events.updates()
        task = Task { [weak self] in
            for await state in updates { guard !Task.isCancelled, let self else { break }; await self.apply(state) }
        }
    }

    private func apply(_ state: ConnectionEventState) {
        let previous = presenter.presentation.current?.id
        link = state.link; daemonStatusRevision = state.daemonStatusRevision
        presenter.update(state)
        let next = presenter.presentation.current?.id
        if previous == nil, let next { autoAppearances.append(next) }
        else if let previous, let next, previous != next { switches.append(Switch(from: previous, to: next)) }
        else if let previous, next == nil { hides.append(previous) }
        notifyWaiters()
    }

    func beginReview(owner: UUID? = nil) -> AirTTYPromptPresenter.Item.ID? {
        let previous = presenter.presentation.current?.id
        presenter.beginReview(owner: owner)
        let next = presenter.presentation.current?.id
        if previous == nil, let next { manualReviewAppearances.append(next) }
        notifyWaiters()
        return next
    }

    func waitUntil(_ label: String, timeout: Duration = .seconds(5), where predicate: @escaping @Sendable (Snapshot) -> Bool) async throws -> Snapshot {
        let initial = currentSnapshot()
        if predicate(initial) { return initial }
        let id = UUID(), gate = ConnectionScriptGate()
        waiters[id] = (predicate, gate)
        defer { waiters.removeValue(forKey: id) }
        try await gate.wait(label, timeout: timeout)
        return currentSnapshot()
    }

    func stop() async -> Snapshot {
        let running = task; task = nil; running?.cancel()
        let pending = waiters; waiters.removeAll()
        for waiter in pending.values { waiter.gate.fail(CancellationError()) }
        await running?.value
        return currentSnapshot()
    }

    private func notifyWaiters() {
        let snap = currentSnapshot()
        var matched: [UUID] = []
        for (id, waiter) in waiters where waiter.predicate(snap) { matched.append(id); waiter.gate.release() }
        for id in matched { waiters.removeValue(forKey: id) }
    }

    private func currentSnapshot() -> Snapshot {
        Snapshot(
            link: link, daemonStatusRevision: daemonStatusRevision, current: presenter.presentation.current?.id,
            waiting: presenter.presentation.waiting.map(\.id), autoAppearances: autoAppearances,
            manualReviewAppearances: manualReviewAppearances, hides: hides, switches: switches
        )
    }
}
