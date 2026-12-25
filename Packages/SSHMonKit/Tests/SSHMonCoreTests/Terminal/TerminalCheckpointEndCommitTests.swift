#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalCheckpointEndCommitTests: XCTestCase {
    private struct EncodingFailure: Error {}

    private func cleanup(_ url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do { try FileManager.default.removeItem(at: url) }
        catch { XCTFail("Failed to remove test directory: \(error)") }
    }

    private func makeCore(
        id: UUID = UUID(),
        transport: any TerminalPTYTransport,
        store: TerminalCheckpointStore,
        context: TerminalCheckpointContext,
        restoring read: AirTTYCheckpointRead? = nil,
        restorationMode: TerminalRestorationMode = .automatic,
        opening: AirTTYTerminalOpenIntent = .new,
        scheduler: ManualTerminalSessionScheduler = ManualTerminalSessionScheduler(),
        serializeStateOverride: (@Sendable () throws -> Data)? = nil
    ) -> TerminalSessionCore {
        TerminalSessionCore(
            id: id,
            transport: transport,
            appearance: makeIsolatedAppearance(),
            checkpoints: store,
            checkpointing: context,
            hostingResolver: TestHostingResolver(.localDaemon),
            restoring: read?.checkpoint,
            read: read,
            restorationMode: restorationMode,
            opening: opening,
            initialSize: .init(cols: 80, rows: 24),
            scheduler: scheduler,
            framePublishInterval: .zero,
            serializeStateOverride: serializeStateOverride
        )
    }

    /// Reproduces the iOS 06D race and Codex P1 #1 deterministically:
    /// 1. Transport EOF commits & settles its final checkpoint BEFORE publishing `.ended`.
    /// 2. After `.ended`, the ended Core's binding is closed to future writes (`saveCheckpoint()` is a no-op),
    ///    so a background save on the retained disconnected Core cannot revoke a replacement Core's restore/start permit.
    func testTransportEOFSettlesFinalCheckpointAndBlocksPostEndWritesForReplacementAttach() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-cp-eof-end-\(UUID().uuidString)", isDirectory: true)
        defer { cleanup(dir) }

        let commitCount = OSAllocatedUnfairLock(initialState: 0)
        let endCommitEntered = TestAsyncGate()
        let endCommitRelease = TestAsyncGate()
        defer { endCommitRelease.signal() }

        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { _, _ in
            let n = commitCount.withLock { c -> Int in
                c += 1
                return c
            }
            if n == 2 {
                await endCommitRelease.wait { endCommitEntered.signal() }
            }
        })

        let context = makeTestCheckpointContext(accountID: "acct-eof", hostNodeID: "node-eof").signedIn(to: store)
        let access = try XCTUnwrap(store.access(for: context))
        let sessionID = UUID()
        let demand = DemandLatch()
        let transport1 = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let core1 = makeCore(id: sessionID, transport: transport1, store: store, context: context)
        core1.start()
        await demand.wait(count: 1)
        await transport1.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-eof", accessScope: .owner)))
        await demand.wait(count: 2)
        await transport1.inject(.output(makeOutputSegment("HEAD", at: 0)))
        await demand.wait(count: 3)
        await transport1.inject(.controlChanged(AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive", controllerDeviceName: "iPad", controlLease: "lease-eof"
        )))
        await demand.wait(count: 4)
        await core1.waitUntilParserIdle()

        await core1.saveCheckpoint()
        XCTAssertEqual(commitCount.withLock { $0 }, 1)

        // Emit tail output without saving, then simulate transport EOF.
        await transport1.inject(.output(makeOutputSegment("-TAIL", at: 4)))
        await demand.wait(count: 5)
        await transport1.inject(.ended(exitCode: nil, error: nil))

        await endCommitEntered.wait()
        await core1.waitUntilParserIdle()
        if case .ended = core1.state.link {
            XCTFail("publishEnd must settle its final checkpoint before publishing .ended")
        }

        endCommitRelease.signal()
        let ended = await waitUntil(core1, timeoutSeconds: 5) {
            if case .ended(nil, nil) = $0.state.link { return true }
            return false
        }
        XCTAssertTrue(ended)

        // Simulate iOS TerminalStore.recover: load archive, stage replacement Core in `.deferredAttach`,
        // then trigger a post-end explicit save on the still-retained disconnected Core (e.g. backgrounding).
        let loadedRead = try await store.load(sessionID: sessionID, using: access)
        let read = try XCTUnwrap(loadedRead)
        let checkpoint = try XCTUnwrap(read.checkpoint)
        XCTAssertEqual(checkpoint.streamOffset, 9)
        XCTAssertEqual(checkpoint.controlLease, "lease-eof")

        let decision = AirTTYPTYControlState.resume(
            ptySessionID: "pty-eof", resumeOffset: 0, archive: checkpoint, confirmed: nil
        )
        XCTAssertNotNil(decision.screen)
        XCTAssertEqual(decision.resume.attachIntent, .auto)
        XCTAssertEqual(decision.resume.controlLease, "lease-eof")

        let transport2 = FakeTerminalPTYTransport()
        let core2 = makeCore(
            id: sessionID,
            transport: transport2,
            store: store,
            context: context,
            restoring: read,
            restorationMode: .deferredAttach,
            opening: .restore(decision.resume)
        )
        core2.start()
        // Post-end save on retained `core1` must be rejected by Authority and must not revoke `core2`.
        await core1.saveCheckpoint()
        XCTAssertEqual(commitCount.withLock { $0 }, 2, "ended Core must not issue any new save after publishEnd")

        let startResult = await core2.attachIfDeferred()
        withExtendedLifetime(core1) {}
        XCTAssertEqual(startResult, .started, "replacement deferred attach must not be revoked by disconnected Core")

        await core1.detach()
        XCTAssertEqual(commitCount.withLock { $0 }, 2, "detach after .ended must not trigger a duplicate commit")
        await core2.detach()
    }

    /// Reproduces Codex P1 #2 and R1 P1-3 deterministically:
    /// even if an older in-flight save (`B1` carrying "lease-stale") is released BEFORE the final save commits,
    /// `issueFinalSave` has already fenced `B1`, so `B1` fails `.staleWrite` and `B2` commits tail + nil lease.
    func testHostExitFencesInFlightSaveEvenIfOlderSaveRacesBeforeFinalCommit() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-cp-exit-race-\(UUID().uuidString)", isDirectory: true)
        defer { cleanup(dir) }

        let staleEntered = TestAsyncGate()
        let staleRelease = TestAsyncGate()
        let finalEntered = TestAsyncGate()
        let finalRelease = TestAsyncGate()
        defer {
            staleRelease.signal()
            finalRelease.signal()
        }

        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { checkpoint, _ in
            if checkpoint.controlLease == "lease-stale" {
                await staleRelease.wait { staleEntered.signal() }
            } else if checkpoint.controlLease == nil {
                await finalRelease.wait { finalEntered.signal() }
            }
        })

        let context = makeTestCheckpointContext(accountID: "acct-exit", hostNodeID: "node-exit").signedIn(to: store)
        let sessionID = UUID()
        let demand = DemandLatch()
        let transport = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let core = makeCore(id: sessionID, transport: transport, store: store, context: context)
        core.start()
        await demand.wait(count: 1)
        await transport.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-exit-race", accessScope: .owner)))
        await demand.wait(count: 2)
        await transport.inject(.output(makeOutputSegment("R", at: 0)))
        await demand.wait(count: 3)
        await transport.inject(.controlChanged(AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-stale"
        )))
        await demand.wait(count: 4)
        await core.waitUntilParserIdle()

        let inFlightSave = Task { await core.saveCheckpoint() }
        await staleEntered.wait()

        // Tail output + host exit while `inFlightSave` ("lease-stale") is paused before commit.
        await transport.inject(.output(makeOutputSegment("-END", at: 1)))
        await demand.wait(count: 5)
        await transport.inject(.ended(exitCode: 0, error: nil))
        await finalEntered.wait()

        // Release the OLD save FIRST while the final save is still paused: old save MUST fail `.staleWrite`.
        staleRelease.signal()
        await inFlightSave.value
        let diskWhileFinalPaused = await store.load(sessionID: sessionID)
        XCTAssertNil(diskWhileFinalPaused, "fenced older save must not commit before final save")

        // Now release final save: it must commit tail offset (5) and nil controlLease before publishing `.ended`.
        finalRelease.signal()
        let ended = await waitUntil(core, timeoutSeconds: 5) {
            if case .ended(0, nil) = $0.state.link { return true }
            return false
        }
        XCTAssertTrue(ended)

        let loaded = await store.load(sessionID: sessionID)
        let disk = try XCTUnwrap(loaded)
        XCTAssertEqual(disk.streamOffset, 5)
        XCTAssertNil(disk.controlLease, "host exit must clear controlLease on disk even when an older save raced it")
    }

    /// Reproduces Codex P1 #3 deterministically:
    /// even when the final end checkpoint fails encoding, `issueFinalSave` has already fenced any
    /// earlier in-flight save, so releasing it after `.ended` can neither write back an old lease
    /// nor revoke a replacement Core's restore/start permit.
    func testFinalEncodingFailureStillFencesInFlightSaveAfterEnded() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-cp-enc-fence-\(UUID().uuidString)", isDirectory: true)
        defer { cleanup(dir) }

        let staleEntered = TestAsyncGate()
        let staleRelease = TestAsyncGate()
        let staleDone = TestAsyncGate()
        defer { staleRelease.signal() }

        let failEncoding = OSAllocatedUnfairLock(initialState: false)
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { checkpoint, _ in
            if checkpoint.controlLease == "lease-old" {
                await staleRelease.wait { staleEntered.signal() }
            }
        })

        let context = makeTestCheckpointContext(accountID: "acct-enc", hostNodeID: "node-enc").signedIn(to: store)
        let sessionID = UUID()
        let demand = DemandLatch()
        let transport = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let core = makeCore(
            id: sessionID,
            transport: transport,
            store: store,
            context: context,
            serializeStateOverride: {
                if failEncoding.withLock({ $0 }) { throw EncodingFailure() }
                return try TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24, scrollback: 100)).serializeState()
            }
        )
        core.driver.checkpointController.saves.didStore.withLock { hook in
            hook = { outcome in
                if outcome == .stale { staleDone.signal() }
            }
        }
        core.start()
        await demand.wait(count: 1)
        await transport.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-enc", accessScope: .owner)))
        await demand.wait(count: 2)
        await transport.inject(.output(makeOutputSegment("A", at: 0)))
        await demand.wait(count: 3)
        await transport.inject(.controlChanged(AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-old"
        )))
        await demand.wait(count: 4)
        await core.waitUntilParserIdle()

        let inFlightSave = Task { await core.saveCheckpoint() }
        await staleEntered.wait()

        // Force the final end save to fail encoding before `.ended`.
        failEncoding.withLock { $0 = true }
        await transport.inject(.ended(exitCode: 0, error: nil))
        let ended = await waitUntil(core, timeoutSeconds: 5) {
            if case .ended(0, nil) = $0.state.link { return true }
            return false
        }
        XCTAssertTrue(ended)
        XCTAssertEqual(core.state.checkpoint.failure, .encoding)

        // Release the older in-flight save AFTER `.ended`: it must be rejected as stale, leaving disk clean.
        staleRelease.signal()
        await staleDone.wait()
        await inFlightSave.value

        let disk = await store.load(sessionID: sessionID)
        XCTAssertNil(disk, "older in-flight save must not commit after final save failed encoding")
    }

    /// A protocol error marks parser state untrustworthy; neither publishEnd nor subsequent saves may
    /// overwrite the last valid checkpoint on disk, while `forget(.historyOnly)` still removes it.
    func testProtocolErrorDoesNotPersistFinalCheckpointAndStillAllowsForget() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-cp-proto-err-\(UUID().uuidString)", isDirectory: true)
        defer { cleanup(dir) }

        let store = TerminalCheckpointStore(directory: dir)
        let context = makeTestCheckpointContext(accountID: "acct-proto", hostNodeID: "node-proto").signedIn(to: store)
        let sessionID = UUID()
        let demand = DemandLatch()
        let transport = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let core = makeCore(id: sessionID, transport: transport, store: store, context: context)
        core.start()
        await demand.wait(count: 1)
        await transport.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-proto", accessScope: .owner)))
        await demand.wait(count: 2)
        await transport.inject(.output(makeOutputSegment("GOOD", at: 0)))
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()
        await core.saveCheckpoint()

        let baseline = await store.load(sessionID: sessionID)
        XCTAssertEqual(baseline?.streamOffset, 4)

        // Advance parsedOffset to 8, then inject a regressing streamGap to trigger protocolError.
        await transport.inject(.output(makeOutputSegment("TAIL", at: 4)))
        await demand.wait(count: 4)
        await core.waitUntilParserIdle()
        await transport.inject(.streamGap(resumeAt: 0))

        let ended = await waitUntil(core, timeoutSeconds: 5) {
            if case .ended(nil, let err?) = $0.state.link { return err.code == .internal }
            return false
        }
        XCTAssertTrue(ended)
        await core.detach()
        await core.saveCheckpoint()

        let afterError = await store.load(sessionID: sessionID)
        XCTAssertEqual(afterError?.streamOffset, 4, "protocol error must not persist post-error checkpoint state")

        let forgetOutcome = await core.forget(.historyOnly)
        XCTAssertEqual(forgetOutcome, .forgotten, "protocol error must still allow explicit forget(.historyOnly)")
        let afterForget = await store.load(sessionID: sessionID)
        XCTAssertNil(afterForget)
    }

    /// Reproduces Codex R2 P1 #1: ending while a sibling binding holds a pending removal must
    /// still close this binding's write eligibility so post-removal saves cannot resurrect the archive.
    func testEndDuringSiblingPendingRemovalClosesBindingAndPreventsResurrection() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-cp-sib-rem-\(UUID().uuidString)", isDirectory: true)
        defer { cleanup(dir) }

        let failRemove = OSAllocatedUnfairLock(initialState: true)
        let store = TerminalCheckpointStore(directory: dir, removeFile: { url in
            if failRemove.withLock({ $0 }) { throw POSIXError(.EACCES) }
            try FileManager.default.removeItem(at: url)
        })
        let context = makeTestCheckpointContext(accountID: "acct-sib", hostNodeID: "node-sib").signedIn(to: store)
        let access = try XCTUnwrap(store.access(for: context))
        let sessionID = UUID()
        let demand = DemandLatch()
        let transport = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let core = makeCore(id: sessionID, transport: transport, store: store, context: context)
        core.start()
        await demand.wait(count: 1)
        await transport.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-sib", accessScope: .owner)))
        await demand.wait(count: 2)
        await transport.inject(.output(makeOutputSegment("DATA", at: 0)))
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()
        await core.saveCheckpoint()

        // A sibling history-only Core starts forgetting and fails I/O, leaving `pending[key] != nil`.
        let loadedRead = try await store.load(sessionID: sessionID, using: access)
        let remover = makeCore(
            id: sessionID,
            transport: FakeTerminalPTYTransport(),
            store: store,
            context: context,
            restoring: try XCTUnwrap(loadedRead),
            restorationMode: .historyOnly,
            opening: .new
        )
        let firstRemove = await remover.forget(.historyOnly)
        XCTAssertEqual(firstRemove, .removalFailed(hostExitConfirmed: false))

        // Live Core ends while sibling removal is pending; `issueFinalSave` returns nil AND closes `.live`.
        await transport.inject(.ended(exitCode: nil, error: nil))
        let ended = await waitUntil(core, timeoutSeconds: 5) {
            if case .ended(nil, nil) = $0.state.link { return true }
            return false
        }
        XCTAssertTrue(ended)

        // Complete sibling removal (`pending[key]` clears to nil).
        failRemove.withLock { $0 = false }
        let retried = await remover.forget(.historyOnly)
        XCTAssertEqual(retried, .forgotten)
        let gone = await store.load(sessionID: sessionID)
        XCTAssertNil(gone)

        // Ended Core must not resurrect the deleted checkpoint on subsequent explicit save.
        await core.saveCheckpoint()
        let resurrected = await store.load(sessionID: sessionID)
        XCTAssertNil(resurrected, "ended binding whose final save hit pending removal must stay closed to future writes")
    }

    /// Reproduces Codex R2 P1 #2: releasing an already-ended Core after a replacement Core has
    /// attached and armed a dirty period must not bump the shared fence or drop the replacement's lease save.
    func testReleasingEndedCoreDoesNotFenceReplacementPeriodicLeaseSave() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-cp-release-fence-\(UUID().uuidString)", isDirectory: true)
        defer { cleanup(dir) }

        let lease2Committed = TestAsyncGate()
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { checkpoint, _ in
            if checkpoint.controlLease == "lease-reissued" { lease2Committed.signal() }
        })
        let context = makeTestCheckpointContext(accountID: "acct-rel", hostNodeID: "node-rel").signedIn(to: store)
        let access = try XCTUnwrap(store.access(for: context))
        let sessionID = UUID()

        var oldCore: TerminalSessionCore?
        weak var weakOldCore: TerminalSessionCore?
        do {
            let demand1 = DemandLatch()
            let t1 = FakeTerminalPTYTransport(onDemand: { demand1.signal() })
            let c1 = makeCore(id: sessionID, transport: t1, store: store, context: context)
            oldCore = c1
            weakOldCore = c1
            c1.start()
            await demand1.wait(count: 1)
            await t1.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-rel", accessScope: .owner)))
            await demand1.wait(count: 2)
            await t1.inject(.output(makeOutputSegment("A", at: 0)))
            await demand1.wait(count: 3)
            await t1.inject(.controlChanged(AirTTYPTYControlState(
                role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-1"
            )))
            await demand1.wait(count: 4)
            await t1.inject(.ended(exitCode: nil, error: nil))
            let ended = await waitUntil(c1, timeoutSeconds: 5) {
                if case .ended(nil, nil) = $0.state.link { return true }
                return false
            }
            XCTAssertTrue(ended)
        }

        // Replacement Core restores, attaches, and receives a reissued lease (no new output -> periodic dirtyPeriod).
        let loadedRead = try await store.load(sessionID: sessionID, using: access)
        let read = try XCTUnwrap(loadedRead)
        let cp = try XCTUnwrap(read.checkpoint)
        let decision = AirTTYPTYControlState.resume(ptySessionID: "pty-rel", resumeOffset: 0, archive: cp, confirmed: nil)
        let scheduler2 = ManualTerminalSessionScheduler()
        let demand2 = DemandLatch()
        let t2 = FakeTerminalPTYTransport(onDemand: { demand2.signal() })
        let core2 = makeCore(
            id: sessionID, transport: t2, store: store, context: context,
            restoring: read, restorationMode: .deferredAttach,
            opening: .restore(decision.resume), scheduler: scheduler2
        )
        core2.start()
        let started = await core2.attachIfDeferred()
        XCTAssertEqual(started, .started)
        await demand2.wait(count: 1)
        await t2.inject(.attached(makeTestAttachedInfo(
            ptySessionID: "pty-rel", resumed: true, replayFrom: 1, replayUntil: 1, accessScope: .owner
        )))
        await demand2.wait(count: 2)
        await t2.inject(.controlChanged(AirTTYPTYControlState(
            role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-reissued"
        )))
        await demand2.wait(count: 3)
        await core2.waitUntilParserIdle()

        // Release old ended Core AFTER replacement Core already holds its dirtyPeriod.
        XCTAssertNotNil(oldCore)
        oldCore = nil
        XCTAssertNil(weakOldCore, "old ended Core must deallocate")

        await scheduler2.advance(by: .seconds(2))
        await lease2Committed.wait()
        let updated = await waitUntil(core2, timeoutSeconds: 5) { $0.state.checkpoint.lastSavedAt != cp.savedAt }
        XCTAssertTrue(updated)

        let loadedDisk = await store.load(sessionID: sessionID)
        let disk = try XCTUnwrap(loadedDisk)
        XCTAssertEqual(disk.controlLease, "lease-reissued", "releasing old ended Core must not fence replacement's lease save")
        await core2.detach()
    }
}
#endif
