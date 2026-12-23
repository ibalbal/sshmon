import Foundation
import SSHMonCore

extension EcosystemPanelState {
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

    func syncInviteRoleSelection() {
        if !myRole.canGrant(inviteRoleInput) {
            inviteRoleInput = grantableRoles.last ?? .viewer
        }
    }

    var availableAuditActions: [String] {
        Array(Set(auditEntries.map(\.action))).sorted()
    }

    static func normalizedActorFilter(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix("@") ? String(trimmed.dropFirst()) : trimmed
    }

    var filteredAuditEntries: [TeamAuditEntry] {
        let act = auditActionFilter.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let usr = Self.normalizedActorFilter(auditActorFilter).lowercased()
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
        if let local = localAuditVerification, let server = serverAuditVerification {
            if server.teamId != local.teamId || server.headSeq != local.headSeq || server.headHash != local.headHash {
                return .broken(seq: max(1, min(local.headSeq, server.headSeq) + 1), detail: "本地与服务端链头哈希不一致")
            }
            return .verified(count: local.checkedCount, headHash: local.headHash)
        }
        if let local = localAuditVerification {
            return .localOnlyVerified(count: local.checkedCount, headHash: local.headHash)
        }
        if let server = serverAuditVerification {
            return .serverOnlyVerified(count: server.checkedCount, headHash: server.headHash)
        }
        return .unverified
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
    }

    func refreshGovernance() async {
        teamGen &+= 1
        auditGen &+= 1
        verifyGen &+= 1
        let gen = teamGen
        isLoadingTeam = true
        isLoadingAudit = false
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
            let loadedTeams = try await data.backend.listTeams()
            guard gen == teamGen, !Task.isCancelled else { return }
            teams = loadedTeams
            let fetchedRelays = (try? await data.backend.listRecommendedRelays()) ?? relays
            guard gen == teamGen, !Task.isCancelled else { return }
            relays = RelayRegionInfo.sortRecommended(fetchedRelays)

            let targetTeamID = selectedTeamId.flatMap { existing in
                loadedTeams.contains(where: { $0.id == existing }) ? existing : nil
            } ?? loadedTeams.first?.id
            if let targetTeamID {
                if targetTeamID != selectedTeamId {
                    memberMutGen &+= 1
                    isMutatingMember = false
                    clearTeamScopedState()
                    selectedTeamId = targetTeamID
                    syncInviteRoleSelection()
                }
                await loadTeamScopedData(teamId: targetTeamID, expectedTeamGen: gen)
            } else {
                memberMutGen &+= 1
                isMutatingMember = false
                selectedTeamId = nil
                clearTeamScopedState()
                syncInviteRoleSelection()
            }
            let sid = selectedShareId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !sid.isEmpty {
                await loadShareCollab(shareId: sid)
            }
        } catch {
            guard gen == teamGen, !Task.isCancelled else { return }
            applyGovernanceError(error)
        }
    }

    func selectTeam(_ teamId: String) async {
        clearTeamScopedState()
        selectedTeamId = teamId
        syncInviteRoleSelection()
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
            let loadedMembers = try await data.backend.listTeamMembers(teamId)
            guard expectedTeamGen == teamGen, !Task.isCancelled else { return }
            let serverCheck = try? await data.backend.verifyTeamAudit(teamId)
            guard expectedTeamGen == teamGen, !Task.isCancelled else { return }
            let pinnedBefore: Int64 = if let s = serverCheck, s.valid, s.headSeq > 0, s.headSeq < Int64.max {
                s.headSeq + 1
            } else {
                0
            }
            let auditResp = try await data.backend.listTeamAudit(teamId, nil, nil, pinnedBefore, EcosystemGovernancePath.maxAuditLimit)
            guard expectedTeamGen == teamGen, !Task.isCancelled else { return }
            let loadedConnectors = try await data.backend.listTeamConnectors(teamId)
            guard expectedTeamGen == teamGen, !Task.isCancelled else { return }

            selectedTeamId = teamId
            syncInviteRoleSelection()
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
            let added = try await data.backend.addTeamMember(teamId, username, inviteRoleInput)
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
            let updated = try await data.backend.updateTeamMemberRole(teamId, member.id, newRole)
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
            try await data.backend.removeTeamMember(teamId, member.id)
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
        let usr = Self.normalizedActorFilter(auditActorFilter)
        isLoadingAudit = true
        governanceError = nil
        defer { if gen == auditGen { isLoadingAudit = false } }
        do {
            let resp = try await data.backend.listTeamAudit(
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

    /// Runs independent local SHA-256 verification alongside server `/audit/verify`.
    /// Pins `beforeSeq = server.headSeq + 1` when server verification succeeds so concurrent appends
    /// never cause false chain-head mismatches; retains local-only verdict if `/audit/verify` fails.
    func verifyAuditChain() async {
        guard let teamId = selectedTeamId, !isVerifyingAudit else { return }
        verifyGen &+= 1
        let vGen = verifyGen
        let tGen = teamGen
        isVerifyingAudit = true
        governanceError = nil
        governanceNotice = nil
        defer { if vGen == verifyGen { isVerifyingAudit = false } }

        var serverResult: AuditChainVerification?
        var serverError: Error?
        do {
            serverResult = try await data.backend.verifyTeamAudit(teamId)
        } catch {
            serverError = error
        }
        guard vGen == verifyGen, tGen == teamGen, selectedTeamId == teamId, !Task.isCancelled else { return }
        serverAuditVerification = serverResult

        if let s = serverResult, !s.valid {
            localAuditVerification = nil
            governanceError = "服务端审计哈希链校验异常（#\(max(1, s.firstBrokenSeq))）。"
            return
        }
        if let s = serverResult, s.headSeq == 0, s.checkedCount == 0 {
            localAuditVerification = AuditChainLocalVerifier.verify(teamId: teamId, entries: [])
            governanceNotice = "本地 + 服务端双校验通过：当前团队暂无审计记录（0 条）。"
            return
        }

        do {
            var allEntries: [TeamAuditEntry] = []
            var cursor: Int64 = if let s = serverResult, s.headSeq > 0, s.headSeq < Int64.max { s.headSeq + 1 } else { 0 }
            var isCompleteChain = false
            for _ in 0..<10 {
                let page = try await data.backend.listTeamAudit(teamId, nil, nil, cursor, EcosystemGovernancePath.maxAuditLimit)
                guard vGen == verifyGen, tGen == teamGen, selectedTeamId == teamId, !Task.isCancelled else { return }
                allEntries.append(contentsOf: page.entries)
                if page.nextBeforeSeq <= 0 || page.entries.isEmpty {
                    isCompleteChain = true
                    break
                }
                if cursor > 0 && page.nextBeforeSeq >= cursor { break }
                cursor = page.nextBeforeSeq
            }
            localAuditVerification = isCompleteChain
                ? AuditChainLocalVerifier.verify(teamId: teamId, entries: allEntries)
                : nil

            switch dualAuditStatus {
            case let .verified(count, _):
                governanceNotice = "本地 + 服务端双校验通过：共验证 \(count) 条 SHA-256 哈希链记录。"
            case let .localOnlyVerified(count, _):
                governanceNotice = "仅本地 SHA-256 校验通过（\(count) 条）；服务端校验未完成。"
                if let serverError { applyGovernanceError(serverError) }
            case let .serverOnlyVerified(count, _):
                governanceNotice = "服务端全链校验通过（\(count) 条）；链长超过本地 2,000 条分页上限，已跳过本地全量重算。"
            case let .broken(seq, _):
                governanceError = "审计哈希链校验异常（#\(seq)）。"
            case .unverified:
                if let serverError { applyGovernanceError(serverError) }
            }
        } catch {
            guard vGen == verifyGen, tGen == teamGen, selectedTeamId == teamId, !Task.isCancelled else { return }
            applyGovernanceError(error)
        }
    }

    func applyGovernanceError(_ error: Error) {
        if let eco = error as? EcosystemError, eco.isLicenseRequired {
            teamLicenseRequired = true
        }
        governanceError = error.localizedDescription
    }
}
