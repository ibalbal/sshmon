import Foundation
import SQLite3

extension WorkspaceStore {
    // MARK: - Approvals (Canonical ApprovalEnvelope)

    public func upsertApproval(_ record: WorkspaceApprovalRecord) async throws {
        try WorkspaceSQLite.requireNonEmpty(record.approvalID, field: "approval.approvalID")
        try WorkspaceSQLite.requireNonEmpty(record.sessionID, field: "approval.sessionID")
        try await box.execute { db in
            let sql = """
            INSERT INTO approvals (
              approval_id, session_id, workspace_id, nonce, tool_name, tool_category,
              risk_tier, policy_action, policy_rule_id, command_preview, status,
              decision_source, decision_signature, expires_at, resolved_at, created_at, updated_at
            ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(approval_id) DO UPDATE SET
              session_id=excluded.session_id, workspace_id=excluded.workspace_id,
              nonce=excluded.nonce, tool_name=excluded.tool_name, tool_category=excluded.tool_category,
              risk_tier=excluded.risk_tier, policy_action=excluded.policy_action,
              policy_rule_id=excluded.policy_rule_id, command_preview=excluded.command_preview,
              status=excluded.status, decision_source=excluded.decision_source,
              decision_signature=excluded.decision_signature, expires_at=excluded.expires_at,
              resolved_at=excluded.resolved_at, updated_at=excluded.updated_at
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(record.approvalID, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.sessionID, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.workspaceID, at: 3, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.nonce, at: 4, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.toolName, at: 5, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.toolCategory, at: 6, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.riskTier.rawValue, at: 7, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.policyAction.rawValue, at: 8, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.policyRuleID, at: 9, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.commandPreview, at: 10, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.status.rawValue, at: 11, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.decisionSource, at: 12, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.decisionSignature, at: 13, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.expiresAt, at: 14, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.resolvedAt, at: 15, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.createdAt, at: 16, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.updatedAt, at: 17, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
        }
    }

    public func approval(id approvalID: String) async throws -> WorkspaceApprovalRecord? {
        try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare(
                "SELECT approval_id,session_id,workspace_id,nonce,tool_name,tool_category,risk_tier,policy_action,policy_rule_id,command_preview,status,decision_source,decision_signature,expires_at,resolved_at,created_at,updated_at FROM approvals WHERE approval_id=?",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(approvalID, at: 1, to: stmt, db: db)
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { return nil }
            guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
            return Self.readApproval(stmt)
        }
    }

    public func listApprovals(
        sessionID: String? = nil,
        status: WorkspaceApprovalStatus? = nil,
        limit: Int = 200
    ) async throws -> [WorkspaceApprovalRecord] {
        try WorkspaceSQLite.validateLimit(limit)
        return try await box.execute { db in
            var clauses: [String] = []
            if sessionID != nil { clauses.append("session_id=?") }
            if status != nil { clauses.append("status=?") }
            let whereSQL = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
            let sql = "SELECT approval_id,session_id,workspace_id,nonce,tool_name,tool_category,risk_tier,policy_action,policy_rule_id,command_preview,status,decision_source,decision_signature,expires_at,resolved_at,created_at,updated_at FROM approvals\(whereSQL) ORDER BY created_at DESC LIMIT ?"
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            var idx: Int32 = 1
            if let sessionID { try WorkspaceSQLite.bind(sessionID, at: idx, to: stmt, db: db); idx += 1 }
            if let status { try WorkspaceSQLite.bind(status.rawValue, at: idx, to: stmt, db: db); idx += 1 }
            try WorkspaceSQLite.bind(limit, at: idx, to: stmt, db: db)
            var out: [WorkspaceApprovalRecord] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
                out.append(Self.readApproval(stmt))
            }
            return out
        }
    }

    /// Atomically resolves a `pending`, non-expired approval. Returns `false` if already resolved, missing, or expired.
    @discardableResult
    public func resolveApproval(
        id approvalID: String,
        status: WorkspaceApprovalStatus,
        decisionSource: String,
        policyRuleID: String? = nil,
        decisionSignature: Data? = nil,
        now: Date = Date()
    ) async throws -> Bool {
        guard status != .pending else {
            throw WorkspaceStoreError.invalidInput("resolution status cannot be pending")
        }
        return try await box.execute { db in
            try WorkspaceSQLite.inTransaction(on: db) {
                let stmt = try WorkspaceSQLite.prepare("""
                    UPDATE approvals
                    SET status=?, decision_source=?, policy_rule_id=COALESCE(?, policy_rule_id),
                        decision_signature=COALESCE(?, decision_signature),
                        resolved_at=?, updated_at=?
                    WHERE approval_id=? AND status='pending' AND expires_at > ?
                    """, on: db)
                defer { sqlite3_finalize(stmt) }
                try WorkspaceSQLite.bind(status.rawValue, at: 1, to: stmt, db: db)
                try WorkspaceSQLite.bind(decisionSource, at: 2, to: stmt, db: db)
                try WorkspaceSQLite.bind(policyRuleID, at: 3, to: stmt, db: db)
                try WorkspaceSQLite.bind(decisionSignature, at: 4, to: stmt, db: db)
                try WorkspaceSQLite.bind(now, at: 5, to: stmt, db: db)
                try WorkspaceSQLite.bind(now, at: 6, to: stmt, db: db)
                try WorkspaceSQLite.bind(approvalID, at: 7, to: stmt, db: db)
                try WorkspaceSQLite.bind(now, at: 8, to: stmt, db: db)
                try WorkspaceSQLite.stepDone(stmt, on: db)
                return sqlite3_changes(db) > 0
            }
        }
    }

    /// Transitions overdue `pending` approvals to `.expired` (`decision_source = "timeout_deny"`).
    @discardableResult
    public func expirePendingApprovals(now: Date = Date()) async throws -> Int {
        try await box.execute { db in
            try Self.expirePendingApprovalsLocked(on: db, now: now)
        }
    }

    // MARK: - Events (Canonical AgentEvent Log with Idempotent Dedup)

    /// Idempotently appends an event (deduplicating on `event_id` and `(session_id, seq)` via
    /// `ON CONFLICT DO NOTHING` while still enforcing foreign-key and check constraints).
    /// Returns `true` if inserted, `false` if deduplicated.
    @discardableResult
    public func appendEvent(_ record: WorkspaceEventRecord) async throws -> Bool {
        try await appendEvents([record]) == 1
    }

    /// Transactionally appends events with idempotent deduplication, returning count of newly inserted rows.
    @discardableResult
    public func appendEvents(_ records: [WorkspaceEventRecord]) async throws -> Int {
        guard records.count <= 4_096 else {
            throw WorkspaceStoreError.invalidInput("event batch exceeds 4096 rows")
        }
        guard !records.isEmpty else { return 0 }
        for record in records {
            try WorkspaceSQLite.requireNonEmpty(record.eventID, field: "event.eventID")
            try WorkspaceSQLite.requireNonEmpty(record.eventType, field: "event.eventType")
            try WorkspaceSQLite.requireNonEmpty(record.sessionID, field: "event.sessionID")
            try WorkspaceSQLite.requireNonEmpty(record.nodeID, field: "event.nodeID")
            guard record.seq >= 0 else {
                throw WorkspaceStoreError.invalidInput("event.seq must be >= 0")
            }
        }
        return try await box.execute { db in
            try WorkspaceSQLite.inTransaction(on: db) {
                let sql = """
                INSERT INTO events (
                  event_id, seq, protocol_version, event_type, session_id, workspace_id,
                  node_id, agent_kind, source, summary_redacted, approval_id, payload_json, occurred_at
                ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)
                ON CONFLICT DO NOTHING
                """
                let stmt = try WorkspaceSQLite.prepare(sql, on: db)
                defer { sqlite3_finalize(stmt) }
                var inserted = 0
                for record in records {
                    sqlite3_reset(stmt)
                    sqlite3_clear_bindings(stmt)
                    try WorkspaceSQLite.bind(record.eventID, at: 1, to: stmt, db: db)
                    try WorkspaceSQLite.bind(record.seq, at: 2, to: stmt, db: db)
                    try WorkspaceSQLite.bind(record.protocolVersion, at: 3, to: stmt, db: db)
                    try WorkspaceSQLite.bind(record.eventType, at: 4, to: stmt, db: db)
                    try WorkspaceSQLite.bind(record.sessionID, at: 5, to: stmt, db: db)
                    try WorkspaceSQLite.bind(record.workspaceID, at: 6, to: stmt, db: db)
                    try WorkspaceSQLite.bind(record.nodeID, at: 7, to: stmt, db: db)
                    try WorkspaceSQLite.bind(record.agentKind.rawValue, at: 8, to: stmt, db: db)
                    try WorkspaceSQLite.bind(record.source, at: 9, to: stmt, db: db)
                    try WorkspaceSQLite.bind(record.summaryRedacted, at: 10, to: stmt, db: db)
                    try WorkspaceSQLite.bind(record.approvalID, at: 11, to: stmt, db: db)
                    try WorkspaceSQLite.bind(record.payloadJSON, at: 12, to: stmt, db: db)
                    try WorkspaceSQLite.bind(record.occurredAt, at: 13, to: stmt, db: db)
                    try WorkspaceSQLite.stepDone(stmt, on: db)
                    if sqlite3_changes(db) > 0 { inserted += 1 }
                }
                return inserted
            }
        }
    }

    public func listEvents(
        sessionID: String,
        afterSeq: Int64 = -1,
        limit: Int = 500
    ) async throws -> [WorkspaceEventRecord] {
        try WorkspaceSQLite.validateLimit(limit)
        return try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare(
                "SELECT event_id,seq,protocol_version,event_type,session_id,workspace_id,node_id,agent_kind,source,summary_redacted,approval_id,payload_json,occurred_at FROM events WHERE session_id=? AND seq>? ORDER BY seq ASC LIMIT ?",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(sessionID, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(afterSeq, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(limit, at: 3, to: stmt, db: db)
            var out: [WorkspaceEventRecord] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
                out.append(Self.readEvent(stmt))
            }
            return out
        }
    }

    public func latestEventSeq(sessionID: String) async throws -> Int64? {
        try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare("SELECT MAX(seq) FROM events WHERE session_id=?", on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(sessionID, at: 1, to: stmt, db: db)
            guard sqlite3_step(stmt) == SQLITE_ROW, sqlite3_column_type(stmt, 0) != SQLITE_NULL else {
                return nil
            }
            return sqlite3_column_int64(stmt, 0)
        }
    }

    nonisolated static func expirePendingApprovalsLocked(on db: OpaquePointer, now: Date) throws -> Int {
        let stmt = try WorkspaceSQLite.prepare("""
            UPDATE approvals
            SET status='expired', decision_source='timeout_deny', resolved_at=?, updated_at=?
            WHERE status='pending' AND expires_at <= ?
            """, on: db)
        defer { sqlite3_finalize(stmt) }
        try WorkspaceSQLite.bind(now, at: 1, to: stmt, db: db)
        try WorkspaceSQLite.bind(now, at: 2, to: stmt, db: db)
        try WorkspaceSQLite.bind(now, at: 3, to: stmt, db: db)
        try WorkspaceSQLite.stepDone(stmt, on: db)
        return Int(sqlite3_changes(db))
    }

    private nonisolated static func readApproval(_ s: OpaquePointer) -> WorkspaceApprovalRecord {
        WorkspaceApprovalRecord(
            approvalID: WorkspaceSQLite.string(s, 0),
            sessionID: WorkspaceSQLite.string(s, 1),
            workspaceID: WorkspaceSQLite.optionalString(s, 2),
            nonce: WorkspaceSQLite.string(s, 3),
            toolName: WorkspaceSQLite.string(s, 4),
            toolCategory: WorkspaceSQLite.string(s, 5),
            riskTier: WorkspaceRiskTier(rawValue: WorkspaceSQLite.string(s, 6)) ?? .high,
            policyAction: WorkspacePolicyAction(rawValue: WorkspaceSQLite.string(s, 7)) ?? .ask,
            policyRuleID: WorkspaceSQLite.optionalString(s, 8),
            commandPreview: WorkspaceSQLite.string(s, 9),
            status: WorkspaceApprovalStatus(rawValue: WorkspaceSQLite.string(s, 10)) ?? .pending,
            decisionSource: WorkspaceSQLite.optionalString(s, 11),
            decisionSignature: WorkspaceSQLite.optionalData(s, 12),
            expiresAt: WorkspaceSQLite.date(s, 13),
            resolvedAt: WorkspaceSQLite.optionalDate(s, 14),
            createdAt: WorkspaceSQLite.date(s, 15),
            updatedAt: WorkspaceSQLite.date(s, 16)
        )
    }

    private nonisolated static func readEvent(_ s: OpaquePointer) -> WorkspaceEventRecord {
        WorkspaceEventRecord(
            eventID: WorkspaceSQLite.string(s, 0),
            seq: sqlite3_column_int64(s, 1),
            protocolVersion: Int(sqlite3_column_int(s, 2)),
            eventType: WorkspaceSQLite.string(s, 3),
            sessionID: WorkspaceSQLite.string(s, 4),
            workspaceID: WorkspaceSQLite.optionalString(s, 5),
            nodeID: WorkspaceSQLite.string(s, 6),
            agentKind: WorkspaceAgentKind(rawValue: WorkspaceSQLite.string(s, 7)) ?? .none,
            source: WorkspaceSQLite.string(s, 8),
            summaryRedacted: WorkspaceSQLite.string(s, 9),
            approvalID: WorkspaceSQLite.optionalString(s, 10),
            payloadJSON: WorkspaceSQLite.optionalString(s, 11),
            occurredAt: WorkspaceSQLite.date(s, 12)
        )
    }
}
