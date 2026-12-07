import Foundation
import SQLite3

extension WorkspaceStore {
    static let migrationV3Name = "v3_orchestration_dag_gates_aiops"
    public static let maxOrchestrationPayloadBytes = 512 * 1_024
    public static let defaultAIOpsCooldownMs: Int64 = 1_800_000

    nonisolated static func applyMigrationV3(on db: OpaquePointer) throws {
        try WorkspaceSQLite.inTransaction(on: db) {
            try WorkspaceSQLite.exec(schemaV3SQL, on: db)
            let stmt = try WorkspaceSQLite.prepare(
                "INSERT OR IGNORE INTO schema_version (version, name, applied_at) VALUES (?, ?, ?)",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(3, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(migrationV3Name, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(Date(), at: 3, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
            try WorkspaceSQLite.exec("PRAGMA user_version = 3;", on: db)
        }
    }

    private nonisolated static let schemaV3SQL = """
    CREATE TABLE IF NOT EXISTS dag_runs (
      id TEXT PRIMARY KEY,
      goal TEXT NOT NULL,
      strategy TEXT NOT NULL CHECK(strategy IN ('autopilot','dag','race')),
      status TEXT NOT NULL,
      payload_json TEXT NOT NULL,
      created_at_ms INTEGER NOT NULL,
      updated_at_ms INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_dag_runs_updated_at ON dag_runs(updated_at_ms DESC);
    CREATE INDEX IF NOT EXISTS idx_dag_runs_status ON dag_runs(status, updated_at_ms DESC);

    CREATE TABLE IF NOT EXISTS decision_gates (
      id TEXT PRIMARY KEY,
      run_id TEXT NOT NULL,
      status TEXT NOT NULL CHECK(status IN ('pending','approved','rejected','expired')),
      nonce TEXT NOT NULL,
      expires_at_ms INTEGER NOT NULL,
      payload_json TEXT NOT NULL,
      updated_at_ms INTEGER NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_decision_gates_status_expires
      ON decision_gates(status, expires_at_ms ASC);
    CREATE INDEX IF NOT EXISTS idx_decision_gates_run ON decision_gates(run_id, updated_at_ms DESC);

    CREATE TABLE IF NOT EXISTS aiops_incidents (
      id TEXT PRIMARY KEY,
      node_id TEXT NOT NULL,
      metric_kind TEXT NOT NULL,
      incident_key TEXT NOT NULL,
      deduplicated INTEGER NOT NULL DEFAULT 0 CHECK(deduplicated IN (0,1)),
      created_at_ms INTEGER NOT NULL,
      payload_json TEXT NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_aiops_incidents_node_metric_created
      ON aiops_incidents(node_id, metric_kind, created_at_ms);
    """

    // MARK: - DAG Runs (`dag_runs`)

    public func upsertDAGRun(_ run: WorkspaceDAGRunRecord) async throws {
        try WorkspaceSQLite.requireNonEmpty(run.id, field: "dagRun.id")
        try WorkspaceSQLite.requireNonEmpty(run.goal, field: "dagRun.goal")
        try WorkspaceSQLite.requireNonEmpty(run.status, field: "dagRun.status")
        try Self.validateOrchestrationPayloadJSON(run.payloadJSON, field: "dagRun.payloadJSON")
        try await box.execute { db in
            let sql = """
            INSERT INTO dag_runs (id, goal, strategy, status, payload_json, created_at_ms, updated_at_ms)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
              goal=excluded.goal,
              strategy=excluded.strategy,
              status=excluded.status,
              payload_json=excluded.payload_json,
              updated_at_ms=excluded.updated_at_ms
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(run.id, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(run.goal, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(run.strategy.rawValue, at: 3, to: stmt, db: db)
            try WorkspaceSQLite.bind(run.status, at: 4, to: stmt, db: db)
            try WorkspaceSQLite.bind(run.payloadJSON, at: 5, to: stmt, db: db)
            try WorkspaceSQLite.bind(run.createdAtMs, at: 6, to: stmt, db: db)
            try WorkspaceSQLite.bind(run.updatedAtMs, at: 7, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
        }
    }

    public func fetchDAGRun(id: String) async throws -> WorkspaceDAGRunRecord? {
        try WorkspaceSQLite.requireNonEmpty(id, field: "dagRun.id")
        return try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare(
                "SELECT id, goal, strategy, status, payload_json, created_at_ms, updated_at_ms FROM dag_runs WHERE id = ?",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(id, at: 1, to: stmt, db: db)
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { return nil }
            guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
            return Self.readDAGRun(stmt)
        }
    }

    public func listDAGRuns(status: String? = nil, limit: Int = 100) async throws -> [WorkspaceDAGRunRecord] {
        try WorkspaceSQLite.validateLimit(limit)
        let trimmedStatus = status?.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await box.execute { db in
            let hasStatus = trimmedStatus?.isEmpty == false
            let whereClause = hasStatus ? "WHERE status = ? " : ""
            let sql = """
            SELECT id, goal, strategy, status, payload_json, created_at_ms, updated_at_ms
            FROM dag_runs \(whereClause)ORDER BY updated_at_ms DESC, id ASC LIMIT ?
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            var idx: Int32 = 1
            if hasStatus, let s = trimmedStatus {
                try WorkspaceSQLite.bind(s, at: idx, to: stmt, db: db); idx += 1
            }
            try WorkspaceSQLite.bind(limit, at: idx, to: stmt, db: db)
            var out: [WorkspaceDAGRunRecord] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
                out.append(Self.readDAGRun(stmt))
            }
            return out
        }
    }

    @discardableResult
    public func deleteDAGRun(id: String) async throws -> Bool {
        try WorkspaceSQLite.requireNonEmpty(id, field: "dagRun.id")
        return try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare("DELETE FROM dag_runs WHERE id = ?", on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(id, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
            return sqlite3_changes(db) > 0
        }
    }

    // MARK: - Decision Gates (`decision_gates`)

    public func upsertDecisionGate(_ gate: WorkspaceDecisionGateRecord) async throws {
        try WorkspaceSQLite.requireNonEmpty(gate.id, field: "decisionGate.id")
        try WorkspaceSQLite.requireNonEmpty(gate.runID, field: "decisionGate.runID")
        try WorkspaceSQLite.requireNonEmpty(gate.nonce, field: "decisionGate.nonce")
        try Self.validateOrchestrationPayloadJSON(gate.payloadJSON, field: "decisionGate.payloadJSON")
        try await box.execute { db in
            let sql = """
            INSERT INTO decision_gates (id, run_id, status, nonce, expires_at_ms, payload_json, updated_at_ms)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
              run_id=excluded.run_id,
              status=excluded.status,
              nonce=excluded.nonce,
              expires_at_ms=excluded.expires_at_ms,
              payload_json=excluded.payload_json,
              updated_at_ms=excluded.updated_at_ms
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(gate.id, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(gate.runID, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(gate.status.rawValue, at: 3, to: stmt, db: db)
            try WorkspaceSQLite.bind(gate.nonce, at: 4, to: stmt, db: db)
            try WorkspaceSQLite.bind(gate.expiresAtMs, at: 5, to: stmt, db: db)
            try WorkspaceSQLite.bind(gate.payloadJSON, at: 6, to: stmt, db: db)
            try WorkspaceSQLite.bind(gate.updatedAtMs, at: 7, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
        }
    }

    public func listPendingDecisionGates(
        runID: String? = nil,
        nowUnixMs: Int64? = nil,
        limit: Int = 100
    ) async throws -> [WorkspaceDecisionGateRecord] {
        try WorkspaceSQLite.validateLimit(limit)
        let trimmedRun = runID?.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await box.execute { db in
            var clauses = ["status = 'pending'"]
            if trimmedRun?.isEmpty == false { clauses.append("run_id = ?") }
            if nowUnixMs != nil { clauses.append("expires_at_ms > ?") }
            let sql = """
            SELECT id, run_id, status, nonce, expires_at_ms, payload_json, updated_at_ms
            FROM decision_gates WHERE \(clauses.joined(separator: " AND "))
            ORDER BY expires_at_ms ASC, id ASC LIMIT ?
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            var idx: Int32 = 1
            if let r = trimmedRun, !r.isEmpty { try WorkspaceSQLite.bind(r, at: idx, to: stmt, db: db); idx += 1 }
            if let now = nowUnixMs { try WorkspaceSQLite.bind(now, at: idx, to: stmt, db: db); idx += 1 }
            try WorkspaceSQLite.bind(limit, at: idx, to: stmt, db: db)
            var out: [WorkspaceDecisionGateRecord] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
                out.append(Self.readDecisionGate(stmt))
            }
            return out
        }
    }

    /// Atomically transitions a pending gate to `.approved` or `.rejected`, failing closed to `.expired`
    /// when `expiresAtMs <= nowUnixMs`, or returning `.alreadyResolved` if already decided.
    public func resolveDecisionGateCAS(
        id: String,
        newStatus: WorkspaceDecisionGateStatus,
        updatedPayloadJSON: String? = nil,
        nowUnixMs: Int64
    ) async throws -> WorkspaceDecisionGateCASOutcome {
        try WorkspaceSQLite.requireNonEmpty(id, field: "decisionGate.id")
        guard newStatus == .approved || newStatus == .rejected else {
            throw WorkspaceStoreError.invalidInput("resolveDecisionGateCAS requires approved or rejected status")
        }
        if let payload = updatedPayloadJSON {
            try Self.validateOrchestrationPayloadJSON(payload, field: "decisionGate.payloadJSON")
        }
        return try await box.execute { db in
            try WorkspaceSQLite.inTransaction(on: db) {
                let sel = try WorkspaceSQLite.prepare(
                    "SELECT id, run_id, status, nonce, expires_at_ms, payload_json, updated_at_ms FROM decision_gates WHERE id = ?",
                    on: db
                )
                defer { sqlite3_finalize(sel) }
                try WorkspaceSQLite.bind(id, at: 1, to: sel, db: db)
                let code = sqlite3_step(sel)
                if code == SQLITE_DONE { return .notFound }
                guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
                var existing = Self.readDecisionGate(sel)
                if existing.status == .expired { return .expired(existing) }
                if existing.status != .pending { return .alreadyResolved(existing) }

                let nextUpdated = max(existing.updatedAtMs, nowUnixMs)
                if existing.expiresAtMs <= nowUnixMs {
                    let exp = try WorkspaceSQLite.prepare(
                        "UPDATE decision_gates SET status = 'expired', updated_at_ms = ? WHERE id = ? AND status = 'pending'",
                        on: db
                    )
                    defer { sqlite3_finalize(exp) }
                    try WorkspaceSQLite.bind(nextUpdated, at: 1, to: exp, db: db)
                    try WorkspaceSQLite.bind(id, at: 2, to: exp, db: db)
                    try WorkspaceSQLite.stepDone(exp, on: db)
                    guard sqlite3_changes(db) == 1 else {
                        throw WorkspaceStoreError.database(SQLITE_ABORT, "decision gate expiry CAS failed")
                    }
                    existing.status = .expired
                    existing.updatedAtMs = nextUpdated
                    return .expired(existing)
                }

                let nextPayload = updatedPayloadJSON ?? existing.payloadJSON
                let upd = try WorkspaceSQLite.prepare(
                    "UPDATE decision_gates SET status = ?, payload_json = ?, updated_at_ms = ? WHERE id = ? AND status = 'pending'",
                    on: db
                )
                defer { sqlite3_finalize(upd) }
                try WorkspaceSQLite.bind(newStatus.rawValue, at: 1, to: upd, db: db)
                try WorkspaceSQLite.bind(nextPayload, at: 2, to: upd, db: db)
                try WorkspaceSQLite.bind(nextUpdated, at: 3, to: upd, db: db)
                try WorkspaceSQLite.bind(id, at: 4, to: upd, db: db)
                try WorkspaceSQLite.stepDone(upd, on: db)
                guard sqlite3_changes(db) == 1 else {
                    throw WorkspaceStoreError.database(SQLITE_ABORT, "decision gate resolve CAS failed")
                }
                existing.status = newStatus
                existing.payloadJSON = nextPayload
                existing.updatedAtMs = nextUpdated
                return .resolved(existing)
            }
        }
    }

    nonisolated static func validateOrchestrationPayloadJSON(_ raw: String, field: String) throws {
        try WorkspaceSQLite.requireNonEmpty(raw, field: field)
        guard raw.utf8.count <= maxOrchestrationPayloadBytes else {
            throw WorkspaceStoreError.invalidInput("\(field) exceeds \(maxOrchestrationPayloadBytes) bytes")
        }
    }

    private nonisolated static func readDAGRun(_ s: OpaquePointer) -> WorkspaceDAGRunRecord {
        WorkspaceDAGRunRecord(
            id: WorkspaceSQLite.string(s, 0),
            goal: WorkspaceSQLite.string(s, 1),
            strategy: WorkspaceDAGRunStrategy(rawValue: WorkspaceSQLite.string(s, 2)) ?? .dag,
            status: WorkspaceSQLite.string(s, 3),
            payloadJSON: WorkspaceSQLite.string(s, 4),
            createdAtMs: sqlite3_column_int64(s, 5),
            updatedAtMs: sqlite3_column_int64(s, 6)
        )
    }

    private nonisolated static func readDecisionGate(_ s: OpaquePointer) -> WorkspaceDecisionGateRecord {
        WorkspaceDecisionGateRecord(
            id: WorkspaceSQLite.string(s, 0),
            runID: WorkspaceSQLite.string(s, 1),
            status: WorkspaceDecisionGateStatus(rawValue: WorkspaceSQLite.string(s, 2)) ?? .pending,
            nonce: WorkspaceSQLite.string(s, 3),
            expiresAtMs: sqlite3_column_int64(s, 4),
            payloadJSON: WorkspaceSQLite.string(s, 5),
            updatedAtMs: sqlite3_column_int64(s, 6)
        )
    }
}
