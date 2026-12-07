import Foundation
import SSHMonCore

extension EcosystemWorkbenchStore {
    // MARK: - Derived RBAC & Audit Properties

    var selectedTeam: TeamSummary? {
        guard let selectedTeamId else { return nil }
        return teams.first { $0.id == selectedTeamId }
    }

    var myRole: TeamRole { selectedTeam?.myRole ?? .viewer }
    var ownerCount: Int { members.filter { $0.role == .owner }.count }

    func canChangeRole(for member: TeamMemberRecord, to newRole: TeamRole) -> Bool {
        myRole.canModify(target: member.role, newRole: newRole, ownerCount: ownerCount)
    }

    func canRemoveMember(_ member: TeamMemberRecord) -> Bool {
        myRole.canRemove(target: member.role, ownerCount: ownerCount)
    }

    func isSoleOwner(_ member: TeamMemberRecord) -> Bool {
        member.role == .owner && ownerCount <= 1
    }

    var grantableRoles: [TeamRole] {
        TeamRole.allCases.filter { myRole.canGrant($0) }.sorted(by: >)
    }

    var availableAuditActions: [String] {
        Array(Set(auditEntries.map(\.action))).sorted()
    }

    var filteredAuditEntries: [TeamAuditEntry] {
        let act = auditActionFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let usr = auditActorFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return auditEntries.filter { entry in
            (act.isEmpty || entry.action.lowercased().contains(act))
                && (usr.isEmpty || entry.actorUsername.lowercased().contains(usr) || entry.actorUserId.lowercased().contains(usr))
        }
    }

    var dualAuditStatus: DualAuditChainStatus {
        if let local = localAuditVerification, !local.valid {
            return .broken(seq: max(1, local.firstBrokenSeq), detail: local.error ?? "本地 SHA-256 哈希链校验失败")
        }
        if let server = serverAuditVerification, !server.valid {
            return .broken(seq: max(1, server.firstBrokenSeq), detail: server.error ?? "服务端哈希链校验失败")
        }
        if let local = localAuditVerification {
            if let server = serverAuditVerification,
               server.teamId != local.teamId || server.headSeq != local.headSeq || server.headHash != local.headHash {
                return .broken(seq: max(1, min(local.headSeq, server.headSeq) + 1), detail: "本地与服务端链头哈希不一致")
            }
            return .verified(count: local.checkedCount, headHash: local.headHash)
        }
        if let server = serverAuditVerification {
            return .serverOnlyVerified(count: server.checkedCount, headHash: server.headHash)
        }
        return .unverified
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

    func clearTeamScopedState() {
        members = []
        auditEntries = []
        auditNextBeforeSeq = 0
        localAuditVerification = nil
        serverAuditVerification = nil
        connectors = []
        teamLicenseRequired = false
    }

    // MARK: - Team Switching & Refresh

    func openTeamGovernance(_ section: TeamGovernanceSection = .members) {
        activeGovernanceSection = section
        governanceSheetPresented = true
    }

    func refreshGovernance() async {
        teamGen &+= 1
        auditGen &+= 1
        verifyGen &+= 1
        let gen = teamGen
        isLoadingTeam = true
        isVerifyingAudit = false
        governanceError = nil
        teamLicenseRequired = false
        defer {
            if gen == teamGen {
                isLoadingTeam = false
                if !Task.isCancelled { hasLoadedGovernance = true }
            }
        }
        do {
            let loadedTeams = try await backend.listTeams()
            guard gen == teamGen, !Task.isCancelled else { return }
            teams = loadedTeams
            let fetchedRelays = (try? await backend.listRecommendedRelays()) ?? relays
            guard gen == teamGen, !Task.isCancelled else { return }
            relays = RelayRegionInfo.sortRecommended(fetchedRelays)

            let targetTeamID = selectedTeamId.flatMap { existing in
                loadedTeams.contains(where: { $0.id == existing }) ? existing : nil
            } ?? loadedTeams.first?.id
            if let targetTeamID {
                await loadTeamScopedData(teamId: targetTeamID, expectedTeamGen: gen)
            } else {
                clearTeamScopedState()
            }
            if !selectedShareId.isEmpty {
                await loadShareCollab(shareId: selectedShareId)
            }
        } catch {
            guard gen == teamGen, !Task.isCancelled else { return }
            applyGovernanceError(error)
        }
    }

    func selectTeam(_ teamId: String) async {
        clearTeamScopedState()
        selectedTeamId = teamId
        teamGen &+= 1
        auditGen &+= 1
        verifyGen &+= 1
        memberMutGen &+= 1
        let gen = teamGen
        isLoadingTeam = true
        isLoadingAudit = false
        isMutatingMember = false
        isVerifyingAudit = false
        governanceError = nil
        governanceNotice = nil
        defer { if gen == teamGen { isLoadingTeam = false } }
        await loadTeamScopedData(teamId: teamId, expectedTeamGen: gen)
    }

    private func loadTeamScopedData(teamId: String, expectedTeamGen: UInt64) async {
        do {
            let loadedMembers = try await backend.listTeamMembers(teamId)
            guard expectedTeamGen == teamGen, !Task.isCancelled else { return }
            let auditResp = try await backend.listTeamAudit(teamId, nil, nil, 0, EcosystemGovernancePath.maxAuditLimit)
            guard expectedTeamGen == teamGen, !Task.isCancelled else { return }
            let loadedConnectors = try await backend.listTeamConnectors(teamId)
            guard expectedTeamGen == teamGen, !Task.isCancelled else { return }
            let serverCheck = try? await backend.verifyTeamAudit(teamId)
            guard expectedTeamGen == teamGen, !Task.isCancelled else { return }

            selectedTeamId = teamId
            if !myRole.canGrant(inviteRoleInput) {
                inviteRoleInput = grantableRoles.last ?? .viewer
            }
            members = loadedMembers
            auditEntries = auditResp.entries.sorted { $0.seq > $1.seq }
            auditNextBeforeSeq = auditResp.nextBeforeSeq
            connectors = loadedConnectors
            localAuditVerification = auditResp.nextBeforeSeq == 0
                ? AuditChainLocalVerifier.verify(teamId: teamId, entries: auditResp.entries)
                : nil
            serverAuditVerification = serverCheck
        } catch {
            guard expectedTeamGen == teamGen, !Task.isCancelled else { return }
            applyGovernanceError(error)
        }
    }

    // MARK: - Member RBAC Mutations

    @discardableResult
    func inviteMember() async -> Bool {
        guard let teamId = selectedTeamId, !isMutatingMember else { return false }
        let username = inviteUsernameInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !username.isEmpty else {
            governanceError = "请输入要添加的成员用户名。"
            return false
        }
        guard myRole.canGrant(inviteRoleInput) else {
            governanceError = "当前角色无权授予 \(inviteRoleInput.rawValue) 权限。"
            return false
        }
        memberMutGen &+= 1
        let mGen = memberMutGen
        let tGen = teamGen
        isMutatingMember = true
        governanceError = nil
        defer { if mGen == memberMutGen { isMutatingMember = false } }
        do {
            let added = try await backend.addTeamMember(teamId, username, inviteRoleInput)
            guard mGen == memberMutGen, tGen == teamGen, selectedTeamId == teamId, !Task.isCancelled else { return false }
            members.append(added)
            inviteUsernameInput = ""
            governanceNotice = "已添加成员 @\(added.username)（\(added.role.rawValue)）。"
            return true
        } catch {
            guard mGen == memberMutGen, tGen == teamGen, selectedTeamId == teamId, !Task.isCancelled else { return false }
            applyGovernanceError(error)
            return false
        }
    }

    @discardableResult
    func updateMemberRole(_ member: TeamMemberRecord, to newRole: TeamRole) async -> Bool {
        guard let teamId = selectedTeamId, member.teamId == teamId, !isMutatingMember else { return false }
        guard canChangeRole(for: member, to: newRole) else {
            governanceError = isSoleOwner(member)
                ? "无法降级团队唯一 Owner，请先指定另一位 Owner。"
                : "当前角色无权将 @\(member.username) 调整为 \(newRole.rawValue)。"
            return false
        }
        memberMutGen &+= 1
        let mGen = memberMutGen
        let tGen = teamGen
        isMutatingMember = true
        governanceError = nil
        defer { if mGen == memberMutGen { isMutatingMember = false } }
        do {
            let updated = try await backend.updateTeamMemberRole(teamId, member.id, newRole)
            guard mGen == memberMutGen, tGen == teamGen, selectedTeamId == teamId, !Task.isCancelled else { return false }
            if let idx = members.firstIndex(where: { $0.id == member.id }) { members[idx] = updated }
            governanceNotice = "已将 @\(updated.username) 角色更新为 \(updated.role.rawValue)。"
            return true
        } catch {
            guard mGen == memberMutGen, tGen == teamGen, selectedTeamId == teamId, !Task.isCancelled else { return false }
            applyGovernanceError(error)
            return false
        }
    }

    @discardableResult
    func removeMember(_ member: TeamMemberRecord) async -> Bool {
        guard let teamId = selectedTeamId, member.teamId == teamId, !isMutatingMember else { return false }
        guard canRemoveMember(member) else {
            governanceError = isSoleOwner(member) ? "无法移除团队唯一 Owner。" : "当前角色无权移除 @\(member.username)。"
            return false
        }
        memberMutGen &+= 1
        let mGen = memberMutGen
        let tGen = teamGen
        isMutatingMember = true
        governanceError = nil
        defer { if mGen == memberMutGen { isMutatingMember = false } }
        do {
            try await backend.removeTeamMember(teamId, member.id)
            guard mGen == memberMutGen, tGen == teamGen, selectedTeamId == teamId, !Task.isCancelled else { return false }
            members.removeAll { $0.id == member.id }
            governanceNotice = "已移除成员 @\(member.username)。"
            return true
        } catch {
            guard mGen == memberMutGen, tGen == teamGen, selectedTeamId == teamId, !Task.isCancelled else { return false }
            applyGovernanceError(error)
            return false
        }
    }

    // MARK: - Audit Chain Load & Dual Verification

    func reloadAuditEntries() async {
        guard let teamId = selectedTeamId else { return }
        auditGen &+= 1
        let gen = auditGen
        let act = auditActionFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        let usr = auditActorFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        isLoadingAudit = true
        governanceError = nil
        defer { if gen == auditGen { isLoadingAudit = false } }
        do {
            let resp = try await backend.listTeamAudit(
                teamId, act.isEmpty ? nil : act, usr.isEmpty ? nil : usr, 0, EcosystemGovernancePath.maxAuditLimit
            )
            guard gen == auditGen, selectedTeamId == teamId, !Task.isCancelled else { return }
            auditEntries = resp.entries.sorted { $0.seq > $1.seq }
            auditNextBeforeSeq = resp.nextBeforeSeq
        } catch {
            guard gen == auditGen, selectedTeamId == teamId, !Task.isCancelled else { return }
            applyGovernanceError(error)
        }
    }

    /// Runs independent local SHA-256 verification across the unfiltered team chain alongside server `/audit/verify`.
    func verifyAuditChain() async {
        guard let teamId = selectedTeamId, !isVerifyingAudit else { return }
        verifyGen &+= 1
        let vGen = verifyGen
        let tGen = teamGen
        isVerifyingAudit = true
        governanceError = nil
        defer { if vGen == verifyGen { isVerifyingAudit = false } }
        do {
            var allEntries: [TeamAuditEntry] = []
            var cursor: Int64 = 0
            var isCompleteChain = false
            for _ in 0..<10 {
                let page = try await backend.listTeamAudit(teamId, nil, nil, cursor, EcosystemGovernancePath.maxAuditLimit)
                guard vGen == verifyGen, tGen == teamGen, selectedTeamId == teamId, !Task.isCancelled else { return }
                allEntries.append(contentsOf: page.entries)
                if page.nextBeforeSeq <= 0 || page.entries.isEmpty {
                    isCompleteChain = true
                    break
                }
                if cursor > 0 && page.nextBeforeSeq >= cursor { break }
                cursor = page.nextBeforeSeq
            }
            let localResult: AuditChainVerification? = isCompleteChain
                ? AuditChainLocalVerifier.verify(teamId: teamId, entries: allEntries)
                : nil
            localAuditVerification = localResult

            do {
                let serverResult = try await backend.verifyTeamAudit(teamId)
                guard vGen == verifyGen, tGen == teamGen, selectedTeamId == teamId, !Task.isCancelled else { return }
                serverAuditVerification = serverResult
            } catch {
                guard vGen == verifyGen, tGen == teamGen, selectedTeamId == teamId, !Task.isCancelled else { return }
                serverAuditVerification = nil
                applyGovernanceError(error)
                return
            }

            switch dualAuditStatus {
            case let .verified(count, _):
                governanceNotice = "本地 + 服务端双校验通过：共验证 \(count) 条 SHA-256 哈希链记录。"
            case let .serverOnlyVerified(count, _):
                governanceNotice = "服务端全链校验通过（\(count) 条）；链长超过本地 2,000 条分页上限，已跳过本地全量重算。"
            case let .broken(seq, _):
                governanceError = "审计哈希链校验异常（#\(seq)）。"
            case .unverified:
                break
            }
        } catch {
            guard vGen == verifyGen, tGen == teamGen, selectedTeamId == teamId, !Task.isCancelled else { return }
            applyGovernanceError(error)
        }
    }

    // MARK: - Share Collab Policy (N8 Tier C Hard Guard)

    func loadShareCollab(shareId: String) async {
        collabGen &+= 1
        let cGen = collabGen
        let trimmed = shareId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { collabPolicy = nil; return }
        selectedShareId = trimmed
        do {
            let loaded = try await backend.getShareCollab(trimmed)
            guard cGen == collabGen, selectedShareId == trimmed, !Task.isCancelled else { return }
            collabPolicy = ShareCollabPolicy(
                shareId: loaded.shareId,
                mode: loaded.mode,
                allowApprovalTierA: loaded.effectiveAllowsTierA,
                allowApprovalTierB: loaded.effectiveAllowsTierB,
                allowApprovalTierC: false,
                updatedAtUnixMs: loaded.updatedAtUnixMs
            )
        } catch {
            guard cGen == collabGen, selectedShareId == trimmed, !Task.isCancelled else { return }
            applyGovernanceError(error)
        }
    }

    func setCollabMode(_ mode: ShareCollabMode) {
        collabGen &+= 1
        let sid = selectedShareId.isEmpty ? (collabPolicy?.shareId ?? "") : selectedShareId
        let current = collabPolicy ?? ShareCollabPolicy(shareId: sid)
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
        guard let current = collabPolicy, current.mode == .collabApprove else { return }
        collabGen &+= 1
        collabPolicy = ShareCollabPolicy(
            shareId: current.shareId, mode: .collabApprove,
            allowApprovalTierA: allow, allowApprovalTierB: current.allowApprovalTierB,
            allowApprovalTierC: false, updatedAtUnixMs: current.updatedAtUnixMs
        )
    }

    func setCollabTierB(_ allow: Bool) {
        guard let current = collabPolicy, current.mode == .collabApprove else { return }
        collabGen &+= 1
        collabPolicy = ShareCollabPolicy(
            shareId: current.shareId, mode: .collabApprove,
            allowApprovalTierA: current.allowApprovalTierA, allowApprovalTierB: allow,
            allowApprovalTierC: false, updatedAtUnixMs: current.updatedAtUnixMs
        )
    }

    @discardableResult
    func saveCollabPolicy() async -> Bool {
        guard !isSavingCollab else { return false }
        let sid = selectedShareId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let draft = collabPolicy ?? (sid.isEmpty ? nil : ShareCollabPolicy(shareId: sid)) else {
            governanceError = "请先选择或输入共享会话 ID。"
            return false
        }
        let validated: ShareCollabPolicy
        do {
            validated = try draft.validated()
        } catch {
            governanceError = error.localizedDescription
            return false
        }
        collabGen &+= 1
        let cGen = collabGen
        isSavingCollab = true
        governanceError = nil
        defer { if cGen == collabGen { isSavingCollab = false } }
        do {
            let saved = try await backend.putShareCollab(validated, selectedTeamId)
            guard cGen == collabGen, !Task.isCancelled else { return false }
            collabPolicy = ShareCollabPolicy(
                shareId: saved.shareId, mode: saved.mode,
                allowApprovalTierA: saved.effectiveAllowsTierA,
                allowApprovalTierB: saved.effectiveAllowsTierB,
                allowApprovalTierC: false, updatedAtUnixMs: saved.updatedAtUnixMs
            )
            governanceNotice = "已保存共享协作策略（\(saved.mode == .readonlySpectate ? "只读围观" : "协作审批 · Tier C 永久锁定")）。"
            return true
        } catch {
            guard cGen == collabGen, !Task.isCancelled else { return false }
            applyGovernanceError(error)
            return false
        }
    }

    func applyGovernanceError(_ error: Error) {
        if let eco = error as? EcosystemError, eco.isLicenseRequired {
            teamLicenseRequired = true
        }
        governanceError = error.localizedDescription
    }
}
