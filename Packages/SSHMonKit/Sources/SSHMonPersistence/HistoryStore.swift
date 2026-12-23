import Foundation
import SQLite3
import SSHMonShared

public enum HistoryResolution: String, Sendable { case raw, minute, automatic }

public struct HistoryRetention: Sendable {
    public var rawInterval: TimeInterval
    public var summaryInterval: TimeInterval
    public var maximumRawRowsPerHost: Int
    public var maximumSummaryRowsPerHost: Int
    public static let `default` = HistoryRetention()
    public init(rawInterval: TimeInterval = 24 * 3_600, summaryInterval: TimeInterval = 7 * 24 * 3_600,
                maximumRawRowsPerHost: Int = 100_000, maximumSummaryRowsPerHost: Int = 20_000) {
        self.rawInterval = rawInterval; self.summaryInterval = summaryInterval
        self.maximumRawRowsPerHost = maximumRawRowsPerHost; self.maximumSummaryRowsPerHost = maximumSummaryRowsPerHost
    }
    var isValid: Bool {
        rawInterval.isFinite && rawInterval > 0 && summaryInterval.isFinite && summaryInterval >= rawInterval &&
        (1...1_000_000).contains(maximumRawRowsPerHost) && (1...1_000_000).contains(maximumSummaryRowsPerHost)
    }
}

public enum HistoryStoreError: Error, LocalizedError, Sendable, Equatable {
    case closed, invalidSample, invalidQuery, invalidRetention, database(Int32)
    public var errorDescription: String? {
        switch self {
        case .closed: return "历史数据库已关闭。"
        case .invalidSample: return "历史样本包含无效时间或数值。"
        case .invalidQuery: return "历史查询范围无效。"
        case .invalidRetention: return "历史保留设置无效。"
        case .database(let code): return "历史数据库暂不可用（SQLite \(code)）。"
        }
    }
}

// SQLite connections never leave the owning HistoryStore actor. The wrapper's
// deinit only closes the handle after the actor releases its last reference.
private final class SQLiteConnection: @unchecked Sendable {
    private(set) var handle: OpaquePointer?
    init(url: URL?) throws {
        var pointer: OpaquePointer?
        let code = sqlite3_open_v2(url?.path ?? ":memory:", &pointer, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard code == SQLITE_OK, let pointer else {
            if let pointer { sqlite3_close(pointer) }
            throw HistoryStoreError.database(code)
        }
        handle = pointer
        sqlite3_busy_timeout(pointer, 250)
    }
    func close() throws {
        guard let handle else { return }
        let code = sqlite3_close(handle)
        guard code == SQLITE_OK else { throw HistoryStoreError.database(code) }
        self.handle = nil
    }
    deinit { if let handle { sqlite3_close_v2(handle) } }
}

/// A single isolated writer. Call from a bounded background consumer; do not
/// create one unstructured Task per sample. Sources/session remain aggregation
/// keys, so changing NIC/device or reconnecting never merges unrelated curves.
public actor HistoryStore {
    private static let metricColumns = ["cpu", "memory", "receive", "send", "read", "write", "temperature", "volume"]
    private static let insertSampleSQL = "INSERT OR IGNORE INTO samples VALUES (" + Array(repeating: "?", count: 13).joined(separator: ",") + ")"
    private static let upsertMinuteSQL: String = {
        let names = metricColumns.flatMap { ["\($0)_sum", "\($0)_count"] }
        let updates = names.map { "\($0)=\($0)+excluded.\($0)" }.joined(separator: ",")
        return "INSERT INTO minutes (host,bucket,session,network_source,disk_source," + names.joined(separator: ",") +
            ") VALUES (" + Array(repeating: "?", count: 21).joined(separator: ",") +
            ") ON CONFLICT(host,bucket,session,network_source,disk_source) DO UPDATE SET " + updates
    }()
    private let connection: SQLiteConnection
    private let retention: HistoryRetention
    private var lastCleanup: Date?
    private var insertsSinceCleanup = 0
    private var metricColumns: [String] { Self.metricColumns }

    public init(url: URL?, retention: HistoryRetention = .default) throws {
        guard retention.isValid else { throw HistoryStoreError.invalidRetention }
        self.retention = retention
        if let url {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        connection = try SQLiteConnection(url: url)
        guard let db = connection.handle else { throw HistoryStoreError.closed }
        do {
            var statement: OpaquePointer?
            let code = sqlite3_prepare_v2(db, "PRAGMA user_version", -1, &statement, nil)
            guard code == SQLITE_OK, let statement else { throw HistoryStoreError.database(code) }
            defer { sqlite3_finalize(statement) }
            guard sqlite3_step(statement) == SQLITE_ROW else { throw HistoryStoreError.database(SQLITE_ERROR) }
            // Never downgrade a database created by a newer application.
            guard (0...1).contains(sqlite3_column_int(statement, 0)) else { throw HistoryStoreError.database(SQLITE_SCHEMA) }
        }
        let rawMetrics = ["cpu", "memory", "receive", "send", "read", "write", "temperature", "volume"].map { "\($0) REAL" }.joined(separator: ",")
        let summaryMetrics = ["cpu", "memory", "receive", "send", "read", "write", "temperature", "volume"].flatMap { ["\($0)_sum REAL NOT NULL DEFAULT 0", "\($0)_count INTEGER NOT NULL DEFAULT 0"] }.joined(separator: ",")
        let sql = """
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=NORMAL;
        PRAGMA wal_autocheckpoint=256;
        PRAGMA max_page_count=65536;
        CREATE TABLE IF NOT EXISTS samples (
          host TEXT NOT NULL, ts REAL NOT NULL, session TEXT NOT NULL, network_source TEXT NOT NULL,
          disk_source TEXT NOT NULL, \(rawMetrics), PRIMARY KEY(host,ts));
        CREATE TABLE IF NOT EXISTS minutes (
          host TEXT NOT NULL, bucket REAL NOT NULL, session TEXT NOT NULL, network_source TEXT NOT NULL,
          disk_source TEXT NOT NULL, \(summaryMetrics),
          PRIMARY KEY(host,bucket,session,network_source,disk_source));
        CREATE INDEX IF NOT EXISTS samples_time ON samples(ts);
        CREATE INDEX IF NOT EXISTS minutes_time ON minutes(bucket);
        PRAGMA user_version=1;
        """
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        guard code == SQLITE_OK else { try? connection.close(); throw HistoryStoreError.database(code) }
        if let url { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
    }

    public func append(_ sample: BasicHistorySample, now: Date = Date()) throws { try append(samples: [sample], now: now) }

    public func append(samples: [BasicHistorySample], now: Date = Date()) throws {
        guard samples.count <= 4_096, samples.allSatisfy(\.isValid), now.timeIntervalSince1970.isFinite else { throw HistoryStoreError.invalidSample }
        let db = try database()
        guard !samples.isEmpty else { return }
        try execute("BEGIN IMMEDIATE", db)
        do {
            let raw = try prepare(Self.insertSampleSQL, db)
            defer { sqlite3_finalize(raw) }
            let minute = try prepare(Self.upsertMinuteSQL, db)
            defer { sqlite3_finalize(minute) }

            for sample in samples {
                let stamp = sample.sampledAt.timeIntervalSince1970
                guard stamp <= now.timeIntervalSince1970 + 5 else { throw HistoryStoreError.invalidSample }
                // No backfill: a replay after raw deduplication rows expired
                // must not double-count an already retained minute aggregate.
                if stamp < now.timeIntervalSince1970 - retention.rawInterval { continue }
                sqlite3_reset(raw)
                sqlite3_clear_bindings(raw)
                try bindIdentity(sample, timestamp: stamp, to: raw)
                for (offset, value) in sample.numericValues.enumerated() { try bind(value, at: Int32(offset + 6), to: raw) }
                try done(raw, db)
                if sqlite3_changes(db) == 0 { continue }

                sqlite3_reset(minute)
                sqlite3_clear_bindings(minute)
                try bindIdentity(sample, timestamp: floor(stamp / 60) * 60, to: minute)
                for (offset, value) in sample.numericValues.enumerated() {
                    try bind(value ?? 0, at: Int32(6 + offset * 2), to: minute)
                    let code = sqlite3_bind_int(minute, Int32(7 + offset * 2), value == nil ? 0 : 1)
                    guard code == SQLITE_OK else { throw HistoryStoreError.database(code) }
                }
                try done(minute, db)
                insertsSinceCleanup += 1
            }
            try execute("COMMIT", db)
        } catch {
            try? execute("ROLLBACK", db)
            throw error
        }
        if insertsSinceCleanup >= 128 || (lastCleanup.map({ now.timeIntervalSince($0) >= 60 || now < $0 }) ?? true) {
            try cleanup(now: now)
        }
    }

    public func query(hostID: UUID, since: Date, until: Date = Date(), resolution: HistoryResolution = .automatic,
                      limit: Int = 20_000) throws -> [BasicHistorySample] {
        guard since.timeIntervalSince1970.isFinite, until.timeIntervalSince1970.isFinite,
              since <= until, (1...100_000).contains(limit) else { throw HistoryStoreError.invalidQuery }
        let db = try database()
        let useMinutes = resolution == .minute || (resolution == .automatic && until.timeIntervalSince(since) > 3_600)
        let values = useMinutes ? metricColumns.map { "CASE WHEN \($0)_count>0 THEN \($0)_sum/\($0)_count ELSE NULL END" } : metricColumns
        let sql = "SELECT " + (useMinutes ? "bucket" : "ts") + ",session,network_source,disk_source," + values.joined(separator: ",") +
            " FROM " + (useMinutes ? "minutes" : "samples") + " WHERE host=? AND " + (useMinutes ? "bucket" : "ts") +
            ">=? AND " + (useMinutes ? "bucket" : "ts") + "<=? ORDER BY " + (useMinutes ? "bucket" : "ts") + " DESC,rowid DESC LIMIT ?"
        let statement = try prepare(sql, db); defer { sqlite3_finalize(statement) }
        try bind(hostID.uuidString, at: 1, to: statement)
        try bind(since.timeIntervalSince1970, at: 2, to: statement); try bind(until.timeIntervalSince1970, at: 3, to: statement)
        sqlite3_bind_int(statement, 4, Int32(limit))
        var result: [BasicHistorySample] = []
        while true {
            let code = sqlite3_step(statement)
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else { throw HistoryStoreError.database(code) }
            let session = string(statement, 1); let network = string(statement, 2); let disk = string(statement, 3)
            let numbers = (4..<12).map { column(statement, Int32($0)) }
            result.append(BasicHistorySample(hostID: hostID, sampledAt: Date(timeIntervalSince1970: sqlite3_column_double(statement, 0)),
                sessionID: UUID(uuidString: session), cpuPercent: numbers[0], memoryPercent: numbers[1],
                networkSourceID: network.isEmpty ? nil : network, receiveBytesPerSecond: numbers[2], sendBytesPerSecond: numbers[3],
                diskSourceID: disk.isEmpty ? nil : disk, readBytesPerSecond: numbers[4], writeBytesPerSecond: numbers[5],
                temperatureCelsius: numbers[6], volumePercent: numbers[7]))
        }
        return result.reversed()
    }

    public func cleanup(now: Date = Date()) throws {
        guard now.timeIntervalSince1970.isFinite else { throw HistoryStoreError.invalidQuery }
        let db = try database()
        try execute("BEGIN IMMEDIATE", db)
        do {
            for (table, column, cutoff, cap) in [("samples", "ts", now.timeIntervalSince1970 - retention.rawInterval, retention.maximumRawRowsPerHost),
                                                ("minutes", "bucket", now.timeIntervalSince1970 - retention.summaryInterval, retention.maximumSummaryRowsPerHost)] {
                var ids: [String] = []
                do {
                    let deletion = try prepare("DELETE FROM \(table) WHERE \(column)<?", db)
                    defer { sqlite3_finalize(deletion) }
                    try bind(cutoff, at: 1, to: deletion); try done(deletion, db)
                }
                do {
                    let hosts = try prepare("SELECT DISTINCT host FROM \(table)", db)
                    defer { sqlite3_finalize(hosts) }
                    while true {
                        let code = sqlite3_step(hosts)
                        if code == SQLITE_DONE { break }
                        guard code == SQLITE_ROW else { throw HistoryStoreError.database(code) }
                        ids.append(string(hosts, 0))
                    }
                }
                for id in ids {
                    let trim = try prepare("DELETE FROM \(table) WHERE rowid IN (SELECT rowid FROM \(table) WHERE host=? ORDER BY \(column) DESC LIMIT -1 OFFSET ?)", db)
                    defer { sqlite3_finalize(trim) }
                    try bind(id, at: 1, to: trim); sqlite3_bind_int(trim, 2, Int32(cap)); try done(trim, db)
                }
            }
            try execute("COMMIT", db)
        } catch { try? execute("ROLLBACK", db); throw error }
        lastCleanup = now; insertsSinceCleanup = 0
    }

    public func close() throws { try connection.close() }

    private func database() throws -> OpaquePointer { guard let value = connection.handle else { throw HistoryStoreError.closed }; return value }
    private func execute(_ sql: String, _ db: OpaquePointer) throws {
        let code = sqlite3_exec(db, sql, nil, nil, nil); guard code == SQLITE_OK else { throw HistoryStoreError.database(code) }
    }
    private func prepare(_ sql: String, _ db: OpaquePointer) throws -> OpaquePointer {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { if let statement { sqlite3_finalize(statement) }; throw HistoryStoreError.database(code) }
        return statement
    }
    private func done(_ statement: OpaquePointer, _ db: OpaquePointer) throws {
        let code = sqlite3_step(statement); guard code == SQLITE_DONE else { throw HistoryStoreError.database(code) }
    }
    private func bindIdentity(_ sample: BasicHistorySample, timestamp: Double, to statement: OpaquePointer) throws {
        try bind(sample.hostID.uuidString, at: 1, to: statement); try bind(timestamp, at: 2, to: statement)
        try bind(sample.sessionID?.uuidString ?? "", at: 3, to: statement)
        try bind(sample.networkSourceID ?? "", at: 4, to: statement); try bind(sample.diskSourceID ?? "", at: 5, to: statement)
    }
    private func bind(_ value: String, at index: Int32, to statement: OpaquePointer) throws {
        let code = value.withCString { sqlite3_bind_text(statement, index, $0, Int32(value.utf8.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        guard code == SQLITE_OK else { throw HistoryStoreError.database(code) }
    }
    private func bind(_ value: Double?, at index: Int32, to statement: OpaquePointer) throws {
        let code = value.map { sqlite3_bind_double(statement, index, $0) } ?? sqlite3_bind_null(statement, index)
        guard code == SQLITE_OK else { throw HistoryStoreError.database(code) }
    }
    private func string(_ statement: OpaquePointer, _ column: Int32) -> String {
        guard let pointer = sqlite3_column_text(statement, column) else { return "" }
        return String(decoding: UnsafeBufferPointer(start: pointer, count: Int(sqlite3_column_bytes(statement, column))), as: UTF8.self)
    }
    private func column(_ statement: OpaquePointer, _ index: Int32) -> Double? {
        sqlite3_column_type(statement, index) == SQLITE_NULL ? nil : sqlite3_column_double(statement, index)
    }
}
