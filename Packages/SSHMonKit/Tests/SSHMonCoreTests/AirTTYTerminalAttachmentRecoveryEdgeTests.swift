import Foundation
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

/// Deterministic Clause 9 recovery-trigger tests verifying event-source edge latching BEFORE
/// `.bufferingNewest(16)` coalescing, same-epoch reconnects under status floods, link-still-up
/// verification, manual+auto coalescing, and `upgradeRequired` immunity to compatible updates.
final class AirTTYTerminalAttachmentRecoveryEdgeTests: XCTestCase {
    func testPausedConsumerDownUpBuriedUnderStatusFloodStillTriggersOnce() async throws {
        let store = ConnectionEventStore()
        let epoch = "edge-flood-e1"
        await store.updateLink(.up(epoch: epoch))

        // Subscribe BOTH the lossy `.bufferingNewest(16)` stream AND the event-source link edge latch.
        let lossyUpdates = await store.updates()
        let edges = await AirTTYAttachmentLinkEdges(events: store)
        defer { edges.cancel() }

        // Consumer is PAUSED while `.down -> .up` (same epoch!) is buried under 40 ordinary status updates.
        await store.disconnected()
        await store.updateLink(.up(epoch: epoch))
        for rev in UInt64(1)...40 {
            await store.apply(.daemonStatus(.init(revision: rev)))
        }

        // Prove `.bufferingNewest(16)` genuinely dropped the `.down` transition!
        let observedLossyLinks = try await withAirTTYTestDeadline("lossy updates") {
            var collected: [AirTTYDaemonLink] = []
            for await state in lossyUpdates {
                collected.append(state.link)
                if collected.count == 16 { break }
            }
            return collected
        }
        XCTAssertEqual(observedLossyLinks.count, 16)
        XCTAssertFalse(
            observedLossyLinks.contains(.down),
            "Status flood of 40 updates must evict .down from .bufferingNewest(16)"
        )

        // Event-source latch MUST still deliver the single `.linkReady` trigger!
        let first = try await withAirTTYTestDeadline("latched recovery fires") { await edges.next() }
        XCTAssertEqual(first, .success(.linkReady))

        // Must fire at most ONCE: a second `next()` parks waiting rather than firing again.
        let parked = ConnectionScriptGate()
        defer { parked.release() }
        edges.setOnWaitEnter { parked.release() }
        let secondTask = Task { await edges.next() }
        defer { secondTask.cancel() }
        try await parked.wait("second next() must park waiting", timeout: .seconds(5))

        edges.cancel()
        let second = try await withAirTTYTestDeadline("cancelled second next") { await secondTask.value }
        XCTAssertNil(second)
    }

    func testInitialUpDuplicateUpAndOrdinaryUpdatesNeverTriggerRecovery() async throws {
        let store = ConnectionEventStore()
        await store.updateLink(.up(epoch: "init-e1"))

        let edges = await AirTTYAttachmentLinkEdges(events: store)
        defer { edges.cancel() }

        // Duplicate up (same & different epoch without `.down`) + 25 ordinary status updates.
        await store.updateLink(.up(epoch: "init-e1"))
        await store.updateLink(.up(epoch: "init-e2"))
        for rev in UInt64(1)...25 {
            await store.apply(.daemonStatus(.init(revision: rev)))
        }

        // Proves deterministically that NONE of the above latched a recovery edge.
        let parked = ConnectionScriptGate()
        defer { parked.release() }
        edges.setOnWaitEnter { parked.release() }
        let waitTask = Task { await edges.next() }
        defer { waitTask.cancel() }
        try await parked.wait("edges.next() parked with zero false triggers", timeout: .seconds(5))

        // Additional duplicate up & ordinary updates while parked must NOT wake the waiter.
        await store.updateLink(.up(epoch: "init-e2"))
        await store.apply(.daemonStatus(.init(revision: 26)))

        // Real `.down -> .up` (same epoch!) wakes the parked waiter with `.linkReady`.
        await store.disconnected()
        await store.updateLink(.up(epoch: "init-e2"))
        let outcome = try await withAirTTYTestDeadline("real down->up wakes waiter") { await waitTask.value }
        XCTAssertEqual(outcome, .success(.linkReady))
    }

    func testDownUpDownBeforeConsumptionDiscardsStaleLatchUntilLinkIsUpAgain() async throws {
        let store = ConnectionEventStore()
        await store.updateLink(.up(epoch: "flap-e1"))
        let edges = await AirTTYAttachmentLinkEdges(events: store)
        defer { edges.cancel() }

        // Link flaps down -> up -> down BEFORE consumption.
        await store.disconnected()
        await store.updateLink(.up(epoch: "flap-e1"))
        await store.disconnected()

        // Consuming while link is `.down` must NOT fire stale `.linkReady`; it must park waiting.
        let parked = ConnectionScriptGate()
        defer { parked.release() }
        edges.setOnWaitEnter { parked.release() }
        let waitTask = Task { await edges.next() }
        defer { waitTask.cancel() }
        try await parked.wait("stale latch discarded when link returned down", timeout: .seconds(5))

        // Only once the link comes back `.up` does it fire `.linkReady`.
        await store.updateLink(.up(epoch: "flap-e1"))
        let outcome = try await withAirTTYTestDeadline("fresh up wakes waiter") { await waitTask.value }
        XCTAssertEqual(outcome, .success(.linkReady))
    }

    func testManualReconnectAndAutomaticRecoveryCoalesceWithoutDoubleTrigger() async throws {
        // Order A: automatic `.down -> .up` latches first, then manual `requestReconnect()` arrives before consumption.
        let storeA = ConnectionEventStore()
        await storeA.updateLink(.up(epoch: "coal-a"))
        let edgesA = await AirTTYAttachmentLinkEdges(events: storeA)
        defer { edgesA.cancel() }
        await storeA.disconnected()
        await storeA.updateLink(.up(epoch: "coal-a"))
        edgesA.requestReconnect()

        let outcomeA = try await withAirTTYTestDeadline("Order A coalesced trigger") { await edgesA.next() }
        XCTAssertEqual(outcomeA, .success(.reconnect))
        let parkedA = ConnectionScriptGate()
        defer { parkedA.release() }
        edgesA.setOnWaitEnter { parkedA.release() }
        let secondA = Task { await edgesA.next() }
        defer { secondA.cancel() }
        try await parkedA.wait("Order A has no second trigger", timeout: .seconds(5))
        edgesA.cancel()
        _ = try await withAirTTYTestDeadline("Order A cancelled second next") { await secondA.value }

        // Order B: manual `requestReconnect()` arrives first, then `.down -> .up` happens before consumption.
        let storeB = ConnectionEventStore()
        await storeB.updateLink(.up(epoch: "coal-b"))
        let edgesB = await AirTTYAttachmentLinkEdges(events: storeB)
        defer { edgesB.cancel() }
        edgesB.requestReconnect()
        await storeB.disconnected()
        await storeB.updateLink(.up(epoch: "coal-b"))

        let outcomeB = try await withAirTTYTestDeadline("Order B coalesced trigger") { await edgesB.next() }
        XCTAssertEqual(outcomeB, .success(.reconnect))
        let parkedB = ConnectionScriptGate()
        defer { parkedB.release() }
        edgesB.setOnWaitEnter { parkedB.release() }
        let secondB = Task { await edgesB.next() }
        defer { secondB.cancel() }
        try await parkedB.wait("Order B has no second trigger", timeout: .seconds(5))
        edgesB.cancel()
        _ = try await withAirTTYTestDeadline("Order B cancelled second next") { await secondB.value }
    }

    func testUpgradeRequiredStaysLatchedAcrossCompatibleStatusUpdatesAndRecovery() async throws {
        let store = ConnectionEventStore()
        await store.updateLink(.up(epoch: "upg-e1"))
        let upgradeErr = AirTTYConnError(
            code: .upgradeRequired, message: "Daemon upgrade required", retryable: false, stage: .channel,
            upgrade: AirTTYUpgrade(target: .localNetd, requiredVersion: "2.0")
        )
        let callbackCounter = AirTTYTestCounter()
        let edges = await AirTTYAttachmentLinkEdges(events: store) { _ in callbackCounter.increment() }
        defer { edges.cancel() }

        // Inject `upgradeRequired` while consumer is paused, THEN immediately flood with compatible status updates!
        var failedState = await store.current
        failedState.link = .down
        failedState.protocolError = upgradeErr
        await store.replace(with: failedState)

        var compatibleState = await store.current
        compatibleState.protocolError = nil
        compatibleState.link = .down
        await store.replace(with: compatibleState)
        await store.updateLink(.up(epoch: "upg-e2"))
        for rev in UInt64(1)...30 {
            await store.apply(.daemonStatus(.init(revision: rev)))
        }
        edges.requestReconnect()

        // Even though the store cleared `protocolError` and moved on to `.up(upg-e2)`, `edges` keeps `upgradeRequired`!
        let currentStoreState = await store.current
        XCTAssertNil(currentStoreState.protocolError)
        XCTAssertEqual(currentStoreState.link, .up(epoch: "upg-e2"))
        XCTAssertEqual(callbackCounter.value, 1)

        let outcome = try await withAirTTYTestDeadline("upgradeRequired takes priority") { await edges.next() }
        XCTAssertEqual(outcome, .failure(upgradeErr))
    }

    func testRealSocketSameEpochRecoveryBuriedUnderStatusFloodAndManualReconnectOpensOnce() async throws {
        try await withAttachmentServer { server in
            let epoch = "same-epoch-flood"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch, seq: 1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-se-1", ticket: "tse1"))
            let head1 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-se", resumed: false, replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tse1", .upgrade(head1, allowClientDisconnect: true))

            // Reconnect SSE on the SAME epoch with 30 subsequent daemonStatus events immediately after headers!
            var statusFlood = Data()
            for rev in 3...32 {
                statusFlood.append(sseBytes("daemonStatus", "\(epoch):\(rev)", Data(#"{"revision":\#(rev)}"#.utf8)))
            }
            await server.enqueue(scriptEvents, .stream(epoch: epoch, statusFlood))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-se-2", ticket: "tse2"))
            let head2 = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-se", resumed: true, replayFrom: 15, replayUntil: 15)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 15)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 15)
                + streamFrame(AttachmentWireFixture.dataFrame, Data("ok".utf8))
                + AttachmentWireFixture.exitControlFrame(0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tse2", .upgrade(head2))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: epoch)

            let slot16Reserved = ConnectionScriptGate()
            let sseContending = ConnectionScriptGate()
            let waitingBlockedOnDaemonRestarting = ConnectionScriptGate()
            let floodApplied = ConnectionScriptGate()
            defer {
                slot16Reserved.release(); sseContending.release()
                waitingBlockedOnDaemonRestarting.release(); floodApplied.release()
            }
            await client.events.observeAppliedEvents { envelope in
                if case .daemonStatus(let status) = envelope.payload, status.revision >= 32 {
                    floodApplied.release()
                }
            }

            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: connectionTestSize,
                term: "xterm", requestContext: .init(source: .foreground)
            )
            attachment.setL2BufferHooks(AirTTYStreamBufferHooks(
                onReserve: { m in if m.bufferedEvents == 15 && m.activeReservations == 1 { slot16Reserved.release() } },
                onCapacityWaitEnter: { m in
                    if m.bufferedEvents == 15 && m.waitingProducers == 1 { sseContending.release() }
                    if m.bufferedEvents == 16 && m.waitingProducers == 1 { waitingBlockedOnDaemonRestarting.release() }
                }
            ))
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)

            _ = try await puller.next("attached 1"); _ = try await puller.next("ctrl 1"); _ = try await puller.next("replayEnd 1"); _ = try await puller.next("outputSize 1")
            let sse1 = try await server.request(scriptEvents, index: 0, timeout: .seconds(5))
            let pty1 = try await server.request("GET /v1/conn/stream/pty?ticket=tse1", timeout: .seconds(5))

            // Fill 15 L2 slots so forwardOutput holds slot #16 reservation, park SSE on slot #16, then send PTY EOF:
            // cancelling slot #16 admits SSE into slot #16 (16/16 full) and parks `run()` in `.waiting(edges)` at `enqueue(.daemonRestarting)`!
            var first15 = Data()
            for i in 0..<15 { first15.append(streamFrame(AttachmentWireFixture.dataFrame, Data([UInt8(65 + i)]))) }
            try await pty1.write(first15)
            try await slot16Reserved.wait("forwardOutput reserved 16th slot", timeout: .seconds(5))

            try await sse1.sendSSE("state", "\(epoch):2", try AttachmentWireFixture.sseState(sessionID: "s-se-1", phase: "reconnecting", attempt: 1))
            try await sseContending.wait("SSE contending behind 16th slot", timeout: .seconds(5))

            try await pty1.sendEOF()
            try await waitingBlockedOnDaemonRestarting.wait("run() parked in .waiting(edges) before edges.next()", timeout: .seconds(5))

            // Close SSE #1: SSE #2 reconnects on the SAME epoch and floods 30 status updates WHILE `run()` is paused!
            sse1.close()
            try await floodApplied.wait("All 30 same-epoch status updates applied while paused", timeout: .seconds(5))
            await client.events.observeAppliedEvents(nil)

            // Interleave manual reconnectNow() in `.waiting(edges)`: MUST coalesce with latched `.linkReady` into ONE open!
            await attachment.reconnectNow()

            var seenAttached = 0
            let rest = try await puller.drainAll("drain same-epoch recovered attachment")
            for event in rest {
                if case .attached(let info) = event {
                    seenAttached += 1
                    XCTAssertEqual(info.sessionID, "s-se-2")
                    XCTAssertTrue(info.resumed)
                    XCTAssertEqual(info.replayFrom, 15)
                }
            }
            XCTAssertEqual(seenAttached, 1, "Same-epoch recovery + manual reconnect must open exactly once")
            XCTAssertTrue(rest.contains(.daemonRestarting))
            XCTAssertEqual(rest.last, .ended(exitCode: 0, error: nil))
            let ticketCount = await server.requestCount(scriptTicket)
            XCTAssertEqual(ticketCount, 2, "Only initial open + single coalesced recovery open allowed")
        }
    }
}
