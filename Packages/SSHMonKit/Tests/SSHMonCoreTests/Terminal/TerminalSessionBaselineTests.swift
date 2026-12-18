#if DEBUG
import Foundation
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalSessionBaselineTests: XCTestCase {
    @MainActor
    private final class Fixture {
        let callbacks = RecordedPlatformCallbacks()
        let recorder = CountingProbePlugin.Recorder()
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let fake: FakeTerminalPTYTransport
        let session: TerminalSessionCore
        var offset: UInt64
        var requested = 4

        init(_ text: String, synthetic: Bool = false) async {
            let replay = makeOutputSegment(text, kind: .replay, at: 0)
            offset = synthetic ? 0 : replay.offsets.upperBound
            let script: [AirTTYTerminalEvent] = [
                .attached(makeTestAttachedInfo(replayUntil: offset)),
                .output(synthetic ? makeSyntheticSegment(text, at: 0) : replay),
                .replayEnded(at: offset)
            ]
            fake = FakeTerminalPTYTransport(script: script, onDemand: { [demand] in demand.signal() })
            session = TerminalSessionCore(
                transport: fake, appearance: makeIsolatedAppearance(),
                checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
                hostingResolver: TestHostingResolver(.localDaemon), opening: .new,
                plugins: TerminalSessionPlugins.standard + [CountingProbePlugin(recorder: recorder)],
                initialSize: TerminalSize(cols: 80, rows: 24), platformCallbacks: callbacks.callbacks,
                scheduler: scheduler
            )
            session.start()
            await demand.wait(count: requested)
            await session.waitUntilParserIdle()
        }

        func live(_ text: String) async {
            let segment = makeOutputSegment(text, at: offset)
            offset = segment.offsets.upperBound
            requested += 1
            await fake.inject(.output(segment))
            await demand.wait(count: requested)
            await session.waitUntilParserIdle()
            await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(250))
        }
    }

    func testSameRowEditsAndRedrawKeepBaselineUntilHintDisappears() async {
        let quota = "You've hit your limit"
        let f = await Fixture(quota)
        await f.live("\u{1b}[1;70HX")
        XCTAssertNil(f.session.state.quotaHint)
        await f.live("\u{1b}[2J\u{1b}[HYOU'VE HIT YOUR LIMIT")
        XCTAssertNil(f.session.state.quotaHint)
        await f.live("\u{1b}[2J\u{1b}[H")
        XCTAssertNil(f.session.state.quotaHint)
        await f.live(quota)
        XCTAssertEqual(f.session.state.quotaHint?.text, quota)
        await f.session.detach()
    }

    func testReplayYesAndLiveNoCompleteApprovalOnce() async {
        let f = await Fixture("1. Yes")
        XCTAssertNil(f.session.state.approvalHint)
        await f.live("\r\n2. No")
        XCTAssertEqual(f.session.state.approvalHint?.summary, "AI 工具执行待拍板")
        XCTAssertEqual(f.session.state.activity, .waitingApproval)
        await f.live("\u{1b}[2;70HX")
        XCTAssertEqual(f.session.state.approvalHint?.summary, "AI 工具执行待拍板")
        XCTAssertTrue(f.callbacks.notifications.isEmpty)
        XCTAssertEqual(f.session.state.bellCount, 0)
        await f.session.detach()
    }

    func testSyntheticApprovalActivityAndConfirmedSettleTickDoNotNotify() async {
        let f = await Fixture("quota exceeded\r\nPermission required", synthetic: true)
        await f.live("\u{1b}[1;70HX")
        XCTAssertEqual(f.session.state.activity, .waitingApproval)
        XCTAssertNil(f.session.state.approvalHint)
        XCTAssertNil(f.session.state.quotaHint)
        await f.live("\u{1b}[2;1H\u{1b}[2K")
        XCTAssertEqual(f.recorder.probeTimestamps.count, 2)
        XCTAssertEqual(f.session.state.activity, .waitingApproval)
        XCTAssertGreaterThan(f.scheduler.pendingTimerCount, 0)
        await advanceAndSettle(scheduler: f.scheduler, session: f.session, by: .milliseconds(1_200))
        XCTAssertEqual(f.recorder.probeTimestamps.count, 3, "the hysteresis probe actually ran")
        XCTAssertNotEqual(f.session.state.activity, .waitingApproval)
        XCTAssertNil(f.session.state.quotaHint)
        XCTAssertNil(f.session.state.approvalHint)
        XCTAssertTrue(f.callbacks.notifications.isEmpty)
        XCTAssertEqual(f.session.state.bellCount, 0)
        await f.session.detach()
    }

    func testClearingRightColumnDoesNotRetriggerLeftQuota() async {
        let f = await Fixture("quota exceeded    usage remaining 3%")
        await f.live("\u{1b}[1;19H\u{1b}[K")
        XCTAssertNil(f.session.state.quotaHint)
        await f.session.detach()
    }

    func testClearingFirstApprovalDoesNotRetriggerSecond() async {
        let f = await Fixture("Permission required\r\nApprove command")
        await f.live("\u{1b}[1;1H\u{1b}[2K")
        XCTAssertNil(f.session.state.approvalHint)
        await f.live("\u{1b}[2;1H\u{1b}[2KApprove tool")
        XCTAssertEqual(f.session.state.approvalHint?.summary, "Approve tool")
        await f.session.detach()
    }

    func testApprovalFingerprintIncludesTextBeyondSummaryLimit() async {
        let prefix = "Approve command " + String(repeating: "x", count: 38)
        let f = await Fixture(prefix + " A")
        await f.live("\u{1b}[1;56HB")
        XCTAssertEqual(f.session.state.approvalHint?.summary, String(prefix.prefix(48)))
        await f.session.detach()
    }

    func testAllVisibleQuotaFingerprintsTrackedEvenWhenNewerLineHidesOlderHint() async {
        let f = await Fixture("usage remaining 3%\r\nquota exceeded")
        await f.live("\u{1b}[1;70HX\u{1b}[2;1H\u{1b}[2K")
        XCTAssertNil(f.session.state.quotaHint)
        await f.live("\u{1b}[1;17H5%")
        XCTAssertEqual(f.session.state.quotaHint?.text.prefix(18), "usage remaining 5%")
        await f.session.detach()
    }
}
#endif
