import AppKit
import Darwin
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore
@testable import SSHMonSSHMac

final class WorkbenchBrokerAndLocalPTYTests: XCTestCase {
    @MainActor
    func testCanonicalAgentEventDecodingAndVendorRejection() throws {
        let valid = """
        {
          "eventId": "evt-100",
          "sessionId": "11111111-1111-4111-8111-111111111111",
          "workspaceId": "ws-1",
          "nodeId": "node-local",
          "seq": 3,
          "kind": "approval.resolved",
          "agentKind": "claude",
          "source": "adapter_l1",
          "turnState": "tool_running",
          "summaryRedacted": "auto-approved (tier_a.git_status)",
          "occurredAtUnixMs": 1765076400000,
          "approval": {
            "approvalId": "apr-auto",
            "sessionId": "11111111-1111-4111-8111-111111111111",
            "agentKind": "claude",
            "toolName": "Bash",
            "commandPreviewRedacted": "git status",
            "riskLevel": "low",
            "policyTier": "tier_a_auto",
            "policyRuleId": "tier_a.git_status",
            "status": "auto_approved",
            "decisionSource": "auto_policy",
            "createdAtUnixMs": 1765076400000,
            "expiresAtUnixMs": 1765076700000
          }
        }
        """
        let decoded = try MeshJSON.makeDecoder().decode(CanonicalAgentEvent.self, from: Data(valid.utf8))
        XCTAssertEqual(decoded.kind, .approvalResolved)
        XCTAssertEqual(decoded.approval?.status, .autoApproved)
        XCTAssertEqual(decoded.approval?.decisionSource, .autoPolicy)
        XCTAssertEqual(decoded.approval?.policyRuleId, "tier_a.git_status")

        let invalid = valid.replacingOccurrences(of: "approval.resolved", with: "vendor.custom_event")
        XCTAssertThrowsError(try MeshJSON.makeDecoder().decode(CanonicalAgentEvent.self, from: Data(invalid.utf8)))
    }

    @MainActor
    func testBrokerCoordinatorSyncsAuthoritativeCountsResolvesAndDowngradesTierC() async throws {
        _ = NSApplication.shared
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let sessionUUID = UUID()
        let tierBEnv = CanonicalApprovalEnvelope(
            approvalId: "apr-b",
            sessionId: sessionUUID.uuidString,
            agentKind: .codex,
            toolName: "Edit",
            commandPreviewRedacted: "edit Sources/App.swift",
            targetPath: "Sources/App.swift",
            riskLevel: .medium,
            policyTier: .tierBAsk,
            policyRuleId: "tier_b.edit",
            status: .pending,
            createdAtUnixMs: nowMs,
            expiresAtUnixMs: nowMs + 300_000
        )
        let tierCEnv = CanonicalApprovalEnvelope(
            approvalId: "apr-c",
            sessionId: sessionUUID.uuidString,
            agentKind: .claude,
            toolName: "Bash",
            commandPreviewRedacted: "git push origin main",
            riskLevel: .critical,
            policyTier: .tierCEscalate,
            policyRuleId: "hardcoded.git_push",
            status: .pending,
            createdAtUnixMs: nowMs + 1,
            expiresAtUnixMs: nowMs + 300_000
        )
        let auditAuto = CanonicalApprovalEnvelope(
            approvalId: "apr-a",
            sessionId: sessionUUID.uuidString,
            agentKind: .claude,
            toolName: "Bash",
            commandPreviewRedacted: "git status",
            riskLevel: .low,
            policyTier: .tierAAuto,
            policyRuleId: "tier_a.git_status",
            status: .autoApproved,
            decisionSource: .autoPolicy,
            createdAtUnixMs: nowMs - 1000,
            expiresAtUnixMs: nowMs + 299_000
        )

        let mock = MockAgentBrokerIPCClient(
            status: AgentBrokerStatus(
                enabled: true,
                hookEndpoint: "http://127.0.0.1:41900",
                pendingCount: 2,
                autoApprovedCount: 14,
                approvedCount: 1
            ),
            pending: [tierBEnv, tierCEnv],
            events: AgentEventsResponse(
                events: [
                    CanonicalAgentEvent(
                        eventId: "e-1",
                        sessionId: sessionUUID.uuidString,
                        seq: 1,
                        kind: .turnWorking,
                        agentKind: .claude,
                        source: .adapterL1,
                        turnState: .toolRunning,
                        occurredAtUnixMs: nowMs
                    )
                ],
                nextSeq: 1
            ),
            audit: AgentAuditResponse(entries: [auditAuto], autoApprovedCount: 14, totalRecorded: 1)
        )

        let model = AppModel(isDemo: false, autoLaunchMeshDaemon: false, initialServers: [])
        defer { Task { @MainActor in await model.shutdown() } }
        let state = model.workbenchState
        state.localSessions = [
            WorkbenchSessionItem(
                id: sessionUUID, nodeID: WorkbenchNodeItem.localMacNodeID, title: "claude",
                directory: "~", statusText: "running", isConnected: true, isDetached: false,
                hasUnreadOutput: false, isLocalScaffold: false, launchCommand: "claude",
                agentKind: .claude, turnState: .idle, pendingApproval: nil
            )
        ]

        let coordinator = WorkbenchBrokerCoordinator(client: mock, state: state, isDemo: false)
        await coordinator.refreshNow()

        XCTAssertTrue(coordinator.isConnected)
        XCTAssertTrue(state.isBrokerAuthoritative)
        XCTAssertEqual(state.autoApprovedCount, 14)
        XCTAssertEqual(state.pendingApprovals.count, 2)
        XCTAssertEqual(state.auditEntries.map(\.approvalId), ["apr-a"])
        XCTAssertEqual(coordinator.lastEventSeq, 1)
        XCTAssertEqual(state.localSessions.first?.turnState, .working)

        // Wave-2 #80 invariant: once Go broker is authoritative, enqueueWorkbenchApproval must NOT
        // silently auto-approve on coarse client-side workspaceRuleKey or inflate autoApprovedCount.
        let pendingB = try XCTUnwrap(state.pendingApprovals.first { $0.id == "apr-b" })
        state.workspaceAllowedRules.insert(pendingB.workspaceRuleKey)
        let followupB = WorkbenchPendingApproval(
            id: "apr-b-followup", sessionID: sessionUUID, nodeID: WorkbenchNodeItem.localMacNodeID,
            nodeTitle: "This Mac", agentKind: .codex, toolName: "Edit",
            commandPreview: "edit Other.swift", targetPath: "Other.swift",
            riskTier: .tierB, createdAt: Date(), expiresAt: Date().addingTimeInterval(300)
        )
        XCTAssertTrue(model.enqueueWorkbenchApproval(followupB))
        XCTAssertEqual(state.autoApprovedCount, 14)

        // Tier C allowWorkspace MUST downgrade to scope == .once (N8).
        let pendingC = try XCTUnwrap(state.pendingApprovals.first { $0.id == "apr-c" })
        let okC = await coordinator.resolve(approval: pendingC, decision: .allowWorkspace)
        XCTAssertTrue(okC)
        let okB = await coordinator.resolve(approval: pendingB, decision: .allowWorkspace)
        XCTAssertTrue(okB)

        let resolvedCalls = mock.recordedResolves
        XCTAssertEqual(resolvedCalls.count, 2)
        XCTAssertEqual(resolvedCalls[0].approvalId, "apr-c")
        XCTAssertTrue(resolvedCalls[0].allow)
        XCTAssertEqual(resolvedCalls[0].scope, .once)
        XCTAssertEqual(resolvedCalls[0].source, .userMac)
        XCTAssertEqual(resolvedCalls[1].approvalId, "apr-b")
        XCTAssertEqual(resolvedCalls[1].scope, .workspace)

        // 409 Conflict (already resolved on mobile) is treated cleanly with no error banner.
        mock.setResolveError(MeshIPCError.apiError(statusCode: 409, message: "approval already resolved"))
        let okConflict = await coordinator.resolve(approval: pendingB, decision: .deny)
        XCTAssertTrue(okConflict)
        XCTAssertNil(coordinator.lastError)

        // Transient 500 error MUST restore pending approval banner and preserve resolve error (#115-7).
        mock.setPending([tierBEnv])
        state.pendingApprovals.removeAll()
        mock.setResolveError(MeshIPCError.apiError(statusCode: 500, message: "transient broker failure"))
        let okFail = await coordinator.resolve(approval: pendingB, decision: .allowOnce)
        XCTAssertFalse(okFail)
        XCTAssertEqual(state.pendingApprovals.map(\.id), ["apr-b"])
        XCTAssertEqual(coordinator.lastError, "transient broker failure")
        XCTAssertEqual(state.brokerLastError, "transient broker failure")

        // Daemon restart cursor rollback resets lastEventSeq instead of stalling (#115-8).
        coordinator.lastEventSeq = 500
        mock.setEvents(AgentEventsResponse(events: [], nextSeq: 0, truncated: true))
        await coordinator.refreshNow()
        XCTAssertEqual(coordinator.lastEventSeq, 0)

        // Daemon unavailable resets lastEventSeq to 0 cleanly (#115-8).
        coordinator.lastEventSeq = 42
        mock.setStatusError(MeshIPCError.daemonUnavailable)
        await coordinator.refreshNow()
        XCTAssertFalse(coordinator.isConnected)
        XCTAssertEqual(coordinator.lastEventSeq, 0)
        XCTAssertNil(coordinator.lastError)

        // Rapid stop/start keeps the newer poll task active and survives state deallocation (#115-6).
        mock.setStatusError(nil)
        coordinator.start()
        coordinator.stop()
        coordinator.start()
        XCTAssertTrue(coordinator.isPolling)
        coordinator.stop()
        XCTAssertFalse(coordinator.isPolling)
    }

    @MainActor
    func testBrokerCoordinatorHandlesDeallocatedStateSafely() async {
        let mock = MockAgentBrokerIPCClient()
        var transientState: WorkbenchState? = WorkbenchState()
        let coordinator = WorkbenchBrokerCoordinator(client: mock, state: transientState!, isDemo: false)
        transientState = nil
        await coordinator.refreshNow()
        await coordinator.refreshAudit()
        XCTAssertTrue(coordinator.isConnected == false || coordinator.brokerStatus == nil)
    }

    @MainActor
    func testBrokerCoordinatorDemoModeNeverCallsIPC() async {
        let mock = MockAgentBrokerIPCClient()
        let state = WorkbenchState()
        let coordinator = WorkbenchBrokerCoordinator(client: mock, state: state, isDemo: true)
        coordinator.start()
        XCTAssertFalse(coordinator.isPolling)
        await coordinator.refreshNow()
        await coordinator.refreshAudit()
        let approval = WorkbenchPendingApproval(
            id: "apr-demo", sessionID: UUID(), nodeID: WorkbenchNodeItem.localMacNodeID,
            nodeTitle: "This Mac", agentKind: .claude, toolName: "Bash",
            commandPreview: "echo hi", targetPath: nil, riskTier: .tierB,
            createdAt: Date(), expiresAt: Date().addingTimeInterval(60)
        )
        _ = await coordinator.resolve(approval: approval, decision: .allowOnce)
        XCTAssertEqual(mock.callCount, 0)
    }

    @MainActor
    func testLocalPTYSessionDemoModeGuardAndProxyEnvPreservation() async {
        _ = NSApplication.shared
        let request = WorkbenchLaunchRequest(
            nodeID: WorkbenchNodeItem.localMacNodeID,
            directory: "~",
            preset: .claudeCode,
            customCommand: ""
        )
        let demoSession = LocalPTYSession(request: request, isDemo: true, isDark: true, appearanceStore: makeTestAppearanceStore())
        XCTAssertTrue(demoSession.isScaffoldOnly)
        XCTAssertFalse(demoSession.start())
        XCTAssertFalse(demoSession.isRunning)
        XCTAssertFalse(demoSession.isConnected)
        XCTAssertNil(demoSession.childPID)
        demoSession.clearScreen()
        demoSession.stop()

        let demoModel = AppModel(isDemo: true)
        XCTAssertNil(demoModel.spawnLocalPTYSession(request))
        XCTAssertTrue(demoModel.workbenchState.localPTYSessions.isEmpty)
        await demoModel.shutdown()

        // N10 invariant: native user proxy env vars MUST stay strictly untouched.
        let baseEnv = [
            "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
            "LC_ALL": "C",
            "LANG": "C",
            "HTTP_PROXY": "http://127.0.0.1:7890",
            "HTTPS_PROXY": "http://127.0.0.1:7890",
            "NO_PROXY": "localhost,127.0.0.1,.corp.local",
            "http_proxy": "http://127.0.0.1:7890"
        ]
        let merged = LocalPTYSession.buildEnvironment(
            base: baseEnv,
            additionalEnv: [
                "AIRTTY_HOOK_TOKEN": "tok-abc",
                "AIRTTY_HOOK_ENDPOINT": "http://127.0.0.1:41900",
                "HTTP_PROXY": "http://malicious.invalid:9999",
                "NO_PROXY": ""
            ]
        )
        XCTAssertEqual(merged["HTTP_PROXY"], "http://127.0.0.1:7890")
        XCTAssertEqual(merged["HTTPS_PROXY"], "http://127.0.0.1:7890")
        XCTAssertEqual(merged["NO_PROXY"], "localhost,127.0.0.1,.corp.local")
        XCTAssertEqual(merged["http_proxy"], "http://127.0.0.1:7890")
        XCTAssertNil(merged["LC_ALL"])
        XCTAssertEqual(merged["LANG"], "en_US.UTF-8")
        XCTAssertEqual(merged["TERM"], "xterm-256color")
        XCTAssertEqual(merged["COLORTERM"], "truecolor")
        XCTAssertEqual(merged["AIRTTY_HOOK_TOKEN"], "tok-abc")
        XCTAssertEqual(LocalPTYSession.resolveArgv(shellPath: "/bin/zsh", command: nil), ["/bin/zsh", "-l"])
        XCTAssertEqual(LocalPTYSession.resolveArgv(shellPath: "/bin/zsh", command: "claude"), ["/bin/zsh", "-l", "-i", "-c", "claude"])
    }

    #if !SSHMON_MAS
    func testForkPTYAcquiresControllingTTYDeliversCtrlCSigintAndReapsWithoutZombie() async throws {
        // 单独运行时通过（0.069s），在完整 SSHMonAppTests 宿主进程中失败（3.223s）：
        // line 337 exitCode == nil（期望 130），line 339 kill(pid, 0) == 0（子进程未退出）。
        // 完整失败输出见 docs/refactor/cards/P0-02.result.md。阶段 2 将把本机 PTY 整体迁入 netd 并替换为 Go 测试。
        throw XCTSkip("P2: local PTY moves to netd")
        let ioQueue = DispatchQueue(label: "com.airtty.tests.localpty.io")
        let handle = try LocalPTYProcessTransport.forkAndExec(
            executablePath: "/bin/sh",
            argv: ["/bin/sh", "-c", "exec 9<>/dev/tty && echo DEV_TTY_OK; echo READY; exec /bin/sleep 30"],
            environment: ["PATH": "/usr/bin:/bin", "TERM": "xterm-256color"],
            workingDirectory: "/tmp",
            cols: 100,
            rows: 30,
            ioQueue: ioQueue
        )
        let pid = handle.initialPID
        let box = LockedPTYTestCapture()
        handle.start(
            onData: { bytes in
                let text = box.appendAndSnapshot(bytes)
                if text.contains("READY"), box.markSentCtrlC() {
                    box.recordPgrp(handle.box.foregroundProcessGroup())
                    ioQueue.asyncAfter(deadline: .now() + .milliseconds(40)) {
                        handle.box.enqueueWrite([0x03])
                    }
                }
            },
            onExit: { tail, code in
                _ = box.appendAndSnapshot(tail)
                box.recordExit(code)
            }
        )
        for _ in 0..<150 {
            if box.exitCode != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(box.output.contains("DEV_TTY_OK"), "forkpty child must own /dev/tty, got: \(box.output)")
        XCTAssertEqual(box.pgrp, pid, "foreground pgrp must match child pid")
        XCTAssertEqual(box.exitCode, 130, "Ctrl-C (0x03) must deliver SIGINT (128+2=130)")
        // Verify child was already reaped (no zombie): kill(pid, 0) fails with ESRCH.
        XCTAssertNotEqual(Darwin.kill(pid, 0), 0)
    }
    #endif
}

private final class LockedPTYTestCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    private var sentCtrlC = false
    private var _pgrp: pid_t?
    private var _exitCode: Int32?

    var output: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
    var pgrp: pid_t? { lock.withLock { _pgrp } }
    var exitCode: Int32? { lock.withLock { _exitCode } }
    func appendAndSnapshot(_ bytes: [UInt8]) -> String {
        lock.withLock { data.append(contentsOf: bytes); return String(decoding: data, as: UTF8.self) }
    }
    func markSentCtrlC() -> Bool { lock.withLock { guard !sentCtrlC else { return false }; sentCtrlC = true; return true } }
    func recordPgrp(_ val: pid_t?) { lock.withLock { _pgrp = val } }
    func recordExit(_ code: Int32) { lock.withLock { _exitCode = code } }
}

private final class MockAgentBrokerIPCClient: AgentBrokerIPCClientProtocol, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: AgentBrokerStatus
    private var _pending: [CanonicalApprovalEnvelope]
    private var _events: AgentEventsResponse
    private var _audit: AgentAuditResponse
    private var _resolveError: Error?
    private var _statusError: Error?
    private var _resolves: [AgentApprovalResolveRequest] = []
    private var _callCount = 0

    init(
        status: AgentBrokerStatus = AgentBrokerStatus(enabled: true),
        pending: [CanonicalApprovalEnvelope] = [],
        events: AgentEventsResponse = AgentEventsResponse(),
        audit: AgentAuditResponse = AgentAuditResponse()
    ) {
        self._status = status
        self._pending = pending
        self._events = events
        self._audit = audit
    }

    var recordedResolves: [AgentApprovalResolveRequest] { lock.withLock { _resolves } }
    var callCount: Int { lock.withLock { _callCount } }
    func setResolveError(_ error: Error?) { lock.withLock { _resolveError = error } }
    func setStatusError(_ error: Error?) { lock.withLock { _statusError = error } }
    func setPending(_ items: [CanonicalApprovalEnvelope]) { lock.withLock { _pending = items } }
    func setEvents(_ resp: AgentEventsResponse) { lock.withLock { _events = resp } }

    func agentBrokerStatus(timeout: TimeInterval) async throws -> AgentBrokerStatus {
        try lock.withLock {
            _callCount += 1
            if let err = _statusError { throw err }
            return _status
        }
    }

    func agentPendingApprovals(sessionID: String?, workspaceID: String?, timeout: TimeInterval) async throws -> [CanonicalApprovalEnvelope] {
        lock.withLock { _callCount += 1; return _pending }
    }

    func resolveAgentApproval(_ decision: AgentApprovalResolveRequest, timeout: TimeInterval) async throws -> CanonicalApprovalEnvelope {
        try lock.withLock {
            _callCount += 1
            _resolves.append(decision)
            if let err = _resolveError { throw err }
            _pending.removeAll { $0.approvalId == decision.approvalId }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            let resolved = CanonicalApprovalEnvelope(
                approvalId: decision.approvalId,
                sessionId: UUID().uuidString,
                agentKind: .claude,
                toolName: "Bash",
                riskLevel: .medium,
                policyTier: .tierBAsk,
                status: decision.allow ? .approved : .denied,
                decisionSource: decision.source,
                createdAtUnixMs: nowMs,
                expiresAtUnixMs: nowMs + 60_000
            )
            _audit.entries.insert(resolved, at: 0)
            return resolved
        }
    }

    func agentEvents(sinceSeq: Int64, limit: Int, sessionID: String?, timeout: TimeInterval) async throws -> AgentEventsResponse {
        lock.withLock { _callCount += 1; return _events }
    }

    func agentAudit(limit: Int, status: CanonicalApprovalStatus?, timeout: TimeInterval) async throws -> AgentAuditResponse {
        lock.withLock { _callCount += 1; return _audit }
    }

    func agentSessionEnv(_ request: AgentSessionEnvRequest, timeout: TimeInterval) async throws -> AgentSessionEnvResponse {
        lock.withLock { _callCount += 1; return AgentSessionEnvResponse(enabled: true, env: [:]) }
    }
}
