import XCTest
@testable import SSHMonCore

@MainActor
final class TerminalCheckpointStoreTests: XCTestCase {
    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent("terminal-checkpoints")
    }

    private func checkpoint(id: UUID = UUID(), managed: Bool = true) -> TerminalCheckpoint {
        TerminalCheckpoint(
            sessionID: id, ptySessionID: managed ? "netd-1" : nil, streamOffset: managed ? .max : 0,
            cols: 120, rows: 42, state: managed ? Data([0, 255, 27, 0, 0, 128]) : Data(),
            title: "终端 · 🐚", workingDirectory: managed ? "/tmp/a b" : nil,
            savedAt: Date(timeIntervalSinceReferenceDate: 123_456.125)
        )
    }

    private func singleFile(in directory: URL) throws -> URL {
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.count, 1)
        return try XCTUnwrap(files.first)
    }

    func testOpaqueStateRoundTripAndAtomicReplacementRetainBackupExclusion() async throws {
        let directory = try makeDirectory()
        let store = TerminalCheckpointStore(directory: directory)
        let first = checkpoint()
        let replacement = checkpoint(id: first.sessionID, managed: false)
        for snapshot in [first, replacement] {
            try await store.save(snapshot)
            let reloaded = await TerminalCheckpointStore(directory: directory).load(sessionID: snapshot.sessionID)
            XCTAssertEqual(reloaded, snapshot)
            let url = try singleFile(in: directory)
            let bytes = try Data(contentsOf: url)
            XCTAssertEqual(bytes.prefix(10), Data("AirTTYCP".utf8) + Data([0, 1]))
            XCTAssertEqual(bytes.suffix(snapshot.state.count), snapshot.state)
            XCTAssertEqual(try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup, true)
            #if os(iOS)
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual(attrs[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
            #endif
        }
    }

    func testPartialWritePreservesOldBytesAndCleansUpStagingFile() async throws {
        let directory = try makeDirectory()
        let first = checkpoint(managed: false)
        let store = TerminalCheckpointStore(directory: directory)
        try await store.save(first)
        let file = try singleFile(in: directory)
        let original = try Data(contentsOf: file)
        let interrupted = TerminalCheckpointStore(directory: directory) { handle, data in
            try handle.write(contentsOf: data.prefix(2))
            throw CocoaError(.fileWriteOutOfSpace)
        }
        do {
            try await interrupted.save(checkpoint(id: first.sessionID))
            XCTFail("Expected a write error")
        } catch CocoaError.fileWriteOutOfSpace {}
        XCTAssertEqual(try Data(contentsOf: singleFile(in: directory)), original)
        let loaded = await store.load(sessionID: first.sessionID)
        XCTAssertEqual(loaded, first)
    }

    func testIncompatibleVersionIsDiscardedAndCorruptFramesDoNotLoad() async throws {
        let directory = try makeDirectory()
        let snapshot = checkpoint()
        let store = TerminalCheckpointStore(directory: directory)
        try await store.save(snapshot)
        let file = try singleFile(in: directory)
        let bytes = try Data(contentsOf: file)
        var invalidMagic = bytes
        invalidMagic[0] = 0
        var invalidSize = bytes
        invalidSize[10] = 0xFF
        for invalid in [invalidMagic, invalidSize, bytes.prefix(8), bytes.dropLast(), bytes + Data([1])] {
            try invalid.write(to: file)
            let loaded = await store.load(sessionID: snapshot.sessionID)
            XCTAssertNil(loaded)
        }
        var newer = bytes
        newer[9] = 2
        try newer.write(to: file)
        let loaded = await store.load(sessionID: snapshot.sessionID)
        XCTAssertNil(loaded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testListAndIdempotentRemovalIgnoreUnrelatedFiles() async throws {
        let directory = try makeDirectory()
        let store = TerminalCheckpointStore(directory: directory)
        let empty = await store.all()
        XCTAssertTrue(empty.isEmpty)
        let first = checkpoint()
        let second = checkpoint(managed: false)
        try await store.save(first)
        let file = try singleFile(in: directory)
        let wrongID = directory.appendingPathComponent("\(UUID()).checkpoint")
        try FileManager.default.copyItem(at: file, to: wrongID)
        try Data().write(to: directory.appendingPathComponent("other.tmp"))
        try await store.save(second)
        let all = await store.all()
        XCTAssertEqual(Set(all.map(\.sessionID)), [first.sessionID, second.sessionID])
        XCTAssertEqual(all.count, 2)
        await store.remove(sessionID: first.sessionID)
        await store.remove(sessionID: first.sessionID)
        let removed = await store.load(sessionID: first.sessionID)
        XCTAssertNil(removed)
        let remaining = await store.all()
        XCTAssertEqual(remaining, [second])
        XCTAssertTrue(FileManager.default.fileExists(atPath: wrongID.path))
    }
}
