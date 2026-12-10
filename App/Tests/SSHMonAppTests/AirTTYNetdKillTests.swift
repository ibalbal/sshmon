#if !SSHMON_MAS
import Darwin
import Dispatch
import Foundation
import XCTest
@testable import SSHMonApp
@testable import SSHMonCore

/// Runs inside the normal macOS App test host with isolated daemon state and loopback SSH.
@MainActor
final class AirTTYNetdKillTests: XCTestCase {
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
        defer { try? FileManager.default.removeItem(at: scratch) }
        let sshProcess = Process()
        defer { if sshProcess.isRunning { sshProcess.terminate() } }
        let endpoint = try await startSSH(sshProcess, executable: sshFixture, in: scratch)

        let defaultsName = "com.airtty.tests.netd-kill.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let daemon = MeshDaemonController(
            isDemo: false,
            customSocketPath: scratch.appendingPathComponent("netd.sock").path,
            customStateDirectory: scratch.appendingPathComponent("state", isDirectory: true),
            defaults: defaults,
            netdURLProvider: { netd }
        )
        defer { daemon.shutdown(stopBackgroundDaemon: true) }
        let transport = NetdKillTransport(socket: UnixSocketTransport(
            socketPath: daemon.controlSocketPath, stateDirectory: daemon.stateDirectory.path
        ))
        let service = ConnectionClient(transport: transport)
        daemon.startObservingDaemonLink { await service.events.updates() }
        try await waitForAirTTYTerminalState("observer started isolated netd") { daemon.status.running }
        let oldPID = try XCTUnwrap(daemon.spawnedDaemon?.pid)
        XCTAssertEqual(daemon.status.pid, Int(oldPID))
        let oldEpoch = try await daemonEpoch(in: service)

        let local = terminal(ServerDefinition(id: WorkbenchNodeItem.localMacNodeID, name: "Test Mac"), service: service)
        let ssh = terminal(loopbackServer(endpoint), service: service)
        defer {
            local.stop()
            ssh.stop()
        }
        try await service.trust.accept(host: "127.0.0.1", port: endpoint.port, publicKey: endpoint.publicKey, replace: false)
        local.start()
        try ssh.connectionDriver.open(loopbackTarget(ssh.server), size: ssh.currentPTYSize, for: ssh)
        try await waitForAirTTYTerminalState("both real sessions connected") { local.status == .connected && ssh.status == .connected }
        let localID = try XCTUnwrap(local.connectionDriver.attached?.ptySessionID)
        let sshID = try XCTUnwrap(ssh.connectionDriver.attached?.sessionID)
        XCTAssertNil(ssh.connectionDriver.attached?.ptySessionID)
        XCTAssertEqual(local.connectionRoute?.kind, .local)
        // The planner classifies loopback as LAN. The fixture is reached directly by sshcore.
        XCTAssertEqual(ssh.connectionRoute?.kind, .lan)
        XCTAssertEqual(ssh.connectionRoute?.engine, .sshcore)
        try await printLocalMarker("local-before-kill", in: local)
        try await sendSSHMarker("ssh-before", in: ssh)

        await transport.pauseNewConnections()
        guard daemon.spawnedDaemon?.pid == oldPID, daemon.spawnedDaemon?.isRunning == true else {
            return XCTFail("Isolated netd exited before the kill step")
        }
        XCTAssertEqual(Darwin.kill(oldPID, SIGKILL), 0)
        try await waitForAirTTYTerminalState("both real sessions detected channel EOF") {
            local.status == .daemonRestarting && ssh.status == .daemonRestarting
        }
        XCTAssertFalse(ssh.terminal.acceptsShellInput)
        ssh.terminal.sendSessionBytes(Array("not-sent\r".utf8))

        let staleInput = Array("printf '%s%s\\n' 'stale-' 'local-input'\r".utf8)
        local.terminal.sendSessionBytes(staleInput)
        try await waitForAirTTYTerminalState("local PTY queued keystrokes during the daemon outage") {
            local.queuedInputBytes == staleInput.count
        }

        await transport.resumeNewConnections()
        try await waitForAirTTYTerminalState("observer relaunched isolated netd") {
            daemon.status.running && daemon.status.pid != Int(oldPID)
        }
        try await waitForAirTTYTerminalState("both replacement shells connected automatically") {
            local.status == .connected && ssh.status == .connected
        }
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
        XCTAssertEqual(local.queuedInputBytes, 0)
        XCTAssertEqual(local.overlayState.statusToastMessage, AppLanguageStore.shared.tr("断线期间输入的内容未发送"))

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
        try await withLoopbackService("streams") { service, endpoint, scratch in
            try await verifySFTPAndMonitor(service, target: loopbackTarget(loopbackServer(endpoint)), in: scratch)
        }
    }

    func testRealNetdControlPlaneWhenRequested() async throws {
        try await withLoopbackService("control") { service, endpoint, _ in
            let server = loopbackServer(endpoint)
            let passwordTarget = try loopbackTarget(server)
            let report = try await service.maintenance.test(
                passwordTarget, sessionID: nil, timeoutSeconds: nil, interactive: false
            )
            XCTAssertTrue(report.ok, report.error)
            XCTAssertTrue(report.authenticated)
            XCTAssertEqual(report.engine, .sshcore)
            XCTAssertEqual(report.remoteSystemSummary, "Loopback 1.0 fixture")

            let key = try await service.maintenance.generateKey(comment: "airtty-control-fixture", savePath: nil, overwrite: false)
            let deployment = try await service.maintenance.deployKey(
                passwordTarget, publicKey: key.publicKey, sessionID: nil, interactive: false
            )
            XCTAssertTrue(deployment.ok, deployment.message)
            XCTAssertFalse(deployment.alreadyInstalled)
            XCTAssertEqual(deployment.fingerprint, key.fingerprint)

            var keyServer = server
            keyServer.authentication = .privateKey
            let keyTarget = try keyServer.sshConfiguration(
                useSavedCredentials: false, allowsAuthenticationInteraction: false
            ).connectionTarget { _ in AirTTYConnectionCredentials(privateKeyPEM: key.privateKeyPEM, identityAgent: "none") }
            let keyReport = try await service.maintenance.test(
                keyTarget, sessionID: nil, timeoutSeconds: nil, interactive: false
            )
            XCTAssertTrue(keyReport.ok, keyReport.error)
            XCTAssertTrue(keyReport.authenticated)

            try await verifyForward(service, target: keyTarget, echoPort: endpoint.echoPort)

            let initial = try await service.preferences.get()
            XCTAssertTrue(initial.bypassTUNSupported)
            var changed = initial
            changed.bypassTUN.toggle()
            try await service.preferences.update(changed)
            let current = try await service.preferences.get()
            XCTAssertEqual(current, changed)

            let trustTarget = try server.sshConfiguration(useSavedCredentials: false)
                .connectionTarget { _ in AirTTYConnectionCredentials() }
            try await service.trust.reset(target: trustTarget)
            let trustEntries = try await service.trust.list()
            XCTAssertFalse(trustEntries.contains { $0.host == "127.0.0.1" && $0.port == endpoint.port })
            print("P1-05 5c-2 real netd: password probe, Ed25519 generation/deployment and key-only login, forwarding byte match and cleanup, global preference \(initial.bypassTUN) → \(current.bypassTUN), trust reset.")
        }
    }

    private func verifyForward(_ service: ConnectionClient, target: AirTTYTarget, echoPort: Int) async throws {
        let rule = ForwardSpec(id: "control-fixture", kind: .local, targetHost: "127.0.0.1", targetPort: echoPort)
        let statuses = try await service.syncForwards(
            serverID: target.serverID, target: target, rules: [rule], sessionID: nil, interactive: false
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
            serverID: target.serverID, target: nil, rules: [], sessionID: nil, interactive: false
        )
        XCTAssertTrue(cleared.isEmpty)
        let remaining = try await service.forwardStatuses(serverID: target.serverID)
        XCTAssertTrue(remaining.isEmpty)
    }

    private func withLoopbackService(
        _ scenario: String,
        run: (ConnectionClient, SSHEndpoint, URL) async throws -> Void
    ) async throws {
        guard let fixturePath = ProcessInfo.processInfo.environment["AIRTTY_NETD_KILL_FIXTURE_DIR"] else {
            throw XCTSkip("Set AIRTTY_NETD_KILL_FIXTURE_DIR to run the isolated real-netd \(scenario) test.")
        }
        let fixtures = URL(fileURLWithPath: fixturePath, isDirectory: true)
        let netd = fixtures.appendingPathComponent("sshmon-netd")
        let scratch = URL(fileURLWithPath: "/tmp/airtty-\(scenario)-\(UUID().uuidString.prefix(12))", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let process = Process()
        defer { if process.isRunning { process.terminate() } }
        let endpoint = try await startSSH(process, executable: fixtures.appendingPathComponent("connection-ssh"), in: scratch)

        let defaultsName = "com.airtty.tests.netd-\(scenario).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsName))
        defer { defaults.removePersistentDomain(forName: defaultsName) }
        let daemon = MeshDaemonController(
            isDemo: false,
            customSocketPath: scratch.appendingPathComponent("netd.sock").path,
            customStateDirectory: scratch.appendingPathComponent("state", isDirectory: true),
            defaults: defaults,
            netdURLProvider: { netd }
        )
        defer { daemon.shutdown(stopBackgroundDaemon: true) }
        let service = ConnectionClient(transport: UnixSocketTransport(
            socketPath: daemon.controlSocketPath, stateDirectory: daemon.stateDirectory.path
        ))
        daemon.startObservingDaemonLink { await service.events.updates() }
        _ = try await daemonEpoch(in: service)
        try await service.trust.accept(host: "127.0.0.1", port: endpoint.port, publicKey: endpoint.publicKey, replace: false)
        try await run(service, endpoint, scratch)
    }

    private func verifySFTPAndMonitor(_ service: ConnectionClient, target: AirTTYTarget, in scratch: URL) async throws {
        let handle = try await service.openSFTP(target, interactive: false)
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
            target, options: AirTTYMonitorOptions(basicScript: "airtty fixture monitor"), interactive: false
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

    private func loopbackTarget(_ server: ServerDefinition) throws -> AirTTYTarget {
        let configuration = server.sshConfiguration(useSavedCredentials: false, allowsAuthenticationInteraction: false)
        return try configuration.connectionTarget { _ in
            AirTTYConnectionCredentials(password: "loopback-fixture-password", identityAgent: "none")
        }
    }

    private func daemonEpoch(in service: ConnectionClient, after previous: String? = nil) async throws -> String {
        let updates = await service.events.updates()
        while true {
            let state = try await nextAirTTYTestEvent(updates, "daemon link up")
            if case .up(let epoch) = state.link, epoch != previous { return epoch }
        }
    }

    private func startSSH(_ process: Process, executable: URL, in scratch: URL) async throws -> SSHEndpoint {
        let ready = scratch.appendingPathComponent("ssh.json")
        let directory = Darwin.open(scratch.path, O_EVTONLY)
        guard directory >= 0 else { throw POSIXError(.EIO) }
        let (events, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: directory, eventMask: .write, queue: .global())
        source.setEventHandler { @Sendable in
            if FileManager.default.fileExists(atPath: ready.path) { continuation.yield(()) }
        }
        source.setCancelHandler { @Sendable in _ = Darwin.close(directory) }
        source.resume()
        defer {
            source.cancel()
            continuation.finish()
        }
        process.executableURL = executable
        process.arguments = [ready.path]
        process.terminationHandler = { @Sendable _ in continuation.finish() }
        try process.run()
        try await nextAirTTYTestEvent(events, "loopback SSH readiness file")
        return try JSONDecoder().decode(SSHEndpoint.self, from: Data(contentsOf: ready))
    }

    private func terminal(_ server: ServerDefinition, service: ConnectionClient) -> SSHTerminalSession {
        let session = SSHTerminalSession(
            server: server, isDemo: false, presenter: AuthenticationPresenter(),
            useSavedCredentials: { false }, connectionService: service
        )
        session.shellIntegrationAutoInject = false
        session.persistentSessionMode = .off
        return session
    }

    private func printLocalMarker(_ marker: String, in session: SSHTerminalSession) async throws {
        let output = observeAirTTYTerminalOutput(session.terminal, containing: marker)
        let command = "printf '%s%s\\n' '\(marker.prefix(7))' '\(marker.dropFirst(7))'\r"
        session.terminal.sendSessionBytes(Array(command.utf8))
        try await nextAirTTYTestEvent(output, marker)
    }

    private func sendSSHMarker(_ marker: String, in session: SSHTerminalSession) async throws {
        let output = observeAirTTYTerminalOutput(session.terminal, containing: "pty-reply:\(marker)")
        session.terminal.sendSessionBytes(Array("\(marker)\n".utf8))
        try await nextAirTTYTestEvent(output, marker)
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
