#if DEBUG
import Darwin
import Foundation
import Observation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

/// Deterministic regression suite for P2-02b-1b-ii Rework 1 Group B:
/// B4 (revocation during restore publish & corrupt fallback),
/// B5 (pre-start input/resize gates & dealloc during blocked restore),
/// B7 (confirmed host exit on removal failure & post-ended revocation publish).
@MainActor
final class TerminalCheckpointReworkGroupBTests: XCTestCase {
    private static let t0 = Date(timeIntervalSince1970: 1_700_200_000)

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-r1-gb-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            do { try FileManager.default.removeItem(at: dir) } catch {
                if !TerminalCheckpointStore.isNotFoundError(error) {
                    XCTFail("Cleanup failed: \(error)")
                }
            }
        }
        return dir
    }

    private func makeValidCheckpoint(
        id: UUID = UUID(), ptySessionID: String? = "pty-b", streamOffset: UInt64 = 50,
        shellGeneration: UInt64? = 1, accountID: String = "acct-b", hostNodeID: String = "node-b",
        payload: String = "RESTORE_SECRET", stateOverride: Data? = nil,
        title: String = "SecretTitle", workingDirectory: String? = "/secret"
    ) throws -> TerminalCheckpoint {
        let state: Data
        if let stateOverride {
            state = stateOverride
        } else {
            let guardState = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24, scrollback: 2_000))
            _ = guardState.feed(Array(payload.utf8)[...])
            _ = guardState.drainEvents()
            state = try guardState.serializeState()
        }
        return TerminalCheckpoint(
            sessionID: id, ptySessionID: ptySessionID, streamOffset: streamOffset,
            shellGeneration: ptySessionID == nil ? nil : shellGeneration,
            accountID: accountID, hostNodeID: hostNodeID, cols: 80, rows: 24,
            state: state, title: title, workingDirectory: workingDirectory, savedAt: Self.t0
        )
    }

    private static func watchForRestoreLeak(
        core: TerminalSessionCore,
        sawRestored: OSAllocatedUnfairLock<Bool>,
        sawTitle: OSAllocatedUnfairLock<Bool>,
        sawCwd: OSAllocatedUnfairLock<Bool>
    ) {
        withObservationTracking {
            let s = core.state
            if case .restored = s.link { sawRestored.withLock { $0 = true } }
            if s.title == "B4SecretTitle" { sawTitle.withLock { $0 = true } }
            if s.workingDirectory == "/b4-secret" { sawCwd.withLock { $0 = true } }
        } onChange: { [weak core] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let core else { return }
                    Self.watchForRestoreLeak(core: core, sawRestored: sawRestored, sawTitle: sawTitle, sawCwd: sawCwd)
                }
            }
        }
    }

    func testB09InvalidExplicitTargetAndPrestartInput() async {
        for target in ["", "   "] {
            let fake = FakeTerminalPTYTransport()
            let fixtureStore = TerminalCheckpointStore(directory: makeTempDir())
            let core = TerminalSessionCore(transport: fake, appearance: makeIsolatedAppearance(),
                checkpoints: fixtureStore,
                checkpointing: makeTestCheckpointContext().signedIn(to: fixtureStore), hostingResolver: TestHostingResolver(.localDaemon),
                opening: .restore(.init(ptySessionID: target, resumeOffset: 0, attachIntent: .observe, controlLease: nil)),
                initialSize: .init(cols: 80, rows: 24))
            core.send(.text("denied"))
            core.paste("denied")
            core.resize(.init(cols: 81, rows: 25))
            await core.waitUntilParserIdle()
            core.start()
            await core.waitForRestoreTask()
            XCTAssertTrue(core.restoreRejected)
            let calls = await fake.calls
            XCTAssertTrue(calls.isEmpty)
            await core.detach()
        }
    }

    // MARK: - B4: Revocation During Restore Publication & Corrupt Fallback

    func testB4RevocationBetweenParserRestoreAndMainApplyNeverPublishesRestoredOrLeaksMetadata() async throws {
        let dir = makeTempDir()
        let store = TerminalCheckpointStore(directory: dir)
        let ctx = makeTestCheckpointContext(accountID: "acct-b4", hostNodeID: "node-b4")
        let cp = try makeValidCheckpoint(
            ptySessionID: "pty-b4", accountID: ctx.accountID, hostNodeID: ctx.hostNodeID,
            payload: "TOP_SECRET_B4", title: "B4SecretTitle", workingDirectory: "/b4-secret"
        )
        try await store.save(cp)

        let fake = FakeTerminalPTYTransport()
        let core = TerminalSessionCore(
            id: cp.sessionID, transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: ctx.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: cp, initialSize: .init(cols: 80, rows: 24),
            scheduler: ManualTerminalSessionScheduler(), framePublishInterval: .zero
        )

        // Track every MainActor state transition via Observation so even a 1-frame flash is caught.
        let sawRestoredFlash = OSAllocatedUnfairLock(initialState: false)
        let sawTitleFlash = OSAllocatedUnfairLock(initialState: false)
        let sawCwdFlash = OSAllocatedUnfairLock(initialState: false)
        Self.watchForRestoreLeak(core: core, sawRestored: sawRestoredFlash, sawTitle: sawTitleFlash, sawCwd: sawCwdFlash)

        // Deterministic barrier AFTER parserQueue passed its final stillValid() check and right BEFORE
        // flushing `.restored` onto DispatchQueue.main: revoke the account INSIDE this exact window!
        let parserReady = TestAsyncGate()
        let revokeCompleted = DispatchSemaphore(value: 0)
        core.driver.setBeforePublishRestoreHookForTesting {
            parserReady.signal()
            _ = revokeCompleted.wait(timeout: .now() + .seconds(10))
        }

        core.start()
        await parserReady.wait()
        await store.removeAll(accountID: ctx.accountID)
        var sealed = TerminalRenderFrame()
        _ = core.renderSource.copyFrame(into: &sealed)
        XCTAssertTrue(sealed.isAccessRevoked, "B01 account revocation must seal reads before parser resumes")
        revokeCompleted.signal()

        // Queue a check directly behind TerminalFrameDelivery's pending main-queue block so even a 1-frame flash is caught.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if case .restored = core.state.link { sawRestoredFlash.withLock { $0 = true } }
                    if core.state.title == "B4SecretTitle" { sawTitleFlash.withLock { $0 = true } }
                    if core.state.workingDirectory == "/b4-secret" { sawCwdFlash.withLock { $0 = true } }
                    cont.resume()
                }
            }
        }

        // Now let MainActor drain and observe the terminal rejected state.
        let ended = await waitUntil(core, timeoutSeconds: 5.0) {
            if case .ended(_, let err) = $0.state.link { return err?.code == .policyDenied }
            return false
        }
        XCTAssertTrue(ended, "B4: revoked restore must finish with .ended(policyDenied)")
        XCTAssertFalse(sawRestoredFlash.withLock { $0 }, "B4: revoked restore must NEVER publish .restored on MainActor")
        XCTAssertFalse(sawTitleFlash.withLock { $0 }, "B4: revoked restore must NEVER flash foreign title")
        XCTAssertFalse(sawCwdFlash.withLock { $0 }, "B4: revoked restore must NEVER flash foreign workingDirectory")

        let text = await core.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 0, endCol: 80))
        XCTAssertFalse(text.contains("TOP_SECRET_B4"), "B4: revoked restore must leave zero readable old screen")
        let calls = await fake.calls
        XCTAssertTrue(calls.isEmpty, "B4: revoked restore must never start transport")
    }

    func testB4RevocationDuringCorruptCheckpointCleanupBlocksFallbackTransportLaunch() async throws {
        let dir = makeTempDir()
        let ctx = makeTestCheckpointContext(accountID: "acct-b4c", hostNodeID: "node-b4c")
        let corrupt = try makeValidCheckpoint(
            ptySessionID: "pty-b4-corrupt", accountID: ctx.accountID, hostNodeID: ctx.hostNodeID,
            stateOverride: Data([0xDE, 0xAD, 0xBE, 0xEF])
        )
        let enteredCleanup = TestAsyncGate()
        let releaseCleanup = TestAsyncGate()
        let store = TerminalCheckpointStore(
            directory: dir,
            beforeRemoveIfMatching: {
                enteredCleanup.signal()
                await releaseCleanup.wait()
            }
        )
        try await store.save(corrupt)

        let fake = FakeTerminalPTYTransport()
        let core = TerminalSessionCore(
            id: corrupt.sessionID, transport: fake, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: ctx.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: corrupt, opening: .new, initialSize: .init(cols: 80, rows: 24),
            scheduler: ManualTerminalSessionScheduler(), framePublishInterval: .zero
        )

        // Start restore; pause deterministically INSIDE `removeIfMatching`, revoke the account, then release!
        core.start()
        await enteredCleanup.wait()
        await store.removeAll(accountID: ctx.accountID)
        releaseCleanup.signal()

        let ended = await waitUntil(core, timeoutSeconds: 5.0) {
            if case .ended(_, let err) = $0.state.link { return err?.code == .policyDenied }
            return false
        }
        XCTAssertTrue(ended, "B4 corrupt: revoked corrupt restore must end with policyDenied")
        let calls = await fake.calls
        XCTAssertTrue(calls.isEmpty, "B4 corrupt: revoked corrupt restore must NEVER launch .restore(0) or .new")
    }

    // MARK: - B5: Pre-Start Input/Resize Gates & Dealloc During Blocked Restore

    func testB5PreStartHistoryOnlyAndPendingRestoreBlockInputPasteAndRemoteResize() async throws {
        let dir = makeTempDir()
        let store = TerminalCheckpointStore(directory: dir)
        let ctx = makeTestCheckpointContext(accountID: "acct-b5", hostNodeID: "node-b5")
        let cp = try makeValidCheckpoint(ptySessionID: "pty-b5", accountID: ctx.accountID, hostNodeID: ctx.hostNodeID)

        // 1. `.historyOnly` BEFORE `start()`: resize updates local layout only, NEVER calls transport.resize/write.
        let fakeHist = FakeTerminalPTYTransport()
        let histCore = TerminalSessionCore(
            id: cp.sessionID, transport: fakeHist, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: ctx.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: cp, restorationMode: .historyOnly, initialSize: .init(cols: 80, rows: 24)
        )
        histCore.resize(.init(cols: 110, rows: 35))
        histCore.send(.text("blocked"))
        histCore.paste("blocked-paste")
        await histCore.waitUntilParserIdle()
        let histCalls = await fakeHist.calls
        XCTAssertTrue(histCalls.isEmpty, "B5: pre-start .historyOnly must NEVER call transport.resize or transport.write, got \(histCalls)")

        // 2. `.automatic` with pending checkpoint BEFORE `start()`: send/paste/resize must NOT enter transport writer.
        let fakeAuto = FakeTerminalPTYTransport()
        let autoCore = TerminalSessionCore(
            id: cp.sessionID, transport: fakeAuto, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: ctx.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: cp, restorationMode: .automatic, initialSize: .init(cols: 80, rows: 24)
        )
        autoCore.send(.text("early-send"))
        autoCore.paste("early-paste")
        autoCore.resize(.init(cols: 100, rows: 30))
        await autoCore.waitUntilParserIdle()
        let autoCalls = await fakeAuto.calls
        XCTAssertTrue(autoCalls.isEmpty, "B5: pre-start pending restore must NOT send/paste/resize to transport, got \(autoCalls)")
    }

    func testB5DeallocatingCoreDuringBlockedRestoreCancelsWithoutStartingTransport() async throws {
        let dir = makeTempDir()
        let store = TerminalCheckpointStore(directory: dir)
        let ctx = makeTestCheckpointContext(accountID: "acct-b5d", hostNodeID: "node-b5d")
        let cp = try makeValidCheckpoint(ptySessionID: "pty-b5d", accountID: ctx.accountID, hostNodeID: ctx.hostNodeID)
        try await store.save(cp)

        let fake = FakeTerminalPTYTransport()
        let blockParser = DispatchSemaphore(value: 0)
        let parserBlocked = TestAsyncGate()
        weak var weakCore: TerminalSessionCore?
        let capturedQueue: DispatchQueue

        do {
            let core = TerminalSessionCore(
                id: cp.sessionID, transport: fake, appearance: makeIsolatedAppearance(),
                checkpoints: store, checkpointing: ctx.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
                restoring: cp, initialSize: .init(cols: 80, rows: 24),
                scheduler: ManualTerminalSessionScheduler(), framePublishInterval: .zero
            )
            weakCore = core
            capturedQueue = core.driver.parserQueue
            capturedQueue.async {
                parserBlocked.signal()
                _ = blockParser.wait(timeout: .now() + .seconds(10))
            }
            await parserBlocked.wait()

            core.start()
            // Yield so the restore Task starts and suspends on `await driver.restoreCheckpoint(...)`.
            await Task.yield()
            await Task.yield()
        }

        // Last external reference was dropped while parserQueue is still blocked:
        // Core MUST deallocate immediately instead of being retained strongly across await!
        XCTAssertNil(weakCore, "B5: restore task must NOT strongly retain Core across async restore wait")

        blockParser.signal()
        // Drain parserQueue and MainActor to confirm no late transport.start occurs.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            capturedQueue.async { DispatchQueue.main.async { cont.resume() } }
        }
        await Task.yield()
        let calls = await fake.calls
        XCTAssertTrue(calls.isEmpty, "B5: releasing Core during blocked restore must never launch transport late, got \(calls)")
    }

    // MARK: - B7: Confirmed Host Exit on Removal Failure & Post-Ended Revocation Status

    func testB7NaturalExitAndFailureStateRemovalFailurePreserveHostExitAndPublishDisabled() async throws {
        // 1. Natural exit with exitCode 0 -> forget(false) hits unlink failure -> hostExitConfirmed MUST be true
        //    and state.checkpoint MUST publish .disabled with failure == nil.
        let dir1 = makeTempDir()
        let failRemove = OSAllocatedUnfairLock(initialState: false)
        let store1 = TerminalCheckpointStore(
            directory: dir1,
            removeFile: { url in
                if failRemove.withLock({ $0 }) { throw POSIXError(.EACCES) }
                try FileManager.default.removeItem(at: url)
            }
        )
        let id1 = UUID()
        let ctx1 = makeTestCheckpointContext(accountID: "acct-b7-1", hostNodeID: "node-b7")
        let demand1 = DemandLatch()
        let fake1 = FakeTerminalPTYTransport(onDemand: { demand1.signal() })
        let core1 = TerminalSessionCore(
            id: id1, transport: fake1, appearance: makeIsolatedAppearance(),
            checkpoints: store1, checkpointing: ctx1.signedIn(to: store1), hostingResolver: TestHostingResolver(.localDaemon),
            initialSize: .init(cols: 80, rows: 24), scheduler: ManualTerminalSessionScheduler(),
            framePublishInterval: .zero
        )
        core1.start()
        await demand1.wait(count: 1)
        await fake1.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-b7-1", accessScope: .owner)))
        await demand1.wait(count: 2)
        await fake1.inject(.output(makeOutputSegment("NATURAL_EXIT", at: 0, shellGeneration: 1)))
        await demand1.wait(count: 3)
        await core1.waitUntilParserIdle()
        await core1.saveCheckpoint()
        XCTAssertEqual(core1.state.checkpoint.eligibility, .enabled)

        // Host exits naturally with confirmed exit code 0.
        await fake1.inject(.ended(exitCode: 0, error: nil))
        await fake1.finishStream()
        let ended1 = await waitUntil(core1) {
            if case .ended(let code, let err) = $0.state.link { return code == 0 && err == nil }
            return false
        }
        XCTAssertTrue(ended1)

        // Inject unlink failure and call forget(false) per Ruling D (closing already-ended tab).
        failRemove.withLock { $0 = true }
        let outcome1 = await core1.forget(.historyOnly)
        XCTAssertEqual(outcome1, .removalFailed(hostExitConfirmed: true), "B7: natural confirmed exit + forget(false) removal failure must preserve hostExitConfirmed == true")
        XCTAssertEqual(core1.state.checkpoint.eligibility, .disabled, "B7: post-ended revocation must publish .disabled")
        XCTAssertNil(core1.state.checkpoint.failure, "B7: post-ended revocation must clear failure")

        // 2. Active `.io` failure state -> confirmed exit via forget(true) -> removal fails:
        //    must return .removalFailed(hostExitConfirmed: true) AND clear stale .io failure & publish .disabled!
        let dir2 = makeTempDir()
        let failRename = OSAllocatedUnfairLock(initialState: false)
        let failRemove2 = OSAllocatedUnfairLock(initialState: false)
        let store2 = TerminalCheckpointStore(
            directory: dir2,
            renameFile: { src, dst in
                if failRename.withLock({ $0 }) { errno = EIO; return -1 }
                return Darwin.rename(src, dst)
            },
            removeFile: { url in
                if failRemove2.withLock({ $0 }) { throw POSIXError(.EACCES) }
                try FileManager.default.removeItem(at: url)
            }
        )
        let id2 = UUID()
        let ctx2 = makeTestCheckpointContext(accountID: "acct-b7-2", hostNodeID: "node-b7")
        let demand2 = DemandLatch()
        let fake2 = FakeTerminalPTYTransport(onDemand: { demand2.signal() })
        let core2 = TerminalSessionCore(
            id: id2, transport: fake2, appearance: makeIsolatedAppearance(),
            checkpoints: store2, checkpointing: ctx2.signedIn(to: store2), hostingResolver: TestHostingResolver(.localDaemon),
            initialSize: .init(cols: 80, rows: 24), scheduler: ManualTerminalSessionScheduler(),
            framePublishInterval: .zero
        )
        core2.start()
        await demand2.wait(count: 1)
        await fake2.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-b7-2", accessScope: .owner)))
        await demand2.wait(count: 2)
        await fake2.inject(.output(makeOutputSegment("GOOD", at: 0, shellGeneration: 1)))
        await demand2.wait(count: 3)
        await core2.waitUntilParserIdle()
        await core2.saveCheckpoint()

        // Produce an active `.io` failure state while enabled.
        failRename.withLock { $0 = true }
        await fake2.inject(.output(makeOutputSegment("FAIL_IO", at: 4, shellGeneration: 1)))
        await demand2.wait(count: 4)
        await core2.waitUntilParserIdle()
        await core2.saveCheckpoint()
        XCTAssertEqual(core2.state.checkpoint.eligibility, .enabled)
        XCTAssertEqual(core2.state.checkpoint.failure, .io)

        // Now host confirms exit during terminating forget, while unlink fails with EACCES.
        let target2 = try XCTUnwrap(core2.currentAttachmentIdentity)
        failRemove2.withLock { $0 = true }
        let outcome2 = await core2.forget(.terminating(expecting: target2))
        XCTAssertEqual(outcome2, .removalFailed(hostExitConfirmed: true))
        XCTAssertEqual(core2.state.checkpoint.eligibility, .disabled, "B7: post-ended revocation must publish .disabled even after .io failure")
        XCTAssertNil(core2.state.checkpoint.failure, "B7: post-ended revocation must clear stale .io failure warning")

        // 3. Unknown-host `.historyOnly` close: detach() and forget(true) preserve disk checkpoint without closing host;
        //    only explicit user forget(false) deletes the owned checkpoint.
        let dir3 = makeTempDir()
        let store3 = TerminalCheckpointStore(directory: dir3)
        let ctx3 = makeTestCheckpointContext(accountID: "acct-b7-3", hostNodeID: "node-unknown")
        let cp3 = try makeValidCheckpoint(ptySessionID: "pty-b7-unknown", accountID: ctx3.accountID, hostNodeID: ctx3.hostNodeID)
        try await store3.save(cp3)
        let fake3 = FakeTerminalPTYTransport()
        let histCore = TerminalSessionCore(
            id: cp3.sessionID, transport: fake3, appearance: makeIsolatedAppearance(),
            checkpoints: store3, checkpointing: ctx3.signedIn(to: store3), hostingResolver: TestHostingResolver(.unknown),
            restoring: cp3, restorationMode: .historyOnly, initialSize: .init(cols: 80, rows: 24)
        )
        histCore.start()
        let histReady = await waitUntil(histCore) { $0.state.isHistoryOnly }
        XCTAssertTrue(histReady)
        XCTAssertNil(histCore.currentAttachmentIdentity)
        let termOutcome = await histCore.forget(.terminating(expecting: target2))
        XCTAssertEqual(termOutcome, .targetChanged)
        let afterTerm = await store3.load(sessionID: cp3.sessionID)
        XCTAssertEqual(afterTerm, cp3, "B7: historyOnly terminating forget must keep checkpoint for unknown host")
        await histCore.detach()
        let afterDetach = await store3.load(sessionID: cp3.sessionID)
        XCTAssertEqual(afterDetach, cp3, "B7: historyOnly local close/detach must keep checkpoint until explicit forget(.historyOnly)")
        let explicitForget = await histCore.forget(.historyOnly)
        XCTAssertEqual(explicitForget, .forgotten)
        let afterForget = await store3.load(sessionID: cp3.sessionID)
        XCTAssertNil(afterForget, "B7: explicit forget(false) deletes owned historyOnly checkpoint")
        let calls3 = await fake3.calls
        XCTAssertTrue(calls3.isEmpty)
    }
}
#endif
