import Foundation
import SSHMonCore

/// Unified `AirTTY Autopilot` acceptance summary card (Master Plan N8, Section 6.2).
public struct CockpitAutopilotSummary: Identifiable, Codable, Equatable, Hashable, Sendable {
    public enum RunStatus: String, Codable, Sendable {
        case running
        case readyForAcceptance = "ready"
        case needsAttention = "needs_attention"
        case delivered
    }

    public var id: String
    public var goal: String
    public var status: RunStatus
    public var nodeID: String
    public var nodeName: String
    public var sessionID: String?
    public var branch: String
    public var subtasksPassed: Int
    public var subtasksTotal: Int
    public var selfHealCount: Int
    public var autoApprovedCount: Int
    public var testsPassed: Int
    public var testsTotal: Int
    public var additions: Int
    public var deletions: Int
    public var filesChanged: [String]
    public var diffSummaryRedacted: String
    public var keyDecisions: [String]
    public var updatedAt: Date
    /// Optional raw unified `git diff` text rendered natively by `MobileDiffReviewView` when present.
    public var diffPatch: String?
    /// Optional context-window / quota snapshot sourced strictly from official CLI / hook fields.
    public var quota: AgentQuotaSnapshot?

    public var diffStatText: String { "+\(additions)/-\(deletions)" }
    public var allTestsPassed: Bool { testsTotal > 0 && testsPassed >= testsTotal }
    public var isActionable: Bool { status == .readyForAcceptance || status == .needsAttention }

    public init(
        id: String,
        goal: String,
        status: RunStatus = .readyForAcceptance,
        nodeID: String = "",
        nodeName: String = "This Mac",
        sessionID: String? = nil,
        branch: String = "main",
        subtasksPassed: Int,
        subtasksTotal: Int,
        selfHealCount: Int = 0,
        autoApprovedCount: Int = 0,
        testsPassed: Int = 0,
        testsTotal: Int = 0,
        additions: Int = 0,
        deletions: Int = 0,
        filesChanged: [String] = [],
        diffSummaryRedacted: String = "",
        keyDecisions: [String] = [],
        updatedAt: Date = Date(),
        diffPatch: String? = nil,
        quota: AgentQuotaSnapshot? = nil
    ) {
        self.id = id
        self.goal = goal
        self.status = status
        self.nodeID = nodeID
        self.nodeName = nodeName
        self.sessionID = sessionID
        self.branch = branch
        self.subtasksPassed = subtasksPassed
        self.subtasksTotal = max(1, subtasksTotal)
        self.selfHealCount = max(0, selfHealCount)
        self.autoApprovedCount = max(0, autoApprovedCount)
        self.testsPassed = max(0, testsPassed)
        self.testsTotal = max(0, testsTotal)
        self.additions = max(0, additions)
        self.deletions = max(0, deletions)
        self.filesChanged = filesChanged
        self.diffSummaryRedacted = diffSummaryRedacted
        self.keyDecisions = keyDecisions
        self.updatedAt = updatedAt
        self.diffPatch = diffPatch
        self.quota = quota
    }
}

/// Decoded route produced by actionable APNs responses or `airtty://` deep links.
public struct CockpitNotificationRoute: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case openApprovalDetail
        case quickApproveOnce
        case quickDeny
        case quickReply(String)
        case openAutopilotSummary
        case openTerminal
        case openDecisionGate
        case openAIOpsTriage
    }

    public var kind: Kind
    public var category: String
    public var approvalID: String?
    public var gateID: String?
    public var incidentID: String?
    public var runID: String?
    public var sessionID: String?
    public var nodeID: String?
    public var nonce: String?
    public var riskLevel: CanonicalRiskLevel?
    public var policyTier: CanonicalPolicyTier?
    public var toolName: String?
    public var commandPreviewRedacted: String?
    public var expiresAtUnixMs: Int64?

    public var isHighRisk: Bool {
        category == AirTTYNotificationCategory.aiApprovalHighRisk
            || policyTier == .tierCEscalate
            || riskLevel == .high
            || riskLevel == .critical
    }

    public init(
        kind: Kind,
        category: String = "",
        approvalID: String? = nil,
        gateID: String? = nil,
        incidentID: String? = nil,
        runID: String? = nil,
        sessionID: String? = nil,
        nodeID: String? = nil,
        nonce: String? = nil,
        riskLevel: CanonicalRiskLevel? = nil,
        policyTier: CanonicalPolicyTier? = nil,
        toolName: String? = nil,
        commandPreviewRedacted: String? = nil,
        expiresAtUnixMs: Int64? = nil
    ) {
        self.kind = kind
        self.category = category
        self.approvalID = approvalID
        self.gateID = gateID
        self.incidentID = incidentID
        self.runID = runID
        self.sessionID = sessionID
        self.nodeID = nodeID
        self.nonce = nonce
        self.riskLevel = riskLevel
        self.policyTier = policyTier
        self.toolName = toolName
        self.commandPreviewRedacted = commandPreviewRedacted
        self.expiresAtUnixMs = expiresAtUnixMs
    }
}

/// Wire response returned by `GET /api/v1/inbox/pending`.
/// Accepts both `occurredAtUnixMs` (`proto.AgentEvent`) and legacy `occurredAtMs` on `events`.
public struct CockpitInboxPendingResponse: Decodable, Sendable {
    public var approvals: [CockpitApprovalItem]
    public var events: [CanonicalAgentEvent]
    public var autopilotSummaries: [CockpitAutopilotSummary]
    public var autoApprovedCount: Int

    private enum CodingKeys: String, CodingKey {
        case approvals, events
        case autopilotSummaries, summaries
        case autoApprovedCount
    }

    private struct LossyEventElement: Decodable {
        let value: CanonicalAgentEvent?

        private enum Keys: String, CodingKey {
            case eventId, event_id, id
            case sessionId, sessionID, session_id
            case workspaceId, workspaceID, workspace_id
            case nodeId, nodeID, node_id
            case seq, kind
            case agentKind, agent_kind
            case source
            case turnState, turn_state
            case summaryRedacted, summary_redacted
            case occurredAtUnixMs, occurredAtMs, occurred_at_ms
            case approval
        }

        init(from decoder: Decoder) throws {
            if let canonical = try? CanonicalAgentEvent(from: decoder) {
                self.value = canonical
                return
            }
            guard let c = try? decoder.container(keyedBy: Keys.self) else {
                self.value = nil
                return
            }
            func str(_ keys: [Keys]) -> String? {
                for k in keys {
                    if let v = try? c.decodeIfPresent(String.self, forKey: k), !v.isEmpty { return v }
                }
                return nil
            }
            func i64(_ keys: [Keys]) -> Int64? {
                for k in keys {
                    if let v = try? c.decodeIfPresent(Int64.self, forKey: k) { return v }
                }
                return nil
            }
            guard let eventID = str([.eventId, .event_id, .id]),
                  let sessionID = str([.sessionId, .sessionID, .session_id]),
                  let rawKind = str([.kind]),
                  let kind = CanonicalAgentEventKind(rawValue: rawKind),
                  let occurredMs = i64([.occurredAtUnixMs, .occurredAtMs, .occurred_at_ms]) else {
                self.value = nil
                return
            }
            let agentKind = str([.agentKind, .agent_kind]).flatMap(CanonicalAgentKind.init(rawValue:)) ?? .other
            let source = str([.source]).flatMap(CanonicalIntegrationTier.init(rawValue:)) ?? .adapterL1
            let turnState = str([.turnState, .turn_state]).flatMap(CanonicalTurnState.init(rawValue:)) ?? .none
            self.value = CanonicalAgentEvent(
                eventId: eventID,
                sessionId: sessionID,
                workspaceId: str([.workspaceId, .workspaceID, .workspace_id]),
                nodeId: str([.nodeId, .nodeID, .node_id]),
                seq: i64([.seq]) ?? 0,
                kind: kind,
                agentKind: agentKind,
                source: source,
                turnState: turnState,
                summaryRedacted: str([.summaryRedacted, .summary_redacted]),
                occurredAtUnixMs: occurredMs,
                approval: try? c.decodeIfPresent(CanonicalApprovalEnvelope.self, forKey: .approval)
            )
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.approvals = (try? c.decodeIfPresent([CockpitApprovalItem].self, forKey: .approvals)) ?? []
        let lossy = (try? c.decodeIfPresent([LossyEventElement].self, forKey: .events)) ?? []
        self.events = lossy.compactMap(\.value)
        self.autopilotSummaries =
            (try? c.decodeIfPresent([CockpitAutopilotSummary].self, forKey: .autopilotSummaries))
            ?? (try? c.decodeIfPresent([CockpitAutopilotSummary].self, forKey: .summaries))
            ?? []
        self.autoApprovedCount = (try? c.decodeIfPresent(Int.self, forKey: .autoApprovedCount)) ?? 0
    }
}
