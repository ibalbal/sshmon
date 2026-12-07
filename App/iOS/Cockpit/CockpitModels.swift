import Foundation
import SSHMonCore

/// Allowed auto-approval policy presets (Master Plan N8: strictly `strict` or `balanced`, never `yolo`).
public enum CockpitAutoApprovalPreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case strict = "strict"
    case balanced = "balanced"

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .strict: return "严格 (strict)"
        case .balanced: return "平衡 (balanced)"
        }
    }

    public var summaryText: String {
        switch self {
        case .strict:
            return "仅静默放行只读与搜索；其余变更与脚本均推送审批，Tier C 高危强制解锁签名。"
        case .balanced:
            return "静默放行只读、搜索、格式化与单测并审计；依赖/配置确认，Tier C 高危强制解锁签名。"
        }
    }
}

/// High-signal pending Agent approval item rendered in `CockpitInboxView` and `CockpitApprovalDetailSheet`.
public struct CockpitApprovalItem: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var sessionID: String
    public var workspaceID: String?
    public var nodeID: String
    public var nodeName: String
    public var branch: String?
    public var agentKind: CanonicalAgentKind
    public var toolName: String
    public var commandPreviewRedacted: String
    public var targetPath: String?
    public var riskLevel: CanonicalRiskLevel
    public var policyTier: CanonicalPolicyTier
    public var nonce: String
    public var status: CanonicalApprovalStatus
    public var createdAtUnixMs: Int64
    public var expiresAtUnixMs: Int64

    public var isHighRisk: Bool {
        policyTier == .tierCEscalate || riskLevel == .high || riskLevel == .critical
    }

    public var notificationCategory: String {
        isHighRisk ? AirTTYNotificationCategory.aiApprovalHighRisk : AirTTYNotificationCategory.aiApproval
    }

    public var expiresAt: Date {
        Date(timeIntervalSince1970: TimeInterval(expiresAtUnixMs) / 1000.0)
    }

    public var createdAt: Date {
        Date(timeIntervalSince1970: TimeInterval(createdAtUnixMs) / 1000.0)
    }

    public func isExpired(at now: Date = Date()) -> Bool {
        expiresAtUnixMs > 0 && now.timeIntervalSince1970 * 1000.0 >= Double(expiresAtUnixMs)
    }

    public func remainingSeconds(at now: Date = Date()) -> Int {
        guard expiresAtUnixMs > 0 else { return 0 }
        return max(0, Int(ceil(expiresAt.timeIntervalSince(now))))
    }

    public func effectiveScope(for requested: CanonicalApprovalScope) -> CanonicalApprovalScope {
        ApprovalDecisionSigner.effectiveScope(
            requested: requested,
            policyTier: policyTier,
            riskLevel: riskLevel
        )
    }

    public var tierLabel: String {
        isHighRisk ? "Tier C · 高危" : "Tier B · 确认"
    }

    public var agentDisplayName: String {
        switch agentKind {
        case .claude: return "Claude"
        case .codex: return "Codex"
        case .gemini: return "Gemini"
        case .agy: return "Antigravity"
        case .opencode: return "OpenCode"
        case .other: return "Agent"
        case .none: return "Shell"
        }
    }

    public init(
        id: String,
        sessionID: String,
        workspaceID: String? = nil,
        nodeID: String,
        nodeName: String = "",
        branch: String? = nil,
        agentKind: CanonicalAgentKind = .claude,
        toolName: String = "shell",
        commandPreviewRedacted: String,
        targetPath: String? = nil,
        riskLevel: CanonicalRiskLevel = .medium,
        policyTier: CanonicalPolicyTier = .tierBAsk,
        nonce: String = "",
        status: CanonicalApprovalStatus = .pending,
        createdAtUnixMs: Int64 = Int64(Date().timeIntervalSince1970 * 1000),
        expiresAtUnixMs: Int64 = Int64(Date().addingTimeInterval(300).timeIntervalSince1970 * 1000)
    ) {
        self.id = id
        self.sessionID = sessionID
        self.workspaceID = workspaceID
        self.nodeID = nodeID
        self.nodeName = nodeName.isEmpty ? (nodeID.isEmpty ? "This Mac" : nodeID) : nodeName
        self.branch = branch
        self.agentKind = agentKind
        self.toolName = toolName
        self.commandPreviewRedacted = commandPreviewRedacted
        self.targetPath = targetPath
        self.riskLevel = riskLevel
        self.policyTier = policyTier
        self.nonce = nonce
        self.status = status
        self.createdAtUnixMs = createdAtUnixMs
        self.expiresAtUnixMs = expiresAtUnixMs
    }

    private enum CodingKeys: String, CodingKey {
        case id, approvalId, approval_id
        case sessionID, sessionId, session_id
        case workspaceID, workspaceId, workspace_id
        case nodeID, nodeId, node_id
        case nodeName, node_name
        case branch
        case agentKind, agent_kind
        case toolName, tool_name
        case commandPreviewRedacted, command_preview_redacted
        case targetPath, target_path
        case riskLevel, risk_level
        case policyTier, policy_tier
        case nonce, status
        case createdAtUnixMs, createdAtMs, created_at_ms, createdAt, created_at
        case expiresAtUnixMs, expiresAtMs, expires_at_ms
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func firstString(_ keys: [CodingKeys]) -> String? {
            for k in keys {
                if let val = try? c.decodeIfPresent(String.self, forKey: k), !val.isEmpty {
                    return val
                }
            }
            return nil
        }
        func firstInt64(_ keys: [CodingKeys]) -> Int64? {
            for k in keys {
                if let val = try? c.decodeIfPresent(Int64.self, forKey: k) { return val }
            }
            return nil
        }

        let resolvedNodeID = firstString([.nodeID, .nodeId, .node_id]) ?? ""
        self.id = firstString([.id, .approvalId, .approval_id]) ?? UUID().uuidString
        self.sessionID = firstString([.sessionID, .sessionId, .session_id]) ?? ""
        self.workspaceID = firstString([.workspaceID, .workspaceId, .workspace_id])
        self.nodeID = resolvedNodeID
        self.nodeName = firstString([.nodeName, .node_name]) ?? (resolvedNodeID.isEmpty ? "This Mac" : resolvedNodeID)
        self.branch = firstString([.branch])
        self.agentKind = firstString([.agentKind, .agent_kind])
            .map { $0.lowercased() }
            .flatMap(CanonicalAgentKind.init(rawValue:)) ?? .other
        self.toolName = firstString([.toolName, .tool_name]) ?? "shell"
        self.commandPreviewRedacted = firstString([.commandPreviewRedacted, .command_preview_redacted]) ?? "[需在 App 内查看]"
        self.targetPath = firstString([.targetPath, .target_path])
        self.riskLevel = firstString([.riskLevel, .risk_level])
            .map { $0.lowercased() }
            .flatMap(CanonicalRiskLevel.init(rawValue:)) ?? .medium
        self.policyTier = firstString([.policyTier, .policy_tier])
            .map { $0.lowercased() }
            .flatMap(CanonicalPolicyTier.init(rawValue:)) ?? .tierBAsk
        self.nonce = firstString([.nonce]) ?? ""
        self.status = firstString([.status])
            .map { $0.lowercased() }
            .flatMap(CanonicalApprovalStatus.init(rawValue:)) ?? .pending
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let parsedCreatedAtMs: Int64? = firstString([.createdAt, .created_at])
            .flatMap(MeshJSON.parseRFC3339)
            .map { Int64($0.timeIntervalSince1970 * 1000.0) }
        self.createdAtUnixMs = firstInt64([.createdAtUnixMs, .createdAtMs, .created_at_ms]) ?? parsedCreatedAtMs ?? nowMs
        self.expiresAtUnixMs = firstInt64([.expiresAtUnixMs, .expiresAtMs, .expires_at_ms]) ?? (nowMs + 300_000)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(sessionID, forKey: .sessionId)
        try c.encodeIfPresent(workspaceID, forKey: .workspaceId)
        try c.encode(nodeID, forKey: .nodeId)
        try c.encode(nodeName, forKey: .nodeName)
        try c.encodeIfPresent(branch, forKey: .branch)
        try c.encode(agentKind.rawValue, forKey: .agentKind)
        try c.encode(toolName, forKey: .toolName)
        try c.encode(commandPreviewRedacted, forKey: .commandPreviewRedacted)
        try c.encodeIfPresent(targetPath, forKey: .targetPath)
        try c.encode(riskLevel.rawValue, forKey: .riskLevel)
        try c.encode(policyTier.rawValue, forKey: .policyTier)
        try c.encode(nonce, forKey: .nonce)
        try c.encode(status.rawValue, forKey: .status)
        try c.encode(createdAtUnixMs, forKey: .createdAtUnixMs)
        try c.encode(expiresAtUnixMs, forKey: .expiresAtUnixMs)
    }
}
