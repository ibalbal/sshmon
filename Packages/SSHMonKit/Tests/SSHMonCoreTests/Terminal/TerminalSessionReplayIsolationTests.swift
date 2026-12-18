#if DEBUG
import Foundation
import SwiftTerm
import XCTest
@testable import SSHMonCore

/// Verifies strict side-effect isolation during `.replay` and `.synthetic` output segments
/// (including delayed `probeTick` / hysteresis expiry after `.replayEnded` and `.replay` ending
/// directly via `.ended`), while ensuring protocol control/route/input events are NEVER suppressed.
@MainActor
final class TerminalSessionReplayIsolationTests: XCTestCase {
    private static let fullSideEffectPayload: String =
        "\u{1b}[c"                                           // DA query -> .send
        + "\u{1b}[6n"                                        // DSR cursor query -> .send
        + "\u{1b}]52;c;aGVsbG8=\u{07}"                       // OSC 52 -> clipboardCopy("hello")
        + "\u{1b}]9;alert\u{07}"                             // OSC 9 -> notification("", "alert")
        + "\u{1b}]777;notify;Build;Done\u{07}"               // OSC 777 -> notification("Build", "Done")
        + "\u{07}"                                           // BEL -> bellCount
        + "You've hit your limit · resets 4pm\r\n"           // QuotaHint match
        + "Would you like to run the following command?\r\n" // ApprovalHint match
        + "$ swift test\r\n"
        + "› 1. Yes, proceed (y)\r\n"
        + "  2. No (esc)\r\n"
        + "Press enter to confirm or esc to cancel"

    private func assertZeroSideEffects(
        session: TerminalSessionCore,
        callbacks: RecordedPlatformCallbacks,
        fake: FakeTerminalPTYTransport,
        context: String
    ) async {
        let writeCalls = await fake.calls.filter { call in
            if case .write = call { return true }
            if case .writeImmediately = call { return true }
            return false
        }
        XCTAssertTrue(writeCalls.isEmpty, "\(context): expected 0 transport write-backs, got \(writeCalls)")
        XCTAssertTrue(callbacks.clipboardCopies.isEmpty, "\(context): expected 0 clipboard copies")
        XCTAssertTrue(callbacks.notifications.isEmpty, "\(context): expected 0 notifications")
        XCTAssertEqual(session.state.bellCount, 0, "\(context): expected bellCount == 0")
        XCTAssertNil(session.state.approvalHint, "\(context): expected approvalHint == nil")
        XCTAssertNil(session.state.quotaHint, "\(context): expected quotaHint == nil")
    }

    func testReplaySyntheticDelayedProbesProduceZeroSideEffectsThenLiveFiresAllOnce() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let callbacks = RecordedPlatformCallbacks()
        let liveRepliesDone = expectation(description: "live DA and DSR writeImmediately replies fired")
        liveRepliesDone.expectedFulfillmentCount = 2

        let replaySeg = makeOutputSegment(Self.fullSideEffectPayload, kind: .replay, at: 0, shellGeneration: 1)
        let replayEnd = replaySeg.offsets.upperBound
        let gapResume = replayEnd + 200
        let attached = makeTestAttachedInfo(
            sessionID: "sess-iso", replayFrom: 0, replayUntil: gapResume, shellGeneration: 1
        )

        let fake = FakeTerminalPTYTransport(
            script: [.attached(attached), .output(replaySeg)],
            onDemand: { demand.signal() }
        )
        let spy = TransportSpy(fake: fake) { call in
            if case .writeImmediately = call { liveRepliesDone.fulfill() }
        }
        let session = TerminalSessionCore(
            transport: spy,
            appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            initialSize: TerminalSize(cols: 80, rows: 24),
            platformCallbacks: callbacks.callbacks,
            scheduler: scheduler
        )

        session.start()
        var expectedDemand = 3
        await demand.wait(count: expectedDemand)
        await session.waitUntilParserIdle()
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(300))

        // 1. Replay rendered text on screen, yet ALL 6 side effects remain 0.
        let screenAfterReplay = await session.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 10, endCol: 80))
        XCTAssertTrue(screenAfterReplay.contains("Would you like to run the following command?"))
        await assertZeroSideEffects(session: session, callbacks: callbacks, fake: fake, context: "during .replay")

        // Revised Addendum 1: replay MUST NOT suppress controlChanged, controlDenied, routeChanged, or input events!
        let ctrl = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "l1")
        let updatedRoute = makeTestRoute(kind: .lan, rttMs: 2)
        for event: AirTTYTerminalEvent in [
            .controlChanged(ctrl),
            .controlDenied(reason: "busy", kind: .write),
            .routeChanged(updatedRoute),
            .input(.queued(totalBytes: 16))
        ] {
            expectedDemand += 1
            await fake.inject(event)
            await demand.wait(count: expectedDemand)
            await session.waitUntilParserIdle()
        }
        XCTAssertEqual(session.state.controlRole, .controller)
        XCTAssertEqual(session.state.controlState, ctrl)
        XCTAssertEqual(session.state.inputNotice, .denied(reason: "busy"))
        XCTAssertEqual(session.state.pendingInputBytes, 16)
        if case .attached(let currentInfo) = session.state.link {
            XCTAssertEqual(currentInfo.route, updatedRoute)
        } else {
            XCTFail("Expected .attached link with updated route during replay")
        }

        // 2. streamGap + .synthetic segment: ALL 6 side effects remain 0.
        expectedDemand += 2
        await fake.inject(.streamGap(resumeAt: gapResume))
        await fake.inject(.output(makeSyntheticSegment("\u{1b}[2J\u{1b}[H" + Self.fullSideEffectPayload, at: gapResume, shellGeneration: 1)))
        await demand.wait(count: expectedDemand)
        await session.waitUntilParserIdle()
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(300))
        await assertZeroSideEffects(session: session, callbacks: callbacks, fake: fake, context: "during .synthetic")

        // 3. After .replayEnded, advance well past 250ms, 1.2s, and 3.5s (delayed probeTick & hysteresis expiry):
        //    ALL 6 side effects MUST STILL remain 0!
        expectedDemand += 1
        await fake.inject(.replayEnded(at: gapResume))
        await demand.wait(count: expectedDemand)
        await session.waitUntilParserIdle()
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(300))
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(1_500))
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(4_000))
        await assertZeroSideEffects(session: session, callbacks: callbacks, fake: fake, context: "post-replayEnded delayed probes")

        // 4. Observe the old hints disappear. A subsequent live appearance must trigger once.
        let clear = makeOutputSegment("\u{1b}[2J\u{1b}[H", at: gapResume)
        expectedDemand += 1
        await fake.inject(.output(clear))
        await demand.wait(count: expectedDemand)
        await session.waitUntilParserIdle()
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(250))
        await assertZeroSideEffects(session: session, callbacks: callbacks, fake: fake, context: "live clear")

        let liveSeg = makeOutputSegment(Self.fullSideEffectPayload, at: clear.offsets.upperBound)
        expectedDemand += 1
        await fake.inject(.output(liveSeg))
        await demand.wait(count: expectedDemand)
        await session.waitUntilParserIdle()
        await fulfillment(of: [liveRepliesDone], timeout: 5.0)
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(350))

        let replies: [(String, String)] = await fake.calls.compactMap {
            guard case .writeImmediately(let data, let sid, _) = $0 else { return nil }
            return (String(decoding: data, as: UTF8.self), sid)
        }
        XCTAssertEqual(replies.count, 2)
        XCTAssertEqual(replies[0].1, "sess-iso")
        XCTAssertTrue(replies[0].0.hasPrefix("\u{1b}[?") && replies[0].0.hasSuffix("c"))
        XCTAssertEqual(replies[1].1, "sess-iso")
        XCTAssertTrue(replies[1].0.hasPrefix("\u{1b}[") && replies[1].0.hasSuffix("R"))

        XCTAssertEqual(callbacks.clipboardCopies, [Data("hello".utf8)])
        XCTAssertEqual(callbacks.notifications, [
            RecordedNotification(title: "", body: "alert"),
            RecordedNotification(title: "Build", body: "Done")
        ])
        XCTAssertEqual(session.state.bellCount, 1)
        XCTAssertEqual(session.state.approvalHint?.summary, "Would you like to run the following command?")
        XCTAssertEqual(session.state.quotaHint?.text, "You've hit your limit · resets 4pm")

        await session.detach()
    }

    func testReplayTerminatedDirectlyByEndedWithoutReplayEndedProducesZeroSideEffects() async {
        let scheduler = ManualTerminalSessionScheduler()
        let callbacks = RecordedPlatformCallbacks()
        let replaySeg = makeOutputSegment(Self.fullSideEffectPayload, kind: .replay, at: 0, shellGeneration: 1)
        let fake = FakeTerminalPTYTransport(script: [
            .attached(makeTestAttachedInfo(sessionID: "sess-direct-end", replayFrom: 0, replayUntil: replaySeg.offsets.upperBound + 50)),
            .output(replaySeg),
            .ended(exitCode: 0, error: nil)
        ])
        let session = TerminalSessionCore(
            transport: fake,
            appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            initialSize: TerminalSize(cols: 80, rows: 24),
            platformCallbacks: callbacks.callbacks,
            scheduler: scheduler
        )

        session.start()
        let reachedEnded = await waitUntil(session) { $0.state.link == .ended(exitCode: 0, error: nil) }
        XCTAssertTrue(reachedEnded)

        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(4_000))
        let screen = await session.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 10, endCol: 80))
        XCTAssertTrue(screen.contains("Would you like to run the following command?"))
        await assertZeroSideEffects(session: session, callbacks: callbacks, fake: fake, context: "replay ended directly")
    }

    func testArmedLiveProbeTimerIsCancelledWhenSyntheticRecoveryArrives() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let callbacks = RecordedPlatformCallbacks()
        let liveIntro = makeOutputSegment("plain live line\r\n", kind: .live, at: 0, shellGeneration: 1)
        let (fake, session): (FakeTerminalPTYTransport, TerminalSessionCore) = {
            let f = FakeTerminalPTYTransport(
                script: [.attached(makeTestAttachedInfo(sessionID: "sess-cancel-probe")), .output(liveIntro)],
                onDemand: { demand.signal() }
            )
            let s = TerminalSessionCore(
                transport: f,
                appearance: makeIsolatedAppearance(),
                checkpoints: makeIsolatedCheckpointStore().store,
                checkpointing: nil,
                hostingResolver: TestHostingResolver(.localDaemon),
                opening: .new,
                initialSize: TerminalSize(cols: 80, rows: 24),
                platformCallbacks: callbacks.callbacks,
                scheduler: scheduler
            )
            return (f, s)
        }()

        session.start()
        await demand.wait(count: 3)
        await session.waitUntilParserIdle()

        // Second live burst 50ms later guarantees a throttled trailing probe timer is armed.
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(50))
        let liveSecond = makeOutputSegment("second live burst\r\n", kind: .live, at: liveIntro.offsets.upperBound, shellGeneration: 1)
        await fake.inject(.output(liveSecond))
        await demand.wait(count: 4)
        await session.waitUntilParserIdle()

        // Before the armed 250ms live probe timer fires, a streamGap + synthetic recovery arrives
        let resumeAt = liveSecond.offsets.upperBound + 500
        await fake.inject(.streamGap(resumeAt: resumeAt))
        await fake.inject(.output(makeSyntheticSegment("\u{1b}[2J\u{1b}[H" + Self.fullSideEffectPayload, at: resumeAt)))
        await demand.wait(count: 6)
        await session.waitUntilParserIdle()
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(4_000))

        await assertZeroSideEffects(session: session, callbacks: callbacks, fake: fake, context: "armed timer cancelled by synthetic")
        await session.detach()
    }
}
#endif
