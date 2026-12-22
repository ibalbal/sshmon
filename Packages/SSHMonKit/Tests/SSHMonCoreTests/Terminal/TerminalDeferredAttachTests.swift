#if DEBUG
import Foundation
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalDeferredAttachTests: XCTestCase {
    private let size = TerminalSize(cols: 40, rows: 10)
    private let t0 = Date(timeIntervalSince1970: 1_700_000_950)

    private func makeCheckpoint(
        id: UUID = UUID(),
        ptySessionID: String? = "pty-1",
        streamOffset: UInt64 = 12,
        shellGeneration: UInt64? = 1,
        accountID: String = "acct-main",
        hostNodeID: String = "node-1",
        payload: String = "RestoredScreen",
        corrupt: Bool = false,
        title: String = "RestoredTitle",
        workingDirectory: String? = "/restored"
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
            title: title,
            workingDirectory: workingDirectory,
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

    func testDeferredAttachRestoresWithoutStartingTransportAndIsIdempotent() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let login = try XCTUnwrap(store.signIn(account: "acct-def"))
        let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)
        let cp = try makeCheckpoint(
            ptySessionID: "pty-bg", streamOffset: 64, shellGeneration: 2,
            accountID: "acct-def", hostNodeID: "node-1",
            payload: "BG_ARCHIVE", title: "BGTitle", workingDirectory: "/bg"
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
        core.start()
        let restored = await waitUntil(core) {
            if case .restored = $0.state.link { return true }
            return false
        }
        XCTAssertTrue(restored)
        await core.waitForRestoreTask()

        // Screen, metadata, and display protection are active while transport stays idle.
        XCTAssertEqual(core.state.title, "BGTitle")
        XCTAssertEqual(core.state.workingDirectory, "/bg")
        let text = await core.screenText(range: .init(startRow: 0, startCol: 0, endRow: 0, endCol: 40))
        XCTAssertTrue(text.contains("BG_ARCHIVE"))
        let callsBefore = await transport.calls
        XCTAssertTrue(callsBefore.isEmpty, "deferredAttach start() must NOT launch transport")

        // Display protection must block eviction of this restored background checkpoint.
        let file = try XCTUnwrap(store.authority.lock.withLock { store.authority.slots[cp.sessionID]?.file })
        XCTAssertNil(store.authority.eviction(file), "Restored deferred checkpoint must be display-protected")

        // Foreground switch triggers attachIfDeferred() using derived start permit.
        let r1 = await core.attachIfDeferred()
        XCTAssertEqual(r1, .started)
        let callsAfter = await transport.calls
        XCTAssertEqual(
            callsAfter,
            [.start(.restore(.init(ptySessionID: "pty-bg", resumeOffset: 64, attachIntent: .observe, controlLease: nil)))]
        )

        // Repeated calls are idempotent and never restart transport.
        let r2 = await core.attachIfDeferred()
        XCTAssertEqual(r2, .alreadyStarted)
        let callsRepeat = await transport.calls
        XCTAssertEqual(callsRepeat.count, 1)

        await transport.finishStream()
    }

    func testDeferredAttachRejectsAfterRevocationOrForgetAndAtAttachmentCommit() async throws {
        // 1. Revocation before attachIfDeferred()
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let login = try XCTUnwrap(store.signIn(account: "acct-rev"))
            let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)
            let cp = try makeCheckpoint(ptySessionID: "pty-rev", accountID: "acct-rev", hostNodeID: "node-1")
            try await store.save(cp)
            let read = try await loadRead(from: store, sessionID: cp.sessionID, context: ctx)

            let transport = FakeTerminalPTYTransport()
            let core = TerminalSessionCore(
                id: cp.sessionID, transport: transport, appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon),
                restoring: read, restorationMode: .deferredAttach, initialSize: size
            )
            core.start()
            await core.waitForRestoreTask()
            try await store.removeAll(for: login)

            let r1 = await core.attachIfDeferred()
            XCTAssertEqual(r1, .revoked)
            let r2 = await core.attachIfDeferred()
            XCTAssertEqual(r2, .revoked)
            let calls = await transport.calls
            XCTAssertTrue(calls.isEmpty, "Revoked deferred Core must never start transport")
        }

        // 2. forget(.historyOnly) before attachIfDeferred()
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let login = try XCTUnwrap(store.signIn(account: "acct-fgt"))
            let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)
            let cp = try makeCheckpoint(ptySessionID: "pty-fgt", accountID: "acct-fgt", hostNodeID: "node-1")
            try await store.save(cp)
            let read = try await loadRead(from: store, sessionID: cp.sessionID, context: ctx)

            let transport = FakeTerminalPTYTransport()
            let core = TerminalSessionCore(
                id: cp.sessionID, transport: transport, appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon),
                restoring: read, restorationMode: .deferredAttach, initialSize: size
            )
            core.start()
            await core.waitForRestoreTask()
            let forgot = await core.forget(.historyOnly)
            XCTAssertEqual(forgot, .forgotten)

            let r = await core.attachIfDeferred()
            XCTAssertEqual(r, .revoked)
            let calls = await transport.calls
            XCTAssertTrue(calls.isEmpty, "Forgotten deferred Core must never start transport")
        }

        // 3. Concurrent revocation at real AirTTYTerminalAttachment commit boundary
        #if os(macOS)
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let login = try XCTUnwrap(store.signIn(account: "acct-race"))
            let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)
            let cp = try makeCheckpoint(ptySessionID: "pty-race", accountID: "acct-race", hostNodeID: "node-1")
            try await store.save(cp)
            let read = try await loadRead(from: store, sessionID: cp.sessionID, context: ctx)

            let fakeService = FakeConnectionService()
            let target = AirTTYConnectionTarget(serverID: "s1", local: true, host: "", port: 0, username: "")
            let attachment = AirTTYTerminalAttachment(
                service: fakeService, target: target, size: size, term: "xterm-256color",
                name: "s1", labels: [:], requestContext: .init(source: .background)
            )
            let core = TerminalSessionCore(
                id: cp.sessionID, transport: attachment, appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon),
                restoring: read, restorationMode: .deferredAttach, initialSize: size
            )
            core.start()
            await core.waitForRestoreTask()
            XCTAssertTrue(fakeService.openedPTYRequests.isEmpty)

            let reached = TestAsyncGate(), release = TestAsyncGate()
            await attachment.pauseStart(commit: { await release.wait { reached.signal() } })
            let attachTask = Task { await core.attachIfDeferred() }
            await reached.wait()
            try await store.removeAll(for: login)
            release.signal()

            let result = await attachTask.value
            XCTAssertEqual(result, .revoked)
            let task = await attachment.task
            XCTAssertNil(task)
            XCTAssertTrue(fakeService.openedPTYRequests.isEmpty)
        }
        #endif
    }

    func testDeferredAttachNoCheckpointCorruptFallbackAndAutomaticParity() async throws {
        // 1. No checkpoint (opening: .new)
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let login = try XCTUnwrap(store.signIn(account: "acct-nocp"))
            let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)
            let transport = FakeTerminalPTYTransport()
            let core = TerminalSessionCore(
                transport: transport, appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon),
                restoring: nil, restorationMode: .deferredAttach, opening: .new, initialSize: size
            )
            core.start()
            await core.waitUntilParserIdle()
            let before = await transport.calls
            XCTAssertTrue(before.isEmpty, "deferredAttach without checkpoint must not start transport on start()")

            let r1 = await core.attachIfDeferred()
            XCTAssertEqual(r1, .started)
            let after = await transport.calls
            XCTAssertEqual(after, [.start(.new)])
            let r2 = await core.attachIfDeferred()
            XCTAssertEqual(r2, .alreadyStarted)
            await transport.finishStream()
        }

        // 2. No checkpoint revoked before attachIfDeferred()
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let login = try XCTUnwrap(store.signIn(account: "acct-nocp-rev"))
            let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)
            let transport = FakeTerminalPTYTransport()
            let core = TerminalSessionCore(
                transport: transport, appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon),
                restoring: nil, restorationMode: .deferredAttach,
                opening: .restore(.init(ptySessionID: "pty-direct", resumeOffset: 0)), initialSize: size
            )
            core.start()
            try await store.removeAll(for: login)
            let r = await core.attachIfDeferred()
            XCTAssertEqual(r, .revoked)
            let calls = await transport.calls
            XCTAssertTrue(calls.isEmpty)
        }

        // 3. Corrupt managed checkpoint fallback uses cleanup permit only and defers launch
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let login = try XCTUnwrap(store.signIn(account: "acct-corrupt"))
            let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)
            let cp = try makeCheckpoint(ptySessionID: "pty-corrupt", accountID: "acct-corrupt", hostNodeID: "node-1", corrupt: true)
            try await store.save(cp)
            let read = try await loadRead(from: store, sessionID: cp.sessionID, context: ctx)

            let transport = FakeTerminalPTYTransport()
            let core = TerminalSessionCore(
                id: cp.sessionID, transport: transport, appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon),
                restoring: read, restorationMode: .deferredAttach, initialSize: size
            )
            core.start()
            await core.waitForRestoreTask()

            let onDisk = try await store.all(for: login)
            XCTAssertTrue(onDisk.isEmpty, "Corrupt checkpoint must be cleaned on start()")
            let before = await transport.calls
            XCTAssertTrue(before.isEmpty, "deferredAttach corrupt fallback must not launch transport early")

            let r1 = await core.attachIfDeferred()
            XCTAssertEqual(r1, .started)
            let after = await transport.calls
            XCTAssertEqual(after, [.start(.restore(.init(ptySessionID: "pty-corrupt", resumeOffset: 0)))])
            let r2 = await core.attachIfDeferred()
            XCTAssertEqual(r2, .alreadyStarted)
            await transport.finishStream()
        }

        // 4. Corrupt checkpoint fallback revoked before attachIfDeferred()
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let login = try XCTUnwrap(store.signIn(account: "acct-corrupt-rev"))
            let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)
            let cp = try makeCheckpoint(ptySessionID: "pty-corrupt-rev", accountID: "acct-corrupt-rev", hostNodeID: "node-1", corrupt: true)
            try await store.save(cp)
            let read = try await loadRead(from: store, sessionID: cp.sessionID, context: ctx)

            let transport = FakeTerminalPTYTransport()
            let core = TerminalSessionCore(
                id: cp.sessionID, transport: transport, appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon),
                restoring: read, restorationMode: .deferredAttach, initialSize: size
            )
            core.start()
            await core.waitForRestoreTask()
            try await store.removeAll(for: login)

            let r = await core.attachIfDeferred()
            XCTAssertEqual(r, .revoked)
            let calls = await transport.calls
            XCTAssertTrue(calls.isEmpty)
        }

        // 5. Detach while deferred preserves checkpoint on disk and does not start or detach transport
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let login = try XCTUnwrap(store.signIn(account: "acct-det"))
            let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)
            let cp = try makeCheckpoint(ptySessionID: "pty-det", accountID: "acct-det", hostNodeID: "node-1")
            try await store.save(cp)
            let read = try await loadRead(from: store, sessionID: cp.sessionID, context: ctx)

            let transport = FakeTerminalPTYTransport()
            let core = TerminalSessionCore(
                id: cp.sessionID, transport: transport, appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon),
                restoring: read, restorationMode: .deferredAttach, initialSize: size
            )
            core.start()
            await core.waitForRestoreTask()
            await core.detach()

            let r = await core.attachIfDeferred()
            XCTAssertEqual(r, .revoked)
            let calls = await transport.calls
            XCTAssertTrue(calls.isEmpty)
            let preserved = try await store.all(for: login)
            XCTAssertEqual(preserved.compactMap { $0.checkpoint?.sessionID }, [cp.sessionID])
        }

        // 6. .automatic shares the same unified start path and attachIfDeferred returns .alreadyStarted
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let login = try XCTUnwrap(store.signIn(account: "acct-auto"))
            let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)
            let cp = try makeCheckpoint(ptySessionID: "pty-auto", streamOffset: 16, accountID: "acct-auto", hostNodeID: "node-1")
            try await store.save(cp)
            let read = try await loadRead(from: store, sessionID: cp.sessionID, context: ctx)

            let transport = FakeTerminalPTYTransport()
            let core = TerminalSessionCore(
                id: cp.sessionID, transport: transport, appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon),
                restoring: read, restorationMode: .automatic, initialSize: size
            )
            core.start()
            await core.waitForRestoreTask()
            let r = await core.attachIfDeferred()
            XCTAssertEqual(r, .alreadyStarted)
            let calls = await transport.calls
            XCTAssertEqual(calls, [.start(.restore(.init(ptySessionID: "pty-auto", resumeOffset: 16, attachIntent: .observe, controlLease: nil)))])
            await transport.finishStream()
        }
    }

    private func makeDeferredFixture(
        account: String, ptyID: String, offset: UInt64 = 12,
        payload: String = "RestoredScreen", transport: FakeTerminalPTYTransport = FakeTerminalPTYTransport()
    ) async throws -> (store: TerminalCheckpointStore, login: CheckpointLogin, cp: TerminalCheckpoint, transport: FakeTerminalPTYTransport, core: TerminalSessionCore) {
        let (store, _) = makeIsolatedCheckpointStore()
        let login = try XCTUnwrap(store.signIn(account: account))
        let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)
        let cp = try makeCheckpoint(ptySessionID: ptyID, streamOffset: offset, shellGeneration: 2, accountID: account, hostNodeID: "node-1", payload: payload)
        try await store.save(cp)
        let read = try await loadRead(from: store, sessionID: cp.sessionID, context: ctx)
        let core = TerminalSessionCore(
            id: cp.sessionID, transport: transport, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon),
            restoring: read, restorationMode: .deferredAttach, initialSize: size
        )
        return (store, login, cp, transport, core)
    }

    func testDeferredAttachForgetUnconfirmedKeepsPermitAndAttachesOnce() async throws {
        let foreignID = try await makeProbeAttachmentIdentity(size: size)
        let transport = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(ptySessionID: "pty-bg-keep"))],
            closeVerdicts: [[.controlDenied(reason: "observer-only", kind: .close)], [.ended(exitCode: 0, error: nil)]]
        )
        let f = try await makeDeferredFixture(account: "acct-bg-close", ptyID: "pty-bg-keep", offset: 42, payload: "KEEP_BG_SCREEN", transport: transport)
        f.core.start()
        let restored = await waitUntil(f.core) { if case .restored = $0.state.link { return true }; return false }
        XCTAssertTrue(restored)
        await f.core.waitForRestoreTask()

        // Closing unattached background tab has no live identity, returns .targetChanged, and keeps Core + permit intact.
        XCTAssertNil(f.core.currentAttachmentIdentity)
        let unconfirmed = await f.core.forget(.terminating(expecting: foreignID))
        XCTAssertEqual(unconfirmed, .targetChanged)
        XCTAssertFalse(f.core.isEnded)
        if case .restored = f.core.state.link {} else { XCTFail("expected .restored, got \(f.core.state.link)") }
        let text = await f.core.screenText(range: .init(startRow: 0, startCol: 0, endRow: 0, endCol: 40))
        XCTAssertTrue(text.contains("KEEP_BG_SCREEN"))
        let file = try XCTUnwrap(f.store.authority.lock.withLock { f.store.authority.slots[f.cp.sessionID]?.file })
        XCTAssertNil(f.store.authority.eviction(file), "display protection must remain active after rejected terminating forget")
        let callsAfterForget = await f.transport.calls
        XCTAssertTrue(callsAfterForget.isEmpty)

        // Direct close(expecting:) while still unattached returns .targetChanged and leaves deferred state intact.
        let closeOutcome = await f.core.close(expecting: foreignID)
        XCTAssertEqual(closeOutcome, .targetChanged)
        XCTAssertFalse(f.core.isEnded)
        let callsAfterClose = await f.transport.calls
        XCTAssertTrue(callsAfterClose.isEmpty)

        // Foreground switch attaches once with the original derived permit; second call returns .alreadyStarted.
        let r1 = await f.core.attachIfDeferred(), r2 = await f.core.attachIfDeferred()
        XCTAssertEqual(r1, .started)
        XCTAssertEqual(r2, .alreadyStarted)
        let callsAfterAttach = await f.transport.calls
        XCTAssertEqual(callsAfterAttach, [.start(.restore(.init(ptySessionID: "pty-bg-keep", resumeOffset: 42, attachIntent: .observe, controlLease: nil)))])

        // Once attached, close denial preserves live Core & checkpoint; confirmed exit deletes checkpoint.
        let attached = await waitUntil(f.core) { if case .attached = $0.state.link { return true }; return false }
        XCTAssertTrue(attached)
        let attachedID = try XCTUnwrap(f.core.currentAttachmentIdentity)
        let denied = await f.core.forget(.terminating(expecting: attachedID))
        XCTAssertEqual(denied, .denied(reason: "observer-only"))
        XCTAssertFalse(f.core.isEnded)
        let r3 = await f.core.attachIfDeferred()
        XCTAssertEqual(r3, .alreadyStarted)
        let kept = try await f.store.all(for: f.login)
        XCTAssertEqual(kept.compactMap { $0.checkpoint?.sessionID }, [f.cp.sessionID])

        let confirmed = await f.core.forget(.terminating(expecting: attachedID))
        XCTAssertEqual(confirmed, .forgotten)
        XCTAssertTrue(f.core.isEnded)
        let gone = try await f.store.all(for: f.login)
        XCTAssertTrue(gone.isEmpty)
    }

    func testDeferredAttachForgetUnconfirmedDuringRestoreBeforeStartAndNoCheckpoint() async throws {
        let foreignID = try await makeProbeAttachmentIdentity()
        // 1. In-flight restore (isRestoring == true)
        let f1 = try await makeDeferredFixture(account: "acct-bg-inflight", ptyID: "pty-inflight", offset: 8)
        let reached = TestAsyncGate(), release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        f1.core.driver.setBeforePublishRestoreHookForTesting { reached.signal(); _ = release.wait(timeout: .now() + .seconds(10)) }
        f1.core.start()
        await reached.wait()
        XCTAssertTrue(f1.core.isRestoring); XCTAssertNil(f1.core.currentAttachmentIdentity)
        let u1 = await f1.core.forget(.terminating(expecting: foreignID))
        XCTAssertEqual(u1, .targetChanged); XCTAssertFalse(f1.core.isEnded)
        release.signal()
        let a1 = await f1.core.attachIfDeferred(), a1b = await f1.core.attachIfDeferred()
        XCTAssertEqual(a1, .started); XCTAssertEqual(a1b, .alreadyStarted)
        await f1.transport.finishStream()

        // 2. Before start() (!hasStarted) and no-checkpoint (.new)
        let f2 = try await makeDeferredFixture(account: "acct-bg-pre", ptyID: "pty-pre", offset: 4)
        XCTAssertNil(f2.core.currentAttachmentIdentity)
        let u2 = await f2.core.forget(.terminating(expecting: foreignID))
        XCTAssertEqual(u2, .targetChanged); XCTAssertFalse(f2.core.isEnded)
        f2.core.start(); await f2.core.waitForRestoreTask()
        let a2 = await f2.core.attachIfDeferred(), a2b = await f2.core.attachIfDeferred()
        XCTAssertEqual(a2, .started); XCTAssertEqual(a2b, .alreadyStarted)
        await f2.transport.finishStream()

        let t3 = FakeTerminalPTYTransport()
        let c3 = TerminalSessionCore(
            transport: t3, appearance: makeIsolatedAppearance(), checkpoints: f2.store,
            checkpointing: TerminalCheckpointContext(login: f2.login, hostNodeID: "node-1", policy: .persist),
            hostingResolver: TestHostingResolver(.localDaemon),
            restoring: nil, restorationMode: .deferredAttach, opening: .new, initialSize: size
        )
        c3.start(); await c3.waitUntilParserIdle(); XCTAssertNil(c3.currentAttachmentIdentity)
        let u3 = await c3.forget(.terminating(expecting: foreignID))
        XCTAssertEqual(u3, .targetChanged); XCTAssertFalse(c3.isEnded)
        let a3 = await c3.attachIfDeferred(), a3b = await c3.attachIfDeferred()
        XCTAssertEqual(a3, .started); XCTAssertEqual(a3b, .alreadyStarted)
        await t3.finishStream()

        // 3. Revocation after rejected terminating forget still rejects attach (original permit is never re-acquired)
        let f4 = try await makeDeferredFixture(account: "acct-bg-rev", ptyID: "pty-rev-keep")
        f4.core.start(); await f4.core.waitForRestoreTask()
        let u4 = await f4.core.forget(.terminating(expecting: foreignID)); XCTAssertEqual(u4, .targetChanged)
        try await f4.store.removeAll(for: f4.login)
        let revoked = await f4.core.attachIfDeferred()
        XCTAssertEqual(revoked, .revoked)
        let calls4 = await f4.transport.calls
        XCTAssertTrue(calls4.isEmpty)
    }
}
#endif
