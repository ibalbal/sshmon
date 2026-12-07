import Foundation
import SQLite3

extension WorkspaceStore {
    // MARK: - AIOps Incidents (`aiops_incidents`, schema v3)

    public func insertAIOpsIncident(_ incident: WorkspaceAIOpsIncidentRecord) async throws {
        try WorkspaceSQLite.requireNonEmpty(incident.id, field: "aiopsIncident.id")
        try WorkspaceSQLite.requireNonEmpty(incident.nodeID, field: "aiopsIncident.nodeID")
        try WorkspaceSQLite.requireNonEmpty(incident.metricKind, field: "aiopsIncident.metricKind")
        try WorkspaceSQLite.requireNonEmpty(incident.incidentKey, field: "aiopsIncident.incidentKey")
        try Self.validateOrchestrationPayloadJSON(incident.payloadJSON, field: "aiopsIncident.payloadJSON")
        try await box.execute { db in
            let sql = """
            INSERT INTO aiops_incidents (id, node_id, metric_kind, incident_key, deduplicated, created_at_ms, payload_json)
            VALUES (?, ?, ?, ?, ?, ?, ?)
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(incident.id, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(incident.nodeID, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(incident.metricKind, at: 3, to: stmt, db: db)
            try WorkspaceSQLite.bind(incident.incidentKey, at: 4, to: stmt, db: db)
            try WorkspaceSQLite.bind(incident.deduplicated, at: 5, to: stmt, db: db)
            try WorkspaceSQLite.bind(incident.createdAtMs, at: 6, to: stmt, db: db)
            try WorkspaceSQLite.bind(incident.payloadJSON, at: 7, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
        }
    }

    public func listAIOpsIncidents(
        nodeID: String? = nil,
        metricKind: String? = nil,
        limit: Int = 100
    ) async throws -> [WorkspaceAIOpsIncidentRecord] {
        try WorkspaceSQLite.validateLimit(limit)
        let n = nodeID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let m = metricKind?.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await box.execute { db in
            var clauses: [String] = []
            if n?.isEmpty == false { clauses.append("node_id = ?") }
            if m?.isEmpty == false { clauses.append("metric_kind = ?") }
            let whereSQL = clauses.isEmpty ? "" : "WHERE \(clauses.joined(separator: " AND ")) "
            let sql = """
            SELECT id, node_id, metric_kind, incident_key, deduplicated, created_at_ms, payload_json
            FROM aiops_incidents \(whereSQL)ORDER BY created_at_ms DESC, id ASC LIMIT ?
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            var idx: Int32 = 1
            if let n, !n.isEmpty { try WorkspaceSQLite.bind(n, at: idx, to: stmt, db: db); idx += 1 }
            if let m, !m.isEmpty { try WorkspaceSQLite.bind(m, at: idx, to: stmt, db: db); idx += 1 }
            try WorkspaceSQLite.bind(limit, at: idx, to: stmt, db: db)
            var out: [WorkspaceAIOpsIncidentRecord] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
                out.append(Self.readAIOpsIncident(stmt))
            }
            return out
        }
    }

    /// Returns `true` when a non-deduplicated incident exists within `(nowUnixMs - cooldownMs, nowUnixMs]`.
    public func isAIOpsCooldownActive(
        nodeID: String,
        metricKind: String,
        incidentKey: String? = nil,
        cooldownMs: Int64 = WorkspaceStore.defaultAIOpsCooldownMs,
        nowUnixMs: Int64
    ) async throws -> Bool {
        try WorkspaceSQLite.requireNonEmpty(nodeID, field: "aiopsIncident.nodeID")
        try WorkspaceSQLite.requireNonEmpty(metricKind, field: "aiopsIncident.metricKind")
        guard cooldownMs > 0 else { return false }
        let (diff, overflow) = nowUnixMs.subtractingReportingOverflow(cooldownMs)
        let cutoff = overflow ? Int64.min : diff
        let trimmedKey = incidentKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await box.execute { db in
            let hasKey = trimmedKey?.isEmpty == false
            let keyClause = hasKey ? " AND incident_key = ?" : ""
            let sql = """
            SELECT 1 FROM aiops_incidents
            WHERE node_id = ? AND metric_kind = ? AND deduplicated = 0
              AND created_at_ms > ? AND created_at_ms <= ?\(keyClause)
            LIMIT 1
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(nodeID, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(metricKind, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(cutoff, at: 3, to: stmt, db: db)
            try WorkspaceSQLite.bind(nowUnixMs, at: 4, to: stmt, db: db)
            if hasKey, let k = trimmedKey { try WorkspaceSQLite.bind(k, at: 5, to: stmt, db: db) }
            let code = sqlite3_step(stmt)
            if code == SQLITE_ROW { return true }
            if code == SQLITE_DONE { return false }
            throw WorkspaceSQLite.mapError(code: code, db: db)
        }
    }

    private nonisolated static func readAIOpsIncident(_ s: OpaquePointer) -> WorkspaceAIOpsIncidentRecord {
        WorkspaceAIOpsIncidentRecord(
            id: WorkspaceSQLite.string(s, 0),
            nodeID: WorkspaceSQLite.string(s, 1),
            metricKind: WorkspaceSQLite.string(s, 2),
            incidentKey: WorkspaceSQLite.string(s, 3),
            deduplicated: sqlite3_column_int(s, 4) != 0,
            createdAtMs: sqlite3_column_int64(s, 5),
            payloadJSON: WorkspaceSQLite.string(s, 6)
        )
    }
}
