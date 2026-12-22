import Foundation
import SSHMonCore
import SwiftUI

/// Convenience cross-store wiring for M5 ecosystem features, keeping `MobileAppModel.swift`
/// and `SSHMonIOSApp.swift` strictly under the 350-line advisory threshold.
@MainActor
public extension MobileAppModel {
    func openTranscriptSheet(
        sessionId: String,
        title: String,
        nodeName: String,
        shareId: String? = nil
    ) {
        let resolvedSession = sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? MobileEcosystemStore.demoTranscriptSessionID
            : sessionId
        let effectiveShare = shareId ?? resolvedShareID(forSessionID: resolvedSession)
        if fleetStore.isDemoMode && authStore.authBundle == nil
            && ecosystemStore.transcriptsBySessionID[resolvedSession] == nil {
            ecosystemStore.applyTranscriptResponse(
                MobileEcosystemStore.makeDemoTranscript(sessionId: resolvedSession)
            )
        }
        ecosystemStore.lastError = ""
        ecosystemStore.transcriptFilter = .all
        ecosystemStore.activeTranscriptTarget = TranscriptSheetTarget(
            sessionId: resolvedSession,
            title: title,
            nodeName: nodeName,
            shareId: effectiveShare
        )
    }

    func openShareCollabSheet(shareId: String, title: String, isOwner: Bool) {
        ecosystemStore.lastError = ""
        ecosystemStore.activeCollabSheetTarget = ShareCollabSheetTarget(
            shareId: shareId,
            title: title,
            isOwner: isOwner
        )
    }

    func refreshEcosystemGovernance() async {
        if let bundle = authStore.authBundle {
            ecosystemStore.activateAccountScope(MobileSnippetSyncService.accountKey(for: bundle))
        }
        await ecosystemStore.refreshGovernance(
            authBundle: authStore.authBundle,
            isDemoMode: fleetStore.isDemoMode && authStore.authBundle == nil,
            apiClient: apiClient
        )
    }

    /// Synchronizes an active terminal session controller with its share policy (fail-closed N8),
    /// binding BOTH `session.id.uuidString` and non-empty `session.ptySessionID`.
    func applyShareCollabLock(to session: MobileTerminalSessionController, shareId: String?) {
        let trimmed = shareId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = (trimmed?.isEmpty == false) ? trimmed : nil
        session.shareCollabID = effective
        ecosystemStore.bindSession(session.id.uuidString, toShareID: effective)
        if let ptyID = session.ptySessionID?.trimmingCharacters(in: .whitespacesAndNewlines), !ptyID.isEmpty {
            ecosystemStore.bindSession(ptyID, toShareID: effective)
        }
        if let effective, !ecosystemStore.revokedShareIDs.contains(effective) {
            session.shareCollabPolicy = ecosystemStore.sharePoliciesByID[effective]
        } else {
            session.shareCollabPolicy = nil
        }
    }

    /// Propagates updated, evicted, or revoked share policy state to all matching live terminal sessions.
    func syncSharePolicyToTerminalSessions(shareId: String) {
        let updated: ShareCollabPolicy? = ecosystemStore.revokedShareIDs.contains(shareId)
            ? nil
            : ecosystemStore.sharePoliciesByID[shareId]
        for session in terminalStore.sessions where session.shareCollabID == shareId {
            session.shareCollabPolicy = updated
        }
    }

    /// Resolves any bound share ID for `sessionId` across both persisted map keys and live controllers
    /// (prevents fail-open drift when `ptySessionID` arrives after initial lock binding).
    func resolvedShareID(forSessionID sessionId: String) -> String? {
        ecosystemStore.resolvedShareID(forSessionID: sessionId, liveSessions: terminalStore.sessions)
    }

    /// Returns whether sending an approval decision is allowed under any bound share collab policy.
    func isApprovalAllowedForSession(_ sessionId: String, tier: CanonicalPolicyTier) -> Bool {
        ecosystemStore.canSubmitApproval(forShareID: resolvedShareID(forSessionID: sessionId), tier: tier)
    }

    /// Fail-closed gate for APNs quick actions (`quickApproveOnce`, `quickDeny`, `quickReply`).
    func isQuickNotificationApprovalAllowed(for route: CockpitNotificationRoute) -> (allowed: Bool, tier: CanonicalPolicyTier) {
        ecosystemStore.evaluateQuickNotificationApproval(
            route: route,
            pendingApprovals: cockpitStore.pendingApprovals,
            liveSessions: terminalStore.sessions
        )
    }
}

@MainActor
public extension MobileEcosystemStore {
    /// Resolves a share ID across persisted session bindings and live `MobileTerminalSessionController`s.
    func resolvedShareID(
        forSessionID sessionId: String,
        liveSessions: [MobileTerminalSessionController]
    ) -> String? {
        let clean = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        if let mapped = shareID(forSessionID: clean) { return mapped }
        if let live = liveSessions.first(where: {
            $0.id.uuidString.caseInsensitiveCompare(clean) == .orderedSame
                || ($0.ptySessionID.map { !$0.isEmpty && $0 == clean } ?? false)
        }), let sid = live.shareCollabID?.trimmingCharacters(in: .whitespacesAndNewlines), !sid.isEmpty {
            return sid
        }
        return nil
    }

    /// Pure side-effect-free APNs quick-action fail-closed evaluator.
    func evaluateQuickNotificationApproval(
        route: CockpitNotificationRoute,
        pendingApprovals: [CockpitApprovalItem],
        liveSessions: [MobileTerminalSessionController]
    ) -> (allowed: Bool, tier: CanonicalPolicyTier) {
        let cached = route.approvalID.flatMap { aid in pendingApprovals.first(where: { $0.id == aid }) }
        let sid = (cached?.sessionID ?? route.sessionID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTier: CanonicalPolicyTier = (cached?.isHighRisk == true || route.isHighRisk)
            ? .tierCEscalate
            : (cached?.policyTier ?? route.policyTier ?? .tierCEscalate)
        let shareId = resolvedShareID(forSessionID: sid, liveSessions: liveSessions)
        return (canSubmitApproval(forShareID: shareId, tier: effectiveTier), effectiveTier)
    }
}

/// Hosts root-level M5 sheets (`MobileTranscriptSheetView` & `MobileShareCollabSheet`) so
/// `SSHMonIOSApp.swift` stays compact and `<= 350` lines.
struct MobileEcosystemSheetsModifier: ViewModifier {
    @Bindable var ecosystemStore: MobileEcosystemStore
    let model: MobileAppModel
    let isActive: Bool

    private var transcriptBinding: Binding<TranscriptSheetTarget?> {
        Binding(
            get: { isActive ? ecosystemStore.activeTranscriptTarget : nil },
            set: { if isActive { ecosystemStore.activeTranscriptTarget = $0 } }
        )
    }

    private var collabBinding: Binding<ShareCollabSheetTarget?> {
        Binding(
            get: { isActive ? ecosystemStore.activeCollabSheetTarget : nil },
            set: { if isActive { ecosystemStore.activeCollabSheetTarget = $0 } }
        )
    }

    func body(content: Content) -> some View {
        content
            .sheet(item: transcriptBinding) { target in
                MobileTranscriptSheetView(target: target)
                    .environment(model).environment(model.authStore)
                    .environment(model.fleetStore).environment(ecosystemStore)
                    .preferredColorScheme(model.appearanceMode.colorScheme)
            }
            .sheet(item: collabBinding) { target in
                MobileShareCollabSheet(target: target)
                    .environment(model).environment(model.authStore)
                    .environment(ecosystemStore)
                    .preferredColorScheme(model.appearanceMode.colorScheme)
            }
    }
}

/// Zero-size isolated sheet host placed inside `MobileFullScreenTerminalView` so sheets present
/// above the terminal `fullScreenCover` without adding observation dependencies to the terminal body.
struct MobileEcosystemTerminalSheetHost: View {
    @Environment(MobileAppModel.self) private var model
    @Environment(MobileEcosystemStore.self) private var ecosystemStore

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .modifier(MobileEcosystemSheetsModifier(ecosystemStore: ecosystemStore, model: model, isActive: true))
    }
}
