import Darwin
import Foundation
import os
import XCTest
@testable import SSHMonCore

/// Deterministic regression suite for P2-02b-1b-ii Closure 1 Group C:
/// P1-2 (multi-victim eviction rollback, concurrent reader isolation, orphan `.evict-bak` cleanup),
/// P1-3 (concurrent first-store initialization must complete initial scan before commit).
final class TerminalCheckpointClosureGroupCTests: XCTestCase {
    private static let baseDate = Date(timeIntervalSince1970: 1_700_400_000)

    private struct TwoVictimFixture: Sendable {
        let cpA, cpB, cpC, cpD: TerminalCheckpoint
        let capacity: Int
    }

    private struct EvictTrace: Sendable {
        var removedA = false
        var failedB = false
    }

    private func makeDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-c1-gc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock {
            do { try FileManager.default.removeItem(at: root) } catch {
                if !TerminalCheckpointStore.isNotFoundError(error) {
                    XCTFail("Failed to remove temp directory: \(error)")
                }
            }
        }
        return root.appendingPathComponent("terminal-checkpoints", isDirectory: true)
    }

    private static func makeCheckpoint(
        id: UUID = UUID(), ptySessionID: String = "pty-01", streamOffset: UInt64 = 1024,
        state: Data, title: String = "t-01"
    ) -> TerminalCheckpoint {
        TerminalCheckpoint(
            sessionID: id, ptySessionID: ptySessionID, streamOffset: streamOffset,
            shellGeneration: 1, accountID: "acct-gc", hostNodeID: "node-gc",
            cols: 80, rows: 24, state: state, title: title,
            workingDirectory: "/tmp", savedAt: baseDate
        )
    }

    private static func serializedSize(of checkpoint: TerminalCheckpoint) throws -> Int {
        try checkpoint.header().count + checkpoint.state.count
    }

    private static func checkpointURL(_ id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("checkpoint")
    }

    private static func listAllNames(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil, options: []
        ).map(\.lastPathComponent)
    }

    private static func checkpointFiles(in directory: URL) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]
        ).filter { $0.pathExtension == "checkpoint" }
    }

    private static func totalFileBytes(_ urls: [URL]) throws -> Int {
        var total = 0
        for url in urls {
            let values = try url.resourceValues(forKeys: [.fileSizeKey])
            guard let size = values.fileSize else { throw CocoaError(.fileReadUnknown) }
            total += size
        }
        return total
    }

    private func makeTwoVictimFixture() throws -> TwoVictimFixture {
        let cpA = Self.makeCheckpoint(ptySessionID: "pty-01", state: Data(repeating: 0x11, count: 512), title: "t-01")
        let cpB = Self.makeCheckpoint(ptySessionID: "pty-02", state: Data(repeating: 0x22, count: 512), title: "t-02")
        let cpC = Self.makeCheckpoint(ptySessionID: "pty-03", state: Data(repeating: 0x33, count: 512), title: "t-03")
        let cpD = Self.makeCheckpoint(ptySessionID: "pty-04", state: Data(repeating: 0x44, count: 1200), title: "t-04")
        let sizeA = try Self.serializedSize(of: cpA), sizeB = try Self.serializedSize(of: cpB)
        let sizeC = try Self.serializedSize(of: cpC), sizeD = try Self.serializedSize(of: cpD)
        let capacity = sizeA + sizeB + sizeC + 16
        XCTAssertLessThanOrEqual(sizeC + sizeD, capacity)
        XCTAssertGreaterThan(sizeB + sizeC + sizeD, capacity)
        return TwoVictimFixture(cpA: cpA, cpB: cpB, cpC: cpC, cpD: cpD, capacity: capacity)
    }

    private func seedCheckpoints(
        _ checkpoints: [TerminalCheckpoint], in directory: URL, capacity: Int
    ) async throws -> TerminalCheckpointStore? {
        weak var weakRef: TerminalCheckpointStore?
        do {
            let store = TerminalCheckpointStore(directory: directory, capacity: capacity)
            weakRef = store
            for checkpoint in checkpoints { try await store.save(checkpoint) }
        }
        return weakRef
    }

    private static func waitForGate(_ gate: TestAsyncGate, timeoutMilliseconds: Int) async -> Bool {
        await withCheckedContinuation { continuation in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let timer = DispatchSource.makeTimerSource(queue: .global())
            let finish: @Sendable (Bool) -> Void = { value in
                let shouldResume = resumed.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true; return true
                }
                if shouldResume {
                    timer.cancel()
                    continuation.resume(returning: value)
                }
            }
            timer.schedule(deadline: .now() + .milliseconds(timeoutMilliseconds), leeway: .milliseconds(5))
            timer.setEventHandler { finish(false) }
            timer.resume()
            Task.detached { await gate.wait(); finish(true) }
        }
    }

    // MARK: - P1-2: Multi-Victim Eviction Rollback, Reader Isolation, Orphan Backups

    func testP12SecondVictimEvictionFailurePreservesFirstVictimAndAllExistingFiles() async throws {
        let dir = try makeDirectory()
        let fixture = try makeTwoVictimFixture()
        let baseStore = TerminalCheckpointStore(directory: dir, capacity: fixture.capacity)
        try await baseStore.save(fixture.cpA)
        try await baseStore.save(fixture.cpB)
        try await baseStore.save(fixture.cpC)

        let urlA = Self.checkpointURL(fixture.cpA.sessionID, in: dir)
        let urlB = Self.checkpointURL(fixture.cpB.sessionID, in: dir)
        let urlC = Self.checkpointURL(fixture.cpC.sessionID, in: dir)
        let urlD = Self.checkpointURL(fixture.cpD.sessionID, in: dir)
        let bytesA = try Data(contentsOf: urlA)
        let bytesB = try Data(contentsOf: urlB)
        let bytesC = try Data(contentsOf: urlC)

        let nameA = urlA.lastPathComponent
        let nameB = urlB.lastPathComponent
        let evictTrace = OSAllocatedUnfairLock(initialState: EvictTrace())
        let failSecondVictimStore = TerminalCheckpointStore(
            directory: dir,
            capacity: fixture.capacity,
            removeFile: { url in
                if url.lastPathComponent == nameB {
                    evictTrace.withLock { $0.failedB = true }
                    throw POSIXError(.EACCES)
                }
                if url.lastPathComponent == nameA {
                    evictTrace.withLock { $0.removedA = true }
                }
                try FileManager.default.removeItem(at: url)
            }
        )

        do {
            try await failSecondVictimStore.save(fixture.cpD)
            XCTFail("P1-2: second victim EACCES must fail save(D)")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .EACCES)
        }

        let trace = evictTrace.withLock { $0 }
        XCTAssertTrue(trace.removedA, "Test setup must allow deleting first victim A")
        XCTAssertTrue(trace.failedB, "Test setup must fail on second victim B")

        XCTAssertTrue(FileManager.default.fileExists(atPath: urlA.path), "P1-2: first victim A must be restored intact")
        XCTAssertTrue(FileManager.default.fileExists(atPath: urlB.path), "P1-2: second victim B must remain intact")
        XCTAssertTrue(FileManager.default.fileExists(atPath: urlC.path), "P1-2: unaffected checkpoint C must remain intact")
        XCTAssertFalse(FileManager.default.fileExists(atPath: urlD.path), "P1-2: failed checkpoint D must not exist on disk")

        if FileManager.default.fileExists(atPath: urlA.path) { XCTAssertEqual(try Data(contentsOf: urlA), bytesA) }
        if FileManager.default.fileExists(atPath: urlB.path) { XCTAssertEqual(try Data(contentsOf: urlB), bytesB) }
        if FileManager.default.fileExists(atPath: urlC.path) { XCTAssertEqual(try Data(contentsOf: urlC), bytesC) }
        XCTAssertEqual(Set(try Self.listAllNames(in: dir)), [nameA, nameB, urlC.lastPathComponent])
        let listed = await baseStore.all()
        XCTAssertEqual(Set(listed.map(\.sessionID)), [fixture.cpA.sessionID, fixture.cpB.sessionID, fixture.cpC.sessionID])
    }

    func testP12ConcurrentReaderCannotObserveUncommittedCheckpointBeforeEvictionRollback() async throws {
        let dir = try makeDirectory()
        let fixture = try makeTwoVictimFixture()
        let baseStore = TerminalCheckpointStore(directory: dir, capacity: fixture.capacity)
        try await baseStore.save(fixture.cpA)
        try await baseStore.save(fixture.cpB)
        try await baseStore.save(fixture.cpC)

        let readerStore = TerminalCheckpointStore(directory: dir, capacity: fixture.capacity)
        let nameB = Self.checkpointURL(fixture.cpB.sessionID, in: dir).lastPathComponent
        let enteredEvictB = TestAsyncGate()
        let releaseEvictB = DispatchSemaphore(value: 0)

        let failSecondVictimStore = TerminalCheckpointStore(
            directory: dir,
            capacity: fixture.capacity,
            removeFile: { url in
                if url.lastPathComponent == nameB {
                    enteredEvictB.signal()
                    _ = releaseEvictB.wait(timeout: .now() + .seconds(10))
                    throw POSIXError(.EACCES)
                }
                try FileManager.default.removeItem(at: url)
            }
        )

        let saveTask = Task.detached { try await failSecondVictimStore.save(fixture.cpD) }
        let readerTask = Task.detached { () async -> (TerminalCheckpoint?, [TerminalCheckpoint]) in
            await enteredEvictB.wait()
            let readersDone = TestAsyncGate()
            let loadTask = Task.detached { await readerStore.load(sessionID: fixture.cpD.sessionID) }
            let allTask = Task.detached { await readerStore.all() }
            let gatherTask = Task.detached { () async -> (TerminalCheckpoint?, [TerminalCheckpoint]) in
                let loaded = await loadTask.value
                let listed = await allTask.value
                readersDone.signal()
                return (loaded, listed)
            }
            _ = await Self.waitForGate(readersDone, timeoutMilliseconds: 500)
            releaseEvictB.signal()
            return await gatherTask.value
        }

        let (readerLoad, readerAll) = await readerTask.value
        do {
            try await saveTask.value
            XCTFail("P1-2: second victim EACCES must fail save(D)")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .EACCES)
        }

        let readerAllIDs = Set(readerAll.map(\.sessionID))
        XCTAssertNil(readerLoad, "P1-2: concurrent load(D) must not observe uncommitted checkpoint D")
        XCTAssertFalse(readerAllIDs.contains(fixture.cpD.sessionID), "P1-2: concurrent all() must not observe uncommitted checkpoint D")
    }

    func testP12InterruptedMidCommitOrphanBackupsAndOverCapacityConvergeOnRestart() async throws {
        let crashDir = try makeDirectory()
        let payload = Data(repeating: 0x5A, count: 512)
        let cpA = Self.makeCheckpoint(ptySessionID: "pty-01", state: payload, title: "t-01")
        let cpB = Self.makeCheckpoint(ptySessionID: "pty-02", state: payload, title: "t-02")
        let cpC = Self.makeCheckpoint(ptySessionID: "pty-03", state: payload, title: "t-03")
        let cpD = Self.makeCheckpoint(ptySessionID: "pty-04", state: payload, title: "t-04")
        let itemSize = try Self.serializedSize(of: cpA)
        XCTAssertEqual(itemSize, try Self.serializedSize(of: cpB))
        XCTAssertEqual(itemSize, try Self.serializedSize(of: cpC))
        XCTAssertEqual(itemSize, try Self.serializedSize(of: cpD))
        let twoFileCap = itemSize * 2 + 16

        let weakSeed = try await seedCheckpoints([cpA, cpB, cpC, cpD], in: crashDir, capacity: itemSize * 8)
        XCTAssertNil(weakSeed, "Seed store must deallocate so coordinator is recreated on restart")

        let commitBakURL = crashDir.appendingPathComponent(".commit-bak.\(UUID().uuidString).tmp")
        let evictBakURL = crashDir.appendingPathComponent(".evict-bak.\(UUID().uuidString).tmp")
        try Data([0xCA, 0xFE]).write(to: commitBakURL)
        try Data([0xBE, 0xEF]).write(to: evictBakURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: commitBakURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: evictBakURL.path))

        let recoveredStore = TerminalCheckpointStore(directory: crashDir, capacity: twoFileCap)
        let remaining = await recoveredStore.all()
        XCTAssertEqual(Set(remaining.map(\.sessionID)), [cpC.sessionID, cpD.sessionID])
        XCTAssertFalse(FileManager.default.fileExists(atPath: Self.checkpointURL(cpA.sessionID, in: crashDir).path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: Self.checkpointURL(cpB.sessionID, in: crashDir).path))
        XCTAssertEqual(try Data(contentsOf: commitBakURL), Data([0xCA, 0xFE]))
        XCTAssertEqual(try Data(contentsOf: evictBakURL), Data([0xBE, 0xEF]))
        XCTAssertEqual(Set(try Self.listAllNames(in: crashDir)), [
            commitBakURL.lastPathComponent, evictBakURL.lastPathComponent,
            Self.checkpointURL(cpC.sessionID, in: crashDir).lastPathComponent,
            Self.checkpointURL(cpD.sessionID, in: crashDir).lastPathComponent,
        ])
    }

    // MARK: - P1-3: Concurrent First Store Initialization

    func testP13ConcurrentFirstStoreInitCannotCommitBeforeInitialScanCompletes() async throws {
        let dir = try makeDirectory()
        let seeded: [TerminalCheckpoint] = (1...40).map { index in
            let tag = index < 10 ? "0\(index)" : "\(index)"
            return Self.makeCheckpoint(
                ptySessionID: "pty-\(tag)", streamOffset: UInt64(1000 + index),
                state: Data(repeating: UInt8(index), count: 512), title: "t-\(tag)"
            )
        }
        let cp41 = Self.makeCheckpoint(
            ptySessionID: "pty-41", streamOffset: 1041,
            state: Data(repeating: 41, count: 512), title: "t-41"
        )

        let itemSize = try Self.serializedSize(of: seeded[0])
        for checkpoint in seeded { XCTAssertEqual(try Self.serializedSize(of: checkpoint), itemSize) }
        XCTAssertEqual(try Self.serializedSize(of: cp41), itemSize)
        let cap = 40 * itemSize + 32

        let weakSeed = try await seedCheckpoints(seeded, in: dir, capacity: cap)
        XCTAssertNil(weakSeed, "Seed store must deallocate so coordinator deallocates before concurrent init")
        XCTAssertEqual(try Self.checkpointFiles(in: dir).count, 40)

        #if DEBUG
        let creatorPausedBeforeScan = TestAsyncGate()
        let releaseCreatorScan = DispatchSemaphore(value: 0)
        defer { releaseCreatorScan.signal() }
        TerminalCheckpointCoordinator.setBeforeInitialScanHookForTesting {
            creatorPausedBeforeScan.signal()
            _ = releaseCreatorScan.wait(timeout: .now() + .seconds(10))
        }
        defer { TerminalCheckpointCoordinator.setBeforeInitialScanHookForTesting(nil) }

        let task1 = Task.detached { () async -> [TerminalCheckpoint] in
            let store1 = TerminalCheckpointStore(directory: dir, capacity: cap)
            return await store1.all()
        }
        await creatorPausedBeforeScan.wait()

        // While creator is paused after inserting coordinator into registry and BEFORE initial scan runs,
        // a second Store on the same directory MUST NOT commit against an empty catalog!
        let task2 = Task.detached { () async throws -> (Int, Int) in
            let store2 = TerminalCheckpointStore(directory: dir, capacity: cap)
            try await store2.save(cp41)
            let immediateFiles = try Self.checkpointFiles(in: dir)
            return (immediateFiles.count, try Self.totalFileBytes(immediateFiles))
        }

        let (countAfterSave, bytesAfterSave) = try await task2.value
        TerminalCheckpointCoordinator.setBeforeInitialScanHookForTesting(nil)
        releaseCreatorScan.signal()
        let listed = await task1.value
        #else
        let task1Ready = TestAsyncGate()
        let task2Ready = TestAsyncGate()
        let startGate = TestAsyncGate()
        let task1 = Task.detached { () async -> [TerminalCheckpoint] in
            await startGate.wait(onParked: { task1Ready.signal() })
            let store1 = TerminalCheckpointStore(directory: dir, capacity: cap)
            return await store1.all()
        }
        let task2 = Task.detached { () async throws -> (Int, Int) in
            await startGate.wait(onParked: { task2Ready.signal() })
            let store2 = TerminalCheckpointStore(directory: dir, capacity: cap)
            try await store2.save(cp41)
            let immediateFiles = try Self.checkpointFiles(in: dir)
            return (immediateFiles.count, try Self.totalFileBytes(immediateFiles))
        }
        await task1Ready.wait()
        await task2Ready.wait()
        startGate.signal()
        let listed = await task1.value
        let (countAfterSave, bytesAfterSave) = try await task2.value
        #endif
        XCTAssertFalse(listed.isEmpty)
        XCTAssertEqual(countAfterSave, 40, "P1-3: save during concurrent first init must never exceed 40 files")
        XCTAssertLessThanOrEqual(bytesAfterSave, cap, "P1-3: bytes immediately after save must remain <= capacity")

        let finalFiles = try Self.checkpointFiles(in: dir)
        let finalBytes = try Self.totalFileBytes(finalFiles)
        XCTAssertEqual(finalFiles.count, 40, "P1-3: total files on disk must be strictly 40, never 41")
        XCTAssertLessThanOrEqual(finalBytes, cap, "P1-3: total valid bytes on disk must be <= capacity")

        let verifyStore = TerminalCheckpointStore(directory: dir, capacity: cap)
        let loaded41 = await verifyStore.load(sessionID: cp41.sessionID)
        XCTAssertEqual(loaded41, cp41)
    }
}
