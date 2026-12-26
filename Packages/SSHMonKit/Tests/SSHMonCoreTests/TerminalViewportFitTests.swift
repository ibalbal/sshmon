import Foundation
import XCTest
@testable import SSHMonCore
import SwiftTerm

final class TerminalViewportFitTests: XCTestCase {
    // MARK: - 1. Authoritative Resize Permission (Controller vs Shared Writer vs Exclusive Observer)

    func testResizePermissionDistinguishesControllerSharedWriterAndExclusiveObserver() {
        let route = AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 4, observedAt: .now)
        let attached = AirTTYTerminalAttachedInfo(
            sessionID: "s1", ptySessionID: "pty-1", route: route,
            resumed: false, replayFrom: 0, replayUntil: 0,
            shellGeneration: 1, replacedSession: false, accessScope: .owner
        )

        var state = TerminalSessionState()
        state.gridSize = TerminalSize(cols: 120, rows: 40)

        // Connecting / unconfirmed control state -> .none, not live attached
        XCTAssertEqual(state.resizePermission, .none)
        XCTAssertFalse(state.canResize)
        XCTAssertFalse(state.viewportFitFacts.isLiveAttached)

        // Attached with nil controlState -> fail-closed .none
        state.link = .attached(attached)
        XCTAssertEqual(state.resizePermission, .none)
        XCTAssertFalse(state.canResize)
        XCTAssertTrue(state.viewportFitFacts.isLiveAttached)

        // Confirmed controller -> .controller
        state.controlRole = .controller
        state.controlState = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac")
        XCTAssertEqual(state.resizePermission, .controller)
        XCTAssertTrue(state.canResize)
        XCTAssertTrue(state.viewportFitFacts.canResize)

        // Shared non-controller writer -> .sharedWriter (distinct from .controller, canResize == true per attach_input.go:125)
        state.controlRole = .observer
        state.controlState = AirTTYPTYControlState(role: .observer, writeMode: "shared", controllerDeviceName: "Other Mac")
        XCTAssertEqual(state.resizePermission, .sharedWriter)
        XCTAssertTrue(state.canResize)
        XCTAssertEqual(state.viewportFitFacts.controlRole, .observer)
        XCTAssertEqual(state.viewportFitFacts.resizePermission, .sharedWriter)

        // Exclusive read-only observer -> .none
        state.controlState = AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "Other Mac")
        XCTAssertEqual(state.resizePermission, .none)
        XCTAssertFalse(state.canResize)

        // Reconnecting controller -> .none (even though canWrite allows offline Q40 queueing)
        state.controlRole = .controller
        state.controlState = AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac")
        state.link = .reconnecting(attempt: 1, retryIn: 1.0)
        XCTAssertTrue(state.canWrite)
        XCTAssertEqual(state.resizePermission, .none)
        XCTAssertFalse(state.canResize)
        XCTAssertFalse(state.viewportFitFacts.isLiveAttached)

        // History-only -> .none
        state.link = .attached(attached)
        state.isHistoryOnly = true
        XCTAssertEqual(state.resizePermission, .none)
        XCTAssertFalse(state.canResize)
        XCTAssertFalse(state.viewportFitFacts.isLiveAttached)
    }

    // MARK: - 2. Stateless ViewportFit.resolve Matrix (Drag, Non-Drag Settle Window, Clamped, Observer, Shared)

    func testViewportFitResolveCoversDragNonDragSettleDeadlineObserverSharedAndInactive() {
        let t0 = ContinuousClock.now
        let window = Duration.milliseconds(500)
        let remote = TerminalSize(cols: 160, rows: 48)
        let local = TerminalSize(cols: 100, rows: 30)

        let controllerFacts = ViewportFitFacts(
            isLiveAttached: true,
            authoritativeGrid: remote,
            controlRole: .controller,
            resizePermission: .controller
        )
        let sharedFacts = ViewportFitFacts(
            isLiveAttached: true,
            authoritativeGrid: remote,
            controlRole: .observer,
            resizePermission: .sharedWriter
        )
        let observerFacts = ViewportFitFacts(
            isLiveAttached: true,
            authoritativeGrid: remote,
            controlRole: .observer,
            resizePermission: .none
        )
        let inactiveFacts = ViewportFitFacts(
            isLiveAttached: false,
            authoritativeGrid: remote,
            controlRole: .controller,
            resizePermission: .none
        )

        // 1. Inactive / nil facts -> .inactive, allowsAutoFitScale == false
        let inactiveFit = ViewportFit.resolve(
            facts: inactiveFacts, localCapacity: local, interactionActive: false,
            lastLocalLayoutChangeAt: nil, now: t0, settleWindow: window
        )
        XCTAssertEqual(inactiveFit, .inactive)
        XCTAssertFalse(inactiveFit.allowsAutoFitScale)
        XCTAssertEqual(
            ViewportFit.resolve(
                facts: nil, localCapacity: local, interactionActive: true,
                lastLocalLayoutChangeAt: t0, now: t0, settleWindow: window
            ),
            .inactive
        )

        // 2. Equal size -> .matched
        let matched = ViewportFit.resolve(
            facts: controllerFacts, localCapacity: remote, interactionActive: true,
            lastLocalLayoutChangeAt: t0, now: t0, settleWindow: window
        )
        XCTAssertEqual(matched, .matched)
        XCTAssertFalse(matched.allowsAutoFitScale)

        // 3. Exclusive observer -> immediately .constrained(.notResizable) even during drag or fresh local resize
        let obsDrag = ViewportFit.resolve(
            facts: observerFacts, localCapacity: local, interactionActive: true,
            lastLocalLayoutChangeAt: t0, now: t0, settleWindow: window
        )
        XCTAssertEqual(obsDrag, .constrained(remote: remote, reason: .notResizable))
        XCTAssertTrue(obsDrag.allowsAutoFitScale)
        XCTAssertEqual(obsDrag.constrainedRemoteSize, remote)

        // 4. Controller drag active -> .converging even after settleWindow elapsed
        let drag = ViewportFit.resolve(
            facts: controllerFacts, localCapacity: local, interactionActive: true,
            lastLocalLayoutChangeAt: t0, now: t0.advanced(by: .seconds(2)), settleWindow: window
        )
        XCTAssertEqual(drag, .converging(target: local))
        XCTAssertFalse(drag.allowsAutoFitScale)
        XCTAssertNil(drag.constrainedRemoteSize)

        // 5. Controller non-drag resize (tab switch / sidebar toggle / font zoom / split / banner) within settleWindow -> .converging
        let nonDragStart = ViewportFit.resolve(
            facts: controllerFacts, localCapacity: local, interactionActive: false,
            lastLocalLayoutChangeAt: t0, now: t0.advanced(by: .milliseconds(499)), settleWindow: window
        )
        XCTAssertEqual(nonDragStart, .converging(target: local))
        XCTAssertFalse(nonDragStart.allowsAutoFitScale)

        // 6. Exact deadline (now - lastLocalLayoutChangeAt == settleWindow) -> deterministically settles to .constrained(.differentGrid)
        let settled = ViewportFit.resolve(
            facts: controllerFacts, localCapacity: local, interactionActive: false,
            lastLocalLayoutChangeAt: t0, now: t0.advanced(by: .milliseconds(500)), settleWindow: window
        )
        XCTAssertEqual(settled, .constrained(remote: remote, reason: .differentGrid))
        XCTAssertTrue(settled.allowsAutoFitScale)
        XCTAssertEqual(settled.constrainedRemoteSize, remote)

        // 7. Shared writer: passive attach (no local change) -> .constrained(.differentGrid); local resize -> .converging -> settles at deadline
        XCTAssertEqual(
            ViewportFit.resolve(
                facts: sharedFacts, localCapacity: local, interactionActive: false,
                lastLocalLayoutChangeAt: nil, now: t0, settleWindow: window
            ),
            .constrained(remote: remote, reason: .differentGrid)
        )
        XCTAssertEqual(
            ViewportFit.resolve(
                facts: sharedFacts, localCapacity: local, interactionActive: false,
                lastLocalLayoutChangeAt: t0, now: t0.advanced(by: .milliseconds(100)), settleWindow: window
            ),
            .converging(target: local)
        )
        XCTAssertEqual(
            ViewportFit.resolve(
                facts: sharedFacts, localCapacity: local, interactionActive: false,
                lastLocalLayoutChangeAt: t0, now: t0.advanced(by: .milliseconds(500)), settleWindow: window
            ),
            .constrained(remote: remote, reason: .differentGrid)
        )
    }

    // MARK: - 3. Core Integration: Clamped / Delayed Echo Never Sticks Forever & Equal Echo Converges

    #if DEBUG
    @MainActor
    func testCoreFactsDriveSynchronousFitAcrossDelayedEchoClampedEchoAndObserver() async {
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(onDemand: { [demand] in demand.signal() })
        let scheduler = ManualTerminalSessionScheduler()
        let core = TerminalSessionCore(
            transport: fake,
            appearance: makeIsolatedAppearance(),
            checkpoints: makeIsolatedCheckpointStore().store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            initialSize: TerminalSize(cols: 80, rows: 24),
            scheduler: scheduler
        )
        core.start()

        var eventCount = 1
        func feed(_ events: AirTTYTerminalEvent...) async {
            for event in events { await fake.inject(event) }
            eventCount += events.count
            await demand.wait(count: eventCount)
            await core.waitUntilParserIdle()
        }

        await feed(
            .attached(makeTestAttachedInfo()),
            .controlChanged(AirTTYPTYControlState(role: .controller, writeMode: "exclusive", controllerDeviceName: "This Mac")),
            .replayEnded(at: 0),
            .outputSize(cols: 80, rows: 24, atOffset: 0)
        )

        XCTAssertTrue(core.state.canResize)
        XCTAssertEqual(core.state.resizePermission, .controller)

        // Local resize to 120x36 while host echo has NOT arrived yet:
        let target = TerminalSize(cols: 120, rows: 36)
        let changeAt = scheduler.now
        core.resize(target)

        // Immediately within settleWindow -> .converging (no banner, scale 1.0)
        XCTAssertEqual(
            ViewportFit.resolve(
                facts: core.state.viewportFitFacts,
                localCapacity: target,
                interactionActive: false,
                lastLocalLayoutChangeAt: changeAt,
                now: changeAt.advanced(by: .milliseconds(100))
            ),
            .converging(target: target)
        )

        // If host clamps to 100x30 (or drops), settleWindow expires -> .constrained (never sticks!)
        await feed(.outputSize(cols: 100, rows: 30, atOffset: 0))
        XCTAssertEqual(
            ViewportFit.resolve(
                facts: core.state.viewportFitFacts,
                localCapacity: target,
                interactionActive: false,
                lastLocalLayoutChangeAt: changeAt,
                now: changeAt.advanced(by: .milliseconds(500))
            ),
            .constrained(remote: TerminalSize(cols: 100, rows: 30), reason: .differentGrid)
        )

        // Once host echoes exact target -> .matched
        await feed(.outputSize(cols: 120, rows: 36, atOffset: 0))
        XCTAssertEqual(
            ViewportFit.resolve(
                facts: core.state.viewportFitFacts,
                localCapacity: target,
                interactionActive: false,
                lastLocalLayoutChangeAt: changeAt,
                now: changeAt.advanced(by: .milliseconds(500))
            ),
            .matched
        )

        // Demote to exclusive observer and change local size -> immediately .constrained(.notResizable)
        await feed(.controlChanged(AirTTYPTYControlState(role: .observer, writeMode: "exclusive", controllerDeviceName: "Other Mac")))
        XCTAssertEqual(core.state.resizePermission, .none)
        let obsLocal = TerminalSize(cols: 60, rows: 20)
        XCTAssertEqual(
            ViewportFit.resolve(
                facts: core.state.viewportFitFacts,
                localCapacity: obsLocal,
                interactionActive: true,
                lastLocalLayoutChangeAt: changeAt,
                now: changeAt
            ),
            .constrained(remote: target, reason: .notResizable)
        )

        await core.detach()
    }
    #endif
}
