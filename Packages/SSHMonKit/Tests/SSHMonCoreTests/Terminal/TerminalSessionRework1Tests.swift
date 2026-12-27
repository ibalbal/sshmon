#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

private final class AsyncGate: Sendable {
    private struct State: Sendable { var opened = false; var waiters: [CheckedContinuation<Void, Never>] = [] }
    private let state = OSAllocatedUnfairLock(initialState: State())
    func open() {
        let pending = state.withLock { s -> [CheckedContinuation<Void, Never>] in
            guard !s.opened else { return [] }
            s.opened = true; let list = s.waiters; s.waiters.removeAll(); return list
        }
        for cont in pending { cont.resume() }
    }
    func wait() async {
        guard !state.withLock({ $0.opened }) else { return }
        await withCheckedContinuation { cont in
            let ready = state.withLock { s -> Bool in if s.opened { return true }; s.waiters.append(cont); return false }
            if ready { cont.resume() }
        }
    }
}

private final class SignalBox: @unchecked Sendable {
    private let sem = DispatchSemaphore(value: 0)
    func signal() { sem.signal() }
    @discardableResult func wait(seconds: TimeInterval = 5.0) -> Bool { sem.wait(timeout: .now() + seconds) == .success }
}

private final class WeakSessionBox: @unchecked Sendable {
    private struct Ref { weak var value: TerminalSessionCore? }
    private let lock = OSAllocatedUnfairLock(initialState: Ref())
    func set(_ s: TerminalSessionCore) { lock.withLock { $0.value = s } }
    func get() -> TerminalSessionCore? { lock.withLock { $0.value } }
}

private final class HookedTransport: TerminalPTYTransport {
    let fake: FakeTerminalPTYTransport
    private let onWrite: (@Sendable (Data) async -> Void)?
    init(fake: FakeTerminalPTYTransport, onWrite: (@Sendable (Data) async -> Void)? = nil) { self.fake = fake; self.onWrite = onWrite }
    nonisolated var events: AsyncStream<AirTTYTerminalEvent> { fake.events }
    func start(_ intent: AirTTYTerminalOpenIntent, permit: AirTTYTerminalStartPermit) async -> AirTTYTerminalStartResult { await fake.start(intent, permit: permit) }
    func write(_ data: Data, token: TerminalWriteToken) async { if let onWrite { await onWrite(data) }; await fake.write(data, token: token) }
    func claimControl(forSessionID sessionID: String, expectedGeneration: UInt64, expectedReplayLeg: UInt64, expectedArbitrationEpoch: UInt64, size: TerminalSize, isCurrent: @escaping @Sendable () -> Bool) async throws -> Bool {
        await fake.claimControl(forSessionID: sessionID, expectedGeneration: expectedGeneration, expectedReplayLeg: expectedReplayLeg, expectedArbitrationEpoch: expectedArbitrationEpoch, size: size, isCurrent: isCurrent)
    }
    func writeImmediately(_ data: Data, forSessionID sid: String, token: TerminalWriteToken) async throws -> Bool { await fake.writeImmediately(data, forSessionID: sid, token: token) }
    @discardableResult
    func resize(_ size: TerminalSize, token: TerminalWriteToken) async -> Bool { await fake.resize(size, token: token) }
    func reconnectNow() async { await fake.reconnectNow() }
    func detach() async { await fake.detach() }
    func close() async { await fake.close() }
}

private struct SignalHookPlugin: TerminalSessionPlugin {
    let onSignal: @Sendable (TerminalSignal) -> Void
    var stateKey: WritableKeyPath<TerminalSessionState, String> { \.title }
    var screenProbeInterval: Duration? { nil }
    mutating func handle(_ signal: TerminalSignal, screen: any TerminalScreenReader, now: ContinuousClock.Instant) -> String? {
        onSignal(signal); return nil
    }
}

/// Phase 1 (RED) regression suite covering P2-02b-1b-i Rework 1 items B1-B9 and Structural #1.
@MainActor
final class TerminalSessionRework1Tests: XCTestCase {
    private static let row0 = TerminalTextRange(startRow: 0, startCol: 0, endRow: 0, endCol: 80)
    private static let controllerState = AirTTYPTYControlState(
        role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-1"
    )
    private static let observerState = AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "iPad")
    private static let hintPayload: String =
        "You've hit your limit · resets 4pm\r\nWould you like to run the following command?\r\n$ swift test\r\n"
        + "› 1. Yes, proceed (y)\r\n  2. No (esc)\r\nPress enter to confirm or esc to cancel"

    private func hopMainActor() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in DispatchQueue.main.async { c.resume() } }
    }

    private func makeCore(
        transport: any TerminalPTYTransport,
        plugins: [any TerminalSessionPlugin] = TerminalSessionPlugins.standard,
        callbacks: TerminalSessionPlatformCallbacks = .init(),
        scheduler: ManualTerminalSessionScheduler = ManualTerminalSessionScheduler(),
        framePublishInterval: Duration = .milliseconds(16)
    ) -> TerminalSessionCore {
        TerminalSessionCore(
            transport: transport, appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon), opening: .new, plugins: plugins,
            initialSize: TerminalSize(cols: 80, rows: 24), platformCallbacks: callbacks,
            scheduler: scheduler, framePublishInterval: framePublishInterval
        )
    }

    private func startSession(
        script: [AirTTYTerminalEvent],
        plugins: [any TerminalSessionPlugin] = TerminalSessionPlugins.standard,
        callbacks: TerminalSessionPlatformCallbacks = .init(),
        scheduler: ManualTerminalSessionScheduler = ManualTerminalSessionScheduler(),
        onDetach: (@Sendable (FakeTerminalPTYTransport) async -> Void)? = nil,
        onClose: (@Sendable (FakeTerminalPTYTransport) async -> Void)? = nil
    ) async -> (session: TerminalSessionCore, fake: FakeTerminalPTYTransport, demand: DemandLatch) {
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(script: script, onDemand: { demand.signal() }, onDetach: onDetach, onClose: onClose)
        let session = makeCore(transport: fake, plugins: plugins, callbacks: callbacks, scheduler: scheduler)
        session.start(); await demand.wait(count: script.count + 1); await session.waitUntilParserIdle()
        return (session, fake, demand)
    }

    private func startBlockedWriteSession(
        attached: AirTTYTerminalAttachedInfo,
        onDetach: (@Sendable (FakeTerminalPTYTransport) async -> Void)? = nil
    ) async -> (session: TerminalSessionCore, fake: FakeTerminalPTYTransport, demand: DemandLatch, release: AsyncGate) {
        let demand = DemandLatch(); let write1Entered = AsyncGate(); let release = AsyncGate()
        let writeCount = OSAllocatedUnfairLock(initialState: 0)
        let fake = FakeTerminalPTYTransport(
            script: [.attached(attached), .controlChanged(Self.controllerState)],
            onDemand: { demand.signal() }, onDetach: onDetach
        )
        let transport = HookedTransport(fake: fake, onWrite: { _ in
            if writeCount.withLock({ c -> Int in c += 1; return c }) == 1 { write1Entered.open(); await release.wait() }
        })
        let session = makeCore(transport: transport)
        session.start(); await demand.wait(count: 3); await session.waitUntilParserIdle()
        session.send(.text("w1")); await write1Entered.wait()
        return (session, fake, demand, release)
    }

    private func writes(of fake: FakeTerminalPTYTransport) async -> [Data] {
        await fake.calls.compactMap { if case .write(let d, _) = $0 { return d }; return nil }
    }
    private func replies(of fake: FakeTerminalPTYTransport) async -> [Data] {
        await fake.calls.compactMap { if case .writeImmediately(let d, _, _) = $0 { return d }; return nil }
    }
    private func resizes(of fake: FakeTerminalPTYTransport) async -> [TerminalSize] {
        await fake.calls.compactMap { if case .resize(let s) = $0 { return s }; return nil }
    }

    // MARK: - B1: Stale queued writes/replies & protocol-error detach not blocked by pending write

    private func assertFirstWriteRejected(_ fake: FakeTerminalPTYTransport) async {
        let accepted = await fake.acceptedWrites
        let discarded = await fake.discardedWrites
        XCTAssertTrue(accepted.isEmpty)
        XCTAssertEqual(discarded, [Data("w1".utf8).count])
    }

    func testB1BlockedFirstWriteThenShellReplacedPreventsStaleSecondWriteAndReply() async {
        let h = await startBlockedWriteSession(attached: makeTestAttachedInfo(sessionID: "sess-b1-1", shellGeneration: 1))
        defer { h.release.open() }
        h.session.send(.text("stale2")); h.session.paste("stalePaste")
        await h.fake.inject(.output(makeOutputSegment("DA\u{1b}[c", kind: .live, at: 0, shellGeneration: 1)))
        await h.demand.wait(count: 4)
        let line0 = await h.session.screenText(range: Self.row0)
        XCTAssertEqual(line0, "DA")
        await h.fake.inject(.shellReplaced(generation: 2))
        await h.demand.wait(count: 5)
        _ = await h.session.screenText(range: Self.row0)

        h.release.open(); await h.session.waitUntilParserIdle()
        let attempts = await writes(of: h.fake); let sentReplies = await replies(of: h.fake)
        XCTAssertEqual(attempts, [Data("w1".utf8)], "stale2/stalePaste queued before shellReplaced must not be sent")
        XCTAssertTrue(sentReplies.isEmpty, "G1 DA reply queued before shellReplaced must not be sent")
        await assertFirstWriteRejected(h.fake)
        await h.session.detach()
    }

    func testB1BlockedFirstWriteThenQ44ReplacedSessionPreventsStaleInput() async {
        let h = await startBlockedWriteSession(attached: makeTestAttachedInfo(sessionID: "sess-1", ptySessionID: "pty-1", shellGeneration: 1))
        defer { h.release.open() }
        h.session.send(.text("staleQ44")); _ = await h.session.screenText(range: Self.row0)
        await h.fake.inject(.attached(makeTestAttachedInfo(sessionID: "sess-2", ptySessionID: "pty-2", shellGeneration: 1, replacedSession: true)))
        await h.fake.inject(.controlChanged(Self.controllerState))
        await h.demand.wait(count: 5); _ = await h.session.screenText(range: Self.row0)

        h.release.open(); await h.session.waitUntilParserIdle()
        let attempts = await writes(of: h.fake)
        XCTAssertFalse(attempts.contains(Data("staleQ44".utf8)), "staleQ44 queued before replacedSession must not be sent")
        await assertFirstWriteRejected(h.fake)
        await h.session.detach()
    }

    func testB1BlockedFirstWriteThenRevokeRestorePreventsStaleInput() async {
        let h = await startBlockedWriteSession(attached: makeTestAttachedInfo(sessionID: "sess-b1-3", shellGeneration: 1))
        defer { h.release.open() }
        h.session.send(.text("staleRevoked")); _ = await h.session.screenText(range: Self.row0)
        let restored = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-2")
        await h.fake.inject(.controlChanged(Self.observerState))
        await h.fake.inject(.controlChanged(restored))
        await h.demand.wait(count: 5); _ = await h.session.screenText(range: Self.row0)

        h.release.open(); await h.session.waitUntilParserIdle()
        let attempts = await writes(of: h.fake)
        XCTAssertFalse(attempts.contains(Data("staleRevoked".utf8)), "staleRevoked queued before revoke must not be sent")
        await assertFirstWriteRejected(h.fake)
        await h.session.detach()
    }

    func testB1ProtocolErrorDetachNotBlockedByPendingWrite() async {
        let detachFired = expectation(description: "protocol error detach fires while write #1 is still blocked")
        let fulfilled = OSAllocatedUnfairLock(initialState: false)
        let h = await startBlockedWriteSession(
            attached: makeTestAttachedInfo(sessionID: "sess-b1-4", replayFrom: 0, replayUntil: 0, shellGeneration: 1),
            onDetach: { _ in if fulfilled.withLock({ d -> Bool in guard !d else { return false }; d = true; return true }) { detachFired.fulfill() } }
        )
        defer { h.release.open() }
        await h.fake.inject(.output(makeOutputSegment("JUMP", kind: .live, at: 99, shellGeneration: 1)))
        await fulfillment(of: [detachFired], timeout: 1.0)
        h.release.open(); await h.session.waitUntilParserIdle()
    }

    // MARK: - B2: Replay / synthetic hint isolation against live SGR & unrelated row updates

    func testB2ReplayHintsDoNotFireOnLiveSGROrUnrelatedRowUpdateThenFireOnRealRedraw() async {
        let scheduler = ManualTerminalSessionScheduler()
        let replaySeg = makeOutputSegment(Self.hintPayload + "\r\n", kind: .replay, at: 0)
        var offset = replaySeg.offsets.upperBound
        let h = await startSession(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-b2-1", replayFrom: 0, replayUntil: offset)), .output(replaySeg), .replayEnded(at: offset)],
            scheduler: scheduler
        )
        var expectedDemand = 4
        func pushLive(_ text: String) async {
            let seg = makeOutputSegment(text, kind: .live, at: offset)
            offset = seg.offsets.upperBound; expectedDemand += 1
            await h.fake.inject(.output(seg)); await h.demand.wait(count: expectedDemand)
            await h.session.waitUntilParserIdle()
            await advanceAndSettle(scheduler: scheduler, session: h.session, by: .milliseconds(350))
        }

        await pushLive("\u{1b}[32m")
        XCTAssertNil(h.session.state.approvalHint, "live SGR-only must not fire replay approvalHint")
        XCTAssertNil(h.session.state.quotaHint, "live SGR-only must not fire replay quotaHint")
        await pushLive("\u{1b}[20;1Hunrelated status\r\n")
        XCTAssertNil(h.session.state.approvalHint, "unrelated row update must not fire replay approvalHint")
        XCTAssertNil(h.session.state.quotaHint, "unrelated row update must not fire replay quotaHint")
        await pushLive("\u{1b}[2J\u{1b}[H" + Self.hintPayload)
        XCTAssertNil(h.session.state.approvalHint, "the same visible widget remains in the baseline")
        XCTAssertNil(h.session.state.quotaHint)
        await pushLive("\u{1b}[2J\u{1b}[H")
        await pushLive(Self.hintPayload)
        XCTAssertNotNil(h.session.state.approvalHint, "real live redraw must fire approvalHint")
        XCTAssertNotNil(h.session.state.quotaHint, "real live redraw must fire quotaHint")
        await h.session.detach()
    }

    func testB2SyntheticHintsDoNotFireOnLiveSGROrHysteresisExpiry() async {
        let scheduler = ManualTerminalSessionScheduler()
        let burst = makeOutputSegment("⠋ Thinking... (esc to interrupt)\r\n" + String(repeating: "stream ", count: 90) + "\r\n", kind: .live, at: 0)
        let h = await startSession(script: [.attached(makeTestAttachedInfo(sessionID: "sess-b2-2")), .output(burst)], scheduler: scheduler)
        await advanceAndSettle(scheduler: scheduler, session: h.session, by: .milliseconds(260))

        let resumeAt = burst.offsets.upperBound + 200
        await h.fake.inject(.streamGap(resumeAt: resumeAt))
        await h.fake.inject(.output(makeSyntheticSegment("\u{1b}[2J\u{1b}[H" + Self.hintPayload, at: resumeAt)))
        await h.fake.inject(.output(makeOutputSegment("\u{1b}[0m", kind: .live, at: resumeAt)))
        await h.demand.wait(count: 6); await h.session.waitUntilParserIdle()

        for step in [Duration.milliseconds(350), .milliseconds(1_500), .milliseconds(4_000)] {
            await advanceAndSettle(scheduler: scheduler, session: h.session, by: step)
            XCTAssertNil(h.session.state.approvalHint, "synthetic approvalHint must not fire after \(step)")
            XCTAssertNil(h.session.state.quotaHint, "synthetic quotaHint must not fire after \(step)")
        }
        await h.session.detach()
    }

    // MARK: - B3: Concurrent close() and detach() preserves confirmed exit & error

    private func runB3Case(endedEvent: AirTTYTerminalEvent, expected: TerminalCloseOutcome) async throws {
        let closeEntered = AsyncGate(); let detachEntered = AsyncGate(); let detachRelease = AsyncGate()
        defer { detachRelease.open() }
        let h = await startSession(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-b3"))],
            onDetach: { _ in detachEntered.open(); await detachRelease.wait() },
            onClose: { _ in closeEntered.open() }
        )
        let target = try XCTUnwrap(h.session.currentAttachmentIdentity)
        let closeA = Task { @MainActor in await h.session.close(expecting: target) }
        await closeEntered.wait(); await hopMainActor()
        let detachTask = Task { @MainActor in await h.session.detach() }
        await detachEntered.wait()
        let closeB = Task { @MainActor in await h.session.close(expecting: target) }
        await hopMainActor()
        await h.fake.inject(endedEvent); detachRelease.open()
        let outcomeA = await closeA.value; await detachTask.value; let outcomeB = await closeB.value
        XCTAssertEqual([outcomeA, outcomeB, h.session.lastCloseOutcome], [expected, expected, expected])
    }

    func testB3ConcurrentCloseAndDetachPreservesConfirmedExitAndError() async throws {
        try await runB3Case(endedEvent: .ended(exitCode: 130, error: nil), expected: .confirmedHostExit(exitCode: 130))
        let timedOut = AirTTYConnError(code: .timedOut, message: "close timed out")
        try await runB3Case(endedEvent: .ended(exitCode: nil, error: timedOut), expected: .attachmentEndedWithoutConfirmedExit(error: timedOut))
    }

    // MARK: - B4: Detach during blocked callback suppresses remaining side effects in same slice

    func testB4DetachDuringBlockedCallbackSuppressesRemainingSideEffectsInSameSlice() async {
        let firstEntered = AsyncGate(); let unblockFirst = SignalBox(); let detachStarted = AsyncGate()
        defer { unblockFirst.signal() }
        let callbacks = RecordedPlatformCallbacks(onNotification: { note in
            if note.body == "first" { firstEntered.open(); _ = unblockFirst.wait(seconds: 5.0) }
        })
        let payload = "\u{1b}]9;first\u{07}\u{1b}]9;second\u{07}\u{1b}]52;c;aGVsbG8=\u{07}\u{07}TAIL_OK"
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-b4")), .output(makeOutputSegment(payload, kind: .live, at: 0))],
            onDetach: { t in detachStarted.open(); await t.inject(.ended(exitCode: nil, error: nil)) }
        )
        let session = makeCore(transport: fake, callbacks: callbacks.callbacks)
        session.start(); await firstEntered.wait()
        let detachTask = Task { @MainActor in await session.detach() }
        await detachStarted.wait(); unblockFirst.signal(); await detachTask.value

        XCTAssertEqual(callbacks.notifications.count, 1, "second notification in same slice must be suppressed")
        XCTAssertTrue(callbacks.clipboardCopies.isEmpty, "OSC 52 in same slice must be suppressed")
        XCTAssertEqual(session.state.bellCount, 0, "BEL in same slice must be suppressed")
        let row0 = await session.screenText(range: Self.row0)
        XCTAssertEqual(row0, "TAIL_OK", "tail text after BEL must still parse")
    }

    // MARK: - B5: Control event storm respects coalescer backpressure

    func testB5ControlEventStormRespectsCoalescerBackpressure() async {
        let demand = DemandLatch(); let pausedEntered = AsyncGate(); let releaseParser = SignalBox()
        defer { releaseParser.signal() }
        let overLimitExp = expectation(description: "coalescer must stop pulling control events before 100")
        overLimitExp.isInverted = true
        struct StormCounter: Sendable { var active = false; var count = 0; var tripped = false }
        let storm = OSAllocatedUnfairLock(initialState: StormCounter())

        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-b5"))],
            onDemand: {
                let tripped = storm.withLock { s -> Bool in
                    guard s.active else { return false }
                    s.count += 1; if s.count >= 100 && !s.tripped { s.tripped = true; return true }; return false
                }
                if tripped { overLimitExp.fulfill() }
                demand.signal()
            }
        )
        let pausePlugin = SignalHookPlugin { sig in
            if case .title("PAUSE") = sig { pausedEntered.open(); _ = releaseParser.wait(seconds: 5.0) }
        }
        let session = makeCore(transport: fake, plugins: [pausePlugin])
        session.start(); await demand.wait(count: 2); await session.waitUntilParserIdle()
        await fake.inject(.output(makeOutputSegment("\u{1b}]2;PAUSE\u{07}", kind: .live, at: 0)))
        await demand.wait(count: 3); await pausedEntered.wait()

        storm.withLock { $0.active = true }
        for i in 1...200 {
            await fake.inject(i % 2 == 0 ? .routeChanged(makeTestRoute(rttMs: i)) : .controlDenied(reason: "storm-\(i)", kind: .write))
        }
        await fulfillment(of: [overLimitExp], timeout: 0.3)

        releaseParser.signal(); await demand.wait(count: 203); await session.waitUntilParserIdle()
        XCTAssertEqual(session.state.inputNotice, .denied(reason: "storm-199"))
        if case .attached(let info) = session.state.link { XCTAssertEqual(info.route.rttMs, 200) }
        else { XCTFail("expected .attached after draining storm") }
        await session.detach()
    }

    // MARK: - B6: Unclosed DEC 2026 followed by exit/error commits final frame

    func testB6UnclosedDec2026FollowedByNormalExitAndErrorCommitsFinalFrame() async {
        let cases: [(String, String, Int32?, AirTTYConnError?, String)] = [
            ("\u{1b}[?2026hFINAL_OK", "FINAL_OK", 0, nil, "normal exit"),
            ("\u{1b}[?2026hFINAL_ERR", "FINAL_ERR", nil, AirTTYConnError(code: .timedOut, message: "lost"), "error exit")
        ]
        for (payload, text, exitCode, error, label) in cases {
            let fake = FakeTerminalPTYTransport(script: [
                .attached(makeTestAttachedInfo(sessionID: "sess-b6-\(label)")),
                .output(makeOutputSegment(payload, kind: .live, at: 0)), .ended(exitCode: exitCode, error: error)
            ])
            let session = makeCore(transport: fake)
            session.start()
            let ended = await waitUntil(session) { $0.state.link == .ended(exitCode: exitCode, error: error) }
            XCTAssertTrue(ended, "expected ended for \(label)")
            var frame = TerminalRenderFrame()
            XCTAssertTrue(session.renderSource.copyFrame(into: &frame), "\(label) must commit unclosed DEC 2026 frame")
            XCTAssertTrue(renderFrameLines(frame).contains(where: { $0.contains(text) }), "\(label) missing \(text)")
        }
    }

    // MARK: - B7: Local resize echo suppression & host-authoritative outputSize vs DECCOLM

    func testB7LocalResizeAfterLiveOutputDoesNotEchoCallbackOrDuplicateTransportResize() async {
        let callbacks = RecordedPlatformCallbacks()
        let h = await startSession(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-b7-1")), .controlChanged(Self.controllerState), .output(makeOutputSegment("hello\r\n", kind: .live, at: 0))],
            callbacks: callbacks.callbacks
        )
        h.session.resize(TerminalSize(cols: 100, rows: 30)); await h.session.waitUntilParserIdle(); await h.session.driver.writer.drain()
        XCTAssertTrue(callbacks.sizeChanges.isEmpty, "local resize must not echo sizeChanged callback")
        let sentResizes = await resizes(of: h.fake)
        XCTAssertEqual(sentResizes, [TerminalSize(cols: 100, rows: 30)], "local resize must send exactly one transport resize")
        await h.session.detach()
    }

    func testB7ReplayDECCOLM132ThenLocalResizeBackTo80IsNotSwallowed() async {
        let callbacks = RecordedPlatformCallbacks()
        let replaySeg = makeOutputSegment("\u{1b}[?3h", kind: .replay, at: 0)
        let h = await startSession(
            script: [
                .attached(makeTestAttachedInfo(sessionID: "sess-b7-2", replayFrom: 0, replayUntil: replaySeg.offsets.upperBound)),
                .controlChanged(Self.controllerState), .outputSize(cols: 80, rows: 24, atOffset: 0),
                .output(replaySeg), .replayEnded(at: replaySeg.offsets.upperBound)
            ],
            callbacks: callbacks.callbacks
        )
        var frame = TerminalRenderFrame(); XCTAssertTrue(h.session.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.cols, 80, "Hosted session disables unilateral DECCOLM 132 resize")
        XCTAssertTrue(callbacks.sizeChanges.isEmpty); let preResizes = await resizes(of: h.fake); XCTAssertTrue(preResizes.isEmpty)

        // Authoritative host outputSize updates the grid to 132x24; local resizes dispatch transport resizes without mutating remote grid.
        await h.fake.inject(.outputSize(cols: 132, rows: 24, atOffset: replaySeg.offsets.upperBound))
        await h.demand.wait(count: 7); await h.session.waitUntilParserIdle()
        var hostFrame = TerminalRenderFrame(); XCTAssertTrue(h.session.renderSource.copyFrame(into: &hostFrame))
        XCTAssertEqual(hostFrame.cols, 132); XCTAssertEqual(callbacks.sizeChanges, [TerminalSize(cols: 132, rows: 24)])
        h.session.resize(TerminalSize(cols: 100, rows: 30)); await h.session.driver.writer.drain()
        h.session.resize(TerminalSize(cols: 80, rows: 24)); await h.session.driver.writer.drain()
        var postFrame = TerminalRenderFrame(); XCTAssertTrue(h.session.renderSource.copyFrame(into: &postFrame))
        XCTAssertEqual(postFrame.cols, 132, "Local resize must not mutate remote grid before host outputSize")
        let postResizes = await resizes(of: h.fake)
        XCTAssertEqual(postResizes, [TerminalSize(cols: 100, rows: 30), TerminalSize(cols: 80, rows: 24)])
        await h.session.detach()
    }

    // MARK: - B8: Alternating control/input/title updates coalesce per frame without force-flush

    func testB8AlternatingControlInputTitleUpdatesCoalescePerFrameWithoutForceFlush() async {
        let scheduler = ManualTerminalSessionScheduler(); let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo(sessionID: "sess-b8")), .controlChanged(Self.controllerState)], onDemand: { demand.signal() })
        let session = makeCore(transport: fake, scheduler: scheduler, framePublishInterval: .milliseconds(16))
        session.start(); await demand.wait(count: 3)
        _ = await session.screenText(range: Self.row0); await scheduler.advance(by: .milliseconds(20))
        _ = await session.screenText(range: Self.row0); await hopMainActor()
        let baseline = session.statePublishCount
        let t1 = makeOutputSegment("\u{1b}]2;T1\u{07}", kind: .live, at: 0)
        let t2 = makeOutputSegment("\u{1b}]2;T2\u{07}", kind: .live, at: t1.offsets.upperBound)
        for ev: AirTTYTerminalEvent in [.output(t1), .input(.queued(totalBytes: 12)), .controlChanged(Self.controllerState), .output(t2), .controlDenied(reason: "obs", kind: .write)] { await fake.inject(ev) }
        await demand.wait(count: 8); _ = await session.screenText(range: Self.row0); await hopMainActor()
        XCTAssertEqual(session.statePublishCount, baseline, "updates must coalesce until the 16ms frame tick")
        await scheduler.advance(by: .milliseconds(20)); _ = await session.screenText(range: Self.row0); await hopMainActor()
        XCTAssertEqual(session.statePublishCount, baseline + 1); XCTAssertEqual(session.state.title, "T2")
        XCTAssertEqual(session.state.controlRole, .controller); XCTAssertEqual(session.state.inputNotice, .denied(reason: "obs"))
        await session.detach()
    }

    // MARK: - B9: Static AI busy and long-running OSC 133 C do not poll continuously

    func testB9StaticAIBusyAndLongRunningOSC133CDoNotPollContinuously() async {
        for (payload, label) in [("⠋ Thinking... (esc to interrupt)\r\n", "static AI busy"), ("\u{1b}]133;C\u{07}running...", "OSC 133 C")] {
            let scheduler = ManualTerminalSessionScheduler(); let recorder = CountingProbePlugin.Recorder()
            let h = await startSession(script: [.attached(makeTestAttachedInfo(sessionID: "sess-b9-\(label)")), .output(makeOutputSegment(payload, kind: .live, at: 0))], plugins: TerminalSessionPlugins.standard + [CountingProbePlugin(recorder: recorder, interval: .milliseconds(250))], scheduler: scheduler)
            for _ in 0..<60 { await advanceAndSettle(scheduler: scheduler, session: h.session, by: .milliseconds(250)) }
            XCTAssertEqual(h.session.state.activity, .runningCommand, "\(label) must remain runningCommand")
            XCTAssertLessThanOrEqual(recorder.probeTimestamps.count, 5, "\(label) polled \(recorder.probeTimestamps.count) times across 15s")
            await h.session.detach()
        }
    }

    // MARK: - Structural #1: Inter-slice parserQueue scheduling preempts multi-slice batch

    func testInterSliceParserQueueSchedulingPreemptsMultiSliceBatch() async {
        let queuedSignal = SignalBox(); let allParsed = AsyncGate(); let sessionBox = WeakSessionBox()
        defer { queuedSignal.signal() }
        let head = Array("SHORT\r\n".utf8), overwrite = Array("\u{1b}[1;1HOVERWRITTENBYSLICE3".utf8)
        let payload = Data(head + Array(repeating: UInt8(0x0D), count: 131_072 - head.count) + overwrite + Array(repeating: UInt8(0x0D), count: 262_144 - 131_072 - overwrite.count))
        let progress = OSAllocatedUnfairLock(initialState: (slices: 0, bytes: 0))
        let plugin = SignalHookPlugin { sig in
            guard case .outputBatch(let byteCount) = sig, byteCount > 0 else { return }
            let cur = progress.withLock { s -> (Int, Int) in s.slices += 1; s.bytes += byteCount; return (s.slices, s.bytes) }
            if cur.0 == 1 {
                DispatchQueue.main.async { MainActor.assumeIsolated { sessionBox.get()?.select(.word(row: 0, col: 0)) }; queuedSignal.signal() }
            }
            if cur.0 == 2 { _ = queuedSignal.wait(seconds: 5.0) }
            if cur.1 >= payload.count { allParsed.open() }
        }
        let seg = AirTTYTerminalOutput(bytes: payload, kind: .live, offsets: 0..<UInt64(payload.count), shellGeneration: 1)
        let fake = FakeTerminalPTYTransport(script: [.attached(makeTestAttachedInfo(sessionID: "sess-slice")), .output(seg)])
        let session = makeCore(transport: fake, plugins: [plugin])
        sessionBox.set(session); session.start(); await allParsed.wait(); await session.waitUntilParserIdle()

        let finalRow0 = await session.screenText(range: Self.row0)
        XCTAssertEqual(finalRow0, "OVERWRITTENBYSLICE3")
        XCTAssertEqual(
            session.stateGuard.selectionSnapshot(), TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 0, endCol: 5),
            "queued parserQueue work must preempt between slices before slice 3 overwrites row 0"
        )
        await session.detach()
    }
}
#endif
