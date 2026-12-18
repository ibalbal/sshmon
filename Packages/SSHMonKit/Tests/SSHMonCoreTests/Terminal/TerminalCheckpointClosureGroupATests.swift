#if DEBUG
import Darwin
import Foundation
import SwiftTerm
import XCTest
@testable import SSHMonCore

/// Deterministic regression suite for P2-02b-1b-ii Closure 1 Group A:
/// P01 (pre-start explicit PTY mismatch forget & expired core after remove/recreate),
/// P02 (in-flight public `store.save(_:)` invalidation on same-owner forget),
/// P11 (unreadable checkpoint ownership check fails removal cleanly and succeeds on retry).
@MainActor
final class TerminalCheckpointClosureGroupATests: XCTestCase {
    private static let t0 = Date(timeIntervalSince1970: 1_700_400_000)

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-c1-ga-\(UUID().uuidString)", isDirectory: true)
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
        id: UUID = UUID(), ptySessionID: String? = "pty-A", streamOffset: UInt64 = 42,
        shellGeneration: UInt64? = 1, accountID: String = "acct-a", hostNodeID: String = "node-a",
        payload: String = "SECRET_A", savedAt: Date = t0
    ) throws -> TerminalCheckpoint {
        let guardState = TerminalStateGuard(options: TerminalOptions(cols: 80, rows: 24, scrollback: 2_000))
        _ = guardState.feed(Array(payload.utf8)[...])
        _ = guardState.drainEvents()
        let state = try guardState.serializeState()
        return TerminalCheckpoint(
            sessionID: id, ptySessionID: ptySessionID, streamOffset: streamOffset,
            shellGeneration: ptySessionID == nil ? nil : shellGeneration,
            accountID: accountID, hostNodeID: hostNodeID, cols: 80, rows: 24,
            state: state, title: "T-\(accountID)", workingDirectory: "/\(accountID)", savedAt: savedAt
        )
    }

    private func makeCore(
        id: UUID, transport: FakeTerminalPTYTransport = FakeTerminalPTYTransport(),
        store: TerminalCheckpointStore, context: TestCheckpointSpec?,
        restoring: TerminalCheckpoint? = nil, opening: AirTTYTerminalOpenIntent = .new,
        scheduler: ManualTerminalSessionScheduler = .init(), clock: ManualCheckpointDateClock = .init(t0)
    ) -> TerminalSessionCore {
        TerminalSessionCore(
            id: id, transport: transport, appearance: makeIsolatedAppearance(),
            checkpoints: store, checkpointing: context?.signedIn(to: store), hostingResolver: TestHostingResolver(.localDaemon),
            restoring: restoring, opening: opening, initialSize: .init(cols: 80, rows: 24),
            scheduler: scheduler, dateProvider: clock.provider, framePublishInterval: .zero
        )
    }

    // MARK: - P01: Pre-Start Wrong Explicit PTY Forget

    func testP01PreStartWrongExplicitPTYForgetDoesNotDeleteDiskCheckpoint() async throws {
        let dir = makeTempDir()
        let store = TerminalCheckpointStore(directory: dir)
        let sessionID = UUID()
        let cpA = try makeValidCheckpoint(
            id: sessionID, ptySessionID: "pty-A",
            accountID: "acct-a", hostNodeID: "node-a", payload: "ACCT_A_PTY_A"
        )
        try await store.save(cpA)

        let ticketA = store.issueSaveTicket(sessionID: sessionID, accountID: "acct-a", eligibilityEpoch: 1)
        let ownerBinding = try store.fixtureBinding(cpA)
        let boundTicketA = try XCTUnwrap(
            store.authority.issueSave(ownerBinding)
        )

        let core = makeCore(
            id: sessionID, store: store,
            context: makeTestCheckpointContext(accountID: "acct-a", hostNodeID: "node-a"),
            restoring: cpA,
            opening: .restore(AirTTYPTYResume(ptySessionID: "pty-B", resumeOffset: 0))
        )

        // Intentionally do NOT call core.start() before forgetting.
        let outcome = await core.forget(terminating: false)
        XCTAssertEqual(outcome, .removalFailed(hostExitConfirmed: false))

        let onDisk = await store.load(sessionID: sessionID)
        XCTAssertEqual(onDisk, cpA, "P01: pre-start forget with mismatched explicit PTY must NOT delete disk checkpoint")
        XCTAssertTrue(store.isTicketValid(ticketA), "P01: pre-start forget must NOT invalidate pre-issued ticket for Account A")
        XCTAssertTrue(store.isTicketValid(boundTicketA), "P01: pre-start forget must NOT invalidate bound ticket for Account A")

        // Also verify pre-start forget with restoring: nil and mismatched explicit PTY keeps disk checkpoint intact.
        let coreWithoutRestoring = makeCore(
            id: sessionID, store: store,
            context: makeTestCheckpointContext(accountID: "acct-a", hostNodeID: "node-a"),
            restoring: nil,
            opening: .restore(AirTTYPTYResume(ptySessionID: "pty-B", resumeOffset: 0))
        )
        let outcomeNoRestore = await coreWithoutRestoring.forget(terminating: false)
        XCTAssertEqual(outcomeNoRestore, .forgotten)
        let onDiskAfterNoRestore = await store.load(sessionID: sessionID)
        XCTAssertEqual(onDiskAfterNoRestore, cpA, "P01: pre-start forget (restoring: nil) with mismatched explicit PTY must NOT delete disk checkpoint")
        XCTAssertTrue(store.isTicketValid(ticketA), "P01: pre-start forget (restoring: nil) must NOT invalidate pre-issued ticket for Account A")
        XCTAssertTrue(store.isTicketValid(boundTicketA), "P01: pre-start forget (restoring: nil) must NOT invalidate bound ticket for Account A")
    }

    // MARK: - P01: Expired Core After Remove & Recreate

    func testP01ExpiredCoreAfterRemoveAndRecreateDoesNotDeleteNewCheckpoint() async throws {
        let dir = makeTempDir()
        let store = TerminalCheckpointStore(directory: dir)
        let sessionID = UUID()
        let contextA = makeTestCheckpointContext(accountID: "acct-a", hostNodeID: "node-a")

        let staleCore = makeCore(id: sessionID, store: store, context: contextA)

        await store.remove(sessionID: sessionID)

        let cpNew = try makeValidCheckpoint(
            id: sessionID, ptySessionID: "pty-new", streamOffset: 999,
            accountID: "acct-a", hostNodeID: "node-a", payload: "RECREATED_A_999"
        )
        try await store.save(cpNew)

        let freshTicket = store.issueSaveTicket(sessionID: sessionID, accountID: "acct-a", eligibilityEpoch: 1)
        let freshAccess = try store.fixtureAccess("acct-a", "node-a")
        let freshRestoreToken = try await store.load(sessionID: sessionID, using: freshAccess)

        let outcome = await staleCore.forget(terminating: false)
        XCTAssertEqual(outcome, .removalFailed(hostExitConfirmed: false))

        let onDisk = await store.load(sessionID: sessionID)
        XCTAssertEqual(onDisk, cpNew, "P01: expired core created before remove(sessionID:) must NOT delete recreated checkpoint")
        XCTAssertTrue(store.isTicketValid(freshTicket), "P01: expired core forget must NOT invalidate recreated save ticket")
        XCTAssertTrue(freshRestoreToken?.checkpoint == cpNew, "P01: expired core forget must NOT invalidate recreated restore token")
    }

    // MARK: - P02: In-Flight Public store.save(_:) vs Same-Owner Forget

    func testP02PublicStoreSavePausedBeforeCommitCannotResurrectAfterForget() async throws {
        let dir = makeTempDir()
        let idA = UUID()
        let idOther = UUID()
        let pausedA = TestAsyncGate()
        let releaseA = TestAsyncGate()
        let pausedOther = TestAsyncGate()
        let releaseOther = TestAsyncGate()
        defer {
            releaseA.signal()
            releaseOther.signal()
        }

        let store = TerminalCheckpointStore(
            directory: dir,
            beforeCommit: { checkpoint, _ in
                if checkpoint.sessionID == idA {
                    await releaseA.wait { pausedA.signal() }
                } else if checkpoint.sessionID == idOther {
                    await releaseOther.wait { pausedOther.signal() }
                }
            }
        )

        let cpA = try makeValidCheckpoint(
            id: idA, ptySessionID: "pty-A",
            accountID: "acct-a", hostNodeID: "node-a", payload: "INFLIGHT_PUBLIC_A"
        )
        let cpOther = try makeValidCheckpoint(
            id: idOther, ptySessionID: "pty-B",
            accountID: "acct-b", hostNodeID: "node-b", payload: "INFLIGHT_PUBLIC_B"
        )

        let saveTaskA = Task { try await store.save(cpA) }
        let saveTaskOther = Task { try await store.save(cpOther) }

        await pausedA.wait()
        await pausedOther.wait()

        let ownerCoreA = makeCore(
            id: idA, store: store,
            context: makeTestCheckpointContext(accountID: "acct-a", hostNodeID: "node-a"),
            opening: .restore(.init(ptySessionID: "pty-A", resumeOffset: 0))
        )
        let forgetOutcome = await ownerCoreA.forget(terminating: false)
        XCTAssertEqual(forgetOutcome, .forgotten)

        releaseA.signal()
        releaseOther.signal()

        do {
            try await saveTaskA.value
            XCTFail("P02: in-flight public store.save(cpA) must throw staleWrite after same-owner forget")
        } catch let error as TerminalCheckpointStoreError {
            XCTAssertEqual(error, .staleWrite)
        }

        try await saveTaskOther.value

        let loadedA = await store.load(sessionID: idA)
        XCTAssertNil(loadedA, "P02: forgotten session must NOT be resurrected by paused public store.save(_:)")

        let loadedOther = await store.load(sessionID: idOther)
        XCTAssertEqual(loadedOther, cpOther, "P02: in-flight public store.save(cpOther) in same directory must NOT be invalidated")
    }

    // MARK: - P11: Unreadable Checkpoint Ownership Verification & Retry

    func testP11UnreadableCheckpointOwnershipReturnsRemovalFailedAndSucceedsOnRetry() async throws {
        let dir = makeTempDir()
        let sessionID = UUID()
        let cpA = try makeValidCheckpoint(
            id: sessionID, ptySessionID: "pty-A",
            accountID: "acct-a", hostNodeID: "node-a", payload: "UNREADABLE_OWNERSHIP_A"
        )

        weak var weakSeed: TerminalCheckpointStore?
        do {
            let seedStore = TerminalCheckpointStore(directory: dir)
            weakSeed = seedStore
            try await seedStore.save(cpA)
        }
        XCTAssertNil(weakSeed, "Seed store must deallocate so coordinator restarts with empty catalog")

        let fileURL = dir
            .appendingPathComponent(sessionID.uuidString)
            .appendingPathExtension(TerminalCheckpointCoordinator.fileExtension)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))

        XCTAssertEqual(Darwin.chmod(fileURL.path, 0o000), 0, "Failed to strip permissions on checkpoint file")
        defer { _ = Darwin.chmod(fileURL.path, 0o600) }

        // Initial scan cannot read the 0o000 checkpoint, so coordinator catalog has no entry for sessionID.
        let store = TerminalCheckpointStore(directory: dir)
        let ownerCore = makeCore(
            id: sessionID, store: store,
            context: makeTestCheckpointContext(accountID: "acct-a", hostNodeID: "node-a"),
            opening: .restore(.init(ptySessionID: "pty-A", resumeOffset: 0))
        )

        let first = await ownerCore.forget(terminating: false)
        XCTAssertEqual(
            first, .removalFailed(hostExitConfirmed: false),
            "P11: unreadable checkpoint during ownership check must fail removal instead of reporting forgotten"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: fileURL.path),
            "P11: unreadable checkpoint file must remain on disk until ownership is verified"
        )

        XCTAssertEqual(Darwin.chmod(fileURL.path, 0o600), 0, "Failed to restore permissions on checkpoint file")
        let second = await ownerCore.forget(terminating: false)
        XCTAssertEqual(
            second, .forgotten,
            "P11: retrying forget(terminating: false) once readable must delete the checkpoint and report forgotten"
        )
        let afterRetry = await store.load(sessionID: sessionID)
        XCTAssertNil(afterRetry, "P11: checkpoint must be gone after successful retry")
        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path), "P11: file must be removed after retry")
    }
}
#endif
