import Foundation
import Observation
import SSHMonCore
import SSHMonSSHMac

/// Category filter chips inside the read-only Structured Transcript companion tab (D4).
enum TranscriptFilterCategory: String, CaseIterable, Identifiable, Equatable, Sendable {
    case all, thought, tool, approval, error
    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "全部"
        case .thought: return "思考"
        case .tool: return "工具"
        case .approval: return "审批"
        case .error: return "错误"
        }
    }

    func matches(_ kind: StructuredTranscriptKind) -> Bool {
        switch self {
        case .all: return true
        case .thought: return kind == .thoughtSummary
        case .tool: return kind == .toolCall || kind == .toolResult
        case .approval: return kind == .approval
        case .error: return kind == .error
        }
    }
}

/// Top-level sections inside the Team Governance & Audit sheet.
enum TeamGovernanceSection: String, CaseIterable, Identifiable, Equatable, Sendable {
    case members, audit, relays, collab
    var id: String { rawValue }

    var title: String {
        switch self {
        case .members: return "团队与 RBAC"
        case .audit: return "审计哈希链"
        case .relays: return "中继与连接器"
        case .collab: return "协作共享"
        }
    }

    var symbolName: String {
        switch self {
        case .members: return "person.2.badge.key"
        case .audit: return "checkmark.shield"
        case .relays: return "globe.badge.chevron.backward"
        case .collab: return "person.wave.2"
        }
    }
}

/// Combined verdict from independent local SHA-256 verification and server `/audit/verify`.
enum DualAuditChainStatus: Equatable, Sendable {
    case unverified
    case verified(count: Int, headHash: String)
    case localOnlyVerified(count: Int, headHash: String)
    case serverOnlyVerified(count: Int, headHash: String)
    case broken(seq: Int64, detail: String)
}

@MainActor
final class EcosystemWorkbenchStore {
    let backend: any EcosystemBackendProviding
    let nowMs: () -> Int64

    init(
        backend: any EcosystemBackendProviding,
        nowMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }
    ) {
        self.backend = backend
        self.nowMs = nowMs
    }

    func makePanel() -> EcosystemPanelState {
        EcosystemPanelState(data: self)
    }
}

/// Pure `@MainActor @Observable` store coordinating M5 macOS optional read-only Structured Timeline,
/// Hardened Sandbox dry-run planner, and Team Governance / Audit Chain / Relays / Share Collab UI.
@MainActor
@Observable
final class EcosystemPanelState {
    let data: EcosystemWorkbenchStore

    @ObservationIgnored var transcriptGen: UInt64 = 0
    @ObservationIgnored var sandboxGen: UInt64 = 0
    @ObservationIgnored var teamGen: UInt64 = 0
    @ObservationIgnored var auditGen: UInt64 = 0
    @ObservationIgnored var verifyGen: UInt64 = 0
    @ObservationIgnored var memberMutGen: UInt64 = 0
    @ObservationIgnored var collabGen: UInt64 = 0
    @ObservationIgnored var collabSaveGen: UInt64 = 0
    @ObservationIgnored private(set) var currentAccountKey: String = ""

    // Sheet presentation
    var activeGovernanceSection: TeamGovernanceSection = .members

    // Read-Only Structured Transcript (D4)
    var transportsResponse = AgentTransportsResponse()
    var activeSessionId = ""
    var transcriptTransport = AgentTransportKind.ptyHook.rawValue
    var transcriptEntries: [StructuredTranscriptEntry] = []
    var transcriptNextSeq: Int64 = 0
    var transcriptTruncated = false
    var transcriptFilter: TranscriptFilterCategory = .all
    var isLoadingTranscript = false
    var transcriptError: String?

    // Hardened Sandbox Planner
    var sandboxBackends: [SandboxBackendStatus] = []
    var sandboxInstances: [SandboxInstanceInfo] = []
    var selectedBackend: SandboxBackendKind = .docker
    var workspacePathInput = ""
    var imageInput = ""
    var cpusInput = 2
    var memoryMiBInput = 2_048
    var pidsLimitInput = 256
    var readOnlyRootInput = true
    var networkModeInput = "none"
    var isRemoteLinuxPath = false
    var lastSandboxPlan: SandboxPlanReport?
    var sandboxValidationError: String?
    var sandboxError: String?
    var isLoadingSandbox = false
    var isPlanningSandbox = false
    var hasLoadedSandbox = false

    // Team Governance, Audit Chain, Relays & Collab Share
    var teams: [TeamSummary] = []
    var selectedTeamId: String?
    var members: [TeamMemberRecord] = []
    var auditEntries: [TeamAuditEntry] = []
    var auditActionFilter = ""
    var auditActorFilter = ""
    var auditNextBeforeSeq: Int64 = 0
    var localAuditVerification: AuditChainVerification?
    var serverAuditVerification: AuditChainVerification?
    var relays: [RelayRegionInfo] = []
    var connectors: [ConnectorStatus] = []
    var availableShareIds: [String] = []
    var selectedShareId = ""
    var collabPolicy: ShareCollabPolicy?
    var inviteUsernameInput = ""
    var inviteRoleInput: TeamRole = .viewer
    var teamLicenseRequired = false
    var isLoadingTeam = false
    var isLoadingAudit = false
    var isMutatingMember = false
    var isVerifyingAudit = false
    var isSavingCollab = false
    var hasLoadedGovernance = false
    var governanceError: String?
    var governanceNotice: String?

    var isDemo: Bool { data.backend.isDemo }
    var isMASBuild: Bool { data.backend.isMASBuild }

    init(data: EcosystemWorkbenchStore) {
        self.data = data
        if data.backend.isDemo { seedDemoState(now: data.nowMs()) }
    }

    private func seedDemoState(now: Int64) {
        transportsResponse = EcosystemDemoFixtures.makeTransports()
        let transcript = EcosystemDemoFixtures.makeTranscriptResponse(sessionId: "session-demo-m5", nowMs: now)
        activeSessionId = transcript.sessionId
        transcriptTransport = transcript.transport
        transcriptEntries = transcript.entries.map { $0.sanitized() }
        transcriptNextSeq = transcript.nextSeq
        transcriptTruncated = transcript.truncated

        sandboxBackends = EcosystemDemoFixtures.makeSandboxBackends()
        sandboxInstances = EcosystemDemoFixtures.makeSandboxInstances(nowMs: now)
        workspacePathInput = EcosystemDemoFixtures.defaultDemoWorkspacePath
        selectedBackend = .devcontainer
        lastSandboxPlan = EcosystemDemoFixtures.makeBlockedGuardrailSample()
        hasLoadedSandbox = true

        teams = EcosystemDemoFixtures.makeTeams(nowMs: now)
        selectedTeamId = teams.first?.id
        if let tid = selectedTeamId {
            members = EcosystemDemoFixtures.makeMembers(teamId: tid, nowMs: now)
            let rawAudit = EcosystemDemoFixtures.makeAuditEntries(teamId: tid, nowMs: now)
            auditEntries = rawAudit.sorted { $0.seq > $1.seq }
            let verified = AuditChainLocalVerifier.verify(teamId: tid, entries: rawAudit)
            localAuditVerification = verified
            serverAuditVerification = verified
            connectors = EcosystemDemoFixtures.makeConnectors(teamId: tid, nowMs: now)
        }
        relays = RelayRegionInfo.sortRecommended(EcosystemDemoFixtures.makeRelays(nowMs: now))
        availableShareIds = EcosystemDemoFixtures.defaultDemoShareIDs
        selectedShareId = EcosystemDemoFixtures.defaultDemoShareIDs.first ?? ""
        collabPolicy = EcosystemDemoFixtures.makeShareCollabPolicies(nowMs: now)[selectedShareId]
        hasLoadedGovernance = true
    }

    // MARK: - Structured Transcript

    var activeTransportKind: AgentTransportKind {
        AgentTransportKind(rawValue: transcriptTransport) ?? .unknown
    }

    var filteredTranscriptEntries: [StructuredTranscriptEntry] {
        transcriptEntries.filter { transcriptFilter.matches($0.kind) }
    }

    func transcriptCount(for category: TranscriptFilterCategory) -> Int {
        category == .all ? transcriptEntries.count : transcriptEntries.reduce(0) { $0 + (category.matches($1.kind) ? 1 : 0) }
    }

    func sanitizedCopyText(for entry: StructuredTranscriptEntry) -> String {
        let clean = entry.sanitized()
        let toolPart = clean.toolName.map { " (\($0))" } ?? ""
        let header = "#\(clean.seq) [\(clean.kind.rawValue)] \(clean.title)\(toolPart)"
        if clean.bodyRedacted.isEmpty {
            return StructuredTranscriptSanitizer.sanitize(header, preserveNewlines: false)
        }
        return "\(header)\n\(StructuredTranscriptSanitizer.sanitize(clean.bodyRedacted, preserveNewlines: true))"
    }

    func sanitizedCopyBlocksForVisible() -> [String] {
        filteredTranscriptEntries.map { sanitizedCopyText(for: $0) }
    }

    func sanitizedCopyTextForVisible() -> String {
        sanitizedCopyBlocksForVisible().joined(separator: "\n\n")
    }

    func refreshTranscript(sessionId: String, limit: Int = EcosystemControlPath.defaultTranscriptLimit) async {
        transcriptGen &+= 1
        let gen = transcriptGen
        if activeSessionId != sessionId {
            transcriptEntries = []
            transcriptTruncated = false
            transcriptNextSeq = 0
        }
        activeSessionId = sessionId
        transcriptError = nil
        isLoadingTranscript = true
        defer { if gen == transcriptGen { isLoadingTranscript = false } }
        do {
            let transports = try await data.backend.listAgentTransports()
            guard gen == transcriptGen, !Task.isCancelled else { return }
            transportsResponse = transports
            let cleanSession = sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleanSession.isEmpty else {
                transcriptEntries = []
                transcriptTruncated = false
                transcriptNextSeq = 0
                transcriptTransport = transports.defaultMode
                return
            }
            let response = try await data.backend.fetchSessionTranscript(cleanSession, 0, limit)
            guard gen == transcriptGen, !Task.isCancelled else { return }
            transcriptTransport = response.transport.isEmpty ? transports.defaultMode : response.transport
            transcriptNextSeq = response.nextSeq
            transcriptTruncated = response.truncated
            transcriptEntries = response.entries.map { $0.sanitized() }
        } catch {
            guard gen == transcriptGen, !Task.isCancelled else { return }
            transcriptError = error.localizedDescription
        }
    }

    // MARK: - Hardened Sandbox Planner

    func openSandboxPlanner(defaultWorkspacePath: String, isRemoteNode: Bool) {
        if workspacePathInput.isEmpty && !defaultWorkspacePath.isEmpty { workspacePathInput = defaultWorkspacePath }
        if !isDemo { isRemoteLinuxPath = isRemoteNode }
        sandboxValidationError = nil
        sandboxError = nil
    }

    func buildSandboxPlanRequest() -> SandboxPlanRequest {
        SandboxPlanRequest(
            backend: selectedBackend,
            workspacePath: workspacePathInput,
            image: imageInput.trimmingCharacters(in: .whitespacesAndNewlines),
            cpus: cpusInput,
            memoryMiB: memoryMiBInput,
            pidsLimit: pidsLimitInput,
            readOnlyRoot: readOnlyRootInput,
            networkMode: networkModeInput
        )
    }

    func validateSandboxDraft() -> Result<SandboxPlanRequest, SandboxValidationError> {
        do {
            return .success(try buildSandboxPlanRequest().validated(resolveSymlinks: !isRemoteLinuxPath))
        } catch let err as SandboxValidationError {
            return .failure(err)
        } catch {
            return .failure(.dangerousWorkspacePath(workspacePathInput))
        }
    }

    func refreshSandbox() async {
        sandboxGen &+= 1
        let gen = sandboxGen
        isLoadingSandbox = true
        sandboxError = nil
        defer {
            if gen == sandboxGen {
                isLoadingSandbox = false
                if !Task.isCancelled { hasLoadedSandbox = true }
            }
        }
        do {
            let probed = try await data.backend.listSandboxBackends()
            guard gen == sandboxGen, !Task.isCancelled else { return }
            let instances = try await data.backend.listSandboxInstances()
            guard gen == sandboxGen, !Task.isCancelled else { return }
            sandboxBackends = probed
            sandboxInstances = instances
        } catch {
            guard gen == sandboxGen, !Task.isCancelled else { return }
            sandboxError = error.localizedDescription
        }
    }

    @discardableResult
    func runSandboxPlan() async -> Bool {
        guard !isPlanningSandbox else { return false }
        sandboxError = nil
        if isMASBuild && !isDemo {
            sandboxError = EcosystemBackend.masSandboxNotice
            return false
        }
        let validatedRequest: SandboxPlanRequest
        switch validateSandboxDraft() {
        case let .success(req):
            sandboxValidationError = nil
            validatedRequest = req
        case let .failure(validationErr):
            sandboxValidationError = validationErr.localizedDescription
            return false
        }
        isPlanningSandbox = true
        let resolveSymlinks = !isRemoteLinuxPath
        defer { isPlanningSandbox = false }
        do {
            let report = try await data.backend.planSandbox(validatedRequest, resolveSymlinks)
            guard !Task.isCancelled else { return false }
            lastSandboxPlan = report
            return true
        } catch {
            guard !Task.isCancelled else { return false }
            sandboxError = error.localizedDescription
            return false
        }
    }

    func loadBlockedGuardrailDemoSample() {
        guard isDemo else { return }
        selectedBackend = .devcontainer
        let path = workspacePathInput.isEmpty ? EcosystemDemoFixtures.defaultDemoWorkspacePath : workspacePathInput
        lastSandboxPlan = EcosystemDemoFixtures.makeBlockedGuardrailSample(workspacePath: path)
        sandboxValidationError = nil
        sandboxError = nil
    }

    // MARK: - Account Switch Hygiene

    func syncAccountContext(accountKey: String, shareIds: [String]) {
        guard !isDemo else { return }
        if currentAccountKey != accountKey {
            resetForAccountSwitch(accountKey: accountKey)
        }
        let previousShareId = selectedShareId
        let wasInCatalog = availableShareIds.contains(previousShareId)
        availableShareIds = shareIds
        if selectedShareId.isEmpty || (wasInCatalog && !shareIds.contains(selectedShareId)) {
            selectedShareId = shareIds.first ?? ""
        } else if !shareIds.isEmpty && !shareIds.contains(selectedShareId), collabPolicy?.shareId != selectedShareId {
            selectedShareId = shareIds.first ?? ""
        }
        if selectedShareId != previousShareId {
            collabGen &+= 1
            collabSaveGen &+= 1
            isSavingCollab = false
            if collabPolicy?.shareId != selectedShareId {
                collabPolicy = nil
            }
        }
    }

    func resetForAccountSwitch(accountKey: String) {
        currentAccountKey = accountKey
        teamGen &+= 1
        auditGen &+= 1
        verifyGen &+= 1
        memberMutGen &+= 1
        collabGen &+= 1
        collabSaveGen &+= 1
        teams = []
        selectedTeamId = nil
        clearTeamScopedState()
        relays = []
        availableShareIds = []
        selectedShareId = ""
        collabPolicy = nil
        inviteUsernameInput = ""
        auditActionFilter = ""
        auditActorFilter = ""
        governanceError = nil
        governanceNotice = nil
        hasLoadedGovernance = false
        isLoadingTeam = false
        isLoadingAudit = false
        isMutatingMember = false
        isVerifyingAudit = false
        isSavingCollab = false
    }
}
