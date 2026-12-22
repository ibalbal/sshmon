#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalPre0506InterfaceTests: XCTestCase {
    private let size = TerminalSize(cols: 40, rows: 10)
    private let t0 = Date(timeIntervalSince1970: 1_700_000_900)

    private func makeCheckpoint(
        id: UUID = UUID(),
        ptySessionID: String? = "pty-1",
        streamOffset: UInt64 = 12,
        shellGeneration: UInt64? = 1,
        accountID: String = "acct-main",
        hostNodeID: String = "node-self",
        payload: String = "RestoredScreen",
        corrupt: Bool = false,
        title: String = "RestoredTitle",
        workingDirectory: String? = "/restored"
    ) throws -> TerminalCheckpoint {
        let state: Data
        if corrupt {
            state = Data([0xDE, 0xAD, 0xBE, 0xEF])
        } else {
            let guardState = TerminalStateGuard(options: TerminalOptions(cols: size.cols, rows: size.rows, scrollback: 200))
            if !payload.isEmpty { _ = guardState.feed(Array(payload.utf8)[...]) }
            _ = guardState.drainEvents()
            state = try guardState.serializeState()
        }
        return TerminalCheckpoint(
            sessionID: id,
            ptySessionID: ptySessionID,
            streamOffset: streamOffset,
            shellGeneration: ptySessionID == nil ? nil : shellGeneration,
            accountID: accountID,
            hostNodeID: hostNodeID,
            cols: size.cols,
            rows: size.rows,
            state: state,
            title: title,
            workingDirectory: workingDirectory,
            savedAt: t0
        )
    }

    // MARK: - I-1.1: TerminalCheckpointStore.access(for:)

    func testI1PublicAccessDelegatesToAuthorityWithoutBypassingChecks() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let login = try XCTUnwrap(store.signIn(account: "acct-i1"))
        let cp = try makeCheckpoint(accountID: "acct-i1", hostNodeID: "node-a")
        try await store.save(cp)

        let persistCtx = TerminalCheckpointContext(login: login, hostNodeID: "node-a", policy: .persist)
        let access = try XCTUnwrap(store.access(for: persistCtx))
        let loaded = try await store.load(sessionID: cp.sessionID, using: access)
        XCTAssertEqual(loaded?.checkpoint, cp)

        let sensitiveCtx = TerminalCheckpointContext(login: login, hostNodeID: "node-a", policy: .doNotPersist(.sensitive))
        XCTAssertNotNil(store.access(for: sensitiveCtx))

        // Policy and identity checks must not be bypassed.
        XCTAssertNil(store.access(for: .init(login: login, hostNodeID: "node-a", policy: .doNotPersist(.unverifiedAccount))))
        XCTAssertNil(store.access(for: .init(login: login, hostNodeID: "node-a", policy: .doNotPersist(.guestOfShare))))
        XCTAssertNil(store.access(for: .init(login: login, hostNodeID: "   ", policy: .persist)))

        // Revoked login returns nil.
        try await store.removeAll(for: login)
        XCTAssertNil(store.access(for: persistCtx))
    }

    // MARK: - I-1.2: Cross-node all(for login:) & Codex P0 body-read protection

    func testI1CrossNodeAllForLoginListsOfflinePeersAndNeverReadsUnauthorizedBodies() async throws {
        let (store, dir) = makeIsolatedCheckpointStore()
        let loginA = try XCTUnwrap(store.signIn(account: "acct-a"))
        let loginB = try XCTUnwrap(store.signIn(account: "acct-b"))

        let cpLocal = try makeCheckpoint(ptySessionID: nil, accountID: "acct-a", hostNodeID: "node-self", payload: "LOCAL_OK")
        let cpPeer = try makeCheckpoint(ptySessionID: "pty-peer", accountID: "acct-a", hostNodeID: "peer-offline", payload: "PEER_OK")
        let cpPending = try makeCheckpoint(ptySessionID: "pty-pending", accountID: "acct-a", hostNodeID: "peer-pending", payload: "PENDING_SECRET")
        let cpStaleSlot = try makeCheckpoint(ptySessionID: "pty-stale", accountID: "acct-a", hostNodeID: "peer-stale", payload: "STALE_SECRET")
        let cpForeign = try makeCheckpoint(ptySessionID: "pty-foreign", accountID: "acct-b", hostNodeID: "node-b", payload: "FOREIGN_SECRET")

        for cp in [cpLocal, cpPeer, cpPending, cpStaleSlot, cpForeign] {
            try await store.save(cp)
        }

        // Put cpPending into pending removal state (authority refuses readGrant).
        let pendingOwner = try store.fixtureBinding(cpPending)
        guard case .attempt = store.authority.forget(pendingOwner, outcome: nil) else {
            return XCTFail("expected removal attempt")
        }
        // Invalidate cpStaleSlot's authority slot (version/file mismatch).
        try store.authority.observe(cpStaleSlot.sessionID, file: nil)

        // Make all 3 unauthorized files unreadable at the OS level (chmod 000).
        // If `all(for:)` reads their bodies before minting authority grants, Data(contentsOf:) throws EACCES.
        let blockedURLs = [cpPending, cpStaleSlot, cpForeign].map {
            dir.appendingPathComponent($0.sessionID.uuidString + ".checkpoint")
        }
        for url in blockedURLs {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: url.path)
        }
        defer {
            for url in blockedURLs where FileManager.default.fileExists(atPath: url.path) {
                do {
                    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                } catch {
                    XCTFail("Failed to restore fixture permissions: \(error)")
                }
            }
        }

        let reads = try await store.all(for: loginA)
        // Restore permissions now that all(for:) has completed without reading any blocked file.
        for url in blockedURLs {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        let returnedIDs = Set(reads.compactMap { $0.checkpoint?.sessionID })
        XCTAssertEqual(returnedIDs, Set([cpLocal.sessionID, cpPeer.sessionID]))

        // Cross-node read still binds strictly to its committed hostNodeID when handed to Core.
        let peerRead = try XCTUnwrap(reads.first { $0.checkpoint?.sessionID == cpPeer.sessionID })
        let wrongNodeCore = TerminalSessionCore(
            id: cpPeer.sessionID,
            transport: FakeTerminalPTYTransport(),
            appearance: makeIsolatedAppearance(),
            checkpoints: store,
            checkpointing: TerminalCheckpointContext(login: loginA, hostNodeID: "node-self", policy: .persist),
            hostingResolver: TestHostingResolver(.peerDaemon(nodeID: "node-self")),
            restoring: peerRead,
            restorationMode: .historyOnly,
            initialSize: size
        )
        wrongNodeCore.start()
        let wrongEnded = await waitUntil(wrongNodeCore) {
            if case .ended(_, let err) = $0.state.link, err?.code == .policyDenied { return true }
            return false
        }
        XCTAssertTrue(wrongEnded, "Read from peer-offline must be rejected when bound to wrong hostNodeID")

        // Stale login throws staleWrite; other account remains unaffected.
        try await store.removeAll(for: loginB)
        XCTAssertNotNil(peerRead.checkpoint, "acct-b logout must not invalidate acct-a reads")
        do {
            _ = try await store.all(for: loginB)
            XCTFail("Revoked login must throw staleWrite")
        } catch {
            XCTAssertEqual(error as? TerminalCheckpointStoreError, .staleWrite)
        }
    }

    // MARK: - I-1.3: Login-only removeAll(for login:) works with empty node identity

    func testI1LogoutRemoveAllForLoginRequiresNoNodeIdentityAndRevokesRender() async throws {
        let (store, dir) = makeIsolatedCheckpointStore()
        let loginA = try XCTUnwrap(store.signIn(account: "acct-logout"))
        let loginB = try XCTUnwrap(store.signIn(account: "acct-survivor"))

        let cpA1 = try makeCheckpoint(ptySessionID: "pty-a1", accountID: "acct-logout", hostNodeID: "node-1")
        let cpA2 = try makeCheckpoint(ptySessionID: "pty-a2", accountID: "acct-logout", hostNodeID: "peer-offline")
        let cpB = try makeCheckpoint(ptySessionID: "pty-b", accountID: "acct-survivor", hostNodeID: "node-1")
        try await store.save(cpA1)
        try await store.save(cpA2)
        try await store.save(cpB)

        let transport = FakeTerminalPTYTransport()
        let core = TerminalSessionCore(
            id: cpA1.sessionID,
            transport: transport,
            appearance: makeIsolatedAppearance(),
            checkpoints: store,
            checkpointing: TerminalCheckpointContext(login: loginA, hostNodeID: "node-1", policy: .persist),
            hostingResolver: TestHostingResolver(.localDaemon),
            initialSize: size
        )
        core.start()
        await transport.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-a1", accessScope: .owner)))
        await transport.inject(.output(makeOutputSegment("SECRET_A", at: 0, shellGeneration: 1)))
        let parsed = await waitUntil(core) { $0.metrics.parsedOffset == 8 }
        XCTAssertTrue(parsed)

        // Inject marker failure once to confirm quarantine + retry reuses original transaction path.
        let failingStore = TerminalCheckpointStore(directory: dir, step: {
            if $0 == .marker { throw POSIXError(.EIO) }
        })
        do {
            try await failingStore.removeAll(for: loginA)
            XCTFail("expected EIO at marker")
        } catch {
            XCTAssertEqual((error as? POSIXError)?.code, .EIO)
        }
        // Account is quarantined and render access is synchronously revoked.
        XCTAssertNil(store.signIn(account: "acct-logout"))
        var frame = TerminalRenderFrame()
        _ = core.renderSource.copyFrame(into: &frame)
        XCTAssertTrue(frame.isAccessRevoked)

        // Retry with login ONLY (no hostNodeID needed) completes cleanup across all nodes of acct-logout.
        try await store.removeAll(for: loginA)
        let freshA = try XCTUnwrap(store.signIn(account: "acct-logout"))
        let remainingA = try await store.all(for: freshA)
        XCTAssertTrue(remainingA.isEmpty)

        // Survivor account is untouched.
        let remainingB = try await store.all(for: loginB)
        XCTAssertEqual(remainingB.compactMap { $0.checkpoint?.sessionID }, [cpB.sessionID])
        await transport.finishStream()
    }

    // MARK: - I-1.4: Unopened .historyOnly Core can forget(terminating: false)

    func testI1UnopenedHistoryOnlyCoreCanForgetManagedAndInProcessCheckpointsWithoutStart() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let login = try XCTUnwrap(store.signIn(account: "acct-forget"))
        let cpPeer = try makeCheckpoint(ptySessionID: "pty-offline", accountID: "acct-forget", hostNodeID: "peer-offline")
        let cpInProcess = try makeCheckpoint(ptySessionID: nil, accountID: "acct-forget", hostNodeID: "node-self")
        try await store.save(cpPeer)
        try await store.save(cpInProcess)

        let reads = try await store.all(for: login)
        XCTAssertEqual(reads.count, 2)

        for cp in [cpPeer, cpInProcess] {
            let read = try XCTUnwrap(reads.first { $0.checkpoint?.sessionID == cp.sessionID })
            let fake = FakeTerminalPTYTransport()
            let core = TerminalSessionCore(
                id: cp.sessionID,
                transport: fake,
                appearance: makeIsolatedAppearance(),
                checkpoints: store,
                checkpointing: TerminalCheckpointContext(login: login, hostNodeID: cp.hostNodeID, policy: .persist),
                hostingResolver: TestHostingResolver(cp.ptySessionID == nil ? .inProcess : .peerDaemon(nodeID: cp.hostNodeID)),
                restoring: read,
                restorationMode: .historyOnly,
                initialSize: size
            )
            // Deliberately do NOT call core.start().
            let outcome = await core.forget(terminating: false)
            XCTAssertEqual(outcome, .forgotten)
            let calls = await fake.calls
            XCTAssertTrue(calls.isEmpty, "historyOnly forget must never touch transport")
        }

        let after = try await store.all(for: login)
        XCTAssertTrue(after.isEmpty)

        // Revoked read passed to unopened historyOnly Core must fail without deleting newly saved file.
        let cpKeep = try makeCheckpoint(ptySessionID: "pty-keep", accountID: "acct-forget", hostNodeID: "node-self")
        try await store.save(cpKeep)
        let staleReads = try await store.all(for: login)
        let staleRead = try XCTUnwrap(staleReads.first)
        try await store.removeAll(for: login)
        let freshLogin = try XCTUnwrap(store.signIn(account: "acct-forget"))
        try await store.save(cpKeep)
        let revokedCore = TerminalSessionCore(
            id: cpKeep.sessionID,
            transport: FakeTerminalPTYTransport(),
            appearance: makeIsolatedAppearance(),
            checkpoints: store,
            checkpointing: TerminalCheckpointContext(login: login, hostNodeID: "node-self", policy: .persist),
            hostingResolver: TestHostingResolver(.localDaemon),
            restoring: staleRead,
            restorationMode: .historyOnly,
            initialSize: size
        )
        let denied = await revokedCore.forget(terminating: false)
        XCTAssertEqual(denied, .removalFailed(hostExitConfirmed: false))
        let stillThere = try await store.all(for: freshLogin)
        XCTAssertEqual(stillThere.count, 1)
    }

    // MARK: - I-2: Core TerminalInput.mouse, ModeSnapshot, No Input Follow

    func testI2CoreMouseInputEncodesOnParserQueueWithoutTriggeringInputFollow() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let appearance = makeIsolatedAppearance()
        appearance.scrollToBottomOnInput = true
        let transport = FakeTerminalPTYTransport()
        let followCount = OSAllocatedUnfairLock(initialState: 0)
        let callbacks = TerminalSessionPlatformCallbacks(
            inputFollowRequested: { followCount.withLock { $0 += 1 } }
        )
        let core = TerminalSessionCore(
            transport: transport,
            appearance: appearance,
            checkpoints: store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            initialSize: size,
            platformCallbacks: callbacks
        )
        core.start()
        await transport.inject(.attached(makeTestAttachedInfo(accessScope: .owner)))
        await transport.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive", controllerDeviceName: nil)))

        // Populate scrollback and enable VT200 + SGR mouse reporting.
        let history = (1...30).map { "row-\($0)" }.joined(separator: "\r\n") + "\u{1b}[?1000h\u{1b}[?1006h"
        let bytes = Data(history.utf8)
        await transport.inject(.output(makeOutputSegment(history, at: 0, shellGeneration: 1)))
        let ready = await waitUntil(core) { $0.metrics.parsedOffset == UInt64(bytes.count) }
        XCTAssertTrue(ready)

        XCTAssertTrue(core.state.modes.mouseReportingEnabled)
        XCTAssertFalse(core.state.modes.mouseButtonMotionEnabled)
        XCTAssertFalse(core.state.modes.mouseAnyMotionEnabled)

        // Scroll up into history so we can verify mouse events never trigger input follow.
        core.scroll(.lines(-10))
        XCTAssertTrue(core.state.scroll.isUserScrolling)

        // Move event in VT200 encodes to empty -> must not write anything.
        core.send(.mouse(.init(action: .move, button: .none, col: 4, row: 2)))
        // Press & wheelUp encode to SGR bytes and must NOT trigger input follow.
        core.send(.mouse(.init(action: .press, button: .left, col: 4, row: 2)))
        core.send(.mouse(.init(action: .wheelUp, button: .none, col: 4, row: 2)))
        await core.waitUntilParserIdle()

        let accepted = await transport.acceptedWrites
        XCTAssertEqual(accepted, [
            Data("\u{1b}[<0;5;3M".utf8),
            Data("\u{1b}[<64;5;3M".utf8),
        ])
        XCTAssertEqual(followCount.withLock { $0 }, 0, "Mouse input must not trigger input follow")
        XCTAssertTrue(core.state.scroll.isUserScrolling, "Mouse input must not snap scrollback to bottom")

        // Switch to button-event (1002) then any-event (1003) and verify mode snapshot updates.
        let offset1 = UInt64(bytes.count)
        let seq1002 = "\u{1b}[?1002h"
        await transport.inject(.output(makeOutputSegment(seq1002, at: offset1, shellGeneration: 1)))
        let has1002 = await waitUntil(core) { $0.state.modes.mouseButtonMotionEnabled }
        XCTAssertTrue(has1002)
        XCTAssertFalse(core.state.modes.mouseAnyMotionEnabled)

        let offset2 = offset1 + UInt64(seq1002.utf8.count)
        let seq1003 = "\u{1b}[?1003h"
        await transport.inject(.output(makeOutputSegment(seq1003, at: offset2, shellGeneration: 1)))
        let has1003 = await waitUntil(core) { $0.state.modes.mouseAnyMotionEnabled }
        XCTAssertTrue(has1003)

        // Observer sending an unaccepted mouse event must NOT emit spurious denied notice.
        let offset3 = offset2 + UInt64(seq1003.utf8.count)
        await transport.inject(.output(makeOutputSegment("\u{1b}[?1000h", at: offset3, shellGeneration: 1)))
        await transport.inject(.controlChanged(.init(role: .observer, writeMode: "exclusive", controllerDeviceName: "Mac")))
        let isObs = await waitUntil(core) { !$0.state.canWrite && !$0.state.modes.mouseAnyMotionEnabled }
        XCTAssertTrue(isObs)
        core.clearInputNotice()
        core.send(.mouse(.init(action: .move, button: .none, col: 1, row: 1)))
        await core.waitUntilParserIdle()
        XCTAssertNil(core.state.inputNotice, "Unaccepted mouse event must not emit denied notice for observer")

        await transport.finishStream()
    }

    // MARK: - I-3: Core clearScrollback & resetTerminalModes

    func testI3CoreClearScrollbackAndResetTerminalModes() async throws {
        let (store, _) = makeIsolatedCheckpointStore()
        let transport = FakeTerminalPTYTransport()
        let core = TerminalSessionCore(
            transport: transport,
            appearance: makeIsolatedAppearance(),
            checkpoints: store,
            checkpointing: nil,
            hostingResolver: TestHostingResolver(.localDaemon),
            initialSize: size
        )
        core.start()
        await transport.inject(.attached(makeTestAttachedInfo(accessScope: .owner)))
        await transport.inject(.controlChanged(.init(role: .controller, writeMode: "exclusive", controllerDeviceName: nil)))

        let history = (1...30).map { "h\($0)" }.joined(separator: "\r\n")
        await transport.inject(.output(makeOutputSegment(history, at: 0, shellGeneration: 1)))
        let loaded = await waitUntil(core) { $0.metrics.parsedOffset == UInt64(history.utf8.count) }
        XCTAssertTrue(loaded)
        XCTAssertGreaterThan(core.state.scroll.bottomLine, 0)

        // Enter alt-screen + dirty modes + incomplete CSI, then resetTerminalModes().
        let dirtyModes = "\u{1b}[?1049h\u{1b}[?25l\u{1b}[?1003h\u{1b}[?1006h\u{1b}[?2004h\u{1b}[?2026h\u{1b}[99"
        await transport.inject(.output(makeOutputSegment(dirtyModes, at: UInt64(history.utf8.count), shellGeneration: 1)))
        let modesActive = await waitUntil(core) {
            $0.state.modes.alternateScreen && $0.state.modes.mouseAnyMotionEnabled && $0.state.modes.synchronizedOutput
        }
        XCTAssertTrue(modesActive)

        core.resetTerminalModes()
        await core.waitUntilParserIdle()
        XCTAssertFalse(core.state.modes.alternateScreen)
        XCTAssertFalse(core.state.modes.cursorHidden)
        XCTAssertFalse(core.state.modes.mouseReportingEnabled)
        XCTAssertFalse(core.state.modes.mouseButtonMotionEnabled)
        XCTAssertFalse(core.state.modes.mouseAnyMotionEnabled)
        XCTAssertFalse(core.state.modes.bracketedPasteMode)
        XCTAssertFalse(core.state.modes.synchronizedOutput)
        XCTAssertGreaterThan(core.state.scroll.bottomLine, 0, "resetTerminalModes must preserve scrollback history")

        // Now clearScrollback() clears normal scrollback without sending Ctrl-L to transport.
        core.scroll(.lines(-10))
        XCTAssertTrue(core.state.scroll.isUserScrolling)
        core.clearScrollback()
        await core.waitUntilParserIdle()

        XCTAssertEqual(core.state.scroll.bottomLine, 0)
        XCTAssertEqual(core.state.scroll.topLine, 0)
        XCTAssertFalse(core.state.scroll.isUserScrolling)
        let writes = await transport.acceptedWrites
        XCTAssertTrue(writes.isEmpty, "Core.clearScrollback must not send Ctrl-L")

        await transport.finishStream()
    }
}
#endif
