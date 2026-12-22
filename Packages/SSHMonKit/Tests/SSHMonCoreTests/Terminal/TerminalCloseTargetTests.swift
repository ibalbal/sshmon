#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalCloseTargetTests: XCTestCase {
    private let size = TerminalSize(cols: 80, rows: 3)
    private let controller = AirTTYTerminalEvent.controlChanged(.init(role: .controller, writeMode: "exclusive"))
    private let observer = AirTTYTerminalEvent.controlChanged(.init(role: .observer, writeMode: "exclusive"))

    private func makeSession(
        id: UUID = UUID(),
        store: TerminalCheckpointStore? = nil,
        checkpointing: TerminalCheckpointContext? = nil,
        script: [AirTTYTerminalEvent] = [],
        onDetach: (@Sendable (FakeTerminalPTYTransport) async -> Void)? = nil,
        onClose: (@Sendable (FakeTerminalPTYTransport) async -> Void)? = nil,
        closeVerdicts: [[AirTTYTerminalEvent]] = []
    ) -> (core: TerminalSessionCore, fake: FakeTerminalPTYTransport, demand: DemandLatch) {
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(
            script: script,
            onDemand: { demand.signal() },
            onDetach: onDetach,
            onClose: onClose,
            closeVerdicts: closeVerdicts
        )
        let core = TerminalSessionCore(
            id: id,
            transport: fake,
            appearance: makeIsolatedAppearance(),
            checkpoints: store ?? makeIsolatedCheckpointStore().store,
            checkpointing: checkpointing,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            initialSize: size,
            scheduler: ManualTerminalSessionScheduler(),
            framePublishInterval: .zero
        )
        return (core, fake, demand)
    }

    func testCloseExpectingMatchingIdentitySucceedsForControllerObserverAndUncertainExit() async throws {
        // (a) Controller matching identity confirms host exit and retains checkpoint on disk.
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let ctx = makeTestCheckpointContext(accountID: "acct-close-ctrl").signedIn(to: store)
            let h = makeSession(
                store: store, checkpointing: ctx,
                script: [
                    .attached(makeTestAttachedInfo(sessionID: "sess-close-ctrl", ptySessionID: "pty-close-ctrl", shellGeneration: 2)),
                    controller,
                    .output(makeOutputSegment("keep", at: 0, shellGeneration: 2))
                ],
                closeVerdicts: [[.ended(exitCode: 0, error: nil)]]
            )
            h.core.start()
            await h.demand.wait(count: 4)
            await h.core.waitUntilParserIdle()
            await h.core.saveCheckpoint()

            let target = try XCTUnwrap(h.core.currentAttachmentIdentity)
            let outcome = await h.core.close(expecting: target)
            XCTAssertEqual(outcome, .confirmedHostExit(exitCode: 0))
            XCTAssertEqual(h.core.lastCloseOutcome, .confirmedHostExit(exitCode: 0))
            XCTAssertEqual(h.core.state.link, .ended(exitCode: 0, error: nil))
            let closes = await h.fake.calls.filter { $0 == .close }
            XCTAssertEqual(closes.count, 1)
            let retained = await store.load(sessionID: h.core.id)
            XCTAssertNotNil(retained, "close(expecting:) must retain checkpoint until explicit forget")
        }

        // (b) Observer identity (writeTarget == nil) is denied first, then succeeds after gaining control.
        do {
            let h = makeSession(
                script: [
                    .attached(makeTestAttachedInfo(sessionID: "sess-close-obs", ptySessionID: "pty-close-obs", shellGeneration: 1)),
                    observer
                ],
                closeVerdicts: [
                    [.controlDenied(reason: "observer-only", kind: .close)],
                    [.ended(exitCode: 130, error: nil)]
                ]
            )
            h.core.start()
            await h.demand.wait(count: 3)
            await h.core.waitUntilParserIdle()
            XCTAssertNil(h.core.writeTarget)

            let observerID = try XCTUnwrap(h.core.currentAttachmentIdentity)
            let denied = await h.core.close(expecting: observerID)
            XCTAssertEqual(denied, .denied(reason: "observer-only"))
            XCTAssertEqual(h.core.lastCloseOutcome, .denied(reason: "observer-only"))
            XCTAssertFalse(h.core.isEnded)

            await h.fake.inject(controller)
            await h.demand.wait(count: 5)
            await h.core.waitUntilParserIdle()
            let confirmed = await h.core.close(expecting: observerID)
            XCTAssertEqual(confirmed, .confirmedHostExit(exitCode: 130))
            XCTAssertEqual(h.core.lastCloseOutcome, .confirmedHostExit(exitCode: 130))
        }

        // (c) Uncertain host end returns .attachmentEndedWithoutConfirmedExit(error:).
        do {
            let timedOut = AirTTYConnError(code: .timedOut, message: "close timed out")
            let h = makeSession(
                script: [.attached(makeTestAttachedInfo(sessionID: "sess-close-uncertain")), controller],
                closeVerdicts: [[.ended(exitCode: nil, error: timedOut)]]
            )
            h.core.start()
            await h.demand.wait(count: 3)
            await h.core.waitUntilParserIdle()
            let target = try XCTUnwrap(h.core.currentAttachmentIdentity)
            let outcome = await h.core.close(expecting: target)
            XCTAssertEqual(outcome, .attachmentEndedWithoutConfirmedExit(error: timedOut))
            XCTAssertEqual(h.core.lastCloseOutcome, .attachmentEndedWithoutConfirmedExit(error: timedOut))
        }
    }

    func testCloseExpectingReturnsTargetChangedOnPublishedAndUnpublishedShellReplaced() async throws {
        // (a) Published .shellReplaced(generation: 2) before close(expecting: oldTarget).
        do {
            let h = makeSession(
                script: [
                    .attached(makeTestAttachedInfo(sessionID: "sess-close-sr", ptySessionID: "pty-close-sr", shellGeneration: 1)),
                    controller
                ],
                closeVerdicts: [[.ended(exitCode: 0, error: nil)]]
            )
            h.core.start()
            await h.demand.wait(count: 3)
            await h.core.waitUntilParserIdle()

            let oldTarget = try XCTUnwrap(h.core.currentAttachmentIdentity)
            await h.fake.inject(.shellReplaced(generation: 2))
            await h.demand.wait(count: 4)
            await h.core.waitUntilParserIdle()

            let outcome = await h.core.close(expecting: oldTarget)
            XCTAssertEqual(outcome, .targetChanged)
            XCTAssertFalse(h.core.isEnded)
            XCTAssertNil(h.core.lastCloseOutcome)
            XCTAssertFalse(h.core.recentFeedbackEvents.contains {
                if case .closeOutcome = $0.kind { return true }
                return false
            })
            let closes = await h.fake.calls.filter { $0 == .close }
            XCTAssertTrue(closes.isEmpty, "Stale close(expecting:) must not send close to replacement shell")
            XCTAssertEqual(h.core.currentAttachmentIdentity?.generation, 2)
            await h.core.detach()
        }

        // (b) Unpublished .shellReplaced(generation: 2) already delivered while parserQueue is suspended.
        do {
            let h = makeSession(
                script: [
                    .attached(makeTestAttachedInfo(sessionID: "sess-close-unpub", ptySessionID: "pty-close-unpub", shellGeneration: 1)),
                    controller
                ],
                closeVerdicts: [[.ended(exitCode: 0, error: nil)]]
            )
            h.core.start()
            await h.demand.wait(count: 3)
            await h.core.waitUntilParserIdle()

            let oldTarget = try XCTUnwrap(h.core.currentAttachmentIdentity)
            h.core.driver.parserQueue.suspend()
            await h.fake.inject(.shellReplaced(generation: 2))
            await h.demand.wait(count: 4)

            XCTAssertNil(h.core.currentAttachmentIdentity)
            let staleOutcome = await h.core.close(expecting: oldTarget)
            XCTAssertEqual(staleOutcome, .targetChanged)
            XCTAssertNil(h.core.lastCloseOutcome)
            let closesBeforeResume = await h.fake.calls.filter { $0 == .close }
            XCTAssertTrue(closesBeforeResume.isEmpty)

            h.core.driver.parserQueue.resume()
            await h.core.waitUntilParserIdle()
            let newTarget = try XCTUnwrap(h.core.currentAttachmentIdentity)
            XCTAssertEqual(newTarget.generation, 2)
            let freshOutcome = await h.core.close(expecting: newTarget)
            XCTAssertEqual(freshOutcome, .confirmedHostExit(exitCode: 0))
            let closesAfterResume = await h.fake.calls.filter { $0 == .close }
            XCTAssertEqual(closesAfterResume.count, 1)
        }
    }

    func testCloseExpectingRejectsReattachReplacedPTYCrossSessionOfflineEndedAndPreservesPriorOutcome() async throws {
        let h = makeSession(
            script: [
                .attached(makeTestAttachedInfo(sessionID: "sess-r1", ptySessionID: "pty-r1", shellGeneration: 1)),
                controller
            ],
            closeVerdicts: [
                [.controlDenied(reason: "first-denied", kind: .close)],
                [.ended(exitCode: 0, error: nil)]
            ]
        )
        h.core.start()
        await h.demand.wait(count: 3)
        await h.core.waitUntilParserIdle()
        let firstID = try XCTUnwrap(h.core.currentAttachmentIdentity)

        // Same-name, same-generation reattachment invalidates firstID.
        await h.fake.inject(.attached(makeTestAttachedInfo(sessionID: "sess-r1", ptySessionID: "pty-r1", resumed: true, shellGeneration: 1)))
        await h.fake.inject(controller)
        await h.demand.wait(count: 5)
        await h.core.waitUntilParserIdle()
        let secondID = try XCTUnwrap(h.core.currentAttachmentIdentity)
        XCTAssertNotEqual(firstID, secondID)
        let reattachOutcome = await h.core.close(expecting: firstID)
        XCTAssertEqual(reattachOutcome, .targetChanged)

        // Replaced PTY invalidates secondID.
        await h.fake.inject(.attached(makeTestAttachedInfo(sessionID: "sess-r2", ptySessionID: "pty-r2", shellGeneration: 1, replacedSession: true)))
        await h.fake.inject(controller)
        await h.demand.wait(count: 7)
        await h.core.waitUntilParserIdle()
        let thirdID = try XCTUnwrap(h.core.currentAttachmentIdentity)
        let replacedOutcome = await h.core.close(expecting: secondID)
        XCTAssertEqual(replacedOutcome, .targetChanged)

        // Cross-session identity is rejected by another live session.
        let other = makeSession(script: [
            .attached(makeTestAttachedInfo(sessionID: "sess-r2", ptySessionID: "pty-r2", shellGeneration: 1)),
            controller
        ])
        other.core.start()
        await other.demand.wait(count: 3)
        await other.core.waitUntilParserIdle()
        let crossSession = await other.core.close(expecting: thirdID)
        XCTAssertEqual(crossSession, .targetChanged)
        let otherCloses = await other.fake.calls.filter { $0 == .close }
        XCTAssertTrue(otherCloses.isEmpty)
        await other.core.detach()

        // Offline (.reconnecting) rejects close without sending frame; reconnecting to same attachment restores it.
        await h.fake.inject(.reconnecting(attempt: 1, retryInSeconds: 1))
        await h.demand.wait(count: 8)
        await h.core.waitUntilParserIdle()
        let offlineOutcome = await h.core.close(expecting: thirdID)
        XCTAssertEqual(offlineOutcome, .targetChanged)
        let closesWhileOffline = await h.fake.calls.filter { $0 == .close }
        XCTAssertTrue(closesWhileOffline.isEmpty)

        await h.fake.inject(.reconnected)
        await h.demand.wait(count: 9)
        await h.core.waitUntilParserIdle()
        let denied = await h.core.close(expecting: thirdID)
        XCTAssertEqual(denied, .denied(reason: "first-denied"))
        XCTAssertEqual(h.core.lastCloseOutcome, .denied(reason: "first-denied"))

        // Subsequent mismatched close preserves prior host lastCloseOutcome and emits no extra close feedback.
        let closeFeedbackBefore = h.core.recentFeedbackEvents.filter {
            if case .closeOutcome = $0.kind { return true }
            return false
        }
        let staleAfterDenied = await h.core.close(expecting: secondID)
        XCTAssertEqual(staleAfterDenied, .targetChanged)
        XCTAssertEqual(h.core.lastCloseOutcome, .denied(reason: "first-denied"))
        let closeFeedbackAfter = h.core.recentFeedbackEvents.filter {
            if case .closeOutcome = $0.kind { return true }
            return false
        }
        XCTAssertEqual(closeFeedbackAfter, closeFeedbackBefore)
        let closesAfterStale = await h.fake.calls.filter { $0 == .close }
        XCTAssertEqual(closesAfterStale.count, 1)

        // Confirm host exit with matching thirdID, then verify already-ended session returns .targetChanged without extra close.
        let confirmed = await h.core.close(expecting: thirdID)
        XCTAssertEqual(confirmed, .confirmedHostExit(exitCode: 0))
        let afterEnded = await h.core.close(expecting: thirdID)
        XCTAssertEqual(afterEnded, .targetChanged)
        XCTAssertEqual(h.core.lastCloseOutcome, .confirmedHostExit(exitCode: 0))
        let finalCloses = await h.fake.calls.filter { $0 == .close }
        XCTAssertEqual(finalCloses.count, 2)
    }

    func testCloseExpectingConcurrentCoalescingMismatchShellReplacedAndDetach() async throws {
        let foreignID = try await makeProbeAttachmentIdentity(size: size)

        // (a) In-flight close(expecting: validID) coalesces matching caller + concurrent detach,
        // while rejecting mismatched caller immediately.
        do {
            let closeEntered = TestAsyncGate()
            let detachEntered = TestAsyncGate()
            let detachRelease = TestAsyncGate()
            defer { detachRelease.signal() }
            let h = makeSession(
                script: [.attached(makeTestAttachedInfo(sessionID: "sess-conc-a")), controller],
                onDetach: { _ in await detachRelease.wait { detachEntered.signal() } },
                onClose: { _ in closeEntered.signal() }
            )
            h.core.start()
            await h.demand.wait(count: 3)
            await h.core.waitUntilParserIdle()
            let validID = try XCTUnwrap(h.core.currentAttachmentIdentity)

            let close1 = Task { @MainActor in await h.core.close(expecting: validID) }
            await closeEntered.wait()
            let mismatch = await h.core.close(expecting: foreignID)
            XCTAssertEqual(mismatch, .targetChanged)

            let close2Entered = TestAsyncGate()
            let close2 = Task { @MainActor in
                close2Entered.signal()
                return await h.core.close(expecting: validID)
            }
            await close2Entered.wait()
            let detachTask = Task { @MainActor in await h.core.detach() }
            await detachEntered.wait()
            let mismatchWhileDetaching = await h.core.close(expecting: foreignID)
            XCTAssertEqual(mismatchWhileDetaching, .targetChanged)
            let close3Entered = TestAsyncGate()
            let close3WhileDetaching = Task { @MainActor in
                close3Entered.signal()
                return await h.core.close(expecting: validID)
            }
            await close3Entered.wait()

            await h.fake.inject(.ended(exitCode: 0, error: nil))
            detachRelease.signal()

            let r1 = await close1.value
            let r2 = await close2.value
            let r3 = await close3WhileDetaching.value
            await detachTask.value
            XCTAssertEqual(r1, .confirmedHostExit(exitCode: 0))
            XCTAssertEqual(r2, .confirmedHostExit(exitCode: 0))
            XCTAssertEqual(r3, .confirmedHostExit(exitCode: 0))
            let closes = await h.fake.calls.filter { $0 == .close }
            XCTAssertEqual(closes.count, 1)
        }

        // (b) Shell replaced while an earlier close(expecting: gen1) is still in flight:
        // neither gen1 nor gen2 coalesces onto the in-flight box; once gen1 is denied, gen2 closes cleanly.
        do {
            let closeCount = OSAllocatedUnfairLock(initialState: 0)
            let firstCloseEntered = TestAsyncGate()
            let h = makeSession(
                script: [
                    .attached(makeTestAttachedInfo(sessionID: "sess-conc-b", ptySessionID: "pty-conc-b", shellGeneration: 1)),
                    controller
                ],
                onClose: { transport in
                    let count = closeCount.withLock { c -> Int in c += 1; return c }
                    if count == 1 {
                        firstCloseEntered.signal()
                    } else if count == 2 {
                        await transport.inject(.ended(exitCode: 0, error: nil))
                    }
                }
            )
            h.core.start()
            await h.demand.wait(count: 3)
            await h.core.waitUntilParserIdle()
            let gen1ID = try XCTUnwrap(h.core.currentAttachmentIdentity)

            let close1 = Task { @MainActor in await h.core.close(expecting: gen1ID) }
            await firstCloseEntered.wait()

            await h.fake.inject(.shellReplaced(generation: 2))
            await h.demand.wait(count: 4)
            await h.core.waitUntilParserIdle()
            let gen2ID = try XCTUnwrap(h.core.currentAttachmentIdentity)
            XCTAssertEqual(gen2ID.generation, 2)

            let lateGen1 = await h.core.close(expecting: gen1ID)
            XCTAssertEqual(lateGen1, .targetChanged)
            let prematureGen2 = await h.core.close(expecting: gen2ID)
            XCTAssertEqual(prematureGen2, .targetChanged)
            XCTAssertEqual(closeCount.withLock { $0 }, 1)

            await h.fake.inject(.controlDenied(reason: "stale-gen", kind: .close))
            await h.demand.wait(count: 5)
            await h.core.waitUntilParserIdle()
            let firstResult = await close1.value
            XCTAssertEqual(firstResult, .denied(reason: "stale-gen"))

            let secondResult = await h.core.close(expecting: gen2ID)
            XCTAssertEqual(secondResult, .confirmedHostExit(exitCode: 0))
            XCTAssertEqual(closeCount.withLock { $0 }, 2)
        }
    }

    func testClearCloseOutcomeClearsDeniedAndUncertainVerdictsAndAllowsSubsequentOutcome() async throws {
        // (a) Denied outcome is cleared by clearCloseOutcome(), then a later close publishes fresh verdict.
        do {
            let h = makeSession(
                script: [
                    .attached(makeTestAttachedInfo(sessionID: "sess-clear-1", ptySessionID: "pty-clear-1", shellGeneration: 1)),
                    observer
                ],
                closeVerdicts: [
                    [.controlDenied(reason: "observer-denied", kind: .close)],
                    [.ended(exitCode: 0, error: nil)]
                ]
            )
            h.core.start()
            await h.demand.wait(count: 3)
            await h.core.waitUntilParserIdle()

            let target = try XCTUnwrap(h.core.currentAttachmentIdentity)
            let denied = await h.core.close(expecting: target)
            XCTAssertEqual(denied, .denied(reason: "observer-denied"))
            XCTAssertEqual(h.core.lastCloseOutcome, .denied(reason: "observer-denied"))

            h.core.clearCloseOutcome()
            XCTAssertNil(h.core.lastCloseOutcome)

            await h.fake.inject(controller)
            await h.demand.wait(count: 5)
            await h.core.waitUntilParserIdle()
            let confirmed = await h.core.close(expecting: target)
            XCTAssertEqual(confirmed, .confirmedHostExit(exitCode: 0))
            XCTAssertEqual(h.core.lastCloseOutcome, .confirmedHostExit(exitCode: 0))
        }

        // (b) Uncertain outcome is cleared cleanly by clearCloseOutcome().
        do {
            let err = AirTTYConnError(code: .timedOut, message: "close timed out")
            let h = makeSession(
                script: [.attached(makeTestAttachedInfo(sessionID: "sess-clear-2")), controller],
                closeVerdicts: [[.ended(exitCode: nil, error: err)]]
            )
            h.core.start()
            await h.demand.wait(count: 3)
            await h.core.waitUntilParserIdle()

            let target = try XCTUnwrap(h.core.currentAttachmentIdentity)
            let uncertain = await h.core.close(expecting: target)
            XCTAssertEqual(uncertain, .attachmentEndedWithoutConfirmedExit(error: err))
            XCTAssertEqual(h.core.lastCloseOutcome, .attachmentEndedWithoutConfirmedExit(error: err))

            h.core.clearCloseOutcome()
            XCTAssertNil(h.core.lastCloseOutcome)
        }
    }
}
#endif
