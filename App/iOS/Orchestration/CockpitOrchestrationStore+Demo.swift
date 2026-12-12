import Foundation
import SSHMonCore
import SSHMonShared

/// Telemetry-to-`NodeScoreInput` mapping and demo seed data for `CockpitOrchestrationStore`.
/// Demo data is strictly isolated to demo mode and wiped on `loginOrRegister()` / `logout()`.
@MainActor
public extension CockpitOrchestrationStore {
    private static let nominalMemBytes: Int64 = 16 * 1_024 * 1_024 * 1_024
    private static let nominalDiskBytes: Int64 = 100 * 1_024 * 1_024 * 1_024

    static func makeScoreInput(
        host: HostSnapshot,
        server: ServerDefinition?,
        peer: MeshPeerRuntimeStatus?,
        isDemoMode: Bool
    ) -> NodeScoreInput {
        let isOnline = host.status == .connected
        let cpuRatio = host.cpuPercent.map { min(1.0, max(0.0, $0 / 100.0)) } ?? (isOnline ? 0.25 : 1.0)
        let freeMemRatio = host.memoryPercent.map { min(1.0, max(0.0, 1.0 - $0 / 100.0)) } ?? 0.5
        let freeDiskRatio = host.diskPercent.map { min(1.0, max(0.0, 1.0 - $0 / 100.0)) } ?? 0.5

        let lowerName = host.name.lowercased()
        let isDemoGPU = isDemoMode && (lowerName.contains("worker") || lowerName.contains("gpu"))
        let isDemoPressure = isDemoMode && (lowerName.contains("mysql") || lowerName.contains("prod-01"))
        let tierString: String = {
            if peer != nil || server?.isPeerSelfHost == true || server?.usesPeerHostSSH == true {
                return "mesh_netd"
            }
            if isDemoMode && (lowerName.contains("worker") || lowerName.contains("prod")) {
                return "mesh_netd"
            }
            return "ssh"
        }()

        let totalMem = isDemoGPU ? nominalMemBytes * 4 : nominalMemBytes
        let freeMem = isDemoPressure
            ? Int64(Double(nominalMemBytes) * 0.09)
            : Int64((Double(totalMem) * freeMemRatio).rounded())
        let totalDisk = nominalDiskBytes
        let freeDisk = Int64((Double(totalDisk) * freeDiskRatio).rounded())
        let rttMs: Double = {
            if let rttMs = peer?.route?.rttMs, rttMs > 0 { return Double(rttMs) }
            if isDemoGPU { return 18 }
            if isDemoMode { return lowerName.contains("edge") ? 142 : 26 }
            return isOnline ? 32 : 500
        }()

        return NodeScoreInput(
            nodeId: peer?.node.id ?? host.hostID.uuidString.lowercased(),
            label: host.name,
            tier: tierString,
            online: isOnline,
            cpuLoadRatio: cpuRatio,
            freeMemBytes: isOnline ? freeMem : 0,
            totalMemBytes: totalMem,
            freeDiskBytes: isOnline ? freeDisk : 0,
            totalDiskBytes: totalDisk,
            gpuHeadroom: isDemoGPU ? 0.84 : 0.0,
            hasGpu: isDemoGPU,
            rttMs: rttMs,
            activeWorktrees: isDemoPressure ? 2 : 1,
            sustainedPressureSec: isDemoPressure ? 45 : 0
        )
    }

    func loadDemoData(now: Date = Date()) {
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)

        let gate = DecisionGateRecord(
            id: "gate-demo-canary-01",
            runId: "dag-demo-release-01",
            nodeId: "wave2-canary",
            question: "灰度发布前是否切换到 20% 流量并保留 15 分钟只读回滚窗？",
            contextRedacted: "Wave 1 构建与 128 项单测全部通过（@worker-01）；prod-01 内存持续受压（91%），建议先保留自动回滚检查点再放量。",
            options: ["20% 灰度（15m 观察）", "5% 保守放量", "暂缓至低峰"],
            nonce: "demo-gate-nonce-2026-01",
            status: .pending,
            timeoutSec: 900,
            createdAtUnixMs: nowMs - 65_000,
            expiresAtUnixMs: nowMs + 835_000
        )
        pendingGates = [gate]

        let nodes: [DAGNodeRecord] = [
            DAGNodeRecord(
                id: "wave0-spec",
                title: "契约校验与迁移检查",
                targetNode: "this-mac",
                assignedNode: "This Mac",
                agentKind: CanonicalAgentKind.claude.rawValue,
                dependsOn: [],
                status: .passed,
                workspaceId: "wt-root",
                branch: "feat/m4-dag-release",
                attempt: 1,
                summary: "SQLite v3 幂等迁移与 OpenAPI 字段校验通过。",
                diffStat: "+42/-6"
            ),
            DAGNodeRecord(
                id: "wave1-build",
                title: "Linux 后端构建",
                targetNode: "worker-01",
                assignedNode: "worker-01",
                agentKind: CanonicalAgentKind.codex.rawValue,
                dependsOn: ["wave0-spec"],
                status: .passed,
                workspaceId: "wt-build",
                parentWorkspaceId: "wt-root",
                branch: "feat/m4-dag-build",
                attempt: 1,
                summary: "go test ./... 128/128 PASS（-race 清洁）。",
                diffStat: "+184/-21"
            ),
            DAGNodeRecord(
                id: "wave1-gpu",
                title: "GPU 基准推理验证",
                targetNode: "worker-01",
                assignedNode: "worker-01",
                agentKind: CanonicalAgentKind.gemini.rawValue,
                dependsOn: ["wave0-spec"],
                status: .running,
                workspaceId: "wt-gpu",
                parentWorkspaceId: "wt-root",
                branch: "feat/m4-gpu-bench",
                requireGpu: true,
                attempt: 1,
                summary: "正在执行 P95 延迟回归基准（68%）。"
            ),
            DAGNodeRecord(
                id: "wave2-canary",
                title: "生产灰度放量门控",
                targetNode: "prod-01",
                assignedNode: "prod-01",
                agentKind: CanonicalAgentKind.claude.rawValue,
                dependsOn: ["wave1-build"],
                status: .waitingGate,
                workspaceId: "wt-canary",
                parentWorkspaceId: "wt-build",
                branch: "feat/m4-canary",
                summary: "等待 iPhone / Mac 人工 Ed25519 决策门签名。",
                gateId: gate.id
            ),
            DAGNodeRecord(
                id: "wave3-verify",
                title: "全链路健康验收",
                targetNode: "prod-01",
                assignedNode: "prod-01",
                agentKind: CanonicalAgentKind.codex.rawValue,
                dependsOn: ["wave1-gpu", "wave2-canary"],
                status: .pending,
                workspaceId: "wt-verify",
                parentWorkspaceId: "wt-canary",
                branch: "feat/m4-verify"
            ),
        ]

        let lineage: [WorktreeLineageEntry] = [
            WorktreeLineageEntry(workspaceId: "wt-root", branch: "feat/m4-dag-release", nodeId: "This Mac", label: "主干", depth: 0),
            WorktreeLineageEntry(workspaceId: "wt-build", parentWorkspaceId: "wt-root", branch: "feat/m4-dag-build", nodeId: "worker-01", label: "构建", depth: 1),
            WorktreeLineageEntry(workspaceId: "wt-gpu", parentWorkspaceId: "wt-root", branch: "feat/m4-gpu-bench", nodeId: "worker-01", label: "GPU", depth: 1),
            WorktreeLineageEntry(workspaceId: "wt-canary", parentWorkspaceId: "wt-build", branch: "feat/m4-canary", nodeId: "prod-01", label: "灰度", depth: 2),
        ]

        dagRuns = [
            DAGRunRecord(
                id: "dag-demo-release-01",
                goal: "跨机验证 M4 编排版本并执行安全灰度发布",
                strategy: .dag,
                status: .waitingGate,
                preferredNode: "worker-01",
                requireGpu: true,
                nodes: nodes,
                lineage: lineage,
                gates: [gate],
                summary: "2/5 已通过 · 1 运行中 · 1 待决策门",
                createdAtUnixMs: nowMs - 1_440_000,
                updatedAtUnixMs: nowMs - 12_000
            ),
        ]

        aiopsCards = [
            AIOpsDiagnosticCard(
                id: "aiops-demo-mem-01",
                incidentId: "inc-2026-041",
                nodeId: "prod-01",
                metricKind: "memory_pressure",
                summaryRedacted: "prod-01 内存占用持续 45s 高于 90%，nginx worker 缓冲池出现周期性上涨，尚未触发 OOM。",
                evidenceLogs: [
                    "[free -h] Mem: 15Gi total, 13.8Gi used, 1.2Gi available",
                    "[ps -ef --sort=-%mem] pid=2841 airtty-proxy rss=4.2GiB",
                    "[journalctl -u airtty-proxy -n 20 --no-pager] pool watermark 91% [REDACTED_TOKEN]",
                    "[ss -tuln] established=1842 time_wait=312",
                ],
                suspectedRootCause: "长连接断线重连高峰导致旧缓冲槽回收延迟，建议先确认活跃连接并平滑重载代理。",
                confidence: 0.87,
                suggestedFixCommands: [
                    AIOpsFixSuggestion(
                        command: "systemctl status airtty-proxy -n 20",
                        riskLevel: .low,
                        rationale: "复核服务当前内存水位与最近 20 行只读状态日志。"
                    ),
                    AIOpsFixSuggestion(
                        command: "systemctl reload airtty-proxy",
                        riskLevel: .high,
                        rationale: "平滑重载配置并释放闲置连接缓冲槽（需人工 Ed25519 审批）。"
                    ),
                ],
                createdAtUnixMs: nowMs - 180_000,
                toolRoundsUsed: 4,
                durationMs: 18_400
            ),
        ]
    }
}
