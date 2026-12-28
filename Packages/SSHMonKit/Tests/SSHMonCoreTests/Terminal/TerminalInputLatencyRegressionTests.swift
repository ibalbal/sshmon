#if DEBUG
import Foundation
import Observation
import os
import SSHMonShared
import SSHMonTestSupport
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalInputLatencyRegressionTests: XCTestCase {
    private static let controllerState = AirTTYPTYControlState(
        role: .controller,
        writeMode: "exclusive",
        controllerDeviceName: "This Mac"
    )
    private static let observerState = AirTTYPTYControlState(
        role: .observer,
        writeMode: "exclusive",
        controllerDeviceName: "Other Device"
    )

    // MARK: - 1. L10n Resolved Language Caching & Invalidation

    func testL10nResolvedLanguageCodeCachesAndInvalidatesCleanly() {
        let original = L10n.currentLanguage
        defer {
            L10n.currentLanguage = original
            L10n.invalidateSystemLanguageCache()
        }

        L10n.currentLanguage = .en
        XCTAssertEqual(L10n.resolvedLanguageCode, "en")
        XCTAssertEqual(L10n.resolvedLanguageCode, "en")

        L10n.currentLanguage = .zhHans
        XCTAssertEqual(L10n.resolvedLanguageCode, "zh-Hans")

        L10n.currentLanguage = .system
        let systemFirst = L10n.resolvedLanguageCode
        XCTAssertTrue(systemFirst == "en" || systemFirst == "zh-Hans")
        L10n.invalidateSystemLanguageCache()
        XCTAssertEqual(L10n.resolvedLanguageCode, systemFirst)
    }

    // MARK: - 2. Immediate Lifecycle Publish vs Coalesced High-Frequency Output

    func testLifecycleTransitionsFlushImmediatelyWhileHighFrequencyEventsStillCoalesce() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let core = TerminalSessionCore(
            transport: fake,
            appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            initialSize: .init(cols: 80, rows: 24),
            scheduler: scheduler,
            framePublishInterval: .milliseconds(16)
        )
        core.start()
        await demand.wait(count: 1)

        // 1. .attached flushes immediately at 0 ms (without advancing manual 16 ms clock).
        await fake.inject(.attached(makeTestAttachedInfo(sessionID: "imm-1", ptySessionID: "pty-imm")))
        await demand.wait(count: 2)
        await core.waitUntilParserProcessed()
        XCTAssertEqual(core.statePublishCount, 1, ".attached must publish immediately without 16ms delay")
        if case .attached(let info) = core.state.link {
            XCTAssertEqual(info.ptySessionID, "pty-imm")
        } else {
            XCTFail("Expected .attached link, got \(core.state.link)")
        }

        // 2. .controlChanged (role change) flushes immediately at 0 ms.
        await fake.inject(.controlChanged(Self.controllerState))
        await demand.wait(count: 3)
        await core.waitUntilParserProcessed()
        XCTAssertEqual(core.statePublishCount, 2, ".controlChanged transition must publish immediately")
        XCTAssertEqual(core.state.controlRole, .controller)
        XCTAssertTrue(core.state.canWrite)

        // 3. Duplicate identical .controlChanged does NOT force an extra immediate publish.
        await fake.inject(.controlChanged(Self.controllerState))
        await demand.wait(count: 4)
        await core.waitUntilParserProcessed()
        XCTAssertEqual(core.statePublishCount, 2, "Identical .controlChanged must not force an extra publish")

        // 4. High-frequency .output + .input + .controlDenied STILL coalesce until the 16 ms frame tick.
        let s1 = makeOutputSegment("\u{1b}]2;Burst1\u{07}hello", kind: .live, at: 0)
        let s2 = makeOutputSegment("\u{1b}]2;Burst2\u{07} world", kind: .live, at: s1.offsets.upperBound)
        for ev: AirTTYTerminalEvent in [
            .output(s1),
            .input(.queued(totalBytes: 8)),
            .output(s2),
            .controlDenied(reason: "busy", kind: .write)
        ] {
            await fake.inject(ev)
        }
        await demand.wait(count: 8)
        await core.waitUntilParserProcessed()
        XCTAssertEqual(core.statePublishCount, 2, "Non-lifecycle output/input/denied burst must stay coalesced")

        await scheduler.advance(by: .milliseconds(16))
        await core.waitUntilParserProcessed()
        XCTAssertEqual(core.statePublishCount, 3)
        XCTAssertEqual(core.state.title, "Burst2")

        // 5. .reconnecting and .daemonRestarting flush immediately at 0 ms.
        await fake.inject(.reconnecting(attempt: 1, retryInSeconds: 1.0))
        await demand.wait(count: 9)
        await core.waitUntilParserProcessed()
        XCTAssertEqual(core.statePublishCount, 4, ".reconnecting must publish immediately")
        if case .reconnecting(let attempt, _) = core.state.link {
            XCTAssertEqual(attempt, 1)
        } else {
            XCTFail("Expected .reconnecting")
        }

        await fake.inject(.daemonRestarting)
        await demand.wait(count: 10)
        await core.waitUntilParserProcessed()
        XCTAssertEqual(core.statePublishCount, 5, ".daemonRestarting must publish immediately")

        await core.detach()
    }

    // MARK: - 3. Dedicated Low-Frequency parsedShellGeneration Observation

    func testParsedShellGenerationNotifiesOncePerGenerationNotPerEchoedByte() async {
        let scheduler = ManualTerminalSessionScheduler()
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let core = TerminalSessionCore(
            transport: fake,
            appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            initialSize: .init(cols: 80, rows: 24),
            scheduler: scheduler,
            framePublishInterval: .milliseconds(16)
        )
        core.start()
        await demand.wait(count: 1)
        await fake.inject(.attached(makeTestAttachedInfo(sessionID: "gen-1", shellGeneration: 3)))
        await demand.wait(count: 2)
        await core.waitUntilParserProcessed()
        XCTAssertNil(core.parsedShellGeneration)

        let notificationCount = OSAllocatedUnfairLock(initialState: 0)
        func armTracker() {
            withObservationTracking {
                _ = core.parsedShellGeneration
            } onChange: {
                notificationCount.withLock { $0 += 1 }
            }
        }

        armTracker()
        let first = makeOutputSegment("a", kind: .live, at: 0, shellGeneration: 3)
        await fake.inject(.output(first))
        await demand.wait(count: 3)
        await core.waitUntilParserProcessed()
        await scheduler.advance(by: .milliseconds(16))
        await core.waitUntilParserProcessed()
        XCTAssertEqual(core.parsedShellGeneration, 3)
        XCTAssertEqual(notificationCount.withLock { $0 }, 1)

        // Subsequent echoed bytes on the same shellGeneration must NOT invalidate parsedShellGeneration observers.
        armTracker()
        var offset = first.offsets.upperBound
        for i in 0..<10 {
            let seg = makeOutputSegment("\(i)", kind: .live, at: offset, shellGeneration: 3)
            offset = seg.offsets.upperBound
            await fake.inject(.output(seg))
            await demand.wait(count: 4 + i)
            await core.waitUntilParserProcessed()
            await scheduler.advance(by: .milliseconds(16))
            await core.waitUntilParserProcessed()
        }
        XCTAssertEqual(core.metrics.totalParsedBytes, 11)
        XCTAssertEqual(
            notificationCount.withLock { $0 },
            1,
            "Echoed bytes on the same shellGeneration must emit zero parsedShellGeneration invalidations"
        )
        await core.detach()
    }

    // MARK: - 4. Input-Follow Main-Thread Hop Skip When Pinned at Bottom

    func testInputFollowSkipsCallbackWhenPinnedAtBottomAndFiresWhenScrolledOrFractionalOffset() async {
        let fractionalLock = OSAllocatedUnfairLock(initialState: false)
        var followCalls = 0
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let core = TerminalSessionCore(
            transport: fake,
            appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            opening: .new,
            initialSize: .init(cols: 40, rows: 4),
            platformCallbacks: TerminalSessionPlatformCallbacks(
                inputFollowRequested: {
                    followCalls += 1
                },
                hasFractionalScrollOffset: {
                    fractionalLock.withLock { $0 }
                }
            )
        )
        core.start()
        await demand.wait(count: 1)
        await fake.inject(.attached(makeTestAttachedInfo(sessionID: "follow-opt")))
        await fake.inject(.controlChanged(Self.controllerState))
        await fake.inject(.output(makeOutputSegment("1\r\n2\r\n3\r\n4\r\n5\r\n6\r\n", kind: .live, at: 0)))
        await demand.wait(count: 4)
        await core.waitUntilParserIdle()

        // 1. Already pinned at bottom with zero fractional offset -> ZERO main-thread follow hops!
        XCTAssertFalse(core.state.scroll.isUserScrolling)
        core.send(.text("a"))
        await core.waitUntilParserIdle()
        await Task.yield()
        XCTAssertEqual(followCalls, 0, "Pinned-at-bottom typing must skip redundant inputFollow main-thread hop")

        // 2. Active fractional smooth-scroll offset -> MUST invoke inputFollow to snap subrowOffset to 0.
        fractionalLock.withLock { $0 = true }
        core.send(.text("b"))
        await core.waitUntilParserIdle()
        await Task.yield()
        XCTAssertEqual(followCalls, 1, "Fractional scroll offset must trigger inputFollow")
        fractionalLock.withLock { $0 = false }

        // 3. User scrolled up into scrollback -> MUST invoke inputFollow and snap back to bottom.
        core.scroll(.toLine(0))
        XCTAssertTrue(core.state.scroll.isUserScrolling)
        core.send(.text("c"))
        await core.waitUntilParserIdle()
        await Task.yield()
        XCTAssertEqual(followCalls, 2, "Scrolled-up user typing must trigger inputFollow")
        XCTAssertFalse(core.state.scroll.isUserScrolling)

        await core.detach()
    }

    // MARK: - 5. Strictly One-Shot Creator Claim & Local PTY Chrome Suppression

    func testInitialCreatorClaimIsStrictlyOneShotOnWireAndCancellationSafe() async {
        // Case A: Wire claim returns true (submitted on wire) then resolves .superseded -> NEVER sends a 2nd wire claim!
        do {
            let demand = DemandLatch()
            let claimCount = OSAllocatedUnfairLock(initialState: 0)
            let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
            let spy = TransportSpy(fake: fake, claim: {
                claimCount.withLock { $0 += 1 }
                await fake.inject(.reconnecting(attempt: 1, retryInSeconds: 1.0))
                await fake.inject(.reconnected)
                return true
            })
            let core = TerminalSessionCore(
                transport: spy, appearance: makeIsolatedAppearance(),
                checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
                hostingResolver: TestHostingResolver(.localDaemon), opening: .new,
                initialSize: .init(cols: 80, rows: 24)
            )
            core.start()
            await demand.wait(count: 1)
            await fake.inject(.attached(makeTestAttachedInfo(sessionID: "oneshot-1", ptySessionID: "pty-oneshot")))
            await fake.inject(.controlChanged(Self.observerState))
            await demand.wait(count: 3)
            await core.waitUntilParserProcessed()

            let first = await core.claimInitialControlOnce(expectedPTYSessionID: "pty-oneshot")
            XCTAssertEqual(first, .superseded)
            XCTAssertEqual(claimCount.withLock { $0 }, 1, "Initial claim must submit at most ONE wire claimControl")
            let second = await core.claimInitialControlOnce(expectedPTYSessionID: "pty-oneshot")
            XCTAssertEqual(second, .unavailable, "Second invocation after wire submission must never resend")
            XCTAssertEqual(claimCount.withLock { $0 }, 1)
            await core.detach()
        }

        // Case B: Pre-cancelled task awaiting waitUntilAdmissionVersionChanges exits immediately without hanging!
        do {
            let gate = TerminalSessionInputGate()
            let version = gate.currentAdmissionVersion
            let task = Task {
                await gate.waitUntilAdmissionVersionChanges(from: version)
            }
            task.cancel()
            await task.value
        }

        // Case C: Pending initial creator claim NEVER auto-claims a replacement PTY after daemon restart (attachEpoch > 1)!
        do {
            let demand = DemandLatch()
            let claimCount = OSAllocatedUnfairLock(initialState: 0)
            let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
            let spy = TransportSpy(fake: fake, claim: {
                claimCount.withLock { $0 += 1 }
                return true
            })
            let core = TerminalSessionCore(
                transport: spy, appearance: makeIsolatedAppearance(),
                checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
                hostingResolver: TestHostingResolver(.localDaemon), opening: .new,
                initialSize: .init(cols: 80, rows: 24)
            )
            core.start()
            await demand.wait(count: 1)
            // Initial attach with no control yet, so claimInitialControlOnce waits on admissionVersion.
            await fake.inject(.attached(makeTestAttachedInfo(sessionID: "orig-1", ptySessionID: "pty-orig")))
            await demand.wait(count: 2)
            await core.waitUntilParserProcessed()

            let claimTask = Task { @MainActor in
                await core.claimInitialControlOnce(expectedPTYSessionID: "pty-orig")
            }
            await Task.yield()

            // Daemon restarts and attaches a replacement observer PTY (attachEpoch becomes 2).
            await fake.inject(.daemonRestarting)
            await fake.inject(.attached(makeTestAttachedInfo(sessionID: "repl-2", ptySessionID: "pty-repl", replacedSession: true)))
            await fake.inject(.controlChanged(Self.observerState))
            await demand.wait(count: 5)
            await core.waitUntilParserProcessed()

            let outcome = await claimTask.value
            XCTAssertEqual(outcome, .unavailable, "Creator claim must abort cleanly when replaced PTY attaches")
            XCTAssertEqual(claimCount.withLock { $0 }, 0, "Creator claim must NEVER claim a replacement PTY after daemon restart")
            await core.detach()
        }

        // Case D: Reconnect WITHOUT a second .attached (.reconnecting -> .reconnected -> .controlChanged(observer),
        // attachEpoch stays 1 while connectionEpoch advances to 1) MUST revoke initial creator eligibility!
        do {
            let demand = DemandLatch()
            let claimCount = OSAllocatedUnfairLock(initialState: 0)
            let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
            let spy = TransportSpy(fake: fake, claim: {
                claimCount.withLock { $0 += 1 }
                return true
            })
            let core = TerminalSessionCore(
                transport: spy, appearance: makeIsolatedAppearance(),
                checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
                hostingResolver: TestHostingResolver(.localDaemon), opening: .new,
                initialSize: .init(cols: 80, rows: 24)
            )
            core.start()
            await demand.wait(count: 1)
            await fake.inject(.attached(makeTestAttachedInfo(sessionID: "reconn-1", ptySessionID: "pty-reconn")))
            await demand.wait(count: 2)
            await core.waitUntilParserProcessed()

            let claimTask = Task { @MainActor in
                await core.claimInitialControlOnce(expectedPTYSessionID: "pty-reconn")
            }
            await Task.yield()

            await fake.inject(.reconnecting(attempt: 1, retryInSeconds: 1.0))
            await fake.inject(.reconnected)
            await fake.inject(.controlChanged(Self.observerState))
            await demand.wait(count: 5)
            await core.waitUntilParserProcessed()

            let outcome = await claimTask.value
            XCTAssertEqual(outcome, .unavailable, "Reconnect advancing connectionEpoch without second .attached must revoke creator claim")
            XCTAssertEqual(claimCount.withLock { $0 }, 0)
            await core.detach()
        }

        // Case E: .shellReplaced advancing generationEpoch AND nil ptySessionID mismatch both return .ineligible!
        do {
            let gate = TerminalSessionInputGate()
            let nilPTYAttach = makeTestAttachedInfo(sessionID: "s-nil", ptySessionID: nil)
            gate.observeDeliveredEvent(.attached(nilPTYAttach))
            gate.observeParsedEvent(.attached(nilPTYAttach))
            gate.observeDeliveredEvent(.controlChanged(Self.observerState))
            gate.observeParsedEvent(.controlChanged(Self.observerState))
            XCTAssertEqual(
                gate.initialCreatorControlAdmission(expectedPTYSessionID: "pty-expected"),
                .ineligible,
                "Nil attached ptySessionID must NOT bypass strict expectedPTYSessionID equality"
            )
            XCTAssertEqual(
                gate.initialCreatorControlAdmission(expectedPTYSessionID: ""),
                .ineligible,
                "Empty expectedPTYSessionID must return .ineligible"
            )

            let genGate = TerminalSessionInputGate()
            let ptyAttach = makeTestAttachedInfo(sessionID: "s-gen", ptySessionID: "pty-gen")
            genGate.observeDeliveredEvent(.attached(ptyAttach))
            genGate.observeParsedEvent(.attached(ptyAttach))
            genGate.observeDeliveredEvent(.shellReplaced(generation: 2))
            genGate.observeParsedEvent(.shellReplaced(generation: 2))
            genGate.observeDeliveredEvent(.controlChanged(Self.observerState))
            genGate.observeParsedEvent(.controlChanged(Self.observerState))
            XCTAssertEqual(
                genGate.initialCreatorControlAdmission(expectedPTYSessionID: "pty-gen"),
                .ineligible,
                ".shellReplaced advancing generationEpoch must revoke creator claim eligibility"
            )
        }
    }

    private func makeDelayedLocalPTYFixture(
        store: TerminalCheckpointStore,
        appearance: TerminalAppearanceStore
    ) -> (AirTTYLocalPTYSessionController, FakeConnectionService, LatencyTestGate, UUID) {
        let service = FakeConnectionService(
            defaultRoute: AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 1, observedAt: Date())
        )
        let sessionID = UUID()
        service.scriptPTYMetadata([
            .init(
                ptySessionID: sessionID.uuidString, resumed: true, replayFrom: 0, replayUntil: 0,
                shellGeneration: 1, control: Self.observerState, accessScope: .owner
            )
        ])
        let releaseCreate = LatencyTestGate()
        let launcher = DelayedLocalPTYLauncher { request in
            await releaseCreate.wait()
            return .success(AirTTYLocalPTYLaunchResult(ptySessionID: request.sessionID.uuidString))
        }
        let controller = AirTTYLocalPTYSessionController(
            id: sessionID, displayName: "zsh", appearanceStore: appearance, checkpoints: store,
            checkpointing: nil, hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
            connectionService: service, launcher: launcher, initialSize: TerminalSize(cols: 80, rows: 24)
        )
        return (controller, service, releaseCreate, sessionID)
    }

    func testLocalPTYControllerSuppressesObserverBannerDuringCreatorClaimAndClearsOnGrantOrDenial() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-latency-localpty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            do {
                if FileManager.default.fileExists(atPath: tempDir.path) {
                    try FileManager.default.removeItem(at: tempDir)
                }
            } catch {
                XCTFail("Failed to remove tempDir \(tempDir.path): \(error)")
            }
        }
        let store = TerminalCheckpointStore(directory: tempDir)
        let appearance = makeIsolatedAppearance()

        // Case A: Successful creator claim keeps isAwaitingInitialControlClaim true until controller grant.
        do {
            let (controller, service, releaseCreate, sessionID) = makeDelayedLocalPTYFixture(store: store, appearance: appearance)
            controller.start(request: AirTTYLocalPTYLaunchRequest(sessionID: sessionID, cwd: "/tmp", size: .init(cols: 80, rows: 24)))
            XCTAssertTrue(controller.isCreating)
            XCTAssertTrue(controller.isAwaitingInitialControlClaim)

            releaseCreate.signal()
            await controller.waitForLaunchSettlement()
            try await waitForAirTTYTerminalState("controller submits initial control claim") {
                controller.isAttached && controller.isRequestingControl
            }
            XCTAssertTrue(controller.isAwaitingInitialControlClaim, "Must suppress observer banner while initial claim is in flight")

            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            handle.emitEvent(.controlChanged(Self.controllerState))
            try await waitForAirTTYTerminalState("controller acquires write control") {
                controller.isAttached && controller.state?.controlRole == TerminalControlRole.controller && controller.state?.canWrite == true
            }
            XCTAssertFalse(controller.isAwaitingInitialControlClaim)
            await controller.detach()
        }

        // Case B: Denied creator claim immediately drops awaiting flag (exposing observer banner) and preserves read-only denial.
        do {
            let (controller, service, releaseCreate, sessionID) = makeDelayedLocalPTYFixture(store: store, appearance: appearance)
            controller.start(request: AirTTYLocalPTYLaunchRequest(sessionID: sessionID, cwd: "/tmp", size: .init(cols: 80, rows: 24)))
            releaseCreate.signal()
            await controller.waitForLaunchSettlement()
            try await waitForAirTTYTerminalState("controller submits initial control claim for denial test") {
                controller.isAttached && controller.isRequestingControl
            }
            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            handle.emitEvent(.controlDenied(reason: "control denied", kind: .write))
            try await waitForAirTTYTerminalState("denied claim clears awaiting flag") {
                controller.isAttached && !controller.isAwaitingInitialControlClaim && !controller.isRequestingControl
            }
            XCTAssertTrue(controller.isObserverReadOnly)
            controller.core?.send(.text("blocked"))
            await controller.core?.waitUntilParserIdle()
            XCTAssertTrue(handle.writtenData.isEmpty, "Real observer must remain strictly read-only")
            await controller.detach()
        }

        // Case C: Coalesced reconnect/control-epoch change clears isRequestingControl while still .observer
        // without any .controlDenied event -> MUST immediately clear isAwaitingInitialControlClaim so UI is never trapped!
        do {
            let (controller, service, releaseCreate, sessionID) = makeDelayedLocalPTYFixture(store: store, appearance: appearance)
            controller.start(request: AirTTYLocalPTYLaunchRequest(sessionID: sessionID, cwd: "/tmp", size: .init(cols: 80, rows: 24)))
            releaseCreate.signal()
            await controller.waitForLaunchSettlement()
            try await waitForAirTTYTerminalState("controller submits initial control claim for coalesced reconnect test") {
                controller.isAttached && controller.isRequestingControl && controller.isAwaitingInitialControlClaim
            }
            let handle = try XCTUnwrap(service.ptyHandles[service.openedPTYRequests[0].sessionID])
            // Simulate fast coalesced reconnect advancing epoch while staying .observer (zero .controlDenied emitted!).
            var nextObserver = Self.observerState
            nextObserver.arbitrationEpoch = 99
            handle.emitEvent(.reconnecting(attempt: 1, retryInSeconds: 1.0))
            handle.emitEvent(.reconnected)
            handle.emitEvent(.controlChanged(nextObserver))
            try await waitForAirTTYTerminalState("coalesced reconnect clears awaiting flag when isRequestingControl drops") {
                controller.isAttached && !controller.isRequestingControl && !controller.isAwaitingInitialControlClaim
            }
            XCTAssertTrue(controller.isObserverReadOnly)
            await controller.detach()
        }

        // Case D: Dropping external strong reference while initialClaimTask is actively suspended mid-await
        // MUST deallocate Controller immediately (ZERO Controller -> initialClaimTask -> Controller retain cycle)!
        do {
            weak var weakController: AirTTYLocalPTYSessionController?
            let demand = DemandLatch()
            let claimEntered = LatencyTestGate()
            let releaseClaim = LatencyTestGate()
            defer { releaseClaim.signal() }
            let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
            let spy = TransportSpy(fake: fake, claim: {
                claimEntered.signal()
                await releaseClaim.wait()
                return false
            })
            do {
                let sessionID = UUID()
                let controller = AirTTYLocalPTYSessionController(
                    id: sessionID, displayName: "zsh", appearanceStore: appearance, checkpoints: store,
                    checkpointing: nil, hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
                    connectionService: nil, launcher: nil, initialSize: TerminalSize(cols: 80, rows: 24)
                )
                weakController = controller
                controller.startCustomTransport(spy, hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true), size: .init(cols: 80, rows: 24))
                controller.createdPTYSessionID = sessionID.uuidString
                controller.initialClaim = LogicalPTYInitialClaimState(
                    ptySessionID: sessionID.uuidString,
                    boundCoreID: controller.core.map(ObjectIdentifier.init),
                    phase: .armed(.creator)
                )
                await demand.wait(count: 1)
                await fake.inject(.attached(makeTestAttachedInfo(sessionID: "leak-check", ptySessionID: sessionID.uuidString)))
                await fake.inject(.controlChanged(Self.observerState))
                await demand.wait(count: 3)
                await claimEntered.wait()
                XCTAssertNotNil(controller.initialClaimTask, "initialClaimTask must be active before dropping external ref")
            }
            for _ in 0..<20 where weakController != nil {
                await Task.yield()
            }
            XCTAssertNil(weakController, "initialClaimTask must NOT retain AirTTYLocalPTYSessionController while awaiting claim")
        }

        // Case E: Transport returns false (.superseded, wireSubmitted == false) WITHOUT any Gate admissionVersion change
        // while Controller stays alive -> MUST settle immediately and reveal observer state (zero infinite wait)!
        do {
            let demand = DemandLatch()
            let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
            let spy = TransportSpy(fake: fake, claim: { false })
            let sessionID = UUID()
            let controller = AirTTYLocalPTYSessionController(
                id: sessionID, displayName: "zsh", appearanceStore: appearance, checkpoints: store,
                checkpointing: nil, hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
                connectionService: nil, launcher: nil, initialSize: TerminalSize(cols: 80, rows: 24)
            )
            controller.startCustomTransport(spy, hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true), size: .init(cols: 80, rows: 24))
            controller.createdPTYSessionID = sessionID.uuidString
            controller.initialClaim = LogicalPTYInitialClaimState(
                ptySessionID: sessionID.uuidString,
                boundCoreID: controller.core.map(ObjectIdentifier.init),
                phase: .armed(.creator)
            )
            controller.isAwaitingInitialControlClaim = true
            await demand.wait(count: 1)
            await fake.inject(.attached(makeTestAttachedInfo(sessionID: "no-ver-bump", ptySessionID: sessionID.uuidString)))
            await fake.inject(.controlChanged(Self.observerState))
            await demand.wait(count: 3)
            try await waitForAirTTYTerminalState("transport-false without Gate version change settles awaiting flag immediately") {
                controller.isAttached && !controller.isAwaitingInitialControlClaim && controller.lastControlClaimError != nil
            }
            XCTAssertNil(controller.initialClaimTask)
            XCTAssertTrue(controller.isObserverReadOnly)
            await controller.detach()
        }
    }

    func testRequestControlSucceedsAcrossUnparsedReplayEndedButBlocksUnparsedControlOrReplayLegChange() async {
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let core = TerminalSessionCore(
            transport: fake,
            appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            initialSize: .init(cols: 80, rows: 24),
            scheduler: ManualTerminalSessionScheduler()
        )
        core.start()
        await demand.wait(count: 1)
        let attachWithReplay = makeTestAttachedInfo(
            sessionID: "sess-replay",
            ptySessionID: "pty-replay",
            resumed: true,
            replayFrom: 0,
            replayUntil: 12
        )
        await fake.inject(.attached(attachWithReplay))
        await fake.inject(.controlChanged(Self.observerState))
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()
        XCTAssertEqual(core.state.controlRole, .observer)

        // Suspend parserQueue while .output + .replayEnded arrive on delivered cursor
        // (delivered.inReplay == false while parsed.inReplay == true).
        let queue = core.driver.parserQueue
        queue.suspend()
        await fake.inject(.output(makeOutputSegment("hello world\n", kind: .replay, at: 0)))
        await fake.inject(.replayEnded(at: 12))
        await demand.wait(count: 5)

        let claimDuringReplayEnd = await core.requestControl()
        XCTAssertEqual(
            claimDuringReplayEnd, .submitted,
            "Unparsed .replayEnded must NOT cause transient .unavailable when attach/role/replayLeg already match"
        )

        // Unparsed replayLeg change or role/writeMode change MUST still block controlAdmission until parsed.
        let shared = AirTTYPTYControlState(role: .observer, writeMode: "shared")
        await fake.inject(.controlChanged(shared))
        await demand.wait(count: 6)
        let claimWithUnparsedRole = await core.requestControl()
        XCTAssertEqual(claimWithUnparsedRole, .unavailable, "Unparsed controlChanged must still return .unavailable")

        queue.resume()
        await core.waitUntilParserIdle()

        queue.suspend()
        await fake.inject(.replayLegChanged(leg: 1, inReplay: false))
        await demand.wait(count: 7)
        let claimWithUnparsedReplayLeg = await core.requestControl()
        XCTAssertEqual(claimWithUnparsedReplayLeg, .unavailable, "Unparsed replayLegChanged must still return .unavailable")

        queue.resume()
        await core.waitUntilParserIdle()
        await core.detach()
    }

    func testCreatorClaimSingleShotAcrossConcurrentEpochAdvanceAndClearsAwaitingWhenConnectionServiceMissing() async throws {
        // 1. Concurrent claimInitialControlOnce across arbitration epoch E1 -> E2 sends strictly ONE wire claimControl!
        do {
            let demand = DemandLatch()
            let claimEntered = LatencyTestGate()
            let releaseClaim = LatencyTestGate()
            defer { releaseClaim.signal() }
            let wireCount = OSAllocatedUnfairLock(initialState: 0)
            let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
            let spy = TransportSpy(fake: fake, claim: {
                let n = wireCount.withLock { count -> Int in count += 1; return count }
                if n == 1 {
                    claimEntered.signal()
                    await releaseClaim.wait()
                }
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
            await fake.inject(.attached(makeTestAttachedInfo(sessionID: "s-conc", ptySessionID: "pty-conc")))
            var obs1 = Self.observerState
            obs1.arbitrationEpoch = 1
            await fake.inject(.controlChanged(obs1))
            await demand.wait(count: 3)
            await core.waitUntilParserIdle()

            let first = Task { @MainActor in await core.claimInitialControlOnce(expectedPTYSessionID: "pty-conc") }
            await claimEntered.wait()

            // Advance observer arbitration epoch E1 -> E2 while first wire claim is still in flight, then invoke concurrently!
            var obs2 = Self.observerState
            obs2.arbitrationEpoch = 2
            await fake.inject(.controlChanged(obs2))
            await demand.wait(count: 4)
            await core.waitUntilParserIdle()

            let second = Task { @MainActor in await core.claimInitialControlOnce(expectedPTYSessionID: "pty-conc") }
            await Task.yield()
            releaseClaim.signal()
            _ = await (first.value, second.value)
            XCTAssertEqual(wireCount.withLock { $0 }, 1, "Concurrent creator claim across E1->E2 must send at most ONE wire claimControl")
            await core.detach()
        }

        // 2. Managed create succeeding with connectionService == nil must immediately clear isAwaitingInitialControlClaim!
        do {
            let sessionID = UUID()
            let launcher = DelayedLocalPTYLauncher { request in
                .success(AirTTYLocalPTYLaunchResult(ptySessionID: request.sessionID.uuidString))
            }
            let controller = AirTTYLocalPTYSessionController(
                id: sessionID, displayName: "zsh", appearanceStore: makeIsolatedAppearance(),
                checkpoints: makeIsolatedCheckpointStore().store, checkpointing: nil,
                hostingResolver: AirTTYLocalPTYHostingResolver(isDirectDaemon: true),
                connectionService: nil, launcher: launcher, initialSize: .init(cols: 80, rows: 24)
            )
            controller.start(request: AirTTYLocalPTYLaunchRequest(sessionID: sessionID, cwd: "/tmp", size: .init(cols: 80, rows: 24)))
            await controller.waitForLaunchSettlement()
            XCTAssertFalse(controller.isCreating)
            XCTAssertNotNil(controller.createFailure)
            XCTAssertFalse(controller.isAwaitingInitialControlClaim, "Missing connectionService after managed create must settle isAwaitingInitialControlClaim to false")
        }
    }
}

private final class LatencyTestGate: Sendable {
    private struct State: Sendable {
        var opened = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    func signal() {
        let waiters = state.withLock { current -> [CheckedContinuation<Void, Never>] in
            current.opened = true
            let pending = current.waiters
            current.waiters.removeAll()
            return pending
        }
        for waiter in waiters { waiter.resume() }
    }
    func wait() async {
        await withCheckedContinuation { continuation in
            let resumeNow = state.withLock { current -> Bool in
                if current.opened { return true }
                current.waiters.append(continuation)
                return false
            }
            if resumeNow { continuation.resume() }
        }
    }
}

private final class DelayedLocalPTYLauncher: AirTTYLocalPTYLaunching, Sendable {
    private let handler: @Sendable (AirTTYLocalPTYLaunchRequest) async -> Result<AirTTYLocalPTYLaunchResult, Error>
    init(handler: @escaping @Sendable (AirTTYLocalPTYLaunchRequest) async -> Result<AirTTYLocalPTYLaunchResult, Error>) {
        self.handler = handler
    }
    func createLocalPTY(_ request: AirTTYLocalPTYLaunchRequest) async throws -> AirTTYLocalPTYLaunchResult {
        try await handler(request).get()
    }
}
#endif
