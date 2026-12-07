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
        let effectiveShare = shareId ?? ecosystemStore.shareID(forSessionID: resolvedSession)
        if authStore.authBundle == nil && ecosystemStore.transcriptsBySessionID[resolvedSession] == nil {
            ecosystemStore.applyTranscriptResponse(
                MobileEcosystemStore.makeDemoTranscript(sessionId: resolvedSession)
            )
        }
        ecosystemStore.transcriptFilter = .all
        ecosystemStore.activeTranscriptTarget = TranscriptSheetTarget(
            sessionId: resolvedSession,
            title: title,
            nodeName: nodeName,
            shareId: effectiveShare
        )
    }

    func openShareCollabSheet(shareId: String, title: String, isOwner: Bool) {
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
            isDemoMode: fleetStore.isDemoMode,
            apiClient: apiClient
        )
    }

    /// Synchronizes an active terminal session controller with its share policy (fail-closed N8).
    func applyShareCollabLock(to session: MobileTerminalSessionController, shareId: String?) {
        let trimmed = shareId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = (trimmed?.isEmpty == false) ? trimmed : nil
        session.shareCollabID = effective
        let sessionKey = session.ptySessionID.isEmpty ? session.id.uuidString : session.ptySessionID
        ecosystemStore.bindSession(sessionKey, toShareID: effective)
        if let effective, !ecosystemStore.revokedShareIDs.contains(effective) {
            session.shareCollabPolicy = ecosystemStore.sharePoliciesByID[effective]
        } else {
            session.shareCollabPolicy = nil
        }
    }

    /// Returns whether sending an approval decision is allowed under any bound share collab policy.
    func isApprovalAllowedForSession(_ sessionId: String, tier: CanonicalPolicyTier) -> Bool {
        let shareId = ecosystemStore.shareID(forSessionID: sessionId)
        return ecosystemStore.canSubmitApproval(forShareID: shareId, tier: tier)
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
                    .environment(model)
                    .environment(model.authStore)
                    .environment(model.fleetStore)
                    .environment(ecosystemStore)
                    .preferredColorScheme(model.appearanceMode.colorScheme)
            }
            .sheet(item: collabBinding) { target in
                MobileShareCollabSheet(target: target)
                    .environment(model)
                    .environment(model.authStore)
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
