import Foundation
import XCTest
@testable import SSHMonCore

final class SessionAutonomyModelsTests: XCTestCase {
    func testLockedDefaultsMatchSpecification() {
        XCTAssertEqual(ApprovalMode.lockedDefault, .balanced)
        XCTAssertEqual(QuotaExhaustedStrategy.lockedDefault, .sameEngineResume)

        let defaults = GlobalAutonomyDefaults.lockedDefault
        XCTAssertEqual(defaults.approvalMode, .balanced)
        XCTAssertEqual(defaults.quotaStrategy, .sameEngineResume)
        XCTAssertEqual(defaults.defaultEngine, "auto")
        XCTAssertEqual(defaults.fallbackOrder, ["claude", "codex", "gemini", "agy", "opencode"])
        XCTAssertEqual(defaults.maxAutoRetries, 5)
        XCTAssertEqual(defaults.fallbackBackoffSec, 900)
    }

    func testNormalizationClampsBoundsAndDeduplicatesFallbackOrder() {
        let low = GlobalAutonomyDefaults(
            approvalMode: .autonomous,
            quotaStrategy: .failoverChain,
            defaultEngine: "  CODEX ",
            fallbackOrder: ["Gemini", "invalid", "codex", "gemini", "claude"],
            maxAutoRetries: 0,
            fallbackBackoffSec: 10
        ).normalized()

        XCTAssertEqual(low.defaultEngine, "codex")
        XCTAssertEqual(low.fallbackOrder, ["gemini", "codex", "claude", "agy", "opencode"])
        XCTAssertEqual(low.maxAutoRetries, 1)
        XCTAssertEqual(low.fallbackBackoffSec, 30)

        let high = GlobalAutonomyDefaults(
            defaultEngine: "unknown",
            fallbackOrder: ["bogus"],
            maxAutoRetries: 99,
            fallbackBackoffSec: 500_000
        ).normalized()

        XCTAssertEqual(high.defaultEngine, "auto")
        XCTAssertEqual(high.fallbackOrder, ["claude", "codex", "gemini", "agy", "opencode"])
        XCTAssertEqual(high.maxAutoRetries, 20)
        XCTAssertEqual(high.fallbackBackoffSec, 86_400)

        // All 5 engines accepted explicitly in custom order & legacy 3-engine JSON appends missing engines.
        let five = GlobalAutonomyDefaults(
            defaultEngine: "  AGY ",
            fallbackOrder: ["OpenCode", "agy", "claude", "codex", "gemini"]
        ).normalized()
        XCTAssertEqual(five.defaultEngine, "agy")
        XCTAssertEqual(five.fallbackOrder, ["opencode", "agy", "claude", "codex", "gemini"])

        let legacy = GlobalAutonomyDefaults(
            defaultEngine: "auto",
            fallbackOrder: ["claude", "codex", "gemini"]
        ).normalized()
        XCTAssertEqual(legacy.fallbackOrder, ["claude", "codex", "gemini", "agy", "opencode"])
    }

    func testOfflineLocalFallbackPolicyResolver() {
        let globals = GlobalAutonomyDefaults(
            approvalMode: .balanced,
            quotaStrategy: .sameEngineResume,
            defaultEngine: "claude",
            fallbackOrder: ["claude", "codex", "gemini"],
            maxAutoRetries: 6,
            fallbackBackoffSec: 1200
        )

        let inherited = globals.resolve(override: nil, sessionId: "sess-1")
        XCTAssertEqual(inherited.sessionId, "sess-1")
        XCTAssertEqual(inherited.approvalMode, .balanced)
        XCTAssertEqual(inherited.quotaStrategy, .sameEngineResume)
        XCTAssertEqual(inherited.preferredEngine, "claude")
        XCTAssertNil(inherited.targetFailoverEngine)
        XCTAssertTrue(inherited.inheritsApproval)
        XCTAssertTrue(inherited.inheritsQuotaStrategy)
        XCTAssertTrue(inherited.inheritsPreferredEngine)
        XCTAssertFalse(inherited.hasSessionOverride)

        let partial = SessionAutonomyPolicy(
            sessionId: "sess-2",
            approvalMode: .autonomous,
            quotaStrategy: nil,
            preferredEngine: "invalid-engine",
            targetFailoverEngine: "CODEX",
            updatedAtUnixMs: 1_765_000_000_000
        )
        let resolved = globals.resolve(override: partial)
        XCTAssertEqual(resolved.sessionId, "sess-2")
        XCTAssertEqual(resolved.approvalMode, .autonomous)
        XCTAssertEqual(resolved.quotaStrategy, .sameEngineResume)
        XCTAssertEqual(resolved.preferredEngine, "claude")
        XCTAssertEqual(resolved.targetFailoverEngine, "codex")
        XCTAssertFalse(resolved.inheritsApproval)
        XCTAssertTrue(resolved.inheritsQuotaStrategy)
        XCTAssertTrue(resolved.inheritsPreferredEngine)
        XCTAssertTrue(resolved.hasSessionOverride)
    }

    func testGoDaemonJSONRoundTripParity() throws {
        let policyJSON = """
        {
          "override": {
            "sessionId": "sess-alpha",
            "approvalMode": "autonomous",
            "quotaStrategy": "failover_chain",
            "preferredEngine": "claude",
            "targetFailoverEngine": "codex",
            "updatedAtUnixMs": 1765000000000
          },
          "effective": {
            "sessionId": "sess-alpha",
            "approvalMode": "autonomous",
            "quotaStrategy": "failover_chain",
            "preferredEngine": "claude",
            "targetFailoverEngine": "codex",
            "fallbackOrder": ["claude", "codex", "gemini"],
            "maxAutoRetries": 5,
            "fallbackBackoffSec": 900,
            "inheritsApproval": false,
            "inheritsQuotaStrategy": false,
            "inheritsPreferredEngine": false,
            "hasSessionOverride": true
          }
        }
        """
        let decodedPolicy = try MeshJSON.makeDecoder().decode(
            SessionAutonomyPolicyResponse.self,
            from: Data(policyJSON.utf8)
        )
        XCTAssertEqual(decodedPolicy.effective.approvalMode, .autonomous)
        XCTAssertEqual(decodedPolicy.effective.quotaStrategy, .failoverChain)
        XCTAssertEqual(decodedPolicy.override?.targetFailoverEngine, "codex")

        let reencodedPolicy = try MeshJSON.makeEncoder().encode(decodedPolicy)
        let rtPolicy = try MeshJSON.makeDecoder().decode(SessionAutonomyPolicyResponse.self, from: reencodedPolicy)
        XCTAssertEqual(rtPolicy, decodedPolicy)

        let actionJSON = """
        {
          "task": {
            "id": "rsm-1765000000000-1-abcd1234",
            "sessionId": "sess-alpha",
            "nodeId": "node-mac",
            "engine": "codex",
            "taskGoal": "Finish auto-resume daemon",
            "currentStep": "Run verification suite",
            "workspaceDir": "/Users/dev/sshmon",
            "reason": "five_hour_limit",
            "status": "completed",
            "resumeAtUnixMs": 1765000060000,
            "createdAtUnixMs": 1765000000000,
            "updatedAtUnixMs": 1765000120000,
            "attemptCount": 1,
            "maxAttempts": 5,
            "failoverFromEngine": "claude",
            "completionSummary": {
              "changedFiles": ["mesh/agent/policy.go", "mesh/agent/resume_scheduler.go"],
              "testsPassed": true,
              "summary": "All race tests passed",
              "completedAtUnixMs": 1765000120000
            }
          },
          "dispatched": true,
          "dispatchEvent": {
            "task": {
              "id": "rsm-1765000000000-1-abcd1234",
              "sessionId": "sess-alpha",
              "engine": "codex",
              "taskGoal": "Finish auto-resume daemon",
              "reason": "five_hour_limit",
              "status": "dispatched",
              "resumeAtUnixMs": 1765000060000,
              "createdAtUnixMs": 1765000000000,
              "updatedAtUnixMs": 1765000060000,
              "attemptCount": 1,
              "maxAttempts": 5,
              "failoverFromEngine": "claude"
            },
            "trigger": "auto_failover",
            "handoffPrompt": "Inspect git status and git diff before continuing.",
            "dispatchedAtUnixMs": 1765000060000
          }
        }
        """
        let decodedAction = try MeshJSON.makeDecoder().decode(
            ResumeTaskActionResponse.self,
            from: Data(actionJSON.utf8)
        )
        XCTAssertEqual(decodedAction.task.status, .completed)
        XCTAssertTrue(decodedAction.task.status.isTerminal)
        XCTAssertFalse(decodedAction.task.status.isActive)
        XCTAssertEqual(decodedAction.task.completionSummary?.testsPassed, true)
        XCTAssertEqual(decodedAction.task.completionSummary?.changedFiles?.count, 2)
        XCTAssertEqual(decodedAction.dispatchEvent?.trigger, "auto_failover")

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        XCTAssertEqual(decodedAction.task.remainingSeconds(at: now), 60, accuracy: 0.001)
        let after = Date(timeIntervalSince1970: 1_765_000_200)
        XCTAssertEqual(decodedAction.task.remainingSeconds(at: after), 0, accuracy: 0.001)

        var paused = decodedAction.task
        paused.status = .pausedManual
        paused.resumeAtUnixMs = 0
        XCTAssertTrue(paused.status.isPending)
        XCTAssertNil(paused.resumeAtDate)
        XCTAssertEqual(paused.remainingSeconds(at: now), 0, accuracy: 0.001)
    }

    func testUnknownEnumValuesFailClosed() {
        XCTAssertThrowsError(
            try MeshJSON.makeDecoder().decode(ApprovalMode.self, from: Data(#""yolo""#.utf8))
        )
        XCTAssertThrowsError(
            try MeshJSON.makeDecoder().decode(QuotaExhaustedStrategy.self, from: Data(#""auto_spend""#.utf8))
        )
        XCTAssertThrowsError(
            try MeshJSON.makeDecoder().decode(TaskResumeStatus.self, from: Data(#""running_forever""#.utf8))
        )
        XCTAssertThrowsError(
            try MeshJSON.makeDecoder().decode(QuotaExhaustedReason.self, from: Data(#""billing""#.utf8))
        )
    }
}
