import Foundation
import SQLite3
import XCTest
@testable import SSHMonPersistence

final class WorkspaceStoreTests: XCTestCase, @unchecked Sendable {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-workspace-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testWALSchemaVersionPermissionsAndDowngradeProtection() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("WorkspaceStore.sqlite")

        let store = try await WorkspaceStore.open(url: url)
        let mode = try await store.journalMode()
        XCTAssertEqual(mode, "wal")

        let version = try await store.schemaVersion()
        XCTAssertEqual(version, WorkspaceStore.currentSchemaVersion)

        let migrations = try await store.appliedMigrations()
        XCTAssertEqual(migrations.map(\.version), [1, 2, 3, 4])
        XCTAssertEqual(migrations[0].name, "v1_initial_unified_workspace_schema")
        XCTAssertEqual(migrations[1].name, "v2_diff_comments_and_trusted_configs")
        XCTAssertEqual(migrations[2].name, "v3_orchestration_dag_gates_aiops")
        XCTAssertEqual(migrations[3].name, "v4_ecosystem_transcripts_and_audit_cache")

        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let perms = attrs[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)
        try await store.close()

        // Bump PRAGMA user_version above supported version -> must reject downgrade
        var rawDB: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(url.path, &rawDB, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(rawDB, "PRAGMA user_version = 99;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(rawDB)

        do {
            _ = try await WorkspaceStore.open(url: url)
            XCTFail("Expected unsupportedSchemaVersion")
        } catch let error as WorkspaceStoreError {
            XCTAssertEqual(error, .unsupportedSchemaVersion(99))
        }
    }

    func testFullCRUDRoundTripAndPersistenceAcrossReopen() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("WorkspaceStore.sqlite")
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        let store = try await WorkspaceStore.open(url: url)
        let local = try await store.ensureLocalNode(now: t0)
        XCTAssertTrue(local.isDefaultLocal)
        XCTAssertEqual(local.displayName, "This Mac")
        let localAgain = try await store.ensureLocalNode(displayName: "Ignored", now: t0.addingTimeInterval(10))
        XCTAssertEqual(localAgain.displayName, "This Mac")

        let remote = WorkspaceNodeRecord(
            id: "node-gpu-01",
            displayName: "gpu-01",
            kind: .mesh,
            tier: .meshNetd,
            host: "203.0.113.10",
            port: 2222,
            username: "ml",
            meshPeerNodeID: "peer-uuid-1",
            capabilities: ["netd", "gpu", "sftp"],
            selfPolicySignedJSON: #"{"allowHostPTY":true}"#,
            maxConcurrentAgents: 6,
            lastSeenAt: t0,
            createdAt: t0,
            updatedAt: t0
        )
        try await store.upsertNode(remote)

        let project = WorkspaceProjectRecord(
            id: "proj-airtty",
            nodeID: local.id,
            name: "airtty",
            rootPath: "/Users/dev/airtty",
            defaultBranch: "main",
            defaultAgent: .claude,
            trustedConfigSHA256: "abc123def456",
            trustedConfigApprovedAt: t0,
            createdAt: t0,
            updatedAt: t0
        )
        try await store.upsertProject(project)

        let workspace = WorkspaceRecord(
            id: "ws-auth",
            projectID: project.id,
            nodeID: local.id,
            title: "feat/auth",
            branch: "feat/auth",
            worktreePath: "/Users/dev/wt/feat-auth",
            baseCommit: "756cb9e",
            state: .active,
            source: "manual",
            permissionMode: "approve_first",
            createdAt: t0,
            updatedAt: t0
        )
        try await store.upsertWorkspace(workspace)
        let slept = try await store.updateWorkspaceState(
            id: workspace.id,
            state: .sleep,
            resumeRecordJSON: #"{"agentSession":"cs-1"}"#,
            now: t0.addingTimeInterval(5)
        )
        XCTAssertTrue(slept)

        let wsSession = WorkspaceSessionRecord(
            id: "sess-1",
            ptySessionID: "mpty-001",
            workspaceID: workspace.id,
            nodeID: local.id,
            title: "claude · feat/auth",
            cwd: workspace.worktreePath,
            agentKind: .agy,
            integrationTier: .l1BlockingAPI,
            turnState: .working,
            connState: .attached,
            receivedBytes: 8_192,
            ringCapacityBytes: 2_097_152,
            createdAt: t0,
            updatedAt: t0
        )
        let adhocSession = WorkspaceSessionRecord(
            id: "sess-adhoc",
            ptySessionID: "mpty-adhoc",
            workspaceID: nil,
            nodeID: remote.id,
            title: "zsh",
            cwd: "/home/ml",
            agentKind: .none,
            integrationTier: .raw,
            turnState: .none,
            connState: .attached,
            createdAt: t0,
            updatedAt: t0
        )
        try await store.upsertSession(wsSession)
        try await store.upsertSession(adhocSession)

        // Orthogonal update: going hostOffline preserves `turnState == .working`!
        let connUpdated = try await store.updateSessionConnectionState(
            id: wsSession.id,
            connState: .hostOffline,
            receivedBytes: 12_288,
            detachedAt: t0.addingTimeInterval(30),
            now: t0.addingTimeInterval(30)
        )
        XCTAssertTrue(connUpdated)

        let run = WorkspaceRunRecord(
            id: "run-1",
            coordinatorWorkspaceID: workspace.id,
            title: "Auth refactor",
            goalPrompt: "Refactor token verifier and add unit tests",
            strategy: "autopilot",
            planJSON: #"{"steps":["a","b"]}"#,
            status: .running,
            summary: "1/2 done",
            autoStart: true,
            createdAt: t0,
            updatedAt: t0
        )
        try await store.upsertRun(run)

        let approval = WorkspaceApprovalRecord(
            approvalID: "apr-1",
            sessionID: wsSession.id,
            workspaceID: workspace.id,
            nonce: "nonce-1",
            toolName: "Bash",
            toolCategory: "git",
            riskTier: .high,
            policyAction: .forceAsk,
            policyRuleID: "tier-c-git-push",
            commandPreview: "git push origin feat/auth",
            status: .pending,
            expiresAt: t0.addingTimeInterval(300),
            createdAt: t0,
            updatedAt: t0
        )
        try await store.upsertApproval(approval)

        let event = WorkspaceEventRecord(
            eventID: "evt-1",
            seq: 1,
            eventType: "approval.requested",
            sessionID: wsSession.id,
            workspaceID: workspace.id,
            nodeID: local.id,
            agentKind: .agy,
            source: "adapter_l1",
            summaryRedacted: "git push awaiting approval",
            approvalID: approval.approvalID,
            payloadJSON: #"{"risk":"high"}"#,
            occurredAt: t0
        )
        let eventInserted = try await store.appendEvent(event)
        XCTAssertTrue(eventInserted)

        let snippet = WorkspaceSnippetRecord(
            id: "snip-1",
            title: "Tail Docker",
            commandTemplate: "docker logs -f {{container}}",
            category: "容器",
            tags: ["docker", "logs"],
            autoExecute: true,
            serverScopeIDs: [remote.id],
            isBuiltIn: false,
            version: 1,
            createdAt: t0,
            updatedAt: t0
        )
        try await store.upsertSnippet(snippet)

        try await store.close()
        try await store.close() // idempotent
        do {
            _ = try await store.listNodes()
            XCTFail("Expected .closed error")
        } catch let error as WorkspaceStoreError {
            XCTAssertEqual(error, .closed)
        }

        // Reopen and verify all persisted rows survived cleanly
        let reopened = try await WorkspaceStore.open(url: url)
        let nodes = try await reopened.listNodes()
        XCTAssertEqual(nodes.map(\.id), [local.id, remote.id])
        XCTAssertEqual(nodes[1].capabilities, ["netd", "gpu", "sftp"])

        let projects = try await reopened.listProjects(nodeID: local.id)
        XCTAssertEqual(projects.first?.trustedConfigSHA256, "abc123def456")

        let sleeping = try await reopened.listWorkspaces(projectID: project.id, state: .sleep)
        XCTAssertEqual(sleeping.count, 1)
        XCTAssertEqual(sleeping[0].resumeRecordJSON, #"{"agentSession":"cs-1"}"#)

        let maybeSession = try await reopened.session(byPTYSessionID: "mpty-001")
        let restoredSession = try XCTUnwrap(maybeSession)
        XCTAssertEqual(restoredSession.agentKind, .agy)
        XCTAssertEqual(restoredSession.turnState, .working)
        XCTAssertEqual(restoredSession.connState, .hostOffline)
        XCTAssertEqual(restoredSession.receivedBytes, 12_288)

        let runs = try await reopened.listRuns(status: .running)
        XCTAssertEqual(runs.count, 1)
        XCTAssertTrue(runs[0].autoStart)

        let maybeApproval = try await reopened.approval(id: "apr-1")
        let restoredApproval = try XCTUnwrap(maybeApproval)
        XCTAssertEqual(restoredApproval.riskTier, .high)
        XCTAssertEqual(restoredApproval.policyAction, .forceAsk)

        let events = try await reopened.listEvents(sessionID: wsSession.id)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].approvalID, "apr-1")

        let snippets = try await reopened.listSnippets()
        XCTAssertEqual(snippets.count, 1)
        XCTAssertEqual(snippets[0].tags, ["docker", "logs"])
        try await reopened.close()
    }

    func testForeignKeysCascadesAndUniqueConstraints() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await WorkspaceStore.open(url: dir.appendingPathComponent("ws.sqlite"))
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)

        do {
            try await store.upsertProject(WorkspaceProjectRecord(
                id: "p-orphan", nodeID: "missing-node", name: "x", rootPath: "/x"
            ))
            XCTFail("Expected foreignKeyViolation")
        } catch let err as WorkspaceStoreError {
            XCTAssertEqual(err, .foreignKeyViolation)
        }

        let node = try await store.ensureLocalNode(now: t0)

        do {
            try await store.upsertNode(WorkspaceNodeRecord(
                id: "local-dup",
                displayName: "Dup Mac",
                kind: .local,
                tier: .lanSMLD,
                isDefaultLocal: true
            ))
            XCTFail("Expected uniqueConstraintViolation")
        } catch let err as WorkspaceStoreError {
            XCTAssertEqual(err, .uniqueConstraintViolation)
        }

        do {
            try await store.upsertNode(WorkspaceNodeRecord(
                id: "bad-port",
                displayName: "Bad",
                kind: .ssh,
                tier: .zeroInstallSSH,
                port: 70_000
            ))
            XCTFail("Expected checkConstraintViolation")
        } catch let err as WorkspaceStoreError {
            XCTAssertEqual(err, .checkConstraintViolation)
        }

        let project = WorkspaceProjectRecord(id: "p1", nodeID: node.id, name: "repo", rootPath: "/repo")
        try await store.upsertProject(project)
        let ws = WorkspaceRecord(id: "w1", projectID: project.id, nodeID: node.id, title: "t", branch: "b", worktreePath: "/wt/b")
        try await store.upsertWorkspace(ws)

        let s1 = WorkspaceSessionRecord(id: "s1", ptySessionID: "mpty-1", workspaceID: ws.id, nodeID: node.id, title: "ws-term")
        let s2 = WorkspaceSessionRecord(id: "s2", ptySessionID: "mpty-2", workspaceID: nil, nodeID: node.id, title: "adhoc")
        try await store.upsertSession(s1)
        try await store.upsertSession(s2)

        do {
            try await store.upsertSession(WorkspaceSessionRecord(
                id: "s3", ptySessionID: "mpty-1", nodeID: node.id, title: "dup-pty"
            ))
            XCTFail("Expected uniqueConstraintViolation")
        } catch let err as WorkspaceStoreError {
            XCTAssertEqual(err, .uniqueConstraintViolation)
        }

        try await store.upsertRun(WorkspaceRunRecord(id: "r1", coordinatorWorkspaceID: ws.id, title: "r", goalPrompt: "go"))
        try await store.upsertApproval(WorkspaceApprovalRecord(
            approvalID: "a1", sessionID: s1.id, workspaceID: ws.id,
            riskTier: .medium, policyAction: .ask, commandPreview: "rm a",
            expiresAt: t0.addingTimeInterval(60)
        ))
        try await store.appendEvent(WorkspaceEventRecord(
            eventID: "e1", seq: 1, eventType: "turn.working", sessionID: s1.id, workspaceID: ws.id, nodeID: node.id
        ))

        let deletedWS = try await store.deleteWorkspace(id: ws.id)
        XCTAssertTrue(deletedWS)
        let s1After = try await store.session(byPTYSessionID: "mpty-1")
        let s2After = try await store.session(byPTYSessionID: "mpty-2")
        let a1After = try await store.approval(id: "a1")
        let e1After = try await store.listEvents(sessionID: s1.id)
        XCTAssertNil(s1After)
        XCTAssertNotNil(s2After)
        XCTAssertNil(a1After)
        XCTAssertTrue(e1After.isEmpty)
        let runs = try await store.listRuns()
        XCTAssertEqual(runs.count, 1)
        XCTAssertNil(runs[0].coordinatorWorkspaceID)

        let deletedNode = try await store.deleteNode(id: node.id)
        XCTAssertTrue(deletedNode)
        let remainingProjects = try await store.listProjects()
        let remainingSessions = try await store.listSessions()
        XCTAssertTrue(remainingProjects.isEmpty)
        XCTAssertTrue(remainingSessions.isEmpty)
        try await store.close()
    }

    func testEventIdempotencyStillEnforcesForeignKeys() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await WorkspaceStore.open(url: dir.appendingPathComponent("ws.sqlite"))
        let node = try await store.ensureLocalNode()
        let sess = WorkspaceSessionRecord(id: "s1", ptySessionID: "mpty-1", nodeID: node.id, title: "claude", agentKind: .claude)
        try await store.upsertSession(sess)

        let e1 = WorkspaceEventRecord(eventID: "evt-1", seq: 1, eventType: "session.started", sessionID: sess.id, nodeID: node.id, agentKind: .claude)
        let e1DupID = WorkspaceEventRecord(eventID: "evt-1", seq: 2, eventType: "turn.working", sessionID: sess.id, nodeID: node.id, agentKind: .claude)
        let e1DupSeq = WorkspaceEventRecord(eventID: "evt-2", seq: 1, eventType: "turn.working", sessionID: sess.id, nodeID: node.id, agentKind: .claude)
        let e3 = WorkspaceEventRecord(eventID: "evt-3", seq: 3, eventType: "turn.completed", sessionID: sess.id, nodeID: node.id, agentKind: .claude)

        let inserted = try await store.appendEvents([e1, e1DupID, e1DupSeq, e3])
        XCTAssertEqual(inserted, 2)
        let maxSeq = try await store.latestEventSeq(sessionID: sess.id)
        XCTAssertEqual(maxSeq, 3)
        let after1 = try await store.listEvents(sessionID: sess.id, afterSeq: 1)
        XCTAssertEqual(after1.map(\.eventID), ["evt-3"])

        do {
            _ = try await store.appendEvent(WorkspaceEventRecord(
                eventID: "evt-orphan", seq: 1, eventType: "session.started", sessionID: "missing-session", nodeID: node.id
            ))
            XCTFail("Expected foreignKeyViolation for unknown session")
        } catch let err as WorkspaceStoreError {
            XCTAssertEqual(err, .foreignKeyViolation)
        }
        try await store.close()
    }

    func testApprovalResolutionExpirySnippetLWWAndRetention() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let policy = WorkspaceRetentionPolicy(
            maxEventsPerSession: 2,
            eventMaxAge: 3_600,
            resolvedApprovalMaxAge: 3_600,
            deletedSnippetTombstoneMaxAge: 3_600,
            detachedSessionMaxAge: 12 * 3_600
        )
        let store = try await WorkspaceStore.open(url: dir.appendingPathComponent("ws.sqlite"), retention: policy)
        let t0 = Date(timeIntervalSince1970: 1_760_000_000)
        let node = try await store.ensureLocalNode(now: t0)
        let activeSess = WorkspaceSessionRecord(id: "s-active", ptySessionID: "mpty-a", nodeID: node.id, title: "a", connState: .attached, createdAt: t0, updatedAt: t0)
        let staleDetached = WorkspaceSessionRecord(id: "s-stale", ptySessionID: "mpty-b", nodeID: node.id, title: "b", connState: .detachedAlive, detachedAt: t0, createdAt: t0, updatedAt: t0)
        let freshDetached = WorkspaceSessionRecord(id: "s-fresh", ptySessionID: "mpty-c", nodeID: node.id, title: "c", connState: .detachedAlive, detachedAt: t0.addingTimeInterval(10 * 3_600), createdAt: t0, updatedAt: t0)
        try await store.upsertSession(activeSess)
        try await store.upsertSession(staleDetached)
        try await store.upsertSession(freshDetached)

        let sig = Data([0xAA, 0xBB, 0xCC])
        try await store.upsertApproval(WorkspaceApprovalRecord(
            approvalID: "apr-ok", sessionID: activeSess.id, riskTier: .medium, policyAction: .ask,
            commandPreview: "npm publish", expiresAt: t0.addingTimeInterval(300), createdAt: t0, updatedAt: t0
        ))
        try await store.upsertApproval(WorkspaceApprovalRecord(
            approvalID: "apr-late", sessionID: activeSess.id, riskTier: .high, policyAction: .forceAsk,
            commandPreview: "rm -rf /tmp/x", expiresAt: t0.addingTimeInterval(60), createdAt: t0, updatedAt: t0
        ))
        try await store.upsertApproval(WorkspaceApprovalRecord(
            approvalID: "apr-future", sessionID: activeSess.id, riskTier: .low, policyAction: .autoAllow,
            commandPreview: "git status", expiresAt: t0.addingTimeInterval(20 * 3_600), createdAt: t0, updatedAt: t0
        ))

        let firstResolve = try await store.resolveApproval(
            id: "apr-ok", status: .approved, decisionSource: "user_mobile",
            decisionSignature: sig, now: t0.addingTimeInterval(10)
        )
        XCTAssertTrue(firstResolve)
        let secondResolve = try await store.resolveApproval(
            id: "apr-ok", status: .denied, decisionSource: "user_mac",
            now: t0.addingTimeInterval(20)
        )
        XCTAssertFalse(secondResolve)
        let maybeResolved = try await store.approval(id: "apr-ok")
        let resolved = try XCTUnwrap(maybeResolved)
        XCTAssertEqual(resolved.status, .approved)
        XCTAssertEqual(resolved.decisionSignature, sig)

        let lateResolve = try await store.resolveApproval(
            id: "apr-late", status: .approved, decisionSource: "user_mac",
            now: t0.addingTimeInterval(120)
        )
        XCTAssertFalse(lateResolve)

        let cleanupNow = t0.addingTimeInterval(13 * 3_600)
        let batch = [
            WorkspaceEventRecord(eventID: "e-old", seq: 1, eventType: "session.started", sessionID: activeSess.id, nodeID: node.id, occurredAt: t0),
            WorkspaceEventRecord(eventID: "e-2", seq: 2, eventType: "turn.working", sessionID: activeSess.id, nodeID: node.id, occurredAt: cleanupNow.addingTimeInterval(-30)),
            WorkspaceEventRecord(eventID: "e-3", seq: 3, eventType: "turn.working", sessionID: activeSess.id, nodeID: node.id, occurredAt: cleanupNow.addingTimeInterval(-20)),
            WorkspaceEventRecord(eventID: "e-4", seq: 4, eventType: "turn.completed", sessionID: activeSess.id, nodeID: node.id, occurredAt: cleanupNow.addingTimeInterval(-10)),
        ]
        let batchCount = try await store.appendEvents(batch)
        XCTAssertEqual(batchCount, 4)

        let sBase = WorkspaceSnippetRecord(id: "sn-1", title: "v1", commandTemplate: "ls", version: 1, createdAt: t0, updatedAt: t0)
        let sStale = WorkspaceSnippetRecord(id: "sn-1", title: "stale", commandTemplate: "pwd", version: 9, createdAt: t0, updatedAt: t0.addingTimeInterval(-10))
        let sTieWin = WorkspaceSnippetRecord(id: "sn-1", title: "v2", commandTemplate: "ls -la", version: 2, createdAt: t0, updatedAt: t0)
        let baseMerged = try await store.mergeSnippetLWW(sBase)
        let staleMerged = try await store.mergeSnippetLWW(sStale)
        let tieMerged = try await store.mergeSnippetLWW(sTieWin)
        XCTAssertTrue(baseMerged)
        XCTAssertFalse(staleMerged)
        XCTAssertTrue(tieMerged)
        let currentSnippets = try await store.listSnippets()
        XCTAssertEqual(currentSnippets.first?.title, "v2")

        let tombstoned = try await store.softDeleteSnippet(id: "sn-1", at: t0.addingTimeInterval(5))
        XCTAssertTrue(tombstoned)
        let activeSnippets = try await store.listSnippets(includeDeleted: false)
        XCTAssertTrue(activeSnippets.isEmpty)
        let withTombstone = try await store.listSnippets(includeDeleted: true, modifiedSince: t0.addingTimeInterval(5))
        XCTAssertEqual(withTombstone.count, 1)
        XCTAssertEqual(withTombstone[0].version, 3)
        XCTAssertNotNil(withTombstone[0].deletedAt)

        let report = try await store.applyRetention(now: cleanupNow)
        XCTAssertEqual(report.expiredApprovals, 1)
        XCTAssertEqual(report.deletedApprovals, 1)
        XCTAssertEqual(report.deletedEvents, 2)
        XCTAssertEqual(report.deletedSnippetTombstones, 1)
        XCTAssertEqual(report.deletedDetachedSessions, 1)

        let maybeLate = try await store.approval(id: "apr-late")
        let late = try XCTUnwrap(maybeLate)
        XCTAssertEqual(late.status, .expired)
        XCTAssertEqual(late.decisionSource, "timeout_deny")
        let retainedEvents = try await store.listEvents(sessionID: activeSess.id)
        XCTAssertEqual(retainedEvents.map(\.eventID), ["e-3", "e-4"])
        let retainedSessions = try await store.listSessions()
        XCTAssertEqual(Set(retainedSessions.map(\.id)), ["s-active", "s-fresh"])
        try await store.close()
    }

    @MainActor
    func testAsyncOpenAndConcurrentWritesFromMainActor() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try await WorkspaceStore.open(url: dir.appendingPathComponent("concurrent.sqlite"))
        let node = try await store.ensureLocalNode()
        let sess = WorkspaceSessionRecord(id: "s-conc", ptySessionID: "mpty-conc", nodeID: node.id, title: "conc")
        try await store.upsertSession(sess)

        try await withThrowingTaskGroup(of: Bool.self) { group in
            for i in 1...40 {
                group.addTask {
                    try await store.appendEvent(WorkspaceEventRecord(
                        eventID: "evt-\(i)",
                        seq: Int64(i),
                        eventType: "turn.working",
                        sessionID: sess.id,
                        nodeID: node.id
                    ))
                }
            }
            var count = 0
            for try await ok in group where ok { count += 1 }
            XCTAssertEqual(count, 40)
        }
        let maxSeq = try await store.latestEventSeq(sessionID: sess.id)
        XCTAssertEqual(maxSeq, 40)
        try await store.close()
    }
}
