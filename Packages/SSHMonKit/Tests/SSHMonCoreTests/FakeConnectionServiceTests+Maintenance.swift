import XCTest
@testable import SSHMonCore

extension FakeConnectionServiceTests {
    func testMaintenanceSubServiceScriptingAndErrors() async throws {
        let service = FakeConnectionService()
        let maint = service.fakeMaintenance
        let proto: any ConnectionMaintenanceService = service.maintenance
        XCTAssertTrue((service.maintenance as? FakeConnectionMaintenanceService) === maint)
        let target = makeTarget(host: "198.51.100.20")
        let pubKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestDeployKey"
        let probe = AirTTYProbeReport(
            ok: true, tcpConnectMs: 3, jumpConnectMs: 0, sshHandshakeMs: 12, totalMs: 15,
            serverVersion: "SSH-2.0-OpenSSH_9.7", hostKeyAlgorithm: "ssh-ed25519", hostKeyFingerprint: "SHA256:probe",
            availableAuthMethods: ["publickey"], authenticated: true, remoteSystemSummary: "Linux x86_64",
            failedStage: "", error: "", stages: [AirTTYProbeStage(name: "tcp", label: "TCP", status: "ok", durationMs: 3, detail: "ok")]
        )
        let keyPair = AirTTYGeneratedKeyPair(publicKey: pubKey, privateKeyPEM: "TEST-PEM", privateKeyPath: "/tmp/id_ed25519", publicKeyPath: "/tmp/id_ed25519.pub", fingerprint: "SHA256:gen", comment: "dev@example")
        let deploy = AirTTYDeployKeyResult(ok: true, alreadyInstalled: false, fingerprint: "SHA256:gen", message: "ok")
        let cwd = "/srv/app"
        let agents = [AirTTYAgentSocketCandidate(kind: "openssh", path: "/tmp/agent.sock")]

        maint.scriptTestResults([.success(probe), .failure(err(.timedOut, .tcp))])
        maint.scriptKeygenResults([.success(keyPair), .failure(err(.policyDenied))])
        maint.scriptDeployKeyResults([.success(deploy), .failure(err(.authFailed, .auth))])
        maint.scriptCWDResults([.success(cwd), .failure(err(.sessionNotFound))])
        maint.scriptAgentsResults([.success(agents), .failure(err(.internal))])
        try await eq(proto.test(target, requestContext: .init(source: .background)), probe)
        await assertThrowsConnError(code: .timedOut, stage: .tcp) {
            _ = try await proto.test(
                target, timeoutSeconds: 10, interactive: false,
                requestContext: .init(source: .background)
            )
        }
        XCTAssertEqual(maint.testCalls.count, 2)
        XCTAssertEqual(maint.testCalls, [.init(target: declared(target, like: maint.testCalls[0].target), sessionID: nil, timeoutSeconds: nil, interactive: true),
            .init(target: declared(target, like: maint.testCalls[1].target), sessionID: nil, timeoutSeconds: 10, interactive: false)])
        try await eq(proto.generateKey(comment: "dev@example"), keyPair)
        await assertThrowsConnError(code: .policyDenied) { _ = try await proto.generateKey(comment: "ops@example", savePath: "/tmp/id_ed25519", overwrite: true) }
        XCTAssertEqual(maint.keygenCalls, [.init(comment: "dev@example", savePath: nil, overwrite: false), .init(comment: "ops@example", savePath: "/tmp/id_ed25519", overwrite: true)])
        try await eq(proto.deployKey(target, publicKey: pubKey, requestContext: .init(source: .background)), deploy)
        await assertThrowsConnError(code: .authFailed, stage: .auth) {
            _ = try await proto.deployKey(
                target, publicKey: pubKey, interactive: false,
                requestContext: .init(source: .background)
            )
        }
        XCTAssertEqual(maint.deployKeyCalls.count, 2)
        XCTAssertEqual(maint.deployKeyCalls, [.init(target: declared(target, like: maint.deployKeyCalls[0].target), publicKey: pubKey, sessionID: nil, interactive: true),
            .init(target: declared(target, like: maint.deployKeyCalls[1].target), publicKey: pubKey, sessionID: nil, interactive: false)])
        try await eq(proto.cwd(sessionID: "sess-1"), cwd)
        await assertThrowsConnError(code: .sessionNotFound) { _ = try await proto.cwd(sessionID: "sess-2") }
        XCTAssertEqual(maint.cwdSessionIDs, ["sess-1", "sess-2"])
        try await eq(proto.agents(), agents)
        await assertThrowsConnError(code: .internal) { _ = try await proto.agents() }
        XCTAssertEqual(maint.agentsCallCount, 2)

        maint.enqueueError(err(.unreachable), for: .test)
        maint.enqueueError(err(.invalidRequest), for: .generateKey)
        maint.enqueueError(err(.authRequired), for: .deployKey)
        maint.enqueueError(err(.sessionNotFound), for: .cwd)
        maint.enqueueError(err(.policyDenied), for: .agents)
        await assertThrowsConnError(code: .unreachable) {
            _ = try await proto.test(
                target,
                requestContext: .init(source: .background)
            )
        }
        await assertThrowsConnError(code: .invalidRequest) { _ = try await proto.generateKey(comment: "x") }
        await assertThrowsConnError(code: .authRequired) {
            _ = try await proto.deployKey(
                target, publicKey: pubKey,
                requestContext: .init(source: .background)
            )
        }
        await assertThrowsConnError(code: .sessionNotFound) { _ = try await proto.cwd(sessionID: "sess-3") }
        await assertThrowsConnError(code: .policyDenied) { _ = try await proto.agents() }

        maint.enqueueError(err(.internal), for: .agents)
        maint.reset()
        XCTAssertTrue(maint.testCalls.isEmpty && maint.keygenCalls.isEmpty && maint.deployKeyCalls.isEmpty && maint.cwdSessionIDs.isEmpty)
        XCTAssertEqual(maint.agentsCallCount, 0)
        try await eq(proto.agents(), [])
    }

    func testErrorInjectionAcrossAllOperationsAndReset() async throws {
        let service = FakeConnectionService()
        let target = makeTarget(host: "192.0.2.5")
        let size = TerminalSize(cols: 80, rows: 24)
        let plan = AirTTYRoutePlan(target: target, candidates: [AirTTYRouteStep(kind: .direct, engine: .sshcore)], reason: "scripted")
        service.scriptPlans([.success(plan), .failure(err(.routeUnavailable, .route))])
        try await eq(service.plan(target), plan)
        await assertThrowsConnError(code: .routeUnavailable, stage: .route) { _ = try await service.plan(target) }
        service.enqueueError(err(.invalidRequest, .route), for: .plan)
        await assertThrowsConnError(code: .invalidRequest, stage: .route) { _ = try await service.plan(target) }

        service.scriptErrors([err(.timedOut, .tcp), err(.maxSessions, .channel)], for: .openPTY)
        await assertThrowsConnError(code: .timedOut, stage: .tcp) {
            _ = try await service.openPTY(
                target, size: size, term: "xterm",
                requestContext: .init(source: .background)
            )
        }
        await assertThrowsConnError(code: .maxSessions, stage: .channel) {
            _ = try await service.openPTY(
                target, size: size, term: "xterm",
                requestContext: .init(source: .background)
            )
        }
        _ = try await service.openPTY(target, size: size, term: "xterm", requestContext: .init(source: .background))
        service.enqueueError(err(.authFailed, .auth), for: .openExec)
        await assertThrowsConnError(code: .authFailed, stage: .auth) {
            _ = try await service.openExec(
                target, command: "id",
                requestContext: .init(source: .background)
            )
        }
        service.enqueueError(err(.policyDenied, .channel), for: .openSFTP)
        await assertThrowsConnError(code: .policyDenied, stage: .channel) {
            _ = try await service.openSFTP(
                target,
                requestContext: .init(source: .background)
            )
        }
        service.enqueueError(err(.scriptTooLarge, .channel), for: .openMonitor)
        await assertThrowsConnError(code: .scriptTooLarge, stage: .channel) {
            _ = try await service.openMonitor(
                target,
                requestContext: .init(source: .background)
            )
        }
        let spec = ForwardSpec(id: "fwd-err", kind: .local, bindPort: 9000, targetHost: "192.0.2.5", targetPort: 80)
        service.enqueueError(err(.opensshUnsupported), for: .syncForwards)
        await assertThrowsConnError(code: .opensshUnsupported) {
            _ = try await service.syncForwards(
                serverID: "s", target: target, rules: [spec],
                requestContext: .init(source: .background)
            )
        }
        service.enqueueError(err(.internal), for: .forwardStatuses)
        await assertThrowsConnError(code: .internal) { _ = try await service.forwardStatuses(serverID: "s") }
        service.enqueueError(err(.cancelled), for: .respond)
        await assertThrowsConnError(code: .cancelled) { try await service.respond(promptID: "p", AirTTYPromptAnswer(accepted: false, reason: .cancelled)) }
        service.enqueueError(err(.sessionNotFound), for: .reconnectNow)
        await assertThrowsConnError(code: .sessionNotFound) { try await service.reconnectNow(sessionID: "missing") }
        service.enqueueError(err(.unreachable), for: .evictIdle)
        await assertThrowsConnError(code: .unreachable) { _ = try await service.evictIdle(serverID: "s") }

        for event: AirTTYEnvironmentEvent in [.sleep, .wake, .networkChanged] { await service.notifyEnvironment(event) }
        XCTAssertEqual(service.recordedEnvironmentEvents, [.sleep, .wake, .networkChanged])
        service.enqueueError(err(.internal), for: .openSFTP)
        await service.reset()
        XCTAssertTrue(service.plannedTargets.isEmpty && service.openedPTYRequests.isEmpty && service.openedExecRequests.isEmpty)
        XCTAssertTrue(service.openedSFTPRequests.isEmpty && service.openedSFTPTargets.isEmpty && service.openedMonitorRequests.isEmpty && service.openedMonitorTargets.isEmpty)
        XCTAssertTrue(service.recordedForwardSyncs.isEmpty && service.recordedForwardStatusQueries.isEmpty && service.recordedPromptAnswers.isEmpty)
        XCTAssertTrue(service.recordedReconnectSessionIDs.isEmpty && service.recordedEvictServerIDs.isEmpty && service.recordedEnvironmentEvents.isEmpty)
        XCTAssertTrue(service.ptyHandles.isEmpty && service.execHandles.isEmpty && service.sftpHandles.isEmpty && service.monitorHandles.isEmpty)
        _ = try await service.openSFTP(target, requestContext: .init(source: .background))
        XCTAssertEqual(service.openedSFTPTargets, [declared(target, like: try XCTUnwrap(service.openedSFTPTargets.first))])
    }
}
