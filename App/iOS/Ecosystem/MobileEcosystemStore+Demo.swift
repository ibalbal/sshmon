import Foundation
import SSHMonCore

/// Offline & demo fixture builder for `MobileEcosystemStore` with real Go-parity SHA-256
/// hash-chained audit rows validated by `AuditChainLocalVerifier`.
public extension MobileEcosystemStore {
    static let demoPrimaryTeamID = "team-airtty-core"
    static let demoSecondaryTeamID = "team-platform-sre"
    static let demoSpectateShareID = "share-demo-spectate"
    static let demoCollabShareID = "share-demo-collab"
    static let demoTranscriptSessionID = "sess-demo-prod-01"

    func loadDemoData() {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        isServerPreM5 = false
        requiresTeamLicense = false
        licenseHintMessage = ""
        lastError = ""

        teams = [
            TeamSummary(
                id: Self.demoPrimaryTeamID,
                name: "AirTTY Core Ops",
                slug: "airtty-core",
                myRole: .owner,
                memberCount: 5,
                createdAtUnixMs: nowMs - 86_400_000 * 30
            ),
            TeamSummary(
                id: Self.demoSecondaryTeamID,
                name: "Platform SRE",
                slug: "platform-sre",
                myRole: .operator,
                memberCount: 3,
                createdAtUnixMs: nowMs - 86_400_000 * 12
            ),
        ]
        selectedTeamID = Self.demoPrimaryTeamID
        loadDemoDetails(forTeamID: Self.demoPrimaryTeamID)

        relays = RelayRegionInfo.sortRecommended([
            RelayRegionInfo(
                id: "relay-hk-01",
                regionCode: "ap-east-hk",
                displayName: "香港 · AP-East",
                endpointUrl: "https://relay-hk.example.invalid",
                udpRelayHost: "hk-udp.example.invalid",
                udpRelayPort: 3478,
                weight: 120,
                healthy: true,
                activeSessions: 42,
                rttMsHint: 19,
                updatedAtUnixMs: nowMs - 8_000
            ),
            RelayRegionInfo(
                id: "relay-tyo-01",
                regionCode: "ap-northeast-tyo",
                displayName: "东京 · AP-Northeast",
                endpointUrl: "https://relay-tyo.example.invalid",
                udpRelayHost: "tyo-udp.example.invalid",
                udpRelayPort: 3478,
                weight: 100,
                healthy: true,
                activeSessions: 68,
                rttMsHint: 38,
                updatedAtUnixMs: nowMs - 11_000
            ),
            RelayRegionInfo(
                id: "relay-sjc-01",
                regionCode: "us-west-sjc",
                displayName: "圣何塞 · US-West",
                endpointUrl: "https://relay-sjc.example.invalid",
                udpRelayHost: "sjc-udp.example.invalid",
                udpRelayPort: 3478,
                weight: 90,
                healthy: true,
                activeSessions: 31,
                rttMsHint: 128,
                updatedAtUnixMs: nowMs - 14_000
            ),
            RelayRegionInfo(
                id: "relay-fra-01",
                regionCode: "eu-central-fra",
                displayName: "法兰克福 · EU-Central",
                endpointUrl: "https://relay-fra.example.invalid",
                udpRelayHost: "fra-udp.example.invalid",
                udpRelayPort: 3478,
                weight: 80,
                healthy: false,
                activeSessions: 0,
                rttMsHint: 215,
                updatedAtUnixMs: nowMs - 95_000
            ),
        ])

        sharePoliciesByID = [
            Self.demoSpectateShareID: ShareCollabPolicy(
                shareId: Self.demoSpectateShareID,
                mode: .readonlySpectate,
                allowApprovalTierA: false,
                allowApprovalTierB: false,
                allowApprovalTierC: false,
                updatedAtUnixMs: nowMs - 600_000
            ),
            Self.demoCollabShareID: ShareCollabPolicy(
                shareId: Self.demoCollabShareID,
                mode: .collabApprove,
                allowApprovalTierA: true,
                allowApprovalTierB: true,
                allowApprovalTierC: false,
                updatedAtUnixMs: nowMs - 180_000
            ),
        ]
        revokedShareIDs = []
        applyTranscriptResponse(Self.makeDemoTranscript(sessionId: Self.demoTranscriptSessionID))
    }

    func loadDemoDetails(forTeamID teamId: String) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        if teamId == Self.demoSecondaryTeamID {
            members = [
                TeamMemberRecord(id: "m-sre-1", teamId: teamId, userId: "u-lin", username: "lin.chen", role: .owner, createdAtUnixMs: nowMs - 86_400_000 * 12),
                TeamMemberRecord(id: "m-sre-2", teamId: teamId, userId: "u-you", username: "y", role: .operator, addedByUserId: "u-lin", createdAtUnixMs: nowMs - 86_400_000 * 10),
                TeamMemberRecord(id: "m-sre-3", teamId: teamId, userId: "u-kai", username: "kai.wu", role: .viewer, addedByUserId: "u-lin", createdAtUnixMs: nowMs - 86_400_000 * 5),
            ]
            connectors = [
                ConnectorStatus(provider: .slack, configured: true, teamId: teamId, lastEventAtUnixMs: nowMs - 1_200_000, lastStatus: "ok"),
                ConnectorStatus(provider: .linear, configured: true, teamId: teamId, lastEventAtUnixMs: nowMs - 3_600_000, lastStatus: "ok"),
            ]
        } else {
            members = [
                TeamMemberRecord(id: "m-1", teamId: teamId, userId: "u-you", username: "y", role: .owner, createdAtUnixMs: nowMs - 86_400_000 * 30),
                TeamMemberRecord(id: "m-2", teamId: teamId, userId: "u-alex", username: "alex.z", role: .admin, addedByUserId: "u-you", createdAtUnixMs: nowMs - 86_400_000 * 24),
                TeamMemberRecord(id: "m-3", teamId: teamId, userId: "u-maya", username: "maya.ops", role: .operator, addedByUserId: "u-alex", createdAtUnixMs: nowMs - 86_400_000 * 18),
                TeamMemberRecord(id: "m-4", teamId: teamId, userId: "u-devon", username: "devon.sec", role: .approver, addedByUserId: "u-you", createdAtUnixMs: nowMs - 86_400_000 * 14),
                TeamMemberRecord(id: "m-5", teamId: teamId, userId: "u-riley", username: "riley.qa", role: .viewer, addedByUserId: "u-alex", createdAtUnixMs: nowMs - 86_400_000 * 7),
            ]
            connectors = [
                ConnectorStatus(provider: .slack, configured: true, teamId: teamId, lastEventAtUnixMs: nowMs - 420_000, lastStatus: "ok"),
                ConnectorStatus(provider: .linear, configured: false, teamId: teamId, lastEventAtUnixMs: 0, lastStatus: ""),
            ]
        }

        let chain = Self.buildValidDemoAuditChain(teamId: teamId)
        auditEntries = chain.sorted { $0.seq > $1.seq }
        auditNextBeforeSeq = 0
        let verified = AuditChainLocalVerifier.verify(teamId: teamId, entries: chain)
        if verified.valid {
            auditVerification = .verified(
                count: verified.checkedCount,
                headSeq: verified.headSeq,
                headHash: verified.headHash,
                localFullChain: true
            )
        } else {
            auditVerification = .idle
        }
    }

    /// Constructs a valid SHA-256 hash-chained demo audit sequence starting at `seq = 1`
    /// with Go-parity JSON escaping (including `<`, `>`, `&` characters).
    static func buildValidDemoAuditChain(
        teamId: String,
        baseTimestampMs: Int64 = 1_765_076_400_000
    ) -> [TeamAuditEntry] {
        let specs: [(String, String, String, String, String, String)] = [
            ("u-you", "y", "team.created", "team", teamId, "Created team <\(teamId)> & initialized genesis chain"),
            ("u-you", "y", "member.added", "member", "u-alex", "Granted role admin to alex.z"),
            ("u-alex", "alex.z", "member.added", "member", "u-maya", "Granted role operator to maya.ops (no gate approval)"),
            ("u-you", "y", "member.role_changed", "member", "u-devon", "Set devon.sec role -> approver (Tier A & B only)"),
            ("u-you", "y", "share.collab_updated", "share", demoCollabShareID, "Updated share mode=collab_approve tierA=true tierB=true tierC=false"),
            ("u-alex", "alex.z", "connector.secret_updated", "connector", "slack", "Rotated Slack HMAC signing secret [REDACTED]"),
        ]
        var result: [TeamAuditEntry] = []
        result.reserveCapacity(specs.count)
        var prevHash = AuditChainLocalVerifier.genesisPrevHash
        for (idx, spec) in specs.enumerated() {
            let seq = Int64(idx + 1)
            let draft = TeamAuditEntry(
                seq: seq,
                id: "aud-\(teamId)-\(seq)",
                teamId: teamId,
                actorUserId: spec.0,
                actorUsername: spec.1,
                action: spec.2,
                targetType: spec.3,
                targetId: spec.4,
                summaryRedacted: spec.5,
                prevHash: prevHash,
                entryHash: "",
                createdAtUnixMs: baseTimestampMs + seq * 60_000
            )
            let hash = AuditChainLocalVerifier.computeEntryHash(for: draft)
            var finalized = draft
            finalized.entryHash = hash
            result.append(finalized)
            prevHash = hash
        }
        return result
    }

    static func makeDemoTranscript(
        sessionId: String,
        transport: AgentTransportKind = .ptyHook
    ) -> StructuredTranscriptResponse {
        let baseMs = Int64(Date().timeIntervalSince1970 * 1000) - 240_000
        let entries: [StructuredTranscriptEntry] = [
            StructuredTranscriptEntry(
                seq: 11, sessionId: sessionId, nodeId: "prod-01", adapterId: "claude-code",
                kind: .turnStart, title: "开始巡检与灰度验证",
                bodyRedacted: "目标：检查 prod-01 nginx 502 峰值并核对上游连接池参数。",
                status: "running", occurredAtUnixMs: baseMs
            ),
            StructuredTranscriptEntry(
                seq: 12, sessionId: sessionId, nodeId: "prod-01", adapterId: "claude-code",
                kind: .thoughtSummary, title: "分析上游超时分布",
                bodyRedacted: "优先读取只读日志与 systemctl 状态，不执行任何写盘或重启操作。",
                status: "ok", occurredAtUnixMs: baseMs + 18_000
            ),
            StructuredTranscriptEntry(
                seq: 13, sessionId: sessionId, nodeId: "prod-01", adapterId: "claude-code",
                kind: .toolCall, title: "检查最近错误日志",
                bodyRedacted: "tail -n 40 /var/log/nginx/error.log | grep -E 'upstream|502'",
                toolName: "shell.readonly", status: "running", occurredAtUnixMs: baseMs + 25_000
            ),
            StructuredTranscriptEntry(
                seq: 14, sessionId: sessionId, nodeId: "prod-01", adapterId: "claude-code",
                kind: .toolResult, title: "日志采样返回 3 条 upstream timeout",
                bodyRedacted: "upstream timed out (110: Connection timed out) upstream=\"http://127.0.0.1:8080/api\" auth=Bearer [REDACTED]",
                toolName: "shell.readonly", status: "passed", occurredAtUnixMs: baseMs + 31_000
            ),
            StructuredTranscriptEntry(
                seq: 15, sessionId: sessionId, nodeId: "prod-01", adapterId: "claude-code",
                kind: .approval, title: "Tier B · 请求执行 nginx -t 与 reload",
                bodyRedacted: "已送入审批队列（需确认后方可执行；高危 Tier C 始终强制本机 Ed25519 签名）。",
                toolName: "systemctl", status: "waiting", occurredAtUnixMs: baseMs + 48_000
            ),
            StructuredTranscriptEntry(
                seq: 16, sessionId: sessionId, nodeId: "prod-01", adapterId: "claude-code",
                kind: .error, title: "worker-pool-2 探活延迟偏高",
                bodyRedacted: "healthcheck probe elapsed=2410ms (> 1500ms budget), retrying next interval.",
                toolName: "probe", status: "warn", occurredAtUnixMs: baseMs + 64_000
            ),
            StructuredTranscriptEntry(
                seq: 17, sessionId: sessionId, nodeId: "prod-01", adapterId: "claude-code",
                kind: .assistantText, title: "只读诊断结论",
                bodyRedacted: "定位到 keepalive_requests 偏低导致短连接抖动；已准备好只读 Diff 与审批单，等待人工拍板。",
                status: "ok", occurredAtUnixMs: baseMs + 92_000
            ),
            StructuredTranscriptEntry(
                seq: 18, sessionId: sessionId, nodeId: "prod-01", adapterId: "claude-code",
                kind: .turnStop, title: "本轮已暂停等待审批",
                bodyRedacted: "Structured Transcript 为只读视图，交互输入请回到原生终端。",
                status: "paused", occurredAtUnixMs: baseMs + 96_000
            ),
        ].map { $0.sanitized() }

        return StructuredTranscriptResponse(
            sessionId: sessionId,
            transport: transport.rawValue,
            nextSeq: 19,
            truncated: true,
            entries: entries
        )
    }
}
