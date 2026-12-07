import Foundation
import SQLite3
import XCTest
@testable import SSHMonPersistence

final class WorkspaceStoreDiffCommentsTests: XCTestCase, @unchecked Sendable {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-ws-v2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testRealV1ToV2MigrationPreservesExistingDataAndIsIdempotent() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("WorkspaceStore.sqlite")

        // Create an authentic v1 database on disk (without diff_comments or trusted_configs).
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &rawDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        let v1SQL = """
        CREATE TABLE schema_version (version INTEGER PRIMARY KEY, name TEXT NOT NULL, applied_at REAL NOT NULL);
        INSERT INTO schema_version (version, name, applied_at) VALUES (1, 'v1_initial_unified_workspace_schema', 1760000000);
        CREATE TABLE nodes (
          id TEXT PRIMARY KEY, display_name TEXT NOT NULL,
          kind TEXT NOT NULL CHECK(kind IN ('local','ssh','mesh','jump')),
          tier TEXT NOT NULL CHECK(tier IN ('zero_install_ssh','lan_smld','mesh_netd')),
          is_default_local INTEGER NOT NULL DEFAULT 0,
          host TEXT NOT NULL DEFAULT '', port INTEGER NOT NULL DEFAULT 22,
          username TEXT NOT NULL DEFAULT '', mesh_peer_node_id TEXT,
          jump_node_id TEXT, capabilities_json TEXT NOT NULL DEFAULT '[]',
          self_policy_signed_json TEXT, max_concurrent_agents INTEGER NOT NULL DEFAULT 4,
          last_seen_at REAL, created_at REAL NOT NULL, updated_at REAL NOT NULL
        );
        INSERT INTO nodes (id, display_name, kind, tier, is_default_local, created_at, updated_at)
          VALUES ('local-this-mac', 'This Mac', 'local', 'lan_smld', 1, 1760000000, 1760000000);
        CREATE TABLE snippets (
          id TEXT PRIMARY KEY, title TEXT NOT NULL, command_template TEXT NOT NULL,
          category TEXT NOT NULL DEFAULT '常用运维', tags_json TEXT NOT NULL DEFAULT '[]',
          auto_execute INTEGER NOT NULL DEFAULT 1, server_scope_ids_json TEXT NOT NULL DEFAULT '[]',
          is_built_in INTEGER NOT NULL DEFAULT 0, version INTEGER NOT NULL DEFAULT 1,
          created_at REAL NOT NULL, updated_at REAL NOT NULL, deleted_at REAL
        );
        INSERT INTO snippets (id, title, command_template, created_at, updated_at)
          VALUES ('legacy-snip', 'Uptime', 'uptime', 1760000000, 1760000000);
        PRAGMA user_version = 1;
        """
        XCTAssertEqual(sqlite3_exec(rawDB, v1SQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(rawDB)

        // Open with WorkspaceStore -> must migrate v1 -> v4 seamlessly.
        let store = try await WorkspaceStore.open(url: url)
        let version = try await store.schemaVersion()
        XCTAssertEqual(version, 4)
        let migrations = try await store.appliedMigrations()
        XCTAssertEqual(migrations.map(\.version), [1, 2, 3, 4])
        XCTAssertEqual(migrations[1].name, "v2_diff_comments_and_trusted_configs")
        XCTAssertEqual(migrations[2].name, "v3_orchestration_dag_gates_aiops")
        XCTAssertEqual(migrations[3].name, "v4_ecosystem_transcripts_and_audit_cache")

        // Existing v1 rows remain intact.
        let nodes = try await store.listNodes()
        XCTAssertEqual(nodes.map(\.id), ["local-this-mac"])
        let snippets = try await store.listSnippets()
        XCTAssertEqual(snippets.map(\.id), ["legacy-snip"])

        // New v2 tables are operational immediately.
        let comment = WorkspaceDiffCommentRecord(
            id: "c-migrated",
            workspaceID: "ws-1",
            filePath: "Sources/App.swift",
            side: .new,
            startLine: 12,
            endLine: 14,
            anchorText: "let x = 1",
            body: "Rename x to retryCount",
            createdAtMs: 1_760_000_001_000
        )
        try await store.upsertDiffComment(comment)
        try await store.close()

        // Re-opening migrated DB is idempotent.
        let reopened = try await WorkspaceStore.open(url: url)
        let reopenedMigrations = try await reopened.appliedMigrations()
        XCTAssertEqual(reopenedMigrations.map(\.version), [1, 2, 3, 4])
        let loaded = try await reopened.listDiffComments(workspaceID: "ws-1")
        XCTAssertEqual(loaded, [comment])
        try await reopened.close()
    }

    func testDiffCommentsCRUDRepliesBatchStatusAndTrustedConfigs() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("ws.sqlite")
        let store = try await WorkspaceStore.open(url: url)

        let c1 = WorkspaceDiffCommentRecord(
            id: "c1", workspaceID: "ws-a", filePath: "b.swift", side: .old,
            startLine: 10, endLine: 10, body: "Why removed?", createdAtMs: 100
        )
        let c2 = WorkspaceDiffCommentRecord(
            id: "c2", workspaceID: "ws-a", filePath: "a.swift", side: .new,
            startLine: 5, endLine: 8, anchorText: "guard ok else { return }",
            body: "Log error", createdAtMs: 200
        )
        let cOther = WorkspaceDiffCommentRecord(
            id: "c3", workspaceID: "ws-b", filePath: "a.swift", side: .new,
            startLine: 1, body: "Other workspace", createdAtMs: 300
        )
        try await store.upsertDiffComment(c1)
        try await store.upsertDiffComment(c2)
        try await store.upsertDiffComment(cOther)

        // Ordered by (file_path ASC, start_line ASC, created_at_ms ASC)
        let allA = try await store.listDiffComments(workspaceID: "ws-a")
        XCTAssertEqual(allA.map(\.id), ["c2", "c1"])
        let filteredFile = try await store.listDiffComments(workspaceID: "ws-a", filePath: "b.swift")
        XCTAssertEqual(filteredFile.map(\.id), ["c1"])

        // Batch status update -> sent_to_agent
        let updatedCount = try await store.updateDiffCommentStatus(
            ids: ["c1", "c2", "c1", "missing"],
            status: .sentToAgent,
            updatedAtMs: 500
        )
        XCTAssertEqual(updatedCount, 2)
        let sent = try await store.listDiffComments(workspaceID: "ws-a", status: .sentToAgent)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent.first?.updatedAtMs, 500)

        // Append reply + idempotent dedupe + markResolved
        let r1 = WorkspaceDiffCommentReply(id: "r1", author: "agent", body: "Added logging in commit abc", createdAtUnixMs: 600)
        let afterReply = try await store.appendDiffCommentReply(id: "c2", reply: r1, markResolved: false)
        XCTAssertEqual(afterReply?.replies, [r1])
        XCTAssertEqual(afterReply?.status, .sentToAgent)

        let afterDupAndResolve = try await store.appendDiffCommentReply(id: "c2", reply: r1, markResolved: true, updatedAtMs: 700)
        XCTAssertEqual(afterDupAndResolve?.replies.count, 1)
        XCTAssertEqual(afterDupAndResolve?.status, .resolved)
        XCTAssertEqual(afterDupAndResolve?.updatedAtMs, 700)

        let missingReply = try await store.appendDiffCommentReply(id: "nope", reply: r1)
        XCTAssertNil(missingReply)

        // Delete comment
        let deleted1 = try await store.deleteDiffComment(id: "c1")
        let deletedAgain = try await store.deleteDiffComment(id: "c1")
        XCTAssertTrue(deleted1)
        XCTAssertFalse(deletedAgain)

        // Invalid input guard
        do {
            try await store.upsertDiffComment(WorkspaceDiffCommentRecord(
                id: "bad", workspaceID: "ws-a", filePath: "a.swift", startLine: 1, body: "   "
            ))
            XCTFail("Expected invalidInput error")
        } catch let err as WorkspaceStoreError {
            if case .invalidInput = err { /* expected */ } else { XCTFail("Unexpected \(err)") }
        }

        // Trusted configs (`airtty.yaml` SHA-256)
        let untrusted = try await store.isConfigHashTrusted(repoKey: "/repo/airtty", configSHA256: "deadbeef")
        XCTAssertFalse(untrusted)
        let saved = try await store.trustConfigHash(
            repoKey: "/repo/airtty",
            configSHA256: "ABCDEF0123456789",
            summary: "setup: swift test",
            trustedAtMs: 999
        )
        XCTAssertEqual(saved.configSHA256, "abcdef0123456789")
        let trustedMatch = try await store.isConfigHashTrusted(repoKey: "/repo/airtty", configSHA256: "abcdef0123456789")
        let trustedUpper = try await store.isConfigHashTrusted(repoKey: "/repo/airtty", configSHA256: "ABCDEF0123456789")
        let trustedMismatch = try await store.isConfigHashTrusted(repoKey: "/repo/airtty", configSHA256: "0000000000000000")
        XCTAssertTrue(trustedMatch)
        XCTAssertTrue(trustedUpper)
        XCTAssertFalse(trustedMismatch)

        let revoked = try await store.revokeTrustedConfig(repoKey: "/repo/airtty")
        let trustedAfterRevoke = try await store.isConfigHashTrusted(repoKey: "/repo/airtty", configSHA256: "abcdef0123456789")
        XCTAssertTrue(revoked)
        XCTAssertFalse(trustedAfterRevoke)

        try await store.close()
    }

    func testDiffCommentCapsAndOversizedRepliesJSONGuard() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("caps.sqlite")
        let store = try await WorkspaceStore.open(url: url)

        let hugeBody = String(repeating: "a", count: WorkspaceStore.maxDiffCommentBodyScalars + 1)
        do {
            try await store.upsertDiffComment(WorkspaceDiffCommentRecord(
                id: "big-body", workspaceID: "ws-cap", filePath: "a.swift", startLine: 1, body: hugeBody
            ))
            XCTFail("Expected invalidInput for oversized body")
        } catch let err as WorkspaceStoreError {
            if case .invalidInput = err { /* expected */ } else { XCTFail("Unexpected \(err)") }
        }

        let hugeAnchor = String(repeating: "x", count: WorkspaceStore.maxDiffCommentAnchorScalars + 1)
        do {
            try await store.upsertDiffComment(WorkspaceDiffCommentRecord(
                id: "big-anchor", workspaceID: "ws-cap", filePath: "a.swift", startLine: 1, anchorText: hugeAnchor, body: "ok"
            ))
            XCTFail("Expected invalidInput for oversized anchor")
        } catch let err as WorkspaceStoreError {
            if case .invalidInput = err { /* expected */ } else { XCTFail("Unexpected \(err)") }
        }

        let maxReplies = (0..<WorkspaceStore.maxRepliesPerDiffComment).map {
            WorkspaceDiffCommentReply(id: "r-\($0)", author: "u", body: "b", createdAtUnixMs: Int64($0))
        }
        try await store.upsertDiffComment(WorkspaceDiffCommentRecord(
            id: "full-replies", workspaceID: "ws-cap", filePath: "a.swift", startLine: 1, body: "ok", replies: maxReplies
        ))
        do {
            _ = try await store.appendDiffCommentReply(
                id: "full-replies",
                reply: WorkspaceDiffCommentReply(id: "r-overflow", author: "u", body: "b", createdAtUnixMs: 999)
            )
            XCTFail("Expected invalidInput for reply count overflow")
        } catch let err as WorkspaceStoreError {
            if case .invalidInput = err { /* expected */ } else { XCTFail("Unexpected \(err)") }
        }

        // Inject oversized replies_json directly into SQLite -> decodeReplies must drop safely without decoding.
        try await store.close()
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &rawDB, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        let giantJSON = "[\"" + String(repeating: "z", count: WorkspaceStore.maxRepliesJSONBytes + 64) + "\"]"
        var stmt: OpaquePointer?
        XCTAssertEqual(sqlite3_prepare_v2(rawDB, "UPDATE diff_comments SET replies_json = ? WHERE id = 'full-replies'", -1, &stmt, nil), SQLITE_OK)
        _ = giantJSON.withCString { sqlite3_bind_text(stmt, 1, $0, Int32(giantJSON.utf8.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self)) }
        XCTAssertEqual(sqlite3_step(stmt), SQLITE_DONE)
        sqlite3_finalize(stmt)
        sqlite3_close(rawDB)

        let reopened = try await WorkspaceStore.open(url: url)
        let loaded = try await reopened.listDiffComments(workspaceID: "ws-cap")
        XCTAssertEqual(loaded.first?.replies, [])
        try await reopened.close()
    }
}
