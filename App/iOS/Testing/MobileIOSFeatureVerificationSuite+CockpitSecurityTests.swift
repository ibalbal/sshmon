#if DEBUG
import CryptoKit
import Foundation
import SSHMonCore

extension MobileIOSFeatureVerificationSuite {
    static func runCockpitSecurityAndParityChecks(
        check: (String, () throws -> Void) -> Void,
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        check("15. Go 64-Byte identity.json Ed25519 Signing Parity & Symlink Rejection") {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("airtty-id-test-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let key = Curve25519.Signing.PrivateKey()
            // Go crypto/ed25519.PrivateKey is 64 bytes: 32-byte seed || 32-byte public key.
            var goPriv64 = Data(key.rawRepresentation)
            goPriv64.append(key.publicKey.rawRepresentation)
            let idJSON = """
            {"nodeId":"node-ios-real-01","privateKey":"\(goPriv64.base64EncodedString())","publicKey":"\(key.publicKey.rawRepresentation.base64EncodedString())"}
            """
            let idURL = tempDir.appendingPathComponent("identity.json")
            try Data(idJSON.utf8).write(to: idURL)

            let loaded = try DeviceNodeIdentityLoader.loadRegisteredIdentity(from: tempDir)
            guard loaded.nodeID == "node-ios-real-01",
                  loaded.publicKey.rawRepresentation == key.publicKey.rawRepresentation else {
                throw TestFailure("64-byte Go identity.json nodeId or public key mismatch")
            }
            let signed = try ApprovalDecisionSigner.signDecision(
                approvalID: "apr-go-01",
                allow: true,
                requestedScope: .once,
                policyTier: .tierBAsk,
                riskLevel: .medium,
                nonce: "nonce-go",
                actorDeviceID: "",
                timestampMs: 1_765_000_000_111,
                requireRegisteredIdentity: true,
                stateDirectory: tempDir
            )
            guard signed.actorDeviceId == "node-ios-real-01",
                  ApprovalDecisionSigner.verifyDecision(signed, publicKey: key.publicKey) else {
                throw TestFailure("Signed decision from 64-byte identity.json failed verification or actor fallback")
            }

            // Missing identity.json when requireRegisteredIdentity == true MUST fail closed.
            let emptyDir = tempDir.appendingPathComponent("empty", isDirectory: true)
            try FileManager.default.createDirectory(at: emptyDir, withIntermediateDirectories: true)
            do {
                _ = try ApprovalDecisionSigner.signDecision(
                    approvalID: "apr-go-02", allow: true, policyTier: .tierBAsk, riskLevel: .low,
                    nonce: "n", actorDeviceID: "node-x", requireRegisteredIdentity: true, stateDirectory: emptyDir
                )
                throw TestFailure("Expected missing identity.json to throw when authenticated")
            } catch is DeviceIdentityLoadError {}

            // Mismatched publicKey MUST fail closed.
            let otherPub = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
            let badJSON = """
            {"nodeId":"node-bad","privateKey":"\(goPriv64.base64EncodedString())","publicKey":"\(otherPub)"}
            """
            try Data(badJSON.utf8).write(to: idURL)
            do {
                _ = try DeviceNodeIdentityLoader.loadRegisteredIdentity(from: tempDir)
                throw TestFailure("Expected publicKey mismatch to throw")
            } catch DeviceIdentityLoadError.publicKeyMismatch {}

            // Symlink identity.json MUST fail closed (O_NOFOLLOW).
            let targetURL = tempDir.appendingPathComponent("real.json")
            try Data(idJSON.utf8).write(to: targetURL)
            try FileManager.default.removeItem(at: idURL)
            try FileManager.default.createSymbolicLink(at: idURL, withDestinationURL: targetURL)
            do {
                _ = try DeviceNodeIdentityLoader.loadRegisteredIdentity(from: tempDir)
                throw TestFailure("Expected symlink identity.json to be rejected via O_NOFOLLOW")
            } catch DeviceIdentityLoadError.unsafeFileType {}
        }

        check("16. Server LiveActivity ContentState Unix Epoch, Inbox Events & Deep-Link Validation") {
            #if canImport(ActivityKit)
            let serverJSON = """
            {
              "sessionID": "mpty-live-1",
              "titleRedacted": "This Mac · feat/auth",
              "agentKind": "claude",
              "turnState": "waiting_approval",
              "waitingCount": 2,
              "activeCount": 4,
              "staleAt": 1765000900
            }
            """
            let decoded = try JSONDecoder().decode(
                MobileTerminalLiveActivityAttributes.ContentState.self,
                from: Data(serverJSON.utf8)
            )
            guard decoded.activeSessionCount == 4,
                  decoded.primaryHostTitle == "This Mac · feat/auth",
                  decoded.isWaitingApproval,
                  decoded.waitingCount == 2,
                  !decoded.statusText.isEmpty,
                  decoded.staleAt == Date(timeIntervalSince1970: 1_765_000_900) else {
                throw TestFailure("Server LiveActivity ContentState decode mismatch: \(decoded)")
            }
            let reEncoded = try JSONEncoder().encode(decoded)
            let roundTripped = try JSONDecoder().decode(
                MobileTerminalLiveActivityAttributes.ContentState.self,
                from: reEncoded
            )
            guard roundTripped.staleAt == Date(timeIntervalSince1970: 1_765_000_900) else {
                throw TestFailure("LiveActivity staleAt round-trip shifted epoch: \(String(describing: roundTripped.staleAt))")
            }
            #endif

            let inboxJSON = """
            {
              "approvals": [{
                "id": "apr-rfc",
                "sessionId": "s1",
                "nodeId": "n1",
                "commandPreviewRedacted": "pnpm test",
                "riskLevel": "MEDIUM",
                "policyTier": "TIER_B_ASK",
                "nonce": "abc",
                "createdAt": "2026-12-07T12:00:00Z",
                "expiresAtMs": 1899999999000
              }],
              "events": [
                {"eventId":"e1","sessionId":"s1","seq":1,"kind":"turn.working","agentKind":"claude","source":"adapter_l1","turnState":"thinking","occurredAtMs":1765000001000},
                {"eventId":"e2","sessionId":"s1","seq":2,"kind":"turn.completed","agentKind":"claude","source":"adapter_l1","turnState":"turn_done","occurredAtUnixMs":1765000002000}
              ]
            }
            """
            let inbox = try JSONDecoder().decode(CockpitInboxPendingResponse.self, from: Data(inboxJSON.utf8))
            guard inbox.events.count == 2,
                  inbox.events[0].occurredAtUnixMs == 1_765_000_001_000,
                  inbox.events[1].occurredAtUnixMs == 1_765_000_002_000,
                  inbox.approvals.first?.createdAtUnixMs == 1_796_644_800_000 else {
                throw TestFailure("Inbox pending events/createdAt decode mismatch: \(inbox)")
            }

            // Deep-link scheme, traversal and multi-segment checks.
            let badURLs = [
                "https://approval/apr-1",
                "airtty://approval/a/b",
                "airtty://approval/..%2fadmin",
                "airtty://approval/a;b",
                "airtty://approval/" + String(repeating: "x", count: 65),
            ]
            for raw in badURLs {
                if let u = URL(string: raw), MobileAppModel.extractSafeDeepLinkSegment(from: u, maxBytes: 64).valid {
                    throw TestFailure("Expected unsafe URL to be rejected: \(raw)")
                }
            }
            guard let okURL = URL(string: "airtty://approval/apr-ok-1"),
                  MobileAppModel.extractSafeDeepLinkSegment(from: okURL, maxBytes: 64).segment == "apr-ok-1",
                  MobileServerAPIClient.sanitizeApprovalPathID("apr;bad") == nil else {
                throw TestFailure("Deep-link validation failed")
            }
        }

        await checkAsync("17. Fail-Closed High-Risk Quick Action, L3 Downgrade & Symlink PTY Store") {
            // L3 action tap lacking approvalID downgrades to .openTerminal.
            let l3Route = PushNotificationCoordinator.parseNotificationRoute(
                categoryIdentifier: AirTTYNotificationCategory.aiApproval,
                actionIdentifier: AirTTYNotificationAction.approveOnce,
                userInfo: ["terminalSessionID": "sess-1"]
            )
            guard l3Route?.kind == .openTerminal else {
                throw TestFailure("Expected L3 action without approvalID to downgrade to .openTerminal")
            }

            // Nested aps.category + uppercase riskLevel + OPEN_SUMMARY alias + silent dismiss.
            let apsHigh = PushNotificationCoordinator.parseNotificationRoute(
                categoryIdentifier: "",
                actionIdentifier: AirTTYNotificationAction.approveOnce,
                userInfo: ["aps": ["category": "AI_APPROVAL_HIGH_RISK"], "approvalID": "apr-h", "riskLevel": "HIGH"]
            )
            let summaryAlias = PushNotificationCoordinator.parseNotificationRoute(
                categoryIdentifier: AirTTYNotificationCategory.autopilotSummary,
                actionIdentifier: "OPEN_SUMMARY",
                userInfo: ["runID": "run-7"]
            )
            guard apsHigh?.kind == .openApprovalDetail,
                  summaryAlias?.kind == .openAutopilotSummary,
                  PushNotificationCoordinator.parseDismissedApprovalID(from: ["dismiss": true, "approvalId": "apr-z"]) == "apr-z" else {
                throw TestFailure("APNs nested category / OPEN_SUMMARY / dismiss parsing failed")
            }

            // Cached Tier C item MUST NOT be approved by a sparse route omitting risk/tier/category!
            let store = CockpitInboxStore(dataRoot: .memory())
            let tierC = CockpitApprovalItem(
                id: "apr-tier-c", sessionID: "s1", nodeID: "n1",
                commandPreviewRedacted: "git push -f", riskLevel: .high, policyTier: .tierCEscalate, nonce: "n-ok"
            )
            store.configureForTesting(approvals: [tierC])
            let sparse = CockpitNotificationRoute(kind: .quickApproveOnce, approvalID: "apr-tier-c", nonce: "n-ok")
            let api = MobileServerAPIClient()
            let key = Curve25519.Signing.PrivateKey()
            let approvedCached = await store.handleQuickNotificationDecision(
                route: sparse, allow: true, authBundle: nil, deviceNodeID: "d1", apiClient: api, privateKey: key
            )
            guard !approvedCached, store.pendingApprovals.count == 1, store.selectedApprovalForDetail?.id == "apr-tier-c" else {
                throw TestFailure("SECURITY VIOLATION: sparse route bypassed cached Tier C approval!")
            }

            // Uncached placeholder defaults to .high / .tierCEscalate and rejects quick allow.
            let uncached = CockpitNotificationRoute(kind: .quickApproveOnce, approvalID: "apr-unknown", nonce: "n-2")
            let approvedUncached = await store.handleQuickNotificationDecision(
                route: uncached, allow: true, authBundle: nil, deviceNodeID: "d1", apiClient: api, privateKey: key
            )
            guard !approvedUncached,
                  store.makeApprovalItem(from: uncached, approvalID: "apr-unknown").isHighRisk else {
                throw TestFailure("Expected uncached sparse route to fail closed to high risk")
            }
            store.evictDismissedApproval(id: "apr-tier-c")
            guard !store.pendingApprovals.contains(where: { $0.id == "apr-tier-c" }) else {
                throw TestFailure("Expected silent dismiss to evict apr-tier-c")
            }
            store.cancelTasks()

            // TerminalWorkspaceLayoutStore rejects symlink files via O_NOFOLLOW on both load and save.
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("airtty-layout-sym-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let layoutStore = TerminalWorkspaceLayoutStore(directoryURL: dir)
            let acct = "https://mesh.example.com|sym-user"
            let real = dir.appendingPathComponent("real.json")
            let targetFile = try layoutStore.fileURL(for: acct)
            let sample = TerminalWorkspaceLayoutSnapshot(
                splitTree: nil, companionPane: nil, companionFraction: 0.5,
                activeSessionID: nil, sessionOrder: [], sessionHints: []
            )
            try JSONEncoder().encode(sample).write(to: real)
            try FileManager.default.createSymbolicLink(at: targetFile, withDestinationURL: real)
            do {
                _ = try layoutStore.load(for: acct)
                throw TestFailure("Expected symlink layout file load to be refused via O_NOFOLLOW")
            } catch TerminalWorkspaceLayoutStoreError.symlinkRejected {}
            do {
                try layoutStore.save(sample, for: acct)
                throw TestFailure("Expected symlink layout file save to be refused")
            } catch TerminalWorkspaceLayoutStoreError.symlinkRejected {}
        }
    }
}
#endif
