#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalCheckpointLifecycleTests: XCTestCase {
    private static let row0 = TerminalTextRange(startRow: 0, startCol: 0, endRow: 0, endCol: 80)

    private func hopMainActor() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { c.resume() }
        }
    }

    private func makeLiveSession(
        id: UUID = UUID(),
        store: TerminalCheckpointStore,
        context: TestCheckpointSpec = makeTestCheckpointContext(),
        script: [AirTTYTerminalEvent] = [.attached(makeTestAttachedInfo(ptySessionID: "pty-life"))],
        onDetach: (@Sendable (FakeTerminalPTYTransport) async -> Void)? = nil,
        onClose: (@Sendable (FakeTerminalPTYTransport) async -> Void)? = nil,
        closeVerdicts: [[AirTTYTerminalEvent]] = [],
        clock: ManualCheckpointDateClock = ManualCheckpointDateClock()
    ) async -> (core: TerminalSessionCore, fake: FakeTerminalPTYTransport, demand: DemandLatch) {
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(
            script: script, onDemand: { demand.signal() },
            onDetach: onDetach, onClose: onClose, closeVerdicts: closeVerdicts
        )
        let core = TerminalSessionCore(
            id: id, transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: context.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new, initialSize: .init(cols: 80, rows: 24),
            scheduler: SystemTerminalSessionScheduler.shared, dateProvider: clock.provider,
            framePublishInterval: .milliseconds(1)
        )
        core.start()
        await demand.wait(count: script.count + 1)
        await core.waitUntilParserIdle()
        return (core, fake, demand)
    }

    // MARK: - Section E: detach(), close(), forget(_:) & TerminalForgetOutcome

    func testDetachDrainsThenCommitsFinalCheckpoint() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-cp-detach-\(UUID().uuidString)", isDirectory: true)
        let events = OSAllocatedUnfairLock<[String]>(initialState: [])
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { cp, _ in
            events.withLock { $0.append("commit:\(cp.streamOffset)") }
        })
        let seg1 = makeOutputSegment("Head-", kind: .live, at: 0)
        let segTail = makeOutputSegment("Tail\u{1b}[c", kind: .live, at: seg1.offsets.upperBound)
        let clock = ManualCheckpointDateClock()
        let h = await makeLiveSession(
            store: store,
            script: [.attached(makeTestAttachedInfo(ptySessionID: "pty-det")), .output(seg1)],
            onDetach: { transport in
                events.withLock { $0.append("transportDetach") }
                await transport.inject(.output(segTail))
                await transport.inject(.input(.discarded(bytes: 5)))
                await transport.inject(.ended(exitCode: nil, error: nil))
            },
            clock: clock
        )

        await h.core.detach()
        events.withLock { $0.append("detachReturned") }

        XCTAssertEqual(h.core.state.link, .ended(exitCode: nil, error: nil))
        XCTAssertEqual(h.core.state.inputNotice, .discarded(bytes: 5))
        XCTAssertEqual(h.core.metrics.parsedOffset, segTail.offsets.upperBound)
        let savedRaw = await store.load(sessionID: h.core.id)
        let saved = try XCTUnwrap(savedRaw)
        XCTAssertEqual(saved.streamOffset, segTail.offsets.upperBound)
        XCTAssertEqual(saved.ptySessionID, "pty-det")
        XCTAssertEqual(h.core.state.checkpoint.lastSavedAt, saved.savedAt)
        XCTAssertEqual(events.withLock { $0 }, ["transportDetach", "commit:\(segTail.offsets.upperBound)", "detachReturned"])

        // Restoring the final detach checkpoint reproduces exact Head-Tail screen!
        let restoredCore = TerminalSessionCore(
            id: h.core.id, transport: FakeTerminalPTYTransport(), appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: makeTestCheckpointContext().signedIn(to: store),
            hostingResolver: TestHostingResolver(.localDaemon), restoring: saved,
            restorationMode: .historyOnly, initialSize: .init(cols: 80, rows: 24)
        )
        restoredCore.start()
        let ready = await waitUntil(restoredCore) { $0.state.isHistoryOnly }
        XCTAssertTrue(ready)
        let restoredText = await restoredCore.screenText(range: Self.row0)
        XCTAssertEqual(restoredText, "Head-Tail")
    }

    func testConcurrentDetachAwaitsOneFinalSave() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-cp-conc-detach-\(UUID().uuidString)", isDirectory: true)
        let enteredCommit = TestAsyncGate(); let releaseCommit = TestAsyncGate()
        defer { releaseCommit.signal() }
        let commitCount = OSAllocatedUnfairLock(initialState: 0)
        let store = TerminalCheckpointStore(directory: dir, beforeCommit: { _, _ in
            commitCount.withLock { $0 += 1 }
            await releaseCommit.wait { enteredCommit.signal() }
        })
        let seg = makeOutputSegment("ConcurrentDetach", kind: .live, at: 0)
        let h = await makeLiveSession(store: store, script: [.attached(makeTestAttachedInfo()), .output(seg)])

        let done1 = OSAllocatedUnfairLock(initialState: false)
        let done2 = OSAllocatedUnfairLock(initialState: false)
        let t1 = Task { @MainActor in await h.core.detach(); done1.withLock { $0 = true } }
        let t2 = Task { @MainActor in await h.core.detach(); done2.withLock { $0 = true } }

        await enteredCommit.wait()
        await hopMainActor()
        XCTAssertFalse(done1.withLock { $0 }, "first detach must await final save")
        XCTAssertFalse(done2.withLock { $0 }, "concurrent second detach must also await final save")
        XCTAssertEqual(commitCount.withLock { $0 }, 1)

        releaseCommit.signal()
        await t1.value; await t2.value
        XCTAssertEqual(commitCount.withLock { $0 }, 1)
        let savedRaw = await store.load(sessionID: h.core.id)
        let saved = try XCTUnwrap(savedRaw)
        XCTAssertEqual(saved.streamOffset, seg.offsets.upperBound)
    }

    func testCloseAndNaturalExitRetainCheckpointUntilForget() async throws {
        // (a) Explicit close() retains checkpoint until forget(.historyOnly)
        let (storeA, _) = makeIsolatedCheckpointStore()
        let segA = makeOutputSegment("ClosedScreen", kind: .live, at: 0)
        let hA = await makeLiveSession(
            store: storeA, script: [.attached(makeTestAttachedInfo()), .output(segA)],
            closeVerdicts: [[.ended(exitCode: 0, error: nil)]]
        )
        await hA.core.saveCheckpoint()
        let targetA = try XCTUnwrap(hA.core.currentAttachmentIdentity)
        let closeOutcomeA = await hA.core.close(expecting: targetA)
        XCTAssertEqual(closeOutcomeA, .confirmedHostExit(exitCode: 0))
        XCTAssertEqual(hA.core.state.link, .ended(exitCode: 0, error: nil))
        let retainedA = await storeA.load(sessionID: hA.core.id)
        XCTAssertNotNil(retainedA)
        let outcomeA = await hA.core.forget(.historyOnly)
        XCTAssertEqual(outcomeA, .forgotten)
        let deletedA = await storeA.load(sessionID: hA.core.id)
        XCTAssertNil(deletedA)

        // (b) Natural exit retains checkpoint until forget(.historyOnly)
        let (storeB, _) = makeIsolatedCheckpointStore()
        let segB = makeOutputSegment("NaturalExit", kind: .live, at: 0)
        let hB = await makeLiveSession(store: storeB, script: [.attached(makeTestAttachedInfo()), .output(segB)])
        await hB.core.saveCheckpoint()
        await hB.fake.inject(.ended(exitCode: 0, error: nil))
        let ended = await waitUntil(hB.core) { $0.state.link == .ended(exitCode: 0, error: nil) }
        XCTAssertTrue(ended)
        let retainedB = await storeB.load(sessionID: hB.core.id)
        XCTAssertNotNil(retainedB)
        let outcomeB = await hB.core.forget(.historyOnly)
        XCTAssertEqual(outcomeB, .forgotten)
        let deletedB = await storeB.load(sessionID: hB.core.id)
        XCTAssertNil(deletedB)
    }

    func testForgetWithoutTerminationDetachesAndPreventsResurrection() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let seg1 = makeOutputSegment("LiveBeforeForget", kind: .live, at: 0)
        let tail = makeOutputSegment("LateDetachTail", kind: .live, at: seg1.offsets.upperBound)
        let h = await makeLiveSession(
            store: store, script: [.attached(makeTestAttachedInfo()), .output(seg1)],
            onDetach: { transport in
                await transport.inject(.output(tail))
                await transport.inject(.ended(exitCode: nil, error: nil))
            }
        )
        await h.core.saveCheckpoint()
        let preForget = await store.load(sessionID: h.core.id)
        XCTAssertNotNil(preForget)

        let outcome = await h.core.forget(.historyOnly)
        XCTAssertEqual(outcome, .forgotten)
        let calls = await h.fake.calls
        XCTAssertEqual(calls.filter { $0 == .detach }.count, 1)
        XCTAssertTrue(calls.filter { $0 == .close }.isEmpty)
        let afterForget = await store.load(sessionID: h.core.id)
        XCTAssertNil(afterForget, "detach tail must not resurrect forgotten checkpoint")

        await h.core.saveCheckpoint()
        let afterExplicitSave = await store.load(sessionID: h.core.id)
        XCTAssertNil(afterExplicitSave, "explicit save after forget must not resurrect checkpoint")
    }

    func testForgetTerminatingDeletesOnlyOnConfirmedExit() async throws {
        for code: Int32 in [0, 130] {
            let (store, _) = makeIsolatedCheckpointStore()
            let seg = makeOutputSegment("Exit-\(code)", kind: .live, at: 0)
            let h = await makeLiveSession(
                store: store, script: [.attached(makeTestAttachedInfo()), .output(seg)],
                closeVerdicts: [[.ended(exitCode: code, error: nil)]]
            )
            await h.core.saveCheckpoint()
            let pre = await store.load(sessionID: h.core.id)
            XCTAssertNotNil(pre)

            let target = try XCTUnwrap(h.core.currentAttachmentIdentity)
            let outcome = await h.core.forget(.terminating(expecting: target))
            XCTAssertEqual(outcome, .forgotten)
            XCTAssertEqual(h.core.lastCloseOutcome, .confirmedHostExit(exitCode: code))
            let post = await store.load(sessionID: h.core.id)
            XCTAssertNil(post)
            let closes = await h.fake.calls.filter { $0 == .close }
            XCTAssertEqual(closes.count, 1)
        }
    }

    func testCloseDenialKeepsAttachmentAndCheckpoint() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let seg1 = makeOutputSegment("BeforeDenial", kind: .live, at: 0)
        let h = await makeLiveSession(
            store: store, script: [.attached(makeTestAttachedInfo()), .output(seg1)],
            closeVerdicts: [[.controlDenied(reason: "observer-only", kind: .close)]]
        )
        await h.core.saveCheckpoint()
        let target = try XCTUnwrap(h.core.currentAttachmentIdentity)
        let outcome = await h.core.forget(.terminating(expecting: target))
        XCTAssertEqual(outcome, .denied(reason: "observer-only"))
        if case .attached = h.core.state.link {} else { XCTFail("must stay attached after denial") }
        XCTAssertEqual(h.core.state.inputNotice, .denied(reason: "observer-only"))
        let deniedNotices = h.core.recentFeedbackEvents.filter {
            $0.kind == .inputNotice(.denied(reason: "observer-only"))
        }
        XCTAssertEqual(deniedNotices.map(\.count), [1])
        let preserved = await store.load(sessionID: h.core.id)
        XCTAssertNotNil(preserved)

        // Subsequent saves continue to work normally.
        let seg2 = makeOutputSegment("-AfterDenial", kind: .live, at: seg1.offsets.upperBound)
        await h.fake.inject(.output(seg2))
        await h.demand.wait(count: 5)
        await h.core.waitUntilParserIdle()
        await h.core.saveCheckpoint()
        let updatedRaw = await store.load(sessionID: h.core.id)
        let updated = try XCTUnwrap(updatedRaw)
        XCTAssertEqual(updated.streamOffset, seg2.offsets.upperBound)
        await h.core.detach()
    }

    func testUnconfirmedEndedNeverDeletesCheckpoint() async throws {
        let timedOut = AirTTYConnError(code: .timedOut, message: "close timed out")
        let disconnected = AirTTYConnError(code: .daemonUnavailable, message: "daemon lost")
        let notFound = AirTTYConnError(code: .sessionNotFound, message: "gone")
        let cases: [(label: String, finishEOF: Bool, event: AirTTYTerminalEvent?, expectedErr: AirTTYConnError?)] = [
            ("eof", true, nil, nil),
            ("timeout", false, .ended(exitCode: nil, error: timedOut), timedOut),
            ("disconnect", false, .ended(exitCode: nil, error: disconnected), disconnected),
            ("nilNil", false, .ended(exitCode: nil, error: nil), nil),
            ("exitWithError", false, .ended(exitCode: 0, error: disconnected), disconnected),
            ("sessionNotFound", false, .ended(exitCode: nil, error: notFound), notFound)
        ]

        for entry in cases {
            let (store, _) = makeIsolatedCheckpointStore()
            let seg = makeOutputSegment("Keep-\(entry.label)", kind: .live, at: 0)
            let onCloseHook: (@Sendable (FakeTerminalPTYTransport) async -> Void)?
            if entry.finishEOF {
                onCloseHook = { transport in await transport.finishStream() }
            } else {
                onCloseHook = nil
            }
            let verdicts: [[AirTTYTerminalEvent]] = entry.event.map { [[$0]] } ?? []
            let h = await makeLiveSession(
                store: store, script: [.attached(makeTestAttachedInfo(sessionID: "s-\(entry.label)")), .output(seg)],
                onClose: onCloseHook,
                closeVerdicts: verdicts
            )
            await h.core.saveCheckpoint()
            let target = try XCTUnwrap(h.core.currentAttachmentIdentity)
            let outcome = await h.core.forget(.terminating(expecting: target))
            XCTAssertEqual(outcome, .terminationUnconfirmed(error: entry.expectedErr), "\(entry.label) must not confirm exit")
            let kept = await store.load(sessionID: h.core.id)
            XCTAssertNotNil(kept, "\(entry.label) must preserve checkpoint on disk")
        }
    }

    func testWriteDenialDoesNotSettleForget() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let closeEntered = TestAsyncGate()
        let h = await makeLiveSession(
            store: store, script: [.attached(makeTestAttachedInfo()), .output(makeOutputSegment("WD", at: 0))],
            onClose: { _ in closeEntered.signal() }
        )
        await h.core.saveCheckpoint()

        let target = try XCTUnwrap(h.core.currentAttachmentIdentity)
        let settled = OSAllocatedUnfairLock(initialState: false)
        let forgetTask = Task { @MainActor () -> TerminalForgetOutcome in
            let res = await h.core.forget(.terminating(expecting: target))
            settled.withLock { $0 = true }
            return res
        }
        await closeEntered.wait()
        await h.fake.inject(.controlDenied(reason: "write-blocked", kind: .write))
        await h.demand.wait(count: 4)
        await h.core.waitUntilParserIdle()
        await hopMainActor()

        XCTAssertFalse(settled.withLock { $0 }, "write denial must not settle forget(true)")
        XCTAssertEqual(h.core.state.inputNotice, .denied(reason: "write-blocked"))
        let stillThere = await store.load(sessionID: h.core.id)
        XCTAssertNotNil(stillThere)

        await h.fake.inject(.ended(exitCode: 0, error: nil))
        let outcome = await forgetTask.value
        XCTAssertEqual(outcome, .forgotten)
        let gone = await store.load(sessionID: h.core.id)
        XCTAssertNil(gone)
    }

    func testForgetUsesImmutableCloseOutcomeAcrossConcurrentRequests() async throws {
        // (a) Overlapping close() + forget(true) + detach() ending with confirmed exit
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let closeEntered = TestAsyncGate(); let detachEntered = TestAsyncGate(); let detachRelease = TestAsyncGate()
            defer { detachRelease.signal() }
            let h = await makeLiveSession(
                store: store, script: [.attached(makeTestAttachedInfo()), .output(makeOutputSegment("ImmA", at: 0))],
                onDetach: { _ in await detachRelease.wait { detachEntered.signal() } },
                onClose: { _ in closeEntered.signal() }
            )
            await h.core.saveCheckpoint()
            let target = try XCTUnwrap(h.core.currentAttachmentIdentity)
            let c1 = Task { @MainActor in await h.core.close(expecting: target) }
            await closeEntered.wait(); await hopMainActor()
            let f1 = Task { @MainActor in await h.core.forget(.terminating(expecting: target)) }
            let d1 = Task { @MainActor in await h.core.detach() }
            await detachEntered.wait()
            await h.fake.inject(.ended(exitCode: 0, error: nil))
            detachRelease.signal()
            let closeOutcome = await c1.value; await d1.value
            XCTAssertEqual(closeOutcome, .confirmedHostExit(exitCode: 0))
            let outcome = await f1.value
            XCTAssertEqual(outcome, .forgotten)
            let disk = await store.load(sessionID: h.core.id)
            XCTAssertNil(disk)
        }

        // (b) Denied first close, then second request ends unconfirmed: forget uses second request's verdict, not stale lastCloseOutcome
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let err = AirTTYConnError(code: .timedOut, message: "lost")
            let h = await makeLiveSession(
                store: store, script: [.attached(makeTestAttachedInfo()), .output(makeOutputSegment("ImmB", at: 0))],
                closeVerdicts: [
                    [.controlDenied(reason: "first-denied", kind: .close)],
                    [.ended(exitCode: nil, error: err)]
                ]
            )
            await h.core.saveCheckpoint()
            let target = try XCTUnwrap(h.core.currentAttachmentIdentity)
            let firstClose = await h.core.close(expecting: target)
            XCTAssertEqual(firstClose, .denied(reason: "first-denied"))
            XCTAssertEqual(h.core.lastCloseOutcome, .denied(reason: "first-denied"))
            let outcome = await h.core.forget(.terminating(expecting: target))
            XCTAssertEqual(outcome, .terminationUnconfirmed(error: err))
            let kept = await store.load(sessionID: h.core.id)
            XCTAssertNotNil(kept)
        }
    }

    func testForgetRemovalFailureReturnsOutcomeAndRetryDoesNotResendClose() async throws {
        // (a) terminating: true with injected remove error -> .removalFailed(hostExitConfirmed: true), retry succeeds with 0 extra close!
        do {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("airtty-cp-rmfail-a-\(UUID().uuidString)", isDirectory: true)
            let failRemove = OSAllocatedUnfairLock(initialState: true)
            let store = TerminalCheckpointStore(directory: dir, removeFile: { url in
                if failRemove.withLock({ $0 }) { throw POSIXError(.EACCES) }
                try FileManager.default.removeItem(at: url)
            })
            let h = await makeLiveSession(
                store: store, script: [.attached(makeTestAttachedInfo()), .output(makeOutputSegment("RmFailA", at: 0))],
                closeVerdicts: [[.ended(exitCode: 0, error: nil)]]
            )
            await h.core.saveCheckpoint()
            let target = try XCTUnwrap(h.core.currentAttachmentIdentity)
            let first = await h.core.forget(.terminating(expecting: target))
            XCTAssertEqual(first, .removalFailed(hostExitConfirmed: true))
            let closes1 = await h.fake.calls.filter { $0 == .close }
            XCTAssertEqual(closes1.count, 1)
            let stillOnDisk = await store.load(sessionID: h.core.id)
            XCTAssertNotNil(stillOnDisk)

            failRemove.withLock { $0 = false }
            let retry = await h.core.forget(.terminating(expecting: target))
            XCTAssertEqual(retry, .forgotten)
            let closes2 = await h.fake.calls.filter { $0 == .close }
            XCTAssertEqual(closes2.count, 1, "retry after confirmed host exit must not resend transport.close()")
            let gone = await store.load(sessionID: h.core.id)
            XCTAssertNil(gone)
        }

        // (b) .historyOnly with injected remove error -> .removalFailed(hostExitConfirmed: false), retry succeeds!
        do {
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("airtty-cp-rmfail-b-\(UUID().uuidString)", isDirectory: true)
            let failRemove = OSAllocatedUnfairLock(initialState: true)
            let store = TerminalCheckpointStore(directory: dir, removeFile: { url in
                if failRemove.withLock({ $0 }) { throw POSIXError(.EACCES) }
                try FileManager.default.removeItem(at: url)
            })
            let h = await makeLiveSession(
                store: store, script: [.attached(makeTestAttachedInfo()), .output(makeOutputSegment("RmFailB", at: 0))]
            )
            await h.core.saveCheckpoint()
            let first = await h.core.forget(.historyOnly)
            XCTAssertEqual(first, .removalFailed(hostExitConfirmed: false))
            failRemove.withLock { $0 = false }
            let retry = await h.core.forget(.historyOnly)
            XCTAssertEqual(retry, .forgotten)
            let closes = await h.fake.calls.filter { $0 == .close }
            XCTAssertTrue(closes.isEmpty)
            let gone = await store.load(sessionID: h.core.id)
            XCTAssertNil(gone)
        }
    }

    func testHistoryOnlyForgetTerminatingDoesNotCloseHostAndKeepsCheckpoint() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let ctx = makeTestCheckpointContext()
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24))
        _ = guardState.feed(Array("HistoryOnly".utf8)[...])
        let stateData = try guardState.serializeState()
        let cp = TerminalCheckpoint(
            sessionID: UUID(), ptySessionID: "pty-ro", streamOffset: 11, shellGeneration: 1,
            accountID: ctx.accountID, hostNodeID: ctx.hostNodeID, cols: 80, rows: 24,
            state: stateData, title: "RO", workingDirectory: nil, savedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try await store.save(cp)
        let fake = FakeTerminalPTYTransport()
        let core = TerminalSessionCore(
            id: cp.sessionID, transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: ctx.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: cp, restorationMode: .historyOnly, initialSize: .init(cols: 80, rows: 24)
        )
        core.start()
        let ready = await waitUntil(core) { $0.state.isHistoryOnly }
        XCTAssertTrue(ready)

        XCTAssertNil(core.currentAttachmentIdentity)
        let foreignID = try await makeProbeAttachmentIdentity()

        let o1 = await core.forget(.terminating(expecting: foreignID))
        XCTAssertEqual(o1, .targetChanged)
        let kept = await store.load(sessionID: cp.sessionID)
        XCTAssertNotNil(kept)
        let calls1 = await fake.calls
        XCTAssertTrue(calls1.isEmpty)

        let o2 = await core.forget(.historyOnly)
        XCTAssertEqual(o2, .forgotten)
        let gone = await store.load(sessionID: cp.sessionID)
        XCTAssertNil(gone)
        let calls2 = await fake.calls
        XCTAssertTrue(calls2.isEmpty)
    }
}
#endif
