#if !SSHMON_MAS
import Darwin
import Dispatch
import Foundation
import SSHMonSSHMac
import SSHMonTestSupport
import XCTest
import os
@testable import SSHMonApp
@testable import SSHMonCore

/// Runs inside the normal macOS App test host with isolated daemon state and loopback SSH.
@MainActor
final class AirTTYNetdKillTests: XCTestCase {
    private static let localShellPromptPrefix = "airtty-shell-ready-"

    private struct SSHEndpoint: Decodable {
        let port: Int
        let publicKey: String
        let echoPort: Int
    }

    func testRealDaemonKillRecoversLocalAndDirectSSHTerminalsWhenRequested() async throws {
        guard let fixturePath = ProcessInfo.processInfo.environment["AIRTTY_NETD_KILL_FIXTURE_DIR"] else {
            throw XCTSkip("Set AIRTTY_NETD_KILL_FIXTURE_DIR to run the isolated real-netd SIGKILL check.")
        }
        let fixtures = URL(fileURLWithPath: fixturePath, isDirectory: true)
        let netd = fixtures.appendingPathComponent("sshmon-netd")
        let sshFixture = fixtures.appendingPathComponent("connection-ssh")
        for executable in [netd, sshFixture] {
            XCTAssertTrue(FileManager.default.isExecutableFile(atPath: executable.path), executable.path)
        }

        let scratch = URL(fileURLWithPath: "/tmp/airtty-kill-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: scratch) }
        let launcher = try makeDaemonLauncher(netd, in: scratch)
        let sshProcess = Process()
        let endpoint = try await startSSH(sshProcess, executable: sshFixture, in: scratch)

        let defaultsName = "com.airtty.tests.netd-kill.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        addTeardownBlock { @MainActor in
            defaults.removePersistentDomain(forName: defaultsName)
        }
        let daemon = MeshDaemonController(
            isDemo: false,
            customSocketPath: scratch.appendingPathComponent("netd.sock").path,
            customStateDirectory: scratch.appendingPathComponent("state", isDirectory: true),
            defaults: defaults,
            netdURLProvider: { launcher }
        )
        addTeardownBlock { @MainActor in
            await daemon.shutdown(stopBackgroundDaemon: true)
        }
        let transport = NetdKillTransport(socket: UnixSocketTransport(
            socketPath: daemon.controlSocketPath, stateDirectory: daemon.stateDirectory.path
        ))
        let service = ConnectionClient(transport: transport)
        daemon.startObservingDaemonLink { await service.events.updates() }
        try await waitForAirTTYTerminalState("observer started isolated netd", timeout: airTTYRealProcessTestHangLimit) { daemon.status.running }
        let oldPID = try XCTUnwrap(daemon.spawnedDaemon?.pid)
        XCTAssertEqual(daemon.status.pid, Int(oldPID))
        let oldEpoch = try await daemonEpoch(in: service)

        let local = terminal(ServerDefinition(id: WorkbenchNodeItem.localMacNodeID, name: "Test Mac"), service: service)
        let ssh = terminal(loopbackServer(endpoint), service: service)
        // XCTest runs these blocks after recording the scenario result, in reverse order.
        // Drain both attachments before stopping their shared daemon.
        addTeardownBlock { @MainActor in
            await local.shutdown()
            await ssh.shutdown()
        }
        try await service.trust.accept(host: "127.0.0.1", port: endpoint.port, publicKey: endpoint.publicKey, replace: false)
        local.start()
        // A saved-password server: the replacement shell after the restart re-reads the saved material silently.
        // (A one-time quick-connect password is consumed by the first authentication; recovering such a session
        // after netd restarts asks again, which this scenario does not exercise.)
        let (sshTarget, sshCreds) = try savedPasswordLoopbackTarget(ssh.server)
        ssh.connectionDriver.open(
            sshTarget, size: ssh.currentPTYSize, for: ssh,
            credentialSource: sshCreds,
            requestContext: .init(source: .foreground, owner: ssh.id)
        )
        // PTY attachment can precede the route event from the session stream.
        func verifyConnectedRoutes() async throws {
            try await waitForAirTTYTerminalState("both sessions connected with routes", timeout: airTTYRealProcessTestHangLimit) {
                local.status == .connected && ssh.status == .connected
                    && local.connectionRoute != nil && ssh.connectionRoute != nil
            }
            XCTAssertEqual(local.connectionRoute?.kind, .local)
            // The planner classifies loopback as LAN. The fixture is reached directly by sshcore.
            XCTAssertEqual(ssh.connectionRoute?.kind, .lan)
            XCTAssertEqual(ssh.connectionRoute?.engine, .sshcore)
        }
        try await verifyConnectedRoutes()
        let localID = try XCTUnwrap(local.connectionDriver.attached?.ptySessionID)
        let sshID = try XCTUnwrap(ssh.connectionDriver.attached?.sessionID)
        XCTAssertFalse(try XCTUnwrap(ssh.connectionDriver.attached?.ptySessionID).isEmpty)
        XCTAssertEqual(ssh.connectionDriver.attached?.shellGeneration, 1)
        try await waitForLocalShell(in: local, daemonPID: oldPID)
        try await printLocalMarker("local-before-kill", in: local)
        try await sendSSHMarker("ssh-before", in: ssh)

        await transport.pauseNewConnections()
        guard daemon.spawnedDaemon?.pid == oldPID, daemon.spawnedDaemon?.isRunning == true else {
            return XCTFail("Isolated netd exited before the kill step")
        }
        XCTAssertEqual(Darwin.kill(oldPID, SIGKILL), 0)
        try await waitForAirTTYTerminalState("both real sessions detected channel EOF", timeout: airTTYRealProcessTestHangLimit) {
            local.status == .daemonRestarting && ssh.status == .daemonRestarting
        }
        XCTAssertTrue(ssh.terminal.acceptsShellInput)
        XCTAssertNil(local.connectionRoute)
        XCTAssertNil(ssh.connectionRoute)
        ssh.terminal.sendSessionBytes(Array("not-sent\r".utf8))
        try await waitForAirTTYTerminalState("SSH PTY queued keystrokes during the daemon outage", timeout: airTTYRealProcessTestHangLimit) {
            ssh.queuedInputBytes == "not-sent\r".utf8.count
        }

        let staleInput = Array("printf '%s%s\\n' 'stale-' 'local-input'\r".utf8)
        local.terminal.sendSessionBytes(staleInput)
        try await waitForAirTTYTerminalState("local PTY queued keystrokes during the daemon outage", timeout: airTTYRealProcessTestHangLimit) {
            local.queuedInputBytes == staleInput.count
        }

        await transport.resumeNewConnections()
        try await waitForAirTTYTerminalState("observer relaunched isolated netd", timeout: airTTYRealProcessTestHangLimit) {
            daemon.status.running && daemon.status.pid != Int(oldPID)
        }
        try await verifyConnectedRoutes()
        let newEpoch = try await daemonEpoch(in: service, after: oldEpoch)
        let newPID = try XCTUnwrap(daemon.spawnedDaemon?.pid)
        XCTAssertEqual(daemon.status.pid, Int(newPID))
        XCTAssertNotEqual(oldPID, newPID)
        XCTAssertNotEqual(oldEpoch, newEpoch)
        let newLocal = try XCTUnwrap(local.connectionDriver.attached)
        let newSSH = try XCTUnwrap(ssh.connectionDriver.attached)
        XCTAssertNotEqual(try XCTUnwrap(newLocal.ptySessionID), localID)
        XCTAssertNotEqual(newSSH.sessionID, sshID)
        XCTAssertFalse(newLocal.resumed)
        XCTAssertFalse(newSSH.resumed)
        XCTAssertEqual(local.lastDiscardedInput, .discarded(bytes: staleInput.count))
        XCTAssertEqual(local.discardedInputNotice, .inputDiscarded)
        XCTAssertEqual(local.queuedInputBytes, 0)
        XCTAssertEqual(ssh.lastDiscardedInput, .discarded(bytes: "not-sent\r".utf8.count))
        XCTAssertEqual(ssh.discardedInputNotice, .inputDiscarded)
        XCTAssertEqual(ssh.queuedInputBytes, 0)

        try await waitForLocalShell(in: local, daemonPID: newPID)
        try await printLocalMarker("local-after-kill", in: local)
        try await sendSSHMarker("ssh-after", in: ssh)
        let localText = screen(local)
        let sshText = screen(ssh)
        let replacement = AppLanguageStore.shared.tr("原会话已随连接服务重启结束，已打开新会话")
        XCTAssertTrue(localText.contains("local-before-kill"), localText)
        XCTAssertTrue(sshText.contains("pty-reply:ssh-before"), sshText)
        for text in [localText, sshText] {
            XCTAssertTrue(text.filter { !$0.isWhitespace }.contains(replacement.filter { !$0.isWhitespace }), text)
        }
        XCTAssertFalse(localText.contains("stale-local-input"), localText)
        XCTAssertFalse(sshText.contains("pty-reply:not-sent"), sshText)
        print("P1-05b-r2 SIGKILL netd \(oldPID) -> \(newPID), epoch \(oldEpoch) -> \(newEpoch): "
              + "local and direct SSH reopened with retained output and replacement notice; "
              + "local discarded \(staleInput.count) queued bytes; direct had no resumable input queue")
    }

    func testRealNetdSFTPRoundTripAndMonitorFrameWhenRequested() async throws {
        try await withLoopbackService("streams") { service, endpoint, scratch, _ in
            let (target, creds) = try loopbackTarget(loopbackServer(endpoint))
            try await verifySFTPAndMonitor(service, target: target, credentialSource: creds, in: scratch)
        }
    }

    func testRealNetdAuthenticatesConcurrentTerminalSFTPAndFleetOnce() async throws {
        try await withLoopbackService("remember", trustFixture: false) { service, endpoint, _, _ in
            let evidence = ProcessInfo.processInfo.environment["AIRTTY_C1_EVIDENCE_DIR"].map {
                URL(fileURLWithPath: $0, isDirectory: true)
            }
            let result = try await AirTTYConcurrentAuthenticationScenario.run(
                service, port: endpoint.port, evidence: evidence, platform: "macOS direct App test host with real netd"
            )
            print(result)
        }
        try await withLoopbackService("auth", traceAuthentication: true) { service, endpoint, scratch, _ in
            let registry = AirTTYCredentialBindingRegistry()
            let server = loopbackServer(endpoint)
            registry.syncSnapshot(servers: [server], jumps: [])
            let store = R2CountingMacStore()
            observeSharedPresentation(service, credentialStore: store, bindingRegistry: registry)
            let trace = scratch.appendingPathComponent("fixture-home/auth.trace")
            try await verifyMacCallers(service, server, registry, store, trace, cancel: true)
            try await verifyMacCallers(service, server, registry, store, trace, cancel: false)
            let config = server.sshConfiguration()
            let target = try config.connectionTarget()
            let credentialSource = config.credentialSource(target: target, registry: registry, credentialStore: store)
            try await verifyForward(service, target: target, credentialSource: credentialSource, echoPort: endpoint.echoPort)
            XCTAssertEqual(store.passwordReads, 2)
            XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8).filter { $0 == "A" }.count, 1)
            print("C.1 independent macOS monitor/PTY/SFTP plus forward, one cancelled round then one accepted password")
        }
    }

    func testRealQuickConnectAcrossChannelsAndEpoch() async throws {
        try await withLoopbackService("quick", traceAuthentication: true) { service, endpoint, scratch, daemon in
            let trace = scratch.appendingPathComponent("fixture-home/auth.trace")
            let server = loopbackServer(endpoint)
            let (target, source) = try loopbackTarget(server)
            let registry = AirTTYCredentialBindingRegistry()
            let store = R2CountingMacStore()
            observeSharedPresentation(service, credentialStore: store, bindingRegistry: registry)
            let epoch = try await daemonEpoch(in: service)
            let events = await recordAuthorizationEvents(service)
            // A single temporary action spans three actual wire protocols.
            try await verifySFTPAndMonitor(service, target: target, credentialSource: source, in: scratch)
            let ssh = terminal(server, service: service)
            ssh.connectionDriver.open(target, size: ssh.currentPTYSize, for: ssh, credentialSource: source,
                                      requestContext: .init(source: .foreground, owner: ssh.id))
            try await waitForAirTTYTerminalState("temporary PTY attached") { ssh.status == .connected }
            try await sendSSHMarker("quick", in: ssh)
            await ssh.shutdown()
            XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), "SA")
            XCTAssertTrue(events.withLock { $0.publicPrompts.isEmpty })
            guard let spawned = daemon.spawnedDaemon, spawned.isRunning, spawned.pid > 1 else {
                return XCTFail("isolated netd exited before restart")
            }
            XCTAssertEqual(Darwin.kill(spawned.pid, SIGKILL), 0)
            _ = try await daemonEpoch(in: service, after: epoch)
            let presentation = AirTTYConnectionPresentation.shared
            let probe = Task {
                try await service.maintenance.test(target, timeoutSeconds: nil, interactive: true,
                    credentialSource: source, requestContext: .init(source: .foreground))
            }
            defer { probe.cancel() }
            try await waitForAirTTYTerminalState("consumed temporary password must prompt after epoch change") {
                presentation.presentation.current?.prompt.kind == .password
            }
            let item = try XCTUnwrap(presentation.presentation.current)
            try await verifyDirectedPassword(item, service: service)
            presentation.answer(.init(accepted: true, secret: "loopback-fixture-password", remember: false), for: item)
            let report = try await probe.value
            XCTAssertTrue(report.authenticated)
            let borrowed = try await service.openSFTP(target, interactive: false, credentialSource: source,
                                                     requestContext: .init(source: .background))
            await borrowed.close()
            XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), "SASA")
            XCTAssertTrue(events.withLock { $0.publicPrompts.isEmpty }, "Directed prompts must never enter the public event history")
            XCTAssertTrue(store.isEmpty)
            print("C.1 temporary SFTP/monitor/PTY authenticated once, new epoch prompted once then borrowed")
        }
    }

    private func verifyDirectedPassword(_ item: AirTTYPromptPresenter.Item, service: ConnectionClient) async throws {
        let state = await service.events.current
        XCTAssertEqual(Set(state.prompts.keys), [item.prompt.id])
        let request = try XCTUnwrap(state.directedRequests[item.prompt.id])
        XCTAssertEqual(request.snapshot, item.snapshot)
        XCTAssertNotNil(request.context.confirmation)
    }

    // Observe the unbuffered applied SSE events. netd publishes one connecting state per
    // issued ticket (connsvc/tickets.go). Exclude snapshot replay and never retain secrets.
    private struct AuthorizationEvents: Sendable {
        var tickets: Set<String> = []
        var publicPrompts: Set<String> = []
    }

    private func recordAuthorizationEvents(_ service: ConnectionClient) async -> OSAllocatedUnfairLock<AuthorizationEvents> {
        let recorder = OSAllocatedUnfairLock(initialState: AuthorizationEvents())
        await service.events.observeAppliedEvents { event in
            guard event.cursor.sequence != 0 else { return }
            recorder.withLock { events in
                switch event.payload {
                case .state(let state) where state.state == .connecting:
                    events.tickets.insert(state.sessionID)
                case .prompt(let prompt):
                    events.publicPrompts.insert(prompt.id)
                default: break
                }
            }
        }
        return recorder
    }

    func testRealSavedCredentialsAcrossEpoch() async throws {
        try await withLoopbackService("saved", traceAuthentication: true) { service, endpoint, scratch, daemon in
            let registry = AirTTYCredentialBindingRegistry()
            let server = loopbackServer(endpoint)
            registry.syncSnapshot(servers: [server], jumps: [])
            let store = R2CountingMacStore()
            try store.save(password: "loopback-fixture-password", for: .server(server.id))
            observeSharedPresentation(service, credentialStore: store, bindingRegistry: registry)
            let trace = scratch.appendingPathComponent("fixture-home/auth.trace")
            let epoch = try await daemonEpoch(in: service)
            for round in 1...2 {
                if round == 2 {
                    guard let spawned = daemon.spawnedDaemon, spawned.isRunning, spawned.pid > 1 else {
                        return XCTFail("isolated netd exited before restart")
                    }
                    XCTAssertEqual(Darwin.kill(spawned.pid, SIGKILL), 0)
                    let replacement = try await daemonEpoch(in: service, after: epoch)
                    XCTAssertNotEqual(epoch, replacement)
                }
                let events = await recordAuthorizationEvents(service)
                let state = HostState(server: server)
                state.useSavedCredentials = true
                let fleet = ConnectionController(model: state, service: service, credentialBindingRegistry: registry, credentialStore: store)
                let ssh = terminal(server, service: service)
                let files = SSHSFTPSession(server: server, isDemo: false, connectionService: service, useSavedCredentials: { false })
                XCTAssertEqual(store.passwordReads, round - 1)
                fleet.connect()
                try await waitForAirTTYTerminalState("explicit saved Fleet authorization") {
                    state.snapshot?.serverUptime == 42
                }
                XCTAssertEqual(store.passwordReads, round)
                let afterRead = store.readCount
                let expected = String(repeating: "SA", count: round)
                XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), expected)
                ssh.start()
                files.start()
                try await waitForAirTTYTerminalState("saved PTY and SFTP borrow", timeout: airTTYRealProcessTestHangLimit) {
                    ssh.status == .connected && files.status == .connected
                }
                try await sendSSHMarker("saved-\(round)", in: ssh)
                let client = try XCTUnwrap(files.client)
                _ = try await client.realPath(".")
                XCTAssertEqual(store.readCount, afterRead)
                XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), expected)
                XCTAssertTrue(events.withLock { $0.publicPrompts.isEmpty })
                print("C.1 saved round=\(round) passwordReads=\(store.passwordReads) trace=\(expected)")
                files.stop()
                await ssh.shutdown()
                await fleet.shutdown()
            }
        }
    }

    private func verifyMacCallers(
        _ service: ConnectionClient, _ server: ServerDefinition, _ registry: AirTTYCredentialBindingRegistry,
        _ store: R2CountingMacStore, _ trace: URL, cancel: Bool
    ) async throws {
        let state = HostState(server: server)
        state.useSavedCredentials = true
        let fleet = ConnectionController(model: state, service: service, credentialBindingRegistry: registry, credentialStore: store)
        let ssh = terminal(server, service: service)
        let files = SSHSFTPSession(server: server, isDemo: false, connectionService: service, useSavedCredentials: { false })
        addTeardownBlock { @MainActor in
            files.stop()
            await ssh.shutdown()
            await fleet.shutdown()
        }
        let presentation = AirTTYConnectionPresentation.shared
        let events = await recordAuthorizationEvents(service)
        let priorTrace = FileManager.default.fileExists(atPath: trace.path) ? try String(contentsOf: trace, encoding: .utf8) : ""
        let reads = store.passwordReads
        fleet.connect()
        try await waitForAirTTYTerminalState("Fleet broker password") {
            presentation.presentation.current?.prompt.kind == .password
        }
        let item = try XCTUnwrap(presentation.presentation.current)
        ssh.start()
        files.start()
        try await withAirTTYTestDeadline("three tickets issued during a single password challenge") {
            while events.withLock({ $0.tickets.count }) < 3 {
                try Task.checkCancellation()
                await Task.yield()
            }
        }
        let duringPrompt = events.withLock { $0 }
        XCTAssertEqual(duringPrompt.tickets.count, 3)
        XCTAssertTrue(duringPrompt.publicPrompts.isEmpty)
        try await verifyDirectedPassword(item, service: service)
        XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), priorTrace + "S")
        XCTAssertEqual(store.passwordReads - reads, 1)
        let materialReads = store.readCount
        if cancel {
            presentation.answer(.init(accepted: false, reason: .cancelled), for: item)
            try await waitForAirTTYTerminalState("leader cancellation reaches both followers") {
                !state.connecting && !state.isMonitoring && ssh.status != .connecting && files.status != .connecting
            }
            XCTAssertNotEqual(ssh.status, .connected)
            XCTAssertNotEqual(files.status, .connected)
        } else {
            presentation.answer(.init(accepted: true, secret: "loopback-fixture-password", remember: false), for: item)
            try await waitForAirTTYTerminalState("three production channels ready", timeout: airTTYRealProcessTestHangLimit) {
                ssh.status == .connected && files.status == .connected && state.snapshot?.serverUptime == 42
            }
            try await sendSSHMarker("mac-concurrent", in: ssh)
            let client = try XCTUnwrap(files.client)
            let root = try await client.realPath(".")
            _ = try await client.listDirectory(root)
            XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8).filter { $0 == "A" }.count, 1)
        }
        XCTAssertTrue(events.withLock { $0.publicPrompts.isEmpty }, "Directed prompts must never enter the public event history")
        XCTAssertEqual(try String(contentsOf: trace, encoding: .utf8), priorTrace + (cancel ? "S" : "SA"))
        XCTAssertEqual(store.readCount, materialReads)
        XCTAssertEqual(store.passwordReads - reads, 1)
        XCTAssertTrue(store.isEmpty)
        print("C.1 cancel=\(cancel) tickets=\(duringPrompt.tickets.count) passwordReads=\(store.passwordReads - reads)")
    }

    func testRealNetdControlPlaneWhenRequested() async throws {
        try await withLoopbackService("control") { service, endpoint, _, _ in
            let server = loopbackServer(endpoint)
            let (passwordTarget, passwordCreds) = try loopbackTarget(server)
            let report = try await service.maintenance.test(
                passwordTarget, timeoutSeconds: nil, interactive: false,
                credentialSource: passwordCreds,
                requestContext: .init(source: .background)
            )
            XCTAssertTrue(report.ok, report.error)
            XCTAssertTrue(report.authenticated)
            XCTAssertEqual(report.engine, .sshcore)
            XCTAssertEqual(report.remoteSystemSummary, "Loopback 1.0 fixture")

            let key = try await service.maintenance.generateKey(comment: "airtty-control-fixture", savePath: nil, overwrite: false)
            let deployment = try await service.maintenance.deployKey(
                passwordTarget, publicKey: key.publicKey, interactive: false,
                credentialSource: passwordCreds,
                requestContext: .init(source: .background)
            )
            XCTAssertTrue(deployment.ok, deployment.message)
            XCTAssertFalse(deployment.alreadyInstalled)
            XCTAssertEqual(deployment.fingerprint, key.fingerprint)

            var keyServer = server
            keyServer.authentication = .privateKey
            let keyTarget = try keyServer.sshConfiguration(
                useSavedCredentials: false, allowsAuthenticationInteraction: false
            ).connectionTarget { _ in
                AirTTYTargetIdentityMetadata(
                    identityAgent: "none",
                    inlineIdentity: AirTTYInlineIdentity(
                        kind: .privateKey,
                        keyType: "ssh-ed25519",
                        publicKey: key.publicKey,
                        hasCertificate: false
                    )
                )
            }
            let keyCreds = AirTTYQuickConnectCredentialSource(
                target: keyTarget, oneTimeTarget: AirTTYEndpointCredentials(privateKeyPEM: key.privateKeyPEM)
            )
            let keyReport = try await service.maintenance.test(
                keyTarget, timeoutSeconds: nil, interactive: false,
                credentialSource: keyCreds,
                requestContext: .init(source: .background)
            )
            XCTAssertTrue(keyReport.ok, keyReport.error)
            XCTAssertTrue(keyReport.authenticated)

            try await verifyForward(service, target: keyTarget, credentialSource: keyCreds, echoPort: endpoint.echoPort)

            let initial = try await service.preferences.get()
            XCTAssertTrue(initial.bypassTUNSupported)
            var changed = initial
            changed.bypassTUN.toggle()
            try await service.preferences.update(changed)
            let current = try await service.preferences.get()
            XCTAssertEqual(current, changed)

            let trustTarget = try server.sshConfiguration(useSavedCredentials: false)
                .connectionTarget { _ in AirTTYTargetIdentityMetadata() }
            try await service.trust.reset(target: trustTarget)
            let trustEntries = try await service.trust.list()
            XCTAssertFalse(trustEntries.contains { $0.host == "127.0.0.1" && $0.port == endpoint.port })

            try await service.trust.accept(host: "127.0.0.1", port: endpoint.port, publicKey: endpoint.publicKey, replace: false)
            let restoredTrust = try await service.trust.list()
            let entry = try XCTUnwrap(restoredTrust.first { $0.host == "127.0.0.1" && $0.port == endpoint.port })
            XCTAssertEqual(entry.id.count, 16)
            try await service.trust.remove(id: entry.id)
            let remainingTrust = try await service.trust.list()
            XCTAssertFalse(remainingTrust.contains { $0.id == entry.id })
            print("P1-05 real netd: password probe, Ed25519 generation/deployment and key-only login, forwarding byte match and cleanup, global preference \(initial.bypassTUN) → \(current.bypassTUN), trust reset and removal by ID.")
        }
    }

    private func verifyForward(
        _ service: ConnectionClient,
        target: AirTTYConnectionTarget,
        credentialSource: (any AirTTYCredentialSource)?,
        echoPort: Int
    ) async throws {
        let rule = ForwardSpec(id: "control-fixture", kind: .local, targetHost: "127.0.0.1", targetPort: echoPort)
        let statuses = try await service.syncForwards(
            serverID: target.serverID, target: target, rules: [rule], interactive: false,
            credentialSource: credentialSource, mayAuthenticate: true,
            requestContext: .init(source: .background)
        )
        let forward = try XCTUnwrap(statuses.first { $0.ruleID == rule.id })
        XCTAssertEqual(forward.state, .active, forward.error)
        let endpoint = try XCTUnwrap(URL(string: "http://\(forward.boundAddress)/"))
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        let expected = Data((0..<256).map { UInt8($0) })
        let (echoed, response) = try await URLSession.shared.upload(for: request, from: expected)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(echoed, expected)

        let cleared = try await service.syncForwards(
            serverID: target.serverID, target: nil, rules: [], interactive: false,
            credentialSource: nil, mayAuthenticate: false, requestContext: .init(source: .background)
        )
        XCTAssertTrue(cleared.isEmpty)
        let remaining = try await service.forwardStatuses(serverID: target.serverID)
        XCTAssertTrue(remaining.isEmpty)
    }

    private func withLoopbackService(
        _ scenario: String,
        trustFixture: Bool = true,
        traceAuthentication: Bool = false,
        run: (ConnectionClient, SSHEndpoint, URL, MeshDaemonController) async throws -> Void
    ) async throws {
        guard let fixturePath = ProcessInfo.processInfo.environment["AIRTTY_NETD_KILL_FIXTURE_DIR"] else {
            throw XCTSkip("Set AIRTTY_NETD_KILL_FIXTURE_DIR to run the isolated real-netd \(scenario) test.")
        }
        let fixtures = URL(fileURLWithPath: fixturePath, isDirectory: true)
        let netd = fixtures.appendingPathComponent("sshmon-netd")
        let scratch = URL(fileURLWithPath: "/tmp/airtty-\(scenario)-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: scratch) }
        let process = Process()
        if traceAuthentication { process.environment = ["AIRTTY_R2_FIXTURE_AUTH_TRACE": "1"] }
        let endpoint = try await startSSH(process, executable: fixtures.appendingPathComponent("connection-ssh"), in: scratch)

        let defaultsName = "com.airtty.tests.netd-\(scenario).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        addTeardownBlock { @MainActor in
            defaults.removePersistentDomain(forName: defaultsName)
        }
        let daemon = MeshDaemonController(
            isDemo: false,
            customSocketPath: scratch.appendingPathComponent("netd.sock").path,
            customStateDirectory: scratch.appendingPathComponent("state", isDirectory: true),
            defaults: defaults,
            netdURLProvider: { netd }
        )
        addTeardownBlock { @MainActor in
            await daemon.shutdown(stopBackgroundDaemon: true)
        }
        let service = ConnectionClient(transport: UnixSocketTransport(
            socketPath: daemon.controlSocketPath, stateDirectory: daemon.stateDirectory.path
        ))
        daemon.startObservingDaemonLink { await service.events.updates() }
        _ = try await daemonEpoch(in: service)
        if trustFixture {
            try await service.trust.accept(host: "127.0.0.1", port: endpoint.port, publicKey: endpoint.publicKey, replace: false)
        }
        try await run(service, endpoint, scratch, daemon)
    }

    private func verifySFTPAndMonitor(
        _ service: ConnectionClient,
        target: AirTTYConnectionTarget,
        credentialSource: (any AirTTYCredentialSource)?,
        in scratch: URL
    ) async throws {
        let handle = try await service.openSFTP(
            target, interactive: false, credentialSource: credentialSource, requestContext: .init(source: .background)
        )
        let sftp = SFTPStreamClient(handle: handle)
        defer { sftp.close() }
        try await sftp.performHandshake()
        let root = try await sftp.realPath(".")
        let initial = try await sftp.listDirectory(root)
        XCTAssertTrue(initial.isEmpty)
        let remoteDirectory = SFTPPath.join(root, "uploads")
        try await sftp.makeDirectory(remoteDirectory)
        let directories = try await sftp.listDirectory(root)
        XCTAssertEqual(directories.map(\.name), ["uploads"])
        XCTAssertTrue(directories.first?.navigatesAsDirectory == true)
        let data = Data((0..<196_608).map { UInt8(truncatingIfNeeded: $0) })
        let source = scratch.appendingPathComponent("source.bin")
        let destination = scratch.appendingPathComponent("download.bin")
        let remote = SFTPPath.join(remoteDirectory, "roundtrip.bin")
        try data.write(to: source)
        try await sftp.uploadFile(localURL: source, remotePath: remote)
        let uploaded = try await sftp.listDirectory(remoteDirectory)
        XCTAssertEqual(uploaded.map(\.name), ["roundtrip.bin"])
        XCTAssertEqual(uploaded.first?.size, UInt64(data.count))
        try await sftp.downloadFile(remotePath: remote, expectedSize: UInt64(data.count), localURL: destination)
        XCTAssertEqual(try Data(contentsOf: destination), data)

        let monitor = try await service.openMonitor(
            target, options: AirTTYMonitorOptions(basicScript: "airtty fixture monitor"), interactive: false,
            credentialSource: credentialSource,
            requestContext: .init(source: .background)
        )
        let line: String
        do {
            var lines = monitor.lines.makeAsyncIterator()
            let first = try await lines.next()
            line = try XCTUnwrap(first)
            await monitor.close()
            let end = try await lines.next()
            XCTAssertNil(end)
        } catch {
            await monitor.close()
            throw error
        }
        var decoder = LinuxFrameDecoder()
        var processor = LinuxMetricsProcessor()
        let frames = try decoder.append(Data((line + "\n").utf8))
        let snapshot = try XCTUnwrap(frames.compactMap { processor.process($0, slowHibernated: true) }.first)
        XCTAssertEqual(snapshot.host?.hostname, "loopback-fixture")
        XCTAssertEqual(snapshot.cpu?.overallPercent, 17)
        print("P1-05 5c-1 real netd: SFTP list/upload/download matched \(data.count) bytes; monitor parsed loopback-fixture.")
    }

    private func loopbackServer(_ endpoint: SSHEndpoint) -> ServerDefinition {
        ServerDefinition(
            host: "127.0.0.1", port: endpoint.port, username: "fixture", authentication: .password,
            identityAgent: "none", usesSSHConfig: false
        )
    }

    /// A single temporary action provides the initial password across all three channels.
    private func loopbackTarget(_ server: ServerDefinition) throws -> (
        target: AirTTYConnectionTarget,
        credentialSource: any AirTTYCredentialSource
    ) {
        let configuration = server.sshConfiguration(useSavedCredentials: false, allowsAuthenticationInteraction: false)
        let target = try configuration.connectionTarget { _ in
            AirTTYTargetIdentityMetadata(identityAgent: "none")
        }
        let source = AirTTYQuickConnectCredentialSource(
            target: target, oneTimeTarget: AirTTYEndpointCredentials(password: "loopback-fixture-password")
        )
        return (target, source)
    }

    /// Production saved-server path: the platform source reads the saved password from an isolated Keychain service
    /// each time netd actually authenticates the saved server.
    private func savedPasswordLoopbackTarget(_ server: ServerDefinition) throws -> (
        target: AirTTYConnectionTarget,
        credentialSource: any AirTTYCredentialSource
    ) {
        let store = CredentialsStore(service: "com.airtty.tests.netd-kill.\(server.id.uuidString)", allowInteraction: false)
        guard store.isAvailable else { throw XCTSkip("Fixture Keychain is unavailable") }
        let configuration = server.sshConfiguration(useSavedCredentials: true, allowsAuthenticationInteraction: false)
        let reference = try XCTUnwrap(configuration.credentialRef)
        try store.save(password: "loopback-fixture-password", for: reference)
        addTeardownBlock { try? store.deletePassword(for: reference) }
        let target = try configuration.connectionTarget(credentialStore: store)
        let source = configuration.credentialSource(target: target, registry: nil, credentialStore: store)
        return (target, source)
    }

    private func daemonEpoch(in service: ConnectionClient, after previous: String? = nil) async throws -> String {
        let updates = await service.events.updates()
        let label = previous == nil ? "initial daemon SSE epoch" : "replacement daemon SSE epoch"
        return try await nextAirTTYTestEvent(updates, label, timeout: airTTYRealProcessTestHangLimit) { state in
            guard case .up(let epoch) = state.link, epoch != previous else { return nil }
            return epoch
        }
    }

    private func makeDaemonLauncher(_ netd: URL, in scratch: URL) throws -> URL {
        let files = FileManager.default
        let shellDirectory = scratch.appendingPathComponent("zsh", isDirectory: true)
        try files.createDirectory(at: shellDirectory, withIntermediateDirectories: false)
        try files.createSymbolicLink(at: scratch.appendingPathComponent("sshmon-netd"), withDestinationURL: netd)

        // Exercise a real login shell and PTY without the host's interactive startup scripts.
        let shell = shellDirectory.appendingPathComponent("login-shell")
        try """
        #!/bin/sh
        export PS1="$AIRTTY_FIXTURE_PROMPT"
        exec /bin/zsh -f "$@"

        """.write(to: shell, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: shell.path)

        // exec preserves the PID that MeshDaemonController records and the test kills.
        let launcher = scratch.appendingPathComponent("launch-netd")
        try """
        #!/bin/sh
        export ZDOTDIR="${0%/*}/zsh"
        export SHELL="$ZDOTDIR/login-shell"
        export AIRTTY_FIXTURE_PROMPT="\(Self.localShellPromptPrefix)$$> "
        exec "${0%/*}/sshmon-netd" "$@"

        """.write(to: launcher, atomically: true, encoding: .utf8)
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        return launcher
    }

    private func startSSH(_ process: Process, executable: URL, in scratch: URL) async throws -> SSHEndpoint {
        let ready = scratch.appendingPathComponent("ssh.json")
        let directory = Darwin.open(scratch.path, O_EVTONLY | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(.EIO) }
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: directory, eventMask: .write, queue: .global())
        let checkReadiness: @Sendable () -> Void = {
            if FileManager.default.fileExists(atPath: ready.path) { continuation.yield(()) }
        }
        source.setRegistrationHandler(handler: checkReadiness)
        source.setEventHandler(handler: checkReadiness)
        source.setCancelHandler { @Sendable in _ = Darwin.close(directory) }
        source.activate()
        defer {
            source.cancel()
            continuation.finish()
        }
        process.executableURL = executable
        process.arguments = [ready.path]
        let (exits, didExit) = AsyncStream<Void>.makeStream()
        process.terminationHandler = { @Sendable _ in
            continuation.finish()
            didExit.yield(())
            didExit.finish()
        }
        try process.run()
        addTeardownBlock {
            if process.isRunning { process.terminate() }
            try await nextAirTTYTestEvent(exits, "loopback SSH teardown", timeout: airTTYRealProcessTestHangLimit)
        }
        try await nextAirTTYTestEvent(events, "loopback SSH readiness file", timeout: airTTYRealProcessTestHangLimit)
        return try JSONDecoder().decode(SSHEndpoint.self, from: Data(contentsOf: ready))
    }

    private func terminal(_ server: ServerDefinition, service: ConnectionClient) -> SSHTerminalSession {
        let session = SSHTerminalSession(
            server: server, isDemo: false,
            useSavedCredentials: { false }, connectionService: service,
            appearanceStore: makeTestAppearanceStore()
        )
        session.shellIntegrationAutoInject = false
        session.persistentSessionMode = .off
        return session
    }

    private func waitForLocalShell(in session: SSHTerminalSession, daemonPID: pid_t) async throws {
        // The stream can be attached while zsh is still initializing. A PID in
        // the prompt lets the replacement shell signal readiness with scrollback intact.
        let prompt = "\(Self.localShellPromptPrefix)\(daemonPID)>"
        if screen(session).contains(prompt) { return }
        let output = observeAirTTYTerminalOutput(session.terminal, containing: prompt)
        try await nextAirTTYTestEvent(output, "local shell prompt for daemon \(daemonPID)", timeout: airTTYRealProcessTestHangLimit)
    }

    private func printLocalMarker(_ marker: String, in session: SSHTerminalSession) async throws {
        let output = observeAirTTYTerminalOutput(session.terminal, containing: marker)
        let command = "printf '%s%s\\n' '\(marker.prefix(7))' '\(marker.dropFirst(7))'\r"
        session.terminal.sendSessionBytes(Array(command.utf8))
        try await nextAirTTYTestEvent(output, "\(marker) terminal output after local PTY write", timeout: airTTYRealProcessTestHangLimit)
    }

    private func sendSSHMarker(_ marker: String, in session: SSHTerminalSession) async throws {
        let output = observeAirTTYTerminalOutput(session.terminal, containing: "pty-reply:\(marker)")
        session.terminal.sendSessionBytes(Array("\(marker)\n".utf8))
        try await nextAirTTYTestEvent(output, "\(marker) terminal output after SSH PTY write", timeout: airTTYRealProcessTestHangLimit)
    }

    private func screen(_ session: SSHTerminalSession) -> String {
        String(decoding: session.terminal.getTerminal().getBufferAsData(), as: UTF8.self)
    }
}

/// Holds only new IPC connections while the test enters input after the real SIGKILL.
private actor NetdKillTransport: ConnectionTransport {
    let socket: UnixSocketTransport
    private var paused = false

    init(socket: UnixSocketTransport) { self.socket = socket }
    func pauseNewConnections() { paused = true }
    func resumeNewConnections() { paused = false }

    func connect() async throws -> FileDescriptorStream {
        guard !paused else { throw AirTTYSocketError.unavailable }
        return try await socket.connect()
    }
}
#endif
