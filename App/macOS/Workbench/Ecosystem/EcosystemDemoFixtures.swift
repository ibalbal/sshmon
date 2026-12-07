import Foundation
import SSHMonCore

/// Offline, redacted demo fixtures for M5 Structured Transcript Timeline, Hardened Sandbox Planner,
/// Team Governance RBAC, SHA-256 hash-chained audit logs, Multi-Region Relays, and Share Collab policies.
enum EcosystemDemoFixtures {
    static let coreTeamID = "team-airtty-core"
    static let stagingTeamID = "team-staging-ops"
    static let defaultDemoWorkspacePath = "/Users/dev/workspace/airtty"
    static let defaultDemoShareIDs = ["share-demo-staging", "share-demo-prod"]

    // MARK: - Transports & Structured Transcript (Protocol v1)

    static func makeTransports() -> AgentTransportsResponse {
        AgentTransportsResponse(
            protocolVersion: CanonicalAgentProtocolVersion.current,
            defaultMode: AgentTransportKind.ptyHook.rawValue,
            transports: [
                AgentTransportCapability(
                    adapterId: "pty_hook",
                    transport: AgentTransportKind.ptyHook.rawValue,
                    command: ["zsh", "-l"],
                    available: true,
                    readOnlyTimelineSupported: false,
                    blockingApprovalSupported: true,
                    notes: "默认零侵入原生 PTY + Hook 模式"
                ),
                AgentTransportCapability(
                    adapterId: "acp_agent",
                    transport: AgentTransportKind.acp.rawValue,
                    command: ["agy", "--acp"],
                    available: true,
                    readOnlyTimelineSupported: true,
                    blockingApprovalSupported: true,
                    notes: "ACP 结构化只读事件流（不替代 PTY 主画布）"
                ),
                AgentTransportCapability(
                    adapterId: "codex_rpc",
                    transport: AgentTransportKind.codexAppServer.rawValue,
                    command: ["codex", "app-server"],
                    available: true,
                    readOnlyTimelineSupported: true,
                    blockingApprovalSupported: true,
                    notes: "Codex app-server JSON-RPC 伴生时间线"
                ),
                AgentTransportCapability(
                    adapterId: "claude_stream",
                    transport: AgentTransportKind.claudeStreamJSON.rawValue,
                    command: ["claude", "--output-format", "stream-json"],
                    available: true,
                    readOnlyTimelineSupported: true,
                    blockingApprovalSupported: true,
                    notes: "Claude stream-json 脱敏事件镜像"
                ),
            ]
        )
    }

    static func makeTranscriptResponse(sessionId: String, nowMs: Int64) -> StructuredTranscriptResponse {
        let sid = sessionId.isEmpty ? "session-demo-m5" : sessionId
        let entries: [StructuredTranscriptEntry] = [
            StructuredTranscriptEntry(
                seq: 1, sessionId: sid, nodeId: "local-mac", adapterId: "claude_stream",
                kind: .turnStart, title: "Turn #14 · 排查 relay TLS 握手超时",
                bodyRedacted: "已接入只读结构化镜像，原生终端仍为唯一交互入口。",
                status: "running", occurredAtUnixMs: nowMs - 290_000
            ),
            StructuredTranscriptEntry(
                seq: 2, sessionId: sid, nodeId: "local-mac", adapterId: "claude_stream",
                kind: .thoughtSummary, title: "分析握手耗时与区域回退路径",
                bodyRedacted: "对比 ap-northeast-1 (28ms) 与 eu-central-1 (184ms) 的探测样本，优先检查 keepalive 超时与权重排序。",
                status: "ok", occurredAtUnixMs: nowMs - 265_000
            ),
            StructuredTranscriptEntry(
                seq: 3, sessionId: sid, nodeId: "local-mac", adapterId: "claude_stream",
                kind: .toolCall, title: "读取中继健康检查日志",
                bodyRedacted: "go test ./mesh/server -run TestRelayRegionsRecommended -count=1",
                toolName: "Bash", status: "running", occurredAtUnixMs: nowMs - 240_000
            ),
            StructuredTranscriptEntry(
                seq: 4, sessionId: sid, nodeId: "local-mac", adapterId: "claude_stream",
                kind: .toolResult, title: "Bash 执行完成 (exit 0)",
                bodyRedacted: "ok  sshmon/mesh/server  0.412s\nAuthorization: Bearer [REDACTED]\n推荐首选区域: ap-northeast-1 (healthy, weight=120)",
                toolName: "Bash", status: "ok", occurredAtUnixMs: nowMs - 210_000
            ),
            StructuredTranscriptEntry(
                seq: 5, sessionId: sid, nodeId: "local-mac", adapterId: "claude_stream",
                kind: .approval, title: "Tier B 审批已放行 · Edit",
                bodyRedacted: "目标文件: mesh/server/relay_regions.go（操作人: @lin · Ed25519 本地签名确认）",
                toolName: "Edit", status: "approved", occurredAtUnixMs: nowMs - 160_000
            ),
            StructuredTranscriptEntry(
                seq: 6, sessionId: sid, nodeId: "local-mac", adapterId: "claude_stream",
                kind: .error, title: "eu-central-1 探针短暂超时",
                bodyRedacted: "dial tcp 203.0.113.44:443: i/o timeout — 已自动降级并从首选列表后移。",
                toolName: "RelayProbe", status: "warn", occurredAtUnixMs: nowMs - 115_000
            ),
            StructuredTranscriptEntry(
                seq: 7, sessionId: sid, nodeId: "local-mac", adapterId: "claude_stream",
                kind: .assistantText, title: "诊断结论摘要",
                bodyRedacted: "已确认东京节点健康且延迟最低（28ms）；法兰克福节点因探针超时被标记为降级，建议维持自动排序。",
                status: "ok", occurredAtUnixMs: nowMs - 70_000
            ),
            StructuredTranscriptEntry(
                seq: 8, sessionId: sid, nodeId: "local-mac", adapterId: "claude_stream",
                kind: .turnStop, title: "Turn #14 完成",
                bodyRedacted: "共记录 2 次工具调用、1 次审批放行、1 条探针告警。",
                status: "completed", occurredAtUnixMs: nowMs - 45_000
            ),
        ]
        return StructuredTranscriptResponse(
            sessionId: sid,
            transport: AgentTransportKind.claudeStreamJSON.rawValue,
            nextSeq: 9,
            truncated: true,
            entries: entries
        )
    }

    // MARK: - Hardened Sandbox Backends & Plans

    static func makeSandboxBackends() -> [SandboxBackendStatus] {
        [
            SandboxBackendStatus(
                kind: .docker,
                displayName: "Docker",
                available: true,
                binaryPath: "/usr/local/bin/docker",
                version: "27.4.1",
                reason: "支持 --cap-drop=ALL 与 --read-only 加固参数"
            ),
            SandboxBackendStatus(
                kind: .devcontainer,
                displayName: "Devcontainer",
                available: true,
                binaryPath: "/opt/homebrew/bin/devcontainer",
                version: "0.72.0",
                reason: "自动解析 .devcontainer/devcontainer.json 并仅提取 envKeys"
            ),
            SandboxBackendStatus(
                kind: .appleVZ,
                displayName: "Apple VZ",
                available: false,
                binaryPath: "",
                version: "",
                reason: "未检测到已签名的本地 Linux 内核镜像（需 Direct 完整版配置）"
            ),
        ]
    }

    /// Demo audit report illustrating blocked `--privileged` and `docker.sock` escape attempts.
    static func makeBlockedGuardrailSample(workspacePath: String = defaultDemoWorkspacePath) -> SandboxPlanReport {
        SandboxPlanReport(
            backend: .devcontainer,
            allowed: false,
            image: "ghcr.io/airtty/dev-sandbox:go1.24-bookworm",
            workspacePath: workspacePath,
            workspaceMount: "\(workspacePath):/workspace:rw",
            hardenedArgs: [
                "--cap-drop=ALL",
                "--security-opt=no-new-privileges",
                "--read-only",
                "--network=none",
                "--cpus=2",
                "--memory=2048m",
                "--pids-limit=256",
                "--tmpfs=/tmp:rw,noexec,nosuid,size=256m",
            ],
            devcontainer: DevcontainerSummary(
                name: "airtty-monorepo-legacy",
                image: "ghcr.io/airtty/dev-sandbox:go1.24-bookworm",
                workspaceFolder: "/workspace",
                remoteUser: "vscode",
                forwardPorts: [8090],
                envKeys: ["NODE_ENV", "GOFLAGS", "CI", "AIRTTY_PROFILE"]
            ),
            findings: [
                SandboxGuardrailFinding(
                    severity: .block,
                    code: "PRIVILEGED_MODE_BLOCKED",
                    message: ".devcontainer.json 的 runArgs 包含 --privileged，已按零信任策略强制拦截。"
                ),
                SandboxGuardrailFinding(
                    severity: .block,
                    code: "DOCKER_SOCK_MOUNT_BLOCKED",
                    message: "检测到挂载 /var/run/docker.sock，存在宿主机容器逃逸风险，已拦截。"
                ),
                SandboxGuardrailFinding(
                    severity: .warn,
                    code: "PORT_FORWARD_REVIEW",
                    message: "声明了端口转发 [8090]，建议仅绑定 127.0.0.1 回环接口。"
                ),
                SandboxGuardrailFinding(
                    severity: .info,
                    code: "HARDENED_DEFAULTS_READY",
                    message: "已注入 --cap-drop=ALL、no-new-privileges、只读根文件系统与 PID 上限。"
                ),
            ]
        )
    }

    static func makeSandboxPlan(for request: SandboxPlanRequest) -> SandboxPlanReport {
        let resolvedImage = request.image.isEmpty ? "ghcr.io/airtty/dev-sandbox:go1.24-bookworm" : request.image
        var args = [
            "--cap-drop=ALL",
            "--security-opt=no-new-privileges",
            "--network=\(request.networkMode)",
            "--cpus=\(request.cpus)",
            "--memory=\(request.memoryMiB)m",
            "--pids-limit=\(request.pidsLimit)",
        ]
        if request.readOnlyRoot {
            args.insert("--read-only", at: 2)
            args.append("--tmpfs=/tmp:rw,noexec,nosuid,size=256m")
        }
        var findings: [SandboxGuardrailFinding] = [
            SandboxGuardrailFinding(
                severity: .info,
                code: "CAPS_DROPPED",
                message: "已强制移除全部 Linux Capabilities (--cap-drop=ALL) 并启用 no-new-privileges。"
            ),
        ]
        if !request.readOnlyRoot {
            findings.append(SandboxGuardrailFinding(
                severity: .warn,
                code: "WRITABLE_ROOTFS",
                message: "已关闭只读根文件系统，建议仅在安装临时工具链时放开。"
            ))
        }
        if request.networkMode == "bridge" {
            findings.append(SandboxGuardrailFinding(
                severity: .warn,
                code: "NETWORK_BRIDGE_ENABLED",
                message: "容器可经 bridge 发起出站连接；高敏仓库建议切换为 none 断网隔离。"
            ))
        }
        var allowed = true
        if request.backend == .appleVZ {
            allowed = false
            findings.insert(SandboxGuardrailFinding(
                severity: .block,
                code: "BACKEND_UNAVAILABLE",
                message: "Apple VZ 本地虚拟机镜像尚未就绪，无法执行启动计划。"
            ), at: 0)
        }
        let devcontainer = request.backend == .devcontainer ? DevcontainerSummary(
            name: "airtty-hardened-dev",
            image: resolvedImage,
            workspaceFolder: "/workspace",
            remoteUser: "vscode",
            forwardPorts: [],
            envKeys: ["NODE_ENV", "GOFLAGS", "SWIFT_BUILD_FLAGS", "AIRTTY_SANDBOX"]
        ) : nil
        return SandboxPlanReport(
            backend: request.backend,
            allowed: allowed,
            image: resolvedImage,
            workspacePath: request.workspacePath,
            workspaceMount: "\(request.workspacePath):/workspace:rw",
            hardenedArgs: args,
            devcontainer: devcontainer,
            findings: findings
        )
    }

    static func makeSandboxInstances(nowMs: Int64) -> [SandboxInstanceInfo] {
        [
            SandboxInstanceInfo(
                id: "sbx-9f4a21",
                backend: .docker,
                name: "airtty-go-verify",
                image: "ghcr.io/airtty/dev-sandbox:go1.24-bookworm",
                workspacePath: defaultDemoWorkspacePath,
                status: "running · read-only",
                createdAtUnixMs: nowMs - 1_440_000
            ),
        ]
    }

    // MARK: - Teams, RBAC, SHA-256 Hash-Chained Audit Logs, Relays & Connectors

    static func makeTeams(nowMs: Int64) -> [TeamSummary] {
        [
            TeamSummary(
                id: coreTeamID,
                name: "AirTTY Core Infra",
                slug: "airtty-core",
                myRole: .owner,
                memberCount: 5,
                createdAtUnixMs: nowMs - 86_400_000 * 42
            ),
            TeamSummary(
                id: stagingTeamID,
                name: "Staging Release Ops",
                slug: "staging-ops",
                myRole: .admin,
                memberCount: 3,
                createdAtUnixMs: nowMs - 86_400_000 * 14
            ),
        ]
    }

    static func makeMembers(teamId: String, nowMs: Int64) -> [TeamMemberRecord] {
        if teamId == stagingTeamID {
            return [
                TeamMemberRecord(id: "m-st-1", teamId: teamId, userId: "usr-kai", username: "kai", role: .owner, addedByUserId: "usr-kai", createdAtUnixMs: nowMs - 86_400_000 * 14),
                TeamMemberRecord(id: "m-st-2", teamId: teamId, userId: "usr-lin", username: "lin", role: .admin, addedByUserId: "usr-kai", createdAtUnixMs: nowMs - 86_400_000 * 10),
                TeamMemberRecord(id: "m-st-3", teamId: teamId, userId: "usr-mira", username: "mira", role: .viewer, addedByUserId: "usr-lin", createdAtUnixMs: nowMs - 86_400_000 * 3),
            ]
        }
        return [
            TeamMemberRecord(id: "m-cr-1", teamId: coreTeamID, userId: "usr-lin", username: "lin", role: .owner, addedByUserId: "usr-lin", createdAtUnixMs: nowMs - 86_400_000 * 42),
            TeamMemberRecord(id: "m-cr-2", teamId: coreTeamID, userId: "usr-chen", username: "chen", role: .admin, addedByUserId: "usr-lin", createdAtUnixMs: nowMs - 86_400_000 * 30),
            TeamMemberRecord(id: "m-cr-3", teamId: coreTeamID, userId: "usr-sora", username: "sora", role: .operator, addedByUserId: "usr-chen", createdAtUnixMs: nowMs - 86_400_000 * 18),
            TeamMemberRecord(id: "m-cr-4", teamId: coreTeamID, userId: "usr-hana", username: "hana", role: .approver, addedByUserId: "usr-lin", createdAtUnixMs: nowMs - 86_400_000 * 9),
            TeamMemberRecord(id: "m-cr-5", teamId: coreTeamID, userId: "usr-alex", username: "alex", role: .viewer, addedByUserId: "usr-chen", createdAtUnixMs: nowMs - 86_400_000 * 2),
        ]
    }

    private struct AuditSpec {
        let id: String
        let actorId: String
        let actorName: String
        let action: String
        let targetType: String
        let targetId: String
        let summary: String
        let offsetMs: Int64
    }

    /// Generates cryptographically valid SHA-256 hash-chained entries matching `AuditChainLocalVerifier`.
    static func makeAuditEntries(teamId: String, nowMs: Int64) -> [TeamAuditEntry] {
        let specs: [AuditSpec] = if teamId == stagingTeamID {
            [
                AuditSpec(id: "aud-st-1", actorId: "usr-kai", actorName: "kai", action: "team.created", targetType: "team", targetId: teamId, summary: "Created team Staging Release Ops (staging-ops)", offsetMs: 1_200_000),
                AuditSpec(id: "aud-st-2", actorId: "usr-kai", actorName: "kai", action: "member.added", targetType: "member", targetId: "m-st-2", summary: "Added @lin with role admin", offsetMs: 900_000),
                AuditSpec(id: "aud-st-3", actorId: "usr-lin", actorName: "lin", action: "share.collab_updated", targetType: "share", targetId: "share-demo-staging", summary: "Set mode=collab_approve tierA=true tierB=true tierC=false (N8 locked)", offsetMs: 240_000),
            ]
        } else {
            [
                AuditSpec(id: "aud-cr-1", actorId: "usr-lin", actorName: "lin", action: "team.created", targetType: "team", targetId: coreTeamID, summary: "Created team AirTTY Core Infra (airtty-core)", offsetMs: 3_600_000),
                AuditSpec(id: "aud-cr-2", actorId: "usr-lin", actorName: "lin", action: "member.added", targetType: "member", targetId: "m-cr-2", summary: "Added @chen with role admin", offsetMs: 2_800_000),
                AuditSpec(id: "aud-cr-3", actorId: "usr-chen", actorName: "chen", action: "member.added", targetType: "member", targetId: "m-cr-3", summary: "Added @sora with role operator (sessions only, no gate approval)", offsetMs: 1_900_000),
                AuditSpec(id: "aud-cr-4", actorId: "usr-lin", actorName: "lin", action: "connector.secret_updated", targetType: "connector", targetId: "slack", summary: "Rotated encrypted Slack webhook signing secret (read-only triage)", offsetMs: 950_000),
                AuditSpec(id: "aud-cr-5", actorId: "usr-hana", actorName: "hana", action: "approval.tier_b.granted", targetType: "session", targetId: "sess-prod-01", summary: "Approved Tier B Edit on relay_regions.go <redacted>", offsetMs: 180_000),
            ]
        }
        return buildHashChain(teamId: teamId, nowMs: nowMs, specs: specs)
    }

    private static func buildHashChain(teamId: String, nowMs: Int64, specs: [AuditSpec]) -> [TeamAuditEntry] {
        var prevHash = AuditChainLocalVerifier.genesisPrevHash
        var output: [TeamAuditEntry] = []
        output.reserveCapacity(specs.count)
        for (idx, spec) in specs.enumerated() {
            let seq = Int64(idx + 1)
            let draft = TeamAuditEntry(
                seq: seq,
                id: spec.id,
                teamId: teamId,
                actorUserId: spec.actorId,
                actorUsername: spec.actorName,
                action: spec.action,
                targetType: spec.targetType,
                targetId: spec.targetId,
                summaryRedacted: spec.summary,
                prevHash: prevHash,
                entryHash: "",
                createdAtUnixMs: nowMs - spec.offsetMs
            )
            let hash = AuditChainLocalVerifier.computeEntryHash(for: draft)
            var finalized = draft
            finalized.entryHash = hash
            output.append(finalized)
            prevHash = hash
        }
        return output
    }

    static func makeShareCollabPolicies(nowMs: Int64) -> [String: ShareCollabPolicy] {
        [
            "share-demo-staging": ShareCollabPolicy(
                shareId: "share-demo-staging",
                mode: .collabApprove,
                allowApprovalTierA: true,
                allowApprovalTierB: true,
                allowApprovalTierC: false,
                updatedAtUnixMs: nowMs - 240_000
            ),
            "share-demo-prod": ShareCollabPolicy(
                shareId: "share-demo-prod",
                mode: .readonlySpectate,
                allowApprovalTierA: false,
                allowApprovalTierB: false,
                allowApprovalTierC: false,
                updatedAtUnixMs: nowMs - 860_000
            ),
        ]
    }

    static func makeRelays(nowMs: Int64) -> [RelayRegionInfo] {
        [
            RelayRegionInfo(
                id: "rel-tyo-1", regionCode: "ap-northeast-1", displayName: "Tokyo · 东京",
                endpointUrl: "https://tyo.relay.airtty.example", udpRelayHost: "203.0.113.11", udpRelayPort: 3478,
                weight: 120, healthy: true, activeSessions: 42, rttMsHint: 28, updatedAtUnixMs: nowMs - 12_000
            ),
            RelayRegionInfo(
                id: "rel-pdx-1", regionCode: "us-west-2", displayName: "Oregon · 俄勒冈",
                endpointUrl: "https://pdx.relay.airtty.example", udpRelayHost: "198.51.100.22", udpRelayPort: 3478,
                weight: 100, healthy: true, activeSessions: 19, rttMsHint: 118, updatedAtUnixMs: nowMs - 18_000
            ),
            RelayRegionInfo(
                id: "rel-fra-1", regionCode: "eu-central-1", displayName: "Frankfurt · 法兰克福",
                endpointUrl: "https://fra.relay.airtty.example", udpRelayHost: "203.0.113.44", udpRelayPort: 3478,
                weight: 80, healthy: false, activeSessions: 3, rttMsHint: 184, updatedAtUnixMs: nowMs - 65_000
            ),
        ]
    }

    static func makeConnectors(teamId: String, nowMs: Int64) -> [ConnectorStatus] {
        if teamId == stagingTeamID {
            return [
                ConnectorStatus(provider: .slack, configured: true, teamId: teamId, lastEventAtUnixMs: nowMs - 520_000, lastStatus: "ok · 只读告警分诊"),
                ConnectorStatus(provider: .linear, configured: false, teamId: teamId, lastEventAtUnixMs: 0, lastStatus: ""),
            ]
        }
        return [
            ConnectorStatus(provider: .slack, configured: true, teamId: coreTeamID, lastEventAtUnixMs: nowMs - 140_000, lastStatus: "ok · read-only triage"),
            ConnectorStatus(provider: .linear, configured: true, teamId: coreTeamID, lastEventAtUnixMs: nowMs - 410_000, lastStatus: "synced · issue triage"),
        ]
    }
}
