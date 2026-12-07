import Foundation
import SwiftUI
import SSHMonCore

// MARK: - Semantic DAG / AIOps Status Palette (Never Color-Only)

enum WorkbenchDAGStatusPalette {
    static func tint(for status: DAGNodeStatus) -> Color {
        switch status {
        case .running: return MonitorColor.blue
        case .waitingGate, .needsAttention: return MonitorColor.copper
        case .passed: return MonitorColor.mint
        case .failed: return MonitorColor.coral
        case .pending, .queued, .skipped: return SettingsPalette.tertiaryText
        }
    }

    static func symbol(for status: DAGNodeStatus) -> String {
        switch status {
        case .running: return "bolt.horizontal.fill"
        case .waitingGate: return "questionmark.diamond.fill"
        case .needsAttention: return "hand.raised.fill"
        case .passed: return "checkmark.circle.fill"
        case .failed: return "xmark.octagon.fill"
        case .queued: return "clock"
        case .skipped: return "forward.circle"
        case .pending: return "circle.dotted"
        }
    }

    static func label(for status: DAGNodeStatus) -> String {
        switch status {
        case .pending: return "等待中"
        case .queued: return "已排队"
        case .running: return "运行中"
        case .waitingGate: return "待拍板"
        case .passed: return "已通过"
        case .failed: return "失败"
        case .skipped: return "已跳过"
        case .needsAttention: return "需关注"
        }
    }

    static func tint(for status: DAGRunStatus) -> Color {
        switch status {
        case .running, .planning: return MonitorColor.blue
        case .waitingGate, .needsAttention: return MonitorColor.copper
        case .passed, .completed: return MonitorColor.mint
        case .failed: return MonitorColor.coral
        case .pending, .canceled: return SettingsPalette.tertiaryText
        }
    }

    static func label(for status: DAGRunStatus) -> String {
        switch status {
        case .pending: return "待启动"
        case .planning: return "规划中"
        case .running: return "执行中"
        case .waitingGate: return "等待门控"
        case .passed, .completed: return "已完成"
        case .failed: return "失败"
        case .canceled: return "已取消"
        case .needsAttention: return "需关注"
        }
    }

    static func tint(for risk: CanonicalRiskLevel) -> Color {
        switch risk {
        case .low: return MonitorColor.mint
        case .medium: return MonitorColor.copper
        case .high, .critical: return MonitorColor.coral
        }
    }

    static func label(for risk: CanonicalRiskLevel) -> String {
        switch risk {
        case .low: return "低风险"
        case .medium: return "中风险"
        case .high: return "高风险"
        case .critical: return "极高危"
        }
    }

    static func describeValidationError(_ error: AIOpsCommandValidationError) -> String {
        switch error {
        case .empty: return "请输入只读诊断命令"
        case let .tooLong(bytes, limit): return "命令超长（\(bytes)/\(limit) 字节）"
        case .forbiddenControlCharacter: return "禁止包含控制字符或换行"
        case let .forbiddenShellSyntax(token): return "已拦截 Shell 语法符号「\(token)」（禁止链式/重定向）"
        case let .commandNotAllowed(cmd): return "命令「\(cmd)」不在只读白名单内"
        case let .subcommandNotAllowed(cmd, sub): return "禁止执行「\(cmd) \(sub)」"
        case let .flagNotAllowed(cmd, flag): return "「\(cmd)」禁止参数「\(flag)」（防泄露或写入）"
        case let .invalidArgument(cmd, detail): return "「\(cmd)」参数无效：\(detail)"
        case let .lineLimitExceeded(cmd, limit): return "「\(cmd)」日志行数超过上限 \(limit)"
        case let .missingRequiredFlag(cmd, flag): return "「\(cmd)」必须携带 \(flag)"
        }
    }

    static func isSleepIdleWorktreeAction(_ action: String) -> Bool {
        action == NodePressureWarning.actionSleepIdleWorktree || action == "sleep_oldest_idle_worktree"
    }

    static func rejectReasonLabel(_ code: String) -> String {
        switch code {
        case "offline": return "离线"
        case "low_disk", "free_disk_below_2gib": return "磁盘 < 2 GB"
        case "low_memory", "free_mem_below_512mib": return "内存 < 512 MB"
        case "cpu_saturated", "cpu_load_saturated": return "CPU ≥ 98%"
        case "gpu_required": return "缺少 GPU"
        default: return code
        }
    }

    static func triggerKindLabel(_ kind: AIOpsTriggerKind) -> String {
        switch kind {
        case .cron: return "Cron 定时"
        case .webhookGitHub: return "GitHub Webhook"
        case .webhookSentry: return "Sentry Webhook"
        case .alert: return "指标告警"
        }
    }

    static func triggerKindSymbol(_ kind: AIOpsTriggerKind) -> String {
        switch kind {
        case .cron: return "clock.arrow.circlepath"
        case .webhookGitHub: return "chevron.left.forwardslash.chevron.right"
        case .webhookSentry: return "ladybug.fill"
        case .alert: return "bell.badge.fill"
        }
    }
}

// MARK: - Rich Offline Demo Fixtures (Zero Real IPs / Secrets)

enum OrchestrationDemoFixtures {
    static let defaultSoulMarkdown = """
    # SOUL.md — AirTTY Read-Only AIOps Triage Bot
    - 角色：跨机只读巡检与根因分析助手（严禁执行任何写入、重启或删除命令）。
    - 边界：单次巡检最多 8 轮工具调用、最长 90 秒；所有日志证据经服务端脱敏后展示。
    - 交付：输出结构化诊断卡（现象摘要、脱敏证据、疑似根因与置信度、需 Ed25519 审批的建议修复命令）。
    """

    static let defaultMemoryMarkdown = """
    # MEMORY.md — 已脱敏历史基线（仅作只读参考）
    - [2026-12-06] build-linux-02: cargo target 缓存增长过快时先核对 `df -h` 与 `du -sh -d 1 /var/cache`。
    - [2026-12-05] gpu-box-01: batch-worker CUDA 显存峰值 86%，常驻 RSS 4.2 GiB 属正常区间。
    - [2026-12-03] staging-arm-03: nginx reload 前务必确认人工审批与上游健康检查。
    """

    static func makeRuns(nowMs: Int64) -> [DAGRunRecord] {
        let gate = DecisionGateRecord(
            id: "gate-m4-schema-01",
            runId: "run-m4-release",
            nodeId: "n-staging-migrate",
            question: "staging-arm-03 检测到 workspace v3 索引重建预计耗时 18s，是否切换并发建索引策略？",
            contextRedacted: "表 dag_runs (42k rows) · 预估锁等待 < 400ms · [TOKEN_REDACTED] · 影响范围仅 staging",
            options: ["并发建索引 (推荐)", "沿用标准迁移", "暂停并导出执行计划"],
            nonce: "nonce-demo-m4-7a91c2",
            status: .pending,
            timeoutSec: 1_800,
            createdAtUnixMs: nowMs - 180_000,
            expiresAtUnixMs: nowMs + 1_620_000
        )

        let nodes: [DAGNodeRecord] = [
            DAGNodeRecord(
                id: "n-plan", title: "生成跨机执行计划", prompt: "分析变更并划分波次",
                targetNode: "local-mac", assignedNode: "This Mac", agentKind: "claude",
                dependsOn: [], status: .passed, workspaceId: "ws-root",
                branch: "feat/m4-dag-orch", attempt: 1,
                summary: "已拆分 5 个节点、3 个执行波次；后端测试与 GPU 评测可并行。",
                diffStat: "+48 -12", filesChanged: ["docs/plan.md"],
                startedAtUnixMs: nowMs - 600_000, finishedAtUnixMs: nowMs - 510_000
            ),
            DAGNodeRecord(
                id: "n-build-go", title: "Linux 后端构建与单测", prompt: "go test ./mesh/...",
                targetNode: "auto", assignedNode: "build-linux-02", agentKind: "codex",
                dependsOn: ["n-plan"], status: .running, workspaceId: "ws-child-go",
                parentWorkspaceId: "ws-root", branch: "feat/m4-dag-orch-go",
                verifyCmd: "go test -race ./...", attempt: 1,
                summary: "正在运行 mesh/orchestrator 竞态检测（19/24 通过）。",
                diffStat: "+312 -44", filesChanged: ["mesh/orchestrator/dag.go", "mesh/aiops/guard.go"],
                startedAtUnixMs: nowMs - 480_000
            ),
            DAGNodeRecord(
                id: "n-gpu-bench", title: "GPU 推理回归基准", prompt: "run bench suite",
                targetNode: "gpu-box-01", assignedNode: "gpu-box-01", agentKind: "gemini",
                dependsOn: ["n-plan"], status: .passed, workspaceId: "ws-child-gpu",
                parentWorkspaceId: "ws-root", branch: "feat/m4-dag-orch-gpu",
                requireGpu: true, attempt: 2,
                summary: "P95 延迟 14.2ms（第 2 次重试后通过显存回收校验）。",
                diffStat: "+96 -18", filesChanged: ["bench/eval_runner.py"],
                startedAtUnixMs: nowMs - 475_000, finishedAtUnixMs: nowMs - 210_000
            ),
            DAGNodeRecord(
                id: "n-staging-migrate", title: "Staging 索引迁移门控", prompt: "verify migration",
                targetNode: "staging-arm-03", assignedNode: "staging-arm-03", agentKind: "claude",
                dependsOn: ["n-build-go", "n-gpu-bench"], status: .waitingGate,
                workspaceId: "ws-child-stage", parentWorkspaceId: "ws-child-go",
                branch: "feat/m4-dag-orch-stage", attempt: 1,
                summary: "等待人工 Ed25519 门控确认索引构建策略。",
                gateId: gate.id, startedAtUnixMs: nowMs - 180_000
            ),
            DAGNodeRecord(
                id: "n-accept", title: "汇总 Diff 与验收报告", prompt: "generate acceptance summary",
                targetNode: "local-mac", assignedNode: "This Mac", agentKind: "agy",
                dependsOn: ["n-staging-migrate"], status: .pending,
                workspaceId: "ws-accept", parentWorkspaceId: "ws-child-stage",
                branch: "feat/m4-dag-orch", attempt: 0,
                summary: "等待上游迁移门控完成后自动聚合脱敏报告。"
            ),
        ]

        let lineage: [WorktreeLineageEntry] = [
            WorktreeLineageEntry(workspaceId: "ws-root", branch: "feat/m4-dag-orch", nodeId: "This Mac", label: "主工作树", depth: 0),
            WorktreeLineageEntry(workspaceId: "ws-child-go", parentWorkspaceId: "ws-root", branch: "feat/m4-dag-orch-go", nodeId: "build-linux-02", label: "Go 构建子树", depth: 1),
            WorktreeLineageEntry(workspaceId: "ws-child-gpu", parentWorkspaceId: "ws-root", branch: "feat/m4-dag-orch-gpu", nodeId: "gpu-box-01", label: "GPU 基准子树", depth: 1),
            WorktreeLineageEntry(workspaceId: "ws-child-stage", parentWorkspaceId: "ws-child-go", branch: "feat/m4-dag-orch-stage", nodeId: "staging-arm-03", label: "Staging 验证", depth: 2),
        ]

        let primary = DAGRunRecord(
            id: "run-m4-release",
            goal: "跨机并行构建 AirTTY M4 编排引擎、执行 GPU 回归并完成 Staging 迁移验收",
            strategy: .dag,
            status: .waitingGate,
            preferredNode: "auto",
            requireGpu: false,
            maxRetries: 3,
            maxRunMinutes: 45,
            nodes: nodes,
            lineage: lineage,
            gates: [gate],
            summary: "2/5 已通过 · 1 运行中 · 1 等待门控",
            createdAtUnixMs: nowMs - 600_000,
            updatedAtUnixMs: nowMs - 15_000
        )

        let completed = DAGRunRecord(
            id: "run-m4-hotfix",
            goal: "双机验证 SFTP 断点续传与 SSH 密钥重连回归",
            strategy: .race,
            status: .completed,
            nodes: [
                DAGNodeRecord(id: "h-a", title: "This Mac 方案 A", assignedNode: "This Mac", agentKind: "claude", status: .passed, diffStat: "+32 -9"),
                DAGNodeRecord(id: "h-b", title: "build-linux-02 方案 B", assignedNode: "build-linux-02", agentKind: "codex", status: .passed, diffStat: "+27 -11"),
                DAGNodeRecord(id: "h-verify", title: "交叉单测验收", assignedNode: "This Mac", agentKind: "agy", dependsOn: ["h-a", "h-b"], status: .passed, diffStat: "+54 -0"),
            ],
            summary: "3/3 全部通过",
            createdAtUnixMs: nowMs - 7_200_000,
            updatedAtUnixMs: nowMs - 5_400_000
        )
        return [primary, completed]
    }

    static func makeNodeInputs() -> [NodeScoreInput] {
        let gib: Int64 = 1_024 * 1_024 * 1_024
        return [
            NodeScoreInput(
                nodeId: "build-linux-02", label: "build-linux-02", tier: "mesh_netd", online: true,
                cpuLoadRatio: 0.22, freeMemBytes: 24 * gib, totalMemBytes: 32 * gib,
                freeDiskBytes: 180 * gib, totalDiskBytes: 256 * gib,
                gpuHeadroom: 0, hasGpu: false, rttMs: 14, activeWorktrees: 1, sustainedPressureSec: 0
            ),
            NodeScoreInput(
                nodeId: "gpu-box-01", label: "gpu-box-01", tier: "mesh_netd", online: true,
                cpuLoadRatio: 0.34, freeMemBytes: 42 * gib, totalMemBytes: 64 * gib,
                freeDiskBytes: 320 * gib, totalDiskBytes: 512 * gib,
                gpuHeadroom: 0.86, hasGpu: true, rttMs: 28, activeWorktrees: 1, sustainedPressureSec: 0
            ),
            NodeScoreInput(
                nodeId: "staging-arm-03", label: "staging-arm-03", tier: "mesh_netd", online: true,
                cpuLoadRatio: 0.71, freeMemBytes: 1 * gib, totalMemBytes: 8 * gib,
                freeDiskBytes: 4 * gib, totalDiskBytes: 64 * gib,
                gpuHeadroom: 0, hasGpu: false, rttMs: 46, activeWorktrees: 3, sustainedPressureSec: 45
            ),
            NodeScoreInput(
                nodeId: "archive-edge-04", label: "archive-edge-04", tier: "ssh", online: true,
                cpuLoadRatio: 0.40, freeMemBytes: 2 * gib, totalMemBytes: 8 * gib,
                freeDiskBytes: 1 * gib, totalDiskBytes: 32 * gib,
                gpuHeadroom: 0, hasGpu: false, rttMs: 92, activeWorktrees: 0, sustainedPressureSec: 0
            ),
        ]
    }

    static func makeBots() -> [AIOpsBotConfig] {
        [
            AIOpsBotConfig(
                id: "bot-alert-triage", name: "磁盘与内存异常巡检", enabled: true,
                autoTriggerEnabled: false, triggerKind: .alert, outboundChannel: .feishu,
                triageCooldownSec: 1_800, dailyBudget: 10, maxToolRounds: 8, maxDurationSec: 90,
                soulSummary: "仅调用 df / du / free / ps aux / journalctl 只读诊断", memoryEntriesCount: 12
            ),
            AIOpsBotConfig(
                id: "bot-cron-nightly", name: "每日凌晨健康巡检", enabled: true,
                autoTriggerEnabled: false, triggerKind: .cron, cronExpression: "0 3 * * *",
                outboundChannel: .slack, triageCooldownSec: 1_800, dailyBudget: 6,
                soulSummary: "检查 systemd 异常单元与磁盘水位趋势", memoryEntriesCount: 8
            ),
            AIOpsBotConfig(
                id: "bot-gh-ci", name: "GitHub CI 失败归因", enabled: true,
                autoTriggerEnabled: false, triggerKind: .webhookGitHub, outboundChannel: .generic,
                triageCooldownSec: 1_800, dailyBudget: 12,
                soulSummary: "拉取脱敏构建日志摘要，提出建议命令", memoryEntriesCount: 5
            ),
            AIOpsBotConfig(
                id: "bot-sentry-spike", name: "Sentry 报错突增排查", enabled: false,
                autoTriggerEnabled: false, triggerKind: .webhookSentry, outboundChannel: .dingtalk,
                triageCooldownSec: 1_800, dailyBudget: 8,
                soulSummary: "关联最近容器日志与端口连接数", memoryEntriesCount: 3
            ),
        ]
    }

    static func makeIncidents(nowMs: Int64) -> [AIOpsIncidentRecord] {
        let card = AIOpsDiagnosticCard(
            id: "card-demo-disk-01",
            incidentId: "inc-2026-0412",
            nodeId: "staging-arm-03",
            metricKind: "disk_pressure",
            summaryRedacted: "根分区可用空间降至 4.0 GiB (6.2%)，主要增长来自 /var/log/journal 与构建缓存目录，未发现活跃 OOM。",
            evidenceLogs: [
                "df -h / => /dev/vda1 64G 60G 4.0G 94% /",
                "du -sh -d 1 /var/log => 2.8G /var/log/journal",
                "journalctl -n 20 --no-pager => worker-sync retry_token=[REDACTED] backoff=30s",
                "ps aux --sort=-%mem => pid 4128 worker-sync RSS 1.4G"
            ],
            suspectedRootCause: "worker-sync 重试退避日志未轮转导致 systemd-journald 占用 2.8 GiB，叠加旧构建产物占满根分区。",
            confidence: 0.84,
            suggestedFixCommands: [
                AIOpsFixSuggestion(
                    command: "sudo journalctl --vacuum-size=500M",
                    riskLevel: .medium,
                    rationale: "裁剪历史 journal 日志至 500 MiB，预计立即释放 ~2.3 GiB。"
                ),
                AIOpsFixSuggestion(
                    command: "sudo systemctl restart worker-sync",
                    riskLevel: .high,
                    rationale: "重启异常重试的 worker-sync 服务，需先确认当前无正在写入的迁移任务。"
                ),
            ],
            createdAtUnixMs: nowMs - 420_000,
            toolRoundsUsed: 4,
            durationMs: 11_420
        )
        return [
            AIOpsIncidentRecord(
                id: "inc-rec-01", botId: "bot-alert-triage", nodeId: "staging-arm-03",
                metricKind: "disk_pressure", incidentId: "inc-2026-0412", triggerKind: .alert,
                manual: true, deduplicated: false, status: "completed",
                summaryRedacted: card.summaryRedacted, card: card, createdAtUnixMs: nowMs - 420_000
            ),
        ]
    }
}
