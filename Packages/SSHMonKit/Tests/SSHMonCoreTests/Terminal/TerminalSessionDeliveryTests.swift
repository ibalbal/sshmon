#if DEBUG
import Foundation
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalSessionDeliveryTests: XCTestCase {
    private let size = TerminalSize(cols: 80, rows: 24)

    func testDeliveredEndClosesWritesButOrderedBarrierPreservesPriorLiveEffects() async {
        let callbacks = RecordedPlatformCallbacks()
        let payload = "\u{7}\u{1b}]9;before\u{7}\u{1b}]52;c;aGVsbG8=\u{7}\u{1b}[c"
        let transport = FakeTerminalPTYTransport(script: [
            .attached(makeTestAttachedInfo()), .output(makeOutputSegment(payload, at: 0)),
            .ended(exitCode: 0, error: nil)
        ])
        let driver = TerminalSessionParserDriver(
            id: UUID(), stateGuard: TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24)),
            transport: transport, plugins: [], initialSize: size, platformCallbacks: callbacks.callbacks,
            scheduler: ManualTerminalSessionScheduler(), framePublishInterval: .milliseconds(16),
            checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon), restorationMode: .automatic,
            dateProvider: { Date() }, serializeStateOverride: nil
        )
        let coalescer = TerminalOutputCoalescer(deliveryQueue: driver.parserQueue)
        coalescer.setAsyncSegmentBatchHandler { segments, done in
            driver.handleSegmentBatchAsync(segments, completion: done)
        }
        driver.parserQueue.suspend()
        await TerminalSessionTransportWriter.runEventReader(
            transport: transport, openingIntent: .new, coalescer: coalescer, driver: driver, permit: AirTTYTerminalStartPermit.standalone(.new)!
        )
        XCTAssertTrue(driver.inputGate.isInputClosed)
        XCTAssertTrue(driver.inputGate.canEmitLiveSideEffect)
        driver.parserQueue.resume()
        await driver.drainIdle(coalescer: coalescer)
        XCTAssertFalse(driver.inputGate.canEmitLiveSideEffect)
        XCTAssertEqual(driver.parserQueue.sync { driver.state.bellCount }, 1)
        XCTAssertEqual(callbacks.notifications.map(\.body), ["before"])
        XCTAssertEqual(callbacks.clipboardCopies, [Data("hello".utf8)])
        let calls = await transport.calls
        XCTAssertEqual(calls, [.start(.new)])
    }

    func testProtocolFailureHoldsEndAndPublicDetachUntilReleaseFinishes() async {
        let entered = TestAsyncGate(), release = TestAsyncGate(), finished = TestAsyncGate()
        let fake = FakeTerminalPTYTransport(script: [
            .attached(makeTestAttachedInfo()), .output(makeOutputSegment("gap", at: 9))
        ], onDetach: { _ in
            await release.wait { entered.signal() }
            finished.signal()
        })
        let session = TerminalSessionCore(
            transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon), initialSize: size,
            scheduler: ManualTerminalSessionScheduler()
        )
        session.start()
        await entered.wait()
        // Fence the parser and any already submitted main-queue snapshot without draining the writer.
        _ = await session.screenText(range: .init(startRow: 0, startCol: 0, endRow: 0, endCol: 1))
        await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        if case .ended = session.state.link { XCTFail("published terminal state before transport release") }
        let started = TestAsyncGate()
        var returned = false
        let join = Task { @MainActor in
            started.signal()
            await session.detach()
            returned = true
        }
        await started.wait()
        XCTAssertFalse(returned, "public detach returned while protocol release was suspended")
        release.signal()
        await join.value
        await finished.wait()
        guard case .ended(nil, .some) = session.state.link else { return XCTFail("missing protocol error") }
        let calls = await fake.calls
        XCTAssertEqual(calls.filter { $0 == .detach }.count, 1)
    }

    func testFinalFrameIncludesDiscardBeforeWriterWakeupReturns() async {
        let driver = TerminalSessionParserDriver(
            id: UUID(), stateGuard: TerminalStateGuard(), transport: FakeTerminalPTYTransport(),
            plugins: [], initialSize: size, platformCallbacks: .init(),
            scheduler: ManualTerminalSessionScheduler(), framePublishInterval: .milliseconds(16),
            checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon), restorationMode: .automatic,
            dateProvider: { Date() }, serializeStateOverride: nil
        )
        let entered = TestAsyncGate()
        let release = DispatchSemaphore(value: 0)
        driver.writer.writes.onNoticesPending { [weak driver] in
            entered.signal()
            XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
            driver?.parserQueue.async { [weak driver] in driver?.drainInputNotices() }
        }
        XCTAssertNotNil(driver.writer.writes.reserve(.paste("abc"), source: .unbound))
        // The first attachment invalidates the unbound reservation and triggers cleanup.
        let cleanup = Task.detached {
            driver.inputGate.observeDeliveredEvent(.attached(makeTestAttachedInfo()))
        }
        await entered.wait()
        driver.parserQueue.sync {
            driver.handleBarrierEvent(.ended(exitCode: 0, error: nil))
            XCTAssertEqual(driver.state.inputNotice, .discarded(bytes: 3))
            XCTAssertEqual(driver.inputNoticeGen, 1)
        }
        release.signal()
        await cleanup.value
        driver.shutdownOnDeinit()
    }

    func testFeedbackFloodCoalescesBeforeMainDeliveryAndAcrossUnconsumedFrames() async {
        let clock = ManualTerminalSessionScheduler(), demand = DemandLatch()
        var events: [AirTTYTerminalEvent] = [
            .input(.discarded(bytes: 7)), .input(.queueFull(rejectedBytes: 3)),
            .input(.queueFull(rejectedBytes: 5))
        ]
        for i in 0..<80 { events.append(.controlDenied(reason: "reason-\(i)", kind: .write)) }
        let fake = FakeTerminalPTYTransport(script: events, onDemand: { demand.signal() })
        let session = TerminalSessionCore(
            transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon), initialSize: size, scheduler: clock
        )
        session.start()
        await demand.wait(count: events.count + 1)
        await session.waitUntilParserProcessed()
        XCTAssertEqual(session.feedbackSequence, 0, "no per-event main delivery")
        await clock.advance(by: .milliseconds(16))
        await session.waitUntilParserProcessed()
        XCTAssertEqual(session.feedbackSequence, UInt64(events.count))
        XCTAssertEqual(session.recentFeedbackEvents.map(\.count), [1, 2, 80])
        XCTAssertTrue(session.recentFeedbackEvents.contains { $0.kind == .inputNotice(.discarded(bytes: 7)) })
        XCTAssertTrue(session.recentFeedbackEvents.contains { $0.kind == .inputNotice(.queueFull(bytes: 8)) })
        XCTAssertEqual(session.recentFeedbackEvents.last?.kind, .inputNotice(.denied(reason: "reason-79")))
        let firstFrame = session.feedbackSequence
        await fake.inject(.input(.discarded(bytes: 11)))
        await demand.wait(count: events.count + 2)
        await session.waitUntilParserProcessed()
        await clock.advance(by: .milliseconds(16))
        await session.waitUntilParserProcessed()
        session.consumeFeedbackEvents(through: firstFrame)
        XCTAssertEqual(session.recentFeedbackEvents.map(\.kind), [.inputNotice(.discarded(bytes: 18))])
        XCTAssertEqual(session.recentFeedbackEvents.first?.count, 2)
        await session.detach()
    }

    func testCloseDenialWaitsForFeedbackFrameAndKeepsSeparateVerdict() async {
        let clock = ManualTerminalSessionScheduler(), demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() }, closeVerdicts: [[
            .controlDenied(reason: "close", kind: .close), .controlDenied(reason: "write", kind: .write)
        ]])
        let session = TerminalSessionCore(
            transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon), initialSize: size, scheduler: clock
        )
        session.start()
        await demand.wait(count: 1)
        let close = Task { await session.closeInternal() }
        await demand.wait(count: 3)
        await session.waitUntilParserProcessed()
        XCTAssertNil(session.state.inputNotice)
        XCTAssertNil(session.lastCloseOutcome)
        XCTAssertTrue(session.recentFeedbackEvents.isEmpty)
        await clock.advance(by: .milliseconds(16))
        await session.waitUntilParserProcessed()
        let outcome = await close.value
        XCTAssertEqual(outcome, .denied(reason: "close"))
        XCTAssertEqual(session.lastCloseOutcome, outcome)
        XCTAssertEqual(session.state.inputNotice, .denied(reason: "write"))
        XCTAssertTrue(session.recentFeedbackEvents.contains { $0.kind == .closeOutcome(outcome) })
        XCTAssertEqual(session.recentFeedbackEvents.count, 2)
        await session.detach()
    }
}
#endif
