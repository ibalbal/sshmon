import CryptoKit
import Darwin
import Foundation
import SSHMonCore
import SSHMonSSHMac

/// Primary destinations inside the M4 Orchestration, Handoff & Read-Only AIOps sheet.
enum OrchestrationDestination: String, CaseIterable, Identifiable, Equatable, Sendable {
    case dagCanvas
    case aiopsBots
    case triggers
    case nodeScoring

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dagCanvas: return "DAG 编排"
        case .aiopsBots: return "AIOps Bot"
        case .triggers: return "定时 / Webhook"
        case .nodeScoring: return "节点评分"
        }
    }

    var symbolName: String {
        switch self {
        case .dagCanvas: return "point.3.connected.trianglepath.dotted"
        case .aiopsBots: return "stethoscope"
        case .triggers: return "clock.arrow.circlepath"
        case .nodeScoring: return "gauge.with.dots.needle.67percent"
        }
    }
}

/// Pending Ed25519 approval record before an AIOps remediation command may ever be pasted to a terminal.
/// `sanitizedCommand` guarantees preview == signed == pasted (zero raw ANSI/control/bidi chars).
struct PendingAIOpsFixApproval: Identifiable, Equatable, Sendable {
    let id: String
    let cardId: String
    let nodeId: String
    let suggestion: AIOpsFixSuggestion
    let sanitizedCommand: String
    let canonicalPayload: String
    let createdAtUnixMs: Int64
    var signature: String?
    var boundWriteTarget: TerminalWriteTarget? = nil
}

/// Injectable async transport adapter backing `OrchestrationWorkbenchStore`.
struct OrchestrationBackend: Sendable {
    var isDemo: Bool
    var isMASBuild: Bool
    var listRuns: @Sendable () async throws -> [DAGRunRecord]
    var cancelRun: @Sendable (_ runID: String) async throws -> DAGRunRecord
    var resolveDecisionGate: @Sendable (_ request: M4ResolveDecisionGateRequest) async throws -> DecisionGateRecord
    var signPayload: @Sendable (_ data: Data) async throws -> (actorDeviceId: String, signatureBase64URL: String)
    var scoreNodes: @Sendable (_ requireGpu: Bool, _ candidates: [NodeScoreInput]) async throws -> [NodeScoreResult]
    var prepareHandoff: @Sendable (_ request: M4HandoffWorktreeRequest) async throws -> HandoffPackage
    var listAIOpsBots: @Sendable () async throws -> M4ListAIOpsBotsResponse
    var saveAIOpsBot: @Sendable (_ bot: AIOpsBotConfig) async throws -> AIOpsBotConfig
    var triggerAIOpsTriage: @Sendable (_ request: M4TriggerAIOpsTriageRequest) async throws -> M4TriggerAIOpsTriageResponse

    static var defaultIsMASBuild: Bool {
        #if SSHMON_MAS
        return true
        #else
        return false
        #endif
    }

    static let maxIdentityFileBytes = 64 * 1024

    /// Loads the daemon's registered 64-byte Ed25519 key & `nodeId` from `identity.json`
    /// using `O_RDONLY | O_NOFOLLOW | O_CLOEXEC`, `fstat` regular-file verification, and a `<= 64 KiB` cap
    /// (matching Go `mesh/netd` `persistedIdentity` byte-for-byte); fails closed with `401` on any defect.
    static func loadRegisteredEd25519Identity(stateDirectory: URL?) throws -> (nodeId: String, key: Curve25519.Signing.PrivateKey) {
        guard let dir = stateDirectory else {
            throw MeshIPCError.apiError(statusCode: 401, message: "未找到本机 Ed25519 节点身份目录。")
        }
        let fileURL = dir.appendingPathComponent("identity.json")
        let data = try readRegularFileNoFollow(path: fileURL.path, maxBytes: maxIdentityFileBytes)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let nodeId = (json["nodeId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !nodeId.isEmpty,
              let rawB64 = json["privateKey"] as? String,
              let rawBytes = decodeBase64Flexible(rawB64),
              rawBytes.count == 64 || rawBytes.count == 32 else {
            throw MeshIPCError.apiError(statusCode: 401, message: "未找到有效的已注册 Ed25519 密钥 (identity.json)，请先登录组网节点。")
        }
        let key: Curve25519.Signing.PrivateKey
        do {
            key = try Curve25519.Signing.PrivateKey(rawRepresentation: rawBytes.prefix(32))
        } catch {
            throw MeshIPCError.apiError(statusCode: 401, message: "本机 Ed25519 私钥初始化失败。")
        }
        if rawBytes.count == 64, key.publicKey.rawRepresentation != rawBytes.suffix(32) {
            throw MeshIPCError.apiError(statusCode: 401, message: "本机 Ed25519 公私钥校验不匹配。")
        }
        if let rawPub = json["publicKey"] as? String {
            let trimmedPub = rawPub.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedPub.isEmpty {
                guard let pubBytes = decodeBase64Flexible(trimmedPub),
                      pubBytes.count == 32,
                      pubBytes == key.publicKey.rawRepresentation else {
                    throw MeshIPCError.apiError(statusCode: 401, message: "本机 Ed25519 identity.json publicKey 校验不匹配。")
                }
            }
        } else if let otherPub = json["publicKey"], !(otherPub is NSNull) {
            throw MeshIPCError.apiError(statusCode: 401, message: "本机 Ed25519 identity.json publicKey 字段类型无效。")
        }
        return (nodeId, key)
    }

    /// Reads a regular file atomically without following symlinks (`O_NOFOLLOW`) and bounded to `maxBytes`.
    static func readRegularFileNoFollow(path: String, maxBytes: Int) throws -> Data {
        let fd = Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            if err == ELOOP {
                throw MeshIPCError.apiError(statusCode: 401, message: "拒绝从符号链接读取 identity.json。")
            }
            if err == ENOENT {
                throw MeshIPCError.apiError(statusCode: 401, message: "未找到已注册的本机 Ed25519 密钥 (identity.json)，请先登录组网节点。")
            }
            throw MeshIPCError.apiError(statusCode: 401, message: "无法安全读取 identity.json (errno=\(err))。")
        }
        defer { _ = Darwin.close(fd) }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            throw MeshIPCError.apiError(statusCode: 401, message: "无法校验 identity.json 文件属性。")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw MeshIPCError.apiError(statusCode: 401, message: "拒绝读取非常规文件类型的 identity.json。")
        }
        guard st.st_size >= 0 && st.st_size <= Int64(maxBytes) else {
            throw MeshIPCError.apiError(statusCode: 401, message: "identity.json 超出 64 KiB 安全大小上限。")
        }

        var output = Data()
        output.reserveCapacity(min(Int(st.st_size), maxBytes))
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = Darwin.read(fd, &buffer, buffer.count)
            if count > 0 {
                if output.count + count > maxBytes {
                    throw MeshIPCError.apiError(statusCode: 401, message: "identity.json 超出 64 KiB 安全大小上限。")
                }
                output.append(contentsOf: buffer[0..<count])
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw MeshIPCError.apiError(statusCode: 401, message: "读取 identity.json 失败 (errno=\(errno))。")
            }
        }
        return output
    }

    private static func decodeBase64Flexible(_ value: String) -> Data? {
        var normalized = value.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = normalized.count % 4
        if rem > 0 { normalized += String(repeating: "=", count: 4 - rem) }
        return Data(base64Encoded: normalized)
    }

    static func signEd25519(_ data: Data, key: Curve25519.Signing.PrivateKey, deviceId: String) throws -> (String, String) {
        let sig = try key.signature(for: data)
        let b64url = sig.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return (deviceId, b64url)
    }

    static func signEphemeralEd25519(_ data: Data, deviceId: String) throws -> (String, String) {
        try signEd25519(data, key: Curve25519.Signing.PrivateKey(), deviceId: deviceId)
    }

    static func live(
        client: MeshIPCClient,
        fallbackDeviceId: String = "mac-local",
        stateDirectory: URL? = nil
    ) -> OrchestrationBackend {
        OrchestrationBackend(
            isDemo: false,
            isMASBuild: defaultIsMASBuild,
            listRuns: { try await client.listRuns().runs },
            cancelRun: { try await client.cancelRun(runID: $0).run },
            resolveDecisionGate: { try await client.resolveDecisionGate($0).gate },
            signPayload: { data in
                let (nodeId, key) = try loadRegisteredEd25519Identity(stateDirectory: stateDirectory)
                return try signEd25519(data, key: key, deviceId: nodeId.isEmpty ? fallbackDeviceId : nodeId)
            },
            scoreNodes: { requireGpu, candidates in
                if candidates.isEmpty {
                    return try await client.scoreNodesQuery(requireGpu: requireGpu).ranked
                }
                return try await client.scoreNodes(M4ScoreNodesRequest(requireGpu: requireGpu, candidates: candidates)).ranked
            },
            prepareHandoff: { try await client.handoffWorktree($0).handoff },
            listAIOpsBots: { try await client.listAIOpsBots() },
            saveAIOpsBot: { try await client.saveAIOpsBot($0).bot },
            triggerAIOpsTriage: { try await client.triggerAIOpsTriage($0) }
        )
    }

    static func demo(nowProvider: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }) -> OrchestrationBackend {
        OrchestrationBackend(
            isDemo: true,
            isMASBuild: defaultIsMASBuild,
            listRuns: { OrchestrationDemoFixtures.makeRuns(nowMs: nowProvider()) },
            cancelRun: { runID in
                let now = nowProvider()
                return DAGRunRecord(id: runID, goal: "", status: .canceled, createdAtUnixMs: now, updatedAtUnixMs: now)
            },
            resolveDecisionGate: { req in
                let now = req.decidedAtUnixMs ?? nowProvider()
                return DecisionGateRecord(
                    id: req.gateId, runId: "run-m4-release", nodeId: "n-staging-migrate",
                    question: "", nonce: "nonce-demo-m4-7a91c2",
                    status: req.allow ? .approved : .rejected,
                    selectedOption: req.selectedOption, reason: req.reason,
                    createdAtUnixMs: now - 180_000, expiresAtUnixMs: now + 1_620_000,
                    decidedAtUnixMs: now, actorDeviceId: req.actorDeviceId,
                    decisionSignature: req.decisionSignature
                )
            },
            signPayload: { data in try signEphemeralEd25519(data, deviceId: "mac-demo-ed25519") },
            scoreNodes: { requireGpu, candidates in NodeDispatchScorer.rank(candidates, requireGpu: requireGpu) },
            prepareHandoff: { req in
                let now = nowProvider()
                let safeHints = HandoffEnvHintAllowlist.filterSafeKeys(req.envHintKeys ?? [])
                return HandoffPackage(
                    id: "hoff-\(now % 100_000)",
                    sourceNode: "This Mac",
                    targetNode: req.targetNode,
                    tempBranch: req.branch ?? "airtty/handoff-\(now % 10_000)",
                    baseCommit: "1ba73eb",
                    statusPorcelain: " M App/macOS/Workbench/WorkbenchRootView.swift",
                    patch: "--- a/demo\n+++ b/demo\n",
                    summaryRedacted: req.summary ?? "已脱敏本地上下文摘要",
                    envHints: safeHints,
                    createdAtUnixMs: now,
                    localSuspended: req.suspendLocal ?? false
                )
            },
            listAIOpsBots: {
                M4ListAIOpsBotsResponse(
                    bots: OrchestrationDemoFixtures.makeBots(),
                    incidents: OrchestrationDemoFixtures.makeIncidents(nowMs: nowProvider())
                )
            },
            saveAIOpsBot: { $0 },
            triggerAIOpsTriage: { req in
                guard req.allowReadOnlyTriageAgent else {
                    throw MeshIPCError.apiError(statusCode: 403, message: "节点自策略 AllowReadOnlyTriageAgent 未开启")
                }
                let now = nowProvider()
                let cmds = req.commands ?? ["df -h", "free -h"]
                let card = AIOpsDiagnosticCard(
                    id: "card-\(now % 1_000_000)",
                    incidentId: req.incidentId ?? "manual-\(now % 10_000)",
                    nodeId: req.nodeId,
                    metricKind: req.metricKind,
                    summaryRedacted: "已完成 \(cmds.count) 条只读命令巡检（已脱敏）：未发现致命写入异常，建议结合证据评估。",
                    evidenceLogs: cmds.map { "$ \($0) => [OK · redacted snapshot]" },
                    suspectedRootCause: "阶段性缓存膨胀与后台重试堆积（置信度基于当前只读采样）。",
                    confidence: 0.78,
                    suggestedFixCommands: [
                        AIOpsFixSuggestion(
                            command: "sudo journalctl --vacuum-size=500M",
                            riskLevel: .medium,
                            rationale: "清理过期只读日志缓存，需人工 Ed25519 审批后在终端确认执行。"
                        )
                    ],
                    createdAtUnixMs: now,
                    toolRoundsUsed: min(AIOpsBotConfig.maxToolRoundsCap, max(1, cmds.count)),
                    durationMs: 3_240
                )
                let inc = AIOpsIncidentRecord(
                    id: "inc-\(now % 1_000_000)", botId: req.botId, nodeId: req.nodeId,
                    metricKind: req.metricKind, incidentId: card.incidentId, triggerKind: .alert,
                    manual: req.manual ?? true, deduplicated: false, status: "completed",
                    summaryRedacted: card.summaryRedacted, card: card, createdAtUnixMs: now
                )
                return M4TriggerAIOpsTriageResponse(deduplicated: false, incident: inc, card: card)
            }
        )
    }

    static func unavailable() -> OrchestrationBackend {
        let offline: @Sendable () -> MeshIPCError = { .daemonUnavailable }
        return OrchestrationBackend(
            isDemo: false,
            isMASBuild: defaultIsMASBuild,
            listRuns: { [] },
            cancelRun: { _ in throw offline() },
            resolveDecisionGate: { _ in throw offline() },
            signPayload: { _ in throw offline() },
            scoreNodes: { requireGpu, candidates in NodeDispatchScorer.rank(candidates, requireGpu: requireGpu) },
            prepareHandoff: { _ in throw offline() },
            listAIOpsBots: { M4ListAIOpsBotsResponse() },
            saveAIOpsBot: { _ in throw offline() },
            triggerAIOpsTriage: { _ in throw offline() }
        )
    }

    static func masSandbox() -> OrchestrationBackend {
        let blocked: @Sendable () -> MeshIPCError = {
            .apiError(statusCode: 403, message: "Mac App Store 沙盒版暂不开放本地守护进程跨机编排，请使用 Direct 版本或标准 SSH。")
        }
        return OrchestrationBackend(
            isDemo: false,
            isMASBuild: true,
            listRuns: { [] },
            cancelRun: { _ in throw blocked() },
            resolveDecisionGate: { _ in throw blocked() },
            signPayload: { _ in throw blocked() },
            scoreNodes: { requireGpu, candidates in NodeDispatchScorer.rank(candidates, requireGpu: requireGpu) },
            prepareHandoff: { _ in throw blocked() },
            listAIOpsBots: { M4ListAIOpsBotsResponse() },
            saveAIOpsBot: { _ in throw blocked() },
            triggerAIOpsTriage: { _ in throw blocked() }
        )
    }
}
