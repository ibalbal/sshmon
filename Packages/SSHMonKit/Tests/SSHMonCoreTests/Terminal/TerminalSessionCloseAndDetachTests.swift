#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

/// Dedicated deterministic tests for Revised Addendum 5 (`close()` host verdict machine)
/// and Revised Addendum 6 (`detach()` drain ordering & write suppression).
@MainActor
final class TerminalSessionCloseAndDetachTests: XCTestCase {
    // MARK: - Revised Addendum 5: close() host verdict state machine

    func testCloseCoalescesDuplicatesIgnoresWriteDenialHandlesCloseDenialAndRetries() async throws {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let closeRequested = expectation(description: "transport.close called once for coalesced close")
        let closeCount = OSAllocatedUnfairLock(initialState: 0)

        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-close"))],
            onDemand: { demand.signal() },
            onClose: { transport in
                let count = closeCount.withLock { c -> Int in c += 1; return c }
                if count == 1 {
                    closeRequested.fulfill()
                } else if count == 2 {
                    await transport.inject(.ended(exitCode: 0, error: nil))
                }
            }
        )
        let session = TerminalSessionCore(
            transport: fake,
            appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            initialSize: TerminalSize(cols: 80, rows: 24),
            scheduler: scheduler
        )

        session.start()
        await demand.wait(count: 2)
        await session.waitUntilParserIdle()

        // Launch two concurrent close(expecting:) calls: transport.close() returns immediately,
        // yet Core.close(expecting:) MUST stay pending and coalesce into ONE transport.close() call!
        let target = try XCTUnwrap(session.currentAttachmentIdentity)
        let closeTask1 = Task { @MainActor in await session.close(expecting: target) }
        let closeTask2 = Task { @MainActor in await session.close(expecting: target) }
        await fulfillment(of: [closeRequested], timeout: 5.0)
        await session.waitUntilParserIdle()
        XCTAssertTrue(session.isClosePending)
        XCTAssertEqual(closeCount.withLock { $0 }, 1)

        // .controlDenied(kind: .write) sets inputNotice but MUST NOT clear or settle pending close!
        await fake.inject(.controlDenied(reason: "write-blocked", kind: .write))
        await demand.wait(count: 3)
        await session.waitUntilParserIdle()
        XCTAssertEqual(session.state.inputNotice, .denied(reason: "write-blocked"))
        XCTAssertTrue(session.isClosePending)
        XCTAssertNil(session.lastCloseOutcome)

        // .controlDenied(kind: .close) clears pending close, keeps session alive, allows retry!
        await fake.inject(.controlDenied(reason: "observer", kind: .close))
        await demand.wait(count: 4)
        await session.waitUntilParserProcessed()
        await scheduler.advance(by: .milliseconds(16))
        let denied1 = await closeTask1.value
        let denied2 = await closeTask2.value
        XCTAssertEqual(denied1, .denied(reason: "observer"))
        XCTAssertEqual(denied2, .denied(reason: "observer"))

        XCTAssertFalse(session.isClosePending)
        XCTAssertEqual(session.lastCloseOutcome, .denied(reason: "observer"))
        XCTAssertEqual(session.state.inputNotice, .denied(reason: "observer"))
        if case .attached = session.state.link {
            // Session stayed alive as required
        } else {
            XCTFail("Expected session to stay .attached after close denial, got \(session.state.link)")
        }

        // Live output still parses normally after close denial
        await fake.inject(.output(makeOutputSegment("StillAlive", kind: .live, at: 0)))
        await demand.wait(count: 5)
        await session.waitUntilParserIdle()
        let line0 = await session.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 0, endCol: 80))
        XCTAssertEqual(line0, "StillAlive")

        // Second close(expecting:) sends a new transport.close() and confirms host exit (exitCode: 0, error: nil)
        let secondClose = Task { @MainActor in await session.close(expecting: target) }
        let secondOutcome = await secondClose.value
        XCTAssertEqual(secondOutcome, .confirmedHostExit(exitCode: 0))

        XCTAssertEqual(closeCount.withLock { $0 }, 2)
        XCTAssertFalse(session.isClosePending)
        XCTAssertEqual(session.lastCloseOutcome, .confirmedHostExit(exitCode: 0))
        XCTAssertEqual(session.state.link, .ended(exitCode: 0, error: nil))
    }

    func testCloseConfirmsNonZeroHostExitAndNeverConfirmsUncertainEndedOutcomes() async throws {
        // 1. Non-zero exit code with error == nil confirms host exit (e.g., SIGINT 130)
        do {
            let scheduler = ManualTerminalSessionScheduler()
            let demand = DemandLatch()
            let fake = FakeTerminalPTYTransport(
                script: [.attached(makeTestAttachedInfo())],
                onDemand: { demand.signal() },
                closeVerdicts: [[.ended(exitCode: 130, error: nil)]]
            )
            let session = TerminalSessionCore(
                transport: fake,
                appearance: makeIsolatedAppearance(),
                checkpoints: makeIsolatedCheckpointStore().store,
                checkpointing: nil,
                hostingResolver: TestHostingResolver(.localDaemon),
                opening: .new,
                initialSize: TerminalSize(cols: 80, rows: 24),
                scheduler: scheduler
            )
            session.start()
            await demand.wait(count: 2)
            await session.waitUntilParserIdle()

            let target = try XCTUnwrap(session.currentAttachmentIdentity)
            let outcome = await session.close(expecting: target)
            XCTAssertEqual(outcome, .confirmedHostExit(exitCode: 130))
            XCTAssertEqual(session.lastCloseOutcome, .confirmedHostExit(exitCode: 130))
            XCTAssertEqual(session.state.link, .ended(exitCode: 130, error: nil))
        }

        // 2. Uncertain outcomes MUST settle as .attachmentEndedWithoutConfirmedExit(error:)
        let uncertainCases: [(label: String, error: AirTTYConnError?)] = [
            ("timedOut", AirTTYConnError(code: .timedOut, message: "close timed out")),
            ("daemonUnavailable", AirTTYConnError(code: .daemonUnavailable, message: "daemon dropped")),
            ("sessionNotFound", AirTTYConnError(code: .sessionNotFound, message: "missing session")),
            ("plainNilEnded", nil)
        ]

        for testCase in uncertainCases {
            let scheduler = ManualTerminalSessionScheduler()
            let demand = DemandLatch()
            let fake = FakeTerminalPTYTransport(
                script: [.attached(makeTestAttachedInfo(sessionID: "s-\(testCase.label)"))],
                onDemand: { demand.signal() },
                closeVerdicts: [[.ended(exitCode: nil, error: testCase.error)]]
            )
            let session = TerminalSessionCore(
                transport: fake,
                appearance: makeIsolatedAppearance(),
                checkpoints: makeIsolatedCheckpointStore().store,
                checkpointing: nil,
                hostingResolver: TestHostingResolver(.localDaemon),
                opening: .new,
                initialSize: TerminalSize(cols: 80, rows: 24),
                scheduler: scheduler
            )
            session.start()
            await demand.wait(count: 2)
            await session.waitUntilParserIdle()

            let target = try XCTUnwrap(session.currentAttachmentIdentity)
            let outcome = await session.close(expecting: target)
            XCTAssertEqual(
                outcome,
                .attachmentEndedWithoutConfirmedExit(error: testCase.error),
                "Case \(testCase.label) must return unconfirmed outcome"
            )
            XCTAssertEqual(
                session.lastCloseOutcome,
                .attachmentEndedWithoutConfirmedExit(error: testCase.error),
                "Case \(testCase.label) must not be treated as confirmed host exit"
            )
            XCTAssertEqual(session.state.link, .ended(exitCode: nil, error: testCase.error))
        }
    }

    // MARK: - Revised Addendum 6: detach() order, draining scripted tail, rejecting writes/responses during drain

    func testDetachDisablesWritesDrainsAdmittedTailAndFinalInputBeforeReturning() async throws {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let detachHookEntered = expectation(description: "transport.detach called before tail drain")
        let detachGate = TestAsyncGate()
        defer { detachGate.signal() }

        let seg1 = makeOutputSegment("Initial-", kind: .live, at: 0)
        // Trailing output contains DA (\u{1b}[c) to prove automatic .send write-backs are blocked during drain!
        let segTail = makeOutputSegment("TrailingDrain\u{1b}[c", kind: .live, at: seg1.offsets.upperBound)

        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-detach")), .output(seg1)],
            onDemand: { demand.signal() },
            onDetach: { transport in
                await detachGate.wait {
                    detachHookEntered.fulfill()
                }
                await transport.inject(.output(segTail))
                await transport.inject(.input(.discarded(bytes: 7)))
                await transport.inject(.ended(exitCode: nil, error: nil))
            }
        )
        let session = TerminalSessionCore(
            transport: fake,
            appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            initialSize: TerminalSize(cols: 80, rows: 24),
            scheduler: scheduler
        )

        session.start()
        await demand.wait(count: 3)
        await session.waitUntilParserIdle()

        // Start detach(); concurrent second detach() coalesces and close(expecting:) rejects without calling transport.close()
        let target = try XCTUnwrap(session.currentAttachmentIdentity)
        let detachTask1 = Task { @MainActor in await session.detach() }
        let detachTask2 = Task { @MainActor in await session.detach() }
        await fulfillment(of: [detachHookEntered], timeout: 5.0)
        let closeWhileDetaching = Task { @MainActor in await session.close(expecting: target) }

        // While detaching/draining, send/paste/resize MUST be rejected immediately
        session.send(.text("blocked-text"))
        session.send(.bytes(Data([0x41])))
        session.paste("blocked-paste")
        session.resize(TerminalSize(cols: 100, rows: 30))

        // Release detach tail (trailing output + input(.discarded) + .ended)
        detachGate.signal()

        await detachTask1.value
        await detachTask2.value
        let closeOutcome = await closeWhileDetaching.value

        // By the time detach() returns, ALL admitted trailing bytes & final state are parsed and published!
        XCTAssertEqual(closeOutcome, .targetChanged)
        XCTAssertEqual(session.state.link, .ended(exitCode: nil, error: nil))
        XCTAssertNil(session.lastCloseOutcome)
        XCTAssertEqual(session.state.inputNotice, .discarded(bytes: 7))
        XCTAssertEqual(session.metrics.parsedOffset, segTail.offsets.upperBound)
        XCTAssertEqual(session.metrics.totalParsedBytes, segTail.offsets.upperBound)

        let line0 = await session.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 0, endCol: 80))
        XCTAssertEqual(line0, "Initial-TrailingDrain")

        let calls = await fake.calls
        XCTAssertEqual(calls.filter { $0 == .detach }.count, 1)
        let forbiddenCalls = calls.filter { call in
            switch call {
            case .write, .writeImmediately, .claimControl, .resize, .close: return true
            case .start, .reconnectNow, .detach: return false
            }
        }
        XCTAssertTrue(forbiddenCalls.isEmpty, "Unexpected transport calls during detach drain: \(forbiddenCalls)")
    }

    func testDetachPreservesScriptedDetachTailAndPublishesBeforeReturn() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let seg1 = makeOutputSegment("Head-", kind: .live, at: 0)
        let seg2 = makeOutputSegment("Tail", kind: .live, at: seg1.offsets.upperBound)
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo(sessionID: "sess-detach-tail")), .output(seg1)],
            onDemand: { demand.signal() },
            detachEvents: [.output(seg2), .input(.flushed(bytes: 4)), .ended(exitCode: nil, error: nil)]
        )
        let session = TerminalSessionCore(
            transport: fake,
            appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            initialSize: TerminalSize(cols: 80, rows: 24),
            scheduler: scheduler
        )

        session.start()
        await demand.wait(count: 3)
        await session.waitUntilParserIdle()

        await session.detach()

        XCTAssertEqual(session.state.link, .ended(exitCode: nil, error: nil))
        XCTAssertEqual(session.metrics.parsedOffset, seg2.offsets.upperBound)
        let line0 = await session.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 0, endCol: 80))
        XCTAssertEqual(line0, "Head-Tail")
    }
}
#endif
