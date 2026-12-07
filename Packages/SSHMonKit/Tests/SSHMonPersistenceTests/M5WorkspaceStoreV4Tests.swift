import Foundation
import SQLite3
import XCTest
@testable import SSHMonPersistence

final class M5WorkspaceStoreV4Tests: XCTestCase, @unchecked Sendable {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-ws-v4-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testFreshOpenCreatesSchemaV4WithAllMigrations() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await WorkspaceStore.open(url: dir.appendingPathComponent("WorkspaceStore.sqlite"))

        let version = try await store.schemaVersion()
        XCTAssertEqual(version, 4)
        XCTAssertEqual(WorkspaceStore.currentSchemaVersion, 4)

        let migrations = try await store.appliedMigrations()
        XCTAssertEqual(migrations.map(\.version), [1, 2, 3, 4])
        XCTAssertEqual(migrations[3].name, "v4_ecosystem_transcripts_and_audit_cache")
        try await store.close()
    }

    func testRealOnDiskV3ToV4MigrationPreservesExistingRowsAndIsIdempotent() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("WorkspaceStore.sqlite")

        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &rawDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        let v3SQL = """
        CREATE TABLE schema_version (version INTEGER PRIMARY KEY, name TEXT NOT NULL, applied_at REAL NOT NULL);
        INSERT INTO schema_version VALUES (1, 'v1_initial_unified_workspace_schema', 1760000000);
        INSERT INTO schema_version VALUES (2, 'v2_diff_comments_and_trusted_configs', 1760000100);
        INSERT INTO schema_version VALUES (3, 'v3_orchestration_dag_gates_aiops', 1760000200);
        CREATE TABLE nodes (
          id TEXT PRIMARY KEY, display_name TEXT NOT NULL,
          kind TEXT NOT NULL CHECK(kind IN ('local','ssh','mesh','jump')),
          tier TEXT NOT NULL CHECK(tier IN ('zero_install_ssh','lan_smld','mesh_netd')),
          is_default_local INTEGER NOT NULL DEFAULT 0, host TEXT NOT NULL DEFAULT '',
          port INTEGER NOT NULL DEFAULT 22, username TEXT NOT NULL DEFAULT '',
          mesh_peer_node_id TEXT, jump_node_id TEXT,
          capabilities_json TEXT NOT NULL DEFAULT '[]', self_policy_signed_json TEXT,
          max_concurrent_agents INTEGER NOT NULL DEFAULT 4, last_seen_at REAL,
          created_at REAL NOT NULL, updated_at REAL NOT NULL
        );
        INSERT INTO nodes (id, display_name, kind, tier, is_default_local, created_at, updated_at)
          VALUES ('local-this-mac', 'This Mac', 'local', 'mesh_netd', 1, 1760000000, 1760000000);
        CREATE TABLE diff_comments (
          id TEXT PRIMARY KEY, workspace_id TEXT NOT NULL, file_path TEXT NOT NULL,
          side TEXT NOT NULL CHECK(side IN ('old','new')),
          start_line INTEGER NOT NULL, end_line INTEGER NOT NULL,
          anchor_text TEXT NOT NULL DEFAULT '', body TEXT NOT NULL,
          status TEXT NOT NULL CHECK(status IN ('open','sent_to_agent','resolved')),
          replies_json TEXT NOT NULL DEFAULT '[]',
          created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL
        );
        INSERT INTO diff_comments VALUES (
          'dc-v3', 'ws-1', 'App.swift', 'new', 10, 12, '', 'Keep me', 'open', '[]', 1000, 1000
        );
        CREATE TABLE dag_runs (
          id TEXT PRIMARY KEY, goal TEXT NOT NULL,
          strategy TEXT NOT NULL CHECK(strategy IN ('autopilot','dag','race')),
          status TEXT NOT NULL, payload_json TEXT NOT NULL,
          created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL
        );
        INSERT INTO dag_runs VALUES ('run-v3-keep', 'Ship M5', 'dag', 'running', '{}', 1000, 2000);
        PRAGMA user_version = 3;
        """
        XCTAssertEqual(sqlite3_exec(rawDB, v3SQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(rawDB)

        let store = try await WorkspaceStore.open(url: url)
        let version = try await store.schemaVersion()
        XCTAssertEqual(version, 4)
        let migrations = try await store.appliedMigrations()
        XCTAssertEqual(migrations.map(\.version), [1, 2, 3, 4])

        // Existing v1-v3 rows remain intact.
        let nodes = try await store.listNodes()
        XCTAssertEqual(nodes.map(\.id), ["local-this-mac"])
        let comments = try await store.listDiffComments(workspaceID: "ws-1")
        XCTAssertEqual(comments.map(\.id), ["dc-v3"])
        let run = try await store.fetchDAGRun(id: "run-v3-keep")
        XCTAssertEqual(run?.goal, "Ship M5")

        // New v4 tables work immediately.
        let tx = WorkspaceTranscriptSnapshotRecord(
            sessionID: "sess-1", seq: 1, nodeID: "local-this-mac", adapterID: "gemini",
            kind: "assistant_text", title: "Reply", bodyRedacted: "Ready",
            toolName: nil, status: "ok", occurredAtUnixMs: 1_760_000_300_000
        )
        try await store.upsertTranscriptEntries([tx])
        try await store.close()

        // Reopen is idempotent.
        let reopened = try await WorkspaceStore.open(url: url)
        let reopenedMigrations = try await reopened.appliedMigrations()
        XCTAssertEqual(reopenedMigrations.map(\.version), [1, 2, 3, 4])
        let loaded = try await reopened.listTranscriptEntries(sessionId: "sess-1")
        XCTAssertEqual(loaded, [tx])
        try await reopened.close()
    }

    func testTranscriptSnapshotUpsertPaginationAnd500EntryRetentionCap() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await WorkspaceStore.open(url: dir.appendingPathComponent("ws.sqlite"))

        // Insert 560 entries for sess-a and 3 entries for sess-b.
        let batchA: [WorkspaceTranscriptSnapshotRecord] = (1...560).map { (seq: Int) in
            let isEven = seq.isMultiple(of: 2)
            return WorkspaceTranscriptSnapshotRecord(
                sessionID: "sess-a",
                seq: Int64(seq),
                nodeID: "node-1",
                adapterID: "codex",
                kind: isEven ? "tool_result" : "tool_call",
                title: "Step \(seq)",
                bodyRedacted: "Body \(seq)",
                toolName: isEven ? nil : "shell",
                status: "ok",
                occurredAtUnixMs: Int64(1_000 + seq)
            )
        }
        let batchB: [WorkspaceTranscriptSnapshotRecord] = (1...3).map { (seq: Int) in
            WorkspaceTranscriptSnapshotRecord(
                sessionID: "sess-b",
                seq: Int64(seq),
                nodeID: "node-2",
                adapterID: "claude",
                kind: "assistant_text",
                title: "Other \(seq)",
                bodyRedacted: "Text",
                occurredAtUnixMs: Int64(2_000 + seq)
            )
        }
        try await store.upsertTranscriptEntries(batchA + batchB)

        let keptA = try await store.listTranscriptEntries(sessionId: "sess-a", sinceSeq: 0, limit: 1_000)
        XCTAssertEqual(keptA.count, WorkspaceStore.maxTranscriptSnapshotsPerSession)
        XCTAssertEqual(keptA.first?.seq, 61)
        XCTAssertEqual(keptA.last?.seq, 560)

        let keptB = try await store.listTranscriptEntries(sessionId: "sess-b")
        XCTAssertEqual(keptB.map(\.seq), [1, 2, 3])

        // Incremental tail query with sinceSeq + limit.
        let tail = try await store.listTranscriptEntries(sessionId: "sess-a", sinceSeq: 555, limit: 3)
        XCTAssertEqual(tail.map(\.seq), [556, 557, 558])

        // Conflict upsert updates row in-place without inflating count.
        let updated = WorkspaceTranscriptSnapshotRecord(
            sessionID: "sess-a", seq: 560, nodeID: "node-1", adapterID: "codex",
            kind: "turn_stop", title: "Done", bodyRedacted: "Finished",
            toolName: "git", status: "ok", occurredAtUnixMs: 9_999
        )
        try await store.upsertTranscriptEntries([updated])
        let latest = try await store.listTranscriptEntries(sessionId: "sess-a", sinceSeq: 559, limit: 10)
        XCTAssertEqual(latest, [updated])

        // Invalid input rejection.
        do {
            try await store.upsertTranscriptEntries([
                WorkspaceTranscriptSnapshotRecord(sessionID: "", seq: 1, kind: "error"),
            ])
            XCTFail("Expected invalidInput")
        } catch let err as WorkspaceStoreError {
            guard case .invalidInput = err else { return XCTFail("Unexpected \(err)") }
        }
        do {
            try await store.upsertTranscriptEntries([
                WorkspaceTranscriptSnapshotRecord(sessionID: "s\0bad", seq: 1, kind: "error"),
            ])
            XCTFail("Expected invalidInput for NUL byte")
        } catch let err as WorkspaceStoreError {
            guard case .invalidInput = err else { return XCTFail("Unexpected \(err)") }
        }
        try await store.close()
    }

    func testAuditCacheUpsertFilterPurgeAnd2000EntryRetentionCap() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await WorkspaceStore.open(url: dir.appendingPathComponent("ws.sqlite"))

        let zeroHash = String(repeating: "0", count: 64)
        let dummyHash = String(repeating: "a", count: 64)
        let entriesTeam1: [WorkspaceAuditCacheRecord] = (1...2_040).map { (seq: Int) in
            let action = seq.isMultiple(of: 10) ? "member.added" : "connector.slack.event"
            return WorkspaceAuditCacheRecord(
                teamID: "team-1",
                seq: Int64(seq),
                entryID: "e-\(seq)",
                actorUserID: "u-1",
                actorUsername: "alice",
                action: action,
                targetType: "member",
                targetID: "m-\(seq)",
                summaryRedacted: "Summary \(seq)",
                prevHash: zeroHash,
                entryHash: dummyHash,
                createdAtUnixMs: Int64(10_000 + seq)
            )
        }
        let otherTeam = WorkspaceAuditCacheRecord(
            teamID: "team-2", seq: 1, entryID: "t2-1", action: "team.created",
            prevHash: String(repeating: "0", count: 64),
            entryHash: String(repeating: "b", count: 64),
            createdAtUnixMs: 1
        )
        try await store.upsertAuditCacheEntries(entriesTeam1 + [otherTeam])

        let allTeam1 = try await store.listAuditCacheEntries(teamId: "team-1", limit: 5_000)
        XCTAssertEqual(allTeam1.count, WorkspaceStore.maxAuditCacheEntriesPerTeam)
        XCTAssertEqual(allTeam1.first?.seq, 2_040)
        XCTAssertEqual(allTeam1.last?.seq, 41)

        // Exact action filter (newest first).
        let added = try await store.listAuditCacheEntries(teamId: "team-1", action: "member.added", limit: 5)
        XCTAssertEqual(added.map(\.seq), [2_040, 2_030, 2_020, 2_010, 2_000])

        // Purge isolates strictly to target team.
        try await store.purgeTeamAuditCache(teamId: "team-1")
        let afterPurge1 = try await store.listAuditCacheEntries(teamId: "team-1")
        XCTAssertTrue(afterPurge1.isEmpty)
        let afterPurge2 = try await store.listAuditCacheEntries(teamId: "team-2")
        XCTAssertEqual(afterPurge2, [otherTeam])

        // Reject seq < 1.
        do {
            try await store.upsertAuditCacheEntries([
                WorkspaceAuditCacheRecord(
                    teamID: "team-2", seq: 0, entryID: "bad", action: "x",
                    prevHash: "0", entryHash: "1"
                ),
            ])
            XCTFail("Expected invalidInput for seq 0")
        } catch let err as WorkspaceStoreError {
            guard case .invalidInput = err else { return XCTFail("Unexpected \(err)") }
        }
        try await store.close()
    }
}
