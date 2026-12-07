import Foundation
import XCTest
@testable import SSHMonCore

final class M5EcosystemCoreTests: XCTestCase {
    // MARK: - RBAC & Team Summary

    func testTeamRoleHierarchyPermissionsAndEscalationBlocks() {
        let ordered: [TeamRole] = [.viewer, .approver, .operator, .admin, .owner]
        XCTAssertEqual(ordered.reversed().sorted(), ordered)

        XCTAssertTrue(TeamRole.owner.canManageMembers && TeamRole.owner.canExportAudit && TeamRole.owner.canManageConnectors)
        XCTAssertTrue(TeamRole.admin.canManageMembers && TeamRole.admin.canExportAudit && TeamRole.admin.canManageConnectors)
        XCTAssertFalse(TeamRole.operator.canManageMembers || TeamRole.operator.canExportAudit || TeamRole.operator.canManageConnectors)
        XCTAssertTrue(TeamRole.operator.canOperateSessions)
        XCTAssertFalse(TeamRole.operator.canApproveGates)
        XCTAssertFalse(TeamRole.approver.canOperateSessions)
        XCTAssertTrue(TeamRole.approver.canApproveGates)
        XCTAssertFalse(TeamRole.viewer.canOperateSessions || TeamRole.viewer.canApproveGates)

        // Admin cannot touch owner or peer admin, nor assign owner/admin.
        XCTAssertFalse(TeamRole.admin.canModify(target: .owner, newRole: .viewer))
        XCTAssertFalse(TeamRole.admin.canModify(target: .admin, newRole: .operator))
        XCTAssertFalse(TeamRole.admin.canModify(target: .operator, newRole: .admin))
        XCTAssertFalse(TeamRole.admin.canModify(target: .viewer, newRole: .owner))
        XCTAssertTrue(TeamRole.admin.canModify(target: .viewer, newRole: .operator))
        XCTAssertTrue(TeamRole.admin.canModify(target: .operator, newRole: .approver))
        XCTAssertFalse(TeamRole.admin.canGrant(.admin) || TeamRole.admin.canGrant(.owner))
        XCTAssertTrue(TeamRole.admin.canGrant(.operator) && TeamRole.admin.canGrant(.approver) && TeamRole.admin.canGrant(.viewer))
        XCTAssertFalse(TeamRole.admin.canRemove(target: .owner, ownerCount: 2))
        XCTAssertFalse(TeamRole.admin.canRemove(target: .admin, ownerCount: 2))
        XCTAssertTrue(TeamRole.admin.canRemove(target: .operator, ownerCount: 1))

        // Sole owner protection.
        XCTAssertTrue(TeamRole.owner.canModify(target: .admin, newRole: .owner))
        XCTAssertFalse(TeamRole.owner.canModify(target: .owner, newRole: .admin, ownerCount: 1))
        XCTAssertTrue(TeamRole.owner.canModify(target: .owner, newRole: .admin, ownerCount: 2))
        XCTAssertFalse(TeamRole.owner.canRemove(target: .owner, ownerCount: 1))
        XCTAssertTrue(TeamRole.owner.canRemove(target: .owner, ownerCount: 2))

        // Lower roles cannot modify, grant, or remove anyone.
        for lowRole in [TeamRole.operator, .approver, .viewer] {
            XCTAssertFalse(lowRole.canModify(target: .viewer, newRole: .viewer))
            XCTAssertFalse(lowRole.canGrant(.viewer))
            XCTAssertFalse(lowRole.canRemove(target: .viewer, ownerCount: 2))
        }
    }

    func testTeamSummarySlugAndNameValidation() {
        XCTAssertTrue(TeamSummary.isValidSlug("ab"))
        XCTAssertTrue(TeamSummary.isValidSlug("airtty-core-01"))
        XCTAssertTrue(TeamSummary.isValidSlug("a" + String(repeating: "b", count: 47)))

        XCTAssertFalse(TeamSummary.isValidSlug(""))
        XCTAssertFalse(TeamSummary.isValidSlug("a"))
        XCTAssertFalse(TeamSummary.isValidSlug("a" + String(repeating: "b", count: 48)))
        XCTAssertFalse(TeamSummary.isValidSlug("-leading"))
        XCTAssertFalse(TeamSummary.isValidSlug("UpperCase"))
        XCTAssertFalse(TeamSummary.isValidSlug("under_score"))
        XCTAssertFalse(TeamSummary.isValidSlug("slug\n"))
        XCTAssertFalse(TeamSummary.isValidSlug("团队"))

        XCTAssertTrue(TeamSummary.isValidName("Core Platform"))
        XCTAssertFalse(TeamSummary.isValidName("   "))
        XCTAssertFalse(TeamSummary.isValidName(String(repeating: "x", count: 81)))
        XCTAssertFalse(TeamSummary.isValidName("bad\nname"))
    }

    // MARK: - SHA-256 Audit Chain Verifier (Go 1.24 json.Marshal Parity)

    func testAuditChainLocalVerifierMatchesGoGoldenVectors() {
        // Golden vectors generated directly with Go 1.24.3 `encoding/json.Marshal` + `crypto/sha256`.
        let expectedHash1 = "48993445d74b42c870cfb78df6b4cff63a2f9e3974de1305df8c4b217811e8f3"
        let expectedHash2 = "053f912bfb5d751ec75377b097b9b61f2d7734b44bed05da7d2d86d844d0b02e"

        let e1 = TeamAuditEntry(
            seq: 1,
            id: "aud-1",
            teamId: "team-1",
            actorUserId: "usr-1",
            actorUsername: "alice",
            action: "team.created",
            targetType: "team",
            targetId: "team-1",
            summaryRedacted: "Created team",
            prevHash: AuditChainLocalVerifier.genesisPrevHash,
            entryHash: expectedHash1,
            createdAtUnixMs: 1_760_000_000_123
        )
        let trickySummary = "你好🚀\nline2\r\t\"\\/\u{0008}\u{000C}\u{0000}\u{001F}\u{007F}\u{2028}\u{2029}"
        let e2 = TeamAuditEntry(
            seq: 2,
            id: "aud-2",
            teamId: "team-1",
            actorUserId: "usr-2",
            actorUsername: "bob",
            action: "member.added",
            targetType: "member",
            targetId: "mem/a&b<c>d",
            summaryRedacted: trickySummary,
            prevHash: expectedHash1,
            entryHash: expectedHash2,
            createdAtUnixMs: 1_760_000_000_456
        )

        XCTAssertEqual(AuditChainLocalVerifier.computeEntryHash(for: e1), expectedHash1)
        XCTAssertEqual(AuditChainLocalVerifier.computeEntryHash(for: e2), expectedHash2)
        let payload2 = AuditChainLocalVerifier.canonicalPayload(for: e2)
        XCTAssertTrue(payload2.contains(#""mem/a\u0026b\u003cc\u003ed""#))
        XCTAssertTrue(payload2.contains(#"\u2028\u2029"#))

        // Empty chain is valid.
        let emptyResult = AuditChainLocalVerifier.verify(teamId: "team-1", entries: [])
        XCTAssertTrue(emptyResult.valid)
        XCTAssertEqual(emptyResult.checkedCount, 0)

        // Works regardless of ascending or descending pagination order.
        let validDesc = AuditChainLocalVerifier.verify(teamId: "team-1", entries: [e2, e1])
        XCTAssertTrue(validDesc.valid)
        XCTAssertEqual(validDesc.checkedCount, 2)
        XCTAssertEqual(validDesc.headSeq, 2)
        XCTAssertEqual(validDesc.headHash, expectedHash2)
        XCTAssertNil(validDesc.error)

        // Tampered summary fails closed.
        var tampered = e2
        tampered.summaryRedacted = "modified"
        let tamperRes = AuditChainLocalVerifier.verify(teamId: "team-1", entries: [e1, tampered])
        XCTAssertFalse(tamperRes.valid)
        XCTAssertEqual(tamperRes.firstBrokenSeq, 2)
        XCTAssertEqual(tamperRes.checkedCount, 1)

        // Broken prevHash link fails closed.
        var brokenPrev = e2
        brokenPrev.prevHash = AuditChainLocalVerifier.genesisPrevHash
        let prevRes = AuditChainLocalVerifier.verify(teamId: "team-1", entries: [e1, brokenPrev])
        XCTAssertFalse(prevRes.valid)
        XCTAssertEqual(prevRes.firstBrokenSeq, 2)

        // Sequence gap fails closed.
        var gap = e2
        gap.seq = 3
        let gapRes = AuditChainLocalVerifier.verify(teamId: "team-1", entries: [e1, gap])
        XCTAssertFalse(gapRes.valid)
        XCTAssertEqual(gapRes.firstBrokenSeq, 2)

        // Duplicate sequence fails closed (reports min(entry.seq, expectedSeq) matching Go server).
        let dupRes = AuditChainLocalVerifier.verify(teamId: "team-1", entries: [e1, e2, e2])
        XCTAssertFalse(dupRes.valid)
        XCTAssertEqual(dupRes.firstBrokenSeq, 2)

        // Cross-tenant entry rejected.
        let tenantRes = AuditChainLocalVerifier.verify(teamId: "team-other", entries: [e1])
        XCTAssertFalse(tenantRes.valid)
        XCTAssertEqual(tenantRes.firstBrokenSeq, 1)
    }

    // MARK: - ShareCollabPolicy (Invariant N8)

    func testShareCollabPolicyEnforcesReadonlyAndNeverAllowsTierC() throws {
        let readonly = ShareCollabPolicy(
            shareId: "sh-1",
            mode: .readonlySpectate,
            allowApprovalTierA: true,
            allowApprovalTierB: true,
            allowApprovalTierC: true
        )
        XCTAssertFalse(readonly.allowApprovalTierA)
        XCTAssertFalse(readonly.allowApprovalTierB)
        XCTAssertFalse(readonly.allowApprovalTierC)
        XCTAssertFalse(readonly.effectiveAllowsPTYInput)
        XCTAssertFalse(readonly.effectiveAllowsTierA)
        XCTAssertFalse(readonly.effectiveAllowsTierB)
        XCTAssertFalse(readonly.effectiveAllowsTierC)

        // Decoding a hostile payload claiming allowApprovalTierC: true stays fail-closed.
        let hostileJSON = Data(#"{"shareId":"sh-2","mode":"collab_approve","allowApprovalTierA":true,"allowApprovalTierB":true,"allowApprovalTierC":true,"updatedAtUnixMs":42}"#.utf8)
        var collab = try JSONDecoder().decode(ShareCollabPolicy.self, from: hostileJSON)
        XCTAssertTrue(collab.effectiveAllowsTierA)
        XCTAssertTrue(collab.effectiveAllowsTierB)
        XCTAssertFalse(collab.allowApprovalTierC)
        XCTAssertFalse(collab.effectiveAllowsTierC)
        XCTAssertFalse(collab.effectiveAllowsPTYInput)

        // Post-init mutation of allowApprovalTierC is blocked by validated(), computed property, and encode().
        collab.allowApprovalTierC = true
        XCTAssertFalse(collab.effectiveAllowsTierC)
        XCTAssertThrowsError(try collab.validated()) { err in
            XCTAssertEqual(err as? ShareCollabPolicyError, .tierCApprovalForbidden)
        }
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(collab)) as? [String: Any]
        XCTAssertEqual(encoded?["allowApprovalTierC"] as? Bool, false)

        XCTAssertThrowsError(try ShareCollabPolicy(shareId: "  ").validated()) { err in
            XCTAssertEqual(err as? ShareCollabPolicyError, .emptyShareId)
        }
    }

    // MARK: - SandboxPlanRequest & DevcontainerSummary

    func testSandboxPlanRequestValidationAndSymlinkRejection() throws {
        let valid = try SandboxPlanRequest(
            backend: .docker,
            workspacePath: "/Users/dev/airtty/",
            image: "ghcr.io/airtty/dev:24.04",
            cpus: 4,
            memoryMiB: 4_096,
            pidsLimit: 512,
            readOnlyRoot: true,
            networkMode: "bridge"
        ).validated(resolveSymlinks: false)
        XCTAssertEqual(valid.workspacePath, "/Users/dev/airtty")

        // Digest image & empty devcontainer image both valid.
        _ = try SandboxPlanRequest(
            backend: .docker,
            workspacePath: "/home/dev/proj",
            image: "registry.local:5000/org/app@sha256:0123456789abcdef",
            networkMode: "none"
        ).validated(resolveSymlinks: false)
        _ = try SandboxPlanRequest(
            backend: .devcontainer,
            workspacePath: "/home/dev/proj",
            image: ""
        ).validated(resolveSymlinks: false)

        // Empty / relative / control / traversal rejections.
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: "   ").validated(resolveSymlinks: false))
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: "./repo").validated(resolveSymlinks: false))
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: "/Users/dev/\0app").validated(resolveSymlinks: false))
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: "/Users/dev/\napp").validated(resolveSymlinks: false))
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: "/Users/dev/../etc").validated(resolveSymlinks: false))

        // Dangerous roots and credential paths.
        let blockedPaths = [
            "/", "/etc", "/etc/hosts", "/private/etc", "/usr", "/usr/bin",
            "/System", "/System/Library", "/var/run", "/var/run/docker.sock",
            "/run", "/Users/dev/docker.sock", "/Users/dev/.ssh",
            "/Users/dev/.ssh/config", "/Users/dev/.aws", "/Users/dev/.gnupg",
        ]
        for path in blockedPaths {
            XCTAssertThrowsError(
                try SandboxPlanRequest(workspacePath: path).validated(resolveSymlinks: false),
                "Expected dangerous path to fail: \(path)"
            ) { err in
                guard case .dangerousWorkspacePath? = err as? SandboxValidationError else {
                    XCTFail("Expected dangerousWorkspacePath for \(path), got \(err)")
                    return
                }
            }
        }

        // Real on-disk symlink escape (including dangling symlink and symlink loop).
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("airtty-sandbox-val-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let safeDir = tempDir.appendingPathComponent("safe-repo", isDirectory: true)
        try FileManager.default.createDirectory(at: safeDir, withIntermediateDirectories: true)
        _ = try SandboxPlanRequest(workspacePath: safeDir.path, image: "alpine:3.20").validated()

        let etcLink = tempDir.appendingPathComponent("escape-etc")
        try FileManager.default.createSymbolicLink(atPath: etcLink.path, withDestinationPath: "/etc")
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: etcLink.path).validated())
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: etcLink.appendingPathComponent("sub").path).validated())

        let danglingLink = tempDir.appendingPathComponent("dangling-etc")
        try FileManager.default.createSymbolicLink(atPath: danglingLink.path, withDestinationPath: "/etc/does-not-exist-airtty")
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: danglingLink.path).validated())

        let loopA = tempDir.appendingPathComponent("loop-a")
        let loopB = tempDir.appendingPathComponent("loop-b")
        try FileManager.default.createSymbolicLink(atPath: loopA.path, withDestinationPath: loopB.path)
        try FileManager.default.createSymbolicLink(atPath: loopB.path, withDestinationPath: loopA.path)
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: loopA.path).validated())

        // Image flag-injection, whitespace, control bytes, and invalid refs.
        for badImage in [
            "-privileged", "--network=host", "ubuntu 24.04", "ubuntu\n:latest",
            "org//img", "org/../img", ":tag", "@sha256:abc", "img@", ".img", "img.", "img@@sha256:abc",
        ] {
            XCTAssertThrowsError(
                try SandboxPlanRequest(workspacePath: "/home/dev/app", image: badImage).validated(resolveSymlinks: false),
                "Expected invalid image: \(badImage)"
            )
        }

        // Resource bounds and networkMode.
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: "/home/dev/app", cpus: 0).validated(resolveSymlinks: false))
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: "/home/dev/app", cpus: 65).validated(resolveSymlinks: false))
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: "/home/dev/app", memoryMiB: 255).validated(resolveSymlinks: false))
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: "/home/dev/app", memoryMiB: 131_073).validated(resolveSymlinks: false))
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: "/home/dev/app", pidsLimit: 31).validated(resolveSymlinks: false))
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: "/home/dev/app", pidsLimit: 4_097).validated(resolveSymlinks: false))
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: "/home/dev/app", networkMode: "host").validated(resolveSymlinks: false))
        XCTAssertThrowsError(try SandboxPlanRequest(workspacePath: "/home/dev/app", networkMode: "").validated(resolveSymlinks: false))
    }

    func testDevcontainerSummaryStripsEnvValuesEverywhere() throws {
        var summary = DevcontainerSummary(
            name: "Dev",
            image: "ubuntu:24.04",
            envKeys: ["NODE_ENV", "API_KEY=supersecret", "NODE_ENV", "BAD KEY", "GOFLAGS"]
        )
        XCTAssertEqual(summary.envKeys, ["NODE_ENV", "GOFLAGS"])
        summary.envKeys.append("TOKEN=leaked-value")
        let data = try JSONEncoder().encode(summary)
        let jsonText = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(jsonText.contains("leaked-value"))
        let decoded = try JSONDecoder().decode(DevcontainerSummary.self, from: data)
        XCTAssertEqual(decoded.envKeys, ["NODE_ENV", "GOFLAGS"])
    }

    // MARK: - StructuredTranscriptSanitizer

    func testStructuredTranscriptSanitizerClampsUTF8AndRedactsTokens() {
        // 3-byte CJK + 4-byte emoji clamped cleanly on scalar boundaries.
        let cjk = String(repeating: "中", count: 1_500) // 4500 UTF-8 bytes
        let clampedDefault = StructuredTranscriptSanitizer.sanitize(cjk)
        XCTAssertLessThanOrEqual(clampedDefault.utf8.count, StructuredTranscriptSanitizer.maxUTF8Bytes)
        XCTAssertEqual(clampedDefault.utf8.count, 4_095) // 1365 * 3

        let emojis = "🚀🎉🔥" // 12 UTF-8 bytes
        XCTAssertEqual(StructuredTranscriptSanitizer.clampUTF8(emojis, maxBytes: 10), "🚀🎉")
        XCTAssertEqual(StructuredTranscriptSanitizer.clampUTF8(emojis, maxBytes: 3), "")

        // Raw control & bidi detection.
        XCTAssertTrue(StructuredTranscriptSanitizer.containsForbiddenControlScalars("ok\u{0000}"))
        XCTAssertTrue(StructuredTranscriptSanitizer.containsForbiddenControlScalars("ok\nline2", allowNewlines: false))
        XCTAssertFalse(StructuredTranscriptSanitizer.containsForbiddenControlScalars("ok\nline2", allowNewlines: true))
        XCTAssertTrue(StructuredTranscriptSanitizer.containsForbiddenControlScalars("spoof\u{202E}txt", allowNewlines: true))

        // ANSI removal + newline option + credential redaction.
        let raw = "\u{001B}[31mAuth:\u{001B}[0m Bearer tok_secret_123456\r\n"
            + "url=https://alice:hunter2@example.com/repo "
            + "key=sk-proj-abcdefghijklmnop "
            + "gh=ghp_1234567890abcdef1234 "
            + "password=mySecretPass! "
            + "jwt=eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.sig_abcdef123456\u{0007}\u{202E}"
        let multiline = StructuredTranscriptSanitizer.sanitize(raw, preserveNewlines: true)
        XCTAssertTrue(multiline.contains("\n"))
        XCTAssertFalse(multiline.contains("\r"))
        XCTAssertFalse(multiline.contains("\u{001B}"))
        XCTAssertFalse(multiline.contains("\u{0007}"))
        XCTAssertFalse(multiline.contains("\u{202E}"))
        for leaked in ["tok_secret_123456", "hunter2", "sk-proj-abcdefgh", "ghp_1234567890", "mySecretPass", "sig_abcdef"] {
            XCTAssertFalse(multiline.contains(leaked), "Secret leaked: \(leaked)")
        }
        XCTAssertTrue(multiline.contains("Bearer [REDACTED]"))

        let singleLine = StructuredTranscriptSanitizer.sanitize("line1\r\nline2\tcol", preserveNewlines: false)
        XCTAssertEqual(singleLine, "line1 line2 col")
    }

    // MARK: - Relay Sorting & Wire Decoding Parity

    func testRelayRegionInfoDeterministicSorting() {
        let regions = [
            RelayRegionInfo(id: "r-unhealthy", regionCode: "ap-east", weight: 999, healthy: false, rttMsHint: 5),
            RelayRegionInfo(id: "r-usw", regionCode: "us-west", weight: 100, healthy: true, rttMsHint: 40),
            RelayRegionInfo(id: "r-euc", regionCode: "eu-central", weight: 100, healthy: true, rttMsHint: 40),
            RelayRegionInfo(id: "r-fast", regionCode: "us-east", weight: 100, healthy: true, rttMsHint: 18),
            RelayRegionInfo(id: "r-heavy", regionCode: "ap-northeast", weight: 200, healthy: true, rttMsHint: 90),
        ]
        let sorted = RelayRegionInfo.sortRecommended(regions)
        XCTAssertEqual(sorted.map(\.id), ["r-heavy", "r-fast", "r-euc", "r-usw", "r-unhealthy"])
    }

    func testWireDecodingParityAcrossEcosystemModels() throws {
        let dec = JSONDecoder()

        let transportsJSON = Data(#"{"protocolVersion":"1.0","defaultMode":"pty_hook","transports":[{"adapterId":"gemini","transport":"acp","command":["gemini","--acp"],"available":true,"readOnlyTimelineSupported":true,"blockingApprovalSupported":true}]}"#.utf8)
        let transports = try dec.decode(AgentTransportsResponse.self, from: transportsJSON)
        XCTAssertEqual(transports.transports.first?.transportKind, .acp)
        XCTAssertEqual(try dec.decode(AgentTransportKind.self, from: Data(#""future_v2""#.utf8)), .unknown)

        let txJSON = Data(#"{"sessionId":"s-1","transport":"acp","nextSeq":2,"truncated":false,"entries":[{"seq":1,"sessionId":"s-1","kind":"tool_call","title":"Read","toolName":"fs_read","status":"ok","occurredAtUnixMs":99}]}"#.utf8)
        let tx = try dec.decode(StructuredTranscriptResponse.self, from: txJSON)
        XCTAssertEqual(tx.entries.first?.id, "s-1#1")
        XCTAssertThrowsError(try dec.decode(StructuredTranscriptKind.self, from: Data(#""vendor_raw_chunk""#.utf8)))

        let verifyJSON = Data(#"{"teamId":"t-1","valid":true,"checkedCount":3,"headSeq":3,"headHash":"abc","firstBrokenSeq":0,"error":""}"#.utf8)
        let verify = try dec.decode(AuditChainVerification.self, from: verifyJSON)
        XCTAssertNil(verify.error)

        let auditResp = try dec.decode(TeamAuditResponse.self, from: Data(#"{"entries":[],"nextBeforeSeq":42}"#.utf8))
        XCTAssertEqual(auditResp.nextBeforeSeq, 42)

        let connResp = try dec.decode(TeamConnectorsResponse.self, from: Data(#"{"connectors":[{"provider":"slack","configured":true,"teamId":"t-1"}]}"#.utf8))
        XCTAssertEqual(connResp.connectors.first?.provider, .slack)
        XCTAssertEqual(connResp.connectors.first?.configured, true)

        let planResp = try dec.decode(
            SandboxPlanReport.self,
            from: Data(#"{"backend":"docker","allowed":false,"findings":[{"severity":"block","code":"PRIVILEGED","message":"blocked"}]}"#.utf8)
        )
        XCTAssertTrue(planResp.hasBlockingFindings)
    }
}
