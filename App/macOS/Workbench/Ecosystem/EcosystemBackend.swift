import Foundation
import SSHMonCore
import SSHMonSSHMac

private struct AddTeamMemberPayload: Encodable { let username: String; let role: String }
private struct PatchTeamMemberPayload: Encodable { let role: String }
private struct TeamMemberEnvelope: Decodable { let member: TeamMemberRecord }
private struct PutShareCollabPayload: Encodable {
    let mode: String
    let allowApprovalTierA: Bool
    let allowApprovalTierB: Bool
    let allowApprovalTierC: Bool
    let teamId: String?
}

/// Protocol defining M5 macOS ecosystem daemon IPC and team governance operations.
protocol EcosystemBackendProviding: Sendable {
    var isDemo: Bool { get }
    var isMASBuild: Bool { get }
    var listAgentTransports: @Sendable () async throws -> AgentTransportsResponse { get }
    var fetchSessionTranscript: @Sendable (_ sessionId: String, _ sinceSeq: Int64, _ limit: Int) async throws -> StructuredTranscriptResponse { get }
    var listSandboxBackends: @Sendable () async throws -> [SandboxBackendStatus] { get }
    var planSandbox: @Sendable (_ request: SandboxPlanRequest, _ resolveSymlinks: Bool) async throws -> SandboxPlanReport { get }
    var listSandboxInstances: @Sendable () async throws -> [SandboxInstanceInfo] { get }
    var listTeams: @Sendable () async throws -> [TeamSummary] { get }
    var listTeamMembers: @Sendable (_ teamId: String) async throws -> [TeamMemberRecord] { get }
    var addTeamMember: @Sendable (_ teamId: String, _ username: String, _ role: TeamRole) async throws -> TeamMemberRecord { get }
    var updateTeamMemberRole: @Sendable (_ teamId: String, _ memberId: String, _ role: TeamRole) async throws -> TeamMemberRecord { get }
    var removeTeamMember: @Sendable (_ teamId: String, _ memberId: String) async throws -> Void { get }
    var listTeamAudit: @Sendable (_ teamId: String, _ action: String?, _ actor: String?, _ beforeSeq: Int64, _ limit: Int) async throws -> TeamAuditResponse { get }
    var verifyTeamAudit: @Sendable (_ teamId: String) async throws -> AuditChainVerification { get }
    var listRecommendedRelays: @Sendable () async throws -> [RelayRegionInfo] { get }
    var listTeamConnectors: @Sendable (_ teamId: String) async throws -> [ConnectorStatus] { get }
    var getShareCollab: @Sendable (_ shareId: String) async throws -> ShareCollabPolicy { get }
    var putShareCollab: @Sendable (_ policy: ShareCollabPolicy, _ teamId: String?) async throws -> ShareCollabPolicy { get }
}

/// Injectable adapter backing `EcosystemWorkbenchStore` across Direct, MAS sandbox, and demo tracks.
struct EcosystemBackend: EcosystemBackendProviding, Sendable {
    var isDemo: Bool
    var isMASBuild: Bool
    var listAgentTransports: @Sendable () async throws -> AgentTransportsResponse
    var fetchSessionTranscript: @Sendable (_ sessionId: String, _ sinceSeq: Int64, _ limit: Int) async throws -> StructuredTranscriptResponse
    var listSandboxBackends: @Sendable () async throws -> [SandboxBackendStatus]
    var planSandbox: @Sendable (_ request: SandboxPlanRequest, _ resolveSymlinks: Bool) async throws -> SandboxPlanReport
    var listSandboxInstances: @Sendable () async throws -> [SandboxInstanceInfo]
    var listTeams: @Sendable () async throws -> [TeamSummary]
    var listTeamMembers: @Sendable (_ teamId: String) async throws -> [TeamMemberRecord]
    var addTeamMember: @Sendable (_ teamId: String, _ username: String, _ role: TeamRole) async throws -> TeamMemberRecord
    var updateTeamMemberRole: @Sendable (_ teamId: String, _ memberId: String, _ role: TeamRole) async throws -> TeamMemberRecord
    var removeTeamMember: @Sendable (_ teamId: String, _ memberId: String) async throws -> Void
    var listTeamAudit: @Sendable (_ teamId: String, _ action: String?, _ actor: String?, _ beforeSeq: Int64, _ limit: Int) async throws -> TeamAuditResponse
    var verifyTeamAudit: @Sendable (_ teamId: String) async throws -> AuditChainVerification
    var listRecommendedRelays: @Sendable () async throws -> [RelayRegionInfo]
    var listTeamConnectors: @Sendable (_ teamId: String) async throws -> [ConnectorStatus]
    var getShareCollab: @Sendable (_ shareId: String) async throws -> ShareCollabPolicy
    var putShareCollab: @Sendable (_ policy: ShareCollabPolicy, _ teamId: String?) async throws -> ShareCollabPolicy

    static var defaultIsMASBuild: Bool {
        #if SSHMON_MAS
        return true
        #else
        return false
        #endif
    }

    static let masSandboxNotice = "Mac App Store 沙盒版禁止启动外部守护进程与本地容器/虚拟机沙盒计划；请使用 Direct 版本体验完整沙盒隔离与结构化传输。"

    static func live(client: MeshIPCClient, governanceClient: EcosystemGovernanceHTTPClient) -> EcosystemBackend {
        makeHTTPBacked(
            isMASBuild: defaultIsMASBuild,
            governance: governanceClient,
            listAgentTransports: { try await client.listAgentTransports() },
            fetchSessionTranscript: { try await client.fetchSessionTranscript(sessionId: $0, sinceSeq: $1, limit: $2) },
            listSandboxBackends: { try await client.listSandboxBackends().backends },
            planSandbox: { try await client.planSandbox($0, resolveSymlinks: $1) },
            listSandboxInstances: { try await client.listSandboxInstances().instances }
        )
    }

    static func unavailable(governanceClient: EcosystemGovernanceHTTPClient? = nil) -> EcosystemBackend {
        let http = governanceClient ?? EcosystemGovernanceHTTPClient(sessionProvider: { nil })
        return makeHTTPBacked(
            isMASBuild: defaultIsMASBuild,
            governance: http,
            listAgentTransports: { AgentTransportsResponse() },
            fetchSessionTranscript: { sid, _, _ in StructuredTranscriptResponse(sessionId: sid) },
            listSandboxBackends: { [] },
            planSandbox: { _, _ in throw EcosystemError.daemonUnavailable },
            listSandboxInstances: { [] }
        )
    }

    static func masSandbox(governanceClient: EcosystemGovernanceHTTPClient? = nil) -> EcosystemBackend {
        let http = governanceClient ?? EcosystemGovernanceHTTPClient(sessionProvider: { nil })
        let masReason = masSandboxNotice
        let unavailableBackends: [SandboxBackendStatus] = [
            SandboxBackendStatus(kind: .docker, displayName: "Docker", available: false, reason: "MAS App Sandbox 已禁用本地 Docker CLI 探测与子进程调用。"),
            SandboxBackendStatus(kind: .devcontainer, displayName: "Devcontainer", available: false, reason: "MAS App Sandbox 已禁用本地 devcontainer 容器编排。"),
            SandboxBackendStatus(kind: .appleVZ, displayName: "Apple VZ", available: false, reason: "MAS App Sandbox 暂不开放本地 Virtualization 沙盒计划。"),
        ]
        return makeHTTPBacked(
            isMASBuild: true,
            governance: http,
            listAgentTransports: {
                AgentTransportsResponse(
                    protocolVersion: CanonicalAgentProtocolVersion.current,
                    defaultMode: AgentTransportKind.ptyHook.rawValue,
                    transports: [
                        AgentTransportCapability(
                            adapterId: "pty_hook",
                            transport: AgentTransportKind.ptyHook.rawValue,
                            available: false,
                            readOnlyTimelineSupported: false,
                            blockingApprovalSupported: false,
                            notes: masReason
                        ),
                    ]
                )
            },
            fetchSessionTranscript: { sid, _, _ in
                StructuredTranscriptResponse(sessionId: sid, transport: AgentTransportKind.ptyHook.rawValue)
            },
            listSandboxBackends: { unavailableBackends },
            planSandbox: { _, _ in throw EcosystemError.masSandboxRestricted(masReason) },
            listSandboxInstances: { [] }
        )
    }

    static func demo(
        nowProvider: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) -> EcosystemBackend {
        EcosystemBackend(
            isDemo: true,
            isMASBuild: defaultIsMASBuild,
            listAgentTransports: { EcosystemDemoFixtures.makeTransports() },
            fetchSessionTranscript: { sid, _, _ in
                EcosystemDemoFixtures.makeTranscriptResponse(sessionId: sid, nowMs: nowProvider())
            },
            listSandboxBackends: { EcosystemDemoFixtures.makeSandboxBackends() },
            planSandbox: { req, resolveSymlinks in
                let validated = try req.validated(resolveSymlinks: resolveSymlinks)
                return EcosystemDemoFixtures.makeSandboxPlan(for: validated)
            },
            listSandboxInstances: { EcosystemDemoFixtures.makeSandboxInstances(nowMs: nowProvider()) },
            listTeams: { EcosystemDemoFixtures.makeTeams(nowMs: nowProvider()) },
            listTeamMembers: { EcosystemDemoFixtures.makeMembers(teamId: $0, nowMs: nowProvider()) },
            addTeamMember: { tid, username, role in
                TeamMemberRecord(
                    id: "mem-demo-\(abs(username.hashValue) % 10_000)", teamId: tid,
                    userId: "usr-\(username)", username: username, role: role,
                    addedByUserId: "usr-lin", createdAtUnixMs: nowProvider()
                )
            },
            updateTeamMemberRole: { tid, mid, role in
                let base = EcosystemDemoFixtures.makeMembers(teamId: tid, nowMs: nowProvider()).first { $0.id == mid }
                return TeamMemberRecord(
                    id: mid, teamId: tid, userId: base?.userId ?? mid, username: base?.username ?? "member",
                    role: role, addedByUserId: base?.addedByUserId ?? "usr-lin",
                    createdAtUnixMs: base?.createdAtUnixMs ?? nowProvider()
                )
            },
            removeTeamMember: { _, _ in },
            listTeamAudit: { tid, action, actor, beforeSeq, limit in
                let all = EcosystemDemoFixtures.makeAuditEntries(teamId: tid, nowMs: nowProvider())
                let filtered = all.filter { entry in
                    (action?.isEmpty ?? true || entry.action == action)
                        && (actor?.isEmpty ?? true || entry.actorUsername == actor || entry.actorUserId == actor)
                        && (beforeSeq <= 0 || entry.seq < beforeSeq)
                }.sorted { $0.seq > $1.seq }
                let bounded = min(max(1, limit), EcosystemGovernancePath.maxAuditLimit)
                let page = Array(filtered.prefix(bounded))
                let next = filtered.count > bounded ? (page.last?.seq ?? 0) : 0
                return TeamAuditResponse(entries: page, nextBeforeSeq: next)
            },
            verifyTeamAudit: { tid in
                AuditChainLocalVerifier.verify(
                    teamId: tid,
                    entries: EcosystemDemoFixtures.makeAuditEntries(teamId: tid, nowMs: nowProvider())
                )
            },
            listRecommendedRelays: {
                RelayRegionInfo.sortRecommended(EcosystemDemoFixtures.makeRelays(nowMs: nowProvider()))
            },
            listTeamConnectors: { EcosystemDemoFixtures.makeConnectors(teamId: $0, nowMs: nowProvider()) },
            getShareCollab: { sid in
                EcosystemDemoFixtures.makeShareCollabPolicies(nowMs: nowProvider())[sid]
                    ?? ShareCollabPolicy(shareId: sid, mode: .readonlySpectate, updatedAtUnixMs: nowProvider())
            },
            putShareCollab: { policy, _ in
                var validated = try policy.validated()
                validated.updatedAtUnixMs = nowProvider()
                return validated
            }
        )
    }

    private static func makeHTTPBacked(
        isMASBuild: Bool,
        governance: EcosystemGovernanceHTTPClient,
        listAgentTransports: @escaping @Sendable () async throws -> AgentTransportsResponse,
        fetchSessionTranscript: @escaping @Sendable (_ sessionId: String, _ sinceSeq: Int64, _ limit: Int) async throws -> StructuredTranscriptResponse,
        listSandboxBackends: @escaping @Sendable () async throws -> [SandboxBackendStatus],
        planSandbox: @escaping @Sendable (_ request: SandboxPlanRequest, _ resolveSymlinks: Bool) async throws -> SandboxPlanReport,
        listSandboxInstances: @escaping @Sendable () async throws -> [SandboxInstanceInfo]
    ) -> EcosystemBackend {
        EcosystemBackend(
            isDemo: false,
            isMASBuild: isMASBuild,
            listAgentTransports: listAgentTransports,
            fetchSessionTranscript: fetchSessionTranscript,
            listSandboxBackends: listSandboxBackends,
            planSandbox: planSandbox,
            listSandboxInstances: listSandboxInstances,
            listTeams: {
                let res: TeamsResponse = try await governance.send(method: "GET", urlBuilder: EcosystemGovernancePath.teams)
                return res.teams
            },
            listTeamMembers: { tid in
                let res: TeamMembersResponse = try await governance.send(method: "GET") {
                    try EcosystemGovernancePath.teamMembers(baseURL: $0, teamId: tid)
                }
                return res.members
            },
            addTeamMember: { tid, username, role in
                let res: TeamMemberEnvelope = try await governance.send(method: "POST", urlBuilder: {
                    try EcosystemGovernancePath.teamMembers(baseURL: $0, teamId: tid)
                }, body: AddTeamMemberPayload(username: username, role: role.rawValue))
                return res.member
            },
            updateTeamMemberRole: { tid, mid, role in
                let res: TeamMemberEnvelope = try await governance.send(method: "PATCH", urlBuilder: {
                    try EcosystemGovernancePath.teamMember(baseURL: $0, teamId: tid, memberId: mid)
                }, body: PatchTeamMemberPayload(role: role.rawValue))
                return res.member
            },
            removeTeamMember: { tid, mid in
                try await governance.sendNoContent(method: "DELETE") {
                    try EcosystemGovernancePath.teamMember(baseURL: $0, teamId: tid, memberId: mid)
                }
            },
            listTeamAudit: { tid, action, actor, beforeSeq, limit in
                try await governance.send(method: "GET") {
                    try EcosystemGovernancePath.teamAudit(
                        baseURL: $0, teamId: tid, action: action, actor: actor, beforeSeq: beforeSeq, limit: limit
                    )
                }
            },
            verifyTeamAudit: { tid in
                try await governance.send(method: "GET") {
                    try EcosystemGovernancePath.teamAuditVerify(baseURL: $0, teamId: tid)
                }
            },
            listRecommendedRelays: {
                let res: RelayRegionsResponse = try await governance.send(method: "GET", urlBuilder: EcosystemGovernancePath.recommendedRelays)
                return RelayRegionInfo.sortRecommended(res.relays)
            },
            listTeamConnectors: { tid in
                let res: TeamConnectorsResponse = try await governance.send(method: "GET") {
                    try EcosystemGovernancePath.teamConnectors(baseURL: $0, teamId: tid)
                }
                return res.connectors
            },
            getShareCollab: { sid in
                try await governance.send(method: "GET") {
                    try EcosystemGovernancePath.shareCollab(baseURL: $0, shareId: sid)
                }
            },
            putShareCollab: { policy, teamId in
                let validated = try policy.validated()
                let payload = PutShareCollabPayload(
                    mode: validated.mode.rawValue,
                    allowApprovalTierA: validated.effectiveAllowsTierA,
                    allowApprovalTierB: validated.effectiveAllowsTierB,
                    allowApprovalTierC: false, // Hard invariant N8
                    teamId: teamId
                )
                return try await governance.send(method: "PUT", urlBuilder: {
                    try EcosystemGovernancePath.shareCollab(baseURL: $0, shareId: validated.shareId)
                }, body: payload)
            }
        )
    }
}
