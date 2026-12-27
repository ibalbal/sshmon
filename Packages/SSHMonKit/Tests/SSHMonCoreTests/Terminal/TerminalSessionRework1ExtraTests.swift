#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

final class BlockingWriteTransport: TerminalPTYTransport {
    let fake: FakeTerminalPTYTransport
    private let onWrite: @Sendable (Data) async -> Void

    init(fake: FakeTerminalPTYTransport, onWrite: @escaping @Sendable (Data) async -> Void) {
        self.fake = fake
        self.onWrite = onWrite
    }

    nonisolated var events: AsyncStream<AirTTYTerminalEvent> { fake.events }
    func start(_ intent: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult { await fake.start(intent, permit: permit) }
    func write(_ data: Data, token: TerminalWriteToken) async { await onWrite(data); await fake.write(data, token: token) }
    func claimControl(forSessionID sessionID: String, expectedGeneration: UInt64, expectedReplayLeg: UInt64, expectedArbitrationEpoch: UInt64, size: TerminalSize, isCurrent: @escaping @Sendable () -> Bool) async throws -> Bool {
        await fake.claimControl(forSessionID: sessionID, expectedGeneration: expectedGeneration, expectedReplayLeg: expectedReplayLeg, expectedArbitrationEpoch: expectedArbitrationEpoch, size: size, isCurrent: isCurrent)
    }
    func writeImmediately(_ data: Data, forSessionID sid: String, token: TerminalWriteToken) async throws -> Bool {
        await fake.writeImmediately(data, forSessionID: sid, token: token)
    }
    @discardableResult
    func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool { await fake.resize(size, token: token) }
    func reconnectNow() async { await fake.reconnectNow() }
    func detach() async { await fake.detach() }
    func close() async { await fake.close() }
}

/// Phase 3 post-fix regression tests covering B1 bounded backlog, B3 + Structural #3 (`closeInternal`),
/// B8 repeated identical `.denied` & feedback sequence without force-flush, and Structural #2 (4-case `AttachTransition`).
@MainActor
final class TerminalSessionRework1ExtraTests: XCTestCase {
    private static let row0 = TerminalTextRange(startRow: 0, startCol: 0, endRow: 0, endCol: 80)
    private static let controllerState = AirTTYPTYControlState(
        role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-1"
    )

    private func hopMainActor() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { c.resume() }
        }
    }

    private func makeCore(
        id: UUID = UUID(),
        transport: any TerminalPTYTransport,
        scheduler: ManualTerminalSessionScheduler = ManualTerminalSessionScheduler(),
        framePublishInterval: Duration = .milliseconds(16),
        checkpointing: TestCheckpointSpec? = nil,
        restoring checkpoint: TerminalCheckpoint? = nil
    ) -> TerminalSessionCore {
        let fixtureStore = makeIsolatedCheckpointStore().store
        return TerminalSessionCore(
            id: id,
            transport: transport,
            appearance: makeIsolatedAppearance(),
            checkpoints: fixtureStore,
            checkpointing: checkpointing?.signedIn(to: fixtureStore),
            hostingResolver: TestHostingResolver(.localDaemon),
            restoring: checkpoint,
            opening: .new,
            initialSize: TerminalSize(cols: 80, rows: 24),
            scheduler: scheduler,
            framePublishInterval: framePublishInterval
        )
    }

    // MARK: - B1: Bounded write backlog

    func testB1BoundedWriteBacklogDropsExcessWhenTransportWriteStalls() async {
        let demand = DemandLatch()
        let write1Entered = expectation(description: "write #1 entered transport")
        let releaseWrite1 = TestAsyncGate()
        defer { releaseWrite1.signal() }
        let writeCount = OSAllocatedUnfairLock(initialState: 0)

        let fake = FakeTerminalPTYTransport(
            script: [
                .attached(makeTestAttachedInfo(sessionID: "sess-backlog", shellGeneration: 1)),
                .controlChanged(Self.controllerState)
            ],
            onDemand: { demand.signal() }
        )
        let transport = BlockingWriteTransport(fake: fake) { _ in
            if writeCount.withLock({ c -> Int in c += 1; return c }) == 1 {
                await releaseWrite1.wait { write1Entered.fulfill() }
            }
        }
        let session = makeCore(transport: transport)
        session.start()
        await demand.wait(count: 3)
        await session.waitUntilParserIdle()

        session.send(.text("w1"))
        await fulfillment(of: [write1Entered], timeout: 5.0)

        for _ in 0..<300 {
            session.send(.text("x"))
        }
        _ = await session.screenText(range: Self.row0)

        releaseWrite1.signal()
        await session.waitUntilParserIdle()

        let sentWrites: [Data] = await fake.calls.compactMap {
            if case .write(let data, _) = $0 { return data }
            return nil
        }
        XCTAssertLessThanOrEqual(sentWrites.count, 129, "bounded write ring must cap backlog (1 in-flight + 128 queued)")
        XCTAssertGreaterThan(sentWrites.count, 1, "queued entries within capacity must still drain")
        XCTAssertEqual(sentWrites.first, Data("w1".utf8))
        await session.detach()
    }

    // MARK: - B3 + Structural #3: closeInternal() coalescing & denied followed by detach

    func testB3CloseInternalCoalescingAndDeniedFollowedByDetach() async {
        // Subcase (a): Concurrent closeInternal() + detach() + closeInternal() ending with exitCode 130.
        do {
            let demand = DemandLatch()
            let closeEntered = expectation(description: "transport.close called")
            let detachEntered = expectation(description: "transport.detach entered")
            let detachRelease = TestAsyncGate()
            defer { detachRelease.signal() }

            let fake = FakeTerminalPTYTransport(
                script: [.attached(makeTestAttachedInfo(sessionID: "sess-b3-int-a"))],
                onDemand: { demand.signal() },
                onDetach: { _ in await detachRelease.wait { detachEntered.fulfill() } },
                onClose: { _ in closeEntered.fulfill() }
            )
            let session = makeCore(transport: fake)
            session.start()
            await demand.wait(count: 2)
            await session.waitUntilParserIdle()

            let closeA = Task { @MainActor in await session.closeInternal() }
            await fulfillment(of: [closeEntered], timeout: 5.0)
            await hopMainActor()

            let detachTask = Task { @MainActor in await session.detach() }
            await fulfillment(of: [detachEntered], timeout: 5.0)

            let closeB = Task { @MainActor in await session.closeInternal() }
            await hopMainActor()

            await fake.inject(.ended(exitCode: 130, error: nil))
            detachRelease.signal()
            let outcomeA = await closeA.value
            await detachTask.value
            let outcomeB = await closeB.value

            XCTAssertEqual(outcomeA, .confirmedHostExit(exitCode: 130))
            XCTAssertEqual(outcomeB, .confirmedHostExit(exitCode: 130))
            XCTAssertEqual(session.lastCloseOutcome, .confirmedHostExit(exitCode: 130))
        }

        // Subcase (b): closeInternal() denied by host, then detach() + closeInternal() ending with (nil, nil).
        do {
            let demand = DemandLatch()
            let closeEntered = expectation(description: "transport.close called for denial")
            let detachEntered = expectation(description: "transport.detach entered after denial")
            let detachRelease = TestAsyncGate()
            defer { detachRelease.signal() }

            let fake = FakeTerminalPTYTransport(
                script: [.attached(makeTestAttachedInfo(sessionID: "sess-b3-int-b"))],
                onDemand: { demand.signal() },
                onDetach: { _ in await detachRelease.wait { detachEntered.fulfill() } },
                onClose: { _ in closeEntered.fulfill() }
            )
            let session = makeCore(transport: fake)
            session.start()
            await demand.wait(count: 2)
            await session.waitUntilParserIdle()

            let deniedClose = Task { @MainActor in await session.closeInternal() }
            await fulfillment(of: [closeEntered], timeout: 5.0)
            await fake.inject(.controlDenied(reason: "obs", kind: .close))
            await demand.wait(count: 3)
            await session.waitUntilParserIdle()
            let deniedOutcome = await deniedClose.value
            XCTAssertEqual(deniedOutcome, .denied(reason: "obs"))
            XCTAssertEqual(session.lastCloseOutcome, .denied(reason: "obs"))

            let detachTask = Task { @MainActor in await session.detach() }
            await fulfillment(of: [detachEntered], timeout: 5.0)
            let closeWhileDetaching = Task { @MainActor in await session.closeInternal() }
            await hopMainActor()

            await fake.inject(.ended(exitCode: nil, error: nil))
            detachRelease.signal()
            let secondOutcome = await closeWhileDetaching.value
            await detachTask.value

            XCTAssertEqual(secondOutcome, .attachmentEndedWithoutConfirmedExit(error: nil))
            XCTAssertEqual(session.lastCloseOutcome, .denied(reason: "obs"))
        }
    }

    // MARK: - B8: Repeated identical .denied & frame coalescing without force-flush

    func testB8RepeatedIdenticalDeniedAndNoForceFlushFrameCoalescing() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-b8-extra")), .controlChanged(Self.controllerState)],
            onDemand: { demand.signal() }
        )
        let session = makeCore(transport: fake, scheduler: scheduler, framePublishInterval: .milliseconds(16))
        session.start()
        await demand.wait(count: 3)
        await session.waitUntilParserProcessed()
        await scheduler.advance(by: .milliseconds(16))
        await session.waitUntilParserProcessed()

        let baseline = session.statePublishCount
        let seq0 = session.feedbackSequence

        let t1 = makeOutputSegment("\u{1b}]2;T1\u{07}", kind: .live, at: 0)
        let t2 = makeOutputSegment("\u{1b}]2;T2\u{07}", kind: .live, at: t1.offsets.upperBound)
        for ev: AirTTYTerminalEvent in [
            .output(t1),
            .input(.queued(totalBytes: 12)),
            .controlChanged(Self.controllerState),
            .controlDenied(reason: "obs", kind: .write),
            .output(t2),
            .controlDenied(reason: "obs", kind: .write)
        ] {
            await fake.inject(ev)
        }
        await demand.wait(count: 9)
        await session.waitUntilParserProcessed()

        // Feedback and state wait for the same frame.
        XCTAssertEqual(session.statePublishCount, baseline)
        XCTAssertEqual(session.feedbackSequence, seq0)
        XCTAssertTrue(session.recentFeedbackEvents.isEmpty)

        // After advancing manual clock by 16ms (WITHOUT waitUntilParserIdle force-flush): exactly +1 state publish!
        await scheduler.advance(by: .milliseconds(16))
        await session.waitUntilParserProcessed()
        XCTAssertEqual(session.statePublishCount, baseline + 1)
        XCTAssertEqual(session.state.title, "T2")
        XCTAssertEqual(session.state.pendingInputBytes, 12)
        XCTAssertEqual(session.state.controlRole, .controller)
        XCTAssertEqual(session.state.inputNotice, .denied(reason: "obs"))

        XCTAssertEqual(session.feedbackSequence, seq0 + 2)
        let newEvents = session.recentFeedbackEvents.filter { $0.sequence > seq0 }
        XCTAssertEqual(newEvents.map(\.kind), [.inputNotice(.denied(reason: "obs"))])
        XCTAssertEqual(newEvents.map(\.count), [2])
        session.consumeFeedbackEvents(through: seq0 + 1)
        XCTAssertEqual(session.recentFeedbackEvents.map(\.sequence), [seq0 + 2])
        session.consumeFeedbackEvents(through: seq0 + 2)
        XCTAssertTrue(session.recentFeedbackEvents.isEmpty)

        await session.detach()
    }

    // MARK: - Structural #2: All 4 AttachTransition cases with restoredBaseline

    func testStructural2AllFourAttachTransitionsWithRestoredBaseline() async throws {
        let sessionID = UUID()
        let context = makeTestCheckpointContext()
        let blankState = try TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24)).serializeState()
        let checkpoint = TerminalCheckpoint(
            sessionID: sessionID,
            ptySessionID: "pty-r",
            streamOffset: 500,
            shellGeneration: 2,
            accountID: context.accountID,
            hostNodeID: context.hostNodeID,
            cols: 80,
            rows: 24,
            state: blankState,
            title: "",
            workingDirectory: nil,
            savedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )

        // (a1) Matching restore attach preserves parsedOffset and parsedShellGeneration without shellReplacedNotice.
        do {
            let demand = DemandLatch()
            let fake = FakeTerminalPTYTransport(
                script: [.attached(makeTestAttachedInfo(
                    sessionID: "s-r1", ptySessionID: "pty-r", resumed: true,
                    replayFrom: 500, replayUntil: 500, shellGeneration: 2
                ))],
                onDemand: { demand.signal() }
            )
            let session = makeCore(id: sessionID, transport: fake, checkpointing: context, restoring: checkpoint)
            session.start()
            await demand.wait(count: 2)
            await session.waitUntilParserIdle()
            XCTAssertEqual(session.metrics.parsedOffset, 500)
            XCTAssertEqual(session.metrics.parsedShellGeneration, 2)
            XCTAssertEqual(session.metrics.writableShellGeneration, 2)
            XCTAssertFalse(session.state.shellReplacedNotice)

            // Subsequent same-PTY re-attach with advanced generation preserves offset & parsed gen, raises notice.
            await fake.inject(.attached(makeTestAttachedInfo(
                sessionID: "s-r1b", ptySessionID: "pty-r", resumed: true,
                replayFrom: 500, replayUntil: 500, shellGeneration: 4
            )))
            await demand.wait(count: 3)
            await session.waitUntilParserIdle()
            XCTAssertEqual(session.metrics.parsedOffset, 500)
            XCTAssertEqual(session.metrics.parsedShellGeneration, 2)
            XCTAssertEqual(session.metrics.writableShellGeneration, 4)
            XCTAssertTrue(session.state.shellReplacedNotice)
            await session.detach()
        }

        // (a2) Matching restore attach with higher replayFrom (800) + streamGap advances parsedOffset preserving parsedGen.
        do {
            let demand = DemandLatch()
            let fake = FakeTerminalPTYTransport(
                script: [.attached(makeTestAttachedInfo(
                    sessionID: "s-r2", ptySessionID: "pty-r", resumed: true,
                    replayFrom: 800, replayUntil: 800, shellGeneration: 2
                ))],
                onDemand: { demand.signal() }
            )
            let session = makeCore(id: sessionID, transport: fake, checkpointing: context, restoring: checkpoint)
            session.start()
            await demand.wait(count: 2)
            await session.waitUntilParserIdle()
            XCTAssertEqual(session.metrics.parsedOffset, 500)
            XCTAssertEqual(session.metrics.parsedShellGeneration, 2)

            await fake.inject(.streamGap(resumeAt: 800))
            await demand.wait(count: 3)
            await session.waitUntilParserIdle()
            XCTAssertEqual(session.metrics.parsedOffset, 800)
            XCTAssertEqual(session.metrics.parsedShellGeneration, 2)
            XCTAssertTrue(session.state.restoreGap)
            await session.detach()
        }

        // (b) Matching restore attach with advanced shellGeneration (3) preserves offset/parsedGen & sets notice.
        do {
            let demand = DemandLatch()
            let fake = FakeTerminalPTYTransport(
                script: [.attached(makeTestAttachedInfo(
                    sessionID: "s-r3", ptySessionID: "pty-r", resumed: true,
                    replayFrom: 500, replayUntil: 500, shellGeneration: 3
                ))],
                onDemand: { demand.signal() }
            )
            let session = makeCore(id: sessionID, transport: fake, checkpointing: context, restoring: checkpoint)
            session.start()
            await demand.wait(count: 2)
            await session.waitUntilParserIdle()
            XCTAssertEqual(session.metrics.parsedOffset, 500)
            XCTAssertEqual(session.metrics.parsedShellGeneration, 2)
            XCTAssertEqual(session.metrics.writableShellGeneration, 3)
            XCTAssertTrue(session.state.shellReplacedNotice)
            await session.detach()
        }

        // (c) Restore attach where host replaced session (explicit replacedSession: true AND mismatched ptySessionID).
        let replacedInfos: [(label: String, info: AirTTYTerminalAttachedInfo)] = [
            ("explicitReplaced", makeTestAttachedInfo(
                sessionID: "s-r4", ptySessionID: "pty-r", resumed: false,
                replayFrom: 120, replayUntil: 120, shellGeneration: 1, replacedSession: true
            )),
            ("newPTYID", makeTestAttachedInfo(
                sessionID: "s-r5", ptySessionID: "pty-new", resumed: false,
                replayFrom: 40, replayUntil: 40, shellGeneration: 1, replacedSession: false
            ))
        ]
        for entry in replacedInfos {
            let demand = DemandLatch()
            let fake = FakeTerminalPTYTransport(script: [.attached(entry.info)], onDemand: { demand.signal() })
            let session = makeCore(id: sessionID, transport: fake, checkpointing: context, restoring: checkpoint)
            session.start()
            await demand.wait(count: 2)
            await session.waitUntilParserIdle()
            XCTAssertEqual(session.metrics.parsedOffset, entry.info.replayFrom, "\(entry.label) must reset parsedOffset")
            XCTAssertNil(session.metrics.parsedShellGeneration, "\(entry.label) must clear parsedShellGeneration")
            XCTAssertEqual(session.metrics.writableShellGeneration, entry.info.shellGeneration)
            XCTAssertTrue(session.state.shellReplacedNotice, "\(entry.label) must raise shellReplacedNotice")
            await session.detach()
        }
    }
}
#endif
