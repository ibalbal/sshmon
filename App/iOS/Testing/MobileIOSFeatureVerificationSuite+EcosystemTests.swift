#if DEBUG
import Foundation
import SSHMonCore
import SSHMonShared
import SwiftTerm

extension MobileIOSFeatureVerificationSuite {
    static func runEcosystemChecks(
        check: (String, () throws -> Void) -> Void,
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        check("23. AuditChainLocalVerifier SHA-256 Parity, TeamRole RBAC Matrix, Relay Sort & 402/404/410 Mapping") {
            let teamId = "team-verify-01"
            let chain = MobileEcosystemStore.buildValidDemoAuditChain(teamId: teamId)
            let canonical1 = AuditChainLocalVerifier.canonicalPayload(for: chain[0])
            let validRes = AuditChainLocalVerifier.verify(teamId: teamId, entries: chain.reversed())
            guard chain.count >= 6,
                  canonical1.hasPrefix("airtty-audit-v1:[\""),
                  canonical1.contains("\\u003c\(teamId)\\u003e"),
                  canonical1.contains("\\u0026"),
                  validRes.valid, validRes.checkedCount == chain.count,
                  validRes.headSeq == Int64(chain.count),
                  validRes.headHash == chain.last?.entryHash else {
                throw TestFailure("Valid demo SHA-256 audit chain or Go HTML escaping failed")
            }

            var tampered = chain; tampered[2].summaryRedacted += " TAMPERED"
            var badPrev = chain; badPrev[3].prevHash = AuditChainLocalVerifier.genesisPrevHash
            let tamperRes = AuditChainLocalVerifier.verify(teamId: teamId, entries: tampered)
            let prevRes = AuditChainLocalVerifier.verify(teamId: teamId, entries: badPrev)
            let gapRes = AuditChainLocalVerifier.verify(teamId: teamId, entries: chain.filter { $0.seq != 2 })
            guard !tamperRes.valid, tamperRes.firstBrokenSeq == 3,
                  !prevRes.valid, prevRes.firstBrokenSeq == 4,
                  !gapRes.valid, gapRes.firstBrokenSeq == 2,
                  !AuditChainLocalVerifier.verify(teamId: teamId, entries: chain + [chain[0]]).valid,
                  !AuditChainLocalVerifier.verify(teamId: "other-team", entries: chain).valid else {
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
            guard RelayRegionInfo.sortRecommended(relays).map(\.id) == ["r-heavy", "r-fast-a", "r-fast-b", "r-slow", "r-dead"] else {
                throw TestFailure("Unexpected relay sort order")
            }

            // Strict RFC 3986 path encoding & 402 / JSON-vs-route 404 / 410 HTTP mapping.
            for badID in ["", ".", "..", "a..b", "a/b", "a\\b", " pad", "id\n1", "id\u{2028}x", String(repeating: "z", count: 65)] {
                if (try? MobileServerAPIClient.encodeEcosystemPathSegment(badID)) != nil {
                    throw TestFailure("Expected encodeEcosystemPathSegment to reject: \(badID)")
                }
            }
            let encoded = try MobileServerAPIClient.encodeEcosystemPathSegment("team+1;a=2?x#y%2")
            let auditPath = try MobileServerAPIClient.makeTeamAuditPath(
                teamId: "t+1", action: "share.collab_updated", beforeSeq: 42, limit: 999
            )
            guard encoded == "team%2B1%3Ba%3D2%3Fx%23y%252",
                  auditPath == "/api/v1/teams/t%2B1/audit?action=share.collab_updated&beforeSeq=42&limit=200",
                  TeamGovernanceAPIError.fromHTTPResponse(statusCode: 200) == nil,
                  TeamGovernanceAPIError.fromHTTPResponse(statusCode: 402, serverErrorMessage: "need seat") == .teamLicenseRequired("need seat"),
                  TeamGovernanceAPIError.fromHTTPResponse(statusCode: 404) == .endpointNotSupported,
                  TeamGovernanceAPIError.fromHTTPResponse(statusCode: 404, serverErrorMessage: "share not found") == .resourceNotFound("share not found"),
                  TeamGovernanceAPIError.fromHTTPResponse(statusCode: 410, serverErrorMessage: "revoked") == .shareRevokedOrExpired("revoked") else {
                throw TestFailure("RFC 3986 encoding or 402/404/410 TeamGovernanceAPIError mapping mismatch")
            }

            // Go JSON 404 ("share not found") revokes cached collab policy WITHOUT flipping global isServerPreM5.
            let errStore = MobileEcosystemStore(defaults: .init())
            errStore.loadDemoData()
            errStore.applyShareCollabError(.resourceNotFound("share not found"), shareId: MobileEcosystemStore.demoCollabShareID)
            guard !errStore.isServerPreM5,
                  errStore.revokedShareIDs.contains(MobileEcosystemStore.demoCollabShareID),
                  !errStore.canSubmitApproval(forShareID: MobileEcosystemStore.demoCollabShareID, tier: .tierAAuto) else {
                throw TestFailure("JSON 404 must fail-closed revoke share without setting isServerPreM5")
            }
            errStore.applyShareCollabError(.endpointNotSupported, shareId: MobileEcosystemStore.demoSpectateShareID)
            errStore.handleGovernanceError(TeamGovernanceAPIError.teamLicenseRequired("Team plan required"))
            guard errStore.isServerPreM5, errStore.sharePoliciesByID[MobileEcosystemStore.demoSpectateShareID] == nil,
                  errStore.requiresTeamLicense, errStore.licenseHintMessage == "Team plan required", errStore.lastError.isEmpty else {
                throw TestFailure("Route-missing 404 eviction or 402 license hint failed")
            }
        }

        await checkAsync("24. MobileEcosystemStore Transcript Sanitization, Collab N8 Hard Lock & Generation Logout Wipe") {
            let store = MobileEcosystemStore(defaults: .init())
            let apiClient = MobileServerAPIClient()

            // Defense-in-depth transcript sanitization (ANSI, bidi/control smuggling, Bearer, key, PEM) + 4KiB entry clamp.
            let dirtyBody = "\u{001B}[31mauth=Be\u{202E}arer topsecret_token_value\u{001B}[0m key=sk-live-1234567890abcdef "
                + "-----BEGIN PRIVATE KEY-----\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcw\n-----END PRIVATE KEY-----\n"
                + String(repeating: "测", count: 1600)
            let dirtyEntry = StructuredTranscriptEntry(
                seq: 1, sessionId: "s-clean", kind: .toolResult, title: "run\u{001B}[2J\u{2028}ok",
                bodyRedacted: dirtyBody, toolName: "shell", status: "ok", occurredAtUnixMs: 1_765_076_400_000
            )
            store.applyTranscriptResponse(StructuredTranscriptResponse(
                sessionId: "s-clean", transport: "acp\n", nextSeq: 2, truncated: true, entries: [dirtyEntry]
            ))
            guard let storedResp = store.transcriptsBySessionID["s-clean"], storedResp.truncated,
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

            // Multi-entry redacted copy preserves >4 KiB export while ring overflow caps at 500 entries.
            let bigEntries = (1...3).map {
                StructuredTranscriptEntry(
                    seq: Int64($0), sessionId: "s-multi", kind: .assistantText, title: "part-\($0)",
                    bodyRedacted: "Bearer secret_\($0)_tok " + String(repeating: "a", count: 2_000)
                )
            }
            store.applyTranscriptResponse(StructuredTranscriptResponse(sessionId: "s-multi", transport: "acp", nextSeq: 4, truncated: false, entries: bigEntries))
            let exported = store.redactedCopyText(for: "s-multi")
            let overflow = (1...505).map { StructuredTranscriptEntry(seq: Int64($0), sessionId: "s-ring", kind: .assistantText, title: "e\($0)") }
            store.applyTranscriptResponse(StructuredTranscriptResponse(sessionId: "s-ring", transport: "pty_hook", nextSeq: 506, truncated: false, entries: overflow))
            guard exported.utf8.count > StructuredTranscriptSanitizer.maxUTF8Bytes,
                  !exported.contains("secret_1_tok"), !exported.contains("secret_3_tok"),
                  let ring = store.transcriptsBySessionID["s-ring"], ring.truncated,
                  ring.entries.count == MobileEcosystemStore.maxCachedTranscriptEntries, ring.entries.first?.seq == 6 else {
                throw TestFailure("Multi-entry redacted copy (>4 KiB) or ring overflow truncation failed")
            }

            // ShareCollabPolicy fail-closed guards & N8 Tier C non-overridable rejection.
            store.loadDemoData()
            let spectate = MobileEcosystemStore.demoSpectateShareID
            let collab = MobileEcosystemStore.demoCollabShareID
            guard store.canSendPTYInput(forShareID: nil), store.canSubmitApproval(forShareID: nil, tier: .tierCEscalate),
                  !store.canSendPTYInput(forShareID: "share-missing"), !store.canSubmitApproval(forShareID: "share-missing", tier: .tierAAuto),
                  !store.canSendPTYInput(forShareID: spectate), !store.canSubmitApproval(forShareID: spectate, tier: .tierAAuto),
                  !store.canSubmitApproval(forShareID: spectate, tier: .tierBAsk), !store.canSubmitApproval(forShareID: spectate, tier: .tierCEscalate),
                  !store.canSendPTYInput(forShareID: collab), store.canSubmitApproval(forShareID: collab, tier: .tierAAuto),
                  store.canSubmitApproval(forShareID: collab, tier: .tierBAsk), !store.canSubmitApproval(forShareID: collab, tier: .tierCEscalate) else {
                throw TestFailure("ShareCollabPolicy fail-closed PTY or approval tier guard failed")
            }

            // Controller PTY lock + MobileDiffTerminalBridge.deliver fail-closed (0 bytes written) + APNs quick-action check.
            let appearance = TerminalAppearanceStore.makeIsolated(suiteName: "com.airtty.ios.test.eco.\(UUID().uuidString)")
            let registry = MobileTerminalWindowRenderRegistry()
            let cpDir = FileManager.default.temporaryDirectory.appendingPathComponent("airtty-eco-\(UUID().uuidString)", isDirectory: true)
            defer { MobileTerminalSessionControllerTests.removeTempDirectory(cpDir) }
            let cpStore = TerminalCheckpointStore(directory: cpDir)
            let peerTarget = AirTTYConnectionTarget(serverID: UUID().uuidString, peerNodeID: "peer-eco", peerService: .peer)
            let lockedTransport = FakeTerminalPTYTransport(script: [
                .attached(.init(
                    sessionID: "conn-eco-1", ptySessionID: "mpty-late-arrived",
                    route: AirTTYRoute(kind: .lan, engine: .netd, rttMs: 4, peerService: .peer, observedAt: Date()),
                    resumed: false, replayFrom: 0, replayUntil: 0, shellGeneration: 1, replacedSession: false, accessScope: .owner
                )),
                .controlChanged(.init(role: .controller, writeMode: "exclusive")),
                .output(.init(bytes: Data("\u{001B}[?2004h".utf8), kind: .live, offsets: 0..<8, shellGeneration: 1)),
            ])
            let locked = MobileTerminalSessionController(
                title: "shared-01", subtitle: "peer-eco", serverID: nil,
                target: peerTarget, credentialSource: nil,
                transport: lockedTransport, connectionEvents: nil,
                hostView: MobileTerminalView(frame: .zero, windowRenderProvider: registry),
                appearanceStore: appearance, checkpoints: cpStore, checkpointing: nil,
                hostingResolver: MobileHostingResolver(target: peerTarget)
            )
            locked.start()
            try await MobileTerminalSessionControllerTests.waitUntil(description: "locked controller attached") {
                locked.isConnectedAndControlConfirmed && locked.ptySessionID == "mpty-late-arrived"
            }
            locked.shareCollabID = spectate; locked.shareCollabPolicy = store.sharePoliciesByID[spectate]
            let deliveredLocked = await MobileDiffTerminalBridge.deliver("echo injected", to: locked)
            let spectateRoute = CockpitNotificationRoute(
                kind: .quickApproveOnce, category: AirTTYNotificationCategory.aiApproval,
                approvalID: "apr-1", sessionID: "mpty-late-arrived", policyTier: .tierBAsk
            )
            let unknownTierCollab = MobileTerminalSessionController.makePreviewSession(
                title: "collab-01", linkKind: .connected,
                hostView: MobileTerminalView(frame: .zero, windowRenderProvider: registry),
                appearanceStore: appearance, checkpoints: cpStore
            )
            unknownTierCollab.shareCollabID = collab; unknownTierCollab.shareCollabPolicy = store.sharePoliciesByID[collab]
            let unknownTierRoute = CockpitNotificationRoute(
                kind: .quickApproveOnce, category: AirTTYNotificationCategory.aiApproval,
                approvalID: "apr-2", sessionID: unknownTierCollab.id.uuidString, policyTier: nil
            )
            let ownedRoute = CockpitNotificationRoute(
                kind: .quickApproveOnce, category: AirTTYNotificationCategory.aiApproval,
                approvalID: "apr-3", sessionID: "sess-owned", policyTier: .tierBAsk
            )
            guard locked.isPTYInputLocked, !deliveredLocked,
                  !store.evaluateQuickNotificationApproval(route: spectateRoute, pendingApprovals: [], liveSessions: [locked]).allowed,
                  !store.evaluateQuickNotificationApproval(route: unknownTierRoute, pendingApprovals: [], liveSessions: [unknownTierCollab]).allowed,
                  store.evaluateQuickNotificationApproval(route: ownedRoute, pendingApprovals: [], liveSessions: [locked]).allowed else {
                throw TestFailure("MobileDiffTerminalBridge.deliver or APNs quick-action N8 lock bypassed")
            }
            await locked.detach(); await unknownTierCollab.detach()

            // Pre-flight N8 Tier C rejection across API client (offline) & store + 410 revocation + dual demo verify.
            var badTierC = ShareCollabPolicy(shareId: collab, mode: .collabApprove, allowApprovalTierA: true, allowApprovalTierB: true)
            badTierC.allowApprovalTierC = true
            do {
                _ = try await apiClient.updateShareCollab(serverURL: "https://example.invalid", accessToken: "tok", shareId: collab, policy: badTierC)
                throw TestFailure("Expected API pre-flight to reject allowApprovalTierC == true")
            } catch TeamGovernanceAPIError.tierCApprovalForbidden {}
            let rejStore = await store.updateShareCollabPolicy(shareId: collab, mode: .collabApprove, allowTierA: true, allowTierB: true, allowTierC: true, authBundle: nil, apiClient: apiClient)
            store.markShareRevoked(collab)
            let revUpd = await store.updateShareCollabPolicy(shareId: collab, mode: .collabApprove, allowTierA: true, allowTierB: false, authBundle: nil, apiClient: apiClient)
            let dualOK = await store.runDualAuditVerification(authBundle: nil, apiClient: apiClient)
            guard !rejStore, !revUpd, dualOK == true, case .verified(let count, _, _, true) = store.auditVerification, count >= 6 else {
                throw TestFailure("Tier C pre-flight, 410 revocation, or demo dual verification failed")
            }

            // Team switch clears stuck loading flags; logout increments all generation counters and wipes state.
            store.isLoadingGovernance = true; store.isLoadingAudit = true; store.isLoadingMoreAudit = true
            await store.selectTeam(MobileEcosystemStore.demoSecondaryTeamID, authBundle: nil, apiClient: apiClient)
            let clearedOnSwitch = !store.isLoadingGovernance && !store.isLoadingAudit && !store.isLoadingMoreAudit
            let gens = (store.sessionGeneration, store.teamGeneration, store.auditGeneration, store.verifyGeneration)
            store.selectPreferredRelayRegion("ap-east-hk")
            store.clearForLogout()
            guard clearedOnSwitch, !store.isLoadingGovernance, !store.isLoadingAudit, !store.isLoadingMoreAudit,
                  store.sessionGeneration == gens.0 &+ 1, store.teamGeneration == gens.1 &+ 1,
                  store.auditGeneration == gens.2 &+ 1, store.verifyGeneration == gens.3 &+ 1,
                  store.teams.isEmpty, store.members.isEmpty, store.auditEntries.isEmpty,
                  store.auditVerification == .idle, store.relays.isEmpty, store.preferredRelayRegionCode == nil,
                  store.connectors.isEmpty, store.sharePoliciesByID.isEmpty, store.revokedShareIDs.isEmpty,
                  store.sessionShareIDMap.isEmpty, store.transcriptsBySessionID.isEmpty else {
                throw TestFailure("selectTeam flag reset or clearForLogout() state wipe failed")
            }
        }
    }
}
#endif
