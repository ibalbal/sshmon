#if DEBUG
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

private struct InitWindowPlugin: TerminalSessionPlugin {
    let onProbeIntervalRead: @Sendable () -> Void
    var stateKey: WritableKeyPath<TerminalSessionState, String> { \.title }
    var screenProbeInterval: Duration? {
        onProbeIntervalRead()
        return nil
    }

    mutating func handle(
        _ signal: TerminalSignal,
        screen: any TerminalScreenReader,
        now: ContinuousClock.Instant
    ) -> String? {
        nil
    }
}

/// Deterministic regression suite for P2-02b-1b-ii Closure 1 Group B:
/// P0-3 (revoked explicit `.restore` without checkpoint never launches transport),
/// NB-4 (concurrent explicit saves on unchanged state coalesce into a single commit),
/// P1-4 (concurrent Core init and account logout never loses revocation or data-races).
@MainActor
final class TerminalCheckpointClosureGroupBTests: XCTestCase {
    private static let t0 = Date(timeIntervalSince1970: 1_700_400_000)

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-c1-gb-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            do {
                try FileManager.default.removeItem(at: dir)
            } catch {
                if !TerminalCheckpointStore.isNotFoundError(error) {
                    XCTFail("Cleanup failed: \(error)")
                }
            }
        }
        return dir
    }

    private func makeCheckpoint(
        id: UUID = UUID(),
        ptySessionID: String? = "pty-b",
        accountID: String,
        hostNodeID: String,
        payload: String = "SECRET_NORM",
        stateOverride: Data? = nil,
        title: String = "NormTitle",
        workingDirectory: String? = "/norm"
    ) throws -> TerminalCheckpoint {
        let state: Data
        if let stateOverride {
            state = stateOverride
        } else {
            let guardState = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24, scrollback: 500))
            _ = guardState.feed(Array(payload.utf8)[...])
            _ = guardState.drainEvents()
            state = try guardState.serializeState()
        }
        return TerminalCheckpoint(
            sessionID: id,
            ptySessionID: ptySessionID,
            streamOffset: 42,
            shellGeneration: ptySessionID == nil ? nil : 1,
            accountID: accountID,
            hostNodeID: hostNodeID,
            cols: 80,
            rows: 24,
            state: state,
            title: title,
            workingDirectory: workingDirectory,
            savedAt: Self.t0
        )
    }

    private func makeCore(
        id: UUID = UUID(),
        transport: FakeTerminalPTYTransport,
        store: TerminalCheckpointStore,
        context: TerminalCheckpointContext?,
        restoring: TerminalCheckpoint? = nil,
        opening: AirTTYTerminalOpenIntent = .new,
        plugins: [any TerminalSessionPlugin] = TerminalSessionPlugins.standard,
        scrollbackLines: Int = 500,
        clock: ManualCheckpointDateClock = .init(t0)
    ) -> TerminalSessionCore {
        TerminalSessionCore(
            id: id,
            transport: transport,
            appearance: makeIsolatedAppearance(scrollbackLines: scrollbackLines),
            checkpoints: store,
            checkpointing: context,
            hostingResolver: TestHostingResolver(.localDaemon),
            restoring: restoring,
            opening: opening,
            plugins: plugins,
            initialSize: .init(cols: 80, rows: 24),
            scheduler: ManualTerminalSessionScheduler(),
            dateProvider: clock.provider,
            framePublishInterval: .zero
        )
    }

    // MARK: - P0-3: Revoked No-Checkpoint Explicit Restore

    func testP03NoCheckpointExplicitRestoreRevokedBeforeStartNeverLaunchesTransport() async throws {
        let store = TerminalCheckpointStore(directory: makeTempDir())
        let ctx = makeTestCheckpointContext(accountID: "acct-a", hostNodeID: "node-a").signedIn(to: store)
        let fake = FakeTerminalPTYTransport()
        let core = makeCore(
            transport: fake,
            store: store,
            context: ctx,
            restoring: nil,
            opening: .restore(AirTTYPTYResume(ptySessionID: "pty-explicit", resumeOffset: 0))
        )

        await store.removeAll(accountID: "acct-a")
        core.start()

        let ended = await waitUntil(core, timeoutSeconds: 2.0) {
            if case .ended(_, let err) = $0.state.link {
                return err?.code == .policyDenied
            }
            return false
        }
        XCTAssertTrue(ended, "P0-3: revoked explicit .restore without checkpoint must end with .policyDenied")
        let calls = await fake.calls
        XCTAssertTrue(calls.isEmpty, "P0-3: revoked explicit .restore must never launch transport, got \(calls)")
        await fake.finishStream()
    }

    func testP03ReaderQueuedBeforeTransportStartRevocationBlocksStartAcrossRestoreBranches() async throws {
        struct BranchCase {
            let label: String
            let checkpoint: TerminalCheckpoint?
            let opening: AirTTYTerminalOpenIntent
            let verifyClearedScreen: Bool
        }

        let dir = makeTempDir()
        let store = TerminalCheckpointStore(directory: dir)
        let hostNodeID = "node-p03-late"

        let normalCP = try makeCheckpoint(
            ptySessionID: "pty-norm",
            accountID: "acct-p03-norm",
            hostNodeID: hostNodeID,
            payload: "SECRET_NORM"
        )
        let corruptPTYCP = try makeCheckpoint(
            ptySessionID: "pty-corrupt",
            accountID: "acct-p03-corrupt-pty",
            hostNodeID: hostNodeID,
            stateOverride: Data([0xDE, 0xAD, 0xBE, 0xEF])
        )
        let corruptNewCP = try makeCheckpoint(
            ptySessionID: nil,
            accountID: "acct-p03-corrupt-new",
            hostNodeID: hostNodeID,
            stateOverride: Data([0xCA, 0xFE, 0xBA, 0xBE])
        )
        try await store.save(normalCP)
        try await store.save(corruptPTYCP)
        try await store.save(corruptNewCP)

        let cases: [(accountID: String, branch: BranchCase)] = [
            (
                "acct-p03-norm",
                BranchCase(label: "normalRestore", checkpoint: normalCP, opening: .new, verifyClearedScreen: true)
            ),
            (
                "acct-p03-corrupt-pty",
                BranchCase(label: "corruptFallbackPTY", checkpoint: corruptPTYCP, opening: .new, verifyClearedScreen: false)
            ),
            (
                "acct-p03-corrupt-new",
                BranchCase(label: "corruptFallbackNew", checkpoint: corruptNewCP, opening: .new, verifyClearedScreen: false)
            ),
            (
                "acct-p03-explicit",
                BranchCase(
                    label: "noCheckpointExplicitRestore",
                    checkpoint: nil,
                    opening: .restore(AirTTYPTYResume(ptySessionID: "pty-exp-late", resumeOffset: 0)),
                    verifyClearedScreen: false
                )
            )
        ]

        for (accountID, entry) in cases {
            let ctx = makeTestCheckpointContext(accountID: accountID, hostNodeID: hostNodeID).signedIn(to: store)
            let fake = FakeTerminalPTYTransport()
            let core = makeCore(
                id: entry.checkpoint?.sessionID ?? UUID(),
                transport: fake,
                store: store,
                context: ctx,
                restoring: entry.checkpoint,
                opening: entry.opening
            )

            let enteredStart = TestAsyncGate()
            let releaseStart = TestAsyncGate()
            core.driver.setBeforeTransportStartHookForTesting {
                enteredStart.signal()
                await releaseStart.wait()
            }

            core.start()
            await enteredStart.wait()
            await store.removeAll(accountID: accountID)
            releaseStart.signal()

            let ended = await waitUntil(core, timeoutSeconds: 2.0) {
                if case .ended(_, let err) = $0.state.link {
                    return err?.code == .policyDenied
                }
                return false
            }
            XCTAssertTrue(ended, "P0-3 \(entry.label): revocation before transport.start must end with .policyDenied")
            let calls = await fake.calls
            XCTAssertTrue(calls.isEmpty, "P0-3 \(entry.label): transport.start must never be called after revocation, got \(calls)")
            if entry.verifyClearedScreen {
                let line0 = await core.screenText(range: TerminalTextRange(startRow: 0, startCol: 0, endRow: 0, endCol: 80))
                XCTAssertFalse(line0.contains("SECRET_NORM"), "P0-3 \(entry.label): revoked restore must wipe screen state")
                XCTAssertEqual(core.state.title, "", "P0-3 \(entry.label): revoked restore must clear title")
                XCTAssertNil(core.state.workingDirectory, "P0-3 \(entry.label): revoked restore must clear workingDirectory")
            }
            await fake.finishStream()
        }
    }

    // MARK: - NB-4: Concurrent Explicit Save Coalescing

    func testNB4ConcurrentExplicitSavesOnUnchangedStateCoalesceIntoSingleCommit() async throws {
        let dir = makeTempDir()
        let commitCount = OSAllocatedUnfairLock(initialState: 0)
        let pausedGate = TestAsyncGate()
        let releaseGate = TestAsyncGate()
        let store = TerminalCheckpointStore(
            directory: dir,
            beforeCommit: { _, _ in
                let count = commitCount.withLock { c -> Int in
                    c += 1
                    return c
                }
                if count == 1 {
                    pausedGate.signal()
                    await releaseGate.wait()
                }
            }
        )

        let sessionID = UUID()
        let clock = ManualCheckpointDateClock(Self.t0)
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let core = makeCore(
            id: sessionID,
            transport: fake,
            store: store,
            context: makeTestCheckpointContext(accountID: "acct-nb4", hostNodeID: "node-nb4").signedIn(to: store),
            clock: clock
        )

        core.start()
        await demand.wait(count: 1)
        await fake.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-nb4", accessScope: .owner)))
        await demand.wait(count: 2)
        await fake.inject(.output(makeOutputSegment("COALESCE", at: 0, shellGeneration: 1)))
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()

        let save1 = Task { await core.saveCheckpoint() }
        await pausedGate.wait()

        // Launch save2 while save1 is paused in beforeCommit with zero new output.
        let admitted = TestAsyncGate()
        let saves = core.driver.checkpointController.saves
        saves.observer.withLock { observer in
            observer = { work, change in
                if work == .pending && change == -1 { admitted.signal() }
            }
        }
        let returned = OSAllocatedUnfairLock(initialState: false)
        let save2 = Task {
            await core.saveCheckpoint()
            returned.withLock { $0 = true }
        }
        await admitted.wait()
        XCTAssertFalse(returned.withLock { $0 })
        XCTAssertNil(core.state.checkpoint.lastSavedAt)
        saves.observer.withLock { $0 = nil }

        releaseGate.signal()
        await save1.value
        await save2.value

        let commits = commitCount.withLock { $0 }
        XCTAssertEqual(commits, 1, "NB-4: concurrent explicit saves on unchanged state must coalesce into 1 commit")
        XCTAssertNotNil(core.state.checkpoint.lastSavedAt, "NB-4: coalesced save must update lastSavedAt")
        let onDisk = await store.load(sessionID: sessionID)
        XCTAssertNotNil(onDisk, "NB-4: coalesced save must persist checkpoint on disk")
        await fake.finishStream()
    }

    // MARK: - P1-4: Concurrent Core Init & Account Logout

    func testP14ConcurrentCoreInitAndAccountLogoutNeverLosesRevocationOrRaces() async throws {
        let dir = makeTempDir()
        let store = TerminalCheckpointStore(directory: dir)
        var invalidatedCount = 0

        for i in 0..<15 {
            let acct = "acct-p14-\(i)"
            let ctx = makeTestCheckpointContext(accountID: acct, hostNodeID: "node-p14").signedIn(to: store)
            let demand = DemandLatch()
            let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
            let mode = i % 3

            let core: TerminalSessionCore
            let logoutTask: Task<Void, Never>

            if mode == 0 {
                // Deterministic init-window overlap: removeAll runs while Core is inside
                // TerminalSessionProbes.init (after controller init, before handler/hooks wiring).
                let enteredWindow = TestAsyncGate()
                let logoutDone = DispatchSemaphore(value: 0)
                logoutTask = Task.detached(priority: .userInitiated) {
                    await enteredWindow.wait()
                    await store.removeAll(accountID: acct)
                    _ = await store.all()
                    logoutDone.signal()
                }
                let hookPlugin = InitWindowPlugin {
                    enteredWindow.signal()
                    _ = logoutDone.wait(timeout: .now() + .seconds(5))
                }
                core = makeCore(transport: fake, store: store, context: ctx, plugins: [hookPlugin], scrollbackLines: 200)
            } else if mode == 1 {
                // Non-blocking race across controller registration and handler installation.
                let enteredWindow = TestAsyncGate()
                logoutTask = Task.detached(priority: .userInitiated) {
                    await enteredWindow.wait()
                    await store.removeAll(accountID: acct)
                }
                let hookPlugin = InitWindowPlugin { enteredWindow.signal() }
                core = makeCore(transport: fake, store: store, context: ctx, plugins: [hookPlugin], scrollbackLines: 200)
            } else {
                // Unconstrained concurrent logout around Core construction.
                logoutTask = Task.detached(priority: .userInitiated) {
                    await store.removeAll(accountID: acct)
                }
                core = makeCore(transport: fake, store: store, context: ctx, scrollbackLines: 10_000)
            }

            await logoutTask.value
            await core.waitUntilParserIdle()

            let bindingInvalidated = !core.scope.isLive
            if bindingInvalidated {
                invalidatedCount += 1
                XCTAssertEqual(
                    core.state.checkpoint.eligibility,
                    .disabled,
                    "P1-4 iteration \(i) (mode \(mode)): logout during Core.init must not lose pre-start revocation"
                )
            }

            core.start()
            if bindingInvalidated {
                await core.waitForRestoreTask()
                let calls = await fake.calls
                XCTAssertTrue(calls.isEmpty)
            } else {
            await demand.wait(count: 1)
            await fake.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-p14-\(i)", accessScope: .owner)))
            await demand.wait(count: 2)
            await fake.inject(.output(makeOutputSegment("P14-\(i)", at: 0, shellGeneration: 1)))
            await demand.wait(count: 3)
            await core.waitUntilParserIdle()

            }
            if bindingInvalidated {
                XCTAssertEqual(
                    core.state.checkpoint.eligibility,
                    .disabled,
                    "P1-4 iteration \(i): invalidated binding must stay .disabled after owner attach"
                )
                await core.saveCheckpoint()
                let onDisk = await store.load(sessionID: core.id)
                XCTAssertNil(onDisk, "P1-4 iteration \(i): invalidated binding must write nothing to disk")
            }

            await fake.inject(.ended(exitCode: 0, error: nil))
            await fake.finishStream()
            let ended = await waitUntil(core, timeoutSeconds: 2.0) {
                if case .ended = $0.state.link { return true }
                return false
            }
            XCTAssertTrue(ended, "P1-4 iteration \(i): session must end cleanly")
        }

        XCTAssertGreaterThan(invalidatedCount, 0, "P1-4: loop must observe concurrent binding invalidation during init")
    }
}
#endif
