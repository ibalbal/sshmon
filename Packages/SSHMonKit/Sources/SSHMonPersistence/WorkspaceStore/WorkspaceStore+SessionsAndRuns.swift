import Foundation
import SQLite3

extension WorkspaceStore {
    // MARK: - Sessions (Unified Native PTY ± Agent)

    public func upsertSession(_ record: WorkspaceSessionRecord) async throws {
        try WorkspaceSQLite.requireNonEmpty(record.id, field: "session.id")
        try WorkspaceSQLite.requireNonEmpty(record.ptySessionID, field: "session.ptySessionID")
        try WorkspaceSQLite.requireNonEmpty(record.nodeID, field: "session.nodeID")
        guard record.receivedBytes <= UInt64(Int64.max) else {
            throw WorkspaceStoreError.invalidInput("receivedBytes exceeds Int64.max")
        }
        try await box.execute { db in
            let sql = """
            INSERT INTO sessions (
              id, pty_session_id, workspace_id, node_id, title, cwd, agent_kind, integration_tier,
              turn_state, conn_state, tmux_locator, received_bytes, ring_capacity_bytes,
              exit_code, detached_at, created_at, updated_at
            ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET
              pty_session_id=excluded.pty_session_id, workspace_id=excluded.workspace_id,
              node_id=excluded.node_id, title=excluded.title, cwd=excluded.cwd,
              agent_kind=excluded.agent_kind, integration_tier=excluded.integration_tier,
              turn_state=excluded.turn_state, conn_state=excluded.conn_state,
              tmux_locator=excluded.tmux_locator, received_bytes=excluded.received_bytes,
              ring_capacity_bytes=excluded.ring_capacity_bytes, exit_code=excluded.exit_code,
              detached_at=excluded.detached_at, updated_at=excluded.updated_at
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(record.id, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.ptySessionID, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.workspaceID, at: 3, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.nodeID, at: 4, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.title, at: 5, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.cwd, at: 6, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.agentKind.rawValue, at: 7, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.integrationTier.rawValue, at: 8, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.turnState.rawValue, at: 9, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.connState.rawValue, at: 10, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.tmuxLocator, at: 11, to: stmt, db: db)
            try WorkspaceSQLite.bind(Int64(record.receivedBytes), at: 12, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.ringCapacityBytes, at: 13, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.exitCode, at: 14, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.detachedAt, at: 15, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.createdAt, at: 16, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.updatedAt, at: 17, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
        }
    }

    public func session(byPTYSessionID ptySessionID: String) async throws -> WorkspaceSessionRecord? {
        try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare(
                "SELECT id,pty_session_id,workspace_id,node_id,title,cwd,agent_kind,integration_tier,turn_state,conn_state,tmux_locator,received_bytes,ring_capacity_bytes,exit_code,detached_at,created_at,updated_at FROM sessions WHERE pty_session_id=?",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(ptySessionID, at: 1, to: stmt, db: db)
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { return nil }
            guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
            return Self.readSession(stmt)
        }
    }

    public func listSessions(nodeID: String? = nil, workspaceID: String? = nil) async throws -> [WorkspaceSessionRecord] {
        try await box.execute { db in
            var clauses: [String] = []
            if nodeID != nil { clauses.append("node_id=?") }
            if workspaceID != nil { clauses.append("workspace_id=?") }
            let whereSQL = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
            let sql = "SELECT id,pty_session_id,workspace_id,node_id,title,cwd,agent_kind,integration_tier,turn_state,conn_state,tmux_locator,received_bytes,ring_capacity_bytes,exit_code,detached_at,created_at,updated_at FROM sessions\(whereSQL) ORDER BY updated_at DESC"
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            var idx: Int32 = 1
            if let nodeID { try WorkspaceSQLite.bind(nodeID, at: idx, to: stmt, db: db); idx += 1 }
            if let workspaceID { try WorkspaceSQLite.bind(workspaceID, at: idx, to: stmt, db: db) }
            var out: [WorkspaceSessionRecord] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
                out.append(Self.readSession(stmt))
            }
            return out
        }
    }

    /// Updates only connection state (preserving last `turn_state` per Section 4.2 orthogonal state rules).
    @discardableResult
    public func updateSessionConnectionState(
        id: String,
        connState: WorkspaceConnectionState,
        receivedBytes: UInt64? = nil,
        detachedAt: Date? = nil,
        exitCode: Int? = nil,
        now: Date = Date()
    ) async throws -> Bool {
        if let receivedBytes, receivedBytes > UInt64(Int64.max) {
            throw WorkspaceStoreError.invalidInput("receivedBytes exceeds Int64.max")
        }
        return try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare(
                "UPDATE sessions SET conn_state=?, received_bytes=COALESCE(?, received_bytes), detached_at=?, exit_code=COALESCE(?, exit_code), updated_at=? WHERE id=?",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(connState.rawValue, at: 1, to: stmt, db: db)
            if let receivedBytes {
                try WorkspaceSQLite.bind(Int64(receivedBytes), at: 2, to: stmt, db: db)
            } else {
                try WorkspaceSQLite.bind(nil as Int?, at: 2, to: stmt, db: db)
            }
            try WorkspaceSQLite.bind(detachedAt, at: 3, to: stmt, db: db)
            try WorkspaceSQLite.bind(exitCode, at: 4, to: stmt, db: db)
            try WorkspaceSQLite.bind(now, at: 5, to: stmt, db: db)
            try WorkspaceSQLite.bind(id, at: 6, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
            return sqlite3_changes(db) > 0
        }
    }

    @discardableResult
    public func updateSessionTurnState(
        id: String,
        agentKind: WorkspaceAgentKind? = nil,
        integrationTier: WorkspaceIntegrationTier? = nil,
        turnState: WorkspaceTurnState,
        now: Date = Date()
    ) async throws -> Bool {
        try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare(
                "UPDATE sessions SET agent_kind=COALESCE(?, agent_kind), integration_tier=COALESCE(?, integration_tier), turn_state=?, updated_at=? WHERE id=?",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(agentKind?.rawValue, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(integrationTier?.rawValue, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(turnState.rawValue, at: 3, to: stmt, db: db)
            try WorkspaceSQLite.bind(now, at: 4, to: stmt, db: db)
            try WorkspaceSQLite.bind(id, at: 5, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
            return sqlite3_changes(db) > 0
        }
    }

    @discardableResult
    public func deleteSession(id: String) async throws -> Bool {
        try await deleteByID(table: "sessions", column: "id", value: id)
    }

    // MARK: - Runs (Autopilot)

    public func upsertRun(_ record: WorkspaceRunRecord) async throws {
        try WorkspaceSQLite.requireNonEmpty(record.id, field: "run.id")
        try WorkspaceSQLite.requireNonEmpty(record.goalPrompt, field: "run.goalPrompt")
        try await box.execute { db in
            let sql = """
            INSERT INTO runs (
              id, coordinator_workspace_id, title, goal_prompt, strategy, plan_json,
              status, summary, auto_start, created_at, updated_at
            ) VALUES (?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET
              coordinator_workspace_id=excluded.coordinator_workspace_id, title=excluded.title,
              goal_prompt=excluded.goal_prompt, strategy=excluded.strategy, plan_json=excluded.plan_json,
              status=excluded.status, summary=excluded.summary, auto_start=excluded.auto_start,
              updated_at=excluded.updated_at
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(record.id, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.coordinatorWorkspaceID, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.title, at: 3, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.goalPrompt, at: 4, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.strategy, at: 5, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.planJSON, at: 6, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.status.rawValue, at: 7, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.summary, at: 8, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.autoStart, at: 9, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.createdAt, at: 10, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.updatedAt, at: 11, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
        }
    }

    public func listRuns(status: WorkspaceRunStatus? = nil, limit: Int = 200) async throws -> [WorkspaceRunRecord] {
        try WorkspaceSQLite.validateLimit(limit)
        return try await box.execute { db in
            let sql = status == nil
                ? "SELECT id,coordinator_workspace_id,title,goal_prompt,strategy,plan_json,status,summary,auto_start,created_at,updated_at FROM runs ORDER BY updated_at DESC LIMIT ?"
                : "SELECT id,coordinator_workspace_id,title,goal_prompt,strategy,plan_json,status,summary,auto_start,created_at,updated_at FROM runs WHERE status=? ORDER BY updated_at DESC LIMIT ?"
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            if let status {
                try WorkspaceSQLite.bind(status.rawValue, at: 1, to: stmt, db: db)
                try WorkspaceSQLite.bind(limit, at: 2, to: stmt, db: db)
            } else {
                try WorkspaceSQLite.bind(limit, at: 1, to: stmt, db: db)
            }
            var out: [WorkspaceRunRecord] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
                out.append(Self.readRun(stmt))
            }
            return out
        }
    }

    @discardableResult
    public func deleteRun(id: String) async throws -> Bool {
        try await deleteByID(table: "runs", column: "id", value: id)
    }

    func deleteByID(table: String, column: String, value: String) async throws -> Bool {
        try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare("DELETE FROM \(table) WHERE \(column)=?", on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(value, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
            return sqlite3_changes(db) > 0
        }
    }

    private nonisolated static func readSession(_ s: OpaquePointer) -> WorkspaceSessionRecord {
        WorkspaceSessionRecord(
            id: WorkspaceSQLite.string(s, 0),
            ptySessionID: WorkspaceSQLite.string(s, 1),
            workspaceID: WorkspaceSQLite.optionalString(s, 2),
            nodeID: WorkspaceSQLite.string(s, 3),
            title: WorkspaceSQLite.string(s, 4),
            cwd: WorkspaceSQLite.string(s, 5),
            agentKind: WorkspaceAgentKind(rawValue: WorkspaceSQLite.string(s, 6)) ?? .none,
            integrationTier: WorkspaceIntegrationTier(rawValue: WorkspaceSQLite.string(s, 7)) ?? .raw,
            turnState: WorkspaceTurnState(rawValue: WorkspaceSQLite.string(s, 8)) ?? .none,
            connState: WorkspaceConnectionState(rawValue: WorkspaceSQLite.string(s, 9)) ?? .attached,
            tmuxLocator: WorkspaceSQLite.optionalString(s, 10),
            receivedBytes: UInt64(max(0, sqlite3_column_int64(s, 11))),
            ringCapacityBytes: Int(sqlite3_column_int(s, 12)),
            exitCode: WorkspaceSQLite.optionalInt(s, 13),
            detachedAt: WorkspaceSQLite.optionalDate(s, 14),
            createdAt: WorkspaceSQLite.date(s, 15),
            updatedAt: WorkspaceSQLite.date(s, 16)
        )
    }

    private nonisolated static func readRun(_ s: OpaquePointer) -> WorkspaceRunRecord {
        WorkspaceRunRecord(
            id: WorkspaceSQLite.string(s, 0),
            coordinatorWorkspaceID: WorkspaceSQLite.optionalString(s, 1),
            title: WorkspaceSQLite.string(s, 2),
            goalPrompt: WorkspaceSQLite.string(s, 3),
            strategy: WorkspaceSQLite.string(s, 4),
            planJSON: WorkspaceSQLite.string(s, 5),
            status: WorkspaceRunStatus(rawValue: WorkspaceSQLite.string(s, 6)) ?? .planning,
            summary: WorkspaceSQLite.string(s, 7),
            autoStart: sqlite3_column_int(s, 8) != 0,
            createdAt: WorkspaceSQLite.date(s, 9),
            updatedAt: WorkspaceSQLite.date(s, 10)
        )
    }
}
