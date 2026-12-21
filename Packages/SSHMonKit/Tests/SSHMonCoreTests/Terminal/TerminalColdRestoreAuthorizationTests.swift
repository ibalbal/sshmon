#if DEBUG
import Foundation
import SwiftTerm
import XCTest
@testable import SSHMonCore

/// Cold-restore ownership validation, `.doNotPersist` policy restoration, and `.historyOnly`
/// read-only inspection tests (P2-00 §6.3, §13.9.2, Card §4.2).
@MainActor
final class TerminalColdRestoreAuthorizationTests: XCTestCase {
    private static let row0 = TerminalTextRange(startRow: 0, startCol: 0, endRow: 0, endCol: 80)
    private static let t0 = Date(timeIntervalSince1970: 1_700_000_200)

    private func makeCheckpoint(
        id: UUID = UUID(), ptySessionID: String? = "pty-auth", streamOffset: UInt64 = 42,
        shellGeneration: UInt64? = 1, context: TestCheckpointSpec = makeTestCheckpointContext(),
        size: TerminalSize = .init(cols: 80, rows: 24), payload: String = "Payload",
        stateOverride: Data? = nil, title: String = "Title", workingDirectory: String? = "/work"
    ) throws -> TerminalCheckpoint {
        let state: Data
        if let stateOverride {
            state = stateOverride
        } else {
            let guardState = TerminalStateGuard(options: TerminalOptions(cols: size.cols, rows: size.rows, scrollback: 2_000))
            if !payload.isEmpty { _ = guardState.feed(Array(payload.utf8)[...]) }
            _ = guardState.drainEvents()
            state = try guardState.serializeState()
        }
        return TerminalCheckpoint(
            sessionID: id, ptySessionID: ptySessionID, streamOffset: streamOffset,
            shellGeneration: ptySessionID == nil ? nil : shellGeneration,
            accountID: context.accountID, hostNodeID: context.hostNodeID,
            cols: size.cols, rows: size.rows, state: state,
            title: title, workingDirectory: workingDirectory, savedAt: Self.t0
        )
    }

    private func waitEnded(_ session: TerminalSessionCore) async -> (Int32?, AirTTYConnError?)? {
        let ok = await waitUntil(session) {
            if case .ended = $0.state.link { return true }
            return false
        }
        guard ok, case .ended(let code, let error) = session.state.link else { return nil }
        return (code, error)
    }

    func testRejectsForeignAccountHostSessionAndPTYBeforeDisplay() async throws {
        let ownerCtx = makeTestCheckpointContext(accountID: "acct-owner", hostNodeID: "node-owner")
        let cp = try makeCheckpoint(
            ptySessionID: "pty-secret", streamOffset: 42, shellGeneration: 1, context: ownerCtx,
            payload: "TOP_SECRET_DATA", title: "SecretTitle", workingDirectory: "/secret"
        )
        struct RejectCase {
            let label: String; let coreID: UUID; let ctx: TestCheckpointSpec?
            let opening: AirTTYTerminalOpenIntent; let revokeBeforeStart: Bool
        }
        let cases: [RejectCase] = [
            .init(label: "wrongAccount", coreID: cp.sessionID, ctx: makeTestCheckpointContext(accountID: "acct-other", hostNodeID: "node-owner"), opening: .new, revokeBeforeStart: false),
            .init(label: "wrongHost", coreID: cp.sessionID, ctx: makeTestCheckpointContext(accountID: "acct-owner", hostNodeID: "node-other"), opening: .new, revokeBeforeStart: false),
            .init(label: "wrongSessionUUID", coreID: UUID(), ctx: ownerCtx, opening: .new, revokeBeforeStart: false),
            .init(label: "wrongExplicitPTY", coreID: cp.sessionID, ctx: ownerCtx, opening: .restore(.init(ptySessionID: "pty-other", resumeOffset: 0)), revokeBeforeStart: false),
            .init(label: "nilContext", coreID: cp.sessionID, ctx: nil, opening: .new, revokeBeforeStart: false),
            .init(label: "unverifiedAccount", coreID: cp.sessionID, ctx: makeTestCheckpointContext(accountID: "acct-owner", hostNodeID: "node-owner", policy: .doNotPersist(.unverifiedAccount)), opening: .new, revokeBeforeStart: false),
            .init(label: "guestOfShare", coreID: cp.sessionID, ctx: makeTestCheckpointContext(accountID: "acct-owner", hostNodeID: "node-owner", policy: .doNotPersist(.guestOfShare)), opening: .new, revokeBeforeStart: false),
            .init(label: "revokedAccount", coreID: cp.sessionID, ctx: ownerCtx, opening: .new, revokeBeforeStart: true)
        ]

        for entry in cases {
            let (store, _) = makeIsolatedCheckpointStore()
            try await store.save(cp)
            let fake = FakeTerminalPTYTransport()
            let core = TerminalSessionCore(
                id: entry.coreID, transport: fake, appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: entry.ctx?.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
                restoring: cp, opening: entry.opening, initialSize: .init(cols: 80, rows: 24)
            )
            if entry.revokeBeforeStart { await store.removeAll(accountID: ownerCtx.accountID) }
            core.start()
            let ended = await waitEnded(core)
            XCTAssertEqual(ended?.1?.code, .policyDenied, "\(entry.label) must fail with policyDenied")
            let text = await core.screenText(range: Self.row0)
            XCTAssertFalse(text.contains("TOP_SECRET_DATA"), "\(entry.label) leaked foreign screen")
            XCTAssertEqual(core.state.title, "", "\(entry.label) leaked title")
            XCTAssertNil(core.state.workingDirectory, "\(entry.label) leaked cwd")
            XCTAssertNil(core.state.checkpoint.lastSavedAt, "\(entry.label) leaked savedAt")
            let calls = await fake.calls
            XCTAssertTrue(calls.isEmpty, "\(entry.label) must never start transport")
            if !entry.revokeBeforeStart {
                let stillOnDisk = await store.load(sessionID: cp.sessionID)
                XCTAssertNotNil(stillOnDisk, "\(entry.label) must not delete foreign file")
            }
        }
    }

    func testDoNotPersistStillValidatesExistingCheckpoint() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let sensitive = makeTestCheckpointContext(policy: .doNotPersist(.sensitive))
        let cp = try makeCheckpoint(ptySessionID: "pty-sens", streamOffset: 80, shellGeneration: 1, context: sensitive, payload: "ExistingOK")
        try await store.save(cp)
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(script: [
            .attached(makeTestAttachedInfo(ptySessionID: "pty-sens", resumed: true, replayFrom: 80, replayUntil: 80)),
            .output(makeOutputSegment("\r\nSensitiveLive", kind: .live, at: 80))
        ], onDemand: { demand.signal() })
        let core = TerminalSessionCore(
            id: cp.sessionID, transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: sensitive.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: cp, initialSize: .init(cols: 80, rows: 24), scheduler: ManualTerminalSessionScheduler()
        )
        core.start(); await demand.wait(count: 3); await core.waitUntilParserIdle()
        await core.saveCheckpoint(); await core.detach()
        XCTAssertEqual(core.state.checkpoint.eligibility, .disabled)
        XCTAssertNil(core.state.checkpoint.failure)
        XCTAssertEqual(core.state.checkpoint.lastSavedAt, Self.t0)
        let onDisk = await store.load(sessionID: cp.sessionID)
        XCTAssertEqual(onDisk, cp, "doNotPersist(.sensitive) must not overwrite disk checkpoint")
    }

    func testHistoryOnlyRestoresVerifiedCheckpointWithoutStartingTransportAndAllowsLocalInspection() async throws {
        let ctx = makeTestCheckpointContext()
        let body = (0..<30).map { String(format: "Hist-%02d alpha", $0) }.joined(separator: "\r\n")
        let cp = try makeCheckpoint(
            ptySessionID: "pty-hist", streamOffset: 420, shellGeneration: 2, context: ctx,
            size: .init(cols: 80, rows: 10), payload: body, title: "Archived", workingDirectory: "/archive"
        )
        let fake = FakeTerminalPTYTransport()
        let fixtureStore = makeIsolatedCheckpointStore().store
        let core = TerminalSessionCore(
            id: cp.sessionID, transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: fixtureStore, checkpointing: ctx.signedIn(to: fixtureStore),
            hostingResolver: TestHostingResolver(.localDaemon), restoring: cp,
            restorationMode: .historyOnly, initialSize: .init(cols: 80, rows: 10)
        )
        core.start()
        let ready = await waitUntil(core) { $0.state.isHistoryOnly && $0.state.link == .restored(checkpointDate: Self.t0) }
        XCTAssertTrue(ready)
        XCTAssertEqual(core.state.checkpoint.eligibility, .disabled)
        XCTAssertEqual(core.state.checkpoint.lastSavedAt, Self.t0)
        XCTAssertEqual(core.state.title, "Archived")
        XCTAssertEqual(core.state.workingDirectory, "/archive")

        let bottom = core.state.scroll.bottomLine
        core.scroll(.lines(-5))
        XCTAssertEqual(core.state.scroll.topLine, max(0, bottom - 5))
        core.select(.range(TerminalSelectionRange(startRow: 0, startCol: 0, endRow: 0, endCol: 13)))
        let sel = await core.selectedText()
        XCTAssertEqual(sel, "Hist-00 alpha")
        let search = await core.search(TerminalSearchQuery(text: "alpha", caseSensitive: true))
        XCTAssertEqual(search.matchCount, 30)
        let line0 = await core.screenText(range: Self.row0)
        XCTAssertEqual(line0, "Hist-00 alpha")

        core.resize(.init(cols: 100, rows: 12))
        await core.waitUntilParserIdle()
        var frame = TerminalRenderFrame()
        XCTAssertTrue(core.renderSource.copyFrame(into: &frame))
        XCTAssertEqual(frame.cols, 100); XCTAssertEqual(frame.rows, 12)

        let claim = await core.requestControl()
        XCTAssertEqual(claim, .unavailable)
        core.send(.text("blocked\r")); core.paste("blocked"); core.reconnectNow(); await core.saveCheckpoint()
        await core.waitUntilParserIdle()
        let calls = await fake.calls
        XCTAssertTrue(calls.isEmpty, "historyOnly must never call transport")
        await core.detach()
    }

    func testHistoryOnlyRejectsMissingCorruptOrForeignCheckpointWithoutOpeningNew() async throws {
        let ctx = makeTestCheckpointContext()
        let f1 = FakeTerminalPTYTransport()
        let fixtureStore = makeIsolatedCheckpointStore().store
        let c1 = TerminalSessionCore(
            transport: f1, appearance: makeIsolatedAppearance(), checkpoints: fixtureStore,
            checkpointing: ctx.signedIn(to: fixtureStore), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: nil, restorationMode: .historyOnly, initialSize: .init(cols: 80, rows: 24)
        )
        c1.start()
        let e1 = await waitEnded(c1)
        XCTAssertEqual(e1?.1?.code, .invalidRequest); XCTAssertFalse(c1.state.isHistoryOnly)
        let calls1 = await f1.calls; XCTAssertTrue(calls1.isEmpty)

        let (store2, _) = makeIsolatedCheckpointStore()
        let corrupt = try makeCheckpoint(context: ctx, stateOverride: Data([0xFF, 0x00]))
        try await store2.save(corrupt)
        let f2 = FakeTerminalPTYTransport()
        let c2 = TerminalSessionCore(
            id: corrupt.sessionID, transport: f2, appearance: makeIsolatedAppearance(),
            checkpoints: store2, checkpointing: ctx.signedIn(to: store2), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: corrupt, restorationMode: .historyOnly, initialSize: .init(cols: 80, rows: 24)
        )
        c2.start()
        let e2 = await waitEnded(c2)
        XCTAssertEqual(e2?.1?.code, .invalidRequest); XCTAssertFalse(c2.state.isHistoryOnly)
        let calls2 = await f2.calls; XCTAssertTrue(calls2.isEmpty)
        let disk2 = await store2.load(sessionID: corrupt.sessionID); XCTAssertNil(disk2)

        let (store3, _) = makeIsolatedCheckpointStore()
        let foreign = try makeCheckpoint(context: makeTestCheckpointContext(accountID: "acct-other"), payload: "FOREIGN")
        try await store3.save(foreign)
        let f3 = FakeTerminalPTYTransport()
        let c3 = TerminalSessionCore(
            id: foreign.sessionID, transport: f3, appearance: makeIsolatedAppearance(),
            checkpoints: store3, checkpointing: ctx.signedIn(to: store3), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: foreign, restorationMode: .historyOnly, initialSize: .init(cols: 80, rows: 24)
        )
        c3.start()
        let e3 = await waitEnded(c3)
        XCTAssertEqual(e3?.1?.code, .policyDenied); XCTAssertFalse(c3.state.isHistoryOnly)
        let calls3 = await f3.calls; XCTAssertTrue(calls3.isEmpty)
        let disk3 = await store3.load(sessionID: foreign.sessionID); XCTAssertNotNil(disk3)
    }
}
#endif
