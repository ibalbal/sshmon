#if DEBUG
import XCTest
import SwiftTerm
@testable import SSHMonCore

@MainActor
final class TerminalSessionB1aTests: XCTestCase {
    private let observer = AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "Mac")
    private let shared = AirTTYPTYControlState(role: .observer, writeMode: "shared")
    private let controller = AirTTYPTYControlState(role: .controller, writeMode: "exclusive")

    func testR3AdmissionAcrossHandoff() {
        let gate = TerminalSessionInputGate()
        func apply(_ event: AirTTYTerminalEvent) {
            gate.observeDeliveredEvent(event)
            gate.observeParsedEvent(event)
        }
        apply(.attached(makeTestAttachedInfo()))
        XCTAssertNil(gate.captureParsed(.user))
        XCTAssertNil(gate.captureParsed(.reply(generation: 1)))
        apply(.controlChanged(observer))
        XCTAssertNil(gate.captureParsed(.user))
        XCTAssertNil(gate.captureParsed(.reply(generation: 1)))
        gate.observeDeliveredEvent(.controlChanged(shared))
        XCTAssertNil(gate.captureParsed(.user))
        gate.observeParsedEvent(.controlChanged(shared))
        XCTAssertNotNil(gate.captureParsed(.user))
        XCTAssertNotNil(gate.captureParsed(.reply(generation: 1)))
        apply(.reconnecting(attempt: 1, retryInSeconds: 1))
        XCTAssertNotNil(gate.captureParsed(.user))
        XCTAssertNil(gate.captureParsed(.reply(generation: 1)))
    }

    func testTerminalSessionInputAdmissionDesignatedSessionLifecycle() throws {
        let admission = TerminalSessionInputAdmission()
        let info = makeTestAttachedInfo(sessionID: "sess-1", ptySessionID: "pty-1", shellGeneration: 1)
        // Before initial .controlChanged, both interactive and designated writes are rejected.
        admission.observe(.attached(info))
        XCTAssertNil(admission.admit(Data("a".utf8)))
        XCTAssertNil(admission.admit(Data("b".utf8), forSessionID: "sess-1"))
        // Exclusive observer remains non-writable.
        admission.observe(.controlChanged(observer))
        XCTAssertNil(admission.admit(Data("a".utf8)))
        XCTAssertNil(admission.admit(Data("b".utf8), forSessionID: "sess-1"))
        // Controller (and shared observer) admits matching designated session and rejects mismatch.
        admission.observe(.controlChanged(controller))
        let admitted = try XCTUnwrap(admission.admit(Data("ok".utf8), forSessionID: "sess-1"))
        XCTAssertTrue(admitted.token.isCurrent())
        XCTAssertNil(admission.admit(Data("wrong".utf8), forSessionID: "sess-2"))
        // Reconnecting invalidates earlier immediate tokens and blocks new designated writes while keeping user Q40 open.
        admission.observe(.reconnecting(attempt: 1, retryInSeconds: 1))
        XCTAssertFalse(admitted.token.isCurrent())
        XCTAssertNil(admission.admit(Data("offline".utf8), forSessionID: "sess-1"))
        XCTAssertNotNil(admission.admit(Data("q40".utf8)))
        // Reconnected restores designated session delivery.
        admission.observe(.reconnected)
        let recovered = try XCTUnwrap(admission.admit(Data("back".utf8), forSessionID: "sess-1"))
        XCTAssertTrue(recovered.token.isCurrent())
        // Shell replacement invalidates prior tokens and advances generation for new admissions.
        admission.observe(.shellReplaced(generation: 2))
        XCTAssertFalse(recovered.token.isCurrent())
        let gen2 = try XCTUnwrap(admission.admit(Data("g2".utf8), forSessionID: "sess-1"))
        XCTAssertEqual(gen2.token.generation, 2)
        // Ended closes admission permanently.
        admission.observe(.ended(exitCode: 0, error: nil))
        XCTAssertFalse(gen2.token.isCurrent())
        XCTAssertNil(admission.admit(Data("after".utf8), forSessionID: "sess-1"))
    }

    private final class Fixture {
        let demand = DemandLatch()
        let recorder = CountingProbePlugin.Recorder()
        let fake: FakeTerminalPTYTransport
        let core: TerminalSessionCore
        var count = 1

        @MainActor init(claim: (@Sendable () async throws -> Bool)? = nil) {
            let fake = FakeTerminalPTYTransport(onDemand: { [demand] in demand.signal() })
            self.fake = fake
            core = TerminalSessionCore(
                transport: TransportSpy(fake: fake, claim: claim), appearance: makeIsolatedAppearance(),
                checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
                hostingResolver: TestHostingResolver(.localDaemon), plugins: [CountingProbePlugin(recorder: recorder)],
                initialSize: .init(cols: 80, rows: 24), scheduler: ManualTerminalSessionScheduler()
            )
        }

        @MainActor func feed(_ events: AirTTYTerminalEvent...) async {
            for event in events { await fake.inject(event) }
            count += events.count
            await demand.wait(count: count)
            await core.waitUntilParserIdle()
        }
    }

    func testR3DaemonRestartQueuesOnlyUserInput() async throws {
        let f = Fixture()
        f.core.start()
        await f.feed(.attached(makeTestAttachedInfo()), .controlChanged(controller))
        let oldTarget = try XCTUnwrap(f.core.writeTarget)
        await f.feed(.daemonRestarting)
        XCTAssertNil(f.core.writeTarget)
        XCTAssertNil(f.core.driver.inputGate.captureParsed(.reply(generation: 1)))
        let result = await f.core.deliver(.text("business"), to: oldTarget)
        XCTAssertEqual(result, .rejected(.notAttached))
        f.core.send(.text("queued"))
        await f.core.waitUntilParserIdle()
        let writes = await f.fake.acceptedWrites
        XCTAssertEqual(writes, [Data("queued".utf8)])
        await f.feed(.input(.discarded(bytes: 6)), .attached(makeTestAttachedInfo()), .controlChanged(controller))
        XCTAssertEqual(f.core.recentFeedbackEvents.map(\.kind), [.inputNotice(.discarded(bytes: 6))])
        let after = await f.fake.acceptedWrites
        XCTAssertEqual(after, writes)
        await f.core.detach()
    }

    func testR1LiveModeAndEmptyKey() async {
        let f = Fixture()
        f.core.start()
        await f.feed(.attached(makeTestAttachedInfo()), .controlChanged(controller))
        let up = TerminalInput.key(.init(key: .functional(.up)))
        f.core.send(up)
        await f.core.waitUntilParserIdle()
        let driver = f.core.driver
        driver.parserQueue.suspend()
        driver.parserQueue.async {
            _ = driver.stateGuard.feed(Array("\u{1b}[?1h".utf8)[...])
        }
        f.core.send(up)
        f.core.send(.key(.init(key: .none, text: "中", textKind: .composing)))
        f.core.send(.key(.init(key: .none, text: "中文", textKind: .imeCommitted)))
        driver.parserQueue.resume()
        await f.core.waitUntilParserIdle()
        let writes = await f.fake.acceptedWrites
        XCTAssertEqual(writes, ["\u{1b}[A", "\u{1b}OA", "中文"].map { Data($0.utf8) })
        XCTAssertEqual(f.recorder.userInputs.count, 3)
        await f.core.detach()
    }

    func testR4ExplicitOnly() async {
        let f = Fixture()
        let before = await f.core.requestControl()
        XCTAssertEqual(before, .unavailable)
        f.core.start()
        await f.feed(.attached(makeTestAttachedInfo()))
        let unknown = await f.core.requestControl()
        XCTAssertEqual(unknown, .unavailable)
        await f.feed(.controlChanged(observer))
        f.core.send(.text("x"))
        f.core.resize(.init(cols: 91, rows: 33))
        await f.core.waitUntilParserIdle()
        let sent = await f.core.requestControl()
        XCTAssertEqual(sent, .submitted)
        XCTAssertTrue(f.core.isRequestingControl)
        XCTAssertFalse(f.core.state.canWrite)
        await f.feed(.controlChanged(controller))
        XCTAssertFalse(f.core.isRequestingControl)
        let already = await f.core.requestControl()
        XCTAssertEqual(already, .alreadyController)
        let calls = await f.fake.calls.filter { if case .claimControl = $0 { true } else { false } }
        XCTAssertEqual(calls, [.claimControl("sess-1", 1, .init(cols: 91, rows: 33))])
        await f.core.detach()
        let ended = await f.core.requestControl()
        XCTAssertEqual(ended, .unavailable)
    }

    func testR3PermissionMatrixAndNotices() async throws {
        for role in [nil, observer, shared, controller] {
            let f = Fixture()
            f.core.start()
            await f.feed(.attached(makeTestAttachedInfo()))
            if let role { await f.feed(.controlChanged(role)) }
            let allowed = role == shared || role == controller
            XCTAssertEqual(f.core.state.canWrite, allowed)
            XCTAssertEqual(f.core.state.writeMode, role?.writeMode)
            XCTAssertEqual(f.core.state.controllerDeviceName, role?.controllerDeviceName)
            f.core.send(.text("t"))
            f.core.send(.key(.init(key: .functional(.up))))
            f.core.send(.bytes(Data([1])))
            f.core.paste("p")
            await f.core.waitUntilParserIdle()
            await f.feed(.output(makeOutputSegment("\u{1b}[6n", at: 0)))
            let calls = await f.fake.calls
            let writes = calls.filter { if case .write = $0 { true } else { false } }
            let replies = calls.filter { if case .writeImmediately = $0 { true } else { false } }
            XCTAssertEqual(writes.count, allowed ? 4 : 0)
            XCTAssertEqual(replies.count, allowed ? 1 : 0)
            XCTAssertEqual(f.recorder.userInputs.count, writes.count)
            XCTAssertEqual(f.core.recentFeedbackEvents.compactMap {
                if case .inputNotice(.denied) = $0.kind { return $0.count }
                return nil
            }, allowed ? [] : [UInt64(4)])
            XCTAssertFalse(calls.contains { if case .claimControl = $0 { true } else { false } })
            await f.feed(.input(.queued(totalBytes: 10)), .input(.flushed(bytes: 3)),
                         .input(.discarded(bytes: 2)), .input(.discarded(bytes: 5)))
            XCTAssertEqual(f.core.state.pendingInputBytes, 0)
            XCTAssertEqual(f.core.recentFeedbackEvents.filter {
                $0.kind == .inputNotice(.discarded(bytes: 7))
            }.map(\.count), [2])
            if role == shared {
                await f.fake.enqueueCloseVerdict([.controlDenied(reason: "owner", kind: .close)])
                let target = try XCTUnwrap(f.core.currentAttachmentIdentity)
                let close = Task { await f.core.close(expecting: target) }
                await f.demand.wait(count: f.count + 1)
                let unavailable = await f.core.requestControl()
                XCTAssertEqual(unavailable, .unavailable)
                await f.core.waitUntilParserIdle()
                let outcome = await close.value
                XCTAssertEqual(outcome, .denied(reason: "owner"))
                XCTAssertEqual(f.core.lastCloseOutcome, .denied(reason: "owner"))
            }
            await f.core.detach()
        }
    }

    func testR4FailureAndSupersession() async {
        let error = AirTTYConnError(code: .policyDenied, message: "test")
        for failed in [true, false] {
            let f = Fixture {
                if failed { throw error }
                return false
            }
            f.core.start()
            await f.feed(.attached(makeTestAttachedInfo()), .controlChanged(shared))
            let result = await f.core.requestControl()
            XCTAssertEqual(result, failed ? .failed(error) : .superseded)
            XCTAssertFalse(f.core.isRequestingControl)
            await f.core.detach()
        }
    }

    func testR4CoalescesAndFencesLateResults() async throws {
        for event in [AirTTYTerminalEvent.shellReplaced(generation: 2),
                      .attached(makeTestAttachedInfo()), .ended(exitCode: 0, error: nil),
                      .controlDenied(reason: "write", kind: .write)] {
            let entered = TestAsyncGate(), release = TestAsyncGate(), joined = TestAsyncGate()
            let f = Fixture {
                await release.wait { entered.signal() }
                return true
            }
            f.core.start()
            await f.feed(.attached(makeTestAttachedInfo()), .controlChanged(observer))
            let target = try XCTUnwrap(f.core.currentAttachmentIdentity)
            let first = Task { await f.core.requestControl() }
            await entered.wait()
            let second = Task { @MainActor in
                joined.signal()
                return await f.core.requestControl()
            }
            await joined.wait()
            var expected = TerminalControlRequestResult.superseded
            switch event {
            case .ended:
                _ = await f.core.close(expecting: target)
            case .attached:
                await f.feed(event, .controlChanged(observer))
            case .controlDenied:
                await f.feed(event)
                expected = .submitted
            default:
                await f.feed(event)
            }
            release.signal()
            let results = await [first.value, second.value]
            XCTAssertEqual(results, [expected, expected])
            let calls = await f.fake.calls.filter { if case .claimControl = $0 { true } else { false } }
            XCTAssertEqual(calls.count, 1)
            XCTAssertFalse(f.core.isRequestingControl)
            await f.core.detach()
        }
    }

    func testR1RevokedKeysReportEncodedBytesOnly() async {
        let f = Fixture()
        f.core.start()
        await f.feed(.attached(makeTestAttachedInfo()), .controlChanged(controller))
        let queue = f.core.driver.parserQueue
        queue.suspend()
        f.core.send(.key(.init(key: .functional(.up))))
        f.core.send(.key(.init(key: .functional(.up), eventType: .release)))
        await f.fake.inject(.controlChanged(observer))
        f.count += 1
        await f.demand.wait(count: f.count)
        queue.resume()
        await f.core.waitUntilParserIdle()
        XCTAssertEqual(f.core.state.inputNotice, .discarded(bytes: 3))
        f.core.send(.key(.init(key: .none, text: "中", textKind: .composing)))
        await f.core.waitUntilParserIdle()
        XCTAssertEqual(f.core.recentFeedbackEvents.map(\.kind), [.inputNotice(.discarded(bytes: 3))])
        XCTAssertTrue(f.recorder.userInputs.isEmpty)
        await f.core.detach()
    }

    func testR3HandoffAndLateReply() async throws {
        let f = Fixture()
        f.core.start()
        await f.feed(.attached(makeTestAttachedInfo()), .controlChanged(controller))
        let gate = f.core.driver.inputGate
        let old = try XCTUnwrap(gate.captureParsed(.reply(generation: 1)))
        let user = try XCTUnwrap(gate.captureParsed(.user))
        await f.feed(.reconnecting(attempt: 1, retryInSeconds: 1), .reconnected)
        XCTAssertFalse(gate.token(for: old).isCurrent())
        XCTAssertTrue(gate.token(for: user).isCurrent())
        f.core.driver.parserQueue.suspend()
        await f.fake.inject(.attached(makeTestAttachedInfo()))
        await f.fake.inject(.controlChanged(shared))
        f.count += 2
        await f.demand.wait(count: f.count)
        f.core.send(.text("x"))
        f.core.paste("p")
        f.core.send(.bytes(Data([1])))
        f.core.send(.key(.init(key: .functional(.home))))
        let result = await f.core.requestControl()
        XCTAssertEqual(result, .unavailable)
        XCTAssertNil(gate.captureParsed(.reply(generation: 1)))
        f.core.driver.parserQueue.resume()
        await f.core.waitUntilParserIdle()
        XCTAssertFalse(gate.token(for: user).isCurrent())
        XCTAssertEqual(f.core.recentFeedbackEvents.map(\.count), [4])
        let writes = await f.fake.acceptedWrites
        XCTAssertTrue(writes.isEmpty)
        await f.core.detach()
    }

    func testPublishedInputEmptyOrExpandedOverBudgetDoesNotFollow() async {
        let f = Fixture()
        f.core.start()
        await f.feed(.attached(makeTestAttachedInfo()), .controlChanged(controller),
                     .output(makeOutputSegment((1...35).map(String.init).joined(separator: "\r\n"), at: 0)))
        f.core.scroll(.toLine(0))
        XCTAssertTrue(f.core.state.scroll.isUserScrolling)
        f.core.send(.key(.init(key: .none)))
        f.core.paste("\u{1b}[200~\u{1b}[201~")
        await f.core.waitUntilParserIdle()
        XCTAssertTrue(f.recorder.userInputs.isEmpty)
        XCTAssertTrue(f.core.state.scroll.isUserScrolling)
        f.core.driver.parserQueue.suspend()
        f.core.send(.key(.init(key: .functional(.up))))
        f.core.send(.bytes(Data(repeating: 1, count: 65_535)))
        f.core.driver.parserQueue.resume()
        await f.core.waitUntilParserIdle()
        XCTAssertEqual(f.core.state.inputNotice, .queueFull(bytes: 3))
        XCTAssertTrue(f.core.state.scroll.isUserScrolling)
        XCTAssertEqual(f.recorder.userInputs.count, 1)
        await f.core.detach()
    }

    func testR1KeyExpansionUsesSharedBudgetAndIdlePasteStillFits() async {
        let f = Fixture()
        f.core.start()
        await f.feed(.attached(makeTestAttachedInfo()), .controlChanged(controller))
        let large = String(repeating: "a", count: 65_537)
        f.core.paste(large)
        await f.core.waitUntilParserIdle()
        let driver = f.core.driver
        driver.parserQueue.suspend()
        f.core.send(.key(.init(key: .functional(.up))))
        f.core.send(.bytes(Data(repeating: 1, count: 65_535)))
        driver.parserQueue.resume()
        await f.core.waitUntilParserIdle()
        let writes = await f.fake.acceptedWrites
        XCTAssertEqual(writes.map(\.count), [65_537, 65_535])
        XCTAssertEqual(f.core.state.inputNotice, .queueFull(bytes: 3))
        XCTAssertEqual(f.recorder.userInputs.count, 2)
        await f.core.detach()
    }

    func testR4WaitingEndsOnRefusalWithoutGrant() async {
        let f = Fixture()
        f.core.start()
        await f.feed(.attached(makeTestAttachedInfo()), .controlChanged(observer), .replayEnded(at: 0))
        let request = await f.core.requestControl()
        XCTAssertEqual(request, .submitted)
        XCTAssertTrue(f.core.isRequestingControl)
        await f.feed(.controlDenied(reason: "observer", kind: .write))
        XCTAssertFalse(f.core.isRequestingControl)
        XCTAssertFalse(f.core.state.canWrite)
        XCTAssertNil(f.core.lastCloseOutcome)
        await f.core.detach()
    }

    func testR1FinalBarrierSettlesPendingKeysOnce() async throws {
        let f = Fixture()
        f.core.start()
        await f.feed(.attached(makeTestAttachedInfo()), .controlChanged(controller))
        let target = try XCTUnwrap(f.core.currentAttachmentIdentity)
        let writes = f.core.driver.writer.writes
        XCTAssertNotNil(writes.reserve(.key(.init(key: .functional(.up))), source: f.core.inputSource))
        XCTAssertNotNil(writes.reserve(.key(.init(key: .functional(.up), eventType: .release)), source: f.core.inputSource))
        let outcome = await f.core.close(expecting: target)
        XCTAssertEqual(outcome, .confirmedHostExit(exitCode: 0))
        XCTAssertEqual(f.core.recentFeedbackEvents.compactMap {
            if case .inputNotice(let notice) = $0.kind { return notice }
            return nil
        }, [TerminalInputNotice.discarded(bytes: 3)])
        XCTAssertTrue(writes.finalKeyIDs.isEmpty)
    }
}
#endif
