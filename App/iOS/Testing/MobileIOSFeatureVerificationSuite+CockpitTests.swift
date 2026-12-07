#if DEBUG
import CryptoKit
import Foundation
import SSHMonCore
import UserNotifications

extension MobileIOSFeatureVerificationSuite {
    static func runCockpitChecks(
        check: (String, () throws -> Void) -> Void,
        checkAsync: (String, @MainActor () async throws -> Void) async -> Void
    ) async {
        check("11. PersistentPTYSessionStore Round-Trip, 0600 Perms & 12h Expiry Prune") {
            guard PersistentPTYSessionStore.defaultPTYDetachedTTL == 12 * 60 * 60 else {
                throw TestFailure("Expected defaultPTYDetachedTTL == 43200s (12h)")
            }
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("airtty-pty-store-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let storeURL = tempDir.appendingPathComponent("sessions.json")
            let store = PersistentPTYSessionStore(fileURL: storeURL)

            let baseNow = Date(timeIntervalSince1970: 1_800_000_000)
            let hostID = UUID()
            let freshRec = PersistentPTYSessionRecord(
                sessionID: UUID(),
                ptySessionID: "mpty-fresh-01",
                hostID: hostID,
                nodeID: "node-mac-01",
                workspaceID: "ws-auth",
                title: "This Mac",
                subtitle: "T3 Mesh",
                receivedBytes: 32_768,
                detachedAt: baseNow.addingTimeInterval(-60 * 60),
                updatedAt: baseNow.addingTimeInterval(-60 * 60)
            )
            let expiredRec = PersistentPTYSessionRecord(
                sessionID: UUID(),
                ptySessionID: "mpty-stale-02",
                hostID: UUID(),
                nodeID: "node-old-02",
                workspaceID: "ws-old",
                title: "old-box",
                subtitle: "T3 Mesh",
                receivedBytes: 1_024,
                detachedAt: baseNow.addingTimeInterval(-(12 * 60 * 60 + 5)),
                updatedAt: baseNow.addingTimeInterval(-(12 * 60 * 60 + 5))
            )

            store.upsert(freshRec, now: baseNow)
            store.upsert(expiredRec, now: baseNow)

            let reloaded = PersistentPTYSessionStore(fileURL: storeURL)
            let active = reloaded.activeRecords(now: baseNow)
            guard active.count == 1,
                  active.first == freshRec,
                  let restored = reloaded.restoreRecord(hostID: hostID, nodeID: nil, workspaceID: nil, now: baseNow),
                  restored.ptySessionID == "mpty-fresh-01",
                  restored.receivedBytes == 32_768 else {
                throw TestFailure("Expected fresh PTY record round-trip and stale >12h record pruned, got \(active)")
            }

            let attrs = try FileManager.default.attributesOfItem(atPath: storeURL.path)
            if let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue {
                guard (perms & 0o777) == 0o600 else {
                    throw TestFailure("Expected 0o600 permissions on PTY store file, got \(String(perms, radix: 8))")
                }
            }

            // Advance wall clock past 12h from detachedAt -> pruned automatically!
            let afterTTL = baseNow.addingTimeInterval(11 * 60 * 60 + 10)
            let prunedCount = reloaded.pruneExpired(now: afterTTL)
            guard prunedCount == 1, reloaded.activeRecords(now: afterTTL).isEmpty else {
                throw TestFailure("Expected record to expire after 12h TTL (pruned=\(prunedCount))")
            }
        }

        check("12. ApprovalDecisionSigner Canonical Ed25519 Sign/Verify & Tier C Downgrade") {
            let key = Curve25519.Signing.PrivateKey()
            let tsMs: Int64 = 1_765_000_123_456
            let canonical = ApprovalDecisionSigner.canonicalPayload(
                approvalID: "apr-42",
                allow: true,
                scope: .once,
                nonce: "nonce-xyz",
                timestampMs: tsMs
            )
            let expected = "airtty-approval-v1:\napr-42\ntrue\nonce\nnonce-xyz\n1765000123456"
            guard canonical == expected else {
                throw TestFailure("Canonical payload mismatch: \(canonical)")
            }

            // Tier C MUST downgrade requested `.workspace` scope to `.once` prior to signing!
            let signedTierC = try ApprovalDecisionSigner.signDecision(
                approvalID: "apr-42",
                allow: true,
                requestedScope: .workspace,
                policyTier: .tierCEscalate,
                riskLevel: .high,
                nonce: "nonce-xyz",
                actorDeviceID: "dev-iphone-01",
                reason: "reviewed",
                timestampMs: tsMs,
                privateKey: key
            )
            guard signedTierC.scope == CanonicalApprovalScope.once.rawValue,
                  ApprovalDecisionSigner.verifyDecision(signedTierC, publicKey: key.publicKey) else {
                throw TestFailure("Tier C decision failed scope downgrade or Ed25519 verification")
            }

            // Tampering with any signed field MUST invalidate verification!
            var tampered = signedTierC
            tampered.allow = false
            guard !ApprovalDecisionSigner.verifyDecision(tampered, publicKey: key.publicKey) else {
                throw TestFailure("Tampered approval decision unexpectedly verified")
            }

            // Wrong public key MUST fail verification!
            let otherKey = Curve25519.Signing.PrivateKey()
            guard !ApprovalDecisionSigner.verifyDecision(signedTierC, publicKey: otherKey.publicKey) else {
                throw TestFailure("Signature verified under unrelated Ed25519 public key")
            }

            // Tier B preserves `.workspace` scope when explicitly requested.
            let signedTierB = try ApprovalDecisionSigner.signDecision(
                approvalID: "apr-43",
                allow: true,
                requestedScope: .workspace,
                policyTier: .tierBAsk,
                riskLevel: .medium,
                nonce: "nonce-abc",
                actorDeviceID: "dev-iphone-01",
                timestampMs: tsMs,
                privateKey: key
            )
            guard signedTierB.scope == CanonicalApprovalScope.workspace.rawValue,
                  ApprovalDecisionSigner.verifyDecision(signedTierB, publicKey: key.publicKey) else {
                throw TestFailure("Tier B workspace-scoped decision failed verification")
            }
        }

        await checkAsync("13. Actionable APNs Categories (AI_APPROVAL_HIGH_RISK Has ZERO APPROVE_ONCE)") {
            let built = PushNotificationCoordinator.buildNotificationCategories()
            let byID = Dictionary(uniqueKeysWithValues: built.map { ($0.identifier, $0) })

            guard let tierB = byID[AirTTYNotificationCategory.aiApproval],
                  let tierC = byID[AirTTYNotificationCategory.aiApprovalHighRisk],
                  let summary = byID[AirTTYNotificationCategory.autopilotSummary] else {
                throw TestFailure("Missing one or more required UNNotificationCategory definitions")
            }

            let tierBActionIDs = Set(tierB.actions.map(\.identifier))
            guard tierBActionIDs == [
                AirTTYNotificationAction.approveOnce,
                AirTTYNotificationAction.deny,
                AirTTYNotificationAction.quickReply,
            ] else {
                throw TestFailure("Unexpected AI_APPROVAL actions: \(tierBActionIDs)")
            }
            guard let approveAction = tierB.actions.first(where: { $0.identifier == AirTTYNotificationAction.approveOnce }),
                  approveAction.options.contains(.authenticationRequired),
                  tierB.actions.first(where: { $0.identifier == AirTTYNotificationAction.quickReply }) is UNTextInputNotificationAction else {
                throw TestFailure("AI_APPROVAL action options or text input type mismatch")
            }

            let tierCActionIDs = Set(tierC.actions.map(\.identifier))
            guard !tierCActionIDs.contains(AirTTYNotificationAction.approveOnce),
                  tierCActionIDs == [AirTTYNotificationAction.openInApp, AirTTYNotificationAction.deny] else {
                throw TestFailure("SECURITY VIOLATION: AI_APPROVAL_HIGH_RISK actions invalid: \(tierCActionIDs)")
            }
            guard let openAction = tierC.actions.first(where: { $0.identifier == AirTTYNotificationAction.openInApp }),
                  openAction.options.contains(.foreground) else {
                throw TestFailure("AI_APPROVAL_HIGH_RISK OPEN_IN_APP must use .foreground")
            }

            let summaryActionIDs = Set(summary.actions.map(\.identifier))
            guard summaryActionIDs == [AirTTYNotificationAction.viewSummary, AirTTYNotificationAction.openTerminal] else {
                throw TestFailure("Unexpected AUTOPILOT_SUMMARY actions: \(summaryActionIDs)")
            }

            // Register with UNUserNotificationCenter and verify high-risk route defense-in-depth!
            PushNotificationCoordinator.shared.registerNotificationCategories()
            let parsedHighRiskAttempt = PushNotificationCoordinator.parseNotificationRoute(
                categoryIdentifier: AirTTYNotificationCategory.aiApprovalHighRisk,
                actionIdentifier: AirTTYNotificationAction.approveOnce,
                userInfo: ["approvalID": "apr-99", "nonce": "n1", "riskLevel": "high", "nodeID": "mac-1"]
            )
            guard parsedHighRiskAttempt?.kind == .openApprovalDetail,
                  parsedHighRiskAttempt?.approvalID == "apr-99",
                  parsedHighRiskAttempt?.nonce == "n1" else {
                throw TestFailure("High-risk APPROVE_ONCE must downgrade to .openApprovalDetail")
            }

            let registered = await UNUserNotificationCenter.current().notificationCategories()
            if let regHigh = registered.first(where: { $0.identifier == AirTTYNotificationCategory.aiApprovalHighRisk }) {
                guard !regHigh.actions.contains(where: { $0.identifier == AirTTYNotificationAction.approveOnce }) else {
                    throw TestFailure("Registered AI_APPROVAL_HIGH_RISK category exposed APPROVE_ONCE!")
                }
            }
        }

        check("14. CockpitInboxStore Clears Stale 409 Conflict & 410 Gone Approvals Cleanly") {
            let store = CockpitInboxStore()
            let a1 = CockpitApprovalItem(id: "apr-409", sessionID: "s1", nodeID: "n1", commandPreviewRedacted: "pnpm add x")
            let a2 = CockpitApprovalItem(id: "apr-410", sessionID: "s2", nodeID: "n1", commandPreviewRedacted: "git push")
            store.configureForTesting(approvals: [a1, a2])

            guard store.applyDecisionResult(.conflictAlreadyResolved, approvalID: "apr-409", allow: true),
                  store.pendingApprovals.map(\.id) == ["apr-410"] else {
                throw TestFailure("Expected 409 Conflict to clear stale approval card")
            }
            guard store.applyDecisionResult(.goneExpired, approvalID: "apr-410", allow: false),
                  store.pendingApprovals.isEmpty else {
                throw TestFailure("Expected 410 Gone to clear expired approval card")
            }
            store.cancelTasks()
        }

        await runCockpitSecurityAndParityChecks(check: check, checkAsync: checkAsync)
    }
}
#endif
