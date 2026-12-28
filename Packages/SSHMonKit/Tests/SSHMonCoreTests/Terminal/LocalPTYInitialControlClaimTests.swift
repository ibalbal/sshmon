#if DEBUG
import Foundation
import os
import SSHMonShared
import SSHMonTestSupport
import XCTest
@testable import SSHMonCore

@MainActor
final class LocalPTYInitialControlClaimTests: XCTestCase {
    static let localRoute = AirTTYRoute(
        kind: .local, engine: nil, via: nil, rttMs: 0,
        bypassTUN: false, interface: nil, peerService: nil,
        observedAt: Date(timeIntervalSince1970: 1_765_171_200)
    )

    func makeController(
        service: any ConnectionService,
        launcher: (any AirTTYLocalPTYLaunching)? = nil,
        sessionID: UUID = UUID()
    ) throws -> AirTTYLocalPTYSessionController {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-initial-claim-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: dir.path) {
                    try FileManager.default.removeItem(at: dir)
                }
            } catch {
                XCTFail("Failed to remove temp dir: \(error)")
            }
        }
        return AirTTYLocalPTYSessionController(
            id: sessionID,
            displayName: "zsh",
            appearanceStore: TerminalAppearanceStore(defaults: AirTTYPreferences()),
            checkpoints: TerminalCheckpointStore(directory: dir),
            checkpointing: nil,
            hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
            connectionService: service,
            launcher: launcher,
            initialSize: TerminalSize(cols: 90, rows: 28)
        )
    }

    func makeSessionInfo(
        ptyID: String,
        openerKind: AirTTYPTYSessionInfo.Opener.Kind = .thisDevice,
        attachments: [AirTTYPTYSessionInfo.AttachedDevice] = []
    ) -> AirTTYPTYSessionInfo {
        let now = Date()
        return AirTTYPTYSessionInfo(
            ptySessionID: ptyID, shellGeneration: 1, name: "shell", nameIsDefault: true,
            opener: .init(
                kind: openerKind, deviceName: "This Mac",
                shareID: openerKind == .share ? "share-1" : nil,
                shareLabel: nil, shareExpiresAt: nil
            ),
            route: Self.localRoute, serverID: nil, labels: nil, attachments: attachments,
            cols: 90, rows: 28, baseOffset: 0, currentOffset: 0, exited: false, exitCode: nil,
            createdAt: now, lastActivityAt: now, detachedAt: attachments.isEmpty ? now : nil
        )
    }

    // MARK: - 1. Wire Contract & Atomic control_denied Identity Updates (P1-06)

    func testPresenceUpdateAndControlDeniedPopulateControllerIDAndAtomicallyUpdateIdentity() throws {
        let initial = AirTTYPTYControlState(role: .observer, writeMode: "exclusive")
        XCTAssertFalse(initial.hasActiveController)
        XCTAssertNil(initial.controllerID)

        let session = AirTTYPTYSessionControlMessage(
            ptySessionId: "pty-ctrl-id", resumed: true, replayFrom: 0, replayUntil: 0,
            shellGeneration: 1, control: initial, accessScope: .owner
        )
        var splitter = try AirTTYPTYFrameSplitter(session: session)
        let decoder = AirTTYConnectionJSON.makeDecoder()

        // Unnamed active controller via presence_update -> hasActiveController == true, excluded from wire Codable/Equatable/Hashable.
        let unnamed = try decoder.decode(AirTTYPTYControlPayload.self, from: Data(
            #"{"type":"presence_update","yourRole":"observer","writeMode":"exclusive","controllerId":42}"#.utf8
        ))
        guard case .controlChanged(let unnamedState)? = try splitter.applyPresenceUpdate(unnamed).first else {
            return XCTFail("Expected .controlChanged")
        }
        XCTAssertEqual(unnamedState.controllerID, 42)
        XCTAssertNil(unnamedState.controllerDeviceName)
        XCTAssertTrue(unnamedState.hasActiveController)
        XCTAssertEqual(unnamedState, initial)
        XCTAssertEqual(unnamedState.hashValue, initial.hashValue)

        let wireJSON = String(decoding: try AirTTYConnectionJSON.makeEncoder().encode(unnamedState), as: UTF8.self)
        XCTAssertFalse(wireJSON.contains("controllerID"))
        XCTAssertFalse(wireJSON.contains("controllerId"))

        // Named active controller (iPhone, id 42).
        let named = try decoder.decode(AirTTYPTYControlPayload.self, from: Data(
            #"{"type":"presence_update","yourRole":"observer","writeMode":"exclusive","controllerDeviceName":"iPhone","controllerId":42}"#.utf8
        ))
        _ = try splitter.applyPresenceUpdate(named)
        XCTAssertEqual(splitter.controlState.controllerDeviceName, "iPhone")
        XCTAssertEqual(splitter.controlState.controllerID, 42)

        // P1-06a: control_denied carrying ONLY controllerId=77 (named -> unnamed) MUST clear stale "iPhone".
        let switchedToUnnamed = try decoder.decode(AirTTYPTYControlPayload.self, from: Data(
            #"{"type":"control_denied","controllerId":77,"reason":"held"}"#.utf8
        ))
        let switchedEvents = try splitter.applyControlDenied(switchedToUnnamed)
        guard case .controlChanged(let switchedState)? = switchedEvents.first else {
            return XCTFail("Expected .controlChanged before .controlDenied, got \(switchedEvents)")
        }
        XCTAssertEqual(switchedState.controllerID, 77)
        XCTAssertNil(switchedState.controllerDeviceName, "Switching controllerId must clear stale previous deviceName")
        XCTAssertTrue(switchedState.hasActiveController)

        // Restore named iPhone, then P1-06b: control_denied carrying ONLY controllerId=0 MUST clear BOTH ID and deviceName.
        _ = try splitter.applyPresenceUpdate(named)
        let clearedByDenial = try decoder.decode(AirTTYPTYControlPayload.self, from: Data(
            #"{"type":"control_denied","controllerId":0,"reason":"observer"}"#.utf8
        ))
        let clearedEvents = try splitter.applyControlDenied(clearedByDenial)
        guard case .controlChanged(let clearedState)? = clearedEvents.first else {
            return XCTFail("Expected .controlChanged when clearing controller")
        }
        XCTAssertNil(clearedState.controllerID)
        XCTAssertNil(clearedState.controllerDeviceName, "Clearing controllerId to 0 must also clear stale deviceName")
        XCTAssertFalse(clearedState.hasActiveController)
    }

    // MARK: - 2. Strict One-Shot Per Logical PTY, Active Controller, Guest & Share Opener Guards (P1-01, P1-02)

    func testIfUncontrolledAutoClaimsOnceAcrossLogicalPTYReattachAndBlocksControlledGuestShareAndListFailure() async throws {
        // A. Uncontrolled owner restore auto-claims ONCE; losing control, reconnecting, AND calling attachExisting
        //    again for the same logical PTY sends 0 additional claims (cumulative == 1, P1-01).
        do {
            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            let ptyID = "pty-oneshot-logical"
            await service.fakePTYSessions.insert(makeSessionInfo(ptyID: ptyID))
            service.scriptPTYMetadata([
                .init(
                    ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                    control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: nil),
                    accessScope: .owner
                ),
                .init(
                    ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                    control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: nil),
                    accessScope: .owner
                )
            ])
            let controller = try makeController(service: service)
            controller.attachExisting(ptySessionID: ptyID, initialControlClaim: .ifUncontrolled)
            try await waitForAirTTYTerminalState("first attach submits one-shot claim") {
                controller.isAttached && controller.isRequestingControl
            }
            let firstHandle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            XCTAssertEqual(firstHandle.claimControlCount, 1)

            firstHandle.emitEvent(.controlChanged(AirTTYPTYControlState(
                role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac", controlLease: "lease-1"
            )))
            try await waitForAirTTYTerminalState("promoted to controller") {
                controller.state?.controlRole == .controller && !controller.isAwaitingInitialControlClaim
            }

            // Demote, disconnect, and reattach the SAME logical PTY via attachExisting(.ifUncontrolled).
            firstHandle.emitEvent(.controlChanged(AirTTYPTYControlState(
                role: .observer, writeMode: "exclusive", controllerDeviceName: "MacBook Neo"
            )))
            try await waitForAirTTYTerminalState("demoted to observer") { controller.isObserverReadOnly }
            firstHandle.scriptExitCode(nil)
            firstHandle.finishOutput()
            try await waitForAirTTYTerminalState("first core disconnected") {
                if case .ended(nil, nil) = controller.state?.link { return true }
                return false
            }

            controller.attachExisting(ptySessionID: ptyID, initialControlClaim: .ifUncontrolled)
            try await waitForAirTTYTerminalState("same-PTY reattach settles without claiming") {
                controller.isAttached && controller.isObserverReadOnly && service.openedPTYRequests.count == 2
            }
            await controller.core?.waitUntilParserIdle()
            let secondHandle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[1].sessionID])
            XCTAssertEqual(secondHandle.claimControlCount, 0, "Same logical PTY reattach must NEVER auto-claim a second time")
            XCTAssertEqual(firstHandle.claimControlCount + secondHandle.claimControlCount, 1)
            XCTAssertFalse(controller.isAwaitingInitialControlClaim)
            await controller.detach()
        }

        // B. Shared visitor PTY (opener.kind == .share) with accessScope == .owner NEVER auto-claims (P1-02).
        do {
            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            let ptyID = "pty-share-owner-scope"
            await service.fakePTYSessions.insert(makeSessionInfo(ptyID: ptyID, openerKind: .share))
            service.scriptPTYMetadata([
                .init(
                    ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                    control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: nil),
                    accessScope: .owner
                )
            ])
            let controller = try makeController(service: service)
            controller.attachExisting(ptySessionID: ptyID, initialControlClaim: .ifUncontrolled)
            try await waitForAirTTYTerminalState("share opener blocked even under .owner scope") {
                controller.isAttached && controller.isObserverReadOnly && !controller.isAwaitingInitialControlClaim
            }
            await controller.core?.waitUntilParserIdle()
            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            XCTAssertEqual(handle.claimControlCount, 0)
            XCTAssertNil(controller.lastControlClaimError)
            await controller.detach()
        }

        // C. Guest accessScope (.guest) and named controller ("MacBook Neo") and failing ptySessions.list all send 0 claims.
        do {
            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            let ptyID = "pty-guest-scope"
            service.scriptPTYMetadata([
                .init(
                    ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                    control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: nil),
                    accessScope: .guest
                )
            ])
            let controller = try makeController(service: service)
            controller.attachExisting(ptySessionID: ptyID, initialControlClaim: .ifUncontrolled)
            try await waitForAirTTYTerminalState("guest scope stays observer") {
                controller.isAttached && controller.isObserverReadOnly && !controller.isAwaitingInitialControlClaim
            }
            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            XCTAssertEqual(handle.claimControlCount, 0)
            await controller.detach()
        }

        // D. P0-01: reconcileIndeterminateCreation for .share + .owner -> first attach FAILS -> retryAttach()
        //    MUST keep eligibility permanently consumed (0 claims across ALL handles, never re-deriving .creator).
        do {
            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            let sessionID = UUID()
            let ptyID = sessionID.uuidString
            await service.fakePTYSessions.insert(makeSessionInfo(ptyID: ptyID, openerKind: .share))
            service.scriptErrors([AirTTYConnError(code: .invalidRequest, message: "transient")], for: .openPTY)
            service.scriptPTYMetadata([
                .init(
                    ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                    control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: nil),
                    accessScope: .owner
                )
            ])
            let launcher = ScriptedLocalPTYLauncher(results: [.failure(.indeterminate(message: "lost"))])
            let controller = try makeController(service: service, launcher: launcher, sessionID: sessionID)
            controller.start(request: AirTTYLocalPTYLaunchRequest(sessionID: sessionID, cwd: "/tmp"))
            await controller.waitForLaunchSettlement()
            let found = await controller.reconcileIndeterminateCreation()
            XCTAssertTrue(found)
            try await waitForAirTTYTerminalState("reconciled share first attach fails and exposes retryAttach") {
                controller.canRetryAttachOnly && !controller.isAwaitingInitialControlClaim
                    && service.openedPTYRequests.count == 1
            }

            controller.retryAttach()
            try await waitForAirTTYTerminalState("reconciled share retry attaches as observer without claiming") {
                controller.isAttached && controller.isObserverReadOnly && !controller.isAwaitingInitialControlClaim
                    && service.openedPTYRequests.count == 2
            }
            await controller.core?.waitUntilParserIdle()
            XCTAssertEqual(service.ptyHandles.values.reduce(0) { $0 + $1.claimControlCount }, 0,
                           "P0-01: .indeterminate -> .share + .owner -> attach fail -> retryAttach must send 0 claims")
            await controller.detach()
        }

        // E. P1-02: attachExisting(.ifUncontrolled) failing BEFORE receiving control state preserves .ifUncontrolled
        //    for retryAttach() (claims ONCE on retry), then a subsequent disconnect + retryAttach() sends 0 more claims.
        do {
            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            let ptyID = "pty-retry-preserves-ifuncontrolled"
            await service.fakePTYSessions.insert(makeSessionInfo(ptyID: ptyID))
            service.scriptErrors([AirTTYConnError(code: .invalidRequest, message: "transient attach fail")], for: .openPTY)
            service.scriptPTYMetadata([
                .init(ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                      control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive"), accessScope: .owner),
                .init(ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                      control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive"), accessScope: .owner)
            ])
            let controller = try makeController(service: service)
            controller.attachExisting(ptySessionID: ptyID, initialControlClaim: .ifUncontrolled)
            try await waitForAirTTYTerminalState("first restore attach fails before control state") {
                controller.canRetryAttachOnly && !controller.isAwaitingInitialControlClaim
            }
            controller.retryAttach()
            try await waitForAirTTYTerminalState("retryAttach inherits .ifUncontrolled and submits one-shot claim") {
                controller.isAttached && controller.isRequestingControl
            }
            let retryHandle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[1].sessionID])
            XCTAssertEqual(retryHandle.claimControlCount, 1)
            retryHandle.emitEvent(.controlChanged(AirTTYPTYControlState(role: .controller, writeMode: "exclusive")))
            try await waitForAirTTYTerminalState("retry promoted to controller") {
                controller.state?.controlRole == .controller && !controller.isAwaitingInitialControlClaim
            }
            retryHandle.emitEvent(.controlChanged(AirTTYPTYControlState(role: .observer, writeMode: "exclusive")))
            try await waitForAirTTYTerminalState("demoted before second disconnect") { controller.isObserverReadOnly }
            retryHandle.scriptExitCode(nil); retryHandle.finishOutput()
            try await waitForAirTTYTerminalState("disconnected after consumed claim") {
                if case .ended(nil, nil) = controller.state?.link { return true }
                return false
            }
            controller.retryAttach()
            try await waitForAirTTYTerminalState("second retry stays observer without re-claiming") {
                controller.isAttached && controller.isObserverReadOnly && !controller.isAwaitingInitialControlClaim
                    && service.openedPTYRequests.count == 3
            }
            await controller.core?.waitUntilParserIdle()
            XCTAssertEqual(service.ptyHandles.values.reduce(0) { $0 + $1.claimControlCount }, 1)
            await controller.detach()
        }
    }

    // MARK: - 3. Decoded Session vs Unnamed Controller & Pre-Submit Presence Race (P1-03)

    func testDecodedSessionWithoutControllerIDDoesNotStealFromUnnamedControllerAndAbortsPreSubmitRace() async throws {
        // A. Real JSON-decoded session.control (controllerDeviceName == nil, controllerID == nil) while live host
        //    has an unnamed active controller (deviceName: "", isController: true) and presence_update has NOT arrived yet.
        do {
            let decodedSession = try AirTTYConnectionJSON.makeDecoder().decode(
                AirTTYPTYSessionControlMessage.self,
                from: Data(#"{"type":"session","ptySessionId":"pty-unnamed","resumed":true,"replayFrom":0,"replayUntil":0,"shellGeneration":1,"control":{"role":"observer","writeMode":"exclusive"},"accessScope":"owner"}"#.utf8)
            )
            XCTAssertNil(decodedSession.control.controllerDeviceName)
            XCTAssertNil(decodedSession.control.controllerID)
            XCTAssertFalse(decodedSession.control.hasActiveController)

            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            await service.fakePTYSessions.insert(makeSessionInfo(
                ptyID: "pty-unnamed",
                attachments: [.init(deviceName: "", isController: true)]
            ))
            service.scriptPTYMetadata([
                .init(
                    ptySessionID: "pty-unnamed", resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                    control: decodedSession.control, accessScope: decodedSession.accessScope
                )
            ])
            let controller = try makeController(service: service)
            controller.attachExisting(ptySessionID: "pty-unnamed", initialControlClaim: .ifUncontrolled)
            try await waitForAirTTYTerminalState("unnamed controller blocks claim before presence_update arrives") {
                controller.isAttached && controller.isObserverReadOnly && !controller.isAwaitingInitialControlClaim
            }
            await controller.core?.waitUntilParserIdle()
            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            XCTAssertEqual(handle.claimControlCount, 0, "Must NEVER steal control from unnamed active controller")
            XCTAssertNil(controller.lastControlClaimError)
            await controller.detach()
        }

        // B. Idle observer arrives FIRST, then unnamed active controller (controllerID = 9) arrives on delivered
        //    while parserQueue is suspended BEFORE claimInitialControlOnce submits -> ZERO wire claims!
        do {
            let demand = DemandLatch()
            let wireCount = OSAllocatedUnfairLock(initialState: 0)
            let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
            let spy = TransportSpy(fake: fake, claim: {
                wireCount.withLock { $0 += 1 }
                return true
            })
            let core = TerminalSessionCore(
                transport: spy, appearance: makeIsolatedAppearance(),
                checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
                hostingResolver: TestHostingResolver(.localDaemon), initialSize: .init(cols: 80, rows: 24),
                scheduler: ManualTerminalSessionScheduler()
            )
            core.start()
            await demand.wait(count: 1)
            await fake.inject(.attached(makeTestAttachedInfo(sessionID: "s-seq", ptySessionID: "pty-seq")))
            await fake.inject(.controlChanged(AirTTYPTYControlState(role: .observer, writeMode: "exclusive")))
            await demand.wait(count: 3)
            await core.waitUntilParserIdle()

            // Now suspend parserQueue and inject unnamed controller presence_update BEFORE invoking claim.
            core.driver.parserQueue.suspend()
            await fake.inject(.controlChanged(AirTTYPTYControlState(
                role: .observer, writeMode: "exclusive", controllerDeviceName: nil, controllerID: 9
            )))
            await demand.wait(count: 4)

            let outcome = await core.claimInitialControlOnce(expectedPTYSessionID: "pty-seq", requireUncontrolled: true)
            core.driver.parserQueue.resume()
            await core.waitUntilParserIdle()

            XCTAssertEqual(outcome, .unavailable)
            XCTAssertEqual(wireCount.withLock { $0 }, 0)
            await core.detach()
        }
    }

    // MARK: - 4. Post-Submit Convergence Without control_denied, Including Transient nil -> 11 -> nil (P1-01/P1-04)

    func testSubmittedIfUncontrolledWaitConvergesWhenAnotherControllerAppearsEvenTransientlyWithoutDenial() async throws {
        // A. Persistent named & unnamed other controller without control_denied.
        for otherControl in [
            AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "iPhone"),
            AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: nil, controllerID: 11)
        ] {
            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            let ptyID = "pty-converge-\(otherControl.controllerID ?? 0)"
            await service.fakePTYSessions.insert(makeSessionInfo(ptyID: ptyID))
            service.scriptPTYMetadata([
                .init(ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                      control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive"), accessScope: .owner)
            ])
            let controller = try makeController(service: service)
            controller.attachExisting(ptySessionID: ptyID, initialControlClaim: .ifUncontrolled)
            try await waitForAirTTYTerminalState("claim submitted and waiting") {
                controller.isAttached && controller.isRequestingControl && controller.isAwaitingInitialControlClaim
            }
            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            XCTAssertEqual(handle.claimControlCount, 1)

            handle.emitEvent(.controlChanged(otherControl))
            try await waitForAirTTYTerminalState("waiting state and banner suppression clear without control_denied") {
                !controller.isRequestingControl && !controller.isAwaitingInitialControlClaim && controller.isObserverReadOnly
            }
            await controller.detach()
        }

        // B. P1-01: Transient nil -> 11 -> nil injected into delivered gate while parserQueue is blocked (zero denial)
        //    MUST irreversibly settle BOTH isRequestingControl AND isAwaitingInitialControlClaim with cumulative count == 1.
        do {
            let service = FakeConnectionService(defaultRoute: Self.localRoute)
            let ptyID = "pty-transient-controller"
            await service.fakePTYSessions.insert(makeSessionInfo(ptyID: ptyID))
            service.scriptPTYMetadata([
                .init(ptySessionID: ptyID, resumed: true, replayFrom: 0, replayUntil: 0, shellGeneration: 1,
                      control: AirTTYPTYControlState(role: .observer, writeMode: "exclusive"), accessScope: .owner)
            ])
            let controller = try makeController(service: service)
            controller.attachExisting(ptySessionID: ptyID, initialControlClaim: .ifUncontrolled)
            try await waitForAirTTYTerminalState("transient test claim submitted") {
                controller.isAttached && controller.isRequestingControl && controller.isAwaitingInitialControlClaim
            }
            let core = try XCTUnwrap(controller.core)
            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            XCTAssertEqual(handle.claimControlCount, 1)

            core.driver.parserQueue.suspend()
            var parserResumed = false
            defer { if !parserResumed { core.driver.parserQueue.resume() } }
            handle.emitEvent(.controlChanged(AirTTYPTYControlState(
                role: .observer, writeMode: "exclusive", controllerDeviceName: nil, controllerID: 11
            )))
            handle.emitEvent(.controlChanged(AirTTYPTYControlState(
                role: .observer, writeMode: "exclusive", controllerDeviceName: nil, controllerID: nil
            )))
            try await waitForDeliveredGate("both transient events delivered to gate", core: core) {
                let snap = core.deliveredArbitrationSnapshot
                return snap.otherControllerObservedSeq > 0 && !snap.hasActiveController
            }
            core.driver.parserQueue.resume()
            parserResumed = true
            await core.waitUntilParserIdle()
            try await waitForAirTTYTerminalState("transient nil -> 11 -> nil settles both waits") {
                !controller.isRequestingControl && !controller.isAwaitingInitialControlClaim && controller.isObserverReadOnly
            }
            XCTAssertEqual(handle.claimControlCount, 1)
            await controller.detach()
        }
    }
}
#endif
