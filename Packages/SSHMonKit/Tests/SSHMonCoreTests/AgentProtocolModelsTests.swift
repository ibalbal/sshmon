import Foundation
import XCTest
@testable import SSHMonCore

final class AgentProtocolModelsTests: XCTestCase {
    func testCanonicalEventRoundTripAndSixEventKinds() throws {
        XCTAssertEqual(CanonicalAgentEventKind.allCases.count, 6)
        let json = """
        {
          "eventId": "evt-42",
          "sessionId": "550e8400-e29b-41d4-a716-446655440000",
          "workspaceId": "ws-alpha",
          "nodeId": "node-mac",
          "seq": 7,
          "kind": "approval.requested",
          "agentKind": "claude",
          "source": "adapter_l1",
          "turnState": "waiting_approval",
          "summaryRedacted": "Bash git push origin main",
          "occurredAtUnixMs": 1765076400000,
          "approval": {
            "approvalId": "apr-1",
            "sessionId": "550e8400-e29b-41d4-a716-446655440000",
            "workspaceId": "ws-alpha",
            "nodeId": "node-mac",
            "agentKind": "claude",
            "toolName": "Bash",
            "commandPreviewRedacted": "git push origin main",
            "riskLevel": "critical",
            "policyTier": "tier_c_escalate",
            "policyRuleId": "hardcoded.git_push",
            "status": "pending",
            "createdAtUnixMs": 1765076400000,
            "expiresAtUnixMs": 1765076700000
          }
        }
        """
        let decoded = try MeshJSON.makeDecoder().decode(CanonicalAgentEvent.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.id, "evt-42")
        XCTAssertEqual(decoded.seq, 7)
        XCTAssertEqual(decoded.kind, .approvalRequested)
        XCTAssertEqual(decoded.agentKind, .claude)
        XCTAssertEqual(decoded.source, .adapterL1)
        XCTAssertEqual(decoded.turnState, .waitingApproval)
        let approval = try XCTUnwrap(decoded.approval)
        XCTAssertEqual(approval.id, "apr-1")
        XCTAssertEqual(approval.riskLevel, .critical)
        XCTAssertEqual(approval.riskLevel.rank, 4)
        XCTAssertEqual(approval.policyTier, .tierCEscalate)
        XCTAssertFalse(approval.allowsWorkspaceGrant)
        XCTAssertFalse(approval.status.isTerminal)

        let reencoded = try MeshJSON.makeEncoder().encode(decoded)
        let roundTripped = try MeshJSON.makeDecoder().decode(CanonicalAgentEvent.self, from: reencoded)
        XCTAssertEqual(roundTripped, decoded)
    }

    func testUnknownVendorEventKindFailsClosed() {
        let raw = """
        {
          "eventId": "evt-vendor",
          "sessionId": "s1",
          "seq": 1,
          "kind": "claude.permission_request",
          "agentKind": "claude",
          "source": "adapter_l1",
          "turnState": "waiting_approval",
          "occurredAtUnixMs": 1765076400000
        }
        """
        XCTAssertThrowsError(
            try MeshJSON.makeDecoder().decode(CanonicalAgentEvent.self, from: Data(raw.utf8))
        )
    }

    func testBrokerStatusAuditAndResolveRequestCoding() throws {
        let statusJSON = """
        {
          "enabled": true,
          "hookEndpoint": "http://127.0.0.1:41900",
          "protocolVersion": "1.0",
          "minProtocolVersion": "1.0",
          "pendingCount": 2,
          "autoApprovedCount": 19
        }
        """
        let status = try MeshJSON.makeDecoder().decode(AgentBrokerStatus.self, from: Data(statusJSON.utf8))
        XCTAssertTrue(status.enabled)
        XCTAssertEqual(status.hookEndpoint, "http://127.0.0.1:41900")
        XCTAssertEqual(status.pendingCount, 2)
        XCTAssertEqual(status.autoApprovedCount, 19)

        let req = AgentApprovalResolveRequest(
            approvalId: "apr-9",
            allow: true,
            scope: .workspace,
            reason: "approved in workbench",
            source: .userMac,
            decidedAtUnixMs: 1765076500000
        )
        let data = try MeshJSON.makeEncoder().encode(req)
        let decoded = try MeshJSON.makeDecoder().decode(AgentApprovalResolveRequest.self, from: data)
        XCTAssertEqual(decoded, req)
    }
}
