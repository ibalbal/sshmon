#if os(macOS)
import Darwin
import Foundation
import XCTest
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class MeshIPCOrchestrationTests: XCTestCase {
    func testOrchestrationControlPathEncodesPlusAndSemicolon() {
        XCTAssertEqual(OrchestrationControlPath.scoreNodes(requireGpu: false), "/v1/nodes/score")
        XCTAssertEqual(OrchestrationControlPath.scoreNodes(requireGpu: true), "/v1/nodes/score?gpu=true")
        XCTAssertEqual(OrchestrationControlPath.runs(), "/v1/runs")
        XCTAssertEqual(OrchestrationControlPath.aiopsBots(), "/v1/aiops/bots")

        let encodedRun = OrchestrationControlPath.runs(status: .waitingGate, runID: "run+1;drop=1")
        XCTAssertTrue(encodedRun.hasPrefix("/v1/runs?"))
        XCTAssertFalse(encodedRun.contains("+"))
        XCTAssertFalse(encodedRun.contains(";"))
        XCTAssertTrue(encodedRun.contains("status=waiting_gate"))
        XCTAssertTrue(encodedRun.contains("run%2B1%3Bdrop%3D1") || (encodedRun.contains("%2B") && encodedRun.contains("%3B")))

        let encodedBots = OrchestrationControlPath.aiopsBots(nodeID: "node+gpu;a b#1")
        XCTAssertFalse(encodedBots.contains("+"))
        XCTAssertFalse(encodedBots.contains(";"))
        XCTAssertFalse(encodedBots.contains(" "))
        XCTAssertFalse(encodedBots.contains("#"))
        XCTAssertTrue(encodedBots.contains("%2B"))
        XCTAssertTrue(encodedBots.contains("%3B"))
    }

    func testAllTwelveM4OrchestrationIPCRoutesOverSocketPair() async throws {
        let recorded = M4RecordedRequests()
        let client = makeMockClient(recorded: recorded) { line, _ in
            switch line {
            case "POST /v1/nodes/score HTTP/1.1":
                return (200, #"{"requireGpu":true,"ranked":[{"nodeId":"gpu-1","label":"GPU 1","tier":"mesh_netd","score":88.5,"eligible":true,"rejectReasons":[],"breakdown":{"cpu":14,"memory":14,"disk":9.5,"gpu":46,"latency":5}}]}"#)
            case "GET /v1/nodes/score?gpu=true HTTP/1.1":
                return (200, #"{"requireGpu":true,"ranked":[]}"#)
            case "GET /v1/runs HTTP/1.1":
                return (200, #"{"runs":[{"id":"r1","goal":"Build","strategy":"dag","status":"running","nodes":[],"createdAtUnixMs":100}]}"#)
            case "POST /v1/runs HTTP/1.1":
                return (201, #"{"run":{"id":"r1","goal":"Build","strategy":"dag","status":"pending","nodes":[{"id":"n1","title":"Plan","targetNode":"auto","status":"pending"}],"createdAtUnixMs":100}}"#)
            case "POST /v1/runs/cancel HTTP/1.1":
                return (200, #"{"run":{"id":"r1","goal":"Build","strategy":"dag","status":"canceled","nodes":[],"createdAtUnixMs":100}}"#)
            case "POST /v1/runs/dispatch HTTP/1.1":
                return (200, #"{"run":{"id":"r1","goal":"Build","strategy":"dag","status":"running","nodes":[{"id":"n1","status":"running"}],"createdAtUnixMs":100},"node":{"id":"n1","targetNode":"gpu-1","status":"running"}}"#)
            case "POST /v1/runs/dispatch/done HTTP/1.1":
                return (200, #"{"run":{"id":"r1","goal":"Build","strategy":"dag","status":"passed","nodes":[{"id":"n1","status":"passed"}],"createdAtUnixMs":100},"node":{"id":"n1","status":"passed","summary":"ok"}}"#)
            case "POST /v1/gates/ask HTTP/1.1":
                return (201, #"{"gate":{"id":"g1","runId":"r1","nodeId":"n1","question":"Ship?","options":["Yes","No"],"nonce":"abc","status":"pending","timeoutSec":1800,"createdAtUnixMs":100,"expiresAtUnixMs":1900100}}"#)
            case "POST /v1/gates/resolve HTTP/1.1":
                return (200, #"{"gate":{"id":"g1","runId":"r1","question":"Ship?","nonce":"abc","status":"approved","selectedOption":"Yes","timeoutSec":1800,"createdAtUnixMs":100,"expiresAtUnixMs":1900100,"decidedAtUnixMs":200,"actorDeviceId":"iphone-1"}}"#)
            case "POST /v1/worktrees/handoff HTTP/1.1":
                return (200, #"{"handoff":{"id":"h1","sourceNode":"local-mac","targetNode":"dev-linux-01","tempBranch":"airtty/handoff-1","baseCommit":"f68bdf9","statusPorcelain":"M a.swift","patch":"diff","patchBytes":4,"patchTruncated":false,"summaryRedacted":"ok","envHints":["NODE_ENV"],"createdAtUnixMs":300,"localSuspended":true}}"#)
            case "GET /v1/aiops/bots HTTP/1.1":
                return (200, #"{"bots":[{"id":"bot-1","name":"Mem","enabled":true,"autoTriggerEnabled":false,"triggerKind":"alert","outboundChannel":"slack","triageCooldownSec":1800,"dailyBudget":10,"maxToolRounds":8,"maxDurationSec":90}],"incidents":[]}"#)
            case "POST /v1/aiops/bots HTTP/1.1":
                return (201, #"{"bot":{"id":"bot-1","name":"Mem","enabled":true,"autoTriggerEnabled":false,"triggerKind":"cron","cronExpression":"*/15 * * * *","outboundChannel":"feishu","triageCooldownSec":1800,"dailyBudget":10,"maxToolRounds":8,"maxDurationSec":90}}"#)
            case "POST /v1/aiops/triage HTTP/1.1":
                return (200, #"{"deduplicated":false,"incident":{"id":"inc-1","nodeId":"dev-linux-01","metricKind":"memory","incidentKey":"dev-linux-01|memory|i1","deduplicated":false,"status":"completed","createdAtUnixMs":400},"card":{"id":"card-1","incidentId":"i1","nodeId":"dev-linux-01","metricKind":"memory","summaryRedacted":"OOM","evidenceLogs":["free -h"],"suspectedRootCause":"leak","confidence":0.82,"suggestedFixCommands":[{"command":"systemctl restart app","riskLevel":"high","requiresEd25519Approval":false,"rationale":"recover","executed":false}],"createdAtUnixMs":400,"toolRoundsUsed":2,"durationMs":1200}}"#)
            default:
                return (404, #"{"error":"unexpected route: \#(line)"}"#)
            }
        }

        let scored = try await client.scoreNodes(M4ScoreNodesRequest(requireGpu: true, candidates: [NodeScoreInput(nodeId: "gpu-1", hasGpu: true)]), timeout: 2)
        XCTAssertEqual(scored.ranked.first?.score, 88.5)
        let scoredQ = try await client.scoreNodesQuery(requireGpu: true, timeout: 2)
        XCTAssertTrue(scoredQ.requireGpu)

        let listed = try await client.listRuns(timeout: 2)
        XCTAssertEqual(listed.runs.map(\.id), ["r1"])
        let created = try await client.createRun(M4CreateRunRequest(goal: "Build", nodes: [DAGNodeSpec(id: "n1", title: "Plan", prompt: "go")]), timeout: 2)
        XCTAssertEqual(created.run.id, "r1")
        let canceled = try await client.cancelRun(runID: "r1", timeout: 2)
        XCTAssertEqual(canceled.run.status, .canceled)
        let dispatched = try await client.dispatchNode(M4DispatchNodeRequest(runId: "r1", nodeId: "n1", targetNode: "gpu-1"), timeout: 2)
        XCTAssertEqual(dispatched.node.status, .running)
        let done = try await client.completeDispatchedNode(M4CompleteDispatchedNodeRequest(runId: "r1", nodeId: "n1", status: .passed, summary: "ok"), timeout: 2)
        XCTAssertEqual(done.run.status, .passed)

        let asked = try await client.askDecisionGate(M4AskDecisionGateRequest(runId: "r1", nodeId: "n1", question: "Ship?", options: ["Yes", "No"]), timeout: 2)
        XCTAssertEqual(asked.gate.id, "g1")
        let resolved = try await client.resolveDecisionGate(M4ResolveDecisionGateRequest(gateId: "g1", allow: true, selectedOption: "Yes"), timeout: 2)
        XCTAssertEqual(resolved.gate.status, .approved)

        // Secret env hint keys must be stripped on init AND on post-init mutation during encoding.
        var handoffReq = M4HandoffWorktreeRequest(
            repoRoot: "/repo", targetNode: "dev-linux-01", envHintKeys: ["NODE_ENV", "SECRET_TOKEN", "GOFLAGS=bad"], suspendLocal: true
        )
        XCTAssertEqual(handoffReq.envHintKeys, ["NODE_ENV"])
        handoffReq.envHintKeys = ["NODE_ENV", "API_KEY", "PASSWORD=1"]
        let encodedHandoff = try JSONSerialization.jsonObject(with: JSONEncoder().encode(handoffReq)) as? [String: Any]
        XCTAssertEqual(encodedHandoff?["envHintKeys"] as? [String], ["NODE_ENV"])
        let handoff = try await client.handoffWorktree(handoffReq, timeout: 2)
        XCTAssertTrue(handoff.handoff.localSuspended)

        let bots = try await client.listAIOpsBots(timeout: 2)
        XCTAssertEqual(bots.bots.count, 1)
        let saved = try await client.saveAIOpsBot(AIOpsBotConfig(id: "bot-1", name: "Mem", triggerKind: .cron, cronExpression: "*/15 * * * *", outboundChannel: .feishu), timeout: 2)
        XCTAssertEqual(saved.bot.outboundChannel, .feishu)
        let triage = try await client.triggerAIOpsTriage(M4TriggerAIOpsTriageRequest(nodeId: "dev-linux-01", metricKind: "memory", commands: ["free -h"], allowReadOnlyTriageAgent: true), timeout: 2)
        XCTAssertFalse(triage.deduplicated)
        XCTAssertEqual(triage.card?.suggestedFixCommands.first?.requiresEd25519Approval, true)
        XCTAssertEqual(recorded.lines.first, meshHelloRequest)
        XCTAssertEqual(recorded.lines.count, 14)
    }

    func testGateConflictAndPolicyForbiddenErrorsPropagateStatusCodes() async throws {
        let recorded = M4RecordedRequests()
        let client = makeMockClient(recorded: recorded) { line, _ in
            if line.hasPrefix("POST /v1/gates/resolve") {
                return (409, #"{"error":"gate already resolved"}"#)
            }
            return (403, #"{"error":"allowReadOnlyTriageAgent disabled"}"#)
        }
        do {
            _ = try await client.resolveDecisionGate(M4ResolveDecisionGateRequest(gateId: "g1", allow: true), timeout: 2)
            XCTFail("Expected 409 apiError")
        } catch let MeshIPCError.apiError(code, _) {
            XCTAssertEqual(code, 409)
        }
        do {
            _ = try await client.triggerAIOpsTriage(M4TriggerAIOpsTriageRequest(nodeId: "n1", metricKind: "cpu", allowReadOnlyTriageAgent: false), timeout: 2)
            XCTFail("Expected 403 apiError")
        } catch let MeshIPCError.apiError(code, _) {
            XCTAssertEqual(code, 403)
        }
    }

    private func makeMockClient(
        recorded: M4RecordedRequests,
        handler: @escaping @Sendable (String, String) -> (Int, String)
    ) -> MeshIPCClient {
        MeshIPCClient(connectionProvider: { _ in
            var fds: [Int32] = [-1, -1]
            guard Darwin.socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else {
                throw MeshIPCError.daemonUnavailable
            }
            let (clientFD, serverFD) = (fds[0], fds[1])
            DispatchQueue.global(qos: .userInitiated).async {
                defer { Darwin.close(serverFD) }
                var yes: Int32 = 1
                _ = setsockopt(serverFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
                var buf = [UInt8](repeating: 0, count: 16_384)
                let n = Darwin.read(serverFD, &buf, buf.count)
                let raw = n > 0 ? String(decoding: buf[0..<n], as: UTF8.self) : ""
                let line = raw.components(separatedBy: "\r\n").first ?? ""
                recorded.append(line)
                checkMeshProtocol(raw)
                let (status, body) = line == meshHelloRequest ? (200, meshHelloBody) : handler(line, raw)
                let bodyData = Data(body.utf8)
                let wire = Array("HTTP/1.1 \(status) OK\r\nAirTTY-Instance: mesh-fixture\r\nContent-Type: application/json\r\nContent-Length: \(bodyData.count)\r\nConnection: close\r\n\r\n\(body)".utf8)
                wire.withUnsafeBytes { ptr in
                    if let base = ptr.baseAddress { _ = Darwin.write(serverFD, base, ptr.count) }
                }
            }
            return clientFD
        })
    }
}

private final class M4RecordedRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    var lines: [String] { lock.withLock { storage } }
    func append(_ line: String) { lock.withLock { storage.append(line) } }
}
#endif
