import Foundation
import XCTest
@testable import SSHMonCore

final class OrchestrationCoreTests: XCTestCase {
    private let giB: Int64 = 1_024 * 1_024 * 1_024
    private let miB: Int64 = 1_024 * 1_024

    // MARK: - NodeDispatchScorer

    func testNodeDispatchScoreNormalAndGPUWeights() {
        let input = NodeScoreInput(
            nodeId: "gpu-01", label: "Linux GPU 01", tier: "mesh_netd", online: true,
            cpuLoadRatio: 0.25, freeMemBytes: 12 * giB, totalMemBytes: 16 * giB,
            freeDiskBytes: 80 * giB, totalDiskBytes: 100 * giB,
            gpuHeadroom: 0.90, hasGpu: true, rttMs: 50
        )

        let normal = NodeDispatchScorer.score(input, requireGpu: false)
        XCTAssertTrue(normal.eligible)
        XCTAssertTrue(normal.rejectReasons.isEmpty)
        XCTAssertEqual(normal.breakdown.cpu, 22.5, accuracy: 1e-6)
        XCTAssertEqual(normal.breakdown.memory, 22.5, accuracy: 1e-6)
        XCTAssertEqual(normal.breakdown.disk, 16.0, accuracy: 1e-6)
        XCTAssertEqual(normal.breakdown.gpu, 9.0, accuracy: 1e-6)
        XCTAssertEqual(normal.breakdown.latency, 9.0, accuracy: 1e-6)
        XCTAssertEqual(normal.score, 79.0, accuracy: 1e-6)
        XCTAssertEqual(normal.breakdown.total, normal.score, accuracy: 1e-6)

        let gpu = NodeDispatchScorer.score(input, requireGpu: true)
        XCTAssertTrue(gpu.eligible)
        XCTAssertEqual(gpu.breakdown.gpu, 45.0, accuracy: 1e-6)
        XCTAssertEqual(gpu.breakdown.cpu, 12.75, accuracy: 1e-6)
        XCTAssertEqual(gpu.breakdown.memory, 12.75, accuracy: 1e-6)
        XCTAssertEqual(gpu.breakdown.disk, 8.8, accuracy: 1e-6)
        XCTAssertEqual(gpu.breakdown.latency, 4.5, accuracy: 1e-6)
        XCTAssertEqual(gpu.score, 83.8, accuracy: 1e-6)
        XCTAssertEqual(gpu.breakdown.total, gpu.score, accuracy: 1e-6)

        // Non-GPU host must receive zero GPU credit even with stale headroom.
        var noGPU = input
        noGPU.hasGpu = false
        let noGPUNormal = NodeDispatchScorer.score(noGPU, requireGpu: false)
        XCTAssertTrue(noGPUNormal.eligible)
        XCTAssertEqual(noGPUNormal.breakdown.gpu, 0.0, accuracy: 1e-6)
        XCTAssertEqual(noGPUNormal.score, 70.0, accuracy: 1e-6)
    }

    func testNodeDispatchScoreClampingHardGatesTiebreakAndPressureWatchdog() {
        let nanCPU = NodeScoreInput(
            nodeId: "nan-cpu", online: true, cpuLoadRatio: .nan,
            freeMemBytes: 4 * giB, totalMemBytes: 8 * giB,
            freeDiskBytes: 20 * giB, totalDiskBytes: 40 * giB,
            gpuHeadroom: .infinity, hasGpu: true, rttMs: .nan
        )
        let nanCPUResult = NodeDispatchScorer.score(nanCPU)
        XCTAssertFalse(nanCPUResult.eligible)
        XCTAssertEqual(nanCPUResult.score, 0.0)
        XCTAssertEqual(nanCPUResult.breakdown.cpu, 0.0, accuracy: 1e-6)
        XCTAssertTrue(nanCPUResult.rejectReasons.contains("cpu_saturated"))
        XCTAssertEqual(nanCPUResult.breakdown.gpu, 10.0, accuracy: 1e-6)
        XCTAssertEqual(nanCPUResult.breakdown.latency, 0.0, accuracy: 1e-6)

        var finiteCPU = nanCPU; finiteCPU.cpuLoadRatio = 0.5
        let finiteResult = NodeDispatchScorer.score(finiteCPU)
        XCTAssertTrue(finiteResult.eligible && finiteResult.score.isFinite)

        // All 5 hard gates triggered at once.
        let blocked = NodeScoreInput(
            nodeId: "bad-node", online: false, cpuLoadRatio: 0.98,
            freeMemBytes: 512 * miB - 1, totalMemBytes: 8 * giB,
            freeDiskBytes: 2 * giB - 1, totalDiskBytes: 100 * giB, hasGpu: false
        )
        let blockedResult = NodeDispatchScorer.score(blocked, requireGpu: true)
        XCTAssertFalse(blockedResult.eligible)
        XCTAssertEqual(blockedResult.score, 0.0)
        XCTAssertEqual(
            Set(blockedResult.rejectReasons),
            Set(["offline", "low_disk", "low_memory", "cpu_saturated", "gpu_required"])
        )

        // Deterministic tiebreak: eligible desc, score desc, rtt asc, nodeId asc.
        let base = NodeScoreInput(
            nodeId: "b", online: true, cpuLoadRatio: 0.5,
            freeMemBytes: 8 * giB, totalMemBytes: 16 * giB,
            freeDiskBytes: 50 * giB, totalDiskBytes: 100 * giB, rttMs: 20
        )
        var tieA = base; tieA.nodeId = "a"
        var slower = base; slower.nodeId = "0-slow"; slower.rttMs = 600
        var fastSameScore = base; fastSameScore.nodeId = "z-fast"; fastSameScore.rttMs = 10
        // Adjust disk slightly so z-fast ties exact score with a/b while having lower RTT.
        fastSameScore.freeDiskBytes = 49 * giB // -0.2 disk pts, +0.2 latency pts -> exact tie!
        let ranked = NodeDispatchScorer.rank([blocked, base, slower, tieA, fastSameScore])
        XCTAssertEqual(ranked.map(\.nodeId), ["z-fast", "a", "b", "0-slow", "bad-node"])

        // 30s sustained pressure watchdog.
        var pressured = base
        pressured.freeMemBytes = 1 * giB // < 1.5 GiB warning threshold, >= 512 MiB hard gate
        pressured.activeWorktrees = 3
        pressured.sustainedPressureSec = 29
        XCTAssertNil(NodeDispatchScorer.score(pressured).pressureWarning)

        pressured.sustainedPressureSec = 30
        let memWarn = NodeDispatchScorer.score(pressured).pressureWarning
        XCTAssertEqual(memWarn?.level, NodePressureWarning.levelCritical) // 1/16 = 6.25% < 8%
        XCTAssertEqual(memWarn?.reason, "sustained_memory_pressure")
        XCTAssertEqual(memWarn?.recommendedAction, NodePressureWarning.actionSleepIdleWorktree)

        var diskWarnNode = base
        diskWarnNode.freeDiskBytes = 4 * giB
        diskWarnNode.totalDiskBytes = 50 * giB // 8% -> warning (>=5%, <10%)
        diskWarnNode.activeWorktrees = 1
        diskWarnNode.sustainedPressureSec = 45
        let diskWarn = NodeDispatchScorer.score(diskWarnNode).pressureWarning
        XCTAssertEqual(diskWarn?.level, NodePressureWarning.levelWarning)
        XCTAssertEqual(diskWarn?.recommendedAction, NodePressureWarning.actionPauseNextDAGWave)

        var healthyLong = base
        healthyLong.sustainedPressureSec = 120
        XCTAssertNil(NodeDispatchScorer.score(healthyLong).pressureWarning)
    }

    // MARK: - DAGLayoutEngine

    func testDAGLayoutFiveNodeCrossMachineDiamondAndDeterminism() throws {
        let records = [
            DAGNodeRecord(id: "merge", title: "Merge", targetNode: "local-mac", dependsOn: ["gate"]),
            DAGNodeRecord(id: "gate", title: "Mobile Gate", targetNode: "local-mac", dependsOn: ["api", "ui"]),
            DAGNodeRecord(id: "ui", title: "iOS UI", targetNode: "local-mac", dependsOn: ["plan"]),
            DAGNodeRecord(id: "api", title: "Go API", targetNode: "dev-linux-01", dependsOn: ["plan"]),
            DAGNodeRecord(id: "plan", title: "Plan", targetNode: "local-mac"),
        ]
        let layoutA = try DAGLayoutEngine.compute(records: records).get()
        let layoutB = try DAGLayoutEngine.compute(records: records.reversed()).get()
        XCTAssertEqual(layoutA, layoutB)
        XCTAssertEqual(layoutA.waves, [["plan"], ["api", "ui"], ["gate"], ["merge"]])
        XCTAssertEqual(layoutA.edges.count, 5)
        XCTAssertGreaterThan(layoutA.contentSize.width, 0)
        XCTAssertGreaterThan(layoutA.contentSize.height, 0)

        let plan = try XCTUnwrap(layoutA.node(id: "plan"))
        let api = try XCTUnwrap(layoutA.node(id: "api"))
        let ui = try XCTUnwrap(layoutA.node(id: "ui"))
        let merge = try XCTUnwrap(layoutA.node(id: "merge"))
        XCTAssertEqual(plan.normalizedX, 0.0, accuracy: 1e-6)
        XCTAssertEqual(plan.normalizedY, 0.5, accuracy: 1e-6)
        XCTAssertEqual(merge.normalizedX, 1.0, accuracy: 1e-6)
        XCTAssertLessThan(api.y, ui.y)
        XCTAssertEqual(plan.centerY, (api.centerY + ui.centerY) * 0.5, accuracy: 1e-6)

        for edge in layoutA.edges {
            XCTAssertLessThan(edge.start.x, edge.end.x)
            XCTAssertGreaterThan(edge.control1.x, edge.start.x)
            XCTAssertLessThan(edge.control2.x, edge.end.x)
        }
    }

    func testDAGLayoutRejectsCyclesSelfDepsInvalidRefsAndOverLimit() {
        let cycle = [
            DAGLayoutNodeInput(id: "a", dependsOn: ["c"]),
            DAGLayoutNodeInput(id: "b", dependsOn: ["a"]),
            DAGLayoutNodeInput(id: "c", dependsOn: ["b"]),
        ]
        XCTAssertEqual(DAGLayoutEngine.compute(nodes: cycle), .failure(.cycleDetected(["a", "b", "c"])))
        XCTAssertEqual(DAGLayoutEngine.compute(nodes: [DAGLayoutNodeInput(id: "self", dependsOn: ["self"])]), .failure(.selfDependency("self")))
        XCTAssertEqual(DAGLayoutEngine.compute(nodes: [DAGLayoutNodeInput(id: "a", dependsOn: ["missing"])]), .failure(.unknownDependency(nodeID: "a", dependencyID: "missing")))
        XCTAssertEqual(DAGLayoutEngine.compute(nodes: [DAGLayoutNodeInput(id: "dup"), DAGLayoutNodeInput(id: "dup")]), .failure(.duplicateNodeID("dup")))
        let ok64 = (0..<64).map { i in DAGLayoutNodeInput(id: String(format: "n%02d", i), dependsOn: i > 0 ? [String(format: "n%02d", i - 1)] : []) }
        if case .failure(let err) = DAGLayoutEngine.compute(nodes: ok64) {
            XCTFail("Expected 64 nodes to succeed, got \(err)")
        }
        let tooMany = (0..<65).map { DAGLayoutNodeInput(id: "n\($0)") }
        XCTAssertEqual(DAGLayoutEngine.compute(nodes: tooMany), .failure(.tooManyNodes(count: 65, limit: 64)))
    }

    // MARK: - DecisionGate Signing & Models

    func testDecisionGateCanonicalSigningPayloadAndWireCompat() throws {
        let gate = DecisionGateRecord(
            id: "gate-42", runId: "run-9", nodeId: "deploy-check",
            question: "Proceed with schema migration?", options: ["Proceed", "Abort"],
            nonce: "nonce-xyz", createdAtUnixMs: 1_765_076_000_000, expiresAtUnixMs: 1_765_077_800_000
        )
        let allowPayload = try gate.canonicalSigningPayload(
            allow: true, selectedOption: "Proceed", timestampUnixMs: 1_765_076_400_123
        )
        XCTAssertEqual(allowPayload, "airtty-gate-v1:\ngate-42\ntrue\nProceed\nnonce-xyz\n1765076400123")
        XCTAssertEqual(
            try gate.canonicalSigningData(allow: false, selectedOption: "", timestampUnixMs: 99),
            Data("airtty-gate-v1:\ngate-42\nfalse\n\nnonce-xyz\n99".utf8)
        )
        let badCases: [(String, String, String, Int64, DecisionGateSigningError)] = [
            ("g1\ntrue\nDeploy", "", "n1", 100, .forbiddenControlCharacter("id")),
            ("g1", "Deploy\nfalse\n", "n1", 100, .forbiddenControlCharacter("selectedOption")),
            ("g1", "ok\rbad", "n1", 100, .forbiddenControlCharacter("selectedOption")),
            ("g1", "", "n\0x", 100, .forbiddenControlCharacter("nonce")),
            ("g1\u{85}x", "", "n1", 100, .forbiddenControlCharacter("id")),
            ("", "", "n1", 100, .emptyField("id")),
            ("g1", "", "", 100, .emptyField("nonce")),
            (" g1 ", "", "n1", 100, .whitespacePaddedField("id")),
            ("g1", "", " n1", 100, .whitespacePaddedField("nonce")),
            ("g1", "", "n1", -1, .negativeTimestamp(-1)),
        ]
        for (gid, opt, nonce, ts, expected) in badCases {
            XCTAssertThrowsError(try DecisionGateRecord.canonicalSigningPayload(id: gid, allow: false, selectedOption: opt, nonce: nonce, timestampUnixMs: ts)) {
                XCTAssertEqual($0 as? DecisionGateSigningError, expected)
            }
        }
        let sigGate = try JSONDecoder().decode(DecisionGateRecord.self, from: Data(#"{"id":"g1","runId":"r1","nonce":"n1","decisionSignature":"sig-b64url"}"#.utf8))
        XCTAssertEqual(sigGate.decisionSignature, "sig-b64url")

        // Accepts Go wire fields: "canceled"/"cancelled", summaryRedacted, retries, branch, auto-edges.
        let runJSON = #"{"id":"r1","goal":"Ship","strategy":"dag","status":"canceled","nodes":[{"id":"a","branch":"feat/a","retries":2,"summaryRedacted":"ok"},{"id":"b","dependsOn":["a"]}],"createdAtUnixMs":100}"#
        let run = try JSONDecoder().decode(DAGRunRecord.self, from: Data(runJSON.utf8))
        XCTAssertEqual(run.status, .canceled)
        XCTAssertEqual(run.nodes.first?.branch, "feat/a")
        XCTAssertEqual(run.nodes.first?.attempt, 2)
        XCTAssertEqual(run.nodes.first?.summary, "ok")
        XCTAssertEqual(run.edges, [DAGEdge(from: "a", to: "b")])
        XCTAssertEqual(try JSONDecoder().decode(DAGRunStatus.self, from: Data(#""cancelled""#.utf8)), .canceled)
    }

    // MARK: - HandoffSuggestionEvaluator

    func testHandoffSuggestionEvaluatorBatteryActiveMinutesAndACPower() {
        let bd = NodeScoreBreakdown(cpu: 25, memory: 25, disk: 18, gpu: 8, latency: 9)
        let candidates = [
            NodeScoreResult(nodeId: "local-mac", label: "This Mac", tier: "mesh_netd", score: 95, eligible: true, breakdown: bd),
            NodeScoreResult(nodeId: "ssh-only", label: "Tier1 Box", tier: "zero_install_ssh", score: 92, eligible: true, breakdown: bd),
            NodeScoreResult(nodeId: "offline-t3", label: "Offline Linux", tier: "mesh_netd", score: 0, eligible: false, rejectReasons: ["offline"], breakdown: bd),
            NodeScoreResult(nodeId: "dev-linux-01", label: "Dev Linux 01", tier: "mesh_netd", score: 85, eligible: true, breakdown: bd),
            NodeScoreResult(nodeId: "dev-linux-02", label: "Dev Linux 02", tier: "tier3", score: 72, eligible: true, breakdown: bd),
        ]

        // 19% unplugged -> recommend handoff
        let lowBat = HandoffSuggestionEvaluator.evaluate(batteryPercent: 19, onACPower: false, activeMinutes: 10, candidates: candidates, excludingNodeId: "local-mac")
        XCTAssertEqual(lowBat?.reason, .lowBattery); XCTAssertEqual(lowBat?.recommendedNodeId, "dev-linux-01")
        XCTAssertEqual(lowBat?.recommendedScore, 85)
        XCTAssertNil(HandoffSuggestionEvaluator.evaluate(batteryPercent: 19, onACPower: true, activeMinutes: 10, candidates: candidates, excludingNodeId: "local-mac"))
        let longRun = HandoffSuggestionEvaluator.evaluate(batteryPercent: 88, onACPower: true, activeMinutes: 35, candidates: candidates, excludingNodeId: "local-mac")
        XCTAssertEqual(longRun?.reason, .longRunningTask); XCTAssertEqual(longRun?.recommendedNodeId, "dev-linux-01")

        // Both conditions -> lowBatteryAndLongTask
        let both = HandoffSuggestionEvaluator.evaluate(batteryPercent: 12, onACPower: false, activeMinutes: 45, candidates: candidates, excludingNodeId: "local-mac")
        XCTAssertEqual(both?.reason, .lowBatteryAndLongTask)

        // Raw inputs overload preserves NodeDispatchScorer.rank RTT tiebreak on exact score ties.
        let tiedSlow = NodeScoreInput(nodeId: "a-slow", tier: "mesh_netd", online: true, cpuLoadRatio: 0.5, freeMemBytes: 8 * giB, totalMemBytes: 16 * giB, freeDiskBytes: 50 * giB, totalDiskBytes: 100 * giB, rttMs: 20)
        let tiedFast = NodeScoreInput(nodeId: "z-fast", tier: "mesh_netd", online: true, cpuLoadRatio: 0.5, freeMemBytes: 8 * giB, totalMemBytes: 16 * giB, freeDiskBytes: 49 * giB, totalDiskBytes: 100 * giB, rttMs: 10)
        let picked = HandoffSuggestionEvaluator.evaluate(batteryPercent: 10, onACPower: false, activeMinutes: 5, inputs: [tiedSlow, tiedFast])
        XCTAssertEqual(picked?.recommendedNodeId, "z-fast")

        let filtered = HandoffEnvHintAllowlist.filterSafeKeys(["NODE_ENV", "AWS_SECRET_ACCESS_KEY", "GOFLAGS", "NODE_ENV=production", "OPENAI_API_KEY", "GOFLAGS"])
        XCTAssertEqual(filtered, ["GOFLAGS", "NODE_ENV"])
    }

    // MARK: - AIOps Models & AirTTYDesignTokens

    func testAIOpsModelCapsApprovalLockAndSelfPolicy() throws {
        let botJSON = #"{"id":"b1","name":"OOM Watch","maxToolRounds":99,"maxDurationSec":600}"#
        var bot = try JSONDecoder().decode(AIOpsBotConfig.self, from: Data(botJSON.utf8))
        XCTAssertFalse(bot.autoTriggerEnabled)
        XCTAssertEqual(bot.triageCooldownSec, 1_800); XCTAssertEqual(bot.dailyBudget, 10)
        XCTAssertEqual(bot.maxToolRounds, 8); XCTAssertEqual(bot.maxDurationSec, 90)
        bot.maxToolRounds = 50; bot.maxDurationSec = 999
        let reBot = try JSONDecoder().decode(AIOpsBotConfig.self, from: JSONEncoder().encode(bot))
        XCTAssertEqual(reBot.maxToolRounds, 8); XCTAssertEqual(reBot.maxDurationSec, 90)

        let fixJSON = #"{"command":"systemctl restart nginx","riskLevel":"high","requiresEd25519Approval":false,"executed":true,"rationale":"recover"}"#
        let fix = try JSONDecoder().decode(AIOpsFixSuggestion.self, from: Data(fixJSON.utf8))
        XCTAssertTrue(fix.requiresEd25519Approval); XCTAssertFalse(fix.executed)
        let encodedFix = try JSONSerialization.jsonObject(with: JSONEncoder().encode(fix)) as? [String: Any]
        XCTAssertEqual(encodedFix?["requiresEd25519Approval"] as? Bool, true)
        XCTAssertEqual(encodedFix?["executed"] as? Bool, false)

        let card = AIOpsDiagnosticCard(
            id: "c1", incidentId: "inc-1", nodeId: "n1", metricKind: "memory",
            summaryRedacted: "OOM", confidence: 1.75, createdAtUnixMs: 1, toolRoundsUsed: 99, durationMs: -5
        )
        XCTAssertEqual(card.confidence, 1.0)
        XCTAssertEqual(card.toolRoundsUsed, 8)
        XCTAssertEqual(card.durationMs, 0)

        var policy = MeshNodeSelfPolicy()
        XCTAssertFalse(policy.allowReadOnlyTriageAgent)
        let defaultDict = try JSONSerialization.jsonObject(with: MeshJSON.makeEncoder().encode(policy)) as? [String: Any]
        XCTAssertNil(defaultDict?["allowReadOnlyTriageAgent"])
        policy.allowReadOnlyTriageAgent = true
        let decodedPolicy = try MeshJSON.makeDecoder().decode(MeshNodeSelfPolicy.self, from: MeshJSON.makeEncoder().encode(policy))
        XCTAssertTrue(decodedPolicy.allowReadOnlyTriageAgent)
    }

    func testAirTTYDesignTokensAndConcentricInnerRadius() {
        XCTAssertEqual(AirTTYSpacing.xxs, 4); XCTAssertEqual(AirTTYSpacing.xxl, 24)
        XCTAssertEqual(AirTTYCornerRadius.card, 14); XCTAssertEqual(AirTTYCornerRadius.pill, 999)
        XCTAssertEqual(AirTTYHitTarget.iosMinTap, 44); XCTAssertEqual(AirTTYHitTarget.macMinControl, 28)
        XCTAssertEqual(AirTTYDesignTokens.pressScale, 0.975, accuracy: 1e-6)
        XCTAssertEqual(OrchestrationEntryPlacement.defaultPlacement, .sidebarBottomCollapsed)
        XCTAssertEqual(AirTTYDesignTokens.concentricInnerRadius(outer: 14, padding: 4), 10)
        XCTAssertEqual(AirTTYDesignTokens.concentricInnerRadius(outer: 18, padding: 6), 12)
        XCTAssertEqual(AirTTYDesignTokens.concentricInnerRadius(outer: 10, padding: 16), 0)
        XCTAssertEqual(AirTTYDesignTokens.concentricInnerRadius(outer: 10, padding: 16, minimum: 4), 4)
        XCTAssertEqual(AirTTYDesignTokens.concentricInnerRadius(outer: .nan, padding: 4), 0)
        XCTAssertEqual(AirTTYDesignTokens.concentricInnerRadius(outer: 14, padding: -5), 14)
        XCTAssertEqual(AirTTYSpringToken.snappy.resolved(reduceMotion: true), .reducedMotionFade)
        XCTAssertEqual(AirTTYSpringToken.smooth.resolved(reduceMotion: false), .smooth)
    }
}
