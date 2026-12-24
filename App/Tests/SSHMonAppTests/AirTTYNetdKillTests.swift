import SSHMonShared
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

    struct SSHEndpoint: Decodable {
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

        let defaults = AirTTYPreferences()
        addTeardownBlock { @MainActor in
        }
        let daemon = MeshDaemonController(
            isDemo: false,
            dataRoot: AirTTYDataRoot.process.paths,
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
        ssh.start(target: sshTarget, credentialSource: sshCreds)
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
        let localID = try XCTUnwrap(local.hostedPTYSessionID)
        let sshIdentity = try XCTUnwrap(ssh.currentAttachmentIdentity)
        let sshID = sshIdentity.attachmentID
        XCTAssertFalse(try XCTUnwrap(ssh.hostedPTYSessionID).isEmpty)
        XCTAssertEqual(sshIdentity.generation, 1)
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
        XCTAssertNil(local.connectionRoute)
        XCTAssertNil(ssh.connectionRoute)
        ssh.core?.send(.bytes(Data("not-sent\r".utf8)))
        try await waitForAirTTYTerminalState("SSH PTY queued keystrokes during the daemon outage", timeout: airTTYRealProcessTestHangLimit) {
            ssh.queuedInputBytes == "not-sent\r".utf8.count
        }

        let staleInput = Data("printf '%s%s\\n' 'stale-' 'local-input'\r".utf8)
        local.core?.send(.bytes(staleInput))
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
        let newLocalPTYID = try XCTUnwrap(local.hostedPTYSessionID)
        let newSSHIdentity = try XCTUnwrap(ssh.currentAttachmentIdentity)
        XCTAssertNotEqual(newLocalPTYID, localID)
        XCTAssertNotEqual(newSSHIdentity.attachmentID, sshID)
        XCTAssertTrue(local.shellReplacedNotice)
        XCTAssertTrue(ssh.shellReplacedNotice)
        XCTAssertEqual(local.inputNotice, .discarded(bytes: staleInput.count))
        XCTAssertEqual(local.discardedInputNotice, .inputDiscarded)
        XCTAssertEqual(local.queuedInputBytes, 0)
        XCTAssertEqual(ssh.inputNotice, .discarded(bytes: "not-sent\r".utf8.count))
        XCTAssertEqual(ssh.discardedInputNotice, .inputDiscarded)
        XCTAssertEqual(ssh.queuedInputBytes, 0)

        try await waitForLocalShell(in: local, daemonPID: newPID)
        try await printLocalMarker("local-after-kill", in: local)
        try await sendSSHMarker("ssh-after", in: ssh)
        let localText = await screen(local)
        let sshText = await screen(ssh)
        XCTAssertTrue(localText.contains("local-before-kill"), localText)
        XCTAssertTrue(sshText.contains("pty-reply:ssh-before"), sshText)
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

    func verifyForward(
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

    private func waitForLocalShell(in session: SSHTerminalSession, daemonPID: pid_t) async throws {
        // The stream can be attached while zsh is still initializing. A PID in
        // the prompt lets the replacement shell signal readiness with scrollback intact.
        let prompt = "\(Self.localShellPromptPrefix)\(daemonPID)>"
        _ = try await waitForAirTTYTerminalOutput(session, containing: prompt, timeout: airTTYRealProcessTestHangLimit)
    }

    private func printLocalMarker(_ marker: String, in session: SSHTerminalSession) async throws {
        let command = "printf '%s%s\\n' '\(marker.prefix(7))' '\(marker.dropFirst(7))'\r"
        session.core?.send(.bytes(Data(command.utf8)))
        _ = try await waitForAirTTYTerminalOutput(session, containing: marker, timeout: airTTYRealProcessTestHangLimit)
    }

    func sendSSHMarker(_ marker: String, in session: SSHTerminalSession) async throws {
        session.core?.send(.bytes(Data("\(marker)\n".utf8)))
        _ = try await waitForAirTTYTerminalOutput(session, containing: "pty-reply:\(marker)", timeout: airTTYRealProcessTestHangLimit)
    }

    private func screen(_ session: SSHTerminalSession) async -> String {
        await terminalScreenText(of: session)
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
