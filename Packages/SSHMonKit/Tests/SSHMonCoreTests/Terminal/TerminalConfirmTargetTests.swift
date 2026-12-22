#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalConfirmTargetTests: XCTestCase {
    private let size = TerminalSize(cols: 80, rows: 3)
    private let controller = AirTTYTerminalEvent.controlChanged(.init(role: .controller, writeMode: "exclusive"))
    private let observer = AirTTYTerminalEvent.controlChanged(.init(role: .observer, writeMode: "exclusive"))

    private func makeSession(
        id: UUID = UUID(),
        store: TerminalCheckpointStore? = nil,
        checkpointing: TerminalCheckpointContext? = nil,
        script: [AirTTYTerminalEvent] = [],
        onClose: (@Sendable (FakeTerminalPTYTransport) async -> Void)? = nil,
        closeVerdicts: [[AirTTYTerminalEvent]] = [],
        appearance: TerminalAppearanceStore = makeIsolatedAppearance(),
        callbacks: TerminalSessionPlatformCallbacks = .init(),
        scheduler: ManualTerminalSessionScheduler = .init()
    ) -> (core: TerminalSessionCore, fake: FakeTerminalPTYTransport, demand: DemandLatch) {
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(
            script: script,
            onDemand: { demand.signal() },
            onClose: onClose,
            closeVerdicts: closeVerdicts
        )
        let core = TerminalSessionCore(
            id: id,
            transport: fake,
            appearance: appearance,
            checkpoints: store ?? makeIsolatedCheckpointStore().store,
            checkpointing: checkpointing,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            initialSize: size,
            platformCallbacks: callbacks,
            scheduler: scheduler,
            framePublishInterval: .zero
        )
        return (core, fake, demand)
    }

    // MARK: - Part 1: currentAttachmentIdentity & observer availability

    func testObserverAndPreControlAttachmentAcquireCurrentAttachmentIdentity() async throws {
        let h = makeSession()
        XCTAssertNil(h.core.currentAttachmentIdentity)
        XCTAssertNil(h.core.writeTarget)

        h.core.start()
        var demandCount = 1
        func feed(_ events: AirTTYTerminalEvent...) async {
            for event in events { await h.fake.inject(event) }
            demandCount += events.count
            await h.demand.wait(count: demandCount)
            await h.core.waitUntilParserIdle()
        }

        // Before .controlChanged (fail-closed observer): writeTarget is nil, identity is available.
        let info = makeTestAttachedInfo(sessionID: "sess-obs", ptySessionID: "pty-obs", shellGeneration: 3)
        await feed(.attached(info))
        XCTAssertNil(h.core.writeTarget)
        let preControl = try XCTUnwrap(h.core.currentAttachmentIdentity)
        XCTAssertEqual(preControl.sessionID, h.core.id)
        XCTAssertEqual(preControl.attachmentID, "sess-obs")
        XCTAssertEqual(preControl.generation, 3)

        // Exclusive observer still gets the exact same identity even without write permission.
        await feed(observer)
        XCTAssertFalse(h.core.state.canWrite)
        XCTAssertNil(h.core.writeTarget)
        XCTAssertEqual(h.core.currentAttachmentIdentity, preControl)

        // Role transition to controller keeps the same identity and matches writeTarget.identity.
        await feed(controller)
        let target = try XCTUnwrap(h.core.writeTarget)
        XCTAssertEqual(target.identity, preControl)
        XCTAssertEqual(h.core.currentAttachmentIdentity, preControl)

        // Disconnection hides currentAttachmentIdentity; reconnecting to the same attachment restores it.
        await feed(.reconnecting(attempt: 1, retryInSeconds: 1))
        XCTAssertNil(h.core.currentAttachmentIdentity)
        await feed(.reconnected)
        XCTAssertEqual(h.core.currentAttachmentIdentity, preControl)

        // Daemon restart hides identity until a fresh attachment arrives.
        await feed(.daemonRestarting)
        XCTAssertNil(h.core.currentAttachmentIdentity)

        await h.core.detach()
        XCTAssertNil(h.core.currentAttachmentIdentity)
    }

    // MARK: - Part 1: Matching identity terminates cleanly (controller & observer)

    func testForgetTerminatingMatchingIdentitySucceedsForControllerAndObserver() async throws {
        // (a) Controller with matching identity confirms host exit and deletes checkpoint.
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let ctx = makeTestCheckpointContext(accountID: "acct-match-ctrl").signedIn(to: store)
            let h = makeSession(
                store: store, checkpointing: ctx,
                script: [
                    .attached(makeTestAttachedInfo(sessionID: "sess-ctrl", ptySessionID: "pty-ctrl", shellGeneration: 2)),
                    controller, .output(makeOutputSegment("ok", at: 0, shellGeneration: 2))
                ],
                closeVerdicts: [[.ended(exitCode: 0, error: nil)]]
            )
            h.core.start(); await h.demand.wait(count: 4); await h.core.waitUntilParserIdle(); await h.core.saveCheckpoint()
            let expected = try XCTUnwrap(h.core.currentAttachmentIdentity)
            let outcome = await h.core.forget(.terminating(expecting: expected))
            XCTAssertEqual(outcome, .forgotten)
            XCTAssertEqual(h.core.lastCloseOutcome, .confirmedHostExit(exitCode: 0))
            let closes = await h.fake.calls.filter { $0 == .close }
            XCTAssertEqual(closes.count, 1)
            let onDisk = await store.load(sessionID: h.core.id)
            XCTAssertNil(onDisk)
        }

        // (b) Observer captures identity (writeTarget == nil); host denies first, then after gaining
        // control the SAME observer-captured identity terminates cleanly.
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let ctx = makeTestCheckpointContext(accountID: "acct-match-obs").signedIn(to: store)
            let h = makeSession(
                store: store, checkpointing: ctx,
                script: [
                    .attached(makeTestAttachedInfo(sessionID: "sess-obs2", ptySessionID: "pty-obs2", shellGeneration: 1)),
                    observer, .output(makeOutputSegment("obs", at: 0, shellGeneration: 1))
                ],
                closeVerdicts: [[.controlDenied(reason: "observer-denied", kind: .close)], [.ended(exitCode: 0, error: nil)]]
            )
            h.core.start(); await h.demand.wait(count: 4); await h.core.waitUntilParserIdle(); await h.core.saveCheckpoint()
            XCTAssertNil(h.core.writeTarget)
            let observerIdentity = try XCTUnwrap(h.core.currentAttachmentIdentity)
            let denied = await h.core.forget(.terminating(expecting: observerIdentity))
            XCTAssertEqual(denied, .denied(reason: "observer-denied"))
            let preserved = await store.load(sessionID: h.core.id)
            XCTAssertNotNil(preserved)

            await h.fake.inject(controller)
            await h.demand.wait(count: 6); await h.core.waitUntilParserIdle()
            let confirmed = await h.core.forget(.terminating(expecting: observerIdentity))
            XCTAssertEqual(confirmed, .forgotten)
            let gone = await store.load(sessionID: h.core.id)
            XCTAssertNil(gone)
        }
    }

    // MARK: - Part 1: Shell replaced during confirmation (published & unpublished)

    func testForgetTerminatingReturnsTargetChangedWhenShellReplacedDuringConfirmation() async throws {
        // (a) Published .shellReplaced(generation: 2) before confirmation completes.
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let ctx = makeTestCheckpointContext(accountID: "acct-shell-pub").signedIn(to: store)
            let h = makeSession(
                store: store,
                checkpointing: ctx,
                script: [
                    .attached(makeTestAttachedInfo(sessionID: "sess-sr", ptySessionID: "pty-sr", shellGeneration: 1)),
                    controller,
                    .output(makeOutputSegment("v1", at: 0, shellGeneration: 1))
                ],
                closeVerdicts: [[.ended(exitCode: 0, error: nil)]]
            )
            h.core.start()
            await h.demand.wait(count: 4)
            await h.core.waitUntilParserIdle()
            await h.core.saveCheckpoint()

            let confirmedTarget = try XCTUnwrap(h.core.currentAttachmentIdentity)
            XCTAssertEqual(confirmedTarget.generation, 1)

            await h.fake.inject(.shellReplaced(generation: 2))
            await h.demand.wait(count: 5)
            await h.core.waitUntilParserIdle()

            let outcome = await h.core.forget(.terminating(expecting: confirmedTarget))
            XCTAssertEqual(outcome, .targetChanged)
            XCTAssertFalse(h.core.isEnded)
            XCTAssertNil(h.core.lastCloseOutcome)
            let closes = await h.fake.calls.filter { $0 == .close }
            XCTAssertTrue(closes.isEmpty, "Stale confirmation must not send close to new shell")
            let kept = await store.load(sessionID: h.core.id)
            XCTAssertNotNil(kept, "targetChanged must preserve checkpoint on disk")
            XCTAssertEqual(h.core.currentAttachmentIdentity?.generation, 2)
            await h.core.detach()
        }

        // (b) Unpublished .shellReplaced(generation: 2) already delivered to inputGate while parserQueue is suspended.
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let ctx = makeTestCheckpointContext(accountID: "acct-shell-unpub").signedIn(to: store)
            let h = makeSession(
                store: store,
                checkpointing: ctx,
                script: [
                    .attached(makeTestAttachedInfo(sessionID: "sess-unpub", ptySessionID: "pty-unpub", shellGeneration: 1)),
                    controller,
                    .output(makeOutputSegment("v1", at: 0, shellGeneration: 1))
                ],
                closeVerdicts: [[.ended(exitCode: 0, error: nil)]]
            )
            h.core.start()
            await h.demand.wait(count: 4)
            await h.core.waitUntilParserIdle()
            await h.core.saveCheckpoint()

            let confirmedTarget = try XCTUnwrap(h.core.currentAttachmentIdentity)
            h.core.driver.parserQueue.suspend()
            await h.fake.inject(.shellReplaced(generation: 2))
            await h.demand.wait(count: 5)

            // Published frame still shows gen 1 while transport has delivered gen 2: refuse both binding and termination.
            XCTAssertNil(h.core.currentAttachmentIdentity)
            let outcome = await h.core.forget(.terminating(expecting: confirmedTarget))
            XCTAssertEqual(outcome, .targetChanged)
            let closes = await h.fake.calls.filter { $0 == .close }
            XCTAssertTrue(closes.isEmpty, "Unpublished shell replacement must abort close immediately")

            h.core.driver.parserQueue.resume()
            await h.core.waitUntilParserIdle()
            XCTAssertEqual(h.core.currentAttachmentIdentity?.generation, 2)
            let kept = await store.load(sessionID: h.core.id)
            XCTAssertNotNil(kept)
            await h.core.detach()
        }
    }

    // MARK: - Part 1: PTY replacement, same-name reattach, cross-session, ended & concurrent mismatch

    func testForgetTerminatingRejectsReplacedPTYReattachWrongSessionEndedAndConcurrentMismatch() async throws {
        // (a) Replaced PTY + same-name same-generation reattach both return .targetChanged with 0 close.
        do {
            let (store, _) = makeIsolatedCheckpointStore()
            let ctx = makeTestCheckpointContext(accountID: "acct-reattach").signedIn(to: store)
            let h = makeSession(
                store: store,
                checkpointing: ctx,
                script: [
                    .attached(makeTestAttachedInfo(sessionID: "sess-1", ptySessionID: "pty-1", shellGeneration: 1)),
                    controller,
                    .output(makeOutputSegment("p1", at: 0, shellGeneration: 1))
                ],
                closeVerdicts: [[.ended(exitCode: 0, error: nil)]]
            )
            h.core.start()
            await h.demand.wait(count: 4)
            await h.core.waitUntilParserIdle()
            await h.core.saveCheckpoint()
            let firstID = try XCTUnwrap(h.core.currentAttachmentIdentity)

            // Same-name, same-generation reattachment advances attachEpoch.
            await h.fake.inject(.attached(makeTestAttachedInfo(sessionID: "sess-1", ptySessionID: "pty-1", resumed: true, shellGeneration: 1)))
            await h.demand.wait(count: 5)
            await h.core.waitUntilParserIdle()
            let secondID = try XCTUnwrap(h.core.currentAttachmentIdentity)
            XCTAssertNotEqual(firstID, secondID)
            let reattachOutcome = await h.core.forget(.terminating(expecting: firstID))
            XCTAssertEqual(reattachOutcome, .targetChanged)

            // Replaced PTY with new sessionID / ptySessionID.
            await h.fake.inject(.attached(makeTestAttachedInfo(sessionID: "sess-2", ptySessionID: "pty-2", shellGeneration: 1, replacedSession: true)))
            await h.demand.wait(count: 6)
            await h.core.waitUntilParserIdle()
            let replacedOutcome = await h.core.forget(.terminating(expecting: secondID))
            XCTAssertEqual(replacedOutcome, .targetChanged)

            let closes = await h.fake.calls.filter { $0 == .close }
            XCTAssertTrue(closes.isEmpty)
            let kept = await store.load(sessionID: h.core.id)
            XCTAssertNotNil(kept)

            // Cross-session identity rejected by another live session.
            let thirdID = try XCTUnwrap(h.core.currentAttachmentIdentity)
            let other = makeSession(script: [
                .attached(makeTestAttachedInfo(sessionID: "sess-2", ptySessionID: "pty-2", shellGeneration: 1)),
                controller
            ])
            other.core.start()
            await other.demand.wait(count: 3)
            await other.core.waitUntilParserIdle()
            let wrongSessionOutcome = await other.core.forget(.terminating(expecting: thirdID))
            XCTAssertEqual(wrongSessionOutcome, .targetChanged)
            let otherCloses = await other.fake.calls.filter { $0 == .close }
            XCTAssertTrue(otherCloses.isEmpty)

            // Concurrent mismatched forget does not coalesce onto in-flight valid forget.
            let closeEntered = TestAsyncGate()
            let closeTarget = makeSession(
                script: [.attached(makeTestAttachedInfo(sessionID: "sess-c", ptySessionID: "pty-c", shellGeneration: 1)), controller],
                onClose: { _ in closeEntered.signal() }
            )
            closeTarget.core.start()
            await closeTarget.demand.wait(count: 3)
            await closeTarget.core.waitUntilParserIdle()
            let validID = try XCTUnwrap(closeTarget.core.currentAttachmentIdentity)
            let validTask = Task { @MainActor in await closeTarget.core.forget(.terminating(expecting: validID)) }
            await closeEntered.wait()
            let mismatchWhileInFlight = await closeTarget.core.forget(.terminating(expecting: thirdID))
            XCTAssertEqual(mismatchWhileInFlight, .targetChanged)
            await closeTarget.fake.inject(.ended(exitCode: 0, error: nil))
            let validOutcome = await validTask.value
            XCTAssertEqual(validOutcome, .forgotten)

            // Already ended session rejects stale identity without deleting checkpoint.
            await h.fake.inject(.ended(exitCode: 0, error: nil))
            let ended = await waitUntil(h.core) { $0.state.link == .ended(exitCode: 0, error: nil) }
            XCTAssertTrue(ended)
            XCTAssertNil(h.core.currentAttachmentIdentity)
            let afterEndOutcome = await h.core.forget(.terminating(expecting: thirdID))
            XCTAssertEqual(afterEndOutcome, .targetChanged)
            let keptAfterEnd = await store.load(sessionID: h.core.id)
            XCTAssertNotNil(keptAfterEnd)

            await other.core.detach()
        }
    }

    // MARK: - Addendum 1 (06C-B P1): Logged-in new session failing before first attach

    func testLoggedInNewSessionFailedBeforeFirstAttachForgetsSuccessfully() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let login = try XCTUnwrap(store.signIn(account: "acct-preattach-fail"))
        let ctx = TerminalCheckpointContext(login: login, hostNodeID: "node-1", policy: .persist)

        // (a) Connection ends with error before any .attached event; no committed slot exists.
        let connectError = AirTTYConnError(code: .unreachable, message: "dial failed")
        let failedCore = TerminalSessionCore(
            transport: FakeTerminalPTYTransport(script: [.ended(exitCode: nil, error: connectError)]),
            appearance: makeIsolatedAppearance(), checkpoints: store, checkpointing: ctx,
            hostingResolver: TestHostingResolver(.localDaemon), opening: .new, initialSize: size
        )
        failedCore.start()
        let ended = await waitUntil(failedCore) {
            if case .ended(nil, let err) = $0.state.link { return err == connectError }
            return false
        }
        XCTAssertTrue(ended)
        let failedOutcome = await failedCore.forget(.historyOnly)
        XCTAssertEqual(failedOutcome, .forgotten)

        // (b) Logged-in new session still connecting (never attached) also forgets cleanly.
        let demand = DemandLatch()
        let connectingTransport = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let connectingCore = TerminalSessionCore(
            transport: connectingTransport, appearance: makeIsolatedAppearance(), checkpoints: store,
            checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon), opening: .new, initialSize: size
        )
        connectingCore.start()
        await demand.wait(count: 1)
        let connectingOutcome = await connectingCore.forget(.historyOnly)
        XCTAssertEqual(connectingOutcome, .forgotten)
        let connectingCalls = await connectingTransport.calls
        XCTAssertEqual(connectingCalls.filter { $0 == .detach }.count, 1)

        // (c) Guardrail (P01): when authority DOES hold a committed slot for this sessionID,
        // an unbound pre-start Core must still be rejected and preserve the committed checkpoint.
        let occupiedID = UUID()
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 3))
        let existing = TerminalCheckpoint(
            sessionID: occupiedID, ptySessionID: "pty-occupied", streamOffset: 10, shellGeneration: 1,
            accountID: "acct-preattach-fail", hostNodeID: "node-1", cols: 80, rows: 3,
            state: try guardState.serializeState(), title: "Existing", workingDirectory: nil,
            savedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try await store.save(existing)
        let staleCore = TerminalSessionCore(
            id: occupiedID, transport: FakeTerminalPTYTransport(), appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: ctx, hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new, initialSize: size
        )
        let staleOutcome = await staleCore.forget(.historyOnly)
        XCTAssertEqual(staleOutcome, .removalFailed(hostExitConfirmed: false))
        let preserved = await store.load(sessionID: occupiedID)
        XCTAssertEqual(preserved, existing)
    }

    // MARK: - Addendum 2 (05C-C): deliver(.paste...) follows scrollToBottomOnInput

    func testDeliverPasteFollowsScrollToBottomOnInputSetting() async throws {
        let appearance = makeIsolatedAppearance()
        var followCount = 0
        var callbacks = TerminalSessionPlatformCallbacks()
        let recorder = FollowBox()
        callbacks.inputFollowRequested = { recorder.onFollow?() }
        let h = makeSession(appearance: appearance, callbacks: callbacks)
        recorder.onFollow = {
            MainActor.assertIsolated()
            XCTAssertFalse(h.core.state.scroll.isUserScrolling)
            followCount += 1
        }

        h.core.start()
        var expectedDemand = 1
        func feed(_ events: AirTTYTerminalEvent...) async {
            for event in events { await h.fake.inject(event) }
            expectedDemand += events.count
            await h.demand.wait(count: expectedDemand)
            await h.core.waitUntilParserIdle()
        }

        let initialOutput = "1\r\n2\r\n3\r\n4\r\n5\u{1b}[?2004h"
        await feed(
            .attached(makeTestAttachedInfo()),
            controller,
            .output(makeOutputSegment(initialOutput, at: 0))
        )
        let target = try XCTUnwrap(h.core.writeTarget)

        // 1. scrollToBottomOnInput == true: .text/.bytes stay put, .paste returns to bottom.
        appearance.scrollToBottomOnInput = true
        h.core.scroll(.toLine(0))
        XCTAssertTrue(h.core.state.scroll.isUserScrolling)

        let textResult = await h.core.deliver(.text("bg"), to: target)
        XCTAssertEqual(textResult, .written(bytes: 2))
        let bytesResult = await h.core.deliver(.bytes(Data("raw".utf8)), to: target)
        XCTAssertEqual(bytesResult, .written(bytes: 3))
        await h.core.waitUntilParserIdle()
        XCTAssertTrue(h.core.state.scroll.isUserScrolling, "Programmatic .text/.bytes must not interrupt scrollback")
        XCTAssertEqual(followCount, 0)

        let pasteOn = await h.core.deliver(.paste("a\nb", requireBracketedForMultiline: true), to: target)
        XCTAssertEqual(pasteOn, .written(bytes: 15))
        await h.core.waitUntilParserIdle()
        XCTAssertFalse(h.core.state.scroll.isUserScrolling, "deliver(.paste) must scroll to bottom when scrollToBottomOnInput is enabled")
        XCTAssertEqual(followCount, 1)

        // 2. scrollToBottomOnInput == false: .paste does not move viewport.
        appearance.scrollToBottomOnInput = false
        h.core.scroll(.toLine(0))
        XCTAssertTrue(h.core.state.scroll.isUserScrolling)

        let pasteOff = await h.core.deliver(.paste("c\nd", requireBracketedForMultiline: true), to: target)
        XCTAssertEqual(pasteOff, .written(bytes: 15))
        await h.core.waitUntilParserIdle()
        XCTAssertTrue(h.core.state.scroll.isUserScrolling, "deliver(.paste) must not scroll when scrollToBottomOnInput is disabled")
        XCTAssertEqual(followCount, 1)

        // 3. Rejected .paste (bracketedPasteRequired) must not scroll even when follow is enabled.
        appearance.scrollToBottomOnInput = true
        let disableBracketed = "\u{1b}[?2004l"
        await feed(.output(makeOutputSegment(disableBracketed, at: UInt64(initialOutput.utf8.count))))
        h.core.scroll(.toLine(0))
        XCTAssertTrue(h.core.state.scroll.isUserScrolling)

        let rejected = await h.core.deliver(.paste("e\nf", requireBracketedForMultiline: true), to: target)
        XCTAssertEqual(rejected, .rejected(.bracketedPasteRequired))
        await h.core.waitUntilParserIdle()
        XCTAssertTrue(h.core.state.scroll.isUserScrolling, "Rejected deliver(.paste) must not scroll")
        XCTAssertEqual(followCount, 1)

        // 4. Alternate screen must not trigger follow even when scrollToBottomOnInput is enabled.
        let enterAlt = "\u{1b}[?1049h"
        let altOffset = UInt64(initialOutput.utf8.count + disableBracketed.utf8.count)
        await feed(.output(makeOutputSegment(enterAlt, at: altOffset)))
        let altPaste = await h.core.deliver(.paste("single", requireBracketedForMultiline: true), to: target)
        XCTAssertEqual(altPaste, .written(bytes: 6))
        await h.core.waitUntilParserIdle()
        XCTAssertEqual(followCount, 1, "deliver(.paste) on alternate screen must not trigger input follow")

        await h.core.detach()
    }
}

@MainActor
private final class FollowBox {
    var onFollow: (() -> Void)?
}

@MainActor
func makeProbeAttachmentIdentity(size: TerminalSize = .init(cols: 40, rows: 10)) async throws -> TerminalAttachmentIdentity {
    let demand = DemandLatch()
    let fake = FakeTerminalPTYTransport(
        script: [.attached(makeTestAttachedInfo(sessionID: "probe-sess", ptySessionID: "probe-pty"))],
        onDemand: { demand.signal() }
    )
    let probe = TerminalSessionCore(
        transport: fake, appearance: makeIsolatedAppearance(),
        checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
        hostingResolver: TestHostingResolver(.localDaemon), initialSize: size,
        framePublishInterval: .zero
    )
    probe.start()
    await demand.wait(count: 2)
    await probe.waitUntilParserIdle()
    let identity = try XCTUnwrap(probe.currentAttachmentIdentity)
    await probe.detach()
    return identity
}
#endif
