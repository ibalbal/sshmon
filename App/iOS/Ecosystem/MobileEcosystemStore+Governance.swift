import Foundation
import SSHMonCore
import SSHMonShared

/// Team governance, dual SHA-256 audit chain verification, preferred relay selection,
/// and collaborative share policy mutation operations for `MobileEcosystemStore`.
@MainActor
public extension MobileEcosystemStore {
    func refreshGovernance(
        authBundle: MobileAuthBundle?,
        isDemoMode: Bool,
        apiClient: MobileServerAPIClient
    ) async {
        guard let bundle = authBundle else {
            if isDemoMode && teams.isEmpty && relays.isEmpty { loadDemoData() }
            return
        }
        teamGeneration &+= 1
        let sGen = sessionGeneration
        let tGen = teamGeneration
        isLoadingGovernance = true
        isServerPreM5 = false
        requiresTeamLicense = false
        licenseHintMessage = ""
        defer { if sessionGeneration == sGen && teamGeneration == tGen { isLoadingGovernance = false } }
        do {
            async let teamsTask = apiClient.fetchTeams(serverURL: bundle.serverUrl, accessToken: bundle.accessToken)
            async let relaysTask = apiClient.fetchRecommendedRelays(serverURL: bundle.serverUrl, accessToken: bundle.accessToken)
            let fetchedTeams = try await teamsTask
            let fetchedRelays = (try? await relaysTask) ?? []
            guard !Task.isCancelled, sessionGeneration == sGen, teamGeneration == tGen else { return }
            teams = fetchedTeams
            relays = RelayRegionInfo.sortRecommended(fetchedRelays)
            if let current = selectedTeamID, fetchedTeams.contains(where: { $0.id == current }) {
                selectedTeamID = current
            } else {
                selectedTeamID = fetchedTeams.first?.id
            }
            lastError = ""
            if let teamID = selectedTeamID {
                await loadTeamDetails(teamId: teamID, authBundle: bundle, apiClient: apiClient, expectedTeamGen: tGen)
            } else {
                members = []; connectors = []; auditEntries = []; auditNextBeforeSeq = 0; auditVerification = .idle
            }
        } catch {
            guard !Task.isCancelled, sessionGeneration == sGen, teamGeneration == tGen else { return }
            handleGovernanceError(error)
        }
    }

    func selectTeam(
        _ teamId: String,
        authBundle: MobileAuthBundle?,
        apiClient: MobileServerAPIClient
    ) async {
        guard selectedTeamID != teamId || members.isEmpty else { return }
        selectedTeamID = teamId
        teamGeneration &+= 1
        auditGeneration &+= 1
        auditEntries = []
        auditNextBeforeSeq = 0
        auditVerification = .idle
        guard let bundle = authBundle else {
            loadDemoDetails(forTeamID: teamId)
            return
        }
        await loadTeamDetails(teamId: teamId, authBundle: bundle, apiClient: apiClient, expectedTeamGen: teamGeneration)
    }

    private func loadTeamDetails(
        teamId: String,
        authBundle: MobileAuthBundle,
        apiClient: MobileServerAPIClient,
        expectedTeamGen: UInt64
    ) async {
        let sGen = sessionGeneration
        do {
            async let membersTask = apiClient.fetchTeamMembers(
                serverURL: authBundle.serverUrl, accessToken: authBundle.accessToken, teamId: teamId
            )
            async let connectorsTask = apiClient.fetchTeamConnectors(
                serverURL: authBundle.serverUrl, accessToken: authBundle.accessToken, teamId: teamId
            )
            let (fetchedMembers, fetchedConnectors) = try await (membersTask, connectorsTask)
            guard !Task.isCancelled, sessionGeneration == sGen, teamGeneration == expectedTeamGen else { return }
            members = fetchedMembers
            connectors = fetchedConnectors
            await refreshAudit(authBundle: authBundle, apiClient: apiClient)
        } catch {
            guard !Task.isCancelled, sessionGeneration == sGen, teamGeneration == expectedTeamGen else { return }
            handleGovernanceError(error)
        }
    }

    func refreshAudit(authBundle: MobileAuthBundle?, apiClient: MobileServerAPIClient) async {
        guard let teamId = selectedTeamID else { return }
        auditGeneration &+= 1
        let sGen = sessionGeneration
        let tGen = teamGeneration
        let aGen = auditGeneration
        guard let bundle = authBundle else {
            let full = Self.buildValidDemoAuditChain(teamId: teamId).sorted { $0.seq > $1.seq }
            let act = auditActionFilter.trimmingCharacters(in: .whitespacesAndNewlines)
            auditEntries = act.isEmpty ? full : full.filter { $0.action == act }
            auditNextBeforeSeq = 0
            return
        }
        isLoadingAudit = true
        defer { if sessionGeneration == sGen && auditGeneration == aGen { isLoadingAudit = false } }
        do {
            let resp = try await apiClient.fetchTeamAudit(
                serverURL: bundle.serverUrl,
                accessToken: bundle.accessToken,
                teamId: teamId,
                action: auditActionFilter.isEmpty ? nil : auditActionFilter,
                actor: auditActorFilter.isEmpty ? nil : auditActorFilter
            )
            guard !Task.isCancelled, sessionGeneration == sGen, teamGeneration == tGen, auditGeneration == aGen else { return }
            auditEntries = resp.entries
            auditNextBeforeSeq = resp.nextBeforeSeq
            lastError = ""
        } catch {
            guard !Task.isCancelled, sessionGeneration == sGen, auditGeneration == aGen else { return }
            handleGovernanceError(error)
        }
    }

    func loadMoreAudit(authBundle: MobileAuthBundle?, apiClient: MobileServerAPIClient) async {
        guard let bundle = authBundle, let teamId = selectedTeamID, auditNextBeforeSeq > 0, !isLoadingMoreAudit else { return }
        let sGen = sessionGeneration
        let tGen = teamGeneration
        let aGen = auditGeneration
        let cursor = auditNextBeforeSeq
        isLoadingMoreAudit = true
        defer { if sessionGeneration == sGen && auditGeneration == aGen { isLoadingMoreAudit = false } }
        do {
            let resp = try await apiClient.fetchTeamAudit(
                serverURL: bundle.serverUrl,
                accessToken: bundle.accessToken,
                teamId: teamId,
                action: auditActionFilter.isEmpty ? nil : auditActionFilter,
                actor: auditActorFilter.isEmpty ? nil : auditActorFilter,
                beforeSeq: cursor
            )
            guard !Task.isCancelled, sessionGeneration == sGen, teamGeneration == tGen, auditGeneration == aGen else { return }
            let existing = Set(auditEntries.map(\.seq))
            auditEntries.append(contentsOf: resp.entries.filter { !existing.contains($0.seq) })
            auditNextBeforeSeq = resp.nextBeforeSeq
        } catch {
            guard !Task.isCancelled, sessionGeneration == sGen, auditGeneration == aGen else { return }
            handleGovernanceError(error)
        }
    }

    /// Performs dual server + independent client SHA-256 verification via `AuditChainLocalVerifier`.
    @discardableResult
    func runDualAuditVerification(
        authBundle: MobileAuthBundle?,
        apiClient: MobileServerAPIClient
    ) async -> Bool {
        guard let teamId = selectedTeamID else { return false }
        let sGen = sessionGeneration
        let tGen = teamGeneration
        auditVerification = .verifying

        guard let bundle = authBundle else {
            let full = Self.buildValidDemoAuditChain(teamId: teamId)
            let local = AuditChainLocalVerifier.verify(teamId: teamId, entries: full)
            return applyVerificationOutcome(server: local, local: local, localFullChain: true)
        }
        do {
            let server = try await apiClient.verifyTeamAudit(
                serverURL: bundle.serverUrl, accessToken: bundle.accessToken, teamId: teamId
            )
            var collected: [TeamAuditEntry] = []
            var beforeSeq: Int64?
            var reachedGenesis = false
            for _ in 0..<Self.maxLocalVerifyPages {
                let page = try await apiClient.fetchTeamAudit(
                    serverURL: bundle.serverUrl,
                    accessToken: bundle.accessToken,
                    teamId: teamId,
                    beforeSeq: beforeSeq,
                    limit: MobileServerAPIClient.maxTeamAuditLimit
                )
                collected.append(contentsOf: page.entries)
                if page.nextBeforeSeq <= 0 {
                    reachedGenesis = true
                    break
                }
                beforeSeq = page.nextBeforeSeq
            }
            guard !Task.isCancelled, sessionGeneration == sGen, teamGeneration == tGen else { return false }
            let local = reachedGenesis ? AuditChainLocalVerifier.verify(teamId: teamId, entries: collected) : nil
            return applyVerificationOutcome(server: server, local: local, localFullChain: reachedGenesis)
        } catch {
            guard !Task.isCancelled, sessionGeneration == sGen, teamGeneration == tGen else { return false }
            handleGovernanceError(error)
            auditVerification = .unavailable(TeamGovernanceAPIError.friendlyMessage(for: error))
            return false
        }
    }

    private func applyVerificationOutcome(
        server: AuditChainVerification,
        local: AuditChainVerification?,
        localFullChain: Bool
    ) -> Bool {
        if !server.valid {
            auditVerification = .broken(
                seq: max(1, server.firstBrokenSeq),
                detail: server.error ?? String(localized: "服务端 SHA-256 哈希链校验失败")
            )
            return false
        }
        if let local {
            if !local.valid {
                auditVerification = .broken(
                    seq: max(1, local.firstBrokenSeq),
                    detail: local.error ?? String(localized: "本地 SHA-256 哈希链校验失败")
                )
                return false
            }
            if local.headSeq != server.headSeq || local.headHash != server.headHash {
                auditVerification = .broken(
                    seq: max(1, min(local.headSeq, server.headSeq)),
                    detail: String(localized: "服务端与本地哈希链头不一致")
                )
                return false
            }
        }
        auditVerification = .verified(
            count: server.checkedCount,
            headSeq: server.headSeq,
            headHash: server.headHash,
            localFullChain: localFullChain
        )
        return true
    }

    func selectPreferredRelayRegion(_ regionCode: String?) {
        if let code = regionCode?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty {
            guard Self.isValidRegionCode(code) else { return }
            preferredRelayRegionCode = code
            if !activeAccountScope.isEmpty {
                UserDefaults.standard.set(code, forKey: Self.relayPrefKeyPrefix + activeAccountScope)
            }
        } else {
            preferredRelayRegionCode = nil
            if !activeAccountScope.isEmpty {
                UserDefaults.standard.removeObject(forKey: Self.relayPrefKeyPrefix + activeAccountScope)
            }
        }
    }

    func refreshShareCollab(
        shareId: String,
        authBundle: MobileAuthBundle?,
        apiClient: MobileServerAPIClient
    ) async {
        guard let bundle = authBundle else { return }
        collabGeneration &+= 1
        let sGen = sessionGeneration
        let cGen = collabGeneration
        do {
            let policy = try await apiClient.fetchShareCollab(
                serverURL: bundle.serverUrl, accessToken: bundle.accessToken, shareId: shareId
            )
            guard !Task.isCancelled, sessionGeneration == sGen, collabGeneration == cGen else { return }
            revokedShareIDs.remove(shareId)
            sharePoliciesByID[shareId] = policy
        } catch TeamGovernanceAPIError.shareRevokedOrExpired {
            guard !Task.isCancelled, sessionGeneration == sGen, collabGeneration == cGen else { return }
            markShareRevoked(shareId)
        } catch {
            guard !Task.isCancelled, sessionGeneration == sGen, collabGeneration == cGen else { return }
            handleGovernanceError(error)
        }
    }

    @discardableResult
    func updateShareCollabPolicy(
        shareId: String,
        mode: ShareCollabMode,
        allowTierA: Bool,
        allowTierB: Bool,
        allowTierC: Bool = false,
        authBundle: MobileAuthBundle?,
        apiClient: MobileServerAPIClient
    ) async -> Bool {
        guard !allowTierC else {
            lastError = TeamGovernanceAPIError.tierCApprovalForbidden.localizedDescription
            return false
        }
        guard (try? MobileServerAPIClient.encodeEcosystemPathSegment(shareId)) != nil else {
            lastError = TeamGovernanceAPIError.invalidPathID.localizedDescription
            return false
        }
        let next = ShareCollabPolicy(
            shareId: shareId,
            mode: mode,
            allowApprovalTierA: mode == .collabApprove && allowTierA,
            allowApprovalTierB: mode == .collabApprove && allowTierB,
            allowApprovalTierC: false,
            updatedAtUnixMs: Int64(Date().timeIntervalSince1970 * 1000)
        )
        guard let bundle = authBundle else {
            guard !revokedShareIDs.contains(shareId) else {
                lastError = TeamGovernanceAPIError.shareRevokedOrExpired(nil).localizedDescription
                return false
            }
            sharePoliciesByID[shareId] = next
            lastError = ""
            showTransientFeedback(String(localized: "已更新共享协作策略（离线演示）。"))
            return true
        }
        let sGen = sessionGeneration
        isUpdatingShareCollab = true
        defer { if sessionGeneration == sGen { isUpdatingShareCollab = false } }
        do {
            let saved = try await apiClient.updateShareCollab(
                serverURL: bundle.serverUrl,
                accessToken: bundle.accessToken,
                shareId: shareId,
                policy: next,
                teamId: selectedTeamID
            )
            guard sessionGeneration == sGen else { return false }
            revokedShareIDs.remove(shareId)
            sharePoliciesByID[shareId] = saved
            lastError = ""
            showTransientFeedback(String(localized: "已保存共享协作策略。"))
            return true
        } catch TeamGovernanceAPIError.shareRevokedOrExpired(let detail) {
            guard sessionGeneration == sGen else { return false }
            markShareRevoked(shareId)
            lastError = TeamGovernanceAPIError.shareRevokedOrExpired(detail).localizedDescription
            return false
        } catch {
            guard sessionGeneration == sGen else { return false }
            handleGovernanceError(error)
            return false
        }
    }

    func markShareRevoked(_ shareId: String) {
        revokedShareIDs.insert(shareId)
        sharePoliciesByID.removeValue(forKey: shareId)
    }

    /// Handles `402` Team License, `404` pre-M5 fallback, `410` revoked share, and generic errors cleanly.
    func handleGovernanceError(_ error: any Error) {
        if let gov = error as? TeamGovernanceAPIError {
            switch gov {
            case .endpointNotSupported:
                isServerPreM5 = true
                lastError = ""
            case .teamLicenseRequired(let detail):
                requiresTeamLicense = true
                licenseHintMessage = detail ?? TeamGovernanceAPIError.teamLicenseRequired(nil).localizedDescription
                lastError = ""
            default:
                lastError = gov.localizedDescription
            }
        } else {
            lastError = TeamGovernanceAPIError.friendlyMessage(for: error)
        }
    }
}
