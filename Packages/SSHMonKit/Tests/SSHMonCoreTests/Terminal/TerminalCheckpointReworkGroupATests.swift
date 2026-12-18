#if DEBUG
import Darwin
import Foundation
import os
import SwiftTerm
import XCTest
@testable import SSHMonCore

/// Deterministic regression suite for P2-02b-1b-ii Rework 1 Group A:
/// B1 (ownership-guarded forget), B2 (account logout timer/save revocation),
/// B3 (unified revocation/deinit/rename serialization), B8 (recoverable capacity commit).
@MainActor
final class TerminalCheckpointReworkGroupATests: XCTestCase {
    private static let t0 = Date(timeIntervalSince1970: 1_700_100_000)

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-r1-ga-\(UUID().uuidString)", isDirectory: true)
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
        id: UUID = UUID(), ptySessionID: String? = "pty-a", streamOffset: UInt64 = 42,
        shellGeneration: UInt64? = 1, accountID: String = "acct-a", hostNodeID: String = "node-a",
        payload: String = "SECRET_A", stateOverride: Data? = nil, savedAt: Date = t0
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
            state: state, title: "T-\(accountID)", workingDirectory: "/\(accountID)", savedAt: savedAt
        )
    }

    private func makeCore(
        id: UUID = UUID(), transport: FakeTerminalPTYTransport, store: TerminalCheckpointStore,
        context: TestCheckpointSpec?, restoring: TerminalCheckpoint? = nil,
        opening: AirTTYTerminalOpenIntent = .new, scheduler: ManualTerminalSessionScheduler = .init(),
        clock: ManualCheckpointDateClock = .init(t0)
    ) -> TerminalSessionCore {
        TerminalSessionCore(
            id: id, transport: transport, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: context?.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: restoring, opening: opening, initialSize: .init(cols: 80, rows: 24),
            scheduler: scheduler, dateProvider: clock.provider, framePublishInterval: .zero
        )
    }

    // MARK: - B1: Ownership-Guarded Removal on forget(terminating: false)

    func testB1ForgetAfterFailedOrForeignOwnershipNeverDeletesOtherAccountsCheckpoint() async throws {
        let dir = makeTempDir()
        let store = TerminalCheckpointStore(directory: dir)
        let sessionID = UUID()
        let cpA = try makeValidCheckpoint(id: sessionID, accountID: "acct-a", hostNodeID: "node-a", payload: "A_ONLY")

        struct Case {
            let label: String
            let context: TestCheckpointSpec?
            let opening: AirTTYTerminalOpenIntent
            let startBeforeForget: Bool
        }
        let cases: [Case] = [
            .init(label: "wrongAccount", context: makeTestCheckpointContext(accountID: "acct-b", hostNodeID: "node-a"), opening: .new, startBeforeForget: true),
            .init(label: "wrongHost", context: makeTestCheckpointContext(accountID: "acct-a", hostNodeID: "node-b"), opening: .new, startBeforeForget: true),
            .init(label: "nilContext", context: nil, opening: .new, startBeforeForget: true),
            .init(label: "unverifiedAccount", context: makeTestCheckpointContext(accountID: "acct-a", hostNodeID: "node-a", policy: .doNotPersist(.unverifiedAccount)), opening: .new, startBeforeForget: true),
            .init(label: "guestOfShare", context: makeTestCheckpointContext(accountID: "acct-a", hostNodeID: "node-a", policy: .doNotPersist(.guestOfShare)), opening: .new, startBeforeForget: true),
            .init(label: "wrongExplicitPTY", context: makeTestCheckpointContext(accountID: "acct-a", hostNodeID: "node-a"), opening: .restore(.init(ptySessionID: "pty-other", resumeOffset: 0)), startBeforeForget: true),
            .init(label: "nilContextWithoutStart", context: nil, opening: .new, startBeforeForget: false),
        ]

        for entry in cases {
            try await store.save(cpA)
            let ticketA = store.issueSaveTicket(sessionID: sessionID, accountID: "acct-a", eligibilityEpoch: 1)
            let core = makeCore(
                id: sessionID, transport: FakeTerminalPTYTransport(), store: store,
                context: entry.context, restoring: cpA, opening: entry.opening
            )
            if entry.startBeforeForget {
                core.start()
                let rejected = await waitUntil(core) {
                    if case .ended(_, let err) = $0.state.link { return err?.code == .policyDenied }
                    return false
                }
                XCTAssertTrue(rejected, "\(entry.label): restore must be rejected")
            }
            let outcome = await core.forget(terminating: false)
            XCTAssertEqual(outcome, .removalFailed(hostExitConfirmed: false), entry.label)
            let stillOnDisk = await store.load(sessionID: sessionID)
            XCTAssertEqual(stillOnDisk, cpA, "B1 \(entry.label): foreign/rejected forget must NOT delete Account A checkpoint")
            XCTAssertTrue(store.isTicketValid(ticketA), "B1 \(entry.label): foreign/rejected forget must NOT invalidate Account A save ticket")
        }

        // Same UUID reclaimed by Account B after Account A logged out: stale Core A calling forget(false)
        // must neither delete B's checkpoint nor invalidate B's queued save ticket.
        let staleCoreA = makeCore(
            id: sessionID, transport: FakeTerminalPTYTransport(), store: store,
            context: makeTestCheckpointContext(accountID: "acct-a", hostNodeID: "node-a")
        )
        await store.removeAll(accountID: "acct-a")
        let cpB = try makeValidCheckpoint(id: sessionID, ptySessionID: "pty-b", accountID: "acct-b", hostNodeID: "node-b", payload: "B_NEW")
        try await store.save(cpB)
        let ticketB = store.issueSaveTicket(sessionID: sessionID, accountID: "acct-b", eligibilityEpoch: 1)

        _ = await staleCoreA.forget(terminating: false)
        let diskAfterStaleForget = await store.load(sessionID: sessionID)
        XCTAssertEqual(diskAfterStaleForget, cpB, "B1: stale Core A must NOT delete Account B's reclaimed UUID checkpoint")
        XCTAssertTrue(store.isTicketValid(ticketB), "B1: stale Core A must NOT invalidate Account B's ticket")
    }

    // MARK: - B2: Account Logout Revokes Armed Periodic Timer, Explicit, Reattach & Detach Saves

    func testB2AccountLogoutPreventsPeriodicExplicitReattachAndDetachResurrection() async throws {
        let dir = makeTempDir()
        let store = TerminalCheckpointStore(directory: dir)
        let scheduler = ManualTerminalSessionScheduler()
        let clock = ManualCheckpointDateClock(Self.t0)

        // Account B has a checkpoint in the same directory and must remain completely unaffected.
        let idB = UUID()
        let cpB = try makeValidCheckpoint(id: idB, ptySessionID: "pty-b", accountID: "acct-b", hostNodeID: "node-b", payload: "KEEP_B")
        try await store.save(cpB)

        // Account A starts with NO file on disk yet, receives output -> arms 2s quiet timer.
        let idA = UUID()
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let coreA = makeCore(
            id: idA, transport: fake, store: store,
            context: makeTestCheckpointContext(accountID: "acct-a", hostNodeID: "node-a"),
            scheduler: scheduler, clock: clock
        )
        coreA.start()
        await demand.wait(count: 1)
        await fake.inject(.attached(makeTestAttachedInfo(sessionID: "s1", ptySessionID: "pty-a", accessScope: .owner)))
        await demand.wait(count: 2)
        await fake.inject(.output(makeOutputSegment("BEFORE_LOGOUT\r\n", at: 0, shellGeneration: 1)))
        await demand.wait(count: 3)
        await coreA.waitUntilParserIdle()
        XCTAssertEqual(coreA.state.checkpoint.eligibility, .enabled)
        let beforeLogoutDisk = await store.load(sessionID: idA)
        XCTAssertNil(beforeLogoutDisk, "Quiet 2s timer has not fired yet")

        // At t = 1s: Account A logs out via removeAll(accountID: "acct-a").
        await advanceAndSettle(scheduler: scheduler, session: coreA, by: .seconds(1))
        await store.removeAll(accountID: "acct-a")

        // Advance well past both 2s quiet and 30s continuous deadlines.
        clock.advance(by: 5)
        await advanceAndSettle(scheduler: scheduler, session: coreA, by: .seconds(35))
        let afterTimerDisk = await store.load(sessionID: idA)
        XCTAssertNil(afterTimerDisk, "B2: armed periodic timer must NOT resurrect checkpoint after removeAll(accountID:)")
        XCTAssertEqual(coreA.state.checkpoint.eligibility, .disabled, "B2: logout must disable old Core eligibility")

        // Explicit saveCheckpoint() on logged-out Core A must NOT resurrect.
        await coreA.saveCheckpoint()
        let afterExplicitDisk = await store.load(sessionID: idA)
        XCTAssertNil(afterExplicitDisk, "B2: explicit saveCheckpoint() after logout must NOT resurrect")

        // Re-attaching as owner on logged-out Core A must NOT regain eligibility or save.
        await fake.inject(.attached(makeTestAttachedInfo(sessionID: "s2", ptySessionID: "pty-a", resumed: true, replayFrom: 15, replayUntil: 15, accessScope: .owner)))
        await demand.wait(count: 4)
        await fake.inject(.output(makeOutputSegment("AFTER_REATTACH\r\n", at: 15, shellGeneration: 1)))
        await demand.wait(count: 5)
        await coreA.waitUntilParserIdle()
        XCTAssertEqual(coreA.state.checkpoint.eligibility, .disabled, "B2: re-attach after logout must NOT re-enable old Core")
        await advanceAndSettle(scheduler: scheduler, session: coreA, by: .seconds(5))
        let afterReattachDisk = await store.load(sessionID: idA)
        XCTAssertNil(afterReattachDisk, "B2: re-attach + timer after logout must NOT resurrect")

        // Detach final save on logged-out Core A must NOT resurrect.
        await coreA.detach()
        let afterDetachDisk = await store.load(sessionID: idA)
        XCTAssertNil(afterDetachDisk, "B2: final detach save after logout must NOT resurrect")

        // Account B's checkpoint remains completely intact.
        let stillB = await store.load(sessionID: idB)
        XCTAssertEqual(stillB, cpB, "B2: Account B checkpoint must remain untouched")
    }

    // MARK: - B3: Unified Serialization of Deinit / Downgrade / PTY Switch with Final Rename

    func testB3DeinitDuringInFlightPeriodicSavePreventsCommit() async throws {
        let dir = makeTempDir()
        let commitPaused = TestAsyncGate()
        let commitRelease = TestAsyncGate()
        let commitFinished = TestAsyncGate()
        let store = TerminalCheckpointStore(
            directory: dir,
            renameFile: { src, dst in
                let rc = Darwin.rename(src, dst)
                commitFinished.signal()
                return rc
            },
            beforeCommit: { _, _ in
                commitPaused.signal()
                await commitRelease.wait()
            }
        )
        let scheduler = ManualTerminalSessionScheduler()
        let sessionID = UUID()
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        weak var weakCore: TerminalSessionCore?

        do {
            let core = makeCore(
                id: sessionID, transport: fake, store: store,
                context: makeTestCheckpointContext(accountID: "acct-deinit", hostNodeID: "node-a"),
                scheduler: scheduler
            )
            weakCore = core
            core.start()
            await demand.wait(count: 1)
            await fake.inject(.attached(makeTestAttachedInfo(ptySessionID: "pty-deinit", accessScope: .owner)))
            await demand.wait(count: 2)
            await fake.inject(.output(makeOutputSegment("PERIODIC_BODY", at: 0, shellGeneration: 1)))
            await demand.wait(count: 3)
            await core.waitUntilParserIdle()

            // Fire 2s quiet timer so periodic commit enters background `beforeCommit`.
            await scheduler.advance(by: .seconds(2))
            await commitPaused.wait()
        }

        // Core has now deallocated while periodic save is paused in beforeCommit!
        XCTAssertNil(weakCore, "Core must deallocate before commit resumes")
        commitRelease.signal()

        // Verify via a subsequent save or coordinator barrier that background commit settled,
        // and confirm NO checkpoint was written for the deallocated Core.
        let probeID = UUID()
        try await store.save(try makeValidCheckpoint(id: probeID, accountID: "acct-probe", hostNodeID: "node-a"))
        // Also give detached utility task a deterministic barrier by checking file after a quick actor hop.
        await Task.yield()
        // Wait until staging files are gone (commit task finished cleaning up or renaming).
        let deadline = ContinuousClock.now + .seconds(5)
        while ContinuousClock.now < deadline {
            let names: [String]
            do { names = try FileManager.default.contentsOfDirectory(atPath: dir.path) } catch { names = [] }
            let hasStaging = names.contains(where: TerminalCheckpointStore.isOwnedStagingFilename)
            if !hasStaging { break }
            await Task.yield()
        }
        let resurrected = await store.load(sessionID: sessionID)
        XCTAssertNil(resurrected, "B3: deinit must invalidate in-flight periodic save before final rename")
    }

    func testB3DowngradeAndPTYReplacementSerializeWithFinalizeCommitCriticalSection() async throws {
        let dir = makeTempDir()
        let renameEntered = TestAsyncGate()
        let renameRelease = DispatchSemaphore(value: 0)
        let sessionID = UUID()
        let targetName = "\(sessionID.uuidString).checkpoint"

        let store = TerminalCheckpointStore(
            directory: dir,
            renameFile: { src, dst in
                if dst.hasSuffix(targetName) {
                    renameEntered.signal()
                    _ = renameRelease.wait(timeout: .now() + .seconds(10))
                }
                return Darwin.rename(src, dst)
            }
        )
        let demand = DemandLatch()
        let fake = FakeTerminalPTYTransport(onDemand: { demand.signal() })
        let core = makeCore(
            id: sessionID, transport: fake, store: store,
            context: makeTestCheckpointContext(accountID: "acct-ser", hostNodeID: "node-a")
        )
        core.start()
        await demand.wait(count: 1)
        await fake.inject(.attached(makeTestAttachedInfo(sessionID: "s1", ptySessionID: "pty-old", accessScope: .owner)))
        await demand.wait(count: 2)
        await fake.inject(.output(makeOutputSegment("OLD_DATA", at: 0, shellGeneration: 1)))
        await demand.wait(count: 3)
        await core.waitUntilParserIdle()

        // The physical replacement precedes the protected marker. A downgrade at
        // this point must invalidate the save and force rollback before publication.
        let saveTask = Task { await core.saveCheckpoint() }
        await renameEntered.wait()
        await fake.inject(.attached(makeTestAttachedInfo(sessionID: "s2", ptySessionID: "pty-old",
            resumed: true, replayFrom: 8, replayUntil: 8, accessScope: .guest)))
        await demand.wait(count: 4)
        await core.waitUntilParserIdle()
        XCTAssertEqual(core.state.checkpoint.eligibility, .disabled)
        renameRelease.signal()
        await saveTask.value
        let invalidated = await store.load(sessionID: sessionID)
        XCTAssertNil(invalidated, "B3: downgrade before commit marker must roll back replacement")

        // Now verify downgrade -> re-acquire owner during beforeCommit invalidates the older save on disk.
        let dir2 = makeTempDir()
        let paused2 = TestAsyncGate()
        let release2 = TestAsyncGate()
        let store2 = TerminalCheckpointStore(
            directory: dir2,
            beforeCommit: { _, _ in
                paused2.signal()
                await release2.wait()
            }
        )
        let id2 = UUID()
        let demand2 = DemandLatch()
        let fake2 = FakeTerminalPTYTransport(onDemand: { demand2.signal() })
        let core2 = makeCore(
            id: id2, transport: fake2, store: store2,
            context: makeTestCheckpointContext(accountID: "acct-ser2", hostNodeID: "node-a")
        )
        core2.start()
        await demand2.wait(count: 1)
        await fake2.inject(.attached(makeTestAttachedInfo(sessionID: "a1", ptySessionID: "pty-1", accessScope: .owner)))
        await demand2.wait(count: 2)
        await fake2.inject(.output(makeOutputSegment("STALE", at: 0, shellGeneration: 1)))
        await demand2.wait(count: 3)
        await core2.waitUntilParserIdle()

        let save2 = Task { await core2.saveCheckpoint() }
        await paused2.wait()
        await fake2.inject(.attached(makeTestAttachedInfo(sessionID: "a2", ptySessionID: "pty-1", resumed: true, replayFrom: 5, replayUntil: 5, accessScope: .guest)))
        await demand2.wait(count: 4)
        await fake2.inject(.attached(makeTestAttachedInfo(sessionID: "a3", ptySessionID: "pty-1", resumed: true, replayFrom: 5, replayUntil: 5, accessScope: .owner)))
        await demand2.wait(count: 5)
        await core2.waitUntilParserIdle()
        release2.signal()
        await save2.value
        let disk2 = await store2.load(sessionID: id2)
        XCTAssertNil(disk2, "B3: owner -> guest -> owner must keep old-epoch save invalidated on disk")
        await core.detach()
        await core2.detach()
    }

    // MARK: - B8: Eviction Failure & Interrupted Commit Startup Convergence

    func testB8EvictionFailureDoesNotReportCommittedAndRecreatedStoreConvergesOverCapacity() async throws {
        let dir = makeTempDir()
        let payload = Data(repeating: 0x5A, count: 512)
        let cpA = try makeValidCheckpoint(ptySessionID: "pty-a", stateOverride: payload)
        let cpB = try makeValidCheckpoint(ptySessionID: "pty-b", stateOverride: payload)
        let cpC = try makeValidCheckpoint(ptySessionID: "pty-c", stateOverride: payload)
        let itemSize = try cpA.header().count + cpA.state.count
        let twoFileCap = itemSize * 2 + 16

        let baseStore = TerminalCheckpointStore(directory: dir, capacity: twoFileCap)
        try await baseStore.save(cpA)
        try await baseStore.save(cpB)
        let urlA = dir.appendingPathComponent(cpA.sessionID.uuidString).appendingPathExtension("checkpoint")
        let urlB = dir.appendingPathComponent(cpB.sessionID.uuidString).appendingPathExtension("checkpoint")
        let bytesA = try Data(contentsOf: urlA)
        let bytesB = try Data(contentsOf: urlB)

        // 1. Writing C plans to evict A, but removeFile(A) fails with EACCES.
        //    Save MUST throw (NOT report committed), and disk MUST NOT remain over capacity with 3 files!
        let failEvictStore = TerminalCheckpointStore(
            directory: dir,
            capacity: twoFileCap,
            removeFile: { url in
                if url.lastPathComponent == urlA.lastPathComponent {
                    throw POSIXError(.EACCES)
                }
                try FileManager.default.removeItem(at: url)
            }
        )
        do {
            try await failEvictStore.save(cpC)
            XCTFail("B8: eviction EACCES must NOT report commit success")
        } catch let err as POSIXError {
            XCTAssertEqual(err.code, .EACCES)
        }
        let idsAfterFailedNew = Set(await baseStore.all().map(\.sessionID))
        XCTAssertEqual(idsAfterFailedNew, [cpA.sessionID, cpB.sessionID], "B8: failed eviction must not leave 3 over-capacity files on disk")
        XCTAssertEqual(try Data(contentsOf: urlA), bytesA)
        XCTAssertEqual(try Data(contentsOf: urlB), bytesB)

        // 2. Replacing B with larger B2 plans to evict A, removeFile(A) fails with EACCES:
        //    Original B bytes MUST be preserved intact!
        let cpBGrown = try makeValidCheckpoint(
            id: cpB.sessionID, ptySessionID: "pty-b", streamOffset: 999,
            stateOverride: Data(repeating: 0x6B, count: 600)
        )
        do {
            try await failEvictStore.save(cpBGrown)
            XCTFail("B8: replacement eviction EACCES must NOT report commit success")
        } catch let err as POSIXError {
            XCTAssertEqual(err.code, .EACCES)
        }
        XCTAssertEqual(try Data(contentsOf: urlB), bytesB, "B8: failed eviction during replacement must preserve original target bytes")
        XCTAssertEqual(try Data(contentsOf: urlA), bytesA)

        // 3. Simulated mid-commit SIGKILL leaving {A, B, C} over capacity on disk -> recreated Store must converge!
        let crashDir = makeTempDir()
        weak var weakSeed: TerminalCheckpointStore?
        do {
            let seedStore = TerminalCheckpointStore(directory: crashDir, capacity: twoFileCap * 4)
            weakSeed = seedStore
            try await seedStore.save(cpA)
            try await seedStore.save(cpB)
            try await seedStore.save(cpC)
        }
        XCTAssertNil(weakSeed, "Seed store must deallocate to simulate restart")

        let recoveredStore = TerminalCheckpointStore(directory: crashDir, capacity: twoFileCap)
        let convergedIDs = Set(await recoveredStore.all().map(\.sessionID))
        XCTAssertEqual(convergedIDs, [cpB.sessionID, cpC.sessionID], "B8: recreated Store must converge over-capacity directory by evicting oldest write A")
    }
}
#endif
