#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

private struct RecordingSignalPlugin: TerminalSessionPlugin {
    final class Recorder: Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: [TerminalSignal]())
        func append(_ signal: TerminalSignal) { lock.withLock { $0.append(signal) } }
        var signals: [TerminalSignal] { lock.withLock { $0 } }
        func reset() { lock.withLock { $0.removeAll() } }
    }

    let recorder: Recorder
    var stateKey: WritableKeyPath<TerminalSessionState, String> { \.title }
    var screenProbeInterval: Duration? { nil }

    mutating func handle(
        _ signal: TerminalSignal,
        screen: any TerminalScreenReader,
        now: ContinuousClock.Instant
    ) -> String? {
        recorder.append(signal)
        return nil
    }
}

final class TerminalProgressChainTests: XCTestCase {
    private func assertSendableEquatable<T: Sendable & Equatable>(_ value: T) {
        XCTAssertEqual(value, value)
    }

    // MARK: - ActivityDetector Direct Signal & Hysteresis Coverage

    func testActivityDetectorHandlesAllFiveProgressStatesAndExplicitRemoveSemantics() {
        for state: TerminalProgressState in [.remove, .set, .error, .indeterminate, .pause] {
            assertSendableEquatable(state)
            assertSendableEquatable(TerminalSignal.progress(state: state, percent: state == .remove ? nil : 50))
        }

        var detector = ActivityDetector()
        let t0 = ContinuousClock.now
        let screen = FakeTerminalScreenReader()

        @discardableResult
        func send(_ signal: TerminalSignal, atMs ms: Int, alt: Bool = false) -> TerminalActivity? {
            let reader = FakeTerminalScreenReader(isAlternateScreen: alt)
            return detector.handle(signal, screen: reader, now: t0 + .milliseconds(ms))
        }

        XCTAssertEqual(send(.link(.attached(resumed: false)), atMs: 0), .idlePrompt)

        // 1. .set -> busy; .remove -> explicit remove (clears busy + marks completion even < 800ms)
        XCTAssertEqual(send(.progress(state: .set, percent: 40), atMs: 10), .runningCommand)
        XCTAssertTrue(detector.oscProgressBusy)
        XCTAssertNil(send(.progress(state: .set, percent: 80), atMs: 50))
        XCTAssertEqual(send(.progress(state: .remove, percent: nil), atMs: 120), .idlePrompt)
        XCTAssertFalse(detector.oscProgressBusy)
        XCTAssertEqual(detector.lastNotificationTrigger, .completedBackgroundTurn)

        // 2. .indeterminate -> busy; .pause -> clears busy, NOT explicit remove (no short-run completion)
        XCTAssertEqual(send(.progress(state: .indeterminate, percent: nil), atMs: 200), .runningCommand)
        XCTAssertTrue(detector.oscProgressBusy)
        XCTAssertEqual(send(.progress(state: .pause, percent: 50), atMs: 300), .idlePrompt)
        XCTAssertFalse(detector.oscProgressBusy)
        XCTAssertEqual(detector.lastNotificationTrigger, .none)

        // 3. .set -> busy; .error -> clears busy, NOT explicit remove (no short-run completion)
        XCTAssertEqual(send(.progress(state: .set, percent: 15), atMs: 400), .runningCommand)
        XCTAssertTrue(detector.oscProgressBusy)
        XCTAssertEqual(send(.progress(state: .error, percent: 15), atMs: 500), .idlePrompt)
        XCTAssertFalse(detector.oscProgressBusy)
        XCTAssertEqual(detector.lastNotificationTrigger, .none)

        // 4. Pause & error preserve streaming hysteresis; only .remove clears streaming immediately.
        XCTAssertEqual(send(.outputBatch(byteCount: 1_024), atMs: 1_000), .runningCommand)
        XCTAssertNil(send(.progress(state: .set, percent: 30), atMs: 1_020))
        XCTAssertNil(send(.progress(state: .pause, percent: 30), atMs: 1_050))
        XCTAssertFalse(detector.oscProgressBusy)
        XCTAssertTrue(detector.isStreamingOutput)
        XCTAssertEqual(detector.lastObservedActivityState, .runningCommand)
        // Before 1,200ms shell quiet dwell -> remains running.
        XCTAssertNil(send(.probeTick, atMs: 1_900))
        // After 1,200ms shell quiet dwell -> settles to idlePrompt.
        XCTAssertEqual(send(.probeTick, atMs: 2_300), .idlePrompt)

        XCTAssertEqual(send(.outputBatch(byteCount: 1_024), atMs: 3_000), .runningCommand)
        XCTAssertNil(send(.progress(state: .indeterminate, percent: nil), atMs: 3_020))
        XCTAssertNil(send(.progress(state: .error, percent: 90), atMs: 3_050))
        XCTAssertFalse(detector.oscProgressBusy)
        XCTAssertTrue(detector.isStreamingOutput)
        XCTAssertEqual(detector.lastObservedActivityState, .runningCommand)
        XCTAssertNil(send(.probeTick, atMs: 3_900))
        XCTAssertEqual(send(.probeTick, atMs: 4_300), .idlePrompt)

        XCTAssertEqual(send(.outputBatch(byteCount: 1_024), atMs: 5_000), .runningCommand)
        XCTAssertNil(send(.progress(state: .set, percent: 90), atMs: 5_020))
        XCTAssertEqual(send(.progress(state: .remove, percent: nil), atMs: 5_050), .idlePrompt)
        XCTAssertFalse(detector.oscProgressBusy)
        XCTAssertFalse(detector.isStreamingOutput)
        XCTAssertEqual(detector.lastNotificationTrigger, .completedBackgroundTurn)

        // 5. Stale idle OSC title from prior turn does not turn short .pause/.error into completion.
        _ = detector.handle(.title("✳ Done"), screen: screen, now: t0 + .milliseconds(6_000))
        XCTAssertEqual(detector.lastObservedActivityState, .interactiveIdle)
        XCTAssertEqual(send(.progress(state: .set, percent: 50), atMs: 6_100), .runningCommand)
        XCTAssertEqual(send(.progress(state: .pause, percent: 50), atMs: 6_200), .interactiveIdle)
        XCTAssertEqual(detector.lastNotificationTrigger, .none)

        // 6. Concurrent busy OSC title keeps .runningCommand even after .remove.
        XCTAssertEqual(send(.title("⠋ Working"), atMs: 7_000), .runningCommand)
        XCTAssertNil(send(.progress(state: .set, percent: 50), atMs: 7_050))
        XCTAssertNil(send(.progress(state: .remove, percent: nil), atMs: 7_100))
        XCTAssertFalse(detector.oscProgressBusy)
        XCTAssertEqual(detector.lastObservedActivityState, .runningCommand)

        // 7. Alternate screen progress enters .runningCommand, .remove -> .interactiveIdle, exit -> .idlePrompt.
        XCTAssertEqual(send(.alternateScreen(true), atMs: 8_000, alt: true), .interactiveTUI)
        XCTAssertEqual(send(.progress(state: .set, percent: 25), atMs: 8_050, alt: true), .runningCommand)
        XCTAssertEqual(send(.progress(state: .remove, percent: nil), atMs: 8_150, alt: true), .interactiveIdle)
        XCTAssertEqual(send(.alternateScreen(false), atMs: 8_200, alt: false), .idlePrompt)
    }

    // MARK: - Full TerminalSessionCore Pipeline Coverage

    @MainActor
    private func makeFixture(
        script: [AirTTYTerminalEvent] = [],
        recorder: RecordingSignalPlugin.Recorder = .init()
    ) -> (
        core: TerminalSessionCore,
        fake: FakeTerminalPTYTransport,
        scheduler: ManualTerminalSessionScheduler,
        callbacks: RecordedPlatformCallbacks,
        demand: DemandLatch,
        recorder: RecordingSignalPlugin.Recorder
    ) {
        let scheduler = ManualTerminalSessionScheduler()
        let callbacks = RecordedPlatformCallbacks()
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(script: script, onDemand: { demand.signal() })
        let plugins: [any TerminalSessionPlugin] = TerminalSessionPlugins.standard
            + [RecordingSignalPlugin(recorder: recorder)]
        let core = TerminalSessionCore(
            transport: fake,
            appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            plugins: plugins,
            initialSize: TerminalSize(cols: 80, rows: 24),
            platformCallbacks: callbacks.callbacks,
            scheduler: scheduler
        )
        return (core, fake, scheduler, callbacks, demand, recorder)
    }

    @MainActor
    func testFullPipelineFiveStatesDefaultsBoundsInvalidAndChunkedSplit() async {
        let f = makeFixture()
        f.core.start()

        let attached = makeTestAttachedInfo(sessionID: "sess-progress-1")
        let ctrl = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac")
        var demandCount = 1
        await f.fake.inject(.attached(attached))
        await f.fake.inject(.controlChanged(ctrl))
        demandCount += 2
        await f.demand.wait(count: demandCount)
        await f.core.waitUntilParserIdle()
        XCTAssertEqual(f.core.state.activity, .idlePrompt)
        f.recorder.reset()

        var offset: UInt64 = 0
        func sendLive(_ text: String) async {
            let seg = makeOutputSegment(text, kind: .live, at: offset)
            offset = seg.offsets.upperBound
            await f.fake.inject(.output(seg))
            demandCount += 1
            await f.demand.wait(count: demandCount)
            await f.core.waitUntilParserIdle()
        }

        // Default percent (.set -> 0), clamping (-5 -> 0, 150 -> 100), and explicit remove.
        await sendLive("\u{1b}]9;4;1\u{07}")
        XCTAssertEqual(f.core.state.activity, .runningCommand)
        await sendLive("\u{1b}]9;4;1;-5\u{07}\u{1b}]9;4;1;150\u{07}")
        XCTAssertEqual(f.core.state.activity, .runningCommand)
        await sendLive("\u{1b}]9;4;0;42\u{07}")
        XCTAssertEqual(f.core.state.activity, .idlePrompt)

        // Indeterminate -> busy, Pause -> clears busy.
        await sendLive("\u{1b}]9;4;3\u{07}")
        XCTAssertEqual(f.core.state.activity, .runningCommand)
        await sendLive("\u{1b}]9;4;4;30\u{07}")
        XCTAssertEqual(f.core.state.activity, .idlePrompt)

        // Indeterminate(60) -> busy, Error(80) -> clears busy.
        await sendLive("\u{1b}]9;4;3;60\u{07}")
        XCTAssertEqual(f.core.state.activity, .runningCommand)
        await sendLive("\u{1b}]9;4;2;80\u{07}")
        XCTAssertEqual(f.core.state.activity, .idlePrompt)

        // Invalid OSC 9;4 sequences must NOT emit .progress or enter .runningCommand.
        await sendLive("\u{1b}]9;4;5;50\u{07}\u{1b}]9;4;1;abc\u{07}")
        XCTAssertEqual(f.core.state.activity, .idlePrompt)
        XCTAssertEqual(f.callbacks.notifications, [
            RecordedNotification(title: "", body: "4;5;50"),
            RecordedNotification(title: "", body: "4;1;abc")
        ])

        // Chunked split across multiple transport segments: ESC ] 9 ; 4 ; 1 ; 64 BEL then remove via ST.
        for chunk in ["\u{1b}]9", ";4;", "1;6", "4\u{07}"] {
            await sendLive(chunk)
        }
        XCTAssertEqual(f.core.state.activity, .runningCommand)
        for chunk in ["\u{1b}]", "9;4", ";0\u{1b}", "\\"] {
            await sendLive(chunk)
        }
        XCTAssertEqual(f.core.state.activity, .idlePrompt)

        let progressSignals = f.recorder.signals.compactMap { signal -> (TerminalProgressState, UInt8?)? in
            if case .progress(let state, let percent) = signal {
                return (state, percent)
            }
            return nil
        }
        XCTAssertEqual(progressSignals.map(\.0), [
            .set, .set, .set, .remove,
            .indeterminate, .pause,
            .indeterminate, .error,
            .set, .remove
        ])
        XCTAssertEqual(progressSignals.map(\.1), [
            0, 0, 100, nil,
            nil, 30,
            60, 80,
            64, nil
        ])

        await f.core.detach()
    }

    @MainActor
    func testFullPipelineHysteresisDistinguishesRemoveFromPauseAndError() async {
        let f = makeFixture()
        f.core.start()

        let attached = makeTestAttachedInfo(sessionID: "sess-progress-hyst")
        var demandCount = 1
        await f.fake.inject(.attached(attached))
        demandCount += 1
        await f.demand.wait(count: demandCount)
        await f.core.waitUntilParserIdle()
        XCTAssertEqual(f.core.state.activity, .idlePrompt)

        var offset: UInt64 = 0
        func sendLive(_ text: String) async {
            let seg = makeOutputSegment(text, kind: .live, at: offset)
            offset = seg.offsets.upperBound
            await f.fake.inject(.output(seg))
            demandCount += 1
            await f.demand.wait(count: demandCount)
            await f.core.waitUntilParserIdle()
        }

        let burst = String(repeating: "a", count: 700) + "\r\n"

        // Pause keeps streaming hysteresis alive until shell quiet window (1,200ms) elapses.
        await sendLive(burst + "\u{1b}]9;4;1;50\u{07}")
        XCTAssertEqual(f.core.state.activity, .runningCommand)
        await sendLive("\u{1b}]9;4;4;50\u{07}")
        XCTAssertEqual(f.core.state.activity, .runningCommand)
        await advanceAndSettle(scheduler: f.scheduler, session: f.core, by: .milliseconds(900))
        XCTAssertEqual(f.core.state.activity, .runningCommand)
        await advanceAndSettle(scheduler: f.scheduler, session: f.core, by: .milliseconds(400))
        XCTAssertEqual(f.core.state.activity, .idlePrompt)

        // Error also preserves streaming hysteresis until shell quiet window (1,200ms) elapses.
        await sendLive(burst + "\u{1b}]9;4;3\u{07}")
        XCTAssertEqual(f.core.state.activity, .runningCommand)
        await sendLive("\u{1b}]9;4;2;50\u{07}")
        XCTAssertEqual(f.core.state.activity, .runningCommand)
        await advanceAndSettle(scheduler: f.scheduler, session: f.core, by: .milliseconds(900))
        XCTAssertEqual(f.core.state.activity, .runningCommand)
        await advanceAndSettle(scheduler: f.scheduler, session: f.core, by: .milliseconds(400))
        XCTAssertEqual(f.core.state.activity, .idlePrompt)

        // Explicit remove clears streaming immediately without waiting for quiet dwell.
        await sendLive(burst + "\u{1b}]9;4;1;90\u{07}")
        XCTAssertEqual(f.core.state.activity, .runningCommand)
        await sendLive("\u{1b}]9;4;0\u{07}")
        XCTAssertEqual(f.core.state.activity, .idlePrompt)

        await f.core.detach()
    }

    @MainActor
    func testOrderedCombinationProgressTitleOSC133AndDEC2026ThroughCore() async {
        let f = makeFixture()
        f.core.start()

        let attached = makeTestAttachedInfo(sessionID: "sess-progress-order")
        var demandCount = 1
        await f.fake.inject(.attached(attached))
        demandCount += 1
        await f.demand.wait(count: demandCount)
        await f.core.waitUntilParserIdle()
        f.recorder.reset()

        let payload =
            "\u{1b}]2;Build\u{07}"
            + "\u{1b}]133;A\u{07}$ "
            + "\u{1b}]133;B\u{07}swift build"
            + "\u{1b}]133;C\u{07}\r\n"
            + "\u{1b}[?2026h"
            + "\u{1b}]9;4;1;40\u{07}"
            + "\u{1b}]2;⠋ Compiling\u{07}"
            + "\u{1b}]9;4;3\u{07}"
            + "\u{1b}[?2026l"
            + "\u{1b}]9;4;0\u{07}"
            + "\u{1b}]133;D;0\u{07}"

        let seg = makeOutputSegment(payload, kind: .live, at: 0)
        await f.fake.inject(.output(seg))
        demandCount += 1
        await f.demand.wait(count: demandCount)
        await f.core.waitUntilParserIdle()

        XCTAssertEqual(f.recorder.signals, [
            .title("Build"),
            .semanticMark(.promptStart),
            .semanticMark(.commandStart),
            .semanticMark(.commandExecuted),
            .synchronizedOutput(true),
            .progress(state: .set, percent: 40),
            .title("⠋ Compiling"),
            .progress(state: .indeterminate, percent: nil),
            .synchronizedOutput(false),
            .progress(state: .remove, percent: nil),
            .semanticMark(.commandFinished(exitCode: 0)),
            .outputBatch(byteCount: seg.bytes.count)
        ])
        XCTAssertEqual(f.core.state.activity, .idlePrompt)
        XCTAssertEqual(f.core.state.title, "")

        await f.core.detach()
    }

    @MainActor
    func testReplaySyntheticAndRestoreProgressProduceZeroExternalSideEffects() async {
        let replayPayload =
            "\u{1b}]9;4;1;50\u{07}"                              // valid progress -> reflects running state
            + "\u{1b}]9;4;5;99\u{07}"                            // invalid progress -> OSC 9 notify fallback (MUST be suppressed)
            + "\u{1b}[6n"                                        // DSR -> .send (MUST be suppressed)
            + "\u{1b}]52;c;aGVsbG8=\u{07}"                       // OSC 52 (MUST be suppressed)
            + "\u{07}"                                           // BEL (MUST be suppressed)
            + "You've hit your limit · resets 4pm\r\n"           // Quota hint text (MUST be suppressed)
            + "Would you like to run the following command?\r\n" // Approval hint text (MUST be suppressed)
            + "$ swift test\r\n"
            + "› 1. Yes, proceed (y)\r\n"
            + "  2. No (esc)\r\n"
            + "Press enter to confirm or esc to cancel\r\n"
            + "\u{1b}]9;4;1;"                                    // partial progress cut by streamGap

        let replaySeg = makeOutputSegment(replayPayload, kind: .replay, at: 0, shellGeneration: 1)
        let gapResume = replaySeg.offsets.upperBound + 128
        let attached = makeTestAttachedInfo(
            sessionID: "sess-progress-replay",
            replayFrom: 0,
            replayUntil: gapResume,
            shellGeneration: 1
        )
        let ctrl = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac")

        let f = makeFixture(script: [.attached(attached), .controlChanged(ctrl), .output(replaySeg)])
        f.core.start()
        var demandCount = 4
        await f.demand.wait(count: demandCount)
        await f.core.waitUntilParserIdle()
        await advanceAndSettle(scheduler: f.scheduler, session: f.core, by: .milliseconds(400))

        func assertNoExternalSideEffects(_ context: String) async {
            let writes = await f.fake.calls.filter { call in
                if case .write = call { return true }
                if case .writeImmediately = call { return true }
                return false
            }
            XCTAssertTrue(writes.isEmpty, "\(context): expected zero transport write-backs")
            XCTAssertTrue(f.callbacks.clipboardCopies.isEmpty, "\(context): expected zero clipboard copies")
            XCTAssertTrue(f.callbacks.notifications.isEmpty, "\(context): expected zero notifications")
            XCTAssertTrue(f.callbacks.sizeChanges.isEmpty, "\(context): expected zero sizeChanged callbacks")
            XCTAssertEqual(f.core.state.bellCount, 0, "\(context): expected bellCount == 0")
            XCTAssertNil(f.core.state.approvalHint, "\(context): expected approvalHint == nil")
            XCTAssertNil(f.core.state.quotaHint, "\(context): expected quotaHint == nil")
        }

        // 1. Replay reflects real running progress state while suppressing ALL external side effects.
        XCTAssertEqual(f.core.state.activity, .runningCommand)
        await assertNoExternalSideEffects("during .replay")

        // 2. streamGap discards partial OSC 9;4;1; and synthetic recovery reflects state with ZERO side effects.
        await f.fake.inject(.streamGap(resumeAt: gapResume))
        await f.fake.inject(.output(makeSyntheticSegment(
            "77\u{07}\u{1b}]9;4;0\u{07}\u{1b}]9;4;9\u{07}\u{07}\u{1b}]52;c;dGVzdA==\u{07}\u{1b}[6n",
            at: gapResume,
            shellGeneration: 1
        )))
        await f.fake.inject(.replayEnded(at: gapResume))
        demandCount += 3
        await f.demand.wait(count: demandCount)
        await f.core.waitUntilParserIdle()
        await advanceAndSettle(scheduler: f.scheduler, session: f.core, by: .milliseconds(4_000))

        // Remainder "77\u{07}" was NOT spliced onto the pre-gap partial; synthetic OSC 9;4;0 cleared busy.
        XCTAssertEqual(f.core.state.activity, .idlePrompt)
        await assertNoExternalSideEffects("during .synthetic and post-.replayEnded")

        // Synthetic busy progress reflects state without firing side effects.
        await f.fake.inject(.output(makeSyntheticSegment("\u{1b}]9;4;3\u{07}\u{1b}]9;4;invalid\u{07}", at: gapResume)))
        demandCount += 1
        await f.demand.wait(count: demandCount)
        await f.core.waitUntilParserIdle()
        await advanceAndSettle(scheduler: f.scheduler, session: f.core, by: .milliseconds(500))
        XCTAssertEqual(f.core.state.activity, .runningCommand)
        await assertNoExternalSideEffects("synthetic busy progress")

        // 3. Restore origin must not emit progress signals or external side effects.
        f.recorder.reset()
        let driver = f.core.driver
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            driver.parserQueue.async {
                driver.processParseEvents(
                    [
                        .progress(.init(state: .set, progress: 50)),
                        .bell,
                        .notification(title: "Restored", body: "Suppressed"),
                        .clipboardCopy(Data("restored".utf8))
                    ],
                    origin: .restore,
                    segmentShellGeneration: nil,
                    consumedBytes: 0
                )
                cont.resume()
            }
        }
        await f.core.waitUntilParserIdle()
        XCTAssertTrue(f.recorder.signals.isEmpty, "origin == .restore must not dispatch progress or other signals")
        await assertNoExternalSideEffects("during .restore")

        // 4. Subsequent live progress works normally.
        let liveClear = makeOutputSegment("\u{1b}]9;4;0\u{07}", kind: .live, at: gapResume)
        await f.fake.inject(.output(liveClear))
        demandCount += 1
        await f.demand.wait(count: demandCount)
        await f.core.waitUntilParserIdle()
        XCTAssertEqual(f.core.state.activity, .idlePrompt)

        await f.core.detach()
    }
}
#endif
