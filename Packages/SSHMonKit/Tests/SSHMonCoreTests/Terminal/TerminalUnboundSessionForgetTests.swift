#if DEBUG
import Foundation
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalUnboundSessionForgetTests: XCTestCase {
    private let size = TerminalSize(cols: 80, rows: 24)

    private func makeUnboundLiveSession(
        store: TerminalCheckpointStore,
        checkpointing: TerminalCheckpointContext? = nil,
        hosting: TerminalHosting = .inProcess,
        accessScope: AirTTYAttachAccessScope = .owner,
        closeVerdicts: [[AirTTYTerminalEvent]] = []
    ) async -> (core: TerminalSessionCore, fake: FakeTerminalPTYTransport) {
        let demand = DemandLatch()
        let script: [AirTTYTerminalEvent] = [
            .attached(makeTestAttachedInfo(
                sessionID: "s-unbound-\(UUID().uuidString)",
                ptySessionID: hosting == .inProcess ? nil : "pty-guest",
                route: AirTTYRoute(kind: .direct, engine: .sshcore, rttMs: 6, observedAt: Date()),
                accessScope: accessScope
            )),
            .controlChanged(.init(role: .controller, writeMode: "exclusive", controllerDeviceName: nil)),
        ]
        let fake = FakeTerminalPTYTransport(
            script: script,
            onDemand: { demand.signal() },
            closeVerdicts: closeVerdicts
        )
        let core = TerminalSessionCore(
            transport: fake,
            appearance: makeIsolatedAppearance(),
            checkpoints: store,
            checkpointing: checkpointing,
            hostingResolver: TestHostingResolver(hosting),
            opening: .new,
            initialSize: size,
            scheduler: SystemTerminalSessionScheduler.shared,
            framePublishInterval: .milliseconds(1)
        )
        core.start()
        await demand.wait(count: script.count + 1)
        await core.waitUntilParserIdle()
        return (core, fake)
    }

    func testUnloggedInDirectSessionForgetTerminatingReturnsForgottenOnConfirmedExit() async throws {
        for exitCode: Int32 in [0, 130] {
            let (store, _) = makeIsolatedCheckpointStore()
            let (core, fake) = await makeUnboundLiveSession(
                store: store,
                checkpointing: nil,
                hosting: .inProcess,
                closeVerdicts: [[.ended(exitCode: exitCode, error: nil)]]
            )
            let target = try XCTUnwrap(core.currentAttachmentIdentity)
            let outcome = await core.forget(.terminating(expecting: target))
            XCTAssertEqual(outcome, .forgotten, "Confirmed host exit (\(exitCode)) without checkpoint binding must return .forgotten")
            XCTAssertEqual(core.lastCloseOutcome, .confirmedHostExit(exitCode: exitCode))
            let closes = await fake.calls.filter { $0 == .close }
            XCTAssertEqual(closes.count, 1)
        }
    }

    func testUnloggedInDirectSessionForgetStillRespectsDenialAndUnconfirmedExit() async throws {
        let (storeA, _) = makeIsolatedCheckpointStore()
        let (deniedCore, _) = await makeUnboundLiveSession(
            store: storeA,
            checkpointing: nil,
            hosting: .inProcess,
            closeVerdicts: [[.controlDenied(reason: "busy", kind: .close)]]
        )
        let deniedTarget = try XCTUnwrap(deniedCore.currentAttachmentIdentity)
        let denied = await deniedCore.forget(.terminating(expecting: deniedTarget))
        XCTAssertEqual(denied, .denied(reason: "busy"))
        if case .attached = deniedCore.state.link {} else {
            XCTFail("Denied close on unlogged-in session must keep attachment live")
        }
        await deniedCore.detach()

        let (storeB, _) = makeIsolatedCheckpointStore()
        let err = AirTTYConnError(code: .timedOut, message: "close timed out")
        let (unconfirmedCore, _) = await makeUnboundLiveSession(
            store: storeB,
            checkpointing: nil,
            hosting: .inProcess,
            closeVerdicts: [[.ended(exitCode: nil, error: err)]]
        )
        let unconfirmedTarget = try XCTUnwrap(unconfirmedCore.currentAttachmentIdentity)
        let unconfirmed = await unconfirmedCore.forget(.terminating(expecting: unconfirmedTarget))
        XCTAssertEqual(unconfirmed, .terminationUnconfirmed(error: err))
    }

    func testUnloggedInDirectSessionNaturalExitAndExplicitForgetWithoutTerminationReturnForgotten() async throws {
        // (a) Already naturally exited -> closing tab via forget(.historyOnly) succeeds.
        let (storeA, _) = makeIsolatedCheckpointStore()
        let (coreA, fakeA) = await makeUnboundLiveSession(store: storeA, checkpointing: nil, hosting: .inProcess)
        await fakeA.inject(.ended(exitCode: 0, error: nil))
        let ended = await waitUntil(coreA) { $0.state.link == .ended(exitCode: 0, error: nil) }
        XCTAssertTrue(ended)
        let afterNaturalExit = await coreA.forget(.historyOnly)
        XCTAssertEqual(afterNaturalExit, .forgotten)

        // (b) Live unlogged-in session forget(.historyOnly) detaches and succeeds.
        let (storeB, _) = makeIsolatedCheckpointStore()
        let (coreB, fakeB) = await makeUnboundLiveSession(store: storeB, checkpointing: nil, hosting: .inProcess)
        let nonTerminating = await coreB.forget(.historyOnly)
        XCTAssertEqual(nonTerminating, .forgotten)
        let callsB = await fakeB.calls
        XCTAssertEqual(callsB.filter { $0 == .detach }.count, 1)
    }

    func testLoggedInGuestSessionWithoutBindingReturnsForgottenOnConfirmedExit() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let ctx = makeTestCheckpointContext(accountID: "acct-guest-owner", hostNodeID: "node-a").signedIn(to: store)
        let (core, _) = await makeUnboundLiveSession(
            store: store,
            checkpointing: ctx,
            hosting: .localDaemon,
            accessScope: .guest,
            closeVerdicts: [[.ended(exitCode: 0, error: nil)]]
        )
        XCTAssertEqual(core.state.checkpoint.eligibility, .disabled)
        let target = try XCTUnwrap(core.currentAttachmentIdentity)
        let outcome = await core.forget(.terminating(expecting: target))
        XCTAssertEqual(outcome, .forgotten)
    }
}
#endif
