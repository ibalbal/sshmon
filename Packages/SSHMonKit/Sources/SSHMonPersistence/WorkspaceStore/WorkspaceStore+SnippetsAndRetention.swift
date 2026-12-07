import Foundation
import SQLite3

extension WorkspaceStore {
    // MARK: - Snippets (Sync-Ready with LWW Tombstones)

    public func upsertSnippet(_ record: WorkspaceSnippetRecord) async throws {
        try WorkspaceSQLite.requireNonEmpty(record.id, field: "snippet.id")
        try WorkspaceSQLite.requireNonEmpty(record.title, field: "snippet.title")
        let tagsJSON = try WorkspaceSQLite.encodeStringArray(record.tags)
        let scopesJSON = try WorkspaceSQLite.encodeStringArray(record.serverScopeIDs)
        try await box.execute { db in
            let sql = """
            INSERT INTO snippets (
              id, title, command_template, category, tags_json, auto_execute,
              server_scope_ids_json, is_built_in, version, created_at, updated_at, deleted_at
            ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET
              title=excluded.title, command_template=excluded.command_template,
              category=excluded.category, tags_json=excluded.tags_json,
              auto_execute=excluded.auto_execute, server_scope_ids_json=excluded.server_scope_ids_json,
              is_built_in=excluded.is_built_in, version=excluded.version,
              updated_at=excluded.updated_at, deleted_at=excluded.deleted_at
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try Self.bindSnippet(record, tagsJSON: tagsJSON, scopesJSON: scopesJSON, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
        }
    }

    /// Merges a remote snippet using last-write-wins (`updated_at`, breaking ties by higher `version`).
    /// Returns `true` if the incoming row won and was written.
    @discardableResult
    public func mergeSnippetLWW(_ record: WorkspaceSnippetRecord) async throws -> Bool {
        try WorkspaceSQLite.requireNonEmpty(record.id, field: "snippet.id")
        let tagsJSON = try WorkspaceSQLite.encodeStringArray(record.tags)
        let scopesJSON = try WorkspaceSQLite.encodeStringArray(record.serverScopeIDs)
        return try await box.execute { db in
            let sql = """
            INSERT INTO snippets (
              id, title, command_template, category, tags_json, auto_execute,
              server_scope_ids_json, is_built_in, version, created_at, updated_at, deleted_at
            ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET
              title=excluded.title, command_template=excluded.command_template,
              category=excluded.category, tags_json=excluded.tags_json,
              auto_execute=excluded.auto_execute, server_scope_ids_json=excluded.server_scope_ids_json,
              is_built_in=excluded.is_built_in, version=excluded.version,
              updated_at=excluded.updated_at, deleted_at=excluded.deleted_at
            WHERE excluded.updated_at > snippets.updated_at
               OR (excluded.updated_at = snippets.updated_at AND excluded.version > snippets.version)
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try Self.bindSnippet(record, tagsJSON: tagsJSON, scopesJSON: scopesJSON, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
            return sqlite3_changes(db) > 0
        }
    }

    /// Marks a snippet deleted via `deleted_at` tombstone (bumping `updated_at` & `version`) for sync propagation.
    @discardableResult
    public func softDeleteSnippet(id: String, at now: Date = Date()) async throws -> Bool {
        try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare(
                "UPDATE snippets SET deleted_at=?, updated_at=?, version=version+1 WHERE id=? AND deleted_at IS NULL",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(now, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(now, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(id, at: 3, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
            return sqlite3_changes(db) > 0
        }
    }

    public func listSnippets(includeDeleted: Bool = false, modifiedSince: Date? = nil) async throws -> [WorkspaceSnippetRecord] {
        try await box.execute { db in
            var clauses: [String] = []
            if !includeDeleted { clauses.append("deleted_at IS NULL") }
            if modifiedSince != nil { clauses.append("updated_at >= ?") }
            let whereSQL = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
            let sql = "SELECT id,title,command_template,category,tags_json,auto_execute,server_scope_ids_json,is_built_in,version,created_at,updated_at,deleted_at FROM snippets\(whereSQL) ORDER BY updated_at DESC"
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            if let modifiedSince { try WorkspaceSQLite.bind(modifiedSince, at: 1, to: stmt, db: db) }
            var out: [WorkspaceSnippetRecord] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
                out.append(Self.readSnippet(stmt))
            }
            return out
        }
    }

    // MARK: - Bounded Retention Helper

    @discardableResult
    public func applyRetention(now: Date = Date()) async throws -> WorkspaceRetentionReport {
        guard now.timeIntervalSince1970.isFinite else {
            throw WorkspaceStoreError.invalidInput("now timestamp is not finite")
        }
        let policy = retention
        return try await box.execute { db in
            try WorkspaceSQLite.inTransaction(on: db) {
                let expiredApprovals = try Self.expirePendingApprovalsLocked(on: db, now: now)

                let approvalCutoff = now.addingTimeInterval(-policy.resolvedApprovalMaxAge)
                let deletedApprovals = try Self.deleteWhereDateBefore(
                    sql: "DELETE FROM approvals WHERE status != 'pending' AND updated_at < ?",
                    cutoff: approvalCutoff,
                    on: db
                )

                let eventCutoff = now.addingTimeInterval(-policy.eventMaxAge)
                var deletedEvents = try Self.deleteWhereDateBefore(
                    sql: "DELETE FROM events WHERE occurred_at < ?",
                    cutoff: eventCutoff,
                    on: db
                )
                let sessionStmt = try WorkspaceSQLite.prepare("SELECT DISTINCT session_id FROM events", on: db)
                var sessionIDs: [String] = []
                while true {
                    let code = sqlite3_step(sessionStmt)
                    if code == SQLITE_DONE { break }
                    guard code == SQLITE_ROW else {
                        sqlite3_finalize(sessionStmt)
                        throw WorkspaceSQLite.mapError(code: code, db: db)
                    }
                    sessionIDs.append(WorkspaceSQLite.string(sessionStmt, 0))
                }
                sqlite3_finalize(sessionStmt)

                let trimStmt = try WorkspaceSQLite.prepare(
                    "DELETE FROM events WHERE event_id IN (SELECT event_id FROM events WHERE session_id=? ORDER BY seq DESC LIMIT -1 OFFSET ?)",
                    on: db
                )
                defer { sqlite3_finalize(trimStmt) }
                for sid in sessionIDs {
                    sqlite3_reset(trimStmt)
                    sqlite3_clear_bindings(trimStmt)
                    try WorkspaceSQLite.bind(sid, at: 1, to: trimStmt, db: db)
                    try WorkspaceSQLite.bind(policy.maxEventsPerSession, at: 2, to: trimStmt, db: db)
                    try WorkspaceSQLite.stepDone(trimStmt, on: db)
                    deletedEvents += Int(sqlite3_changes(db))
                }

                let tombstoneCutoff = now.addingTimeInterval(-policy.deletedSnippetTombstoneMaxAge)
                let deletedTombstones = try Self.deleteWhereDateBefore(
                    sql: "DELETE FROM snippets WHERE deleted_at IS NOT NULL AND deleted_at < ?",
                    cutoff: tombstoneCutoff,
                    on: db
                )

                let detachedCutoff = now.addingTimeInterval(-policy.detachedSessionMaxAge)
                let deletedDetached = try Self.deleteWhereDateBefore(
                    sql: "DELETE FROM sessions WHERE conn_state='detached_alive' AND detached_at IS NOT NULL AND detached_at < ?",
                    cutoff: detachedCutoff,
                    on: db
                )

                return WorkspaceRetentionReport(
                    expiredApprovals: expiredApprovals,
                    deletedApprovals: deletedApprovals,
                    deletedEvents: deletedEvents,
                    deletedSnippetTombstones: deletedTombstones,
                    deletedDetachedSessions: deletedDetached
                )
            }
        }
    }

    private nonisolated static func bindSnippet(
        _ record: WorkspaceSnippetRecord,
        tagsJSON: String,
        scopesJSON: String,
        to stmt: OpaquePointer,
        db: OpaquePointer
    ) throws {
        try WorkspaceSQLite.bind(record.id, at: 1, to: stmt, db: db)
        try WorkspaceSQLite.bind(record.title, at: 2, to: stmt, db: db)
        try WorkspaceSQLite.bind(record.commandTemplate, at: 3, to: stmt, db: db)
        try WorkspaceSQLite.bind(record.category, at: 4, to: stmt, db: db)
        try WorkspaceSQLite.bind(tagsJSON, at: 5, to: stmt, db: db)
        try WorkspaceSQLite.bind(record.autoExecute, at: 6, to: stmt, db: db)
        try WorkspaceSQLite.bind(scopesJSON, at: 7, to: stmt, db: db)
        try WorkspaceSQLite.bind(record.isBuiltIn, at: 8, to: stmt, db: db)
        try WorkspaceSQLite.bind(record.version, at: 9, to: stmt, db: db)
        try WorkspaceSQLite.bind(record.createdAt, at: 10, to: stmt, db: db)
        try WorkspaceSQLite.bind(record.updatedAt, at: 11, to: stmt, db: db)
        try WorkspaceSQLite.bind(record.deletedAt, at: 12, to: stmt, db: db)
    }

    private nonisolated static func deleteWhereDateBefore(sql: String, cutoff: Date, on db: OpaquePointer) throws -> Int {
        let stmt = try WorkspaceSQLite.prepare(sql, on: db)
        defer { sqlite3_finalize(stmt) }
        try WorkspaceSQLite.bind(cutoff, at: 1, to: stmt, db: db)
        try WorkspaceSQLite.stepDone(stmt, on: db)
        return Int(sqlite3_changes(db))
    }

    private nonisolated static func readSnippet(_ s: OpaquePointer) -> WorkspaceSnippetRecord {
        WorkspaceSnippetRecord(
            id: WorkspaceSQLite.string(s, 0),
            title: WorkspaceSQLite.string(s, 1),
            commandTemplate: WorkspaceSQLite.string(s, 2),
            category: WorkspaceSQLite.string(s, 3),
            tags: WorkspaceSQLite.decodeStringArray(WorkspaceSQLite.string(s, 4)),
            autoExecute: sqlite3_column_int(s, 5) != 0,
            serverScopeIDs: WorkspaceSQLite.decodeStringArray(WorkspaceSQLite.string(s, 6)),
            isBuiltIn: sqlite3_column_int(s, 7) != 0,
            version: sqlite3_column_int64(s, 8),
            createdAt: WorkspaceSQLite.date(s, 9),
            updatedAt: WorkspaceSQLite.date(s, 10),
            deletedAt: WorkspaceSQLite.optionalDate(s, 11)
        )
    }
}
