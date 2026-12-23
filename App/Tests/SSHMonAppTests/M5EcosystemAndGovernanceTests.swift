import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class M5EcosystemAndGovernanceTests: XCTestCase {
    private static let fixedNowMs: Int64 = 1_765_100_000_000

    private actor GateSignal {
        private var continuation: CheckedContinuation<Void, Never>?
        private var opened = false

        func wait() async {
            if opened { return }
            await withCheckedContinuation { cont in
                if opened { cont.resume() } else { continuation = cont }
            }
        }

        func open() {
            opened = true
            continuation?.resume()
            continuation = nil
        }
    }

    // MARK: - 1. Demo SHA-256 Hash Chain & Tamper Detection

    @MainActor
    func testDemoAuditHashChainsVerifyAndTamperedEntryFlagsBrokenSeq() async throws {
        let store = EcosystemWorkbenchStore(
            backend: EcosystemBackend.demo(nowProvider: { Self.fixedNowMs }),
            nowMs: { Self.fixedNowMs }
        ).makePanel()

        for teamID in [EcosystemDemoFixtures.coreTeamID, EcosystemDemoFixtures.stagingTeamID] {
            let entries = EcosystemDemoFixtures.makeAuditEntries(teamId: teamID, nowMs: Self.fixedNowMs)
            XCTAssertFalse(entries.isEmpty)
            let result = AuditChainLocalVerifier.verify(teamId: teamID, entries: entries)
            XCTAssertTrue(result.valid, "Demo team \(teamID) must have a valid SHA-256 chain")
            XCTAssertEqual(result.checkedCount, entries.count)
            XCTAssertEqual(result.headSeq, Int64(entries.count))
            XCTAssertEqual(result.headHash.count, 64)

            // Tamper with seq 2 summaryRedacted without recomputing hash.
            var tampered = entries
            let targetIdx = try XCTUnwrap(tampered.firstIndex { $0.seq == 2 })
            tampered[targetIdx].summaryRedacted += " [tampered]"
            let broken = AuditChainLocalVerifier.verify(teamId: teamID, entries: tampered)
            XCTAssertFalse(broken.valid)
            XCTAssertEqual(broken.firstBrokenSeq, 2)
        }

        await store.verifyAuditChain()
        if case let .verified(count, headHash) = store.dualAuditStatus {
            XCTAssertEqual(count, 5)
            XCTAssertEqual(headHash.count, 64)
        } else {
            XCTFail("Expected verified dual audit status, got \(store.dualAuditStatus)")
        }

        // Tampered chain returned by backend produces `.broken(seq: 3, ...)`.
        var tamperedBackend = EcosystemBackend.demo(nowProvider: { Self.fixedNowMs })
        tamperedBackend.listTeamAudit = { tid, _, _, _, _ in
            var entries = EcosystemDemoFixtures.makeAuditEntries(teamId: tid, nowMs: Self.fixedNowMs)
            entries[2].prevHash = String(repeating: "f", count: 64)
            return TeamAuditResponse(entries: entries.reversed(), nextBeforeSeq: 0)
        }
        let tamperedStore = EcosystemWorkbenchStore(backend: tamperedBackend, nowMs: { Self.fixedNowMs }).makePanel()
        await tamperedStore.verifyAuditChain()
        if case let .broken(seq, _) = tamperedStore.dualAuditStatus {
            XCTAssertEqual(seq, 3)
        } else {
            XCTFail("Expected broken seq 3, got \(tamperedStore.dualAuditStatus)")
        }
    }

    // MARK: - 2. Transcript Filtering, Sanitizer Redaction & Truncated Banner

    @MainActor
    func testTranscriptFilteringSanitizerRedactionAndTruncatedState() async {
        var backend = EcosystemBackend.demo(nowProvider: { Self.fixedNowMs })
        backend.isDemo = false
        backend.isMASBuild = false
        backend.fetchSessionTranscript = { sid, _, _ in
            StructuredTranscriptResponse(
                sessionId: sid,
                transport: AgentTransportKind.acp.rawValue,
                nextSeq: 42,
                truncated: true,
                entries: [
                    StructuredTranscriptEntry(
                        seq: 40, sessionId: sid, kind: .thoughtSummary,
                        title: "\u{001B}[31mCheck auth header\u{001B}[0m",
                        bodyRedacted: "Authorization: Bearer synthetic_tok_987654321 and sk-proj-abcdEFGH12345678",
                        occurredAtUnixMs: Self.fixedNowMs - 5_000
                    ),
                    StructuredTranscriptEntry(
                        seq: 41, sessionId: sid, kind: .toolCall,
                        title: "Read key",
                        bodyRedacted: "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQE=\n-----END PRIVATE KEY-----",
                        toolName: "Bash", status: "ok", occurredAtUnixMs: Self.fixedNowMs - 2_000
                    ),
                ]
            )
        }

        let store = EcosystemWorkbenchStore(backend: backend, nowMs: { Self.fixedNowMs }).makePanel()
        await store.refreshTranscript(sessionId: "sess-acp-1")

        XCTAssertTrue(store.transcriptTruncated)
        XCTAssertEqual(store.transcriptNextSeq, 42)
        XCTAssertEqual(store.activeTransportKind, .acp)
        XCTAssertEqual(store.transcriptEntries.count, 2)

        let thought = store.transcriptEntries[0]
        XCTAssertFalse(thought.title.contains("\u{001B}"))
        XCTAssertFalse(thought.bodyRedacted.contains("synthetic_tok_987654321"))
        XCTAssertFalse(thought.bodyRedacted.contains("sk-proj-abcdEFGH12345678"))
        XCTAssertTrue(thought.bodyRedacted.contains(StructuredTranscriptSanitizer.redactedPlaceholder))

        let copied = store.sanitizedCopyTextForVisible()
        XCTAssertFalse(copied.contains("MIIEvQIBADANBgkqhkiG9w0BAQE="))
        XCTAssertFalse(copied.contains("synthetic_tok_987654321"))

        store.transcriptFilter = .thought
        XCTAssertEqual(store.filteredTranscriptEntries.map(\.seq), [40])
        store.transcriptFilter = .tool
        XCTAssertEqual(store.filteredTranscriptEntries.map(\.seq), [41])
        store.transcriptFilter = .error
        XCTAssertTrue(store.filteredTranscriptEntries.isEmpty)
        store.transcriptFilter = .all
        XCTAssertEqual(store.filteredTranscriptEntries.count, 2)
    }

    // MARK: - 3. Sandbox Pre-Flight Validation & Remote Linux resolveSymlinks

    @MainActor
    func testSandboxPreflightRejectsDangerousPathsAndFlagInjectionImages() async throws {
        final class CaptureBox: @unchecked Sendable {
            var resolveSymlinksFlags: [Bool] = []
        }
        let box = CaptureBox()
        var backend = EcosystemBackend.demo(nowProvider: { Self.fixedNowMs })
        backend.isMASBuild = false
        backend.planSandbox = { req, resolveSymlinks in
            box.resolveSymlinksFlags.append(resolveSymlinks)
            let valid = try req.validated(resolveSymlinks: resolveSymlinks)
            return EcosystemDemoFixtures.makeSandboxPlan(for: valid)
        }

        let store = EcosystemWorkbenchStore(backend: backend, nowMs: { Self.fixedNowMs }).makePanel()
        store.selectedBackend = .docker

        for badPath in ["", "relative/repo", "/etc/passwd", "/Users/dev/.ssh", "/var/run/docker.sock", "/Users/dev/../etc"] {
            store.workspacePathInput = badPath
            store.imageInput = ""
            let ok = await store.runSandboxPlan()
            XCTAssertFalse(ok, "Dangerous path '\(badPath)' must fail pre-flight")
            XCTAssertNotNil(store.sandboxValidationError)
        }

        store.workspacePathInput = "/Users/dev/workspace/safe"
        for badImage in ["--privileged", "-v", "ubuntu:latest;rm -rf /", "bad image"] {
            store.imageInput = badImage
            let ok = await store.runSandboxPlan()
            XCTAssertFalse(ok, "Flag-injection image '\(badImage)' must fail pre-flight")
        }
        XCTAssertTrue(box.resolveSymlinksFlags.isEmpty, "Invalid requests must never reach backend")

        // Local symlink pointing to /etc is rejected when resolveSymlinks=true, skipped when remote Linux mode is on.
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("m5-sbx-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let escapeLink = tmpDir.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(atPath: escapeLink.path, withDestinationPath: "/etc")

        store.imageInput = "ghcr.io/airtty/dev:1.0"
        store.workspacePathInput = escapeLink.path
        store.isRemoteLinuxPath = false
        let localBlocked = await store.runSandboxPlan()
        XCTAssertFalse(localBlocked, "Local symlink escape to /etc must be rejected")

        store.isRemoteLinuxPath = true
        let remotePlanned = await store.runSandboxPlan()
        XCTAssertTrue(remotePlanned, "Remote Linux path must pass resolveSymlinks: false")
        XCTAssertEqual(box.resolveSymlinksFlags, [false])

        // DevcontainerSummary strips KEY=VALUE pairs, retaining key names only.
        let dc = DevcontainerSummary(envKeys: ["NODE_ENV", "API_KEY=secret_value", "GOFLAGS", "BAD KEY"])
        XCTAssertEqual(dc.envKeys, ["NODE_ENV", "GOFLAGS"])
    }

    // MARK: - 4. ShareCollabPolicy Invariant N8 (Tier C Hard Guard)

    @MainActor
    func testShareCollabPolicyEnforcesReadonlyAndPermanentTierCLock() async throws {
        let store = EcosystemWorkbenchStore(
            backend: EcosystemBackend.demo(nowProvider: { Self.fixedNowMs }),
            nowMs: { Self.fixedNowMs }
        ).makePanel()
        store.selectedShareId = "share-demo-staging"
        store.setCollabMode(.collabApprove)
        store.setCollabTierA(true)
        store.setCollabTierB(true)

        let collab = try XCTUnwrap(store.collabPolicy)
        XCTAssertTrue(collab.effectiveAllowsTierA)
        XCTAssertTrue(collab.effectiveAllowsTierB)
        XCTAssertFalse(collab.effectiveAllowsPTYInput)
        XCTAssertFalse(collab.allowApprovalTierC)
        XCTAssertFalse(collab.effectiveAllowsTierC)

        // Switching to readonly_spectate force-disables Tier A and Tier B.
        store.setCollabMode(.readonlySpectate)
        store.setCollabTierA(true)
        store.setCollabTierB(true)
        let readonly = try XCTUnwrap(store.collabPolicy)
        XCTAssertFalse(readonly.effectiveAllowsTierA)
        XCTAssertFalse(readonly.effectiveAllowsTierB)
        XCTAssertFalse(readonly.effectiveAllowsTierC)
        XCTAssertFalse(readonly.effectiveAllowsPTYInput)

        // Post-init mutation attempting Tier C fails closed in validated().
        var forged = ShareCollabPolicy(shareId: "share-demo-staging", mode: .collabApprove, allowApprovalTierC: true)
        XCTAssertFalse(forged.allowApprovalTierC)
        forged.allowApprovalTierC = true
        XCTAssertThrowsError(try forged.validated()) { err in
            XCTAssertEqual(err as? ShareCollabPolicyError, .tierCApprovalForbidden)
        }
    }

    // MARK: - 5. TeamRole RBAC & Sole-Owner Guard

    @MainActor
    func testTeamRolePermissionsAndSoleOwnerGuard() async throws {
        XCTAssertFalse(TeamRole.operator.canApproveGates)
        XCTAssertTrue(TeamRole.operator.canOperateSessions)
        XCTAssertTrue(TeamRole.approver.canApproveGates)
        XCTAssertFalse(TeamRole.approver.canOperateSessions)
        XCTAssertFalse(TeamRole.admin.canGrant(.admin))
        XCTAssertFalse(TeamRole.admin.canGrant(.owner))
        XCTAssertFalse(TeamRole.admin.canModify(target: .owner, newRole: .viewer))
        XCTAssertFalse(TeamRole.admin.canModify(target: .admin, newRole: .operator))
        XCTAssertTrue(TeamRole.admin.canModify(target: .operator, newRole: .approver))

        let store = EcosystemWorkbenchStore(
            backend: EcosystemBackend.demo(nowProvider: { Self.fixedNowMs }),
            nowMs: { Self.fixedNowMs }
        ).makePanel()
        let soleOwner = try XCTUnwrap(store.members.first { $0.role == .owner })
        XCTAssertEqual(store.ownerCount, 1)
        XCTAssertFalse(store.canChangeRole(for: soleOwner, to: .admin))
        XCTAssertFalse(store.canRemoveMember(soleOwner))
        let demoted = await store.updateMemberRole(soleOwner, to: .admin)
        XCTAssertFalse(demoted)
        let removed = await store.removeMember(soleOwner)
        XCTAssertFalse(removed)

        // Promoting a second owner lifts the sole-owner guard.
        let admin = try XCTUnwrap(store.members.first { $0.role == .admin })
        let promoted = await store.updateMemberRole(admin, to: .owner)
        XCTAssertTrue(promoted)
        XCTAssertEqual(store.ownerCount, 2)
        XCTAssertTrue(store.canChangeRole(for: soleOwner, to: .admin))
        XCTAssertTrue(store.canRemoveMember(soleOwner))
    }

    // MARK: - 6. MAS Sandbox Backend Restrictions

    @MainActor
    func testMASSandboxBackendReportsUnavailableAndRejectsLivePlan() async throws {
        let masBackend = EcosystemBackend.masSandbox()
        XCTAssertTrue(masBackend.isMASBuild)
        XCTAssertFalse(masBackend.isDemo)

        let backends = try await masBackend.listSandboxBackends()
        XCTAssertEqual(backends.count, 3)
        XCTAssertTrue(backends.allSatisfy { !$0.available && !$0.reason.isEmpty })

        let req = SandboxPlanRequest(backend: .docker, workspacePath: "/Users/dev/workspace/app")
        do {
            _ = try await masBackend.planSandbox(req, false)
            XCTFail("MAS sandbox must reject live planSandbox")
        } catch let err as EcosystemError {
            if case .masSandboxRestricted = err { /* expected */ } else {
                XCTFail("Expected masSandboxRestricted, got \(err)")
            }
        }

        let store = EcosystemWorkbenchStore(backend: masBackend, nowMs: { Self.fixedNowMs }).makePanel()
        store.workspacePathInput = "/Users/dev/workspace/app"
        let ran = await store.runSandboxPlan()
        XCTAssertFalse(ran)
        XCTAssertNotNil(store.sandboxError)
    }

    // MARK: - 7. Concurrent Team-Switch Generation Guard, HTTP 402 & Path Encoding

    @MainActor
    func testConcurrentTeamSwitchPreventsCrossTeamLeakAndMapsHTTP402() async {
        let teamAGate = GateSignal()
        let teamAStarted = GateSignal()
        let teamA = EcosystemDemoFixtures.coreTeamID
        let teamB = EcosystemDemoFixtures.stagingTeamID

        var backend = EcosystemBackend.demo(nowProvider: { Self.fixedNowMs })
        backend.isDemo = false
        backend.listTeamMembers = { tid in
            if tid == teamA {
                await teamAStarted.open()
                await teamAGate.wait()
            }
            return EcosystemDemoFixtures.makeMembers(teamId: tid, nowMs: Self.fixedNowMs)
        }
        backend.addTeamMember = { _, _, _ in
            throw EcosystemError.mapHTTPStatus(402, rawMessage: "team license required for additional seats")
        }

        let store = EcosystemWorkbenchStore(backend: backend, nowMs: { Self.fixedNowMs }).makePanel()
        store.teams = EcosystemDemoFixtures.makeTeams(nowMs: Self.fixedNowMs)

        let slowTaskA = Task { @MainActor in await store.selectTeam(teamA) }
        await teamAStarted.wait()

        // Fast switch to Team B while Team A is still suspended in flight.
        await store.selectTeam(teamB)
        XCTAssertEqual(store.selectedTeamId, teamB)
        XCTAssertTrue(store.members.allSatisfy { $0.teamId == teamB })

        // Release slow Team A request; stale response must be ignored completely.
        await teamAGate.open()
        await slowTaskA.value

        XCTAssertEqual(store.selectedTeamId, teamB)
        XCTAssertFalse(store.members.isEmpty)
        XCTAssertTrue(store.members.allSatisfy { $0.teamId == teamB }, "Stale Team A members must never leak into Team B")
        XCTAssertTrue(store.auditEntries.allSatisfy { $0.teamId == teamB }, "Stale Team A audit must never leak into Team B")
        XCTAssertEqual(store.localAuditVerification?.teamId, teamB)

        // HTTP 402 sets teamLicenseRequired gracefully.
        store.inviteUsernameInput = "new-seat"
        store.inviteRoleInput = .viewer
        let added = await store.inviteMember()
        XCTAssertFalse(added)
        XCTAssertTrue(store.teamLicenseRequired)

        // Account switch wipes all team-scoped state.
        store.resetForAccountSwitch(accountKey: "1|https://api.sshmon.com|usr-other")
        XCTAssertTrue(store.teams.isEmpty)
        XCTAssertTrue(store.members.isEmpty)
        XCTAssertTrue(store.auditEntries.isEmpty)
        XCTAssertFalse(store.teamLicenseRequired)

        // RFC 3986 path segment validation rejects traversal and control chars.
        for badID in ["", "..", "a/../b", "a/b", "a\\b", "id\nid", " padded "] {
            XCTAssertThrowsError(try EcosystemGovernancePath.encodeSegment(badID, field: "teamId"))
        }
        XCTAssertEqual(try? EcosystemGovernancePath.encodeSegment("team:prod+1", field: "teamId"), "team%3Aprod%2B1")

        // Multi-region relay sorting: healthy DESC, weight DESC, rttMsHint ASC.
        let sorted = RelayRegionInfo.sortRecommended(EcosystemDemoFixtures.makeRelays(nowMs: Self.fixedNowMs).reversed())
        XCTAssertEqual(sorted.map(\.regionCode), ["ap-northeast-1", "us-west-2", "eu-central-1"])

        // Fail-closed share collab helper matrix (nil, readonly_spectate, collab_approve, Tier C always false).
        XCTAssertFalse(EcosystemPanelState.canSendPTYInput(for: nil))
        XCTAssertFalse(EcosystemPanelState.canApprove(for: nil, tier: .tierA))
        let roPolicy = ShareCollabPolicy(shareId: "s-1", mode: .readonlySpectate, allowApprovalTierA: true)
        XCTAssertFalse(EcosystemPanelState.canApprove(for: roPolicy, tier: .tierA))
        let caPolicy = ShareCollabPolicy(shareId: "s-1", mode: .collabApprove, allowApprovalTierA: true, allowApprovalTierB: false, allowApprovalTierC: true)
        XCTAssertFalse(EcosystemPanelState.canSendPTYInput(for: caPolicy))
        XCTAssertTrue(EcosystemPanelState.canApprove(for: caPolicy, tier: .tierA))
        XCTAssertFalse(EcosystemPanelState.canApprove(for: caPolicy, tier: .tierB))
        XCTAssertFalse(EcosystemPanelState.canApprove(for: caPolicy, tier: .tierC))

        // HTTP client wire check: exact PUT collab fields (Tier C false), 401/402/404 mapping, and 204 DELETE.
        final class ReqBox: @unchecked Sendable { var lastBody: Data?; var lastAuth: String? }
        let reqBox = ReqBox()
        let http = EcosystemGovernanceHTTPClient(
            sessionProvider: { ("https://api.sshmon.com", "ephemeral-jwt") },
            dataLoader: { req in
                reqBox.lastBody = req.httpBody
                reqBox.lastAuth = req.value(forHTTPHeaderField: "Authorization")
                let url = req.url ?? URL(string: "https://api.sshmon.com")!
                if req.httpMethod == "DELETE" {
                    return (Data(), HTTPURLResponse(url: url, statusCode: 204, httpVersion: nil, headerFields: nil)!)
                }
                let okJSON = Data(#"{"shareId":"s-1","mode":"collab_approve","allowApprovalTierA":true,"allowApprovalTierB":false,"allowApprovalTierC":false,"updatedAtUnixMs":1}"#.utf8)
                return (okJSON, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        let liveBackend = EcosystemBackend.unavailable(governanceClient: http)
        _ = try? await liveBackend.putShareCollab(caPolicy, teamA)
        XCTAssertEqual(reqBox.lastAuth, "Bearer ephemeral-jwt")
        if let body = reqBox.lastBody,
           let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            XCTAssertEqual(obj["allowApprovalTierC"] as? Bool, false)
            XCTAssertEqual(Set(obj.keys), ["mode", "allowApprovalTierA", "allowApprovalTierB", "allowApprovalTierC", "teamId"])
        } else {
            XCTFail("Expected strict JSON body for PUT share collab")
        }
        do {
            try await liveBackend.removeTeamMember(teamA, "m-1")
        } catch {
            XCTFail("HTTP 204 DELETE should succeed cleanly: \(error)")
        }
        XCTAssertEqual(EcosystemError.mapHTTPStatus(401, rawMessage: ""), .notAuthenticated("登录凭证已过期或未登录（401）。"))
        XCTAssertTrue(EcosystemError.mapHTTPStatus(402, rawMessage: "upgrade").isLicenseRequired)
        XCTAssertEqual(EcosystemError.mapHTTPStatus(404, rawMessage: "missing"), .notFound("missing"))
    }
}
