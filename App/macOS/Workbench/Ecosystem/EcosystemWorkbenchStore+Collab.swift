import Foundation
import SSHMonCore

extension EcosystemPanelState {
    // MARK: - Fail-Closed Collaborative Share Helpers (Invariant N8)

    /// Returns `collabPolicy` strictly when its `shareId` matches the trimmed `selectedShareId`,
    /// preventing stale cross-share display or accidental `PUT` against the wrong share.
    var activeCollabPolicyForSelectedShare: ShareCollabPolicy? {
        let sid = selectedShareId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty, let policy = collabPolicy, policy.shareId == sid else { return nil }
        return policy
    }

    /// Fail-closed collaborative share PTY input gate (invariant N8): never delegates raw PTY input.
    static func canSendPTYInput(for policy: ShareCollabPolicy?) -> Bool {
        guard let policy else { return false }
        return policy.effectiveAllowsPTYInput
    }

    /// Fail-closed collaborative share approval gate (invariant N8): unknown/unloaded or
    /// `readonly_spectate` blocks all tiers; Tier C is ALWAYS `false`.
    static func canApprove(for policy: ShareCollabPolicy?, tier: WorkbenchRiskTier) -> Bool {
        guard let policy, policy.mode == .collabApprove else { return false }
        switch tier {
        case .tierA: return policy.effectiveAllowsTierA
        case .tierB: return policy.effectiveAllowsTierB
        case .tierC: return false
        }
    }

    // MARK: - Share Collab Policy Load / Edit / Save

    func loadShareCollab(shareId: String) async {
        collabGen &+= 1
        collabSaveGen &+= 1
        isSavingCollab = false
        let cGen = collabGen
        let trimmed = shareId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            collabPolicy = nil
            return
        }
        selectedShareId = trimmed
        if collabPolicy?.shareId != trimmed {
            collabPolicy = nil
        }
        do {
            let loaded = try await data.backend.getShareCollab(trimmed)
            guard cGen == collabGen,
                  selectedShareId.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed,
                  !Task.isCancelled else { return }
            collabPolicy = ShareCollabPolicy(
                shareId: loaded.shareId.isEmpty ? trimmed : loaded.shareId,
                mode: loaded.mode,
                allowApprovalTierA: loaded.effectiveAllowsTierA,
                allowApprovalTierB: loaded.effectiveAllowsTierB,
                allowApprovalTierC: false,
                updatedAtUnixMs: loaded.updatedAtUnixMs
            )
        } catch {
            guard cGen == collabGen,
                  selectedShareId.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed,
                  !Task.isCancelled else { return }
            applyGovernanceError(error)
        }
    }

    func setCollabMode(_ mode: ShareCollabMode) {
        let sid = selectedShareId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty else { return }
        collabGen &+= 1
        collabSaveGen &+= 1
        isSavingCollab = false
        let current = activeCollabPolicyForSelectedShare ?? ShareCollabPolicy(shareId: sid)
        collabPolicy = ShareCollabPolicy(
            shareId: sid,
            mode: mode,
            allowApprovalTierA: mode == .collabApprove && current.allowApprovalTierA,
            allowApprovalTierB: mode == .collabApprove && current.allowApprovalTierB,
            allowApprovalTierC: false,
            updatedAtUnixMs: current.updatedAtUnixMs
        )
    }

    func setCollabTierA(_ allow: Bool) {
        guard let current = activeCollabPolicyForSelectedShare, current.mode == .collabApprove else { return }
        collabGen &+= 1
        collabSaveGen &+= 1
        isSavingCollab = false
        collabPolicy = ShareCollabPolicy(
            shareId: current.shareId,
            mode: .collabApprove,
            allowApprovalTierA: allow,
            allowApprovalTierB: current.allowApprovalTierB,
            allowApprovalTierC: false,
            updatedAtUnixMs: current.updatedAtUnixMs
        )
    }

    func setCollabTierB(_ allow: Bool) {
        guard let current = activeCollabPolicyForSelectedShare, current.mode == .collabApprove else { return }
        collabGen &+= 1
        collabSaveGen &+= 1
        isSavingCollab = false
        collabPolicy = ShareCollabPolicy(
            shareId: current.shareId,
            mode: .collabApprove,
            allowApprovalTierA: current.allowApprovalTierA,
            allowApprovalTierB: allow,
            allowApprovalTierC: false,
            updatedAtUnixMs: current.updatedAtUnixMs
        )
    }

    @discardableResult
    func saveCollabPolicy() async -> Bool {
        guard !isSavingCollab else { return false }
        let sid = selectedShareId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sid.isEmpty else {
            governanceError = "请先选择或输入共享会话 ID。"
            return false
        }
        let draft = activeCollabPolicyForSelectedShare ?? ShareCollabPolicy(shareId: sid, mode: .readonlySpectate)
        let validated: ShareCollabPolicy
        do {
            validated = try draft.validated()
        } catch {
            governanceError = error.localizedDescription
            return false
        }
        collabGen &+= 1
        collabSaveGen &+= 1
        let cGen = collabGen
        let sGen = collabSaveGen
        isSavingCollab = true
        governanceError = nil
        defer { if sGen == collabSaveGen { isSavingCollab = false } }
        do {
            let saved = try await data.backend.putShareCollab(validated, selectedTeamId)
            guard cGen == collabGen,
                  selectedShareId.trimmingCharacters(in: .whitespacesAndNewlines) == sid,
                  !Task.isCancelled else { return false }
            collabPolicy = ShareCollabPolicy(
                shareId: saved.shareId.isEmpty ? sid : saved.shareId,
                mode: saved.mode,
                allowApprovalTierA: saved.effectiveAllowsTierA,
                allowApprovalTierB: saved.effectiveAllowsTierB,
                allowApprovalTierC: false,
                updatedAtUnixMs: saved.updatedAtUnixMs
            )
            governanceNotice = "已保存共享协作策略（\(saved.mode == .readonlySpectate ? "只读围观" : "协作审批 · Tier C 永久锁定")）。"
            return true
        } catch {
            guard cGen == collabGen, !Task.isCancelled else { return false }
            applyGovernanceError(error)
            return false
        }
    }
}
