#if DEBUG
import Foundation
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalSessionAddendumTests: XCTestCase {
    private func makeSession(
        script: [AirTTYTerminalEvent] = [],
        callbacks: RecordedPlatformCallbacks = RecordedPlatformCallbacks(),
        scheduler: ManualTerminalSessionScheduler,
        onDemand: @escaping @Sendable () -> Void,
        onCall: (@Sendable (FakeTerminalPTYTransport.Call) -> Void)? = nil
    ) -> (TerminalSessionCore, FakeTerminalPTYTransport) {
        let fake = FakeTerminalPTYTransport(script: script, onDemand: onDemand)
        let transport: any TerminalPTYTransport = onCall == nil ? fake : TransportSpy(fake: fake, onCall: onCall)
        let session = TerminalSessionCore(
            transport: transport,
            appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            initialSize: TerminalSize(cols: 80, rows: 24),
            platformCallbacks: callbacks.callbacks,
            scheduler: scheduler
        )
        return (session, fake)
    }

    // MARK: - Revised Addendum 1: All 14 events, fail-closed role, routeChanged during attached & reconnecting

    func testAddendum1AllFourteenEventsRouteUpdatesAndFailClosedControl() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let callbacks = RecordedPlatformCallbacks()
        let initialRoute = makeTestRoute(kind: .direct, rttMs: 10)
        let lanRoute = makeTestRoute(kind: .lan, rttMs: 3)
        let relayRoute = makeTestRoute(kind: .meshRelay, rttMs: 42)
        let attachedInfo = makeTestAttachedInfo(route: initialRoute, replayFrom: 0, replayUntil: 0, shellGeneration: 1)

        let (session, fake) = makeSession(
            script: [.attached(attachedInfo)],
            callbacks: callbacks,
            scheduler: scheduler,
            onDemand: { demand.signal() }
        )

        // Fail-closed before controlChanged
        XCTAssertEqual(session.state.controlRole, .observer)
        XCTAssertNil(session.state.controlState)

        session.start()
        var expectedDemand = 2
        await demand.wait(count: expectedDemand)
        await session.waitUntilParserIdle()
        XCTAssertEqual(session.state.link, .attached(attachedInfo))
        XCTAssertEqual(session.state.controlRole, .observer)
        XCTAssertNil(session.state.controlState)

        func push(_ event: AirTTYTerminalEvent) async {
            expectedDemand += 1
            await fake.inject(event)
            await demand.wait(count: expectedDemand)
            await session.waitUntilParserIdle()
        }

        // .controlChanged stores actual role/writeMode/controllerDeviceName
        let ctrl = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "lease-1")
        await push(.controlChanged(ctrl))
        XCTAssertEqual(session.state.controlRole, .controller)
        XCTAssertEqual(session.state.controlState, ctrl)

        let obs = AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "iPad")
        await push(.controlChanged(obs))
        XCTAssertEqual(session.state.controlRole, .observer)
        XCTAssertEqual(session.state.controlState, obs)

        // .controlDenied(.write) maps once to inputNotice
        await push(.controlDenied(reason: "read-only", kind: .write))
        XCTAssertEqual(session.state.inputNotice, .denied(reason: "read-only"))
        session.clearInputNotice()
        XCTAssertNil(session.state.inputNotice)

        // .routeChanged while .attached updates link immediately
        await push(.routeChanged(lanRoute))
        let expectedLanInfo = makeTestAttachedInfo(route: lanRoute, replayFrom: 0, replayUntil: 0, shellGeneration: 1)
        XCTAssertEqual(session.state.link, .attached(expectedLanInfo))

        // .routeChanged while .reconnecting preserves .reconnecting, then .reconnected restores updated route!
        let existingSource = session.renderSource
        var frame = TerminalRenderFrame()
        await push(.reconnecting(attempt: 2, retryInSeconds: 1.5))
        _ = existingSource.copyFrame(into: &frame)
        XCTAssertTrue(frame.lines.isEmpty)
        XCTAssertFalse(frame.isAccessRevoked, "disconnect suspends access until reattachment")
        XCTAssertEqual(session.state.link, .reconnecting(attempt: 2, retryIn: 1.5))
        await push(.routeChanged(relayRoute))
        XCTAssertEqual(session.state.link, .reconnecting(attempt: 2, retryIn: 1.5))
        await push(.reconnected)
        let expectedRelayInfo = makeTestAttachedInfo(route: relayRoute, replayFrom: 0, replayUntil: 0, shellGeneration: 1)
        XCTAssertEqual(session.state.link, .attached(expectedRelayInfo))

        // Cover remaining event cases (.output, .streamGap, .replayEnded, .shellReplaced, .input, .daemonRestarting, .reconnectFailed, .ended)
        await push(.output(makeOutputSegment("ok", kind: .live, at: 0, shellGeneration: 1)))
        await push(.streamGap(resumeAt: 20))
        XCTAssertTrue(session.state.restoreGap)
        session.clearRestoreGap()
        XCTAssertFalse(session.state.restoreGap)
        await push(.replayEnded(at: 20))
        _ = existingSource.copyFrame(into: &frame)
        XCTAssertFalse(frame.isAccessRevoked)
        let oldGeneration = frame.renderGeneration
        await push(.shellReplaced(generation: 2))
        _ = existingSource.copyFrame(into: &frame)
        XCTAssertEqual(frame.renderGeneration, oldGeneration)
        XCTAssertFalse(frame.lines.isEmpty)
        XCTAssertFalse(frame.isAccessRevoked)
        XCTAssertTrue(session.state.shellReplacedNotice)
        session.clearShellReplacedNotice()
        XCTAssertFalse(session.state.shellReplacedNotice)
        await push(.input(.queued(totalBytes: 12)))
        XCTAssertEqual(session.state.pendingInputBytes, 12)
        await push(.daemonRestarting)
        XCTAssertEqual(session.state.link, .daemonRestarting)
        let rcErr = AirTTYConnError(code: .unreachable, message: "offline")
        await push(.reconnectFailed(rcErr))
        XCTAssertEqual(session.state.link, .daemonRestarting)
        XCTAssertEqual(callbacks.reconnectFailures, [rcErr])
        XCTAssertEqual(session.lastReconnectFailure, rcErr)
        session.clearReconnectFailure()
        XCTAssertNil(session.lastReconnectFailure)

        await fake.inject(.ended(exitCode: 0, error: nil))
        let ended = await waitUntil(session) { $0.state.link == .ended(exitCode: 0, error: nil) }
        XCTAssertTrue(ended)
    }

    // MARK: - Revised Addendum 2: Immediate streamGap offset, non-zero baseline, same-PTY reattach, synthetic, protocol error detaches

    func testAddendum2StreamGapImmediateAdvanceSyntheticAndSamePTYReattach() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        // First attach with non-zero replayFrom = 500
        let firstAttached = makeTestAttachedInfo(replayFrom: 500, replayUntil: 500, shellGeneration: 1)
        let (session, fake) = makeSession(
            script: [.attached(firstAttached)],
            scheduler: scheduler,
            onDemand: { demand.signal() }
        )

        session.start()
        var expectedDemand = 2
        await demand.wait(count: expectedDemand)
        await session.waitUntilParserIdle()
        XCTAssertEqual(session.metrics.parsedOffset, 500)
        XCTAssertEqual(session.metrics.writableShellGeneration, 1)
        XCTAssertNil(session.metrics.parsedShellGeneration)

        func push(_ event: AirTTYTerminalEvent) async {
            expectedDemand += 1
            await fake.inject(event)
            await demand.wait(count: expectedDemand)
            await session.waitUntilParserIdle()
        }

        // Feed partial CSI at 500..<507 ("Hello\u{1b}[")
        await push(.output(makeOutputSegment("Hello\u{1b}[", kind: .live, at: 500, shellGeneration: 1)))
        XCTAssertEqual(session.metrics.parsedOffset, 507)
        XCTAssertEqual(session.metrics.parsedShellGeneration, 1)

        // Establish controller before same-PTY re-attach so we verify fail-closed reset on re-attach!
        let ctrl = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "Mac", controlLease: "l2")
        await push(.controlChanged(ctrl))
        XCTAssertEqual(session.state.controlRole, .controller)

        // Same-PTY re-attach with higher replayFrom MUST NOT advance parsedOffset before explicit streamGap,
        // and MUST reset controlRole fail-closed to .observer until new .controlChanged confirms role!
        let samePTYReattach = makeTestAttachedInfo(
            sessionID: "sess-2", ptySessionID: "pty-1", resumed: true,
            replayFrom: 800, replayUntil: 800, shellGeneration: 1, replacedSession: false
        )
        await push(.attached(samePTYReattach))
        XCTAssertEqual(session.metrics.parsedOffset, 507)
        XCTAssertEqual(session.state.controlRole, .observer)
        XCTAssertNil(session.state.controlState)

        // streamGap(resumeAt: 800) IMMEDIATELY resets parser & sets parsedOffset = 800 even before real output!
        await push(.streamGap(resumeAt: 800))
        XCTAssertEqual(session.metrics.parsedOffset, 800)
        XCTAssertTrue(session.state.restoreGap)

        // .synthetic at 800..<800 does NOT change parsedOffset or parsedShellGeneration
        await push(.output(makeSyntheticSegment("\u{1b}[0m", at: 800, shellGeneration: 99)))
        XCTAssertEqual(session.metrics.parsedOffset, 800)
        XCTAssertEqual(session.metrics.parsedShellGeneration, 1)

        // Subsequent real .live segment at 800..<805 parses cleanly (truncated CSI was reset!) and preserves "Hello"
        await push(.output(makeOutputSegment("World", kind: .live, at: 800, shellGeneration: 1)))
        XCTAssertEqual(session.metrics.parsedOffset, 805)
        XCTAssertEqual(session.metrics.parsedShellGeneration, 1)
        let line0 = await session.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 0, endCol: 80))
        XCTAssertEqual(line0, "HelloWorld")

        await session.detach()
    }

    func testAddendum2IllegalOffsetJumpWithoutGapTerminatesAndDetachesNeverCloses() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let detachCalled = expectation(description: "protocol error releases transport via detach")
        let (session, fake) = makeSession(
            script: [
                .attached(makeTestAttachedInfo(replayFrom: 0, replayUntil: 0, shellGeneration: 1)),
                .output(makeOutputSegment("ABC", kind: .live, at: 0, shellGeneration: 1)),
                .output(makeOutputSegment("JUMP", kind: .live, at: 99, shellGeneration: 1))
            ],
            scheduler: scheduler,
            onDemand: { demand.signal() },
            onCall: { call in
                if case .detach = call { detachCalled.fulfill() }
            }
        )

        session.start()
        let endedWithError = await waitUntil(session) { core in
            if case .ended(let code, let error) = core.state.link {
                return code == nil && error != nil
            }
            return false
        }
        XCTAssertTrue(endedWithError)
        await fulfillment(of: [detachCalled], timeout: 5.0)

        let calls = await fake.calls
        XCTAssertTrue(calls.contains(.detach))
        XCTAssertFalse(calls.contains(.close))
    }

    // MARK: - Revised Addendum 3: Separate writable vs output gen, replacedSession, same-PTY gen advance, cross-gen replay

    func testAddendum3GenerationsReplacedSessionSamePTYAdvanceAndCrossGenReplay() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let (session, fake) = makeSession(
            script: [.attached(makeTestAttachedInfo(sessionID: "s1", ptySessionID: "p1", replayFrom: 0, replayUntil: 0, shellGeneration: 2))],
            scheduler: scheduler,
            onDemand: { demand.signal() }
        )

        session.start()
        var expectedDemand = 2
        await demand.wait(count: expectedDemand)
        await session.waitUntilParserIdle()
        XCTAssertEqual(session.metrics.writableShellGeneration, 2)
        XCTAssertNil(session.metrics.parsedShellGeneration)

        func push(_ event: AirTTYTerminalEvent) async {
            expectedDemand += 1
            await fake.inject(event)
            await demand.wait(count: expectedDemand)
            await session.waitUntilParserIdle()
        }

        // Write dir (OSC 7) then title (OSC 2) + partial CSI on old PTY (offsets 0..<N, gen 2)
        let oldText = "\u{1b}]7;file://h/old/dir\u{07}\u{1b}]2;old-title\u{07}OldLine\u{1b}["
        await push(.output(makeOutputSegment(oldText, kind: .live, at: 0, shellGeneration: 2)))
        await advanceAndSettle(scheduler: scheduler, session: session, by: .milliseconds(20))
        XCTAssertEqual(session.state.title, "old-title")
        XCTAssertEqual(session.state.workingDirectory, "/old/dir")
        XCTAssertEqual(session.metrics.parsedShellGeneration, 2)

        // replacedSession == true: preserves screen, resets parser continuation, resets offsets & parsedShellGeneration == nil & controlRole == .observer!
        let replaced = makeTestAttachedInfo(
            sessionID: "s2", ptySessionID: "p2", resumed: false,
            replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: true
        )
        await push(.attached(replaced))
        XCTAssertTrue(session.state.shellReplacedNotice)
        XCTAssertEqual(session.metrics.parsedOffset, 0)
        XCTAssertEqual(session.metrics.writableShellGeneration, 1)
        XCTAssertNil(session.metrics.parsedShellGeneration)
        XCTAssertEqual(session.state.controlRole, .observer)
        XCTAssertNil(session.state.controlState)
        XCTAssertEqual(session.state.title, "")
        XCTAssertNil(session.state.workingDirectory)
        session.clearShellReplacedNotice()

        // New PTY starts at offset 0 cleanly (old partial CSI was reset, no offset regression!)
        let newSeg = makeOutputSegment("\r\nNewShell", kind: .live, at: 0, shellGeneration: 1)
        await push(.output(newSeg))
        XCTAssertEqual(session.metrics.parsedOffset, newSeg.offsets.upperBound)
        XCTAssertEqual(session.metrics.parsedShellGeneration, 1)
        let bothLines = await session.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 1, endCol: 80))
        XCTAssertEqual(bothLines, "OldLine\nNewShell")

        // Same-PTY re-attach with higher shellGeneration (3 > 1) emits ONE shellReplacedNotice without resetting parsedOffset or parsedShellGeneration!
        let samePTYGenUp = makeTestAttachedInfo(
            sessionID: "s3", ptySessionID: "p2", resumed: true,
            replayFrom: newSeg.offsets.upperBound, replayUntil: newSeg.offsets.upperBound + 4,
            shellGeneration: 3, replacedSession: false
        )
        await push(.attached(samePTYGenUp))
        XCTAssertTrue(session.state.shellReplacedNotice)
        XCTAssertEqual(session.metrics.writableShellGeneration, 3)
        XCTAssertEqual(session.metrics.parsedOffset, newSeg.offsets.upperBound)
        XCTAssertEqual(session.metrics.parsedShellGeneration, 1)
        session.clearShellReplacedNotice()

        // Historical replay segment with shellGeneration (2) < writableShellGeneration (3) is LEGAL and sets parsedShellGeneration = 2 without duplicate notice!
        let histReplay = makeOutputSegment("Hist", kind: .replay, at: newSeg.offsets.upperBound, shellGeneration: 2)
        await push(.output(histReplay))
        await push(.replayEnded(at: histReplay.offsets.upperBound))
        XCTAssertEqual(session.metrics.parsedShellGeneration, 2)
        XCTAssertEqual(session.metrics.writableShellGeneration, 3)
        XCTAssertFalse(session.state.shellReplacedNotice)

        // .shellReplaced(generation: 4) updates writableShellGeneration without touching parsedOffset or parsedShellGeneration!
        await push(.shellReplaced(generation: 4))
        XCTAssertEqual(session.metrics.writableShellGeneration, 4)
        XCTAssertEqual(session.metrics.parsedShellGeneration, 2)
        XCTAssertEqual(session.metrics.parsedOffset, histReplay.offsets.upperBound)
        XCTAssertTrue(session.state.shellReplacedNotice)

        await session.detach()
    }

    // MARK: - Addendum 4: pendingInputBytes & inputNotice exact arithmetic

    func testAddendum4PendingInputBytesAndInputNoticeExactArithmetic() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let (session, fake) = makeSession(
            script: [.attached(makeTestAttachedInfo())],
            scheduler: scheduler,
            onDemand: { demand.signal() }
        )

        session.start()
        var expectedDemand = 2
        await demand.wait(count: expectedDemand)
        await session.waitUntilParserIdle()

        func push(_ event: AirTTYTerminalEvent) async {
            expectedDemand += 1
            await fake.inject(event)
            await demand.wait(count: expectedDemand)
            await session.waitUntilParserIdle()
        }

        await push(.input(.queued(totalBytes: 50)))
        XCTAssertEqual(session.state.pendingInputBytes, 50)
        XCTAssertNil(session.state.inputNotice)

        await push(.input(.flushed(bytes: 20)))
        XCTAssertEqual(session.state.pendingInputBytes, 30)
        XCTAssertNil(session.state.inputNotice)

        await push(.input(.queueFull(rejectedBytes: 12)))
        XCTAssertEqual(session.state.pendingInputBytes, 30)
        XCTAssertEqual(session.state.inputNotice, .queueFull(bytes: 12))

        session.clearInputNotice()
        XCTAssertNil(session.state.inputNotice)

        await push(.input(.discarded(bytes: 40)))
        XCTAssertEqual(session.state.pendingInputBytes, 0)
        XCTAssertEqual(session.state.inputNotice, .discarded(bytes: 40))

        await session.detach()
    }

    // MARK: - Revised Addendum 7: reconnecting, reconnected, daemonRestarting, reconnectFailed preserves link/screen/bytes

    func testAddendum7ReconnectFailedPreservesLinkScreenAttachedInfoAndPendingBytes() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let callbacks = RecordedPlatformCallbacks()
        let info = makeTestAttachedInfo(sessionID: "s-rc", route: makeTestRoute(kind: .direct, rttMs: 12))
        let (session, fake) = makeSession(
            script: [
                .attached(info),
                .output(makeOutputSegment("KeepThisScreen", kind: .live, at: 0, shellGeneration: 1)),
                .input(.queued(totalBytes: 25))
            ],
            callbacks: callbacks,
            scheduler: scheduler,
            onDemand: { demand.signal() }
        )

        session.start()
        var expectedDemand = 4
        await demand.wait(count: expectedDemand)
        await session.waitUntilParserIdle()

        func push(_ event: AirTTYTerminalEvent) async {
            expectedDemand += 1
            await fake.inject(event)
            await demand.wait(count: expectedDemand)
            await session.waitUntilParserIdle()
        }

        // reconnectFailed while attached keeps .attached link, screen, and pendingInputBytes intact!
        let err1 = AirTTYConnError(code: .timedOut, message: "manual reconnect timed out")
        await push(.reconnectFailed(err1))
        XCTAssertEqual(session.state.link, .attached(info))
        XCTAssertEqual(session.state.pendingInputBytes, 25)
        XCTAssertEqual(session.lastReconnectFailure, err1)
        XCTAssertEqual(callbacks.reconnectFailures, [err1])

        let source = session.renderSource
        var frame = TerminalRenderFrame()
        _ = source.copyFrame(into: &frame)
        XCTAssertFalse(frame.lines.isEmpty)
        let generation = frame.renderGeneration
        // reconnecting -> reconnectFailed -> reconnected restores attached with ZERO writes & screen intact
        await push(.reconnecting(attempt: 1, retryInSeconds: 2.0))
        XCTAssertEqual(session.state.link, .reconnecting(attempt: 1, retryIn: 2.0))
        XCTAssertFalse(source.copyFrame(into: &frame))
        XCTAssertFalse(frame.lines.isEmpty)
        XCTAssertEqual(frame.renderGeneration, generation)
        let err2 = AirTTYConnError(code: .routeUnavailable, message: "no route")
        await push(.reconnectFailed(err2))
        XCTAssertEqual(session.state.link, .reconnecting(attempt: 1, retryIn: 2.0))
        XCTAssertEqual(session.lastReconnectFailure, err2)
        XCTAssertEqual(callbacks.reconnectFailures, [err1, err2])

        XCTAssertFalse(source.copyFrame(into: &frame))
        XCTAssertFalse(frame.lines.isEmpty)
        await push(.reconnected)
        XCTAssertEqual(session.state.link, .attached(info))

        await push(.daemonRestarting)
        XCTAssertEqual(session.state.link, .daemonRestarting)

        let screen = await session.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 0, endCol: 80))
        XCTAssertEqual(screen, "KeepThisScreen")
        let writes = await fake.calls.filter {
            if case .write = $0 { return true }
            if case .writeImmediately = $0 { return true }
            return false
        }
        XCTAssertTrue(writes.isEmpty)

        await session.detach()
    }
}
#endif
