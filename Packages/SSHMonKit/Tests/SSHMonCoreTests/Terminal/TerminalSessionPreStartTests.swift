#if DEBUG
import Foundation
import XCTest
import SSHMonTestSupport
@testable import SSHMonCore

@MainActor
final class TerminalSessionPreStartTests: XCTestCase {
    func testDetachBeforeFirstFrame() async throws { try await checkFeedback(close: false) }
    func testCloseBeforeFirstFrame() async throws { try await checkFeedback(close: true) }

    func testDelayedOpenReportsEarlyInput() async throws {
        try await withAttachmentServer { server in
            await server.enqueue(scriptEvents, .stream(epoch: "early", try AttachmentWireFixture.sseSnapshot(epoch: "early")))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "early", ticket: "early"))
            let head = try AttachmentWireFixture.sessionFrame() + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=early", .upgrade(head, allowClientDisconnect: true))
            let parked = ConnectionScriptGate(), release = ConnectionScriptGate(), ready = ConnectionScriptGate()
            defer { release.release() }
            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(.init(onBeforeAdopt: { parked.release(); try? await release.wait() }))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            attachment.setL2BufferHooks(.init(onDequeue: { if $0.dequeueCount >= 3 { ready.release() } }))
            let session = TerminalSessionCore(
                transport: attachment, appearance: makeIsolatedAppearance(),
                checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
                hostingResolver: TestHostingResolver(.localDaemon),
                initialSize: connectionTestSize, scheduler: ManualTerminalSessionScheduler()
            )
            session.send(.text("early"))
            session.driver.parserQueue.sync {}
            session.start()
            try await parked.wait("before installation")
            await attachment.write(Data([0]), token: attachment.testToken(nil))
            XCTAssertEqual(attachment.l2BufferMetrics().enqueueCount, 1, "missing handle must report discard")
            release.release()
            try await ready.wait("header")
            await session.waitUntilParserIdle()
            // Core aggregates the 1-byte direct rejection and the 5 pre-start bytes.
            let dropped = session.recentFeedbackEvents.compactMap { event -> Int? in
                guard case .inputNotice(.discarded(let bytes)) = event.kind else { return nil }
                return bytes
            }
            XCTAssertEqual(dropped.reduce(0, +), 6)
            await session.detach()
        }
    }

    func testQueuedInputWaitsForHandle() async {
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let session = TerminalSessionCore(
            transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            initialSize: .init(cols: 80, rows: 24), scheduler: ManualTerminalSessionScheduler()
        )
        session.send(.text("a"))
        session.paste("b")
        session.driver.parserQueue.sync {}
        let before = await fake.calls
        XCTAssertTrue(before.isEmpty)
        session.start()
        await demand.wait(count: 1)
        let opening = await fake.calls
        XCTAssertEqual(opening, [.start(.new)])
        await fake.inject(.attached(makeTestAttachedInfo()))
        await demand.wait(count: 2)
        await session.waitUntilParserIdle()
        let after = await fake.calls
        XCTAssertEqual(after, [.start(.new)])
        XCTAssertEqual(session.state.inputNotice, .discarded(bytes: 2))
        await session.detach()
    }

    private func checkFeedback(close: Bool) async throws {
        let fake = FakeTerminalPTYTransport()
        let session = TerminalSessionCore(
            transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            initialSize: .init(cols: 80, rows: 24), scheduler: ManualTerminalSessionScheduler()
        )
        // Withhold the normal wakeup so only final publication can deliver the notices.
        if close {
            let foreignID = try await makeProbeAttachmentIdentity()
            session.driver.writer.writes.onNoticesPending {}
            session.paste(String(repeating: "x", count: 65_536))
            session.send(.text("y"))
            let closeOutcome = await session.close(expecting: foreignID)
            XCTAssertEqual(closeOutcome, .targetChanged)
            XCTAssertFalse(session.isEnded)
            let callsAfterClose = await fake.calls
            XCTAssertTrue(callsAfterClose.isEmpty)
            await session.detach()
        } else {
            session.send(.bytes(Data(repeating: 120, count: 65_536)))
            session.paste("y")
            await session.detach()
        }
        let notices = session.recentFeedbackEvents.compactMap { event -> TerminalInputNotice? in
            guard case .inputNotice(let notice) = event.kind else { return nil }
            XCTAssertEqual(event.count, 1)
            return notice
        }
        XCTAssertEqual(notices, [.queueFull(bytes: 1), .discarded(bytes: 65_536)])
        XCTAssertEqual(session.state.inputNotice, .discarded(bytes: 65_536))
        XCTAssertEqual(session.state.link, .ended(exitCode: nil, error: nil))
        let calls = await fake.calls
        XCTAssertEqual(calls, [.detach])
    }
}
#endif
