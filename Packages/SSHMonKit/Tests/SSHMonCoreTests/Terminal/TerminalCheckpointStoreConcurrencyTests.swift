import Darwin
import Foundation
import XCTest
@testable import SSHMonCore

private final class DeterministicSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        lock.lock()
        guard !signaled else {
            lock.unlock()
            return
        }
        signaled = true
        let pending = waiters
        waiters.removeAll()
        lock.unlock()
        for waiter in pending { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if signaled {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }
}

final class TerminalCheckpointStoreConcurrencyTests: XCTestCase {
    private func makeDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            do {
                try FileManager.default.removeItem(at: root)
            } catch {
                if !TerminalCheckpointStore.isNotFoundError(error) {
                    XCTFail("Failed to remove temp directory: \(error)")
                }
            }
        }
        return root.appendingPathComponent("terminal-checkpoints")
    }

    private func makeCheckpoint(
        id: UUID = UUID(),
        ptySessionID: String? = "netd-1",
        streamOffset: UInt64 = 1024,
        shellGeneration: UInt64? = 1,
        accountID: String = "acct-a",
        hostNodeID: String = "node-1",
        state: Data = Data([1, 2, 3, 4, 5, 6]),
        title: String = "shell",
        savedAt: Date = Date(timeIntervalSinceReferenceDate: 200_000)
    ) -> TerminalCheckpoint {
        TerminalCheckpoint(
            sessionID: id,
            ptySessionID: ptySessionID,
            streamOffset: streamOffset,
            shellGeneration: shellGeneration,
            accountID: accountID,
            hostNodeID: hostNodeID,
            cols: 80,
            rows: 24,
            state: state,
            title: title,
            workingDirectory: "/tmp",
            savedAt: savedAt
        )
    }

    private func checkpointURL(_ id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("checkpoint")
    }

    private func listAllNames(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: []
        ).map(\.lastPathComponent)
    }

    func testInitializationRemovesOnlyOwnedStagingFiles() async throws {
        let directory = try makeDirectory()
        let entered = DeterministicSignal()
        let release = DeterministicSignal()
        let activeCheckpoint = makeCheckpoint()

        let store1 = TerminalCheckpointStore(
            directory: directory,
            beforeCommit: { _, _ in
                entered.signal()
                await release.wait()
            }
        )

        let saveTask = Task { try await store1.save(activeCheckpoint) }
        await entered.wait()

        // While store1's active staging file is in flight, drop orphan + unrelated files + subdir.
        let orphanName = ".\(UUID().uuidString).tmp"
        let subdirName = ".\(UUID().uuidString).tmp"
        let orphanURL = directory.appendingPathComponent(orphanName)
        let otherTmpURL = directory.appendingPathComponent("other.tmp")
        let hiddenTmpURL = directory.appendingPathComponent(".hidden.tmp")
        let dsStoreURL = directory.appendingPathComponent(".DS_Store")
        let subdirURL = directory.appendingPathComponent(subdirName)

        try Data([9, 9]).write(to: orphanURL)
        try Data([1]).write(to: otherTmpURL)
        try Data([2]).write(to: hiddenTmpURL)
        try Data([3]).write(to: dsStoreURL)
        try FileManager.default.createDirectory(at: subdirURL, withIntermediateDirectories: true)

        // Initializing store2 must remove ONLY orphanName, preserving active staging and unrelated items.
        let store2 = TerminalCheckpointStore(directory: directory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: otherTmpURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: hiddenTmpURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dsStoreURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: subdirURL.path))

        let ownedRegularAfterInit = try listAllNames(in: directory).filter { name in
            TerminalCheckpointStore.isOwnedStagingFilename(name)
                && TerminalCheckpointStore.isRegularFile(atPath: directory.appendingPathComponent(name).path)
        }
        XCTAssertEqual(ownedRegularAfterInit.count, 1, "Active staging file must survive sibling Store init")

        release.signal()
        try await saveTask.value

        let loaded = await store2.load(sessionID: activeCheckpoint.sessionID)
        XCTAssertEqual(loaded, activeCheckpoint)
        let ownedRegularAfterCommit = try listAllNames(in: directory).filter { name in
            TerminalCheckpointStore.isOwnedStagingFilename(name)
                && TerminalCheckpointStore.isRegularFile(atPath: directory.appendingPathComponent(name).path)
        }
        XCTAssertTrue(ownedRegularAfterCommit.isEmpty)
    }

    func testPartialWriteAndRenameFailurePreservePreviousCheckpoint() async throws {
        let directory = try makeDirectory()
        let payload = Data(repeating: 0x22, count: 512)
        let victim = makeCheckpoint(state: payload, title: "v")
        let original = makeCheckpoint(state: payload, title: "o")
        let itemSize = try original.header().count + original.state.count
        let capacity = itemSize * 2 + 16
        let store = TerminalCheckpointStore(directory: directory, capacity: capacity)

        try await store.save(victim)
        try await store.save(original)
        let victimBytes = try Data(contentsOf: checkpointURL(victim.sessionID, in: directory))
        let originalBytes = try Data(contentsOf: checkpointURL(original.sessionID, in: directory))

        // 1. Short write failure leaves original bytes untouched and removes staging file.
        let shortWriteStore = TerminalCheckpointStore(
            directory: directory,
            capacity: capacity,
            writeState: { handle, data in
                try handle.write(contentsOf: data.prefix(2))
                throw CocoaError(.fileWriteOutOfSpace)
            }
        )
        do {
            try await shortWriteStore.save(makeCheckpoint(id: original.sessionID, streamOffset: 999, state: payload))
            XCTFail("Expected write error")
        } catch CocoaError.fileWriteOutOfSpace {}

        XCTAssertEqual(try Data(contentsOf: checkpointURL(original.sessionID, in: directory)), originalBytes)
        XCTAssertEqual(try listAllNames(in: directory).count, 2)

        // 2. Rename failure leaves BOTH target AND planned eviction victims intact and removes staging file.
        let badRenameStore = TerminalCheckpointStore(
            directory: directory,
            capacity: capacity,
            renameFile: { _, _ in
                errno = EIO
                return -1
            }
        )
        let third = makeCheckpoint(state: payload, title: "3")
        do {
            try await badRenameStore.save(third)
            XCTFail("Expected POSIX EIO rename failure")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .EIO)
        }

        XCTAssertEqual(try Data(contentsOf: checkpointURL(victim.sessionID, in: directory)), victimBytes)
        XCTAssertEqual(try Data(contentsOf: checkpointURL(original.sessionID, in: directory)), originalBytes)
        XCTAssertEqual(try listAllNames(in: directory).count, 2)
        let loadedVictim = await store.load(sessionID: victim.sessionID)
        let loadedOriginal = await store.load(sessionID: original.sessionID)
        XCTAssertEqual(loadedVictim, victim)
        XCTAssertEqual(loadedOriginal, original)
    }

    func testOlderSaveCannotOverwriteNewerCommit() async throws {
        let directory = try makeDirectory()
        let sessionID = UUID()
        let older = makeCheckpoint(id: sessionID, streamOffset: 100, state: Data([1, 1, 1]), title: "older")
        let newer = makeCheckpoint(id: sessionID, streamOffset: 200, state: Data([2, 2, 2]), title: "newer")

        let olderStaged = DeterministicSignal()
        let releaseOlder = DeterministicSignal()
        let store = TerminalCheckpointStore(
            directory: directory,
            beforeCommit: { checkpoint, _ in
                if checkpoint.streamOffset == 100 {
                    olderStaged.signal()
                    await releaseOlder.wait()
                }
            }
        )

        let olderTask = Task { try await store.save(older) }
        await olderStaged.wait()

        // Newer save enters after older ticket was issued and commits first.
        try await store.save(newer)
        releaseOlder.signal()

        do {
            try await olderTask.value
            XCTFail("Expected older save to fail as staleWrite")
        } catch let error as TerminalCheckpointStoreError {
            XCTAssertEqual(error, .staleWrite)
        }

        let loaded = await store.load(sessionID: sessionID)
        XCTAssertEqual(loaded, newer)
        XCTAssertEqual(try listAllNames(in: directory).count, 1)
    }

    func testRemoveInvalidatesSaveQueuedBeforeStoreEntry() async throws {
        let directory = try makeDirectory()
        let store = TerminalCheckpointStore(directory: directory)
        let sessionID = UUID()
        let checkpoint = makeCheckpoint(id: sessionID, accountID: "acct-a")

        // Ticket issued BEFORE remove and BEFORE entering commit.
        let queuedTicket = store.issueSaveTicket(sessionID: sessionID, accountID: "acct-a", eligibilityEpoch: 1)
        XCTAssertTrue(store.isTicketValid(queuedTicket))

        await store.remove(sessionID: sessionID)
        XCTAssertFalse(store.isTicketValid(queuedTicket))

        let queuedOutcome = await store.commit(checkpoint, ticket: queuedTicket, isStillEligible: { true })
        XCTAssertEqual(queuedOutcome, .stale)
        let loadedAfterQueued = await store.load(sessionID: sessionID)
        XCTAssertNil(loadedAfterQueued)

        // Mid-flight save paused in beforeCommit is also invalidated by remove.
        let staged = DeterministicSignal()
        let release = DeterministicSignal()
        let gatedStore = TerminalCheckpointStore(
            directory: directory,
            beforeCommit: { _, _ in
                staged.signal()
                await release.wait()
            }
        )
        let inFlightTicket = gatedStore.issueSaveTicket(sessionID: sessionID, accountID: "acct-a", eligibilityEpoch: 2)
        let commitTask = Task {
            await gatedStore.commit(checkpoint, ticket: inFlightTicket, isStillEligible: { true })
        }
        await staged.wait()
        await gatedStore.remove(sessionID: sessionID)
        release.signal()

        let inFlightOutcome = await commitTask.value
        XCTAssertEqual(inFlightOutcome, .stale)
        let loadedAfterInFlight = await gatedStore.load(sessionID: sessionID)
        XCTAssertNil(loadedAfterInFlight)
        XCTAssertTrue(try listAllNames(in: directory).isEmpty)
    }

    func testRemoveAllInvalidatesInFlightWritesForOnlyThatAccount() async throws {
        let directory = try makeDirectory()
        let existingA = makeCheckpoint(accountID: "acct-a", title: "existing-a")
        let existingB = makeCheckpoint(accountID: "acct-b", title: "existing-b")
        let inFlightA = makeCheckpoint(accountID: "acct-a", title: "inflight-a")
        let inFlightB = makeCheckpoint(accountID: "acct-b", title: "inflight-b")

        let baseStore = TerminalCheckpointStore(directory: directory)
        try await baseStore.save(existingA)
        try await baseStore.save(existingB)

        let stagedA = DeterministicSignal()
        let stagedB = DeterministicSignal()
        let releaseAll = DeterministicSignal()
        let gatedStore = TerminalCheckpointStore(
            directory: directory,
            beforeCommit: { checkpoint, _ in
                if checkpoint.sessionID == inFlightA.sessionID { stagedA.signal() }
                if checkpoint.sessionID == inFlightB.sessionID { stagedB.signal() }
                await releaseAll.wait()
            }
        )

        let ticketA = gatedStore.issueSaveTicket(sessionID: inFlightA.sessionID, accountID: "acct-a", eligibilityEpoch: 1)
        let ticketB = gatedStore.issueSaveTicket(sessionID: inFlightB.sessionID, accountID: "acct-b", eligibilityEpoch: 1)
        let taskA = Task { await gatedStore.commit(inFlightA, ticket: ticketA, isStillEligible: { true }) }
        let taskB = Task { await gatedStore.commit(inFlightB, ticket: ticketB, isStillEligible: { true }) }

        await stagedA.wait()
        await stagedB.wait()

        await gatedStore.removeAll(accountID: "acct-a")
        releaseAll.signal()

        let outcomeA = await taskA.value
        let outcomeB = await taskB.value
        XCTAssertEqual(outcomeA, .stale)
        XCTAssertEqual(outcomeB, .committed(savedAt: inFlightB.savedAt))

        let remaining = await gatedStore.all()
        XCTAssertEqual(Set(remaining.map(\.sessionID)), [existingB.sessionID, inFlightB.sessionID])
        XCTAssertEqual(try listAllNames(in: directory).count, 2)
    }

    func testRemoveAllInvalidatesAccountWithoutExistingFiles() async throws {
        let directory = try makeDirectory()
        let store = TerminalCheckpointStore(directory: directory)
        let sessionID = UUID()
        let checkpoint = makeCheckpoint(id: sessionID, accountID: "acct-zero-files")

        let ticket = store.issueSaveTicket(sessionID: sessionID, accountID: "acct-zero-files", eligibilityEpoch: 1)
        let restoreToken = try store.fixtureAccess("acct-zero-files", "node-1")
        XCTAssertTrue(store.isTicketValid(ticket))
        XCTAssertTrue(store.authority.isCurrent(restoreToken))

        await store.removeAll(accountID: "acct-zero-files")
        XCTAssertFalse(store.isTicketValid(ticket))
        XCTAssertFalse(store.authority.isCurrent(restoreToken))

        let staleOutcome = await store.commit(checkpoint, ticket: ticket, isStillEligible: { true })
        XCTAssertEqual(staleOutcome, .stale)
        let loaded = await store.load(sessionID: sessionID)
        XCTAssertNil(loaded)

        // Fresh ticket issued after removeAll succeeds cleanly.
        let freshTicket = store.issueSaveTicket(sessionID: sessionID, accountID: "acct-zero-files", eligibilityEpoch: 2)
        let freshOutcome = await store.commit(checkpoint, ticket: freshTicket, isStillEligible: { true })
        XCTAssertEqual(freshOutcome, .committed(savedAt: checkpoint.savedAt))
    }

    func testRemoveCheckingFailureReturnsFalseOnErrorAndTrueOnSuccessOrMissing() async throws {
        let directory = try makeDirectory()
        let store = TerminalCheckpointStore(directory: directory)

        let missingResult = await store.removeCheckingFailure(sessionID: UUID())
        XCTAssertTrue(missingResult)

        let snapshot = makeCheckpoint()
        try await store.save(snapshot)
        let preTicket = store.issueSaveTicket(
            sessionID: snapshot.sessionID,
            accountID: snapshot.accountID,
            eligibilityEpoch: 1
        )

        let failingStore = TerminalCheckpointStore(
            directory: directory,
            removeFile: { _ in throw CocoaError(.fileWriteNoPermission) }
        )
        let failedResult = await failingStore.removeCheckingFailure(sessionID: snapshot.sessionID)
        XCTAssertFalse(failedResult)
        XCTAssertFalse(store.isTicketValid(preTicket))
        let stillThere = await store.load(sessionID: snapshot.sessionID)
        XCTAssertEqual(stillThere, snapshot)

        let successResult = await store.removeCheckingFailure(sessionID: snapshot.sessionID)
        XCTAssertTrue(successResult)
        let afterRemove = await store.load(sessionID: snapshot.sessionID)
        XCTAssertNil(afterRemove)

        let secondResult = await store.removeCheckingFailure(sessionID: snapshot.sessionID)
        XCTAssertTrue(secondResult)
    }

    func testRemoveIfMatchingDeletesCorruptOriginalAndPreservesNewerReplacement() async throws {
        let directory = try makeDirectory()
        let store = TerminalCheckpointStore(directory: directory)
        let sessionID = UUID()
        let t1 = Date(timeIntervalSinceReferenceDate: 1000)
        let t2 = Date(timeIntervalSinceReferenceDate: 2000)
        let v1 = makeCheckpoint(id: sessionID, accountID: "acct-1", hostNodeID: "node-1", state: Data([1, 2, 3]), savedAt: t1)
        let v2 = makeCheckpoint(id: sessionID, accountID: "acct-1", hostNodeID: "node-1", state: Data([4, 5, 6]), savedAt: t2)

        try await store.save(v1)
        // Mismatching fields must NOT delete.
        try await store.fixtureRemoveIfMatching(sessionID: sessionID, expectedSavedAt: t2, expectedState: v1.state, expectedAccountID: "acct-1", expectedHostNodeID: "node-1")
        try await store.fixtureRemoveIfMatching(sessionID: sessionID, expectedSavedAt: t1, expectedState: v2.state, expectedAccountID: "acct-1", expectedHostNodeID: "node-1")
        try await store.fixtureRemoveIfMatching(sessionID: sessionID, expectedSavedAt: t1, expectedState: v1.state, expectedAccountID: "acct-other", expectedHostNodeID: "node-1")
        try await store.fixtureRemoveIfMatching(sessionID: sessionID, expectedSavedAt: t1, expectedState: v1.state, expectedAccountID: "acct-1", expectedHostNodeID: "node-other")
        let stillV1 = await store.load(sessionID: sessionID)
        XCTAssertEqual(stillV1, v1)

        // Exact match deletes v1.
        try await store.fixtureRemoveIfMatching(sessionID: sessionID, expectedSavedAt: t1, expectedState: v1.state, expectedAccountID: "acct-1", expectedHostNodeID: "node-1")
        let deletedV1 = await store.load(sessionID: sessionID)
        XCTAssertNil(deletedV1)

        // When v1 is concurrently replaced by v2 on disk, removeIfMatching for v1 preserves v2!
        try await store.save(v1)
        try await store.save(v2)
        try await store.fixtureRemoveIfMatching(sessionID: sessionID, expectedSavedAt: t1, expectedState: v1.state, expectedAccountID: "acct-1", expectedHostNodeID: "node-1")
        let preservedV2 = await store.load(sessionID: sessionID)
        XCTAssertEqual(preservedV2, v2)
    }

    func testSharedCoordinatorAcrossDistinctStoreInstancesAndPathAliases() async throws {
        let directory = try makeDirectory()
        let aliasPath = directory.path.hasPrefix("/private/")
            ? String(directory.path.dropFirst("/private".count))
            : "/private" + directory.path
        let aliasURL = URL(fileURLWithPath: aliasPath)

        let payload = Data(repeating: 0x61, count: 512)
        let a = makeCheckpoint(state: payload, title: "a")
        let b = makeCheckpoint(state: payload, title: "b")
        let c = makeCheckpoint(state: payload, title: "c")
        let capacity = try a.header().count + a.state.count

        let store1 = TerminalCheckpointStore(directory: directory, capacity: capacity * 2 + 16)
        let store2 = TerminalCheckpointStore(directory: aliasURL, capacity: capacity * 2 + 16)

        try await store1.save(a)
        try await store1.save(b)
        // Display protection set via store1 protects A when store2 saves C!
        await store1.setDisplayed(a.sessionID, true)
        try await store2.save(c)
        let remaining = Set(await store1.all().map(\.sessionID))
        XCTAssertEqual(remaining, [a.sessionID, c.sessionID])

        // Ticket issued on store1 is invalidated by removeAll on store2!
        let ticket = store1.issueSaveTicket(sessionID: a.sessionID, accountID: a.accountID, eligibilityEpoch: 1)
        await store2.removeAll(accountID: a.accountID)
        XCTAssertFalse(store1.isTicketValid(ticket))
    }
}
