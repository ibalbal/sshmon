import SSHMonShared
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
        check("11. TerminalWorkspaceLayoutStore enforces account isolation, 0600 permissions, FileProtection & backup exclusion") {
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("airtty-layout-store-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }
            let store = TerminalWorkspaceLayoutStore(directoryURL: tempDir)
            let s1 = UUID(), s2 = UUID()
            var tree = TerminalSplitTree(leaf: s1)
            tree.split(s1, axis: .horizontal, inserting: s2, before: false)
            let hint1 = TerminalWorkspaceLayoutSnapshot.SessionHint(
                sessionID: s1, title: "This Mac", subtitle: "Mac Studio", serverID: nil,
                host: "", port: 22, username: "", peerNodeID: "node-mac-01", peerService: .peer,
                hostNodeID: "node-mac-01", ptySessionID: "server-pty-01", temporaryFontSizeOffset: 1.5
            )
            let snapshot = TerminalWorkspaceLayoutSnapshot(
                splitTree: tree, companionPane: nil, companionFraction: 0.5,
                activeSessionID: s2, sessionOrder: [s1, s2], sessionHints: [hint1]
            )
            let accountA = "https://mesh.example.com|user-a"
            let accountB = "https://mesh.example.com|user-b"
            try store.save(snapshot, for: accountA)
            let reloaded = try store.load(for: accountA)
            guard reloaded == snapshot,
                  try store.load(for: accountB) == nil else {
                throw TestFailure("Expected account-isolated layout snapshot round-trip")
            }
            let fileURL = try store.fileURL(for: accountA)
            let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
            let protection = attrs[.protectionKey] as? FileProtectionType
            let resourceValues = try fileURL.resourceValues(forKeys: [.isExcludedFromBackupKey])
            guard (perms & 0o777) == 0o600,
                  resourceValues.isExcludedFromBackup == true,
                  protection == nil || protection == .completeUntilFirstUserAuthentication else {
                throw TestFailure("Expected 0600 perms, backup exclusion, and completeUntilFirstUserAuthentication protection")
            }
            try store.clear(for: accountA)
            guard try store.load(for: accountA) == nil else {
                throw TestFailure("Expected cleared account layout to be removed")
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
                privateKey: key,
                stateDirectory: AirTTYDataRoot.memory().mobileMeshDirectory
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
                privateKey: key,
                stateDirectory: AirTTYDataRoot.memory().mobileMeshDirectory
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
            let store = CockpitInboxStore(dataRoot: .memory())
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
