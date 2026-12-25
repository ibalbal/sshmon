import Foundation
import os
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalAuthoritativeSizeAdmissionTests: XCTestCase {
    // MARK: - 1. Wire-Boundary Demotion Fence

    func testOnBeforeWireWriteDemotionBlocksResizeWithoutMutatingSizeOrWritingBytes() async throws {
        try await withAttachmentServer { server in
            let epoch = "demote-resize"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-drz", ticket: "tdrz"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-drz", replayFrom: 0, replayUntil: 0)
                + AttachmentWireFixture.routeFrame()
                + AttachmentWireFixture.outputGenerationFrame(1, atOffset: 0)
                + AttachmentWireFixture.outputSizeFrame(80, 24, atOffset: 0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tdrz", .upgrade(head, allowClientDisconnect: true))

            let resizeParked = ConnectionScriptGate()
            let releaseResize = ConnectionScriptGate()
            defer { resizeParked.release(); releaseResize.release() }
            let resizeAttempts = AirTTYTestCounter()

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(.init(onBeforeWireWrite: { frameType, _ in
                if frameType == AirTTYPTYFrame.resize && resizeAttempts.increment() == 1 {
                    resizeParked.release()
                    do { try await releaseResize.wait("release parked resize", timeout: .seconds(5)) }
                    catch { XCTFail("parked resize barrier failed: \(error)") }
                }
            }))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: TerminalSize(cols: 80, rows: 24),
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            _ = try await puller.next("att")
            guard case .controlChanged(let initialCtrl) = try await puller.next("ctrl") else { return XCTFail("expected ctrl") }
            XCTAssertEqual(initialCtrl.arbitrationEpoch, 1)
            _ = try await puller.next("end"); _ = try await puller.next("size")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tdrz", timeout: .seconds(5))

            let token = await attachment.testToken(1)
            let resizeTask = Task { await attachment.resize(TerminalSize(cols: 120, rows: 40), token: token) }
            try await resizeParked.wait("resize parked in onBeforeWireWrite", timeout: .seconds(5))

            try await pty.write(try AttachmentWireFixture.presenceFrame(yourRole: "observer", writeMode: "exclusive", controllerDeviceName: "Other"))
            guard case .controlChanged(let demotedCtrl) = try await puller.next("demoted") else { return XCTFail("expected demoted") }
            XCTAssertEqual(demotedCtrl.role, .observer)
            XCTAssertEqual(demotedCtrl.arbitrationEpoch, 2)

            releaseResize.release()
            let sent = await resizeTask.value
            XCTAssertFalse(sent, "Demoted resize must return false and write zero bytes")
            let storedSize = await attachment.size
            XCTAssertEqual(storedSize, TerminalSize(cols: 80, rows: 24), "Failed resize must not mutate attachment.size")

            await attachment.detach()
            let (firstType, _) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(firstType, AttachmentWireFixture.detachFrame, "Zero resize frames may precede detach")
        }
    }

    // MARK: - 2. Cross-Leg Claim & Stale Resize Isolation

    func testCrossLegClaimAndResizeBlockedAndNewLegDoesNotReuseOldClaimTask() async throws {
        try await withAttachmentServer { server in
            let epoch = "cross-leg"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-leg", ticket: "tleg"))
            let head = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-leg", replayFrom: 0, replayUntil: 0,
                role: "observer", writeMode: "exclusive", controllerDeviceName: "Other"
            ) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tleg", .upgrade(head, allowClientDisconnect: true))

            let oldClaimParked = ConnectionScriptGate()
            let releaseOldClaim = ConnectionScriptGate()
            defer { oldClaimParked.release(); releaseOldClaim.release() }
            let claimWriteAttempts = AirTTYTestCounter()

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(.init(onBeforeWireWrite: { frameType, payload in
                if frameType == AirTTYPTYFrame.control && String(decoding: payload, as: UTF8.self).contains("claim_control") {
                    if claimWriteAttempts.increment() == 1 {
                        oldClaimParked.release()
                        do { try await releaseOldClaim.wait("release old leg-0 claim", timeout: .seconds(5)) }
                        catch { XCTFail("old claim barrier failed: \(error)") }
                    }
                }
            }))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: TerminalSize(cols: 80, rows: 24),
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            _ = try await puller.next("att"); _ = try await puller.next("ctrl"); _ = try await puller.next("end")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tleg", timeout: .seconds(5))

            let oldClaim = Task {
                try await attachment.claimControl(
                    forSessionID: "s-leg", expectedGeneration: 1, expectedReplayLeg: 0,
                    expectedArbitrationEpoch: 1, size: TerminalSize(cols: 100, rows: 30), isCurrent: { true }
                )
            }
            try await oldClaimParked.wait("leg-0 claim parked", timeout: .seconds(5))

            try await pty.write(try AttachmentWireFixture.replayBoundaryFrame(
                currentOffset: 0, shellGeneration: 1, role: "observer", writeMode: "exclusive", controllerDeviceName: "Other"
            ))
            try await puller.expect(.replayLegChanged(leg: 1, inReplay: false), "leg 1")
            _ = try await puller.next("ctrl leg 1")
            _ = try await puller.next("end leg 1")

            let staleResizeToken = TerminalWriteToken(
                handleID: await attachment.handle?.clientInstanceID, generation: 1, replayLeg: 0, isCurrent: { true }
            )
            let staleResizeSent = await attachment.resize(TerminalSize(cols: 111, rows: 33), token: staleResizeToken)
            XCTAssertFalse(staleResizeSent, "Pre-Activity stale leg-0 resize must reject")

            let newClaim = Task {
                try await attachment.claimControl(
                    forSessionID: "s-leg", expectedGeneration: 1, expectedReplayLeg: 1,
                    expectedArbitrationEpoch: 1, size: TerminalSize(cols: 120, rows: 40), isCurrent: { true }
                )
            }
            releaseOldClaim.release()
            let oldResult = try await oldClaim.value
            let newResult = try await newClaim.value
            XCTAssertFalse(oldResult, "Old leg-0 claim must fail after leg switch")
            XCTAssertTrue(newResult, "Fresh leg-1 claim must create independent task and succeed")

            let (ft, payload) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ft, AirTTYPTYFrame.control)
            XCTAssertEqual(try JSONSerialization.jsonObject(with: payload) as? NSDictionary,
                           ["type": "claim_control", "cols": 120, "rows": 40])
            await attachment.detach()
        }
    }

    // MARK: - 3. Same-Leg Cross-Arbitration-Epoch ABA With Paused Core

    func testSameLegCrossArbitrationEpochABAWithPausedCoreRejectsStaleClaim() async throws {
        try await withAttachmentServer { server in
            let epoch = "aba-epoch"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-aba", ticket: "taba"))
            let head = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-aba", replayFrom: 0, replayUntil: 0,
                role: "observer", writeMode: "exclusive", controllerDeviceName: "Other"
            ) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=taba", .upgrade(head, allowClientDisconnect: true))

            let parked = ConnectionScriptGate()
            let release = ConnectionScriptGate()
            let abaProcessedInActivity = ConnectionScriptGate()
            defer { parked.release(); release.release(); abaProcessedInActivity.release() }
            let attempts = AirTTYTestCounter()

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(.init(
                l1BufferHooks: .init(onEnqueue: { m in
                    if m.enqueueCount >= 2 { abaProcessedInActivity.release() }
                }),
                onBeforeWireWrite: { frameType, payload in
                    if frameType == AirTTYPTYFrame.control && String(decoding: payload, as: UTF8.self).contains("claim_control") {
                        if attempts.increment() == 1 {
                            parked.release()
                            do { try await release.wait("release ABA stale claim", timeout: .seconds(5)) }
                            catch { XCTFail("ABA barrier failed: \(error)") }
                        }
                    }
                }
            ))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: TerminalSize(cols: 80, rows: 24),
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            _ = try await puller.next("att"); _ = try await puller.next("ctrl"); _ = try await puller.next("end")
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=taba", timeout: .seconds(5))

            let staleParked = Task {
                try await attachment.claimControl(
                    forSessionID: "s-aba", expectedGeneration: 1, expectedReplayLeg: 0,
                    expectedArbitrationEpoch: 1, size: TerminalSize(cols: 99, rows: 33), isCurrent: { true }
                )
            }
            try await parked.wait("claim #1 parked", timeout: .seconds(5))

            try await pty.write(
                try AttachmentWireFixture.presenceFrame(yourRole: "controller", writeMode: "exclusive", controllerDeviceName: "MyMac")
                + AttachmentWireFixture.presenceFrame(yourRole: "observer", writeMode: "exclusive", controllerDeviceName: "Other")
            )
            try await abaProcessedInActivity.wait("Activity processed epoch 1->2->3 while Core paused", timeout: .seconds(5))

            release.release()
            let parkedResult = try await staleParked.value
            XCTAssertFalse(parkedResult, "Parked epoch-1 claim must fail after same-leg ABA (epoch 3)")

            let laggedResult = try await attachment.claimControl(
                forSessionID: "s-aba", expectedGeneration: 1, expectedReplayLeg: 0,
                expectedArbitrationEpoch: 1, size: TerminalSize(cols: 99, rows: 33), isCurrent: { true }
            )
            XCTAssertFalse(laggedResult, "Pre-Activity lagged epoch-1 claim must fail against epoch 3")

            guard case .controlChanged(let promo) = try await puller.next("promo") else { return XCTFail("expected promo") }
            XCTAssertEqual(promo.arbitrationEpoch, 2)
            guard case .controlChanged(let demote) = try await puller.next("demote") else { return XCTFail("expected demote") }
            XCTAssertEqual(demote.arbitrationEpoch, 3)

            let freshResult = try await attachment.claimControl(
                forSessionID: "s-aba", expectedGeneration: 1, expectedReplayLeg: 0,
                expectedArbitrationEpoch: 3, size: TerminalSize(cols: 120, rows: 40), isCurrent: { true }
            )
            XCTAssertTrue(freshResult, "Fresh epoch-3 claim must succeed")
            let (ft, payload) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ft, AirTTYPTYFrame.control)
            XCTAssertEqual(try JSONSerialization.jsonObject(with: payload) as? NSDictionary,
                           ["type": "claim_control", "cols": 120, "rows": 40])
            await attachment.detach()
        }
    }

    // MARK: - 4. Unconfirmed Claim Never Pollutes Reconnect Size; Confirmed Promotion Syncs 120x40 Across Reconnect (P1 #1)

    func testUnconfirmedClaimDisconnectPreserves80x24WhileConfirmedPromotionSyncs120x40AcrossReconnect() async throws {
        // 4A. Unconfirmed claim written to wire, then disconnect BEFORE host promotion -> reconnect ticket MUST stay 80x24!
        try await withAttachmentServer { server in
            let e1 = "unconf-1"; let e2 = "unconf-2"
            await server.enqueue(scriptEvents, .stream(epoch: e1, try AttachmentWireFixture.sseSnapshot(epoch: e1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-u1", ticket: "tu1"))
            let head1 = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-u", replayFrom: 0, replayUntil: 0,
                role: "observer", writeMode: "exclusive", controllerDeviceName: "Other"
            ) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tu1", .upgrade(head1, allowClientDisconnect: true))

            await server.enqueue(scriptEvents, .stream(epoch: e2, try AttachmentWireFixture.sseSnapshot(epoch: e2)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-u2", ticket: "tu2"))
            let head2 = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-u", resumed: true, replayFrom: 0, replayUntil: 0,
                role: "observer", writeMode: "exclusive", controllerDeviceName: "Other"
            ) + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.exitControlFrame(0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tu2", .upgrade(head2))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: e1)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: TerminalSize(cols: 80, rows: 24),
                term: "xterm", requestContext: .init(source: .background)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            _ = try await puller.next("att1"); _ = try await puller.next("ctrl1"); _ = try await puller.next("end1")
            let pty1 = try await server.request("GET /v1/conn/stream/pty?ticket=tu1", timeout: .seconds(5))

            let submitted = try await attachment.claimControl(
                forSessionID: "s-u1", expectedGeneration: 1, expectedReplayLeg: 0,
                expectedArbitrationEpoch: 1, size: TerminalSize(cols: 120, rows: 40), isCurrent: { true }
            )
            XCTAssertTrue(submitted)
            let (ft, _) = try await pty1.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ft, AirTTYPTYFrame.control)
            // No host promotion arrives -> attachment.size MUST remain 80x24!
            let sizeBeforeDrop = await attachment.size
            XCTAssertEqual(sizeBeforeDrop, TerminalSize(cols: 80, rows: 24))

            pty1.close()
            try await puller.expect(.daemonRestarting, "restarting")
            try await server.request(scriptEvents, index: 0, timeout: .seconds(5)).close()
            _ = try await puller.next("att2"); _ = try await puller.next("ctrl2")
            _ = try await puller.next("end2"); _ = try await puller.next("ended")

            let reconnTicket = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 1, timeout: .seconds(5)))
            XCTAssertEqual(reconnTicket.pty?.cols, 80, "Unconfirmed claim must NOT pollute reconnect cols")
            XCTAssertEqual(reconnTicket.pty?.rows, 24, "Unconfirmed claim must NOT pollute reconnect rows")
        }

        // 4B. Full Core + real-socket Attachment: observer resizes to 120x40 -> requestControl() -> host confirms promotion
        // -> Core syncs resize(120x40) -> commits attachment.size = 120x40 -> silent disconnect -> reconnect ticket carries 120x40!
        try await withAttachmentServer { server in
            let e1 = "conf-1"; let e2 = "conf-2"
            await server.enqueue(scriptEvents, .stream(epoch: e1, try AttachmentWireFixture.sseSnapshot(epoch: e1)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-c1", ticket: "tc1"))
            let head1 = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-c", replayFrom: 0, replayUntil: 0,
                role: "observer", writeMode: "exclusive", controllerDeviceName: "Other"
            ) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tc1", .upgrade(head1, allowClientDisconnect: true))

            await server.enqueue(scriptEvents, .stream(epoch: e2, try AttachmentWireFixture.sseSnapshot(epoch: e2)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-c2", ticket: "tc2"))
            let head2 = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-c", resumed: true, replayFrom: 0, replayUntil: 0,
                role: "controller", writeMode: "exclusive", controllerDeviceName: "MyMac", controlLease: "lease-c"
            ) + AttachmentWireFixture.routeFrame() + AttachmentWireFixture.exitControlFrame(0)
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tc2", .upgrade(head2))

            let client = ConnectionClient(transport: server)
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: e1)
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: TerminalSize(cols: 80, rows: 24),
                term: "xterm", requestContext: .init(source: .background)
            )
            let core = TerminalSessionCore(
                transport: attachment, appearance: makeIsolatedAppearance(),
                checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
                hostingResolver: TestHostingResolver(.localDaemon), opening: .new,
                initialSize: TerminalSize(cols: 80, rows: 24)
            )
            core.start()
            try await withAirTTYTestDeadline("core attached as observer", timeout: .seconds(5)) { @MainActor in
                while core.state.controlState?.role != .observer { try Task.checkCancellation(); await Task.yield() }
            }
            let pty1 = try await server.request("GET /v1/conn/stream/pty?ticket=tc1", timeout: .seconds(5))

            core.resize(TerminalSize(cols: 120, rows: 40))
            let claimResult = await core.requestControl()
            XCTAssertEqual(claimResult, .submitted)
            let (ft1, claimPayload) = try await pty1.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ft1, AirTTYPTYFrame.control)
            XCTAssertEqual(try JSONSerialization.jsonObject(with: claimPayload) as? NSDictionary,
                           ["type": "claim_control", "cols": 120, "rows": 40])

            // Host confirms promotion -> Core automatically syncs resize(120x40) -> attachment.size becomes 120x40!
            try await pty1.write(try AttachmentWireFixture.presenceFrame(yourRole: "controller", writeMode: "exclusive", controllerDeviceName: "MyMac"))
            let (ft2, resizePayload) = try await pty1.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ft2, AirTTYPTYFrame.resize)
            XCTAssertEqual(try JSONSerialization.jsonObject(with: resizePayload) as? NSDictionary,
                           ["cols": 120, "rows": 40])
            try await withAirTTYTestDeadline("attachment size updated to 120x40", timeout: .seconds(5)) {
                while await attachment.size != TerminalSize(cols: 120, rows: 40) { try Task.checkCancellation(); await Task.yield() }
            }

            // Silent disconnect -> wait for daemonRestarting -> reconnect ticket carries confirmed 120x40!
            pty1.close()
            try await withAirTTYTestDeadline("core entered daemonRestarting", timeout: .seconds(5)) { @MainActor in
                while core.state.link != .daemonRestarting { try Task.checkCancellation(); await Task.yield() }
            }
            try await server.request(scriptEvents, index: 0, timeout: .seconds(5)).close()
            let reconnTicket = try AttachmentWireFixture.decodeTicket(try await server.request(scriptTicket, index: 1, timeout: .seconds(5)))
            XCTAssertEqual(reconnTicket.pty?.cols, 120)
            XCTAssertEqual(reconnTicket.pty?.rows, 40)
            try await withAirTTYTestDeadline("reconnected stream ended cleanly", timeout: .seconds(5)) { @MainActor in
                while core.state.link != .ended(exitCode: 0, error: nil) { try Task.checkCancellation(); await Task.yield() }
            }
            await core.detach()
        }
    }

    // MARK: - 5. FakePTYHandle Resize Identity Revalidation (Arbitration ABA + .awaitingReplacement) (R3 P2 #1)

    func testFakePTYHandleResizeRejectsArbitrationEpochABAAndAwaitingReplacement() async throws {
        let controller = AirTTYPTYControlState(role: .controller, writeMode: "shared", controllerDeviceName: "MyMac")
        let sharedObserver = AirTTYPTYControlState(role: .observer, writeMode: "shared", controllerDeviceName: "OtherMac")
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 5, observedAt: .now)
        let handle = FakePTYHandle(
            sessionID: "s-fake-id",
            ptySessionID: "pty-fake-id",
            shellGeneration: 1,
            control: controller,
            route: route
        )
        let handleID = handle.clientInstanceID
        let validToken = TerminalWriteToken(
            handleID: handleID, generation: 1, replayLeg: 0, isCurrent: { true }
        )
        let ok = try await handle.resize(TerminalSize(cols: 90, rows: 30), token: validToken)
        XCTAssertTrue(ok)
        XCTAssertEqual(handle.resizedSizes, [TerminalSize(cols: 90, rows: 30)])

        // 1. Arbitration-epoch ABA (`controller -> shared observer -> controller`) during off-lock `token.isCurrent()` MUST reject!
        let abaToken = TerminalWriteToken(handleID: handleID, generation: 1, replayLeg: 0) {
            handle.emitEvent(.controlChanged(sharedObserver))
            handle.emitEvent(.controlChanged(controller))
            return true
        }
        let abaAccepted = try await handle.resize(TerminalSize(cols: 110, rows: 35), token: abaToken)
        XCTAssertFalse(abaAccepted, "Arbitration epoch ABA during token.isCurrent() must reject stale FakePTYHandle.resize")
        XCTAssertEqual(handle.resizedSizes, [TerminalSize(cols: 90, rows: 30)])

        // 2. `.awaitingReplacement` via `interruptTransport(daemonUnavailable)` MUST reject FakePTYHandle.resize!
        handle.interruptTransport(AirTTYConnError(code: .daemonUnavailable, message: "daemon restarted", retryable: true, stage: .channel))
        let afterInterrupt = try await handle.resize(TerminalSize(cols: 120, rows: 40), token: validToken)
        XCTAssertFalse(afterInterrupt, ".awaitingReplacement handle must reject FakePTYHandle.resize")
        XCTAssertEqual(handle.resizedSizes, [TerminalSize(cols: 90, rows: 30)])
    }

    // MARK: - 6. In-Flight Forced Promotion Resize Blocked by Shared-Mode Demotion & ABA at onBeforeWireWrite (R4 P1)

    func testOnBeforeWireWriteSharedModeDemotionAndABABlockInFlightForcedPromotionResize() async throws {
        // 6A. Shared-mode demotion while forced promotion sync is paused at `onBeforeWireWrite`:
        // `canWrite` stays true & `permissionRevocationSeq` unchanged, yet 0 resize bytes hit wire, size=80x24, rev=0.
        try await withAttachmentServer { server in
            let ep = "sh-demote"
            await server.enqueue(scriptEvents, .stream(epoch: ep, try AttachmentWireFixture.sseSnapshot(epoch: ep)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-sd", ticket: "tsd"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-sd", replayFrom: 0, replayUntil: 0, role: "observer", writeMode: "shared", controllerDeviceName: "Other") + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tsd", .upgrade(head, allowClientDisconnect: true))

            let parked = ConnectionScriptGate(); let release = ConnectionScriptGate()
            defer { parked.release(); release.release() }
            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(.init(onBeforeWireWrite: { frameType, _ in
                if frameType == AirTTYPTYFrame.resize {
                    parked.release()
                    do { try await release.wait("release shared-demote resize", timeout: .seconds(5)) } catch { XCTFail("barrier failed: \(error)") }
                }
            }))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: ep)
            let attachment = AirTTYTerminalAttachment(service: client, target: connectionTestTarget, size: TerminalSize(cols: 80, rows: 24), term: "xterm", requestContext: .init(source: .background))
            let core = TerminalSessionCore(transport: attachment, appearance: makeIsolatedAppearance(), checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil, hostingResolver: TestHostingResolver(.localDaemon), opening: .new, initialSize: TerminalSize(cols: 80, rows: 24))
            core.start(); core.resize(TerminalSize(cols: 120, rows: 40))
            try await withAirTTYTestDeadline("attached as shared observer", timeout: .seconds(5)) { @MainActor in
                while core.state.controlState?.role != .observer || !core.state.canWrite { try Task.checkCancellation(); await Task.yield() }
            }
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tsd", timeout: .seconds(5))
            try await pty.write(try AttachmentWireFixture.presenceFrame(yourRole: "controller", writeMode: "shared", controllerDeviceName: "MyMac"))
            try await parked.wait("forced promotion resize parked", timeout: .seconds(5))
            try await pty.write(try AttachmentWireFixture.presenceFrame(yourRole: "observer", writeMode: "shared", controllerDeviceName: "Other"))
            try await withAirTTYTestDeadline("core observed shared-mode demotion", timeout: .seconds(5)) { @MainActor in
                while core.state.controlState?.role != .observer { try Task.checkCancellation(); await Task.yield() }
            }
            release.release(); await core.driver.writer.drain()
            let sizeAfterDemote = await attachment.size
            XCTAssertEqual(sizeAfterDemote, TerminalSize(cols: 80, rows: 24), "Demoted forced sync must not mutate attachment.size")
            XCTAssertEqual(core.driver.inputGate.resizeAdmissionState().lastSubmittedResizeRevision, 0, "Demoted forced sync must not advance submitted revision")
            core.send(.text("S"))
            let (firstType, firstPayload) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(firstType, AirTTYPTYFrame.data, "ZERO resize bytes may precede sentinel frame after shared-mode demotion")
            XCTAssertEqual(firstPayload, Data("S".utf8))
            await core.detach()
        }

        // 6B. Controller -> shared observer -> controller ABA while forced sync (epoch 2) is paused at onBeforeWireWrite:
        // Activity reaches epoch 4 (role=.controller, canWrite=true) while Core parserQueue is suspended ->
        // epoch 2 stale sync MUST reject (0 bytes, 80x24, rev 0); resuming Core then emits single fresh epoch 4 resize!
        try await withAttachmentServer { server in
            let ep = "sh-aba"
            await server.enqueue(scriptEvents, .stream(epoch: ep, try AttachmentWireFixture.sseSnapshot(epoch: ep)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-saba", ticket: "tsaba"))
            let head = try AttachmentWireFixture.sessionFrame(ptySessionID: "pty-saba", replayFrom: 0, replayUntil: 0, role: "observer", writeMode: "shared", controllerDeviceName: "Other") + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tsaba", .upgrade(head, allowClientDisconnect: true))

            let parked = ConnectionScriptGate(); let release = ConnectionScriptGate(); let abaInActivity = ConnectionScriptGate()
            defer { parked.release(); release.release(); abaInActivity.release() }
            let resizeHookCalls = AirTTYTestCounter()
            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(.init(
                l1BufferHooks: .init(onEnqueue: { m in if m.enqueueCount >= 3 { abaInActivity.release() } }),
                onBeforeWireWrite: { frameType, _ in
                    if frameType == AirTTYPTYFrame.resize, resizeHookCalls.increment() == 1 {
                        parked.release()
                        do { try await release.wait("release ABA stale forced resize", timeout: .seconds(5)) } catch { XCTFail("ABA barrier failed: \(error)") }
                    }
                }
            ))
            try await AttachmentWireFixture.waitForLinkUp(client, epoch: ep)
            let attachment = AirTTYTerminalAttachment(service: client, target: connectionTestTarget, size: TerminalSize(cols: 80, rows: 24), term: "xterm", requestContext: .init(source: .background))
            let core = TerminalSessionCore(transport: attachment, appearance: makeIsolatedAppearance(), checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil, hostingResolver: TestHostingResolver(.localDaemon), opening: .new, initialSize: TerminalSize(cols: 80, rows: 24))
            core.start(); core.resize(TerminalSize(cols: 120, rows: 40))
            try await withAirTTYTestDeadline("attached as shared observer", timeout: .seconds(5)) { @MainActor in
                while core.state.controlState?.role != .observer { try Task.checkCancellation(); await Task.yield() }
            }
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tsaba", timeout: .seconds(5))
            try await pty.write(try AttachmentWireFixture.presenceFrame(yourRole: "controller", writeMode: "shared", controllerDeviceName: "MyMac"))
            try await parked.wait("epoch-2 forced resize parked", timeout: .seconds(5))

            var suspended = true; core.driver.parserQueue.suspend()
            defer { if suspended { core.driver.parserQueue.resume() } }
            try await pty.write(try AttachmentWireFixture.presenceFrame(yourRole: "observer", writeMode: "shared", controllerDeviceName: "Other"))
            try await pty.write(try AttachmentWireFixture.presenceFrame(yourRole: "controller", writeMode: "shared", controllerDeviceName: "MyMac"))
            try await abaInActivity.wait("Activity processed epoch 3 + epoch 4 ABA", timeout: .seconds(5))

            release.release(); await core.driver.writer.drain()
            let sizeAfterABA = await attachment.size
            XCTAssertEqual(sizeAfterABA, TerminalSize(cols: 80, rows: 24), "ABA-invalidated epoch-2 forced resize must not mutate attachment.size")
            XCTAssertEqual(core.driver.inputGate.resizeAdmissionState().lastSubmittedResizeRevision, 0, "ABA-invalidated epoch-2 forced resize must not advance submitted revision")

            suspended = false; core.driver.parserQueue.resume()
            let (ft, payload) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(ft, AirTTYPTYFrame.resize, "Fresh epoch-4 promotion must emit single resize after Core resumes")
            XCTAssertEqual(try JSONSerialization.jsonObject(with: payload) as? NSDictionary, ["cols": 120, "rows": 40])
            XCTAssertEqual(resizeHookCalls.value, 2, "Attempt 1 rejected by ABA; only attempt 2 (epoch 4) reached wire")
            await core.detach()
        }
    }
}
