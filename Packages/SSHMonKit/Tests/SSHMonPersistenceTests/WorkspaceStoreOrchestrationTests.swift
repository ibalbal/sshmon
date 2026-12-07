import Foundation
import SQLite3
import XCTest
@testable import SSHMonPersistence

final class WorkspaceStoreOrchestrationTests: XCTestCase, @unchecked Sendable {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-ws-v3-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testRealOnDiskV2ToV3MigrationPreservesDiffCommentsAndIsIdempotent() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("WorkspaceStore.sqlite")

        // Build an authentic on-disk schema v2 database without any v3 tables.
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &rawDB, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil), SQLITE_OK)
        let v2SQL = """
        CREATE TABLE schema_version (version INTEGER PRIMARY KEY, name TEXT NOT NULL, applied_at REAL NOT NULL);
        INSERT INTO schema_version VALUES (1, 'v1_initial_unified_workspace_schema', 1760000000);
        INSERT INTO schema_version VALUES (2, 'v2_diff_comments_and_trusted_configs', 1760000100);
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
          'dc-keep-1', 'ws-alpha', 'Sources/Main.swift', 'new', 42, 45,
          'return result', 'Add guard for empty input', 'open', '[]', 1760000200000, 1760000200000
        );
        CREATE TABLE trusted_configs (
          repo_key TEXT PRIMARY KEY, config_sha256 TEXT NOT NULL,
          trusted_at_ms INTEGER NOT NULL, summary TEXT NOT NULL DEFAULT ''
        );
        INSERT INTO trusted_configs VALUES ('/repo/demo', 'deadbeef', 1760000200000, 'setup');
        PRAGMA user_version = 2;
        """
        XCTAssertEqual(sqlite3_exec(rawDB, v2SQL, nil, nil, nil), SQLITE_OK)
        sqlite3_close(rawDB)

        let store = try await WorkspaceStore.open(url: url)
        let version = try await store.schemaVersion()
        XCTAssertEqual(version, 4)
        let migrations = try await store.appliedMigrations()
        XCTAssertEqual(migrations.map(\.version), [1, 2, 3, 4])
        XCTAssertEqual(migrations[2].name, "v3_orchestration_dag_gates_aiops")
        XCTAssertEqual(migrations[3].name, "v4_ecosystem_transcripts_and_audit_cache")

        // Existing v2 rows must survive migration untouched.
        let comments = try await store.listDiffComments(workspaceID: "ws-alpha")
        XCTAssertEqual(comments.map(\.id), ["dc-keep-1"])
        XCTAssertEqual(comments.first?.body, "Add guard for empty input")
        let trusted = try await store.isConfigHashTrusted(repoKey: "/repo/demo", configSHA256: "deadbeef")
        XCTAssertTrue(trusted)

        // New v3 table works immediately.
        let run = WorkspaceDAGRunRecord(
            id: "run-v3", goal: "Cross-machine build", strategy: .dag,
            status: "running", payloadJSON: #"{"id":"run-v3"}"#, createdAtMs: 1_000
        )
        try await store.upsertDAGRun(run)
        try await store.close()

        // Reopen is idempotent.
        let reopened = try await WorkspaceStore.open(url: url)
        let reopenedMigrations = try await reopened.appliedMigrations()
        XCTAssertEqual(reopenedMigrations.map(\.version), [1, 2, 3, 4])
        let loadedRun = try await reopened.fetchDAGRun(id: "run-v3")
        XCTAssertEqual(loadedRun, run)
        try await reopened.close()
    }

    func testDAGRunsCRUDAndPayloadLimit() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await WorkspaceStore.open(url: dir.appendingPathComponent("ws.sqlite"))

        let r1 = WorkspaceDAGRunRecord(
            id: "r1", goal: "Goal 1", strategy: .autopilot, status: "running",
            payloadJSON: #"{"v":1}"#, createdAtMs: 100, updatedAtMs: 200
        )
        let r2 = WorkspaceDAGRunRecord(
            id: "r2", goal: "Goal 2", strategy: .race, status: "passed",
            payloadJSON: #"{"v":2}"#, createdAtMs: 150, updatedAtMs: 300
        )
        try await store.upsertDAGRun(r1)
        try await store.upsertDAGRun(r2)

        let all = try await store.listDAGRuns()
        XCTAssertEqual(all.map(\.id), ["r2", "r1"])
        let running = try await store.listDAGRuns(status: "running")
        XCTAssertEqual(running.map(\.id), ["r1"])

        var updatedR1 = r1
        updatedR1.status = "passed"
        updatedR1.updatedAtMs = 400
        try await store.upsertDAGRun(updatedR1)
        let fetched = try await store.fetchDAGRun(id: "r1")
        XCTAssertEqual(fetched?.status, "passed")
        XCTAssertEqual(fetched?.createdAtMs, 100)
        XCTAssertEqual(fetched?.updatedAtMs, 400)

        let deleted = try await store.deleteDAGRun(id: "r2")
        let deletedAgain = try await store.deleteDAGRun(id: "r2")
        XCTAssertTrue(deleted)
        XCTAssertFalse(deletedAgain)

        // > 512 KiB payload must fail closed.
        let oversized = String(repeating: "x", count: WorkspaceStore.maxOrchestrationPayloadBytes + 1)
        do {
            try await store.upsertDAGRun(WorkspaceDAGRunRecord(
                id: "huge", goal: "Bad", payloadJSON: oversized, createdAtMs: 1
            ))
            XCTFail("Expected invalidInput for oversized payload")
        } catch let err as WorkspaceStoreError {
            if case .invalidInput = err { /* expected */ } else { XCTFail("Unexpected \(err)") }
        }
        try await store.close()
    }

    func testDecisionGatesCASAlreadyResolvedAndExpiryFailClosed() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await WorkspaceStore.open(url: dir.appendingPathComponent("gates.sqlite"))

        let g1 = WorkspaceDecisionGateRecord(
            id: "g1", runID: "r1", status: .pending, nonce: "n1",
            expiresAtMs: 2_000, payloadJSON: #"{"q":"ship?"}"#, updatedAtMs: 1_000
        )
        let g2 = WorkspaceDecisionGateRecord(
            id: "g2", runID: "r1", status: .pending, nonce: "n2",
            expiresAtMs: 1_500, payloadJSON: #"{"q":"rollback?"}"#, updatedAtMs: 1_000
        )
        try await store.upsertDecisionGate(g1)
        try await store.upsertDecisionGate(g2)

        let pendingAt1200 = try await store.listPendingDecisionGates(runID: "r1", nowUnixMs: 1_200)
        XCTAssertEqual(pendingAt1200.map(\.id), ["g2", "g1"])
        let pendingAt1600 = try await store.listPendingDecisionGates(runID: "r1", nowUnixMs: 1_600)
        XCTAssertEqual(pendingAt1600.map(\.id), ["g1"])

        // CAS approve g1 succeeds once; second resolve returns .alreadyResolved.
        let first = try await store.resolveDecisionGateCAS(
            id: "g1", newStatus: .approved, updatedPayloadJSON: #"{"allow":true}"#, nowUnixMs: 1_300
        )
        guard case .resolved(let resolvedGate) = first else { return XCTFail("Expected .resolved, got \(first)") }
        XCTAssertEqual(resolvedGate.status, .approved)
        XCTAssertEqual(resolvedGate.payloadJSON, #"{"allow":true}"#)

        let second = try await store.resolveDecisionGateCAS(id: "g1", newStatus: .rejected, nowUnixMs: 1_400)
        guard case .alreadyResolved(let existing) = second else { return XCTFail("Expected .alreadyResolved, got \(second)") }
        XCTAssertEqual(existing.status, .approved)

        // CAS past expiry fails closed and persists expired status.
        let exp = try await store.resolveDecisionGateCAS(id: "g2", newStatus: .approved, nowUnixMs: 1_500)
        guard case .expired(let expiredGate) = exp else { return XCTFail("Expected .expired, got \(exp)") }
        XCTAssertEqual(expiredGate.status, .expired)

        let remaining = try await store.listPendingDecisionGates(runID: "r1")
        XCTAssertTrue(remaining.isEmpty)

        let missing = try await store.resolveDecisionGateCAS(id: "missing", newStatus: .approved, nowUnixMs: 1_500)
        XCTAssertEqual(missing, .notFound)

        do {
            _ = try await store.resolveDecisionGateCAS(id: "g1", newStatus: .pending, nowUnixMs: 1_500)
            XCTFail("Expected invalidInput for pending status")
        } catch let err as WorkspaceStoreError {
            if case .invalidInput = err { /* expected */ } else { XCTFail("Unexpected \(err)") }
        }
        try await store.close()
    }

    func testAIOpsIncidentsAndThirtyMinuteCooldownQuery() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await WorkspaceStore.open(url: dir.appendingPathComponent("aiops.sqlite"))

        let t0: Int64 = 1_765_000_000_000
        let thirtyMinMs: Int64 = 1_800_000

        let primary = WorkspaceAIOpsIncidentRecord(
            id: "inc-1", nodeID: "linux-01", metricKind: "memory",
            incidentKey: "linux-01|memory|oom-7", deduplicated: false,
            createdAtMs: t0, payloadJSON: #"{"summary":"high mem"}"#
        )
        try await store.insertAIOpsIncident(primary)

        // Deduplicated suppression 10 min later must NOT extend cooldown window.
        let suppressed = WorkspaceAIOpsIncidentRecord(
            id: "inc-2", nodeID: "linux-01", metricKind: "memory",
            incidentKey: "linux-01|memory|oom-7", deduplicated: true,
            createdAtMs: t0 + 600_000, payloadJSON: #"{"dedup":true}"#
        )
        try await store.insertAIOpsIncident(suppressed)

        // Active at t0 + 29m59.999s
        let activeBefore = try await store.isAIOpsCooldownActive(
            nodeID: "linux-01", metricKind: "memory", nowUnixMs: t0 + thirtyMinMs - 1
        )
        XCTAssertTrue(activeBefore)

        // Inactive at exact t0 + 30m00.000s (because inc-2 was deduplicated)
        let activeAtEdge = try await store.isAIOpsCooldownActive(
            nodeID: "linux-01", metricKind: "memory", nowUnixMs: t0 + thirtyMinMs
        )
        XCTAssertFalse(activeAtEdge)

        // Different metric kind or node is not suppressed.
        let otherMetric = try await store.isAIOpsCooldownActive(
            nodeID: "linux-01", metricKind: "disk", nowUnixMs: t0 + 60_000
        )
        XCTAssertFalse(otherMetric)
        let otherKey = try await store.isAIOpsCooldownActive(
            nodeID: "linux-01", metricKind: "memory", incidentKey: "linux-01|memory|other", nowUnixMs: t0 + 60_000
        )
        XCTAssertFalse(otherKey)

        let listed = try await store.listAIOpsIncidents(nodeID: "linux-01", metricKind: "memory")
        XCTAssertEqual(listed.map(\.id), ["inc-2", "inc-1"])

        // Duplicate primary key rejected.
        do {
            try await store.insertAIOpsIncident(primary)
            XCTFail("Expected uniqueConstraintViolation")
        } catch let err as WorkspaceStoreError {
            XCTAssertEqual(err, .uniqueConstraintViolation)
        }
        try await store.close()
    }
}
