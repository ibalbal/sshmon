#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalSessionCoreTests: XCTestCase {
    private func makeSession(
        script: [AirTTYTerminalEvent] = [],
        plugins: [any TerminalSessionPlugin] = TerminalSessionPlugins.standard,
        size: TerminalSize = TerminalSize(cols: 80, rows: 24),
        scrollbackLines: Int = 10_000,
        callbacks: RecordedPlatformCallbacks = RecordedPlatformCallbacks(),
        scheduler: any TerminalSessionScheduling,
        framePublishInterval: Duration = .milliseconds(16),
        onDemand: (@Sendable () -> Void)? = nil,
        onCall: (@Sendable (FakeTerminalPTYTransport.Call) -> Void)? = nil
    ) -> (TerminalSessionCore, FakeTerminalPTYTransport) {
        let fake = FakeTerminalPTYTransport(script: script, onDemand: onDemand)
        let transport: any TerminalPTYTransport = onCall == nil ? fake : TransportSpy(fake: fake, onCall: onCall)
        let session = TerminalSessionCore(
            transport: transport,
            appearance: makeIsolatedAppearance(scrollbackLines: scrollbackLines),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            plugins: plugins,
            initialSize: size,
            platformCallbacks: callbacks.callbacks,
            scheduler: scheduler,
            framePublishInterval: framePublishInterval
        )
        return (session, fake)
    }

    func testOutputRendersOnScreenAndAdvancesMetrics() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let payload = "Hello AirTTY\r\nSecond line"
        let seg = makeOutputSegment(payload, kind: .live, at: 0, shellGeneration: 1)
        let (session, _) = makeSession(
            script: [.attached(makeTestAttachedInfo()), .output(seg)],
            scheduler: scheduler,
            onDemand: { demand.signal() }
        )

        session.start()
        await demand.wait(count: 3)
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(20))

        var frame = TerminalRenderFrame()
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        let rendered = renderFrameLines(frame)
        XCTAssertEqual(rendered.first, "Hello AirTTY")
        XCTAssertEqual(rendered.dropFirst().first, "Second line")

        let extracted = await session.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 1, endCol: 80))
        XCTAssertEqual(extracted, "Hello AirTTY\nSecond line")
        XCTAssertEqual(session.metrics.parsedOffset, UInt64(seg.bytes.count))
        XCTAssertEqual(session.metrics.totalParsedBytes, UInt64(seg.bytes.count))
        XCTAssertEqual(session.metrics.writableShellGeneration, 1)
        XCTAssertEqual(session.metrics.parsedShellGeneration, 1)
        XCTAssertEqual(session.state.controlRole, .observer)
        XCTAssertNil(session.state.controlState)

        await session.detach()
    }

    func testStandardPluginsOSC133AndAlternateScreen() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let (session, fake) = makeSession(
            script: [.attached(makeTestAttachedInfo()), .controlChanged(.init(role: .controller, writeMode: "exclusive"))],
            scheduler: scheduler,
            onDemand: { demand.signal() }
        )

        session.start()
        await demand.wait(count: 3)
        await session.waitUntilParserIdle()
        XCTAssertEqual(session.state.activity, .idlePrompt)

        var offset: UInt64 = 0
        var demandCount = 3
        func feedLive(_ text: String) async {
            let seg = makeOutputSegment(text, kind: .live, at: offset, shellGeneration: 1)
            offset = seg.offsets.upperBound
            demandCount += 1
            await fake.inject(.output(seg))
            await demand.wait(count: demandCount)
            await session.waitUntilParserIdle()
        }

        // Working Directory (OSC 7) then Title (OSC 2): OSC 7 resets command title on shell return, so OSC 7 precedes OSC 2.
        await feedLive("\u{1b}]7;file://mac/srv/airtty\u{07}\u{1b}]2;cargo test\u{07}")
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(20))
        XCTAssertEqual(session.state.title, "cargo test")
        XCTAssertEqual(session.state.workingDirectory, "/srv/airtty")

        // OSC 133 semantic marks A/B/C/D
        await feedLive("\u{1b}]133;A\u{07}u@h$ \u{1b}]133;B\u{07}make\r\n\u{1b}]133;C\u{07}building\r\n")
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(20))
        XCTAssertEqual(session.state.activity, .runningCommand)
        await feedLive("\u{1b}]133;D;0\u{07}")
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(20))
        XCTAssertEqual(session.state.activity, .idlePrompt)

        // Interactive CLI -> approval + quota -> busy -> hysteresis dwell -> interactiveIdle
        await feedLive("\u{1b}[2J\u{1b}[Hdeploy@host:~/repo$ codex")
        session.send(.text("\r"))
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(20))
        XCTAssertEqual(session.state.activity, .interactiveIdle)

        await feedLive(
            "\u{1b}[2J\u{1b}[H\u{1b}[>1u"
            + "You've hit your limit · resets 4pm\r\n"
            + "Would you like to run the following command?\r\n"
            + "$ swift test\r\n"
            + "› 1. Yes, proceed (y)\r\n"
            + "  2. No (esc)\r\n"
            + "Press enter to confirm or esc to cancel"
        )
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(300))
        XCTAssertEqual(session.state.activity, .waitingApproval)
        XCTAssertEqual(session.state.approvalHint?.summary, "Would you like to run the following command?")
        XCTAssertEqual(session.state.quotaHint?.text, "You've hit your limit · resets 4pm")

        await feedLive("\u{1b}[2J\u{1b}[H• Working (2s • esc to interrupt)\r\n› \r\n  ? for shortcuts")
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(300))
        XCTAssertEqual(session.state.activity, .runningCommand)
        XCTAssertNil(session.state.approvalHint)
        XCTAssertNil(session.state.quotaHint)

        await feedLive("\u{1b}[2J\u{1b}[H• Fixed 3 tests (2s)\r\n› \r\n  ? for shortcuts                     95% context left")
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(300))
        XCTAssertEqual(session.state.activity, .runningCommand)
        // Hysteresis dwell (1200ms) settles without additional output!
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(1_400))
        XCTAssertEqual(session.state.activity, .interactiveIdle)

        // Alternate screen enter/exit updates plugins & renderSource
        await feedLive("\u{1b}[<u\u{1b}[?1049hAltScreenBody")
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(20))
        var frame = TerminalRenderFrame()
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        XCTAssertTrue(frame.modes.altScreen)
        XCTAssertEqual(session.state.activity, .interactiveTUI)

        await feedLive("\u{1b}[?1049l")
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(20))
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        XCTAssertFalse(frame.modes.altScreen)
        XCTAssertEqual(session.state.activity, .idlePrompt)

        await session.detach()
    }

    func testUnifiedProbeThrottleAtMostFourHzWithTrailingTailProbe() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let recorder = CountingProbePlugin.Recorder()
        let (session, fake) = makeSession(
            script: [.attached(makeTestAttachedInfo())],
            plugins: [CountingProbePlugin(recorder: recorder, interval: .milliseconds(100))],
            scheduler: scheduler,
            onDemand: { demand.signal() }
        )

        session.start()
        await demand.wait(count: 2)
        await session.waitUntilParserIdle()

        var offset: UInt64 = 0
        var demandCount = 2
        for index in 0..<6 {
            let seg = makeOutputSegment("burst-\(index)\r\n", kind: .live, at: offset)
            offset = seg.offsets.upperBound
            demandCount += 1
            await fake.inject(.output(seg))
            await demand.wait(count: demandCount)
            await session.waitUntilParserIdle()
            await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(60))
        }

        // Advance past trailing tail probe window after output stops.
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(350))
        let countAfterTail = recorder.probeTimestamps.count
        XCTAssertGreaterThanOrEqual(countAfterTail, 2)

        // Verify unified throttle strictly respects <= 4 Hz (>= 250 ms between ticks).
        let ticks = recorder.probeTimestamps
        for idx in 1..<ticks.count {
            XCTAssertGreaterThanOrEqual(ticks[idx] - ticks[idx - 1], .milliseconds(250))
        }

        // Verify zero polling once quiet.
        await advanceAndSettle(scheduler: scheduler, session: session, by: .seconds(5))
        XCTAssertEqual(recorder.probeTimestamps.count, countAfterTail)

        await session.detach()
    }

    func testDEC2026SynchronizedOutputManualSchedulerAndRealTimer() async {
        // 1. Deterministic manual scheduler
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let syncSeg = makeOutputSegment("\u{1b}[?2026hSyncManualPayload", kind: .live, at: 0)
        let (manualSession, _) = makeSession(
            script: [.attached(makeTestAttachedInfo()), .output(syncSeg)],
            scheduler: scheduler,
            onDemand: { demand.signal() }
        )
        manualSession.start()
        await demand.wait(count: 3)
        await manualSession.waitUntilParserIdle()

        var manualFrame = TerminalRenderFrame()
        XCTAssertFalse(manualSession.renderSource.copyFrame(into: &manualFrame))
        await advanceAndSettle(scheduler: scheduler, session: manualSession, by: .milliseconds(50))
        XCTAssertFalse(manualSession.renderSource.copyFrame(into: &manualFrame))

        let deadline = manualSession.stateGuard.synchronizedOutputDeadline ?? (scheduler.now + .milliseconds(200))
        await scheduler.advance(to: deadline + .milliseconds(10))
        await manualSession.waitUntilParserIdle()

        XCTAssertTrue(manualSession.renderSource.copyFrame(into: &manualFrame))
        XCTAssertTrue(renderFrameLines(manualFrame).contains(where: { $0.contains("SyncManualPayload") }))
        await manualSession.detach()

        // 2. Real SystemTerminalSessionScheduler timer expectation (event-driven invalidation)
        let realDemand = DemandLatch()
        let realSeg = makeOutputSegment("\u{1b}[?2026hRealTimerSyncPayload", kind: .live, at: 0)
        let realFake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "real-sync")), .output(realSeg)],
            onDemand: { realDemand.signal() }
        )
        let realSession = TerminalSessionCore(
            transport: realFake,
            appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            initialSize: TerminalSize(cols: 80, rows: 24)
        )
        realSession.start()
        await realDemand.wait(count: 3)
        await realSession.waitUntilParserIdle()

        var realFrame = TerminalRenderFrame()
        XCTAssertFalse(realSession.renderSource.copyFrame(into: &realFrame))

        let expired = expectation(description: "DEC 2026 real 150ms timer expires")
        let invalidation = TerminalRenderInvalidation()
        let binding = realSession.renderSource.bind(to: invalidation)
        _ = invalidation.takePending()
        let fulfilled = OSAllocatedUnfairLock(initialState: false)
        invalidation.setWakeHandler {
            let shouldFulfill = fulfilled.withLock { done -> Bool in
                guard !done else { return false }
                done = true; return true
            }
            if shouldFulfill { expired.fulfill() }
        }
        await fulfillment(of: [expired], timeout: 3.0)
        binding.unbind()

        XCTAssertTrue(realSession.renderSource.copyFrame(into: &realFrame))
        XCTAssertTrue(renderFrameLines(realFrame).contains(where: { $0.contains("RealTimerSyncPayload") }))
        await realSession.detach()
    }

    func testAutomaticRepliesWriteImmediatelyInOrderWithoutUserInput() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let recorder = CountingProbePlugin.Recorder()
        let repliesDone = expectation(description: "DA and DSR writeImmediately replies sent")
        repliesDone.expectedFulfillmentCount = 2

        let seg = makeOutputSegment("\u{1b}[cAB\u{1b}[6n", kind: .live, at: 0)
        let (session, fake) = makeSession(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-da")), .controlChanged(.init(role: .controller, writeMode: "exclusive")), .output(seg)],
            plugins: [CountingProbePlugin(recorder: recorder)],
            scheduler: scheduler,
            onDemand: { demand.signal() },
            onCall: { call in
                if case .writeImmediately = call { repliesDone.fulfill() }
            }
        )

        session.start()
        await demand.wait(count: 4)
        await fulfillment(of: [repliesDone], timeout: 5.0)
        await session.waitUntilParserIdle()

        let calls = await fake.calls
        let immediateReplies: [(String, String)] = calls.compactMap {
            guard case .writeImmediately(let data, let sid, let expected) = $0 else { return nil }
            XCTAssertEqual(expected, 1)
            return (String(decoding: data, as: UTF8.self), sid)
        }
        XCTAssertEqual(immediateReplies.count, 2)
        XCTAssertEqual(immediateReplies[0].1, "sess-da")
        XCTAssertTrue(immediateReplies[0].0.hasPrefix("\u{1b}[?") && immediateReplies[0].0.hasSuffix("c"))
        XCTAssertEqual(immediateReplies[1].1, "sess-da")
        XCTAssertEqual(immediateReplies[1].0, "\u{1b}[1;3R")
        XCTAssertTrue(recorder.userInputs.isEmpty)

        await session.detach()
    }

    func testSendFIFOOrderingAndBracketedPasteOffVsOn() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let writesExp = expectation(description: "all 4 writes delivered in order")
        writesExp.expectedFulfillmentCount = 4

        let (session, fake) = makeSession(
            script: [.attached(makeTestAttachedInfo()), .controlChanged(.init(role: .controller, writeMode: "exclusive"))],
            scheduler: scheduler,
            onDemand: { demand.signal() },
            onCall: { call in
                if case .write = call { writesExp.fulfill() }
            }
        )

        session.start()
        await demand.wait(count: 3)
        await session.waitUntilParserIdle()

        session.send(.text("abc"))
        session.send(.bytes(Data([0x01, 0x02])))
        session.paste("line1\nline2")

        let enableBP = makeOutputSegment("\u{1b}[?2004h", kind: .live, at: 0)
        await fake.inject(.output(enableBP))
        await demand.wait(count: 4)
        await session.waitUntilParserIdle()

        session.paste("wrapped\r\ntext")
        await fulfillment(of: [writesExp], timeout: 5.0)

        let writes: [Data] = await fake.calls.compactMap {
            guard case .write(let data, let expected) = $0 else { return nil }
            XCTAssertEqual(expected, 1)
            return data
        }
        XCTAssertEqual(writes, [
            Data("abc".utf8),
            Data([0x01, 0x02]),
            Data("line1\rline2".utf8),
            Data("\u{1b}[200~wrapped\rtext\u{1b}[201~".utf8)
        ])
        await session.detach()
    }

    func testResizeCoalescesRapidBurstsAndRemoteResizeInvokesCallback() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let finalResizeExp = expectation(description: "transport received final 120x40 resize")
        let remoteCallbackExp = expectation(description: "host outputSize invoked sizeChanged callback")
        let callbacks = RecordedPlatformCallbacks(onSizeChanged: { size in
            if size == TerminalSize(cols: 132, rows: 40) { remoteCallbackExp.fulfill() }
        })

        let (session, fake) = makeSession(
            script: [
                .attached(makeTestAttachedInfo()),
                .controlChanged(AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac"))
            ],
            size: TerminalSize(cols: 80, rows: 24),
            callbacks: callbacks,
            scheduler: scheduler,
            onDemand: { demand.signal() },
            onCall: { call in
                if case .resize(let s) = call, s == TerminalSize(cols: 120, rows: 40) {
                    finalResizeExp.fulfill()
                }
            }
        )

        session.start()
        await demand.wait(count: 3)
        await session.waitUntilParserIdle()

        session.resize(TerminalSize(cols: 90, rows: 25))
        session.resize(TerminalSize(cols: 100, rows: 30))
        session.resize(TerminalSize(cols: 120, rows: 40))

        await fulfillment(of: [finalResizeExp], timeout: 5.0)
        await session.waitUntilParserIdle()

        var frame = TerminalRenderFrame()
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.cols, 80, "Local resize must not mutate remote grid before host outputSize")
        XCTAssertEqual(frame.rows, 24)
        XCTAssertTrue(callbacks.sizeChanges.isEmpty)

        // Hosted DECCOLM sequence is ignored; host outputSize triggers grid mutation and sizeChanged callback.
        await fake.inject(.output(makeOutputSegment("\u{1b}[?3h", kind: .live, at: 0)))
        await demand.wait(count: 4)
        await session.waitUntilParserIdle()
        XCTAssertTrue(callbacks.sizeChanges.isEmpty)

        await fake.inject(.outputSize(cols: 132, rows: 40, atOffset: 5))
        await demand.wait(count: 5)
        await fulfillment(of: [remoteCallbackExp], timeout: 5.0)
        XCTAssertTrue(session.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.cols, 132)
        XCTAssertEqual(frame.rows, 40)
        XCTAssertEqual(callbacks.sizeChanges, [TerminalSize(cols: 132, rows: 40)])

        await session.detach()
    }

    func testStatePublishingCoalescesMultipleUpdatesWithinFrameWindow() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let (session, fake) = makeSession(
            script: [.attached(makeTestAttachedInfo())],
            scheduler: scheduler,
            framePublishInterval: .milliseconds(16),
            onDemand: { demand.signal() }
        )

        session.start()
        await demand.wait(count: 2)
        await session.waitUntilParserProcessed()
        await scheduler.advance(by: .milliseconds(20))
        await session.waitUntilParserProcessed()
        let baseline = session.statePublishCount

        var offset: UInt64 = 0
        for idx in 1...5 {
            let seg = makeOutputSegment("\u{1b}]2;Title-\(idx)\u{07}", kind: .live, at: offset)
            offset = seg.offsets.upperBound
            await fake.inject(.output(seg))
        }
        await demand.wait(count: 7)
        // Synchronize parser queue without advancing the 16ms frame timer or force-flushing.
        await session.waitUntilParserProcessed()
        XCTAssertEqual(session.statePublishCount, baseline)

        await scheduler.advance(by: .milliseconds(20))
        await session.waitUntilParserProcessed()
        XCTAssertEqual(session.state.title, "Title-5")
        XCTAssertEqual(session.statePublishCount, baseline + 1)

        await session.detach()
    }
}
#endif
