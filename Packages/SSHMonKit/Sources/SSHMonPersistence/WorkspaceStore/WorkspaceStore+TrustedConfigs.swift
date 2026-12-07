import Foundation
import SQLite3

extension WorkspaceStore {
    // MARK: - Trusted Config Hashes (`airtty.yaml`, schema v2)

    @discardableResult
    public func trustConfigHash(
        repoKey: String,
        configSHA256: String,
        summary: String = "",
        trustedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) async throws -> WorkspaceTrustedConfigRecord {
        try WorkspaceSQLite.requireNonEmpty(repoKey, field: "repoKey")
        let normalized = configSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        try WorkspaceSQLite.requireNonEmpty(normalized, field: "configSHA256")
        let record = WorkspaceTrustedConfigRecord(
            repoKey: repoKey,
            configSHA256: normalized,
            trustedAtMs: trustedAtMs,
            summary: summary
        )
        try await box.execute { db in
            let sql = """
            INSERT INTO trusted_configs (repo_key, config_sha256, trusted_at_ms, summary)
            VALUES (?,?,?,?)
            ON CONFLICT(repo_key) DO UPDATE SET
              config_sha256=excluded.config_sha256,
              trusted_at_ms=excluded.trusted_at_ms,
              summary=excluded.summary
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(record.repoKey, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.configSHA256, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.trustedAtMs, at: 3, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.summary, at: 4, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
        }
        return record
    }

    public func trustedConfig(repoKey: String) async throws -> WorkspaceTrustedConfigRecord? {
        try WorkspaceSQLite.requireNonEmpty(repoKey, field: "repoKey")
        return try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare(
                "SELECT repo_key, config_sha256, trusted_at_ms, summary FROM trusted_configs WHERE repo_key = ?",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(repoKey, at: 1, to: stmt, db: db)
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { return nil }
            guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
            return WorkspaceTrustedConfigRecord(
                repoKey: WorkspaceSQLite.string(stmt, 0),
                configSHA256: WorkspaceSQLite.string(stmt, 1),
                trustedAtMs: sqlite3_column_int64(stmt, 2),
                summary: WorkspaceSQLite.string(stmt, 3)
            )
        }
    }

    public func isConfigHashTrusted(repoKey: String, configSHA256: String) async throws -> Bool {
        let candidate = configSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !candidate.isEmpty, let saved = try await trustedConfig(repoKey: repoKey) else {
            return false
        }
        return Self.constantTimeEqual(saved.configSHA256, candidate)
    }

    @discardableResult
    public func revokeTrustedConfig(repoKey: String) async throws -> Bool {
        try WorkspaceSQLite.requireNonEmpty(repoKey, field: "repoKey")
        return try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare("DELETE FROM trusted_configs WHERE repo_key = ?", on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(repoKey, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
            return sqlite3_changes(db) > 0
        }
    }

    private nonisolated static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}
