import Darwin
import Foundation
import XCTest
@testable import SSHMonCore

final class TerminalCheckpointStoreTests: XCTestCase {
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
        shellGeneration: UInt64? = 3,
        accountID: String = "acct-main",
        hostNodeID: String = "node-mac-1",
        cols: Int = 120,
        rows: Int = 42,
        state: Data = Data([0, 255, 27, 0, 0, 128]),
        title: String = "终端 · 🐚",
        workingDirectory: String? = "/tmp/a b",
        savedAt: Date = Date(timeIntervalSinceReferenceDate: 123_456.125)
    ) -> TerminalCheckpoint {
        TerminalCheckpoint(
            sessionID: id, ptySessionID: ptySessionID, streamOffset: streamOffset,
            shellGeneration: shellGeneration, accountID: accountID, hostNodeID: hostNodeID,
            cols: cols, rows: rows, state: state, title: title,
            workingDirectory: workingDirectory, savedAt: savedAt
        )
    }

    private func singleFile(in directory: URL) throws -> URL {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        return try XCTUnwrap(files.first)
    }

    private func checkpointURL(_ id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("checkpoint")
    }

    private func serializedSize(of checkpoint: TerminalCheckpoint) throws -> Int {
        try checkpoint.header().count + checkpoint.state.count
    }

    private func assertSaveFails(
        _ store: TerminalCheckpointStore,
        checkpoint: TerminalCheckpoint,
        expected: TerminalCheckpointStoreError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        do {
            try await store.save(checkpoint)
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let error as TerminalCheckpointStoreError {
            XCTAssertEqual(error, expected, file: file, line: line)
        }
    }

    private func forgeCurrentBytes(
        sessionID: UUID, ptySessionID: String?, streamOffset: UInt64 = 0,
        shellGeneration: UInt64?, accountID: String, hostNodeID: String,
        cols: Int = 80, rows: Int = 24, state: Data, reportedStateBytes: Int? = nil
    ) throws -> Data {
        struct RawMetadata: Codable {
            let sessionID: UUID
            let ptySessionID: String?
            let streamOffset: UInt64
            let shellGeneration: UInt64?
            let accountID: String
            let hostNodeID: String
            let cols: Int
            let rows: Int
            let title: String
            let workingDirectory: String?
            let savedAt: Date
            let stateBytes: Int
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let metadata = try encoder.encode(RawMetadata(
            sessionID: sessionID, ptySessionID: ptySessionID, streamOffset: streamOffset,
            shellGeneration: shellGeneration, accountID: accountID, hostNodeID: hostNodeID,
            cols: cols, rows: rows, title: "t", workingDirectory: nil,
            savedAt: Date(timeIntervalSinceReferenceDate: 100),
            stateBytes: reportedStateBytes ?? state.count
        ))
        var bytes = Data("AirTTYCP".utf8)
        withUnsafeBytes(of: TerminalCheckpoint.formatVersion.bigEndian) { bytes.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(metadata.count).bigEndian) { bytes.append(contentsOf: $0) }
        bytes.append(metadata)
        bytes.append(state)
        return bytes
    }

    func testCheckpointV3RoundTripPreservesIdentityAndUInt64Offset() async throws {
        let directory = try makeDirectory()
        let store = TerminalCheckpointStore(directory: directory)
        let sessionID = UUID()
        let highBitOffset = UInt64(Int64.max) + 1
        let snapshots = [
            makeCheckpoint(
                id: sessionID, ptySessionID: "pty-max", streamOffset: .max, shellGeneration: .max,
                accountID: "https://example.invalid::user-42", hostNodeID: "node-alpha",
                state: Data([0x00, 0xFF, 0x1B, 0x7F, 0x80, 0x01])
            ),
            makeCheckpoint(
                id: sessionID, ptySessionID: "pty-nil-gen", streamOffset: highBitOffset, shellGeneration: nil,
                accountID: "acct-2", hostNodeID: "node-beta", state: Data([0xAA, 0xBB, 0xCC])
            ),
            makeCheckpoint(
                id: sessionID, ptySessionID: nil, streamOffset: 0, shellGeneration: nil,
                accountID: "acct-3", hostNodeID: "node-gamma", state: Data([0x42]),
                title: "", workingDirectory: nil
            ),
        ]

        for snapshot in snapshots {
            try await store.save(snapshot)
            let reloaded = await TerminalCheckpointStore(directory: directory).load(sessionID: sessionID)
            XCTAssertEqual(reloaded, snapshot)
            let url = try singleFile(in: directory)
            let raw = try Data(contentsOf: url)
            XCTAssertEqual(raw.prefix(10), Data("AirTTYCP".utf8) + Data([0, 3]))
            XCTAssertNil(reloaded?.controlLease)
            XCTAssertEqual(raw.suffix(snapshot.state.count), snapshot.state)
            // Each vector has a different owner. Release the slot before the next one.
            await store.remove(sessionID: sessionID)
        }
    }

    func testV1AndUnknownVersionsAreDiscarded() async throws {
        let directory = try makeDirectory()
        let snapshot = makeCheckpoint()
        let store = TerminalCheckpointStore(directory: directory)
        try await store.save(snapshot)
        let file = try singleFile(in: directory)
        let validBytes = try Data(contentsOf: file)

        var v1Bytes = validBytes
        v1Bytes[9] = 1
        try v1Bytes.write(to: file)
        let loadedV1 = await store.load(sessionID: snapshot.sessionID)
        XCTAssertNil(loadedV1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        var v2Bytes = validBytes
        v2Bytes[9] = 2
        try v2Bytes.write(to: file)
        let loadedV2 = await store.load(sessionID: snapshot.sessionID)
        XCTAssertNil(loadedV2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        var unknownBytes = validBytes
        unknownBytes[9] = 4
        try unknownBytes.write(to: file)
        let allAfterUnknown = await store.all()
        XCTAssertTrue(allAfterUnknown.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))

        var v0Bytes = validBytes
        v0Bytes[9] = 0
        try v0Bytes.write(to: file)
        let loadedV0 = await store.load(sessionID: snapshot.sessionID)
        XCTAssertNil(loadedV0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testCorruptEnvelopeCannotSupplyRestoreIdentity() async throws {
        let directory = try makeDirectory()
        let snapshot = makeCheckpoint()
        let store = TerminalCheckpointStore(directory: directory)
        try await store.save(snapshot)
        let file = try singleFile(in: directory)
        let bytes = try Data(contentsOf: file)

        var invalidMagic = bytes
        invalidMagic[0] = 0
        var invalidLength = bytes
        invalidLength[10] = 0xFF
        var zeroLength = bytes
        zeroLength[10] = 0; zeroLength[11] = 0; zeroLength[12] = 0; zeroLength[13] = 0
        var corruptPlist = bytes
        corruptPlist[14] ^= 0xFF; corruptPlist[15] ^= 0xFF

        let structuralCorruptions: [Data] = [
            invalidMagic, bytes.prefix(8), bytes.prefix(12), invalidLength,
            zeroLength, corruptPlist, bytes.dropLast(), bytes + Data([1]),
        ]
        for invalid in structuralCorruptions {
            try invalid.write(to: file)
            XCTAssertThrowsError(try TerminalCheckpoint.decode(invalid, sessionID: snapshot.sessionID))
            let loaded = await store.load(sessionID: snapshot.sessionID)
            XCTAssertNil(loaded)
        }

        let forgedInvalidFrames: [Data] = [
            try forgeCurrentBytes(sessionID: UUID(), ptySessionID: "p", shellGeneration: 1, accountID: "a", hostNodeID: "h", state: Data([1])),
            try forgeCurrentBytes(sessionID: snapshot.sessionID, ptySessionID: "p", shellGeneration: 1, accountID: "a", hostNodeID: "h", state: Data()),
            try forgeCurrentBytes(sessionID: snapshot.sessionID, ptySessionID: "p", shellGeneration: 1, accountID: "a", hostNodeID: "h", state: Data([1, 2]), reportedStateBytes: 1),
            try forgeCurrentBytes(sessionID: snapshot.sessionID, ptySessionID: "p", shellGeneration: 1, accountID: "a", hostNodeID: "h", cols: 0, rows: 24, state: Data([1])),
            try forgeCurrentBytes(sessionID: snapshot.sessionID, ptySessionID: "p", shellGeneration: 1, accountID: "   ", hostNodeID: "h", state: Data([1])),
            try forgeCurrentBytes(sessionID: snapshot.sessionID, ptySessionID: "p", shellGeneration: 1, accountID: "a", hostNodeID: "\n\t", state: Data([1])),
            try forgeCurrentBytes(sessionID: snapshot.sessionID, ptySessionID: "", shellGeneration: nil, accountID: "a", hostNodeID: "h", state: Data([1])),
            try forgeCurrentBytes(sessionID: snapshot.sessionID, ptySessionID: nil, shellGeneration: 7, accountID: "a", hostNodeID: "h", state: Data([1])),
        ]
        for forged in forgedInvalidFrames {
            try forged.write(to: file)
            XCTAssertThrowsError(try TerminalCheckpoint.decode(forged, sessionID: snapshot.sessionID))
            let loaded = await store.load(sessionID: snapshot.sessionID)
            XCTAssertNil(loaded)
        }

        let invalidEncodeCases = [
            makeCheckpoint(state: Data()),
            makeCheckpoint(cols: 0, rows: 24),
            makeCheckpoint(cols: 80, rows: 0),
            makeCheckpoint(accountID: "   "),
            makeCheckpoint(hostNodeID: "\t\n"),
            makeCheckpoint(ptySessionID: "", shellGeneration: nil),
            makeCheckpoint(ptySessionID: nil, shellGeneration: 2),
        ]
        for bad in invalidEncodeCases {
            try await assertSaveFails(store, checkpoint: bad, expected: .invalidCheckpoint)
        }
    }

    func testListAndIdempotentRemovalIgnoreUnrelatedFiles() async throws {
        let directory = try makeDirectory()
        let store = TerminalCheckpointStore(directory: directory)
        let empty = await store.all()
        XCTAssertTrue(empty.isEmpty)

        let first = makeCheckpoint()
        let second = makeCheckpoint(ptySessionID: nil, streamOffset: 0, shellGeneration: nil)
        try await store.save(first)
        let file = try singleFile(in: directory)
        let wrongID = checkpointURL(UUID(), in: directory)
        try FileManager.default.copyItem(at: file, to: wrongID)
        try Data([9]).write(to: directory.appendingPathComponent("other.tmp"))
        try FileManager.default.createDirectory(at: checkpointURL(UUID(), in: directory), withIntermediateDirectories: true)
        try await store.save(second)

        let listed = await store.all()
        XCTAssertEqual(Set(listed.map(\.sessionID)), [first.sessionID, second.sessionID])
        XCTAssertEqual(listed.count, 2)

        await store.remove(sessionID: first.sessionID)
        await store.remove(sessionID: first.sessionID)
        let removed = await store.load(sessionID: first.sessionID)
        XCTAssertNil(removed)
        let remaining = await store.all()
        XCTAssertEqual(remaining, [second])
        XCTAssertTrue(FileManager.default.fileExists(atPath: wrongID.path))
    }

    func testCapacityEvictsOldestWriteNotOldestRead() async throws {
        let payload = Data(repeating: 0x5A, count: 512)
        let a = makeCheckpoint(ptySessionID: "pty-a", state: payload, title: "a")
        let b = makeCheckpoint(ptySessionID: "pty-b", state: payload, title: "b")
        let c = makeCheckpoint(ptySessionID: "pty-c", state: payload, title: "c")
        let itemSize = try serializedSize(of: a)
        XCTAssertEqual(itemSize, try serializedSize(of: b))
        XCTAssertEqual(itemSize, try serializedSize(of: c))
        let capacity = itemSize * 2 + 16

        // 1. Live Store: load/all/setDisplayed(true->false) must NOT refresh write order.
        let liveDir = try makeDirectory()
        let liveStore = TerminalCheckpointStore(directory: liveDir, capacity: capacity)
        try await liveStore.save(a)
        try await liveStore.save(b)
        _ = await liveStore.load(sessionID: a.sessionID)
        _ = await liveStore.all()
        await liveStore.setDisplayed(a.sessionID, true)
        await liveStore.setDisplayed(a.sessionID, false)
        try await liveStore.save(c)
        let liveIDs = Set(await liveStore.all().map(\.sessionID))
        XCTAssertEqual(liveIDs, [b.sessionID, c.sessionID])

        // 2. Recreated Store (previous store deallocated -> fresh coordinator scans disk mtimes).
        let recreatedDir = try makeDirectory()
        let weakSeedStore = try await seedTwoAndReadFirst(a: a, b: b, directory: recreatedDir, capacity: capacity)
        XCTAssertNil(weakSeedStore, "Seed store must deallocate so recreated store builds a fresh coordinator")
        let freshStore = TerminalCheckpointStore(directory: recreatedDir, capacity: capacity)
        try await freshStore.save(c)
        let freshIDs = Set(await freshStore.all().map(\.sessionID))
        XCTAssertEqual(freshIDs, [b.sessionID, c.sessionID])

        // 3. Rewriting B refreshes B's write order so saving D evicts C (now oldest).
        let bUpdated = makeCheckpoint(id: b.sessionID, ptySessionID: "pty-b", streamOffset: 2048, state: payload, title: "b")
        try await freshStore.save(bUpdated)
        let d = makeCheckpoint(ptySessionID: "pty-d", state: payload, title: "d")
        try await freshStore.save(d)
        let finalIDs = Set(await freshStore.all().map(\.sessionID))
        XCTAssertEqual(finalIDs, [b.sessionID, d.sessionID])
    }

    private func seedTwoAndReadFirst(
        a: TerminalCheckpoint, b: TerminalCheckpoint, directory: URL, capacity: Int
    ) async throws -> TerminalCheckpointStore? {
        weak var weakRef: TerminalCheckpointStore?
        do {
            let store = TerminalCheckpointStore(directory: directory, capacity: capacity)
            weakRef = store
            try await store.save(a)
            try await store.save(b)
            let loadedA = await store.load(sessionID: a.sessionID)
            XCTAssertEqual(loadedA, a)
            _ = await store.all()
            await store.setDisplayed(a.sessionID, true)
            await store.setDisplayed(a.sessionID, false)
        }
        return weakRef
    }

    func testReplacementChargesOnlyNetGrowth() async throws {
        let directory = try makeDirectory()
        let a = makeCheckpoint(state: Data(repeating: 1, count: 600), title: "short")
        let b = makeCheckpoint(state: Data(repeating: 2, count: 600), title: "peer")
        let aGrown = makeCheckpoint(
            id: a.sessionID, streamOffset: 9999,
            state: Data(repeating: 3, count: 620), title: "longer-title-metadata"
        )
        let sizeA = try serializedSize(of: a)
        let sizeB = try serializedSize(of: b)
        let sizeAGrown = try serializedSize(of: aGrown)
        XCTAssertGreaterThan(sizeAGrown, sizeA)
        let capacity = sizeB + sizeAGrown
        let store = TerminalCheckpointStore(directory: directory, capacity: capacity)
        try await store.save(a)
        try await store.save(b)
        await store.setDisplayed(b.sessionID, true)

        try await store.save(aGrown)
        let loadedA = await store.load(sessionID: a.sessionID)
        let loadedB = await store.load(sessionID: b.sessionID)
        XCTAssertEqual(loadedA, aGrown)
        XCTAssertEqual(loadedB, b)

        let aTooLarge = makeCheckpoint(
            id: a.sessionID, streamOffset: 10000,
            state: Data(repeating: 4, count: 621), title: "longer-title-metadata"
        )
        XCTAssertGreaterThan(try serializedSize(of: aTooLarge) + sizeB, capacity)
        try await assertSaveFails(store, checkpoint: aTooLarge, expected: .capacityExceeded)
        let preservedA = await store.load(sessionID: a.sessionID)
        XCTAssertEqual(preservedA, aGrown)
    }

    func testDisplayedSessionsAreProtectedUntilReleased() async throws {
        let directory = try makeDirectory()
        let payload = Data(repeating: 0x33, count: 512)
        let a = makeCheckpoint(accountID: "acct-1", state: payload, title: "a")
        let b = makeCheckpoint(accountID: "acct-1", state: payload, title: "b")
        let c = makeCheckpoint(accountID: "acct-1", state: payload, title: "c")
        let d = makeCheckpoint(accountID: "acct-2", state: payload, title: "d")
        let capacity = try serializedSize(of: a) * 2 + 16
        let store = TerminalCheckpointStore(directory: directory, capacity: capacity)

        try await store.save(a)
        try await store.save(b)
        await store.setDisplayed(a.sessionID, true)
        try await store.save(c)
        let afterC = Set(await store.all().map(\.sessionID))
        XCTAssertEqual(afterC, [a.sessionID, c.sessionID])

        await store.setDisplayed(a.sessionID, false)
        try await store.save(d)
        let afterD = Set(await store.all().map(\.sessionID))
        XCTAssertEqual(afterD, [c.sessionID, d.sessionID])

        await store.setDisplayed(c.sessionID, true)
        await store.setDisplayed(d.sessionID, true)
        await store.remove(sessionID: c.sessionID)
        let loadedC = await store.load(sessionID: c.sessionID)
        XCTAssertNil(loadedC)
        await store.removeAll(accountID: "acct-2")
        let loadedD = await store.load(sessionID: d.sessionID)
        XCTAssertNil(loadedD)
    }

    func testProtectedCapacityFailurePreservesPreviousBytes() async throws {
        let directory = try makeDirectory()
        let payload = Data(repeating: 0x44, count: 512)
        let a = makeCheckpoint(state: payload, title: "a")
        let b = makeCheckpoint(state: payload, title: "b")
        let c = makeCheckpoint(state: payload, title: "c")
        let capacity = try serializedSize(of: a) * 2 + 8
        let store = TerminalCheckpointStore(directory: directory, capacity: capacity)

        try await store.save(a)
        try await store.save(b)
        await store.setDisplayed(a.sessionID, true)
        await store.setDisplayed(b.sessionID, true)

        let bytesA = try Data(contentsOf: checkpointURL(a.sessionID, in: directory))
        let bytesB = try Data(contentsOf: checkpointURL(b.sessionID, in: directory))

        try await assertSaveFails(store, checkpoint: c, expected: .capacityExceeded)
        try await assertSaveFails(
            store,
            checkpoint: makeCheckpoint(state: Data(repeating: 0x77, count: capacity + 1)),
            expected: .capacityExceeded
        )
        let zeroCapStore = TerminalCheckpointStore(directory: directory, capacity: 0)
        try await assertSaveFails(zeroCapStore, checkpoint: makeCheckpoint(state: Data([1])), expected: .capacityExceeded)

        XCTAssertEqual(try Data(contentsOf: checkpointURL(a.sessionID, in: directory)), bytesA)
        XCTAssertEqual(try Data(contentsOf: checkpointURL(b.sessionID, in: directory)), bytesB)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil, options: [])
        XCTAssertEqual(files.count, 2)
    }

    func testImpossibleEvictionPlanDoesNotDeleteCandidates() async throws {
        let directory = try makeDirectory()
        let smallCandidate = makeCheckpoint(state: Data(repeating: 1, count: 200), title: "cand")
        let protectedLarge = makeCheckpoint(state: Data(repeating: 2, count: 2000), title: "prot")
        let incoming = makeCheckpoint(state: Data(repeating: 3, count: 1500), title: "new")
        let sizeCand = try serializedSize(of: smallCandidate)
        let sizeProt = try serializedSize(of: protectedLarge)
        let sizeNew = try serializedSize(of: incoming)
        let capacity = sizeCand + sizeProt + 64
        XCTAssertLessThanOrEqual(sizeNew, capacity)
        XCTAssertGreaterThan(sizeProt + sizeNew, capacity)

        let store = TerminalCheckpointStore(directory: directory, capacity: capacity)
        try await store.save(smallCandidate)
        try await store.save(protectedLarge)
        await store.setDisplayed(protectedLarge.sessionID, true)
        let origCandBytes = try Data(contentsOf: checkpointURL(smallCandidate.sessionID, in: directory))

        try await assertSaveFails(store, checkpoint: incoming, expected: .capacityExceeded)

        XCTAssertEqual(try Data(contentsOf: checkpointURL(smallCandidate.sessionID, in: directory)), origCandBytes)
        let loadedCand = await store.load(sessionID: smallCandidate.sessionID)
        let loadedProt = await store.load(sessionID: protectedLarge.sessionID)
        let loadedNew = await store.load(sessionID: incoming.sessionID)
        XCTAssertEqual(loadedCand, smallCandidate)
        XCTAssertEqual(loadedProt, protectedLarge)
        XCTAssertNil(loadedNew)
    }

    func testCheckpointFileProtectionAndBackupExclusion() async throws {
        let directory = try makeDirectory()
        let store = TerminalCheckpointStore(directory: directory)
        try await store.save(makeCheckpoint())

        let dirAttrs = try FileManager.default.attributesOfItem(atPath: directory.path)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
        XCTAssertEqual(try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)

        let file = try singleFile(in: directory)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: file.path)
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try file.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
        #if os(iOS)
        XCTAssertEqual(fileAttrs[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        #endif
    }
}
