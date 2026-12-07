import Foundation
import SQLite3

/// Serializes all SQLite handle access onto a dedicated background `DispatchQueue`
/// so callers on `@MainActor` (or Swift's cooperative pool) never block on disk I/O.
final class WorkspaceSQLiteBox: @unchecked Sendable {
    let queue: DispatchQueue
    private var handle: OpaquePointer?

    init(label: String, handle: OpaquePointer) {
        self.queue = DispatchQueue(label: label, qos: .utility)
        self.handle = handle
    }

    func execute<T: Sendable>(_ work: @Sendable @escaping (OpaquePointer) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard let db = self.handle else {
                    continuation.resume(throwing: WorkspaceStoreError.closed)
                    return
                }
                do {
                    continuation.resume(returning: try work(db))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    func close() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [self] in
                guard let db = self.handle else {
                    continuation.resume(returning: ())
                    return
                }
                let code = sqlite3_close(db)
                if code == SQLITE_OK {
                    self.handle = nil
                    continuation.resume(returning: ())
                } else {
                    continuation.resume(throwing: WorkspaceSQLite.mapError(code: code, db: db))
                }
            }
        }
    }

    deinit {
        if let handle {
            sqlite3_close_v2(handle)
        }
    }
}

/// Asynchronous WAL-backed SQLite persistence store for the unified AirTTY domain model
/// (`Node -> Project -> Workspace -> Session`, `Run`, `Approval`, `Event`, `Snippet`).
///
/// Separate from `HistoryStore` (does not share its 256 MiB time-series page budget).
/// Clean-reboot v1 schema with zero legacy `servers.v1` migration code.
public actor WorkspaceStore {
    public static let currentSchemaVersion: Int32 = 4
    public static let defaultLocalNodeID = "local-this-mac"

    let box: WorkspaceSQLiteBox
    public let url: URL
    public let retention: WorkspaceRetentionPolicy

    private init(url: URL, retention: WorkspaceRetentionPolicy, box: WorkspaceSQLiteBox) {
        self.url = url
        self.retention = retention
        self.box = box
    }

    /// Opens (and creates/migrates if needed) `WorkspaceStore.sqlite` strictly off the caller's thread.
    public static func open(
        url: URL,
        retention: WorkspaceRetentionPolicy = .default
    ) async throws -> WorkspaceStore {
        guard retention.isValid else {
            throw WorkspaceStoreError.invalidInput("invalid retention policy")
        }
        let label = "com.airtty.workspace-store.\(UUID().uuidString.prefix(8))"
        let box: WorkspaceSQLiteBox = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do {
                    let opened = try Self.openAndMigrateBlocking(url: url, label: label)
                    continuation.resume(returning: opened)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        return WorkspaceStore(url: url, retention: retention, box: box)
    }

    public func close() async throws {
        try await box.close()
    }

    public func journalMode() async throws -> String {
        try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare("PRAGMA journal_mode", on: db)
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else {
                throw WorkspaceSQLite.mapError(code: SQLITE_ERROR, db: db)
            }
            return WorkspaceSQLite.string(stmt, 0).lowercased()
        }
    }

    public func schemaVersion() async throws -> Int32 {
        try await box.execute { db in
            try Self.readUserVersion(on: db)
        }
    }

    public func appliedMigrations() async throws -> [WorkspaceMigrationRecord] {
        try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare(
                "SELECT version, name, applied_at FROM schema_version ORDER BY version ASC",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            var out: [WorkspaceMigrationRecord] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
                out.append(WorkspaceMigrationRecord(
                    version: sqlite3_column_int(stmt, 0),
                    name: WorkspaceSQLite.string(stmt, 1),
                    appliedAt: WorkspaceSQLite.date(stmt, 2)
                ))
            }
            return out
        }
    }

    private static func openAndMigrateBlocking(url: URL, label: String) throws -> WorkspaceSQLiteBox {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        var pointer: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let code = sqlite3_open_v2(url.path, &pointer, flags, nil)
        guard code == SQLITE_OK, let db = pointer else {
            let err = WorkspaceSQLite.mapError(code: code, db: pointer)
            if let pointer { sqlite3_close(pointer) }
            throw err
        }
        do {
            sqlite3_extended_result_codes(db, 1)
            sqlite3_busy_timeout(db, 2_000)
            try WorkspaceSQLite.exec("""
                PRAGMA journal_mode = WAL;
                PRAGMA synchronous = NORMAL;
                PRAGMA foreign_keys = ON;
                PRAGMA wal_autocheckpoint = 256;
                PRAGMA temp_store = MEMORY;
                """, on: db)

            let existingVersion = try readUserVersion(on: db)
            guard existingVersion <= currentSchemaVersion else {
                throw WorkspaceStoreError.unsupportedSchemaVersion(existingVersion)
            }
            if existingVersion < 1 {
                try applyMigrationV1(on: db)
            }
            if existingVersion < 2 {
                try applyMigrationV2(on: db)
            }
            if existingVersion < 3 {
                try applyMigrationV3(on: db)
            }
            if existingVersion < 4 {
                try applyMigrationV4(on: db)
            }
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return WorkspaceSQLiteBox(label: label, handle: db)
        } catch {
            sqlite3_close_v2(db)
            throw error
        }
    }

    private static func readUserVersion(on db: OpaquePointer) throws -> Int32 {
        let stmt = try WorkspaceSQLite.prepare("PRAGMA user_version", on: db)
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else {
            throw WorkspaceSQLite.mapError(code: SQLITE_ERROR, db: db)
        }
        return sqlite3_column_int(stmt, 0)
    }

    private static func applyMigrationV1(on db: OpaquePointer) throws {
        try WorkspaceSQLite.inTransaction(on: db) {
            try WorkspaceSQLite.exec(schemaV1SQL, on: db)
            let stmt = try WorkspaceSQLite.prepare(
                "INSERT OR IGNORE INTO schema_version (version, name, applied_at) VALUES (?, ?, ?)",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(1, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind("v1_initial_unified_workspace_schema", at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(Date(), at: 3, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
            try WorkspaceSQLite.exec("PRAGMA user_version = 1;", on: db)
        }
    }

    private static let schemaV1SQL = """
    CREATE TABLE IF NOT EXISTS schema_version (
      version INTEGER PRIMARY KEY,
      name TEXT NOT NULL,
      applied_at REAL NOT NULL
    );

    CREATE TABLE IF NOT EXISTS nodes (
      id TEXT PRIMARY KEY,
      display_name TEXT NOT NULL,
      kind TEXT NOT NULL CHECK(kind IN ('local','ssh','mesh','jump')),
      tier TEXT NOT NULL CHECK(tier IN ('zero_install_ssh','lan_smld','mesh_netd')),
      is_default_local INTEGER NOT NULL DEFAULT 0 CHECK(is_default_local IN (0,1)),
      host TEXT NOT NULL DEFAULT '',
      port INTEGER NOT NULL DEFAULT 22 CHECK(port BETWEEN 1 AND 65535),
      username TEXT NOT NULL DEFAULT '',
      mesh_peer_node_id TEXT,
      jump_node_id TEXT REFERENCES nodes(id) ON DELETE SET NULL,
      capabilities_json TEXT NOT NULL DEFAULT '[]',
      self_policy_signed_json TEXT,
      max_concurrent_agents INTEGER NOT NULL DEFAULT 4 CHECK(max_concurrent_agents >= 1),
      last_seen_at REAL,
      created_at REAL NOT NULL,
      updated_at REAL NOT NULL
    );
    CREATE UNIQUE INDEX IF NOT EXISTS idx_nodes_single_default_local
      ON nodes(is_default_local) WHERE is_default_local = 1;
    CREATE INDEX IF NOT EXISTS idx_nodes_kind_tier ON nodes(kind, tier);

    CREATE TABLE IF NOT EXISTS projects (
      id TEXT PRIMARY KEY,
      node_id TEXT NOT NULL REFERENCES nodes(id) ON DELETE CASCADE,
      name TEXT NOT NULL,
      root_path TEXT NOT NULL,
      default_branch TEXT NOT NULL DEFAULT 'main',
      default_agent TEXT NOT NULL DEFAULT 'none'
        CHECK(default_agent IN ('none','claude','codex','gemini','agy','opencode','other')),
      trusted_config_sha256 TEXT,
      trusted_config_approved_at REAL,
      created_at REAL NOT NULL,
      updated_at REAL NOT NULL,
      UNIQUE(node_id, root_path)
    );
    CREATE INDEX IF NOT EXISTS idx_projects_node ON projects(node_id);

    CREATE TABLE IF NOT EXISTS workspaces (
      id TEXT PRIMARY KEY,
      project_id TEXT NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
      node_id TEXT NOT NULL REFERENCES nodes(id) ON DELETE CASCADE,
      parent_workspace_id TEXT REFERENCES workspaces(id) ON DELETE SET NULL,
      title TEXT NOT NULL,
      branch TEXT NOT NULL,
      worktree_path TEXT NOT NULL,
      base_commit TEXT,
      state TEXT NOT NULL CHECK(state IN ('sleep','active','archived')),
      source TEXT NOT NULL DEFAULT 'manual',
      permission_mode TEXT NOT NULL DEFAULT 'approve_first',
      resume_record_json TEXT,
      created_at REAL NOT NULL,
      updated_at REAL NOT NULL,
      UNIQUE(node_id, worktree_path)
    );
    CREATE INDEX IF NOT EXISTS idx_workspaces_project ON workspaces(project_id);
    CREATE INDEX IF NOT EXISTS idx_workspaces_node_state ON workspaces(node_id, state);

    CREATE TABLE IF NOT EXISTS sessions (
      id TEXT PRIMARY KEY,
      pty_session_id TEXT NOT NULL UNIQUE,
      workspace_id TEXT REFERENCES workspaces(id) ON DELETE CASCADE,
      node_id TEXT NOT NULL REFERENCES nodes(id) ON DELETE CASCADE,
      title TEXT NOT NULL,
      cwd TEXT NOT NULL DEFAULT '',
      agent_kind TEXT NOT NULL DEFAULT 'none'
        CHECK(agent_kind IN ('none','claude','codex','gemini','agy','opencode','other')),
      integration_tier TEXT NOT NULL DEFAULT 'raw'
        CHECK(integration_tier IN ('raw','l1_blocking_api','l2_readonly_event','l3_screen_probe')),
      turn_state TEXT NOT NULL DEFAULT 'none'
        CHECK(turn_state IN ('none','idle','working','waiting_input','waiting_approval','completed','failed','exited')),
      conn_state TEXT NOT NULL DEFAULT 'attached'
        CHECK(conn_state IN ('attached','detached_alive','reconnecting','host_offline','exited')),
      tmux_locator TEXT,
      received_bytes INTEGER NOT NULL DEFAULT 0 CHECK(received_bytes >= 0),
      ring_capacity_bytes INTEGER NOT NULL DEFAULT 262144 CHECK(ring_capacity_bytes > 0),
      exit_code INTEGER,
      detached_at REAL,
      created_at REAL NOT NULL,
      updated_at REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_sessions_node ON sessions(node_id);
    CREATE INDEX IF NOT EXISTS idx_sessions_workspace ON sessions(workspace_id);
    CREATE INDEX IF NOT EXISTS idx_sessions_turn_state ON sessions(turn_state);
    CREATE INDEX IF NOT EXISTS idx_sessions_detached ON sessions(conn_state, detached_at);

    CREATE TABLE IF NOT EXISTS runs (
      id TEXT PRIMARY KEY,
      coordinator_workspace_id TEXT REFERENCES workspaces(id) ON DELETE SET NULL,
      title TEXT NOT NULL,
      goal_prompt TEXT NOT NULL,
      strategy TEXT NOT NULL DEFAULT 'autopilot',
      plan_json TEXT NOT NULL DEFAULT '{}',
      status TEXT NOT NULL
        CHECK(status IN ('planning','running','waiting_gate','completed','cancelled','failed')),
      summary TEXT NOT NULL DEFAULT '',
      auto_start INTEGER NOT NULL DEFAULT 0 CHECK(auto_start IN (0,1)),
      created_at REAL NOT NULL,
      updated_at REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_runs_status ON runs(status, updated_at DESC);
    CREATE INDEX IF NOT EXISTS idx_runs_workspace ON runs(coordinator_workspace_id);

    CREATE TABLE IF NOT EXISTS approvals (
      approval_id TEXT PRIMARY KEY,
      session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      workspace_id TEXT REFERENCES workspaces(id) ON DELETE SET NULL,
      nonce TEXT NOT NULL DEFAULT '',
      tool_name TEXT NOT NULL DEFAULT '',
      tool_category TEXT NOT NULL DEFAULT 'shell',
      risk_tier TEXT NOT NULL CHECK(risk_tier IN ('low','medium','high','critical')),
      policy_action TEXT NOT NULL CHECK(policy_action IN ('auto_allow','ask','force_ask','deny')),
      policy_rule_id TEXT,
      command_preview TEXT NOT NULL,
      status TEXT NOT NULL
        CHECK(status IN ('pending','auto_approved','approved','denied','expired','superseded')),
      decision_source TEXT,
      decision_signature BLOB,
      expires_at REAL NOT NULL,
      resolved_at REAL,
      created_at REAL NOT NULL,
      updated_at REAL NOT NULL
    );
    CREATE INDEX IF NOT EXISTS idx_approvals_session_status ON approvals(session_id, status);
    CREATE INDEX IF NOT EXISTS idx_approvals_pending_expiry ON approvals(status, expires_at);

    CREATE TABLE IF NOT EXISTS events (
      event_id TEXT PRIMARY KEY,
      seq INTEGER NOT NULL CHECK(seq >= 0),
      protocol_version INTEGER NOT NULL DEFAULT 1,
      event_type TEXT NOT NULL,
      session_id TEXT NOT NULL REFERENCES sessions(id) ON DELETE CASCADE,
      workspace_id TEXT REFERENCES workspaces(id) ON DELETE SET NULL,
      node_id TEXT NOT NULL REFERENCES nodes(id) ON DELETE CASCADE,
      agent_kind TEXT NOT NULL DEFAULT 'none'
        CHECK(agent_kind IN ('none','claude','codex','gemini','agy','opencode','other')),
      source TEXT NOT NULL DEFAULT 'adapter_l1',
      summary_redacted TEXT NOT NULL DEFAULT '',
      approval_id TEXT REFERENCES approvals(approval_id) ON DELETE SET NULL,
      payload_json TEXT,
      occurred_at REAL NOT NULL,
      UNIQUE(session_id, seq)
    );
    CREATE INDEX IF NOT EXISTS idx_events_session_seq ON events(session_id, seq);
    CREATE INDEX IF NOT EXISTS idx_events_workspace_time ON events(workspace_id, occurred_at DESC);
    CREATE INDEX IF NOT EXISTS idx_events_occurred_at ON events(occurred_at);

    CREATE TABLE IF NOT EXISTS snippets (
      id TEXT PRIMARY KEY,
      title TEXT NOT NULL,
      command_template TEXT NOT NULL,
      category TEXT NOT NULL DEFAULT '常用运维',
      tags_json TEXT NOT NULL DEFAULT '[]',
      auto_execute INTEGER NOT NULL DEFAULT 1 CHECK(auto_execute IN (0,1)),
      server_scope_ids_json TEXT NOT NULL DEFAULT '[]',
      is_built_in INTEGER NOT NULL DEFAULT 0 CHECK(is_built_in IN (0,1)),
      version INTEGER NOT NULL DEFAULT 1 CHECK(version >= 1),
      created_at REAL NOT NULL,
      updated_at REAL NOT NULL,
      deleted_at REAL
    );
    CREATE INDEX IF NOT EXISTS idx_snippets_updated_at ON snippets(updated_at DESC);
    CREATE INDEX IF NOT EXISTS idx_snippets_active ON snippets(deleted_at, updated_at DESC);
    """
}
