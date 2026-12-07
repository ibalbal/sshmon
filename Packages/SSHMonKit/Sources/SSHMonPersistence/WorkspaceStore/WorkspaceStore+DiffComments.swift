import Foundation
import SQLite3

extension WorkspaceStore {
    static let migrationV2Name = "v2_diff_comments_and_trusted_configs"
    public static let maxDiffCommentBodyScalars = 8_000
    public static let maxDiffCommentAnchorScalars = 512
    public static let maxDiffCommentAuthorScalars = 128
    public static let maxDiffCommentFilePathBytes = 1_024
    public static let maxRepliesPerDiffComment = 200
    public static let maxRepliesJSONBytes = 512 * 1_024

    nonisolated static func applyMigrationV2(on db: OpaquePointer) throws {
        try WorkspaceSQLite.inTransaction(on: db) {
            try WorkspaceSQLite.exec(schemaV2SQL, on: db)
            let stmt = try WorkspaceSQLite.prepare(
                "INSERT OR IGNORE INTO schema_version (version, name, applied_at) VALUES (?, ?, ?)",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(2, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(migrationV2Name, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(Date(), at: 3, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
            try WorkspaceSQLite.exec("PRAGMA user_version = 2;", on: db)
        }
    }

    private nonisolated static let schemaV2SQL = """
    CREATE TABLE IF NOT EXISTS diff_comments (
      id TEXT PRIMARY KEY,
      workspace_id TEXT NOT NULL,
      file_path TEXT NOT NULL,
      side TEXT NOT NULL CHECK(side IN ('old','new')),
      start_line INTEGER NOT NULL CHECK(start_line >= 0),
      end_line INTEGER NOT NULL CHECK(end_line >= start_line),
      anchor_text TEXT NOT NULL DEFAULT '',
      body TEXT NOT NULL,
      status TEXT NOT NULL CHECK(status IN ('open','sent_to_agent','resolved')),
      replies_json TEXT NOT NULL DEFAULT '[]',
      created_at_ms INTEGER NOT NULL,
      updated_at_ms INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_diff_comments_ws_status_file
      ON diff_comments(workspace_id, status, file_path);

    CREATE TABLE IF NOT EXISTS trusted_configs (
      repo_key TEXT PRIMARY KEY,
      config_sha256 TEXT NOT NULL,
      trusted_at_ms INTEGER NOT NULL,
      summary TEXT NOT NULL DEFAULT ''
    );
    """

    // MARK: - Diff Comments CRUD

    public func upsertDiffComment(_ comment: WorkspaceDiffCommentRecord) async throws {
        try WorkspaceSQLite.requireNonEmpty(comment.id, field: "diffComment.id")
        try WorkspaceSQLite.requireNonEmpty(comment.workspaceID, field: "diffComment.workspaceID")
        try WorkspaceSQLite.requireNonEmpty(comment.filePath, field: "diffComment.filePath")
        try WorkspaceSQLite.requireNonEmpty(comment.body, field: "diffComment.body")
        guard comment.filePath.utf8.count <= Self.maxDiffCommentFilePathBytes else {
            throw WorkspaceStoreError.invalidInput("diffComment.filePath exceeds max length")
        }
        guard comment.body.unicodeScalars.count <= Self.maxDiffCommentBodyScalars else {
            throw WorkspaceStoreError.invalidInput("diffComment.body exceeds max length")
        }
        guard comment.anchorText.unicodeScalars.count <= Self.maxDiffCommentAnchorScalars else {
            throw WorkspaceStoreError.invalidInput("diffComment.anchorText exceeds max length")
        }
        guard comment.replies.count <= Self.maxRepliesPerDiffComment else {
            throw WorkspaceStoreError.invalidInput("diffComment.replies exceeds max count")
        }
        for reply in comment.replies { try Self.validateReply(reply) }
        guard comment.startLine >= 0, comment.endLine >= comment.startLine else {
            throw WorkspaceStoreError.invalidInput("diffComment line range is invalid")
        }
        let repliesJSON = try Self.encodeReplies(comment.replies)
        try await box.execute { db in
            let sql = """
            INSERT INTO diff_comments (
              id, workspace_id, file_path, side, start_line, end_line,
              anchor_text, body, status, replies_json, created_at_ms, updated_at_ms
            ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET
              workspace_id=excluded.workspace_id,
              file_path=excluded.file_path,
              side=excluded.side,
              start_line=excluded.start_line,
              end_line=excluded.end_line,
              anchor_text=excluded.anchor_text,
              body=excluded.body,
              status=excluded.status,
              replies_json=excluded.replies_json,
              updated_at_ms=excluded.updated_at_ms
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(comment.id, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(comment.workspaceID, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(comment.filePath, at: 3, to: stmt, db: db)
            try WorkspaceSQLite.bind(comment.side.rawValue, at: 4, to: stmt, db: db)
            try WorkspaceSQLite.bind(comment.startLine, at: 5, to: stmt, db: db)
            try WorkspaceSQLite.bind(comment.endLine, at: 6, to: stmt, db: db)
            try WorkspaceSQLite.bind(comment.anchorText, at: 7, to: stmt, db: db)
            try WorkspaceSQLite.bind(comment.body, at: 8, to: stmt, db: db)
            try WorkspaceSQLite.bind(comment.status.rawValue, at: 9, to: stmt, db: db)
            try WorkspaceSQLite.bind(repliesJSON, at: 10, to: stmt, db: db)
            try WorkspaceSQLite.bind(comment.createdAtMs, at: 11, to: stmt, db: db)
            try WorkspaceSQLite.bind(comment.updatedAtMs, at: 12, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
        }
    }

    public func listDiffComments(
        workspaceID: String,
        status: WorkspaceDiffCommentStatus? = nil,
        filePath: String? = nil
    ) async throws -> [WorkspaceDiffCommentRecord] {
        try WorkspaceSQLite.requireNonEmpty(workspaceID, field: "workspaceID")
        return try await box.execute { db in
            var clauses = ["workspace_id = ?"]
            if status != nil { clauses.append("status = ?") }
            if let fp = filePath, !fp.isEmpty { clauses.append("file_path = ?") }
            let sql = """
            SELECT id, workspace_id, file_path, side, start_line, end_line,
                   anchor_text, body, status, replies_json, created_at_ms, updated_at_ms
            FROM diff_comments
            WHERE \(clauses.joined(separator: " AND "))
            ORDER BY file_path ASC, start_line ASC, created_at_ms ASC, id ASC
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            var idx: Int32 = 1
            try WorkspaceSQLite.bind(workspaceID, at: idx, to: stmt, db: db); idx += 1
            if let status {
                try WorkspaceSQLite.bind(status.rawValue, at: idx, to: stmt, db: db); idx += 1
            }
            if let fp = filePath, !fp.isEmpty {
                try WorkspaceSQLite.bind(fp, at: idx, to: stmt, db: db)
            }
            var out: [WorkspaceDiffCommentRecord] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
                out.append(Self.readDiffComment(stmt))
            }
            return out
        }
    }

    @discardableResult
    public func appendDiffCommentReply(
        id: String,
        reply: WorkspaceDiffCommentReply,
        markResolved: Bool = false,
        updatedAtMs: Int64? = nil
    ) async throws -> WorkspaceDiffCommentRecord? {
        try WorkspaceSQLite.requireNonEmpty(id, field: "diffComment.id")
        try Self.validateReply(reply)
        let nextUpdated = updatedAtMs ?? reply.createdAtUnixMs
        return try await box.execute { db in
            try WorkspaceSQLite.inTransaction(on: db) {
                let sel = try WorkspaceSQLite.prepare(
                    """
                    SELECT id, workspace_id, file_path, side, start_line, end_line,
                           anchor_text, body, status, replies_json, created_at_ms, updated_at_ms
                    FROM diff_comments WHERE id = ?
                    """,
                    on: db
                )
                defer { sqlite3_finalize(sel) }
                try WorkspaceSQLite.bind(id, at: 1, to: sel, db: db)
                let stepCode = sqlite3_step(sel)
                if stepCode == SQLITE_DONE { return nil }
                guard stepCode == SQLITE_ROW else {
                    throw WorkspaceSQLite.mapError(code: stepCode, db: db)
                }
                var record = Self.readDiffComment(sel)
                if !record.replies.contains(where: { $0.id == reply.id }) {
                    guard record.replies.count < Self.maxRepliesPerDiffComment else {
                        throw WorkspaceStoreError.invalidInput("diffComment.replies exceeds max count")
                    }
                    record.replies.append(reply)
                }
                if markResolved {
                    record.status = .resolved
                }
                record.updatedAtMs = max(record.updatedAtMs, nextUpdated)
                let encoded = try Self.encodeReplies(record.replies)
                let upd = try WorkspaceSQLite.prepare(
                    "UPDATE diff_comments SET replies_json = ?, status = ?, updated_at_ms = ? WHERE id = ?",
                    on: db
                )
                defer { sqlite3_finalize(upd) }
                try WorkspaceSQLite.bind(encoded, at: 1, to: upd, db: db)
                try WorkspaceSQLite.bind(record.status.rawValue, at: 2, to: upd, db: db)
                try WorkspaceSQLite.bind(record.updatedAtMs, at: 3, to: upd, db: db)
                try WorkspaceSQLite.bind(id, at: 4, to: upd, db: db)
                try WorkspaceSQLite.stepDone(upd, on: db)
                return record
            }
        }
    }

    @discardableResult
    public func updateDiffCommentStatus(
        ids: [String],
        status: WorkspaceDiffCommentStatus,
        updatedAtMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000)
    ) async throws -> Int {
        let unique = Array(Set(ids.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }))
        guard !unique.isEmpty else { return 0 }
        return try await box.execute { db in
            try WorkspaceSQLite.inTransaction(on: db) {
                let stmt = try WorkspaceSQLite.prepare(
                    "UPDATE diff_comments SET status = ?, updated_at_ms = ? WHERE id = ?",
                    on: db
                )
                defer { sqlite3_finalize(stmt) }
                var changed = 0
                for commentID in unique {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    try WorkspaceSQLite.bind(status.rawValue, at: 1, to: stmt, db: db)
                    try WorkspaceSQLite.bind(updatedAtMs, at: 2, to: stmt, db: db)
                    try WorkspaceSQLite.bind(commentID, at: 3, to: stmt, db: db)
                    try WorkspaceSQLite.stepDone(stmt, on: db)
                    changed += Int(sqlite3_changes(db))
                }
                return changed
            }
        }
    }

    @discardableResult
    public func deleteDiffComment(id: String) async throws -> Bool {
        try WorkspaceSQLite.requireNonEmpty(id, field: "diffComment.id")
        return try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare("DELETE FROM diff_comments WHERE id = ?", on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(id, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
            return sqlite3_changes(db) > 0
        }
    }

    private nonisolated static func validateReply(_ reply: WorkspaceDiffCommentReply) throws {
        try WorkspaceSQLite.requireNonEmpty(reply.id, field: "reply.id")
        try WorkspaceSQLite.requireNonEmpty(reply.body, field: "reply.body")
        guard reply.author.unicodeScalars.count <= maxDiffCommentAuthorScalars else {
            throw WorkspaceStoreError.invalidInput("reply.author exceeds max length")
        }
        guard reply.body.unicodeScalars.count <= maxDiffCommentBodyScalars else {
            throw WorkspaceStoreError.invalidInput("reply.body exceeds max length")
        }
    }

    private nonisolated static func encodeReplies(_ replies: [WorkspaceDiffCommentReply]) throws -> String {
        guard replies.count <= maxRepliesPerDiffComment else {
            throw WorkspaceStoreError.invalidInput("diffComment.replies exceeds max count")
        }
        let data = try JSONEncoder().encode(replies)
        guard data.count <= maxRepliesJSONBytes else {
            throw WorkspaceStoreError.invalidInput("diffComment.replies_json exceeds max bytes")
        }
        return String(decoding: data, as: UTF8.self)
    }

    private nonisolated static func decodeReplies(_ raw: String) -> [WorkspaceDiffCommentReply] {
        guard !raw.isEmpty, raw.utf8.count <= maxRepliesJSONBytes,
              let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode([WorkspaceDiffCommentReply].self, from: data),
              decoded.count <= maxRepliesPerDiffComment else {
            return []
        }
        return decoded
    }

    private nonisolated static func readDiffComment(_ s: OpaquePointer) -> WorkspaceDiffCommentRecord {
        WorkspaceDiffCommentRecord(
            id: WorkspaceSQLite.string(s, 0),
            workspaceID: WorkspaceSQLite.string(s, 1),
            filePath: WorkspaceSQLite.string(s, 2),
            side: WorkspaceDiffCommentSide(rawValue: WorkspaceSQLite.string(s, 3)) ?? .new,
            startLine: Int(sqlite3_column_int64(s, 4)),
            endLine: Int(sqlite3_column_int64(s, 5)),
            anchorText: WorkspaceSQLite.string(s, 6),
            body: WorkspaceSQLite.string(s, 7),
            status: WorkspaceDiffCommentStatus(rawValue: WorkspaceSQLite.string(s, 8)) ?? .open,
            replies: decodeReplies(WorkspaceSQLite.string(s, 9)),
            createdAtMs: sqlite3_column_int64(s, 10),
            updatedAtMs: sqlite3_column_int64(s, 11)
        )
    }
}
