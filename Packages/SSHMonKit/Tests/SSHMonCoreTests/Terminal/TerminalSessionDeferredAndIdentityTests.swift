#if DEBUG
import Foundation
import Observation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalSessionDeferredAndIdentityTests: XCTestCase {
    private let size = TerminalSize(cols: 40, rows: 10)
    private let t0 = Date(timeIntervalSince1970: 1_700_001_200)

    private func makeCheckpoint(
        id: UUID = UUID(),
        ptySessionID: String? = "pty-1",
        streamOffset: UInt64 = 12,
        shellGeneration: UInt64? = 1,
        accountID: String = "acct-main",
        hostNodeID: String = "node-1",
        payload: String = "RestoredScreen",
        corrupt: Bool = false
    ) throws -> TerminalCheckpoint {
        let state: Data
        if corrupt {
            state = Data([0xDE, 0xAD, 0xBE, 0xEF])
        } else {
            let guardState = TerminalStateGuard(options: TerminalOptions(cols: size.cols, rows: size.rows, scrollback: 200))
            if !payload.isEmpty { _ = guardState.feed(Array(payload.utf8)[...]) }
            _ = guardState.drainEvents()
            state = try guardState.serializeState()
        }
        return TerminalCheckpoint(
            sessionID: id,
            ptySessionID: ptySessionID,
            streamOffset: streamOffset,
            shellGeneration: ptySessionID == nil ? nil : shellGeneration,
            accountID: accountID,
            hostNodeID: hostNodeID,
            cols: size.cols,
            rows: size.rows,
            state: state,
            title: "Title",
            workingDirectory: "/work",
            savedAt: t0
        )
    }

    private func loadRead(
        from store: TerminalCheckpointStore,
        sessionID: UUID,
        context: TerminalCheckpointContext
    ) async throws -> AirTTYCheckpointRead {
        let access = try XCTUnwrap(store.access(for: context))
        let loaded = try await store.load(sessionID: sessionID, using: access)
        return try XCTUnwrap(loaded)
    }

    // MARK: - Item 1 & 3: Core.isAwaitingDeferredAttach

    func testCorruptCheckpointFallbackStagesPermitAndReportsIsAwaitingDeferredAttach() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let login = try XCTUnwrap(store.signIn(account: "acct-corrupt-flag"))
        let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)
        let cp = try makeCheckpoint(
            ptySessionID: "pty-corrupt-flag",
            accountID: "acct-corrupt-flag",
            hostNodeID: "node-1",
            corrupt: true
        )
        try await store.save(cp)
        let read = try await loadRead(from: store, sessionID: cp.sessionID, context: ctx)

        let transport = FakeTerminalPTYTransport()
        let core = TerminalSessionCore(
            id: cp.sessionID,
            transport: transport,
            appearance: makeIsolatedAppearance(),
            checkpoints: store,
            checkpointing: ctx,
            hostingResolver: TestHostingResolver(.localDaemon),
            restoring: read,
            restorationMode: .deferredAttach,
            initialSize: size
        )

        XCTAssertFalse(core.isAwaitingDeferredAttach, "Before start(), attachIfDeferred() is not yet armed")
        XCTAssertEqual(core.hostedPTYSessionID, "pty-corrupt-flag")

        core.start()
        await core.waitForRestoreTask()

        // Counterexample: after corrupt checkpoint fallback, state.link is NOT .restored,
        // yet Core still holds a staged fallback start permit awaiting attachIfDeferred().
        XCTAssertEqual(core.state.link, .connecting)
        XCTAssertTrue(core.isAwaitingDeferredAttach, "Corrupt checkpoint fallback must report isAwaitingDeferredAttach == true")
        XCTAssertEqual(core.hostedPTYSessionID, "pty-corrupt-flag")
        let callsBefore = await transport.calls
        XCTAssertTrue(callsBefore.isEmpty)

        // Unattached deferred Core has no attachment identity; mismatched terminating forget keeps permit & flag intact.
        XCTAssertNil(core.currentAttachmentIdentity)
        let foreignID = try await makeProbeAttachmentIdentity(size: size)
        let unconfirmed = await core.forget(.terminating(expecting: foreignID))
        XCTAssertEqual(unconfirmed, .targetChanged)
        XCTAssertTrue(core.isAwaitingDeferredAttach)

        // Foreground focus launches the staged permit and clears isAwaitingDeferredAttach.
        let result = await core.attachIfDeferred()
        XCTAssertEqual(result, .started)
        XCTAssertFalse(core.isAwaitingDeferredAttach)
        let callsAfter = await transport.calls
        XCTAssertEqual(callsAfter, [.start(.restore(.init(ptySessionID: "pty-corrupt-flag", resumeOffset: 0)))])
        await transport.finishStream()
    }

    func testIsAwaitingDeferredAttachLifecycleForValidNoCheckpointUnmanagedAutomaticAndRevocation() async throws {
        // 1. Valid checkpoint -> true after start, false after revocation.
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let login = try XCTUnwrap(store.signIn(account: "acct-def-valid"))
            let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)
            let cp = try makeCheckpoint(ptySessionID: "pty-valid", accountID: "acct-def-valid", hostNodeID: "node-1")
            try await store.save(cp)
            let read = try await loadRead(from: store, sessionID: cp.sessionID, context: ctx)

            let core = TerminalSessionCore(
                id: cp.sessionID, transport: FakeTerminalPTYTransport(), appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon),
                restoring: read, restorationMode: .deferredAttach, initialSize: size
            )
            XCTAssertFalse(core.isAwaitingDeferredAttach)
            core.start()
            await core.waitForRestoreTask()
            XCTAssertTrue(core.isAwaitingDeferredAttach)
            XCTAssertEqual(core.hostedPTYSessionID, "pty-valid")

            try await store.removeAll(for: login)
            XCTAssertFalse(core.isAwaitingDeferredAttach, "Revoked login must clear isAwaitingDeferredAttach")
            XCTAssertNil(core.hostedPTYSessionID, "Revoked login must redact hostedPTYSessionID")
        }

        // 2. No checkpoint deferredAttach -> true after start, false after detach.
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let login = try XCTUnwrap(store.signIn(account: "acct-def-nocp"))
            let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)
            let core = TerminalSessionCore(
                transport: FakeTerminalPTYTransport(), appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon),
                restoring: nil, restorationMode: .deferredAttach, opening: .new, initialSize: size
            )
            core.start()
            XCTAssertTrue(core.isAwaitingDeferredAttach)
            await core.detach()
            XCTAssertFalse(core.isAwaitingDeferredAttach)
        }

        // 3. Unmanaged checkpoint (.inProcess, ptySessionID == nil) ends restore -> false.
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let login = try XCTUnwrap(store.signIn(account: "acct-def-unmanaged"))
            let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)
            let cp = try makeCheckpoint(ptySessionID: nil, accountID: "acct-def-unmanaged", hostNodeID: "node-1")
            try await store.save(cp)
            let read = try await loadRead(from: store, sessionID: cp.sessionID, context: ctx)

            let core = TerminalSessionCore(
                id: cp.sessionID, transport: FakeTerminalPTYTransport(), appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.inProcess),
                restoring: read, restorationMode: .deferredAttach, initialSize: size
            )
            core.start()
            await core.waitForRestoreTask()
            XCTAssertFalse(core.isAwaitingDeferredAttach)
            XCTAssertNil(core.hostedPTYSessionID)
        }

        // 4. .automatic and .historyOnly are never awaiting deferred attach.
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let login = try XCTUnwrap(store.signIn(account: "acct-def-modes"))
            let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)
            let cp = try makeCheckpoint(ptySessionID: "pty-hist", accountID: "acct-def-modes", hostNodeID: "node-1")
            try await store.save(cp)
            let read = try await loadRead(from: store, sessionID: cp.sessionID, context: ctx)

            let historyCore = TerminalSessionCore(
                id: cp.sessionID, transport: FakeTerminalPTYTransport(), appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon),
                restoring: read, restorationMode: .historyOnly, initialSize: size
            )
            historyCore.start()
            await historyCore.waitForRestoreTask()
            XCTAssertFalse(historyCore.isAwaitingDeferredAttach)
            XCTAssertEqual(historyCore.hostedPTYSessionID, "pty-hist")

            let autoTransport = FakeTerminalPTYTransport()
            let autoCore = TerminalSessionCore(
                transport: autoTransport, appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon),
                restoring: nil, restorationMode: .automatic, opening: .new, initialSize: size
            )
            autoCore.start()
            XCTAssertFalse(autoCore.isAwaitingDeferredAttach)
            await autoTransport.finishStream()
        }
    }

    // MARK: - Item 2 & 3: Core.hostedPTYSessionID

    func testHostedPTYSessionIDPersistsAcrossDisconnectReconnectDaemonRestartEndAndUpdatesOnReplacement() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let transport = FakeTerminalPTYTransport()
        let core = TerminalSessionCore(
            transport: transport,
            appearance: makeIsolatedAppearance(),
            checkpoints: store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.peerDaemon(nodeID: "peer-mac")),
            opening: .new,
            initialSize: size
        )

        XCTAssertNil(core.hostedPTYSessionID)
        core.start()
        await transport.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-persist-1", accessScope: .owner)))
        let attached = await waitUntil(core) {
            if case .attached = $0.state.link { return true }
            return false
        }
        XCTAssertTrue(attached)
        XCTAssertEqual(core.hostedPTYSessionID, "pty-persist-1")

        // Disconnect / reconnecting clears attached info from state.link, but hostedPTYSessionID stays intact.
        await transport.inject(.reconnecting(attempt: 1, retryInSeconds: 2.0))
        let reconnecting = await waitUntil(core) {
            if case .reconnecting = $0.state.link { return true }
            return false
        }
        XCTAssertTrue(reconnecting)
        XCTAssertEqual(core.hostedPTYSessionID, "pty-persist-1")

        // Daemon restart clears sessionID and link, but hostedPTYSessionID stays intact.
        await transport.inject(.daemonRestarting)
        let restarting = await waitUntil(core) { $0.state.link == .daemonRestarting }
        XCTAssertTrue(restarting)
        XCTAssertEqual(core.hostedPTYSessionID, "pty-persist-1")

        // Reconnected keeps the same hostedPTYSessionID.
        await transport.inject(.reconnected)
        let reconnected = await waitUntil(core) {
            if case .attached = $0.state.link { return true }
            return false
        }
        XCTAssertTrue(reconnected)
        XCTAssertEqual(core.hostedPTYSessionID, "pty-persist-1")

        // Host replacement updates hostedPTYSessionID to the new managed PTY ID.
        await transport.inject(.attached(makeTestAttachedInfo(
            sessionID: "sess-2", ptySessionID: "pty-persist-2",
            shellGeneration: 1, replacedSession: true, accessScope: .owner
        )))
        let replaced = await waitUntil(core) { $0.hostedPTYSessionID == "pty-persist-2" }
        XCTAssertTrue(replaced)

        // Stream end / disconnect preserves hostedPTYSessionID for dedup.
        await transport.inject(.ended(exitCode: nil, error: AirTTYConnError(code: .unreachable, message: "lost")))
        let ended = await waitUntil(core) {
            if case .ended = $0.state.link { return true }
            return false
        }
        XCTAssertTrue(ended)
        XCTAssertEqual(core.hostedPTYSessionID, "pty-persist-2")
    }

    func testHostedPTYSessionIDSurvivesCoalescedAttachAndEndAndStaysNilForInProcessAndExplicitRestore() async throws {
        // 1. Rapid coalesced .attached + .ended still captures hostedPTYSessionID.
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let transport = FakeTerminalPTYTransport(script: [
                .attached(makeTestAttachedInfo(ptySessionID: "pty-coalesced", accessScope: .owner)),
                .ended(exitCode: nil, error: AirTTYConnError(code: .unreachable, message: "drop"))
            ])
            let core = TerminalSessionCore(
                transport: transport, appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: nil,
                hostingResolver: TestHostingResolver(.localDaemon),
                opening: .new, initialSize: size
            )
            core.start()
            let ended = await waitUntil(core) {
                if case .ended = $0.state.link { return true }
                return false
            }
            XCTAssertTrue(ended)
            XCTAssertEqual(core.hostedPTYSessionID, "pty-coalesced")
        }

        // 2. .inProcess hosting never reports a hostedPTYSessionID even if transport supplies a synthetic ptySessionID.
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let transport = FakeTerminalPTYTransport()
            let core = TerminalSessionCore(
                transport: transport, appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: nil,
                hostingResolver: TestHostingResolver(.inProcess),
                opening: .new, initialSize: size
            )
            core.start()
            await transport.inject(.attached(makeTestAttachedInfo(ptySessionID: "inproc-synthetic", accessScope: .owner)))
            let attached = await waitUntil(core) {
                if case .attached = $0.state.link { return true }
                return false
            }
            XCTAssertTrue(attached)
            XCTAssertNil(core.hostedPTYSessionID)
            await transport.finishStream()
        }

        // 3. Explicit .restore opening exposes hostedPTYSessionID before attach and across disconnect.
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let transport = FakeTerminalPTYTransport()
            let core = TerminalSessionCore(
                transport: transport, appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: nil,
                hostingResolver: TestHostingResolver(.peerDaemon(nodeID: "peer-1")),
                opening: .restore(AirTTYPTYResume(ptySessionID: "pty-explicit", resumeOffset: 0)),
                initialSize: size
            )
            XCTAssertEqual(core.hostedPTYSessionID, "pty-explicit")
            core.start()
            await transport.inject(.reconnecting(attempt: 1, retryInSeconds: 1.0))
            let reconnecting = await waitUntil(core) {
                if case .reconnecting = $0.state.link { return true }
                return false
            }
            XCTAssertTrue(reconnecting)
            XCTAssertEqual(core.hostedPTYSessionID, "pty-explicit")
            await transport.finishStream()
        }
    }

    func testHostedPTYSessionIDPreservedWhenAttachAndEndCoalesceInSameWindow() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let resolverCalls = OSAllocatedUnfairLock(initialState: 0)
        let transport = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let core = TerminalSessionCore(
            transport: transport,
            appearance: makeIsolatedAppearance(),
            checkpoints: store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver { _ in
                resolverCalls.withLock { $0 += 1 }
                return .localDaemon
            },
            opening: .new,
            initialSize: size,
            scheduler: scheduler,
            framePublishInterval: .milliseconds(16)
        )

        core.start()
        XCTAssertNil(core.hostedPTYSessionID)
        XCTAssertEqual(core.statePublishCount, 0)

        // Inject .attached without advancing the 16 ms coalescing window: parser processes .attached
        // and resolves hosting once on parserQueue while MainActor has not received a snapshot yet.
        await transport.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-same-window", accessScope: .owner)))
        await demand.wait(count: 2)
        await core.waitUntilParserProcessed()
        XCTAssertEqual(core.statePublishCount, 0, "16 ms coalescing window must still hold .attached unpublished")
        XCTAssertEqual(core.state.link, .connecting)
        XCTAssertNil(core.hostedPTYSessionID)
        XCTAssertEqual(resolverCalls.withLock { $0 }, 1)

        let observedHostedChange = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = core.hostedPTYSessionID
        } onChange: {
            observedHostedChange.withLock { $0 = true }
        }

        // Inject .ended in the exact same 16 ms coalescing window so MainActor never sees .attached.
        await transport.inject(.ended(exitCode: nil, error: AirTTYConnError(code: .unreachable, message: "drop")))
        let ended = await waitUntil(core) {
            if case .ended = $0.state.link { return true }
            return false
        }
        XCTAssertTrue(ended)
        XCTAssertEqual(core.statePublishCount, 1, ".attached and .ended must coalesce into a single MainActor publish")
        XCTAssertEqual(core.hostedPTYSessionID, "pty-same-window")
        XCTAssertTrue(observedHostedChange.withLock { $0 }, "Coalesced snapshot must notify hostedPTYSessionID observers")
        XCTAssertEqual(resolverCalls.withLock { $0 }, 1, "hostingResolver must remain strictly single-call")
    }
}
#endif
