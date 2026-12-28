#if DEBUG
import Foundation
import os
import SSHMonShared
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

extension LocalPTYInitialControlClaimTests {
    /// Reads `admissionVersion` BEFORE checking `predicate` under a bounded deadline so no wakeup can be lost (P2-01).
    func waitForDeliveredGate(
        _ label: String,
        core: TerminalSessionCore,
        timeout: Duration = .seconds(5),
        predicate: @escaping @MainActor () -> Bool
    ) async throws {
        let gate = core.driver.inputGate
        try await withAirTTYTestDeadline(label, timeout: timeout) {
            while true {
                try Task.checkCancellation()
                let version = gate.currentAdmissionVersion
                if await predicate() { return }
                await gate.waitUntilAdmissionVersionChanges(from: version)
            }
        }
    }

    // MARK: - 5. R3 P1-01: Connection-Layer Wire-Boundary Fence Under Downstream Backpressure

    func testConditionalClaimBlockedAtWireBoundaryWhenConnectionLayerParsesOtherControllerUnderBackpressure() async throws {
        try await withAttachmentServer { server in
            let epoch = "wire-cond-claim"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-cc", ticket: "tcc"))
            let head = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-cc", replayFrom: 0, replayUntil: 0,
                role: "observer", writeMode: "exclusive", controllerDeviceName: nil
            ) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tcc", .upgrade(head, allowClientDisconnect: true))

            let claimParked = ConnectionScriptGate()
            let releaseClaim = ConnectionScriptGate()
            let presenceParsed = ConnectionScriptGate()
            defer { claimParked.release(); releaseClaim.release(); presenceParsed.release() }
            let afterParkReadStart = OSAllocatedUnfairLock(initialState: (armed: false, targetStart: 0, lastStart: 0))

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(.init(
                onReadStart: { count in
                    let shouldRelease = afterParkReadStart.withLock { state -> Bool in
                        state.lastStart = count
                        return state.armed && count >= state.targetStart
                    }
                    if shouldRelease { presenceParsed.release() }
                },
                onBeforeWireWrite: { frameType, _ in
                    if frameType == AirTTYPTYFrame.control {
                        claimParked.release()
                        do { try await releaseClaim.wait("release parked conditional claim", timeout: .seconds(5)) }
                        catch { XCTFail("parked conditional claim barrier failed: \(error)") }
                    }
                }
            ))

            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: TerminalSize(cols: 80, rows: 24),
                term: "xterm", requestContext: .init(source: .foreground)
            )
            let puller = TerminalEventPuller(attachment.events)
            await attachment.start(.new)
            _ = try await puller.next("attached")
            guard case .controlChanged(let initialCtrl) = try await puller.next("initial ctrl") else {
                return XCTFail("expected initial controlChanged")
            }
            XCTAssertFalse(initialCtrl.hasActiveController)
            XCTAssertEqual(initialCtrl.arbitrationEpoch, 1)
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tcc", timeout: .seconds(5))

            // Start conditional claim (`requireUncontrolled: true`) and park inside `onBeforeWireWrite`.
            // Downstream puller stays completely blocked (`isCurrent` still returns `true`).
            let claimTask = Task {
                try await attachment.claimControl(
                    forSessionID: "s-cc", expectedGeneration: 1, expectedReplayLeg: 0,
                    expectedArbitrationEpoch: 1, size: TerminalSize(cols: 80, rows: 24),
                    requireUncontrolled: true, isCurrent: { true }
                )
            }
            try await claimParked.wait("conditional claim parked before wire write", timeout: .seconds(5))

            // Inject presence_update(controllerId: 11) with role staying `.observer` (arbitrationEpoch unchanged).
            // Wait until connection reader finishes `activity.handleControl` and begins the next read (`onReadStart`).
            afterParkReadStart.withLock { state in
                state.armed = true
                state.targetStart = state.lastStart + 1
            }
            let presenceFrame = AirTTYStreamFrame.encode(
                AirTTYPTYFrame.control,
                Data(#"{"type":"presence_update","yourRole":"observer","writeMode":"exclusive","controllerId":11}"#.utf8)
            )
            try await pty.write(presenceFrame)
            try await presenceParsed.wait("connection layer parsed presence_update(controllerId: 11)", timeout: .seconds(5))

            // Release wire write while downstream STILL has not consumed the presence event!
            releaseClaim.release()
            let sent = try await claimTask.value
            XCTAssertFalse(sent, "P1-01: Connection layer must abort conditional claim once splitter saw controllerId: 11")

            // Verify zero claim_control frames were written before detach.
            await attachment.detach()
            let (firstFrameType, _) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(firstFrameType, AttachmentWireFixture.detachFrame, "Zero claim_control frames may precede detach")
        }
    }

    // MARK: - 6. R3 P1-02: Coalesced Initial Control State + Immediate End Consumes Eligibility Across retryAttach

    func testCoalescedInitialControlStateFollowedByImmediateEndConsumesEligibilityAcrossRetryAttach() async throws {
        let service = FakeConnectionService(defaultRoute: Self.localRoute)
        let ptyID = "pty-coalesced-consume"
        await service.fakePTYSessions.insert(makeSessionInfo(
            ptyID: ptyID, attachments: [.init(deviceName: "iPhone", isController: true)]
        ))
        service.scriptPTYMetadata([
            .init(ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                  control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "iPhone"),
                  accessScope: .owner),
            .init(ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                  control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: nil),
                  accessScope: .owner)
        ])
        let controller = try makeController(service: service)
        controller.attachExisting(ptySessionID: ptyID, initialControlClaim: .ifUncontrolled)
        let firstCore = try XCTUnwrap(controller.core)

        // Suspend parserQueue BEFORE first control state publishes so `.attached + controlState` is coalesced away by `.ended`.
        firstCore.driver.parserQueue.suspend()
        var parserResumed = false
        defer { if !parserResumed { firstCore.driver.parserQueue.resume() } }

        let firstHandle = try await nextAirTTYTestEvent(service.openedPTYHandles, "first handle opens")
        try await waitForDeliveredGate("first control state delivered while parser suspended", core: firstCore) {
            firstCore.hasObservedDeliveredControlState
        }
        XCTAssertFalse(controller.isAttached, "MainActor must not have observed .attached yet")

        // Immediately fail transport so `.ended` overwrites `.attached` on MainActor snapshot delivery.
        firstHandle.interruptTransport(AirTTYConnError(code: .invalidRequest, message: "immediate disconnect"))
        try await waitForDeliveredGate("ended delivered while parser suspended", core: firstCore) {
            firstCore.driver.inputGate.isInputClosed
        }
        firstCore.driver.parserQueue.resume()
        parserResumed = true

        try await waitForAirTTYTerminalState("controller settles into retryable ended state") {
            controller.canRetryAttachOnly && !controller.isAwaitingInitialControlClaim
        }

        // Other controller leaves before retryAttach -> eligibility was already consumed, MUST send 0 claims!
        await service.fakePTYSessions.insert(makeSessionInfo(ptyID: ptyID, attachments: []))
        controller.retryAttach()
        try await waitForAirTTYTerminalState("retry settles as observer without claiming") {
            controller.isAttached && controller.isObserverReadOnly && !controller.isAwaitingInitialControlClaim
                && service.openedPTYRequests.count == 2
        }
        await controller.core?.waitUntilParserIdle()
        XCTAssertEqual(service.ptyHandles.values.reduce(0) { $0 + $1.claimControlCount }, 0,
                       "P1-02: Coalesced initial control state followed by immediate end must permanently consume eligibility")
        await controller.detach()
    }

    // MARK: - 7. R3 P1-03: Coalesced Grant + Revoke Back To Identical Observer Never Leaves Banner Suppressed

    func testCoalescedGrantThenRevokeToIdenticalObserverClearsAwaitingAndRequestingState() async throws {
        let service = FakeConnectionService(defaultRoute: Self.localRoute)
        let ptyID = "pty-grant-revoke-coalesce"
        await service.fakePTYSessions.insert(makeSessionInfo(ptyID: ptyID))

        let demand = DemandLatch()
        let claimEntered = ConnectionScriptGate()
        let releaseClaim = ConnectionScriptGate()
        defer { claimEntered.release(); releaseClaim.release() }
        let wireCount = OSAllocatedUnfairLock(initialState: 0)

        let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let spy = TransportSpy(fake: fake, claim: {
            wireCount.withLock { $0 += 1 }
            claimEntered.release()
            do { try await releaseClaim.wait("release parked claim", timeout: .seconds(5)) }
            catch { XCTFail("parked claim wait failed: \(error)") }
            return true
        })

        let controller = try makeController(service: service)
        controller.startCustomTransport(spy, hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true))
        controller.createdPTYSessionID = ptyID
        controller.initialClaim = LogicalPTYInitialClaimState(
            ptySessionID: ptyID, boundCoreID: controller.core.map(ObjectIdentifier.init), phase: .armed(.ifUncontrolled)
        )
        controller.isAwaitingInitialControlClaim = true
        let core = try XCTUnwrap(controller.core)

        let idleObserver = AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: nil)
        await demand.wait(count: 1)
        await fake.inject(.attached(makeTestAttachedInfo(sessionID: "s-grc", ptySessionID: ptyID)))
        await fake.inject(.controlChanged(idleObserver))
        await demand.wait(count: 3)
        try await claimEntered.wait("initial claim entered transport", timeout: .seconds(5))

        // Suspend parserQueue, inject `.controller` BEFORE `claimControl` returns so `current != admission` on return,
        // then release `claimControl` so `pendingGrantPublish` owns the wait, then demote back to identical `idleObserver`.
        core.driver.parserQueue.suspend()
        var parserResumed = false
        defer { if !parserResumed { core.driver.parserQueue.resume() } }

        await fake.inject(.controlChanged(AirTTYPTYControlState(role: .controller, writeMode: "exclusive")))
        try await waitForDeliveredGate("grant delivered while parser suspended", core: core) {
            core.deliveredArbitrationSnapshot.role == .controller
        }
        releaseClaim.release()
        try await waitForAirTTYTerminalState("pendingGrantPublish installs waitingForControl") {
            controller.isRequestingControl && controller.isAwaitingInitialControlClaim
        }
        await controller.initialClaimTask?.value
        XCTAssertTrue(controller.isRequestingControl && controller.isAwaitingInitialControlClaim)

        await fake.inject(.controlChanged(idleObserver))
        try await waitForDeliveredGate("revoke back to identical idleObserver delivered", core: core) {
            core.deliveredArbitrationSnapshot.role == .observer
        }
        core.driver.parserQueue.resume()
        parserResumed = true
        await core.waitUntilParserIdle()

        try await waitForAirTTYTerminalState("coalesced grant+revoke clears both waiting states") {
            !controller.isRequestingControl && !controller.isAwaitingInitialControlClaim && controller.isObserverReadOnly
        }
        XCTAssertEqual(wireCount.withLock { $0 }, 1)
        await controller.detach()
    }

    // MARK: - 8. R4 P1-01: Manual Unconditional requestControl() Supersedes Parked Conditional Claim

    func testManualRequestControlSupersedesParkedConditionalClaimAndSucceedsEvenWhenOtherControllerArrives() async throws {
        try await withAttachmentServer { server in
            let epoch = "manual-supersede-cond"
            await server.enqueue(scriptEvents, .stream(epoch: epoch, try AttachmentWireFixture.sseSnapshot(epoch: epoch)))
            await server.enqueue(scriptTicket, try AttachmentWireFixture.ticketReply(sessionID: "s-ms", ticket: "tms"))
            let head = try AttachmentWireFixture.sessionFrame(
                ptySessionID: "pty-ms", replayFrom: 0, replayUntil: 0,
                role: "observer", writeMode: "exclusive", controllerDeviceName: nil
            ) + AttachmentWireFixture.routeFrame()
            await server.enqueue("GET /v1/conn/stream/pty?ticket=tms", .upgrade(head, allowClientDisconnect: true))

            let condParked = ConnectionScriptGate()
            let releaseCond = ConnectionScriptGate()
            let presenceParsed = ConnectionScriptGate()
            defer { condParked.release(); releaseCond.release(); presenceParsed.release() }
            let controlAttempt = AirTTYTestCounter()
            let afterParkReadStart = OSAllocatedUnfairLock(initialState: (armed: false, targetStart: 0, lastStart: 0))

            let client = ConnectionClient(transport: server)
            client.setPTYReadHooks(.init(
                onReadStart: { count in
                    let shouldRelease = afterParkReadStart.withLock { state -> Bool in
                        state.lastStart = count
                        return state.armed && count >= state.targetStart
                    }
                    if shouldRelease { presenceParsed.release() }
                },
                onBeforeWireWrite: { frameType, _ in
                    if frameType == AirTTYPTYFrame.control && controlAttempt.increment() == 1 {
                        condParked.release()
                        do { try await releaseCond.wait("release parked conditional claim", timeout: .seconds(5)) }
                        catch { XCTFail("parked conditional claim barrier failed: \(error)") }
                    }
                }
            ))
            let attachment = AirTTYTerminalAttachment(
                service: client, target: connectionTestTarget, size: TerminalSize(cols: 80, rows: 24),
                term: "xterm", requestContext: .init(source: .foreground)
            )
            let core = TerminalSessionCore(
                transport: attachment, appearance: makeIsolatedAppearance(),
                checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
                hostingResolver: TestHostingResolver(.localDaemon), initialSize: .init(cols: 80, rows: 24)
            )
            core.start()
            try await waitForAirTTYTerminalState("core attached as uncontrolled observer") {
                if case .attached = core.state.link, core.state.controlState?.role == .observer { return true }
                return false
            }
            let pty = try await server.request("GET /v1/conn/stream/pty?ticket=tms", timeout: .seconds(5))

            // 1. Start conditional claim and park its wire write.
            let condTask = Task { @MainActor in
                await core.claimInitialControlOnce(expectedPTYSessionID: "pty-ms", requireUncontrolled: true)
            }
            try await condParked.wait("conditional claim parked before wire write", timeout: .seconds(5))

            // 2. While conditional claim is parked with identical admission, user triggers manual requestControl()!
            //    Core must NOT coalesce manual requestControl() behind the conditional claim.
            let manualTask = Task { @MainActor in await core.requestControl() }
            await Task.yield()

            // 3. Inject another controller at connection layer BEFORE releasing the parked conditional claim.
            afterParkReadStart.withLock { state in
                state.armed = true
                state.targetStart = state.lastStart + 1
            }
            try await pty.write(AirTTYStreamFrame.encode(
                AirTTYPTYFrame.control,
                Data(#"{"type":"presence_update","yourRole":"observer","writeMode":"exclusive","controllerId":11}"#.utf8)
            ))
            try await presenceParsed.wait("connection parsed controllerId 11", timeout: .seconds(5))

            // 4. Release parked write: conditional claim aborts at wire boundary, manual claim writes and succeeds!
            releaseCond.release()
            let (condResult, manualResult) = await (condTask.value, manualTask.value)
            XCTAssertNotEqual(condResult, .submitted, "Conditional claim must abort when other controller appeared")
            XCTAssertEqual(manualResult, .submitted, "P1-01: Manual requestControl() must supersede conditional claim and submit")

            let (firstType, _) = try await pty.readFrame(timeout: .seconds(5))
            XCTAssertEqual(firstType, AirTTYPTYFrame.control, "Manual claim_control frame must be written on wire")
            await core.detach()
        }
    }

    // MARK: - 9. R4 P1-02: applyReplayBoundary Records Irreversible otherControllerObservedSeq

    func testReplayBoundaryWithOtherControllerFollowedByPresenceClearPreservesHasObservedOtherController() throws {
        let initial = AirTTYPTYSessionControlMessage(
            ptySessionId: "pty-rb", resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
            control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: nil),
            accessScope: .owner
        )
        var splitter = try AirTTYPTYFrameSplitter(session: initial)
        XCTAssertFalse(splitter.hasObservedOtherController)
        XCTAssertEqual(splitter.otherControllerObservedSeq, 0)

        let decoder = AirTTYConnectionJSON.makeDecoder()
        let boundary = try decoder.decode(AirTTYPTYReplayBoundaryControlMessage.self, from: Data(
            #"{"type":"replayBoundary","currentOffset":0,"shellGeneration":1,"control":{"role":"observer","writeMode":"exclusive","controllerDeviceName":"iPhone"}}"#.utf8
        ))
        _ = try splitter.applyReplayBoundary(boundary)
        XCTAssertEqual(splitter.otherControllerObservedSeq, 1)
        XCTAssertTrue(splitter.hasObservedOtherController)

        let cleared = try decoder.decode(AirTTYPTYControlPayload.self, from: Data(
            #"{"type":"presence_update","yourRole":"observer","writeMode":"exclusive","controllerId":0}"#.utf8
        ))
        _ = try splitter.applyPresenceUpdate(cleared)
        XCTAssertFalse(splitter.controlState.hasActiveController)
        XCTAssertEqual(splitter.otherControllerObservedSeq, 1)
        XCTAssertTrue(splitter.hasObservedOtherController, "P1-02: Replay boundary controller appearance must remain irreversible")
    }

    // MARK: - 10. R4 P1-03: Late Callback From Previous Ended Core Cannot Consume New restart() .creator Claim

    func testLatePreviousCoreObservationDuringRestartDoesNotConsumeNewManagedCreateCreatorClaim() async throws {
        let service = FakeConnectionService(defaultRoute: Self.localRoute)
        let sessionID = UUID()
        let ptyID = sessionID.uuidString
        await service.fakePTYSessions.insert(makeSessionInfo(ptyID: ptyID))
        service.scriptPTYMetadata([
            .init(ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                  control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive"), accessScope: .owner),
            .init(ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                  control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive"), accessScope: .owner)
        ])
        let createEntered = ConnectionScriptGate()
        let releaseCreate = ConnectionScriptGate()
        defer { createEntered.release(); releaseCreate.release() }
        let launcher = BlockingLocalPTYLauncher { request in
            createEntered.release()
            try await releaseCreate.wait("release restart create", timeout: .seconds(5))
            return AirTTYLocalPTYLaunchResult(ptySessionID: request.sessionID.uuidString)
        }
        let controller = try makeController(service: service, launcher: launcher, sessionID: sessionID)
        controller.attachExisting(ptySessionID: ptyID, initialControlClaim: .never)
        try await waitForAirTTYTerminalState("initial core attached with control state") { controller.isAttached }
        let oldCore = try XCTUnwrap(controller.core)
        let oldHandle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
        oldHandle.scriptExitCode(0); oldHandle.finishOutput()
        try await waitForAirTTYTerminalState("old core ended") {
            if case .ended(0, nil) = controller.state?.link { return true }
            return false
        }
        XCTAssertTrue(oldCore.hasObservedDeliveredControlState)

        // Start restart() (sets .armed(.creator) while oldCore is still mounted as `controller.core`),
        // then fire a late observation callback from oldCore BEFORE createLocalPTY returns!
        controller.restart(request: AirTTYLocalPTYLaunchRequest(sessionID: sessionID, cwd: "/tmp"))
        try await createEntered.wait("restart create entered", timeout: .seconds(5))
        XCTAssertTrue(controller.core === oldCore)
        controller.handleObservedCoreUpdate(oldCore)
        XCTAssertTrue(controller.isAwaitingInitialControlClaim, "Late old-core update must not clear new launch wait")

        releaseCreate.release()
        await controller.waitForLaunchSettlement()
        try await waitForAirTTYTerminalState("new restarted PTY submits one-shot .creator claim") {
            controller.isAttached && controller.isRequestingControl && service.openedPTYRequests.count == 2
        }
        let newHandle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[1].sessionID])
        XCTAssertEqual(newHandle.claimControlCount, 1, "P1-03: New managed create must retain .creator eligibility")
        await controller.detach()
    }
}

private struct BlockingLocalPTYLauncher: AirTTYLocalPTYLaunching, Sendable {
    let handler: @Sendable (AirTTYLocalPTYLaunchRequest) async throws -> AirTTYLocalPTYLaunchResult
    func createLocalPTY(_ request: AirTTYLocalPTYLaunchRequest) async throws -> AirTTYLocalPTYLaunchResult {
        try await handler(request)
    }
}
#endif
