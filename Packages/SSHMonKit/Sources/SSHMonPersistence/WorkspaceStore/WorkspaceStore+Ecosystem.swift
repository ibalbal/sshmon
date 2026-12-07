import Foundation
import SQLite3

extension WorkspaceStore {
    static let migrationV4Name = "v4_ecosystem_transcripts_and_audit_cache"
    public static let maxTranscriptSnapshotsPerSession = 500
    public static let maxAuditCacheEntriesPerTeam = 2_000
    private static let maxEcosystemBatchSize = 10_000

    nonisolated static func applyMigrationV4(on db: OpaquePointer) throws {
        try WorkspaceSQLite.inTransaction(on: db) {
            try WorkspaceSQLite.exec(schemaV4SQL, on: db)
            let stmt = try WorkspaceSQLite.prepare(
                "INSERT OR IGNORE INTO schema_version (version, name, applied_at) VALUES (?, ?, ?)",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(4, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(migrationV4Name, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(Date(), at: 3, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
            try WorkspaceSQLite.exec("PRAGMA user_version = 4;", on: db)
        }
    }

    private nonisolated static let schemaV4SQL = """
    CREATE TABLE IF NOT EXISTS transcript_snapshots (
      session_id TEXT NOT NULL,
      seq INTEGER NOT NULL CHECK(seq >= 0),
      node_id TEXT NOT NULL DEFAULT '',
      adapter_id TEXT NOT NULL DEFAULT '',
      kind TEXT NOT NULL,
      title TEXT NOT NULL DEFAULT '',
      body_redacted TEXT NOT NULL DEFAULT '',
      tool_name TEXT,
      status TEXT NOT NULL DEFAULT '',
      occurred_at_unix_ms INTEGER NOT NULL,
      PRIMARY KEY (session_id, seq)
    );
    CREATE INDEX IF NOT EXISTS idx_transcript_snapshots_session_time
      ON transcript_snapshots(session_id, occurred_at_unix_ms DESC);

    CREATE TABLE IF NOT EXISTS audit_cache (
      team_id TEXT NOT NULL,
      seq INTEGER NOT NULL CHECK(seq >= 1),
      entry_id TEXT NOT NULL,
      actor_user_id TEXT NOT NULL DEFAULT '',
      actor_username TEXT NOT NULL DEFAULT '',
      action TEXT NOT NULL,
      target_type TEXT NOT NULL DEFAULT '',
      target_id TEXT NOT NULL DEFAULT '',
      summary_redacted TEXT NOT NULL DEFAULT '',
      prev_hash TEXT NOT NULL,
      entry_hash TEXT NOT NULL,
      created_at_unix_ms INTEGER NOT NULL,
      PRIMARY KEY (team_id, seq)
    );
    CREATE INDEX IF NOT EXISTS idx_audit_cache_team_action_seq
      ON audit_cache(team_id, action, seq DESC);
    """

    // MARK: - Structured Transcript Snapshots (`transcript_snapshots`)

    /// Upserts structured transcript entries and atomically trims each touched session
    /// to retain at most `maxTranscriptSnapshotsPerSession` (500) newest rows by `seq`.
    public func upsertTranscriptEntries(_ entries: [WorkspaceTranscriptSnapshotRecord]) async throws {
        guard !entries.isEmpty else { return }
        guard entries.count <= Self.maxEcosystemBatchSize else {
            throw WorkspaceStoreError.invalidInput("transcript batch exceeds \(Self.maxEcosystemBatchSize) rows")
        }
        var touchedSessions: Set<String> = []
        for entry in entries {
            try WorkspaceSQLite.requireNonEmpty(entry.sessionID, field: "transcript.sessionID")
            try WorkspaceSQLite.requireNonEmpty(entry.kind, field: "transcript.kind")
            guard !entry.sessionID.contains("\0") else {
                throw WorkspaceStoreError.invalidInput("transcript.sessionID contains NUL byte")
            }
            guard entry.seq >= 0 else {
                throw WorkspaceStoreError.invalidInput("transcript.seq must be >= 0")
            }
            touchedSessions.insert(entry.sessionID)
        }
        let sessionIDs = touchedSessions.sorted()
        try await box.execute { db in
            try WorkspaceSQLite.inTransaction(on: db) {
                let upsertSQL = """
                INSERT INTO transcript_snapshots (
                  session_id, seq, node_id, adapter_id, kind, title,
                  body_redacted, tool_name, status, occurred_at_unix_ms
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(session_id, seq) DO UPDATE SET
                  node_id=excluded.node_id,
                  adapter_id=excluded.adapter_id,
                  kind=excluded.kind,
                  title=excluded.title,
                  body_redacted=excluded.body_redacted,
                  tool_name=excluded.tool_name,
                  status=excluded.status,
                  occurred_at_unix_ms=excluded.occurred_at_unix_ms
                """
                let upsertStmt = try WorkspaceSQLite.prepare(upsertSQL, on: db)
                defer { sqlite3_finalize(upsertStmt) }
                for entry in entries {
                    sqlite3_reset(upsertStmt)
                    sqlite3_clear_bindings(upsertStmt)
                    try WorkspaceSQLite.bind(entry.sessionID, at: 1, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.seq, at: 2, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.nodeID, at: 3, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.adapterID, at: 4, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.kind, at: 5, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.title, at: 6, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.bodyRedacted, at: 7, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.toolName, at: 8, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.status, at: 9, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.occurredAtUnixMs, at: 10, to: upsertStmt, db: db)
                    try WorkspaceSQLite.stepDone(upsertStmt, on: db)
                }

                let pruneSQL = """
                DELETE FROM transcript_snapshots
                WHERE session_id = ?
                  AND seq NOT IN (
                    SELECT seq FROM transcript_snapshots
                    WHERE session_id = ?
                    ORDER BY seq DESC
                    LIMIT ?
                  )
                """
                let pruneStmt = try WorkspaceSQLite.prepare(pruneSQL, on: db)
                defer { sqlite3_finalize(pruneStmt) }
                for sessionID in sessionIDs {
                    sqlite3_reset(pruneStmt)
                    sqlite3_clear_bindings(pruneStmt)
                    try WorkspaceSQLite.bind(sessionID, at: 1, to: pruneStmt, db: db)
                    try WorkspaceSQLite.bind(sessionID, at: 2, to: pruneStmt, db: db)
                    try WorkspaceSQLite.bind(Self.maxTranscriptSnapshotsPerSession, at: 3, to: pruneStmt, db: db)
                    try WorkspaceSQLite.stepDone(pruneStmt, on: db)
                }
            }
        }
    }

    /// Lists cached transcript entries for `sessionId` with `seq > sinceSeq`, ordered ascending by `seq`.
    public func listTranscriptEntries(
        sessionId: String,
        sinceSeq: Int64 = 0,
        limit: Int = maxTranscriptSnapshotsPerSession
    ) async throws -> [WorkspaceTranscriptSnapshotRecord] {
        try WorkspaceSQLite.requireNonEmpty(sessionId, field: "transcript.sessionID")
        try WorkspaceSQLite.validateLimit(limit)
        let boundedLimit = min(limit, Self.maxTranscriptSnapshotsPerSession)
        return try await box.execute { db in
            let sql = """
            SELECT session_id, seq, node_id, adapter_id, kind, title,
                   body_redacted, tool_name, status, occurred_at_unix_ms
            FROM transcript_snapshots
            WHERE session_id = ? AND seq > ?
            ORDER BY seq ASC
            LIMIT ?
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(sessionId, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(sinceSeq, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(boundedLimit, at: 3, to: stmt, db: db)
            var out: [WorkspaceTranscriptSnapshotRecord] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
                out.append(Self.readTranscriptSnapshot(stmt))
            }
            return out
        }
    }

    public func purgeSessionTranscripts(sessionId: String) async throws {
        try WorkspaceSQLite.requireNonEmpty(sessionId, field: "transcript.sessionID")
        try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare(
                "DELETE FROM transcript_snapshots WHERE session_id = ?",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(sessionId, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
        }
    }

    // MARK: - Team Audit Cache (`audit_cache`)

    /// Upserts hash-chained team audit entries and atomically trims each touched team
    /// to retain at most `maxAuditCacheEntriesPerTeam` (2000) newest rows by `seq`.
    public func upsertAuditCacheEntries(_ entries: [WorkspaceAuditCacheRecord]) async throws {
        guard !entries.isEmpty else { return }
        guard entries.count <= Self.maxEcosystemBatchSize else {
            throw WorkspaceStoreError.invalidInput("audit batch exceeds \(Self.maxEcosystemBatchSize) rows")
        }
        var touchedTeams: Set<String> = []
        for entry in entries {
            try WorkspaceSQLite.requireNonEmpty(entry.teamID, field: "audit.teamID")
            try WorkspaceSQLite.requireNonEmpty(entry.entryID, field: "audit.entryID")
            try WorkspaceSQLite.requireNonEmpty(entry.action, field: "audit.action")
            try WorkspaceSQLite.requireNonEmpty(entry.prevHash, field: "audit.prevHash")
            try WorkspaceSQLite.requireNonEmpty(entry.entryHash, field: "audit.entryHash")
            guard !entry.teamID.contains("\0") else {
                throw WorkspaceStoreError.invalidInput("audit.teamID contains NUL byte")
            }
            guard entry.seq >= 1 else {
                throw WorkspaceStoreError.invalidInput("audit.seq must be >= 1")
            }
            touchedTeams.insert(entry.teamID)
        }
        let teamIDs = touchedTeams.sorted()
        try await box.execute { db in
            try WorkspaceSQLite.inTransaction(on: db) {
                let upsertSQL = """
                INSERT INTO audit_cache (
                  team_id, seq, entry_id, actor_user_id, actor_username, action,
                  target_type, target_id, summary_redacted, prev_hash, entry_hash, created_at_unix_ms
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(team_id, seq) DO UPDATE SET
                  entry_id=excluded.entry_id,
                  actor_user_id=excluded.actor_user_id,
                  actor_username=excluded.actor_username,
                  action=excluded.action,
                  target_type=excluded.target_type,
                  target_id=excluded.target_id,
                  summary_redacted=excluded.summary_redacted,
                  prev_hash=excluded.prev_hash,
                  entry_hash=excluded.entry_hash,
                  created_at_unix_ms=excluded.created_at_unix_ms
                """
                let upsertStmt = try WorkspaceSQLite.prepare(upsertSQL, on: db)
                defer { sqlite3_finalize(upsertStmt) }
                for entry in entries {
                    sqlite3_reset(upsertStmt)
                    sqlite3_clear_bindings(upsertStmt)
                    try WorkspaceSQLite.bind(entry.teamID, at: 1, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.seq, at: 2, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.entryID, at: 3, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.actorUserID, at: 4, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.actorUsername, at: 5, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.action, at: 6, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.targetType, at: 7, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.targetID, at: 8, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.summaryRedacted, at: 9, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.prevHash, at: 10, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.entryHash, at: 11, to: upsertStmt, db: db)
                    try WorkspaceSQLite.bind(entry.createdAtUnixMs, at: 12, to: upsertStmt, db: db)
                    try WorkspaceSQLite.stepDone(upsertStmt, on: db)
                }

                let pruneSQL = """
                DELETE FROM audit_cache
                WHERE team_id = ?
                  AND seq NOT IN (
                    SELECT seq FROM audit_cache
                    WHERE team_id = ?
                    ORDER BY seq DESC
                    LIMIT ?
                  )
                """
                let pruneStmt = try WorkspaceSQLite.prepare(pruneSQL, on: db)
                defer { sqlite3_finalize(pruneStmt) }
                for teamID in teamIDs {
                    sqlite3_reset(pruneStmt)
                    sqlite3_clear_bindings(pruneStmt)
                    try WorkspaceSQLite.bind(teamID, at: 1, to: pruneStmt, db: db)
                    try WorkspaceSQLite.bind(teamID, at: 2, to: pruneStmt, db: db)
                    try WorkspaceSQLite.bind(Self.maxAuditCacheEntriesPerTeam, at: 3, to: pruneStmt, db: db)
                    try WorkspaceSQLite.stepDone(pruneStmt, on: db)
                }
            }
        }
    }

    /// Lists cached audit rows for `teamId` (optionally filtered by exact `action`), newest `seq` first.
    public func listAuditCacheEntries(
        teamId: String,
        action: String? = nil,
        limit: Int = 200
    ) async throws -> [WorkspaceAuditCacheRecord] {
        try WorkspaceSQLite.requireNonEmpty(teamId, field: "audit.teamID")
        try WorkspaceSQLite.validateLimit(limit)
        let boundedLimit = min(limit, Self.maxAuditCacheEntriesPerTeam)
        let trimmedAction = action?.trimmingCharacters(in: .whitespacesAndNewlines)
        let filterAction = (trimmedAction?.isEmpty == false) ? trimmedAction : nil
        return try await box.execute { db in
            let sql = filterAction == nil
                ? """
                  SELECT team_id, seq, entry_id, actor_user_id, actor_username, action,
                         target_type, target_id, summary_redacted, prev_hash, entry_hash, created_at_unix_ms
                  FROM audit_cache
                  WHERE team_id = ?
                  ORDER BY seq DESC
                  LIMIT ?
                  """
                : """
                  SELECT team_id, seq, entry_id, actor_user_id, actor_username, action,
                         target_type, target_id, summary_redacted, prev_hash, entry_hash, created_at_unix_ms
                  FROM audit_cache
                  WHERE team_id = ? AND action = ?
                  ORDER BY seq DESC
                  LIMIT ?
                  """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(teamId, at: 1, to: stmt, db: db)
            if let filterAction {
                try WorkspaceSQLite.bind(filterAction, at: 2, to: stmt, db: db)
                try WorkspaceSQLite.bind(boundedLimit, at: 3, to: stmt, db: db)
            } else {
                try WorkspaceSQLite.bind(boundedLimit, at: 2, to: stmt, db: db)
            }
            var out: [WorkspaceAuditCacheRecord] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
                out.append(Self.readAuditCacheRecord(stmt))
            }
            return out
        }
    }

    public func purgeTeamAuditCache(teamId: String) async throws {
        try WorkspaceSQLite.requireNonEmpty(teamId, field: "audit.teamID")
        try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare(
                "DELETE FROM audit_cache WHERE team_id = ?",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(teamId, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
        }
    }

    // MARK: - Row Readers

    private nonisolated static func readTranscriptSnapshot(_ stmt: OpaquePointer) -> WorkspaceTranscriptSnapshotRecord {
        WorkspaceTranscriptSnapshotRecord(
            sessionID: WorkspaceSQLite.string(stmt, 0),
            seq: sqlite3_column_int64(stmt, 1),
            nodeID: WorkspaceSQLite.string(stmt, 2),
            adapterID: WorkspaceSQLite.string(stmt, 3),
            kind: WorkspaceSQLite.string(stmt, 4),
            title: WorkspaceSQLite.string(stmt, 5),
            bodyRedacted: WorkspaceSQLite.string(stmt, 6),
            toolName: WorkspaceSQLite.optionalString(stmt, 7),
            status: WorkspaceSQLite.string(stmt, 8),
            occurredAtUnixMs: sqlite3_column_int64(stmt, 9)
        )
    }

    private nonisolated static func readAuditCacheRecord(_ stmt: OpaquePointer) -> WorkspaceAuditCacheRecord {
        WorkspaceAuditCacheRecord(
            teamID: WorkspaceSQLite.string(stmt, 0),
            seq: sqlite3_column_int64(stmt, 1),
            entryID: WorkspaceSQLite.string(stmt, 2),
            actorUserID: WorkspaceSQLite.string(stmt, 3),
            actorUsername: WorkspaceSQLite.string(stmt, 4),
            action: WorkspaceSQLite.string(stmt, 5),
            targetType: WorkspaceSQLite.string(stmt, 6),
            targetID: WorkspaceSQLite.string(stmt, 7),
            summaryRedacted: WorkspaceSQLite.string(stmt, 8),
            prevHash: WorkspaceSQLite.string(stmt, 9),
            entryHash: WorkspaceSQLite.string(stmt, 10),
            createdAtUnixMs: sqlite3_column_int64(stmt, 11)
        )
    }
}
