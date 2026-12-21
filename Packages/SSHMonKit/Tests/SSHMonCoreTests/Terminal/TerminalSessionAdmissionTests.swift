#if DEBUG
import Foundation
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalSessionAdmissionTests: XCTestCase {
    private struct Fixture {
        let session: TerminalSessionCore
        let fake: FakeTerminalPTYTransport
        let demand: DemandLatch
        let release: TestAsyncGate
        let recorder: CountingProbePlugin.Recorder

        @MainActor
        func finishWrites() async -> [Data] {
            release.signal()
            await session.waitUntilParserIdle()
            return await fake.calls.compactMap {
                if case .write(let data, _) = $0 { return data }
                return nil
            }
        }

        @MainActor
        var notices: [TerminalInputNotice] {
            session.recentFeedbackEvents.compactMap {
                if case .inputNotice(let notice) = $0.kind { return notice }
                return nil
            }
        }
    }

    private func blockedWriter(
        writeMode: String = "exclusive",
        callbacks: TerminalSessionPlatformCallbacks = .init()
    ) async -> Fixture {
        let demand = DemandLatch()
        let release = TestAsyncGate()
        let entered = TestAsyncGate()
        let recorder = CountingProbePlugin.Recorder()
        let fake = FakeTerminalPTYTransport(
            script: [.attached(makeTestAttachedInfo()), .controlChanged(.init(
                role: .controller, writeMode: writeMode, controllerDeviceName: "Mac", controlLease: "lease"
            ))],
            onDemand: { demand.signal() }
        )
        let transport = BlockingWriteTransport(fake: fake) { _ in
            await release.wait { entered.signal() }
        }
        let session = TerminalSessionCore(
            transport: transport, appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            plugins: [CountingProbePlugin(recorder: recorder)], initialSize: .init(cols: 80, rows: 24),
            platformCallbacks: callbacks, scheduler: ManualTerminalSessionScheduler()
        )
        session.start()
        await demand.wait(count: 3)
        await session.waitUntilParserIdle()
        session.send(.text("first"))
        await entered.wait()
        return Fixture(session: session, fake: fake, demand: demand, release: release, recorder: recorder)
    }

    private func parserBarrier(_ session: TerminalSessionCore) async {
        _ = await session.screenText(range: .init(startRow: 0, startCol: 0, endRow: 0, endCol: 1))
    }

    func testSharedHandoffPreservesQueuedInputUntilParserCatchesUp() async throws {
        try await checkSharedHandoff(finishBeforeParsing: false)
    }

    func testSharedHandoffWritesBothInputsBeforeParsing() async throws {
        try await checkSharedHandoff(finishBeforeParsing: true)
    }

    private func checkSharedHandoff(finishBeforeParsing: Bool) async throws {
        let fixture = await blockedWriter(writeMode: "shared")
        let session = fixture.session
        let gate = session.driver.inputGate
        let admission = try XCTUnwrap(gate.currentAdmissionSnapshot().capture(.user, from: session.publishedInputStamp))
        session.send(.text("second"))
        await parserBarrier(session)
        XCTAssertEqual(fixture.recorder.userInputs.count, 2)

        session.driver.parserQueue.suspend()
        await fixture.fake.inject(.controlChanged(.init(role: .observer, writeMode: "shared")))
        await fixture.demand.wait(count: 4)
        XCTAssertNil(gate.currentAdmissionSnapshot().validate(admission))
        XCTAssertTrue(gate.token(for: admission).isCurrent())
        if finishBeforeParsing {
            let drained = expectation(description: "both writes finish while parser remains suspended")
            fixture.release.signal()
            Task {
                await session.driver.writer.drain()
                drained.fulfill()
            }
            let result = await XCTWaiter.fulfillment(of: [drained], timeout: 3)
            XCTAssertEqual(result, .completed)
            let accepted = await fixture.fake.acceptedWrites
            XCTAssertEqual(accepted, ["first", "second"].map { Data($0.utf8) })
        }
        session.driver.parserQueue.resume()
        await session.coalescer.waitUntilDrained()
        XCTAssertNil(gate.currentAdmissionSnapshot().validate(admission))

        let writes = await fixture.finishWrites()
        let accepted = await fixture.fake.acceptedWrites
        XCTAssertEqual(writes, ["first", "second"].map { Data($0.utf8) })
        XCTAssertEqual(accepted, writes)
        XCTAssertTrue(fixture.notices.isEmpty)
        await session.detach()
    }

    func testFullRingReportsEveryRejectedByteAndOnlySignalsAcceptedInputs() async {
        let fixture = await blockedWriter()
        for _ in 0..<300 { fixture.session.send(.text("x")) }
        await parserBarrier(fixture.session)
        let writes = await fixture.finishWrites()
        XCTAssertEqual(writes.count, 129)
        XCTAssertEqual(fixture.recorder.userInputs.count, writes.count)
        XCTAssertEqual(fixture.notices, [.queueFull(bytes: 172)])
        XCTAssertEqual(fixture.session.feedbackSequence, 172)
        await fixture.session.detach()
    }

    func testOversizedPasteWhileBusyIsRejectedWholeWithNotice() async {
        let fixture = await blockedWriter()
        let bytes = 65_537
        fixture.session.paste(String(repeating: "a", count: bytes))
        await parserBarrier(fixture.session)
        let writes = await fixture.finishWrites()
        XCTAssertEqual(writes, [Data("first".utf8)])
        XCTAssertEqual(fixture.recorder.userInputs.count, 1)
        XCTAssertEqual(fixture.notices, [.queueFull(bytes: bytes)])
        XCTAssertEqual(fixture.session.state.inputNotice, .queueFull(bytes: bytes))
        await fixture.session.detach()
    }

    func testInvalidationCombinesStaleWritesIntoOneDiscardNotice() async {
        for event in [
            AirTTYTerminalEvent.shellReplaced(generation: 2),
            .attached(makeTestAttachedInfo(sessionID: "s2", ptySessionID: "pty-2", replacedSession: true)),
            .controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: "iPad"))
        ] {
            let fixture = await blockedWriter()
            fixture.session.send(.text("ab"))
            fixture.session.paste("xyz")
            await parserBarrier(fixture.session)
            await fixture.fake.inject(event)
            await fixture.demand.wait(count: 4)
            let writes = await fixture.finishWrites()
            XCTAssertEqual(writes, [Data("first".utf8)])
            await fixture.demand.wait(count: 5)
            await fixture.session.waitUntilParserIdle()
            let rejected = await fixture.fake.discardedWrites
            XCTAssertEqual(rejected, [5], "Connection rejects first once, Core purges ab + xyz")
            XCTAssertEqual(fixture.notices, [.discarded(bytes: 10)])
            let discarded = fixture.session.recentFeedbackEvents.filter { $0.kind == .inputNotice(.discarded(bytes: 10)) }
            XCTAssertEqual(discarded.map(\.count), [2])
            let accepted = await fixture.fake.acceptedWrites
            XCTAssertTrue(accepted.isEmpty)
            await fixture.session.detach()
        }
    }

    func testBlockedParserSharesBudgetWithAlreadyQueuedWritesBeforeInvalidation() async {
        let entered = TestAsyncGate()
        let resumeParser = DispatchSemaphore(value: 0)
        let fixture = await blockedWriter(callbacks: .init(notification: { _, _ in
            entered.signal()
            XCTAssertEqual(resumeParser.wait(timeout: .now() + 10), .success)
        }))
        fixture.session.send(.bytes(Data(repeating: 0x41, count: 65_530)))
        await parserBarrier(fixture.session)
        await fixture.fake.inject(.output(makeOutputSegment("\u{1b}]9;pause\u{7}", at: 0)))
        await entered.wait()
        fixture.session.paste("1234")
        fixture.session.send(.text("56"))
        fixture.session.send(.text("789"))
        await fixture.fake.inject(.shellReplaced(generation: 2))
        await fixture.demand.wait(count: 5)
        resumeParser.signal()
        let writes = await fixture.finishWrites()
        XCTAssertEqual(writes, [Data("first".utf8)])
        XCTAssertEqual(fixture.recorder.userInputs.count, 2)
        await fixture.demand.wait(count: 6)
        await fixture.session.waitUntilParserIdle()
        XCTAssertEqual(fixture.notices, [.queueFull(bytes: 3), .discarded(bytes: 65_541)])
        XCTAssertEqual(fixture.session.feedbackSequence, 4, "queue full, purged queue, discarded first write, replacement")
        await fixture.session.detach()
    }
}
#endif
