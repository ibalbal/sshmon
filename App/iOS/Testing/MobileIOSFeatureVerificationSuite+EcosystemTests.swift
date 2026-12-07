#if DEBUG
import Foundation
import SSHMonCore
import SSHMonShared

extension MobileIOSFeatureVerificationSuite {
    static func runEcosystemChecks(
        check: (String, () throws -> Void) -> Void,
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        check("23. AuditChainLocalVerifier SHA-256 Parity, TeamRole RBAC Matrix, Relay Sort & 402/404/410 Mapping") {
            let teamId = "team-verify-01"
            let chain = MobileEcosystemStore.buildValidDemoAuditChain(teamId: teamId)
            guard chain.count >= 6 else { throw TestFailure("Expected >= 6 demo audit rows") }

            // Go-parity JSON escaping (<, >, &) in canonicalPayload & descending input ordering.
            let canonical1 = AuditChainLocalVerifier.canonicalPayload(for: chain[0])
            guard canonical1.hasPrefix("airtty-audit-v1:[\""),
                  canonical1.contains("\\u003c\(teamId)\\u003e"),
                  canonical1.contains("\\u0026") else {
                throw TestFailure("Audit canonical payload missing Go HTML escaping: \(canonical1)")
            }
            let validRes = AuditChainLocalVerifier.verify(teamId: teamId, entries: chain.reversed())
            guard validRes.valid, validRes.checkedCount == chain.count,
                  validRes.headSeq == Int64(chain.count),
                  validRes.headHash == chain.last?.entryHash else {
                throw TestFailure("Valid demo SHA-256 audit chain failed verification: \(validRes)")
            }

            // Tampered summary, prevHash, gap seq, duplicate seq, and cross-tenant mismatch must fail closed.
            var tampered = chain; tampered[2].summaryRedacted += " TAMPERED"
            var badPrev = chain; badPrev[3].prevHash = AuditChainLocalVerifier.genesisPrevHash
            let tamperRes = AuditChainLocalVerifier.verify(teamId: teamId, entries: tampered)
            let prevRes = AuditChainLocalVerifier.verify(teamId: teamId, entries: badPrev)
            let gapRes = AuditChainLocalVerifier.verify(teamId: teamId, entries: chain.filter { $0.seq != 2 })
            let dupRes = AuditChainLocalVerifier.verify(teamId: teamId, entries: chain + [chain[0]])
            let tenantRes = AuditChainLocalVerifier.verify(teamId: "other-team", entries: chain)
            guard !tamperRes.valid, tamperRes.firstBrokenSeq == 3,
                  !prevRes.valid, prevRes.firstBrokenSeq == 4,
                  !gapRes.valid, gapRes.firstBrokenSeq == 2,
                  !dupRes.valid, !tenantRes.valid else {
                throw TestFailure("Tampered/gapped/duplicate/cross-tenant audit chain must fail closed")
            }

            // TeamRole RBAC hierarchy & non-approving operator invariant.
            guard TeamRole.viewer < .approver, TeamRole.approver < .operator,
                  TeamRole.operator < .admin, TeamRole.admin < .owner,
                  TeamRole.operator.canOperateSessions, !TeamRole.operator.canApproveGates,
                  TeamRole.approver.canApproveGates, !TeamRole.approver.canOperateSessions,
                  TeamRole.admin.canApproveGates, TeamRole.owner.canApproveGates,
                  !TeamRole.viewer.canApproveGates, !TeamRole.viewer.canOperateSessions,
                  !TeamRole.admin.canGrant(.admin), !TeamRole.admin.canGrant(.owner),
                  TeamRole.admin.canGrant(.operator), TeamRole.owner.canGrant(.owner),
                  !TeamRole.owner.canModify(target: .owner, newRole: .admin, ownerCount: 1),
                  TeamRole.owner.canModify(target: .owner, newRole: .admin, ownerCount: 2),
                  !TeamRole.owner.canRemove(target: .owner, ownerCount: 1) else {
                throw TestFailure("TeamRole RBAC matrix invariant mismatch")
            }

            // Deterministic RelayRegionInfo.sortRecommended: healthy DESC, weight DESC, rtt ASC, regionCode ASC.
            let relays = [
                RelayRegionInfo(id: "r-dead", regionCode: "ap-a", weight: 999, healthy: false, rttMsHint: 5),
                RelayRegionInfo(id: "r-slow", regionCode: "us-a", weight: 100, healthy: true, rttMsHint: 90),
                RelayRegionInfo(id: "r-fast-b", regionCode: "eu-b", weight: 100, healthy: true, rttMsHint: 25),
                RelayRegionInfo(id: "r-fast-a", regionCode: "eu-a", weight: 100, healthy: true, rttMsHint: 25),
                RelayRegionInfo(id: "r-heavy", regionCode: "ap-hk", weight: 150, healthy: true, rttMsHint: 40),
            ]
            let sortedIDs = RelayRegionInfo.sortRecommended(relays).map(\.id)
            guard sortedIDs == ["r-heavy", "r-fast-a", "r-fast-b", "r-slow", "r-dead"] else {
                throw TestFailure("Unexpected relay sort order: \(sortedIDs)")
            }

            // Strict RFC 3986 path encoding & 402 / 404 / 410 HTTP mapping.
            for badID in ["", ".", "..", "a..b", "a/b", "a\\b", " pad", "id\n1", "id\u{2028}x", String(repeating: "z", count: 65)] {
                if (try? MobileServerAPIClient.encodeEcosystemPathSegment(badID)) != nil {
                    throw TestFailure("Expected encodeEcosystemPathSegment to reject: \(badID)")
                }
            }
            let encoded = try MobileServerAPIClient.encodeEcosystemPathSegment("team+1;a=2?x#y%2")
            guard encoded == "team%2B1%3Ba%3D2%3Fx%23y%252" else {
                throw TestFailure("RFC 3986 path encoding mismatch: \(encoded)")
            }
            let auditPath = try MobileServerAPIClient.makeTeamAuditPath(
                teamId: "t+1", action: "share.collab_updated", beforeSeq: 42, limit: 999
            )
            guard auditPath == "/api/v1/teams/t%2B1/audit?action=share.collab_updated&beforeSeq=42&limit=200" else {
                throw TestFailure("Unexpected audit path: \(auditPath)")
            }
            guard TeamGovernanceAPIError.fromHTTPResponse(statusCode: 200) == nil,
                  TeamGovernanceAPIError.fromHTTPResponse(statusCode: 402, serverErrorMessage: "need seat") == .teamLicenseRequired("need seat"),
                  TeamGovernanceAPIError.fromHTTPResponse(statusCode: 404) == .endpointNotSupported,
                  TeamGovernanceAPIError.fromHTTPResponse(statusCode: 410, serverErrorMessage: "revoked") == .shareRevokedOrExpired("revoked") else {
                throw TestFailure("402/404/410 TeamGovernanceAPIError mapping mismatch")
            }

            let errStore = MobileEcosystemStore()
            errStore.handleGovernanceError(TeamGovernanceAPIError.endpointNotSupported)
            guard errStore.isServerPreM5, errStore.lastError.isEmpty else {
                throw TestFailure("404 must flip isServerPreM5 gracefully without raw lastError")
            }
            errStore.handleGovernanceError(TeamGovernanceAPIError.teamLicenseRequired("Team plan required"))
            guard errStore.requiresTeamLicense, errStore.licenseHintMessage == "Team plan required", errStore.lastError.isEmpty else {
                throw TestFailure("402 must flip requiresTeamLicense with friendly hint")
            }
        }

        await checkAsync("24. MobileEcosystemStore Transcript Sanitization, Collab N8 Hard Lock & Generation Logout Wipe") {
            let store = MobileEcosystemStore()
            let apiClient = MobileServerAPIClient()

            // Defense-in-depth transcript sanitization (ANSI, bidi/control smuggling, Bearer, key, PEM) + truncation.
            let dirtyBody = "\u{001B}[31mauth=Be\u{202E}arer topsecret_token_value\u{001B}[0m key=sk-live-1234567890abcdef "
                + "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcw\n-----END PRIVATE KEY-----\n"
                + String(repeating: "测", count: 1600)
            let dirtyEntry = StructuredTranscriptEntry(
                seq: 1, sessionId: "s-clean", kind: .toolResult,
                title: "run\u{001B}[2J\u{2028}ok", bodyRedacted: dirtyBody,
                toolName: "shell", status: "ok", occurredAtUnixMs: 1_765_076_400_000
            )
            store.applyTranscriptResponse(StructuredTranscriptResponse(
                sessionId: "s-clean", transport: "acp\n", nextSeq: 2, truncated: true, entries: [dirtyEntry]
            ))
            guard let storedResp = store.transcriptsBySessionID["s-clean"],
                  storedResp.truncated,
                  let clean = storedResp.entries.first,
                  !clean.title.contains("\u{001B}"), !clean.title.contains("\u{2028}"),
                  !clean.bodyRedacted.contains("\u{001B}"), !clean.bodyRedacted.contains("\u{202E}"),
                  !clean.bodyRedacted.contains("topsecret_token_value"),
                  !clean.bodyRedacted.contains("sk-live-1234567890abcdef"),
                  !clean.bodyRedacted.contains("MIIEvQIBADANBgkqhkiG9w0"),
                  clean.bodyRedacted.contains(StructuredTranscriptSanitizer.redactedPlaceholder),
                  clean.bodyRedacted.utf8.count <= StructuredTranscriptSanitizer.maxUTF8Bytes else {
                throw TestFailure("Structured transcript sanitization or UTF-8 clamping failed")
            }
            let overflowEntries = (1...505).map {
                StructuredTranscriptEntry(seq: Int64($0), sessionId: "s-ring", kind: .assistantText, title: "e\($0)")
            }
            store.applyTranscriptResponse(StructuredTranscriptResponse(
                sessionId: "s-ring", transport: "pty_hook", nextSeq: 506, truncated: false, entries: overflowEntries
            ))
            guard let ring = store.transcriptsBySessionID["s-ring"],
                  ring.truncated, ring.entries.count == MobileEcosystemStore.maxCachedTranscriptEntries,
                  ring.entries.first?.seq == 6,
                  !store.redactedCopyText(for: "s-clean").contains("topsecret_token_value") else {
                throw TestFailure("Transcript ring overflow truncation or redacted copy failed")
            }

            // ShareCollabPolicy fail-closed guards & N8 Tier C non-overridable rejection.
            store.loadDemoData()
            let spectate = MobileEcosystemStore.demoSpectateShareID
            let collab = MobileEcosystemStore.demoCollabShareID
            guard store.canSendPTYInput(forShareID: nil),
                  store.canSubmitApproval(forShareID: nil, tier: .tierCEscalate),
                  !store.canSendPTYInput(forShareID: "share-unknown-missing"),
                  !store.canSubmitApproval(forShareID: "share-unknown-missing", tier: .tierAAuto),
                  !store.canSendPTYInput(forShareID: spectate),
                  !store.canSubmitApproval(forShareID: spectate, tier: .tierAAuto),
                  !store.canSubmitApproval(forShareID: spectate, tier: .tierBAsk),
                  !store.canSubmitApproval(forShareID: spectate, tier: .tierCEscalate),
                  !store.canSendPTYInput(forShareID: collab),
                  store.canSubmitApproval(forShareID: collab, tier: .tierAAuto),
                  store.canSubmitApproval(forShareID: collab, tier: .tierBAsk),
                  !store.canSubmitApproval(forShareID: collab, tier: .tierCEscalate) else {
                throw TestFailure("ShareCollabPolicy fail-closed PTY or approval tier guard failed")
            }

            // Controller-level PTY hard lock for shared session.
            let previewSession = MobileTerminalSessionController.makePreviewSession(title: "shared-01", phase: .connected)
            guard !previewSession.isPTYInputLocked else { throw TestFailure("Owned session must not be PTY locked") }
            previewSession.shareCollabID = spectate
            previewSession.shareCollabPolicy = store.sharePoliciesByID[spectate]
            guard previewSession.isPTYInputLocked else { throw TestFailure("readonlySpectate session must lock PTY input") }
            previewSession.shareCollabPolicy = nil
            guard previewSession.isPTYInputLocked else { throw TestFailure("Missing share policy must fail-closed lock PTY") }

            // Pre-flight N8 Tier C rejection across model, API client (no network call), and store.
            var badTierC = ShareCollabPolicy(shareId: collab, mode: .collabApprove, allowApprovalTierA: true, allowApprovalTierB: true)
            badTierC.allowApprovalTierC = true
            do {
                _ = try await apiClient.updateShareCollab(
                    serverURL: "https://example.invalid", accessToken: "tok", shareId: collab, policy: badTierC
                )
                throw TestFailure("Expected API pre-flight to reject allowApprovalTierC == true")
            } catch TeamGovernanceAPIError.tierCApprovalForbidden {}

            let rejectedStoreUpdate = await store.updateShareCollabPolicy(
                shareId: collab, mode: .collabApprove, allowTierA: true, allowTierB: true, allowTierC: true,
                authBundle: nil, apiClient: apiClient
            )
            guard !rejectedStoreUpdate else { throw TestFailure("Expected store to reject allowTierC == true") }

            // Also check `await !store.update...` doesn't hit Swift precedence issues (`!(await ...)`).
            store.markShareRevoked(collab)
            let revokedUpdateOK = await store.updateShareCollabPolicy(
                shareId: collab, mode: .collabApprove, allowTierA: true, allowTierB: false,
                authBundle: nil, apiClient: apiClient
            )
            guard !store.canSubmitApproval(forShareID: collab, tier: .tierAAuto),
                  !store.canSendPTYInput(forShareID: collab), !revokedUpdateOK else {
                throw TestFailure("Revoked 410 share must fail closed")
            }

            // Dual demo audit verification passes offline.
            let dualOK = await store.runDualAuditVerification(authBundle: nil, apiClient: apiClient)
            guard dualOK, case .verified(let count, _, _, true) = store.auditVerification, count >= 6 else {
                throw TestFailure("Expected offline demo dual audit verification to succeed")
            }

            // Monotonic generation counters & full state wipe on logout / account switch.
            store.selectPreferredRelayRegion("ap-east-hk")
            store.bindSession("sess-1", toShareID: spectate)
            store.activeTranscriptTarget = TranscriptSheetTarget(sessionId: "s-clean", title: "t", nodeName: "n")
            store.activeCollabSheetTarget = ShareCollabSheetTarget(shareId: spectate, title: "t", isOwner: true)
            store.isServerPreM5 = true
            store.requiresTeamLicense = true
            store.licenseHintMessage = "hint"
            let prevSessionGen = store.sessionGeneration
            let prevTeamGen = store.teamGeneration
            let prevAuditGen = store.auditGeneration
            store.clearForLogout()
            guard store.sessionGeneration == prevSessionGen &+ 1,
                  store.teamGeneration == prevTeamGen &+ 1,
                  store.auditGeneration == prevAuditGen &+ 1,
                  store.teams.isEmpty, store.selectedTeamID == nil, store.members.isEmpty,
                  store.auditEntries.isEmpty, store.auditNextBeforeSeq == 0,
                  store.auditVerification == .idle, store.auditActionFilter.isEmpty,
                  store.relays.isEmpty, store.preferredRelayRegionCode == nil,
                  store.connectors.isEmpty, store.sharePoliciesByID.isEmpty,
                  store.revokedShareIDs.isEmpty, store.sessionShareIDMap.isEmpty,
                  store.transcriptsBySessionID.isEmpty, store.activeTranscriptTarget == nil,
                  store.activeCollabSheetTarget == nil, !store.isServerPreM5,
                  !store.requiresTeamLicense, store.licenseHintMessage.isEmpty,
                  store.lastError.isEmpty, store.feedbackMessage.isEmpty else {
                throw TestFailure("clearForLogout() failed to increment generations or wipe M5 state")
            }
        }
    }
}
#endif
