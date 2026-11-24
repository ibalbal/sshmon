import Foundation
import SQLite3
import XCTest
import SSHMonShared
@testable import SSHMonPersistence

final class PersistenceTests: XCTestCase, @unchecked Sendable {
    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("sshmon-store-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testHistoryRoundTripReopenNilAndSourceIdentity() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("history.sqlite"); let host = UUID(); let session = UUID(); let now = Date()
        let sample = BasicHistorySample(hostID: host, sampledAt: now, sessionID: session, cpuPercent: 25,
            networkSourceID: "eth0'); DROP TABLE samples; --\0suffix", receiveBytesPerSecond: 2_048,
            diskSourceID: "259:0:nvme0n1", readBytesPerSecond: 1_024)
        let store = try HistoryStore(url: url)
        try await store.append(sample, now: now)
        try await store.close()
        let reopened = try HistoryStore(url: url)
        let rows = try await reopened.query(hostID: host, since: now.addingTimeInterval(-1), until: now.addingTimeInterval(1), resolution: .raw)
        XCTAssertEqual(rows.count, 1)
        var restored = try XCTUnwrap(rows.first)
        // Date's reference epoch and persisted Unix Double use different ULPs;
        // the capture time contract is millisecond precision, not bit identity.
        XCTAssertEqual(restored.sampledAt.timeIntervalSince1970, sample.sampledAt.timeIntervalSince1970, accuracy: 0.001)
        restored.sampledAt = sample.sampledAt
        XCTAssertEqual(restored, sample); XCTAssertNil(restored.memoryPercent)
        try await reopened.close()
    }

    func testDuplicateSlowFramesDoNotReweightMinuteMean() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(url: dir.appendingPathComponent("db")); let host = UUID()
        let base = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60)
        let a = BasicHistorySample(hostID: host, sampledAt: base.addingTimeInterval(1), cpuPercent: 20)
        let b = BasicHistorySample(hostID: host, sampledAt: base.addingTimeInterval(2), cpuPercent: 40)
        try await store.append(samples: [a, a, a, b], now: base.addingTimeInterval(3))
        let raw = try await store.query(hostID: host, since: base, until: base.addingTimeInterval(59), resolution: .raw)
        let minute = try await store.query(hostID: host, since: base, until: base.addingTimeInterval(59), resolution: .minute)
        XCTAssertEqual(raw.count, 2); XCTAssertEqual(minute.count, 1); XCTAssertEqual(minute[0].cpuPercent, 30)
        XCTAssertNil(minute[0].memoryPercent)
        try await store.close()
    }

    func testMinuteAggregationKeepsSessionAndSourcesSeparate() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(url: dir.appendingPathComponent("db")); let host = UUID()
        let base = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 60) * 60)
        let first = UUID(); let second = UUID()
        let samples = [
            BasicHistorySample(hostID: host, sampledAt: base.addingTimeInterval(1), sessionID: first, cpuPercent: 10, networkSourceID: "eth0"),
            BasicHistorySample(hostID: host, sampledAt: base.addingTimeInterval(2), sessionID: second, cpuPercent: 20, networkSourceID: "eth0"),
            BasicHistorySample(hostID: host, sampledAt: base.addingTimeInterval(3), sessionID: second, cpuPercent: 30, networkSourceID: "eth1")]
        try await store.append(samples: samples, now: base.addingTimeInterval(4))
        let rows = try await store.query(hostID: host, since: base, until: base.addingTimeInterval(59), resolution: .minute)
        XCTAssertEqual(rows.count, 3); XCTAssertEqual(Set(rows.compactMap(\.sessionID)).count, 2)
        XCTAssertEqual(Set(rows.compactMap(\.networkSourceID)), ["eth0", "eth1"])
        try await store.close()
    }

    func testRetentionRemovesRawThenSummaryAndDoesNotBackfillOffline() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(url: dir.appendingPathComponent("db")); let host = UUID()
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let sample = BasicHistorySample(hostID: host, sampledAt: base, cpuPercent: 50)
        try await store.append(sample, now: base)
        let later = base.addingTimeInterval(25 * 3_600)
        try await store.cleanup(now: later)
        try await store.append(sample, now: later)
        let raw = try await store.query(hostID: host, since: base.addingTimeInterval(-60), until: later, resolution: .raw)
        let minute = try await store.query(hostID: host, since: base.addingTimeInterval(-60), until: later, resolution: .minute)
        XCTAssertTrue(raw.isEmpty); XCTAssertEqual(minute.count, 1); XCTAssertEqual(minute[0].cpuPercent, 50)
        try await store.cleanup(now: base.addingTimeInterval(8 * 24 * 3_600))
        let expired = try await store.query(hostID: host, since: base.addingTimeInterval(-60), until: base.addingTimeInterval(9 * 24 * 3_600), resolution: .minute)
        XCTAssertTrue(expired.isEmpty)
        try await store.close()
    }

    func testPerHostRowCapsAndHostIsolation() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let retention = HistoryRetention(rawInterval: 1_000, summaryInterval: 2_000, maximumRawRowsPerHost: 2, maximumSummaryRowsPerHost: 2)
        let store = try HistoryStore(url: dir.appendingPathComponent("db"), retention: retention)
        let host = UUID(); let other = UUID(); let base = Date()
        var samples = (0..<5).map { BasicHistorySample(hostID: host, sampledAt: base.addingTimeInterval(Double($0 * 61)), cpuPercent: Double($0)) }
        samples.append(BasicHistorySample(hostID: other, sampledAt: base, cpuPercent: 90))
        let end = base.addingTimeInterval(300)
        try await store.append(samples: samples, now: end); try await store.cleanup(now: end)
        let raw = try await store.query(hostID: host, since: base.addingTimeInterval(-60), until: end, resolution: .raw)
        let minutes = try await store.query(hostID: host, since: base.addingTimeInterval(-60), until: end, resolution: .minute)
        let others = try await store.query(hostID: other, since: base.addingTimeInterval(-60), until: end, resolution: .raw)
        XCTAssertEqual(raw.count, 2); XCTAssertEqual(raw.map(\.cpuPercent), [3, 4]); XCTAssertEqual(minutes.count, 2)
        XCTAssertEqual(others.count, 1)
        try await store.close()
    }

    func testConcurrentWriterCallsAreSerializedAndCloseIsExplicit() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(url: dir.appendingPathComponent("db")); let host = UUID(); let now = Date()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for n in 0..<30 {
                group.addTask {
                    try await store.append(BasicHistorySample(hostID: host, sampledAt: now.addingTimeInterval(-Double(n)), cpuPercent: Double(n)), now: now)
                }
            }
            try await group.waitForAll()
        }
        let rows = try await store.query(hostID: host, since: now.addingTimeInterval(-60), until: now)
        XCTAssertEqual(rows.count, 30)
        try await store.close(); try await store.close()
        do { try await store.append(BasicHistorySample(hostID: host, sampledAt: now), now: now); XCTFail("Expected closed") }
        catch { XCTAssertEqual(error as? HistoryStoreError, .closed) }
    }

    func testInvalidBatchRollsBackAndQueryRejectsInvalidRange() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(url: dir.appendingPathComponent("db")); let host = UUID(); let now = Date()
        do {
            try await store.append(samples: [BasicHistorySample(hostID: host, sampledAt: now, cpuPercent: 1),
                BasicHistorySample(hostID: host, sampledAt: now.addingTimeInterval(100), cpuPercent: 2)], now: now)
            XCTFail("Expected future sample rejection")
        } catch { XCTAssertEqual(error as? HistoryStoreError, .invalidSample) }
        let rows = try await store.query(hostID: host, since: now.addingTimeInterval(-1), until: now.addingTimeInterval(1))
        XCTAssertTrue(rows.isEmpty)
        do { _ = try await store.query(hostID: host, since: now, until: now.addingTimeInterval(-1)); XCTFail("Expected range rejection") }
        catch { XCTAssertEqual(error as? HistoryStoreError, .invalidQuery) }
        try await store.close()
    }

    func testLimitedQueryKeepsNewestDataInChronologicalOrder() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try HistoryStore(url: dir.appendingPathComponent("db")); let host = UUID(); let now = Date()
        let samples = (0..<10).map { BasicHistorySample(hostID: host, sampledAt: now.addingTimeInterval(Double($0 - 10)), cpuPercent: Double($0)) }
        try await store.append(samples: samples, now: now)
        let rows = try await store.query(hostID: host, since: now.addingTimeInterval(-60), until: now, resolution: .raw, limit: 3)
        XCTAssertEqual(rows.map(\.cpuPercent), [7, 8, 9])
        try await store.close()
    }

    func testBusyWriterTimesOutAndDatabaseRemainsUsable() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("db"); let store = try HistoryStore(url: url)
        var blocker: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &blocker), SQLITE_OK)
        guard let blocker else { return XCTFail("Missing SQLite handle") }
        defer { sqlite3_exec(blocker, "ROLLBACK", nil, nil, nil); sqlite3_close(blocker) }
        XCTAssertEqual(sqlite3_exec(blocker, "BEGIN IMMEDIATE", nil, nil, nil), SQLITE_OK)
        let start = Date(); let sample = BasicHistorySample(hostID: UUID(), sampledAt: start, cpuPercent: 1)
        do { try await store.append(sample, now: start); XCTFail("Expected busy writer") }
        catch { XCTAssertEqual(error as? HistoryStoreError, .database(SQLITE_BUSY)) }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        XCTAssertEqual(sqlite3_exec(blocker, "ROLLBACK", nil, nil, nil), SQLITE_OK)
        try await store.append(sample, now: start)
        let rows = try await store.query(hostID: sample.hostID, since: start.addingTimeInterval(-1), until: start.addingTimeInterval(1))
        XCTAssertEqual(rows.count, 1)
        try await store.close()
    }

    func testFutureDatabaseSchemaIsNotDowngraded() throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("db")
        var connection: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &connection), SQLITE_OK)
        guard let connection else { return XCTFail("Missing SQLite handle") }
        XCTAssertEqual(sqlite3_exec(connection, "PRAGMA user_version=99", nil, nil, nil), SQLITE_OK)
        sqlite3_close(connection)
        XCTAssertThrowsError(try HistoryStore(url: url)) { XCTAssertEqual($0 as? HistoryStoreError, .database(SQLITE_SCHEMA)) }
        var reopened: OpaquePointer?; sqlite3_open(url.path, &reopened)
        defer { sqlite3_close(reopened) }
        var statement: OpaquePointer?; sqlite3_prepare_v2(reopened, "PRAGMA user_version", -1, &statement, nil)
        defer { sqlite3_finalize(statement) }
        XCTAssertEqual(sqlite3_step(statement), SQLITE_ROW)
        XCTAssertEqual(sqlite3_column_int(statement, 0), 99)
    }

    func testAtomicSnapshotsCatalogRemoveAndCorruptEntryIsolation() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AtomicSnapshotStore(directory: dir)
        let first = HostSnapshot(hostID: UUID(), name: "Alpha", status: .connected, sampledAt: Date(), cpuPercent: 20)
        let second = HostSnapshot(hostID: UUID(), name: "Beta", status: .disconnected, sampledAt: nil)
        try await store.write(first); try await store.write(second)
        try Data("invalid json".utf8).write(to: dir.appendingPathComponent(UUID().uuidString.lowercased() + ".json"))
        let loaded = try await store.read(hostID: first.hostID)
        var restored = try XCTUnwrap(loaded)
        XCTAssertEqual(try XCTUnwrap(restored.sampledAt).timeIntervalSince1970, try XCTUnwrap(first.sampledAt).timeIntervalSince1970, accuracy: 0.001)
        restored.sampledAt = first.sampledAt
        XCTAssertEqual(restored, first)
        let catalog = try await store.catalog(); XCTAssertEqual(catalog.map(\.name), ["Alpha", "Beta"])
        try await store.remove(hostID: first.hostID)
        let removed = try await store.read(hostID: first.hostID); XCTAssertNil(removed)
    }

    func testSnapshotStoreRejectsInvalidAndOversizedFiles() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AtomicSnapshotStore(directory: dir); let id = UUID()
        var snapshot = HostSnapshot(hostID: id, name: "test", status: .connected, sampledAt: Date())
        snapshot.schemaVersion = 99
        do { try await store.write(snapshot); XCTFail("Expected invalid version") }
        catch { XCTAssertEqual(error as? SnapshotStoreError, .invalidSnapshot) }
        let path = dir.appendingPathComponent(id.uuidString.lowercased() + ".json")
        try Data(repeating: 65, count: AtomicSnapshotStore.maximumSnapshotBytes + 1).write(to: path)
        do { _ = try await store.read(hostID: id); XCTFail("Expected size rejection") }
        catch { XCTAssertEqual(error as? SnapshotStoreError, .oversizedSnapshot) }
    }

    func testDecodedSnapshotCannotBypassRangeAndTextValidation() async throws {
        let dir = try directory(); defer { try? FileManager.default.removeItem(at: dir) }
        let store = try AtomicSnapshotStore(directory: dir); let id = UUID()
        let snapshot = HostSnapshot(hostID: id, name: "test", status: .connected, sampledAt: Date())
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .millisecondsSince1970
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(snapshot)) as? [String: Any])
        let file = dir.appendingPathComponent(id.uuidString.lowercased() + ".json")

        // Structural/version/identity tampering must be rejected outright.
        for (key, badValue) in [("schemaVersion", 99 as Any), ("hostID", UUID().uuidString as Any)] {
            var object = original; object[key] = badValue
            try JSONSerialization.data(withJSONObject: object).write(to: file)
            do { _ = try await store.read(hostID: id); XCTFail("Expected rejection for \(key)") }
            catch { XCTAssertEqual(error as? SnapshotStoreError, .invalidSnapshot) }
        }

        // Out-of-range metrics and control characters are sanitized on decode and never bypass validation.
        var dirty = original
        dirty["cpuPercent"] = 900
        dirty["receiveBytesPerSecond"] = -1
        dirty["temperatureCelsius"] = 900
        dirty["name"] = "bad\nname"
        dirty["cpuHistory"] = [["sampledAt": Date().timeIntervalSince1970 * 1_000, "value": 900]]
        try JSONSerialization.data(withJSONObject: dirty).write(to: file)
        let rawLoaded = try await store.read(hostID: id)
        let sanitized = try XCTUnwrap(rawLoaded)
        XCTAssertTrue(sanitized.isValid)
        XCTAssertNil(sanitized.cpuPercent)
        XCTAssertNil(sanitized.receiveBytesPerSecond)
        XCTAssertNil(sanitized.temperatureCelsius)
        XCTAssertEqual(sanitized.name, "badname")
        XCTAssertEqual(sanitized.cpuHistory.count, 1)
        XCTAssertNil(sanitized.cpuHistory.first?.value)
    }
}
