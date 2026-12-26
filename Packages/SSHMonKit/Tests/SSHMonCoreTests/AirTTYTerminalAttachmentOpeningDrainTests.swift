import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

final class AirTTYTerminalAttachmentOpeningDrainTests: XCTestCase {
    private static let upgrade = AirTTYConnError(
        code: .upgradeRequired, message: "Upgrade while opening", retryable: false, stage: .channel,
        upgrade: AirTTYUpgrade(target: .localNetd, requiredVersion: "2.0")
    )

    func testDetachWithFullL2SettlesQueuedInputBeforeAndAfterAdoption() async throws {
        for stage in [DetachStage.waiting, .adopted] {
            try await withAttachmentServer { server in
                let (attachment, stream) = try await detachWithFullL2(server, stage: stage)
                defer { withExtendedLifetime(attachment) {} }
                let puller = TerminalEventPuller(stream)
                let limit = AirTTYStreamBudget.l2MaxEvents
                let total = stage == .adopted ? limit : limit + 1
                let events = try await puller.drainAll("queued notices and final disposition")
                let queued = (1...total).map { AirTTYTerminalEvent.input(.queued(totalBytes: $0)) }
                XCTAssertEqual(events, queued + [.input(.discarded(bytes: total)), .ended(exitCode: nil, error: nil)])
            }
        }
    }

    func testDetachWithFullL2DrainsAfterReleasingAttachment() async throws {
        try await withAttachmentServer { server in
            let detached = try await releaseAfterDetach(server)
            let puller = TerminalEventPuller(try XCTUnwrap(detached.events))
            let total = AirTTYStreamBudget.l2MaxEvents + 1
            for i in 1...2 { try await puller.expect(.input(.queued(totalBytes: i)), "make room for final feedback") }
            // The last queued notice and the discard now fit. Leave the rest in L2
            // until the producer exits, so it cannot keep the queue alive for us.
            try await detached.waitForForwarder()
            XCTAssertFalse(detached.aborted.isOpened)
            let remaining = try await puller.drainAll("detached feedback through end of stream")
            let queued = (3...total).map { AirTTYTerminalEvent.input(.queued(totalBytes: $0)) }
            XCTAssertEqual(remaining, queued + [.input(.discarded(bytes: total)), .ended(exitCode: nil, error: nil)])
            try await detached.expectReleased()
        }
    }

    func testDetachWithFullL2CancelsAfterReleasingAttachment() async throws {
        try await withAttachmentServer { server in
            let detached = try await releaseAfterDetach(server)
            let events = try XCTUnwrap(detached.events)
            defer { withExtendedLifetime(events) {} }
            XCTAssertFalse(detached.aborted.isOpened)
            let hold = ConnectionScriptGate()
            let consumer = Task {
                var iterator = events.makeAsyncIterator()
                do { try await hold.wait() } catch is CancellationError {}
                return await iterator.next()
            }
            consumer.cancel()
            let next = try await withAirTTYTestDeadline("cancelled iteration", unblock: { hold.release() }) {
                try await consumer.value
            }
            XCTAssertNil(next)
            try await detached.expectAbandoned()
        }
    }

    func testDetachWithFullL2DropsStreamAfterReleasingAttachment() async throws {
        try await withAttachmentServer { server in
            var detached = try await releaseAfterDetach(server)
            XCTAssertFalse(detached.aborted.isOpened)
            detached.events = nil
            try await detached.expectAbandoned()
        }
    }

    func testDetachWithFullL2WhileReplacementWaitsForOldDiscard() async throws {
        for drop in [false, true] {
            try await withAttachmentServer { server in
                var detached = try await releaseAfterDetach(server, stage: .replaced)
                XCTAssertFalse(detached.aborted.isOpened)
                if drop {
                    detached.events = nil
                    try await detached.expectAbandoned()
                } else {
                    let puller = TerminalEventPuller(try XCTUnwrap(detached.events))
                    let events = try await puller.drainAll("old discard before replacement ends")
                    let total = AirTTYStreamBudget.l2MaxEvents
                    let queued = (1...total).map { AirTTYTerminalEvent.input(.queued(totalBytes: $0)) }
                    XCTAssertEqual(events, queued + [.input(.discarded(bytes: total)), .ended(exitCode: nil, error: nil)])
                    try await detached.expectReleased()
                }
            }
        }
    }

    private struct DetachedEvents {
        weak var attachment: AirTTYTerminalAttachment?
        var events: AsyncStream<AirTTYTerminalEvent>?
        let forwarder: Task<Void, Never>
        let aborted: ConnectionScriptGate
        let released: ConnectionScriptGate

        func waitForForwarder() async throws {
            try await withAirTTYTestDeadline("feedback forwarder exits", unblock: { forwarder.cancel() }) {
                await forwarder.value
            }
        }

        func expectReleased() async throws {
            try await released.wait("attachment deinit")
            XCTAssertNil(attachment)
        }

        func expectAbandoned() async throws {
            try await waitForForwarder()
            try await aborted.wait("L2 abort releases all producers")
            try await expectReleased()
        }
    }

    private final class ReleaseSignal: Sendable {
        let gate: ConnectionScriptGate
        init(_ gate: ConnectionScriptGate) { self.gate = gate }
        deinit { gate.release() }
    }

    private enum DetachStage { case waiting, adopted, replaced }

    private func releaseAfterDetach(
        _ server: ConnectionSocketScript, stage: DetachStage = .waiting
    ) async throws -> DetachedEvents {
        let released = ConnectionScriptGate(), aborted = ConnectionScriptGate()
        let (attachment, events) = try await detachWithFullL2(server, stage: stage, aborted: aborted)
        // Only the attachment stores this hook. Its capture signals deinit without polling.
        await attachment.setInstallationHook { [signal = ReleaseSignal(released)] _ in withExtendedLifetime(signal) {} }
        if let running = await attachment.task {
            let buffer = await attachment.buffer
            try await withAirTTYTestDeadline("run exits before dropping attachment", unblock: { buffer.abort() }) {
                _ = await running.value
            }
        }
        let forwarder = await attachment.inputForwarder?.task
        XCTAssertEqual(attachment.l2BufferMetrics().waitingProducers, 1)
        return DetachedEvents(attachment: attachment, events: events, forwarder: try XCTUnwrap(forwarder),
                              aborted: aborted, released: released)
    }

    private func detachWithFullL2(
        _ server: ConnectionSocketScript, stage: DetachStage, aborted: ConnectionScriptGate? = nil
    ) async throws -> (AirTTYTerminalAttachment, AsyncStream<AirTTYTerminalEvent>) {
        let epoch = "detach"
        await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
        await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "first", ticket: "first"))
        let head = try AttachmentWireFixture.sessionFrame() + AttachmentWireFixture.routeFrame()
        await server.enqueue("GET /v1/conn/stream/pty?ticket=first", .upgrade(head, steps: [.sendEOF]))
        let client = ConnectionClient(transport: server)
        try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
        let attachment = AirTTYTerminalAttachment(
            service: client, target: connectionTestTarget, size: connectionTestSize,
            term: "xterm", requestContext: .init(source: .background)
        )
        let events = attachment.events
        let puller = TerminalEventPuller(events)
        await attachment.start(.new)
        for _ in 0..<3 { _ = try await puller.next("first header") }
        try await puller.expect(.daemonRestarting, "first EOF")

        let full = ConnectionScriptGate(), parked = ConnectionScriptGate()
        defer { full.release(); parked.release() }
        let limit = AirTTYStreamBudget.l2MaxEvents
        attachment.setL2BufferHooks(.init(
            onCapacityWaitEnter: { if $0.bufferedEvents == limit { parked.release() } },
            onEnqueue: { if $0.bufferedEvents == limit { full.release() } },
            onAbort: { metrics in
                XCTAssertEqual(metrics.waitingProducers, 0)
                XCTAssertEqual(metrics.bufferedEvents, 0)
                aborted?.release()
            }
        ))
        for _ in 0..<limit { await attachment.write(Data([1]), token: attachment.testToken(1)) }
        try await full.wait("queued notices fill L2")
        if stage != .waiting {
            let installed = ConnectionScriptGate()
            await attachment.setInstallationHook { if $0 == "second" { installed.release() } }
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "second", ticket: "second"))
            let next = try AttachmentWireFixture.sessionFrame(resumed: true, shellGeneration: stage == .replaced ? 2 : 1)
                + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=second", .upgrade(next, allowClientDisconnect: true))
            await attachment.reconnectNow()
            try await installed.wait("second handle installed")
            try await parked.wait("old discard or new header blocked on L2")
            if stage == .replaced {
                guard case .opening = await attachment.phase else { throw ConnectionTestFailure.request("expected blocked replacement") }
            }
        } else {
            await attachment.write(Data([2]), token: attachment.testToken(1))
            try await parked.wait("last queued notice parked on L2")
        }
        let buffer = await attachment.buffer
        try await withAirTTYTestDeadline("detach with no free L2 slots", unblock: { buffer.abort() }) {
            await attachment.detach()
            await attachment.detach()
        }
        return (attachment, events)
    }

    func testUpgradeAfterCreationBeforeAdoptDrainsAcceptedOutput() async throws {
        try await withAttachmentServer { server in
            let epoch = "created"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "created", ticket: "created"))
            let head = try AttachmentWireFixture.sessionFrame() + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
                + streamFrame(AttachmentWireFixture.dataFrame, Data([42]))
            await server.enqueue("GET /v1/conn/stream/pty?ticket=created", .upgrade(head, allowClientDisconnect: true))
            let entered = ConnectionScriptGate(), accepted = ConnectionScriptGate(), resume = ConnectionScriptGate()
            defer { resume.release() }
            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(.init(
                l1BufferHooks: .init(onEnqueue: { if $0.enqueueCount >= 2 { accepted.release() } }),
                onBeforeAdopt: { entered.release(); try? await resume.wait() }
            ))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            try await entered.wait("created handle before adopt")
            try await accepted.wait("output accepted before installation")
            let installed = await attachment.handle
            XCTAssertNil(installed)
            await attachment.beginDrainTermination(exitCode: nil, error: Self.upgrade)
            resume.release()
            let drained = try await puller.drainAll("created handle drains")
            XCTAssertEqual(Array(drained.suffix(2)), [
                .output(.init(bytes: Data([42]), kind: .live, offsets: 0..<1, shellGeneration: 1)),
                .ended(exitCode: nil, error: Self.upgrade)
            ])
            XCTAssertEqual(drained.count, 6)
        }
    }

    func testUpgradeWhileInstalledBehindOldFeedbackDrainsPartialFramePrefix() async throws {
        try await withAttachmentServer { server in
            for epoch in ["first", "second"] {
                await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
                await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: epoch, ticket: epoch))
            }
            var first = try AttachmentWireFixture.sessionFrame() + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            for i in 0..<14 { first += streamFrame(AttachmentWireFixture.dataFrame, Data([UInt8(i)])) }
            await server.enqueue("GET /v1/conn/stream/pty?ticket=first", .upgrade(first, steps: [.sendEOF]))
            let second = try AttachmentWireFixture.sessionFrame(resumed: true, replayFrom: 14, replayUntil: 14, shellGeneration: 2)
                + AttachmentWireFixture.routeFrame()
            let path = "GET /v1/conn/stream/pty?ticket=second"
            await server.enqueue(path, .upgrade(second, allowClientDisconnect: true))
            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: "first")
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .background)
            )
            let waiting = ConnectionScriptGate(), full = ConnectionScriptGate(), parked = ConnectionScriptGate()
            let installed = ConnectionScriptGate(), partial = ConnectionScriptGate(), cancelled = ConnectionScriptGate()
            await attachment.setInstallationHook { if $0 == "second" { installed.release() } }
            attachment.setL2BufferHooks(.init(
                onCapacityWaitEnter: { if $0.bufferedEvents == 16 { parked.release() } },
                onEnqueue: {
                    if $0.enqueueCount == 19 { waiting.release() }
                    if $0.enqueueCount == 20 && $0.bufferedEvents == 16 { full.release() }
                }
            ))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            for _ in 0..<4 { _ = try await puller.next("initial header") }
            try await waiting.wait("14 outputs and daemonRestarting")
            await attachment.write(Data("old".utf8), token: attachment.testToken(1))
            try await full.wait("queued input fills L2")
            client.setPTYReadHooks(.init(l1BufferHooks: .init(
                onCapacityWaitEnter: { if $0.bufferedEvents == 256 && $0.reservedBytes == 1 { partial.release() } },
                onCapacityWaitExit: { if $0.bufferedEvents == 256 && $0.reservedBytes == 0 { cancelled.release() } }
            )))
            let sse = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            sse.close()
            try await installed.wait("replacement handle installed")
            try await parked.wait("old discard blocked on L2")
            guard case .opening = await attachment.phase else { return XCTFail("must still be opening") }
            await attachment.write(Data("new!".utf8), token: attachment.testToken(2))
            let wire = try await server.request(path, timeout: .seconds(5))
            try await wire.waitForResponseComplete(timeout: .seconds(5))
            var burst = try AttachmentWireFixture.outputGenerationFrame(2, atOffset: 14)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 14)
            for i in 0..<254 { burst += streamFrame(AttachmentWireFixture.dataFrame, Data([UInt8(i)])) }
            let chunk = Data(repeating: 255, count: 65_536)
            burst += streamFrame(AttachmentWireFixture.dataFrame, chunk + Data([0]))
            try await wire.write(burst)
            try await partial.wait("L1 admitted the prefix and is waiting on the last byte")
            await attachment.beginDrainTermination(exitCode: nil, error: Self.upgrade)
            try await cancelled.wait("unadmitted suffix cancelled while consumer is paused")
            for _ in 0..<14 { _ = try await puller.next("old output") }
            try await puller.expect(.daemonRestarting, "restart")
            try await puller.expect(.input(.queued(totalBytes: 3)), "old queued")
            try await puller.expect(.input(.discarded(bytes: 3)), "old discarded before new header")
            guard case .attached(let header) = try await puller.next("new header") else { return XCTFail("missing header") }
            XCTAssertEqual(header.sessionID, "second")
            let rest = try await puller.drainAll("installed handle drains")
            let inputs = rest.compactMap { if case .input(let input) = $0 { return input }; return nil }
            XCTAssertEqual(inputs, [.queued(totalBytes: 4), .discarded(bytes: 4)])
            let output = rest.compactMap { if case .output(let data) = $0 { return data }; return nil }
            XCTAssertEqual(output.count, 255)
            for (i, part) in output.enumerated() {
                XCTAssertEqual(part.bytes, i == 254 ? chunk : Data([UInt8(truncatingIfNeeded: i)]))
                XCTAssertEqual(part.offsets.lowerBound, UInt64(14 + i))
                XCTAssertEqual(part.shellGeneration, 2)
            }
            XCTAssertEqual(rest.last, .ended(exitCode: nil, error: Self.upgrade))
            XCTAssertEqual(rest.count, 261)
        }
    }
}
