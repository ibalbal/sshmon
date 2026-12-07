import Foundation
import SQLite3

extension WorkspaceStore {
    // MARK: - Nodes

    @discardableResult
    public func ensureLocalNode(displayName: String = "This Mac", now: Date = Date()) async throws -> WorkspaceNodeRecord {
        if let existing = try await node(id: Self.defaultLocalNodeID) {
            return existing
        }
        let local = WorkspaceNodeRecord(
            id: Self.defaultLocalNodeID,
            displayName: displayName,
            kind: .local,
            tier: .meshNetd,
            isDefaultLocal: true,
            capabilities: ["local_pty", "worktree", "apfs_clone", "sftp"],
            maxConcurrentAgents: max(1, min(ProcessInfo.processInfo.activeProcessorCount / 2, 6)),
            lastSeenAt: now,
            createdAt: now,
            updatedAt: now
        )
        try await upsertNode(local)
        return local
    }

    public func upsertNode(_ record: WorkspaceNodeRecord) async throws {
        try WorkspaceSQLite.requireNonEmpty(record.id, field: "node.id")
        try WorkspaceSQLite.requireNonEmpty(record.displayName, field: "node.displayName")
        let capsJSON = try WorkspaceSQLite.encodeStringArray(record.capabilities)
        try await box.execute { db in
            let sql = """
            INSERT INTO nodes (
              id, display_name, kind, tier, is_default_local, host, port, username,
              mesh_peer_node_id, jump_node_id, capabilities_json, self_policy_signed_json,
              max_concurrent_agents, last_seen_at, created_at, updated_at
            ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET
              display_name=excluded.display_name, kind=excluded.kind, tier=excluded.tier,
              is_default_local=excluded.is_default_local, host=excluded.host, port=excluded.port,
              username=excluded.username, mesh_peer_node_id=excluded.mesh_peer_node_id,
              jump_node_id=excluded.jump_node_id, capabilities_json=excluded.capabilities_json,
              self_policy_signed_json=excluded.self_policy_signed_json,
              max_concurrent_agents=excluded.max_concurrent_agents,
              last_seen_at=excluded.last_seen_at, updated_at=excluded.updated_at
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(record.id, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.displayName, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.kind.rawValue, at: 3, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.tier.rawValue, at: 4, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.isDefaultLocal, at: 5, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.host, at: 6, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.port, at: 7, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.username, at: 8, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.meshPeerNodeID, at: 9, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.jumpNodeID, at: 10, to: stmt, db: db)
            try WorkspaceSQLite.bind(capsJSON, at: 11, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.selfPolicySignedJSON, at: 12, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.maxConcurrentAgents, at: 13, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.lastSeenAt, at: 14, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.createdAt, at: 15, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.updatedAt, at: 16, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
        }
    }

    public func node(id: String) async throws -> WorkspaceNodeRecord? {
        try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare(
                "SELECT id,display_name,kind,tier,is_default_local,host,port,username,mesh_peer_node_id,jump_node_id,capabilities_json,self_policy_signed_json,max_concurrent_agents,last_seen_at,created_at,updated_at FROM nodes WHERE id=?",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(id, at: 1, to: stmt, db: db)
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { return nil }
            guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
            return Self.readNode(stmt)
        }
    }

    public func listNodes() async throws -> [WorkspaceNodeRecord] {
        try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare(
                "SELECT id,display_name,kind,tier,is_default_local,host,port,username,mesh_peer_node_id,jump_node_id,capabilities_json,self_policy_signed_json,max_concurrent_agents,last_seen_at,created_at,updated_at FROM nodes ORDER BY is_default_local DESC, display_name COLLATE NOCASE ASC",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            var out: [WorkspaceNodeRecord] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
                out.append(Self.readNode(stmt))
            }
            return out
        }
    }

    @discardableResult
    public func deleteNode(id: String) async throws -> Bool {
        try await deleteByID(table: "nodes", column: "id", value: id)
    }

    // MARK: - Projects

    public func upsertProject(_ record: WorkspaceProjectRecord) async throws {
        try WorkspaceSQLite.requireNonEmpty(record.id, field: "project.id")
        try WorkspaceSQLite.requireNonEmpty(record.nodeID, field: "project.nodeID")
        try WorkspaceSQLite.requireNonEmpty(record.rootPath, field: "project.rootPath")
        try await box.execute { db in
            let sql = """
            INSERT INTO projects (
              id, node_id, name, root_path, default_branch, default_agent,
              trusted_config_sha256, trusted_config_approved_at, created_at, updated_at
            ) VALUES (?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET
              node_id=excluded.node_id, name=excluded.name, root_path=excluded.root_path,
              default_branch=excluded.default_branch, default_agent=excluded.default_agent,
              trusted_config_sha256=excluded.trusted_config_sha256,
              trusted_config_approved_at=excluded.trusted_config_approved_at,
              updated_at=excluded.updated_at
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(record.id, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.nodeID, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.name, at: 3, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.rootPath, at: 4, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.defaultBranch, at: 5, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.defaultAgent.rawValue, at: 6, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.trustedConfigSHA256, at: 7, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.trustedConfigApprovedAt, at: 8, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.createdAt, at: 9, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.updatedAt, at: 10, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
        }
    }

    public func listProjects(nodeID: String? = nil) async throws -> [WorkspaceProjectRecord] {
        try await box.execute { db in
            let sql = nodeID == nil
                ? "SELECT id,node_id,name,root_path,default_branch,default_agent,trusted_config_sha256,trusted_config_approved_at,created_at,updated_at FROM projects ORDER BY name COLLATE NOCASE ASC"
                : "SELECT id,node_id,name,root_path,default_branch,default_agent,trusted_config_sha256,trusted_config_approved_at,created_at,updated_at FROM projects WHERE node_id=? ORDER BY name COLLATE NOCASE ASC"
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            if let nodeID { try WorkspaceSQLite.bind(nodeID, at: 1, to: stmt, db: db) }
            var out: [WorkspaceProjectRecord] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
                out.append(Self.readProject(stmt))
            }
            return out
        }
    }

    @discardableResult
    public func updateTrustedConfigHash(projectID: String, sha256: String?, approvedAt: Date? = Date()) async throws -> Bool {
        try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare(
                "UPDATE projects SET trusted_config_sha256=?, trusted_config_approved_at=?, updated_at=? WHERE id=?",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(sha256, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(sha256 == nil ? nil : approvedAt, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(Date(), at: 3, to: stmt, db: db)
            try WorkspaceSQLite.bind(projectID, at: 4, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
            return sqlite3_changes(db) > 0
        }
    }

    @discardableResult
    public func deleteProject(id: String) async throws -> Bool {
        try await deleteByID(table: "projects", column: "id", value: id)
    }

    // MARK: - Workspaces

    public func upsertWorkspace(_ record: WorkspaceRecord) async throws {
        try WorkspaceSQLite.requireNonEmpty(record.id, field: "workspace.id")
        try WorkspaceSQLite.requireNonEmpty(record.projectID, field: "workspace.projectID")
        try WorkspaceSQLite.requireNonEmpty(record.nodeID, field: "workspace.nodeID")
        try WorkspaceSQLite.requireNonEmpty(record.worktreePath, field: "workspace.worktreePath")
        try await box.execute { db in
            let sql = """
            INSERT INTO workspaces (
              id, project_id, node_id, parent_workspace_id, title, branch, worktree_path,
              base_commit, state, source, permission_mode, resume_record_json, created_at, updated_at
            ) VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            ON CONFLICT(id) DO UPDATE SET
              project_id=excluded.project_id, node_id=excluded.node_id,
              parent_workspace_id=excluded.parent_workspace_id, title=excluded.title,
              branch=excluded.branch, worktree_path=excluded.worktree_path,
              base_commit=excluded.base_commit, state=excluded.state, source=excluded.source,
              permission_mode=excluded.permission_mode, resume_record_json=excluded.resume_record_json,
              updated_at=excluded.updated_at
            """
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(record.id, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.projectID, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.nodeID, at: 3, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.parentWorkspaceID, at: 4, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.title, at: 5, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.branch, at: 6, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.worktreePath, at: 7, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.baseCommit, at: 8, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.state.rawValue, at: 9, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.source, at: 10, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.permissionMode, at: 11, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.resumeRecordJSON, at: 12, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.createdAt, at: 13, to: stmt, db: db)
            try WorkspaceSQLite.bind(record.updatedAt, at: 14, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
        }
    }

    public func listWorkspaces(projectID: String? = nil, state: WorkspaceState? = nil) async throws -> [WorkspaceRecord] {
        try await box.execute { db in
            var clauses: [String] = []
            if projectID != nil { clauses.append("project_id=?") }
            if state != nil { clauses.append("state=?") }
            let whereSQL = clauses.isEmpty ? "" : " WHERE " + clauses.joined(separator: " AND ")
            let sql = "SELECT id,project_id,node_id,parent_workspace_id,title,branch,worktree_path,base_commit,state,source,permission_mode,resume_record_json,created_at,updated_at FROM workspaces\(whereSQL) ORDER BY updated_at DESC"
            let stmt = try WorkspaceSQLite.prepare(sql, on: db)
            defer { sqlite3_finalize(stmt) }
            var idx: Int32 = 1
            if let projectID { try WorkspaceSQLite.bind(projectID, at: idx, to: stmt, db: db); idx += 1 }
            if let state { try WorkspaceSQLite.bind(state.rawValue, at: idx, to: stmt, db: db) }
            var out: [WorkspaceRecord] = []
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw WorkspaceSQLite.mapError(code: code, db: db) }
                out.append(Self.readWorkspace(stmt))
            }
            return out
        }
    }

    @discardableResult
    public func updateWorkspaceState(id: String, state: WorkspaceState, resumeRecordJSON: String? = nil, now: Date = Date()) async throws -> Bool {
        try await box.execute { db in
            let stmt = try WorkspaceSQLite.prepare(
                "UPDATE workspaces SET state=?, resume_record_json=COALESCE(?, resume_record_json), updated_at=? WHERE id=?",
                on: db
            )
            defer { sqlite3_finalize(stmt) }
            try WorkspaceSQLite.bind(state.rawValue, at: 1, to: stmt, db: db)
            try WorkspaceSQLite.bind(resumeRecordJSON, at: 2, to: stmt, db: db)
            try WorkspaceSQLite.bind(now, at: 3, to: stmt, db: db)
            try WorkspaceSQLite.bind(id, at: 4, to: stmt, db: db)
            try WorkspaceSQLite.stepDone(stmt, on: db)
            return sqlite3_changes(db) > 0
        }
    }

    @discardableResult
    public func deleteWorkspace(id: String) async throws -> Bool {
        try await deleteByID(table: "workspaces", column: "id", value: id)
    }

    // MARK: - Row Decoders

    private nonisolated static func readNode(_ s: OpaquePointer) -> WorkspaceNodeRecord {
        WorkspaceNodeRecord(
            id: WorkspaceSQLite.string(s, 0),
            displayName: WorkspaceSQLite.string(s, 1),
            kind: WorkspaceNodeKind(rawValue: WorkspaceSQLite.string(s, 2)) ?? .ssh,
            tier: WorkspaceNodeTier(rawValue: WorkspaceSQLite.string(s, 3)) ?? .zeroInstallSSH,
            isDefaultLocal: sqlite3_column_int(s, 4) != 0,
            host: WorkspaceSQLite.string(s, 5),
            port: Int(sqlite3_column_int(s, 6)),
            username: WorkspaceSQLite.string(s, 7),
            meshPeerNodeID: WorkspaceSQLite.optionalString(s, 8),
            jumpNodeID: WorkspaceSQLite.optionalString(s, 9),
            capabilities: WorkspaceSQLite.decodeStringArray(WorkspaceSQLite.string(s, 10)),
            selfPolicySignedJSON: WorkspaceSQLite.optionalString(s, 11),
            maxConcurrentAgents: Int(sqlite3_column_int(s, 12)),
            lastSeenAt: WorkspaceSQLite.optionalDate(s, 13),
            createdAt: WorkspaceSQLite.date(s, 14),
            updatedAt: WorkspaceSQLite.date(s, 15)
        )
    }

    private nonisolated static func readProject(_ s: OpaquePointer) -> WorkspaceProjectRecord {
        WorkspaceProjectRecord(
            id: WorkspaceSQLite.string(s, 0),
            nodeID: WorkspaceSQLite.string(s, 1),
            name: WorkspaceSQLite.string(s, 2),
            rootPath: WorkspaceSQLite.string(s, 3),
            defaultBranch: WorkspaceSQLite.string(s, 4),
            defaultAgent: WorkspaceAgentKind(rawValue: WorkspaceSQLite.string(s, 5)) ?? .none,
            trustedConfigSHA256: WorkspaceSQLite.optionalString(s, 6),
            trustedConfigApprovedAt: WorkspaceSQLite.optionalDate(s, 7),
            createdAt: WorkspaceSQLite.date(s, 8),
            updatedAt: WorkspaceSQLite.date(s, 9)
        )
    }

    private nonisolated static func readWorkspace(_ s: OpaquePointer) -> WorkspaceRecord {
        WorkspaceRecord(
            id: WorkspaceSQLite.string(s, 0),
            projectID: WorkspaceSQLite.string(s, 1),
            nodeID: WorkspaceSQLite.string(s, 2),
            parentWorkspaceID: WorkspaceSQLite.optionalString(s, 3),
            title: WorkspaceSQLite.string(s, 4),
            branch: WorkspaceSQLite.string(s, 5),
            worktreePath: WorkspaceSQLite.string(s, 6),
            baseCommit: WorkspaceSQLite.optionalString(s, 7),
            state: WorkspaceState(rawValue: WorkspaceSQLite.string(s, 8)) ?? .active,
            source: WorkspaceSQLite.string(s, 9),
            permissionMode: WorkspaceSQLite.string(s, 10),
            resumeRecordJSON: WorkspaceSQLite.optionalString(s, 11),
            createdAt: WorkspaceSQLite.date(s, 12),
            updatedAt: WorkspaceSQLite.date(s, 13)
        )
    }
}
